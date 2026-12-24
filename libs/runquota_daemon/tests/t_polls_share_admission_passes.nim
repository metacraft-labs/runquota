## Waiting clients share admission passes, and none waits longer for it.
##
## THE DEFECT. Every waiting client asks `GrantNext` 20 times a second, and
## each ask ran an admission pass over the whole queue. With 160 clients
## queued the passes kept the daemon's one lock busy for good: `status` took
## two seconds, on a loaded host over ten.
##
## THE RULE pinned here: a poll runs a pass only when one is due
## (`pollPassDue`). That may never keep back a grant that is possible:
##
## * what CHANGES something (a release, a client that went away, a new
##   configuration, a lower charge) runs a pass itself. These cases are
##   granted with NO poll at all;
## * should a handler forget, what was freed makes the next poll run one;
## * what only TIME makes possible (a lost lease whose child ended, the host
##   load falling, the CPU gate's timer, the end of a wait for memory room, a
##   queued benchmark that expires) is granted by polls alone, soon;
## * a pass that stopped at its decision limit is continued by the next poll.
##
## Each case names the change to the daemon that makes it fail.
##
## NO MOCKS: a real `RunQuotaDaemon`; leases are made and released through
## the daemon's own procedures, an offer and a finish by its message handler,
## polls are `grantNextDecisions`, what the
## `GrantNext` handler calls. The CPU pressure and the host load come from
## scratch files through the daemon's supported overrides, so no case
## depends on the machine it runs on. Long waits are dated back, not slept.
## `tests/integration/t_many_waiting_clients_leave_the_daemon_responsive`
## shows the effect on a real daemon with real clients.

import std/[monotimes, os, osproc, sets, tables, times, unittest]

import runquota_core
import runquota_ipc
import runquota_persistence
import runquota_protocol
import runquota_daemon {.all.}
import runquota_daemon/child_identity
import runquota_daemon/host_config
import runquota_daemon/host_load

when defined(windows):
  # This executable is the short-lived child of the lost-lease case.
  if commandLineParams() == @["--exited-child"]:
    quit(0)

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  MiB = 1024'u64 * 1024'u64
  Slots = 4000'u32
  MaxWait = 3_600_000'i64
  MaxHold = 60_000'i64
  SoonMillis = 3_000
    ## Far above the longest rest between passes (0.5 s) plus the load and
    ## pressure files' own re-read interval (0.5 s), so a busy machine does
    ## not fail a case, and far below any of the waits a case is about.

var scratchRoots: seq[string]

proc writePressure(root: string; pct: string) =
  writeFile(root / "cpu", "some avg10=" & pct & " avg60=0.00 avg300=0.00 " &
    "total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")

proc writeLoad(root, load: string) =
  writeFile(root / "load", load & " 0.00 0.00 1/1 1\n")

proc testDaemon(tag: string; cpuSlots = Slots):
    tuple[daemon: RunQuotaDaemon; root: string] =
  let root = getTempDir() / ("rq-polls-" & tag & "-" & $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  scratchRoots.add(root)
  root.writePressure("0.00")
  root.writeLoad("0.00")
  result.root = root
  result.daemon = initDaemon(DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(cpuSlots),
    memoryBytes: bytes(32'u64 * GiB),
    ioSlots: 1000'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    pressureSource: pressureSourceUnavailable,
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.db",
    admissionMaxWaitMillis: MaxWait,
    benchmarkMaxQueueWaitMillis: MaxWait,
    benchmarkMaxHoldMillis: MaxWait,
    pressureHighPct: DefaultPressureHighPct,
    pressureLowPct: DefaultPressureLowPct,
    pressureFloorMilli: 1000'u32,
    pressureMaxHoldMillis: MaxHold,
    pressureHoldGrantsLimit: 4'u32,
    cpuPressureFile: root / "cpu",
    loadLimit: DefaultLoadLimit,
    loadFile: root / "load"))

proc session(daemon: var RunQuotaDaemon; id: uint64): SessionId =
  let key = daemon.joinSessionGroup(PeerIdentity(),
    SessionGroupDeclaration(name: "g" & $id, priority: sessionPriorityNormal))
  daemon.sessions[id] = SessionRow(id: sessionId(id), name: "g" & $id,
    groupKey: key)
  sessionId(id)

proc queue(daemon: var RunQuotaDaemon; session: SessionId; cpu: uint32;
           key = ""; purpose = leasePurposeWork): uint64 =
  daemon.createQueuedLease(session, 1'u64, "t", key,
    resourceVector(milliCpu(cpu), bytes(64'u64 * MiB)), priorityNormal,
    purpose).id.value

proc ask(daemon: var RunQuotaDaemon; session: SessionId; cpu: uint32;
         key = ""): uint64 =
  ## Queue a request and run the pass its handler runs.
  result = daemon.queue(session, cpu, key)
  discard daemon.tryPromoteQueued()

proc granted(daemon: RunQuotaDaemon; id: uint64): bool =
  daemon.leases.hasKey(id) and daemon.leases[id].state.isResourceActive

proc noPollPass(daemon: var RunQuotaDaemon) =
  ## No poll runs a pass until something says it must.
  daemon.pollPassDueMicros = high(int64)

proc delivered(daemon: var RunQuotaDaemon; session: SessionId;
               id: uint64): bool =
  ## One poll: does it hand over the grant of `id`?
  for decision in daemon.grantNextDecisions(session):
    if decision.leaseId.value == id and decision.kind == leaseDecisionGranted:
      return true

proc deliveredSoon(daemon: var RunQuotaDaemon; session: SessionId;
                   id: uint64): bool =
  ## Polls as a client does until the grant of `id` arrives.
  let deadline = getMonoTime() + initDuration(milliseconds = SoonMillis)
  while getMonoTime() < deadline:
    if daemon.delivered(session, id):
      return true
    sleep(10)

proc answerTo(daemon: var RunQuotaDaemon; session: SessionId;
              kind: RqspMessageKind; payload: string): RqspFrame =
  ## The daemon's own handler run on one message of `session`'s client, and
  ## the one answer it gave. The answer is collected, as the daemon does under
  ## its lock, so no socket is needed.
  var connection = LocalConnection(collecting: true)
  var context = ConnectionContext(sessionIds: @[session])
  daemon.handleRequest(connection, context, RqspFrame(
    header: FrameHeader(messageKind: kind, requestId: 1'u64,
      payloadLen: uint32(payload.len)),
    payload: payload))
  doAssert connection.collected.len == 1
  doAssert decodeFrame(connection.collected[0], result)

proc busyDaemon(tag: string): tuple[daemon: RunQuotaDaemon; root: string;
    holder, waiter: SessionId; held, waiting: uint64] =
  ## All CPU held by one session's lease, another session's request queued.
  (result.daemon, result.root) = testDaemon(tag)
  result.holder = result.daemon.session(1)
  result.waiter = result.daemon.session(2)
  result.held = result.daemon.ask(result.holder, Slots)
  result.waiting = result.daemon.ask(result.waiter, 1000)
  doAssert result.daemon.granted(result.held)
  doAssert not result.daemon.granted(result.waiting)

suite "polls share admission passes":
  test "many polls in a row run few passes":
    # Mutation: a pass at every poll runs 400.
    var (daemon, _, _, waiter, _, _) = busyDaemon("few")
    let before = daemon.passesRun
    let began = getMonoTime()
    for _ in 1 .. 400:
      discard daemon.grantNextDecisions(waiter)
    let elapsed = (getMonoTime() - began).inMicroseconds
    let passes = int64(daemon.passesRun - before)
    checkpoint($passes & " passes in " & $elapsed & " us")
    check passes <= elapsed div PollPassIntervalMicros + 1

  test "a slow pass rests longer, but only up to the bound":
    # Mutations: no factor lets passes of 60 ms take half the lock's time;
    # no bound puts a grant off for 40 s after a pass that took ten.
    var (daemon, _) = testDaemon("rest")
    daemon.notePassEnd(monoMicros() - 60_000, stoppedEarly = false)
    let rest = daemon.pollPassDueMicros - monoMicros()
    check rest > 200_000
    check rest <= PollPassRestMaxMicros
    daemon.notePassEnd(monoMicros() - 10_000_000, stoppedEarly = false)
    check daemon.pollPassDueMicros - monoMicros() <= PollPassRestMaxMicros

suite "what changes something is granted without a poll":
  test "an offer, in its own answer":
    # Mutation: the `OfferCandidates` handler without its pass.
    var (daemon, _) = testDaemon("offer")
    let session = daemon.session(1)
    daemon.noPollPass()
    let answer = daemon.answerTo(session, rqOfferCandidates,
      encodeCandidateOffer(CandidateOfferMessage(sessionId: session,
        candidates: @[LeaseCandidate(clientCandidateId: 7'u64, label: "t",
          resources: resourceVector(milliCpu(1000), bytes(64'u64 * MiB)),
          priority: priorityNormal, purpose: leasePurposeWork)])))
    check answer.header.messageKind == rqLeaseDecisionBatch
    var batch: LeaseDecisionBatchMessage
    check decodeLeaseDecisionBatch(answer.payload, batch)
    check batch.decisions.len == 1
    if batch.decisions.len == 1:
      check batch.decisions[0].clientCandidateId == 7'u64
      check batch.decisions[0].kind == leaseDecisionGranted
      check daemon.granted(batch.decisions[0].leaseId.value)

  test "a finished lease":
    # Mutation: the `LeaseFinished` handler without its pass.
    var (daemon, _, holder, _, held, waiting) = busyDaemon("finish")
    for state in [leaseStateStarting, leaseStateRunning]:
      var lease = daemon.leases[held]
      daemon.transitionLeaseState(lease, state)
      daemon.leases[held] = lease
    daemon.noPollPass()
    let answer = daemon.answerTo(holder, rqLeaseFinished,
      encodeLeaseFinished(LeaseFinishedMessage(sessionId: holder,
        leaseId: leaseId(held), finish: succeeded(), processCount: 1)))
    check answer.header.messageKind == rqLeaseFinishedAck
    check daemon.granted(waiting)

  test "a released lease":
    # Mutation: `releaseLease` without its pass.
    var (daemon, _, _, _, held, waiting) = busyDaemon("release")
    daemon.noPollPass()
    daemon.releaseLease(leaseId(held))
    check daemon.granted(waiting)

  test "a client that went away":
    # Mutation: `cleanupLostSession` without its pass.
    var (daemon, _, holder, _, _, waiting) = busyDaemon("gone")
    daemon.noPollPass()
    daemon.cleanupLostSession(holder)
    check daemon.granted(waiting)

  test "a larger budget":
    # Mutation: `rebudgetQueuedLeases` without its pass.
    var (daemon, _, _, _, _, waiting) = busyDaemon("budget")
    daemon.noPollPass()
    daemon.config.cpuSlots = milliCpu(Slots + 1000)
    for machine in daemon.config.machines.mvalues:
      machine.cpuSlots = milliCpu(Slots + 1000)
    for group in daemon.config.cpuShareGroups.mvalues:
      group.cpuSlots = milliCpu(Slots + 1000)
    let promoted = daemon.rebudgetQueuedLeases("a new budget")
    check promoted == @[waiting]
    check daemon.granted(waiting)

suite "what was freed makes the next poll run a pass":
  test "a lease removed by a handler that ran none":
    # Mutation: dropping the reset in `applyLeaseResourceUsage` and
    # `removeLeaseFromTable`.
    var (daemon, _, _, waiter, held, waiting) = busyDaemon("forgot")
    daemon.noPollPass()
    daemon.removeLeaseFromTable(held)
    check not daemon.granted(waiting)
    check daemon.delivered(waiter, waiting)

  test "a lease that ended":
    # Mutation: dropping it in `applyLeaseResourceUsage` alone.
    var (daemon, _, _, waiter, held, waiting) = busyDaemon("ended")
    daemon.noPollPass()
    var lease = daemon.leases[held]
    daemon.transitionLeaseState(lease, leaseStateFinished)
    daemon.leases[held] = lease
    check daemon.delivered(waiter, waiting)

  test "a lease that gave width back":
    # Mutation: dropping it in `setLeaseCharge`.
    var (daemon, _, _, waiter, held, waiting) = busyDaemon("narrowed")
    daemon.noPollPass()
    daemon.setLeaseCharge(held, Slots - 1000)
    check daemon.delivered(waiter, waiting)

  test "a refused benchmark request leaves the queue to the others":
    # `RequestLease` refuses what it cannot grant at once, after its pass,
    # and a queued benchmark holds everything else back. Mutation: dropping
    # the reset in `removeLeaseFromTable` alone.
    var (daemon, _) = testDaemon("benchmark-refused")
    let runner = daemon.session(1)
    let waiter = daemon.session(2)
    discard daemon.ask(runner, 1000)
    let benchmark = daemon.queue(runner, 1000, purpose = leasePurposeBenchmark)
    let waiting = daemon.ask(waiter, 1000)
    check not daemon.granted(waiting)
    daemon.noPollPass()
    daemon.removeLeaseFromTable(benchmark)
    check daemon.delivered(waiter, waiting)

  test "a pass that stopped at its limit goes on at the next poll":
    # Mutation: `notePassEnd` ignoring `stoppedEarly`.
    var (daemon, _) = testDaemon("limit", cpuSlots = 400_000)
    let holder = daemon.session(1)
    let waiter = daemon.session(2)
    let held = daemon.ask(holder, 400_000)
    let limit = int(defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
    var ids: seq[uint64]
    for _ in 1 .. limit + 1:
      ids.add(daemon.queue(waiter, 1000))
    daemon.releaseLease(leaseId(held))
    var active = 0
    for id in ids:
      if daemon.granted(id): inc active
    check active == limit
    discard daemon.grantNextDecisions(waiter)
    active = 0
    for id in ids:
      if daemon.granted(id): inc active
    check active == limit + 1

suite "what only time makes possible is granted by polls, soon":
  # Mutation for every case: `pollPassDue` that waits for a change alone.
  # None of these is a change the daemon is told of.
  test "a lost lease whose child has ended":
    var (daemon, _, holder, waiter, held, waiting) = busyDaemon("child")
    let child =
      when defined(windows):
        startProcess(getAppFilename(), args = ["--exited-child"])
      else:
        startProcess("/bin/sh", args = ["-c", "read line"])
    var lease = daemon.leases[held]
    daemon.transitionLeaseState(lease, leaseStateRunning)
    lease.childProcessId = uint64(child.processID)
    lease.childStartStamp = processStartStamp(lease.childProcessId)
    daemon.leases[held] = lease
    daemon.cleanupLostSession(holder)
    when not defined(windows):
      # Its child still runs, so its capacity is not given away.
      check not daemon.delivered(waiter, waiting)
      child.terminate()
    discard child.waitForExit()
    child.close()
    check daemon.deliveredSoon(waiter, waiting)

  test "the host load falling below the ceiling":
    var (daemon, root) = testDaemon("load")
    let holder = daemon.session(1)
    let waiter = daemon.session(2)
    discard daemon.ask(holder, 2000)
    root.writeLoad("100000.00")
    daemon.hostLoad.lastReadMillis = 0
    let waiting = daemon.ask(waiter, 1000)
    check not daemon.granted(waiting)
    root.writeLoad("0.00")
    check daemon.deliveredSoon(waiter, waiting)

  test "the CPU gate's timer running out":
    var (daemon, root) = testDaemon("gate")
    let holder = daemon.session(1)
    let waiter = daemon.session(2)
    discard daemon.ask(holder, 2000)
    root.writePressure("90.00")
    daemon.cpuPressure.lastReadMillis = 0
    let waiting = daemon.ask(waiter, 1000)
    check not daemon.granted(waiting)
    check waiting in daemon.gateHeldIds
    daemon.cpuPressure.closedAtMillis -= MaxHold
    daemon.leases[waiting].gateHeldSinceMillis -= MaxHold
    check daemon.deliveredSoon(waiter, waiting)

  test "the end of a wait for memory room":
    var (daemon, _) = testDaemon("room")
    let holder = daemon.session(1)
    let waiter = daemon.session(2)
    discard daemon.ask(holder, 1000)
    let scope = sessionScope(daemon.sessions[waiter.value])
    daemon.estimates[estimateTableKey(scope, "big")] = LearnedEstimateRow(
      scope: scope, commandStatsId: "big",
      recentPeakMemoryBytes: 32'u64 * GiB, sampleCount: 1'u32)
    let waiting = daemon.ask(waiter, 1000, key = "big")
    check not daemon.granted(waiting)
    check daemon.capRoomHeld.hasKey(waiting)
    # Two max-waits ago the last pass saw it waiting for room alone.
    daemon.leases[waiting].queuedAtMillis -= 2 * MaxWait
    daemon.capRoomPassMillis -= 2 * MaxWait
    check daemon.deliveredSoon(waiter, waiting)

  test "a queued benchmark that waited its longest":
    var (daemon, _) = testDaemon("benchmark-expired")
    let runner = daemon.session(1)
    let waiter = daemon.session(2)
    discard daemon.ask(runner, 1000)
    let benchmark = daemon.queue(runner, 1000, purpose = leasePurposeBenchmark)
    let waiting = daemon.ask(waiter, 1000)
    check not daemon.granted(waiting)
    daemon.leases[benchmark].queuedAtMillis -= MaxWait + 1000
    check daemon.deliveredSoon(waiter, waiting)
    check benchmark notin daemon.leases

  test "a request that became starved goes first":
    # Waiting makes no capacity, it changes the ORDER: the waiter whose
    # max-wait ran out takes what is freed next, before work of a higher
    # priority. The pass that frees it judges ages at that moment.
    var (daemon, _, _, _, held, _) = busyDaemon("starved")
    let early = daemon.session(3)
    let urgent = daemon.session(4)
    daemon.sessionGroups[daemon.sessions[urgent.value].groupKey].priority =
      sessionPriorityUrgent
    let old = daemon.ask(early, Slots)
    let hot = daemon.ask(urgent, Slots)
    daemon.noPollPass()
    daemon.leases[old].queuedAtMillis -= MaxWait + 1000
    daemon.releaseLease(leaseId(held))
    check daemon.granted(old)
    check not daemon.granted(hot)

for root in scratchRoots:
  removeDir(root)
