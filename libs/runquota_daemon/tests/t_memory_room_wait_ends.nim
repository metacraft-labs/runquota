## Waiting for room for a memory cap always ends.
##
## A request with no learned cap is not granted into less memory than its
## command is recorded to have reached (`budgetCapRoomFor`). A recorded peak
## is history, not a request: nothing checked it against this machine when
## the request was made. So it could ask for room that can never exist, and
## once such a request is starved and held, nothing behind it that asks for
## memory is granted either.
##
## THE RULES pinned here:
##
## * the room asked for is never more than the budget less what other
##   classes' reservations keep, the most this request can ever have;
## * a recorded peak holds a request for at most two `admission.max-wait`.
##   Only time in which the room is all that is missing counts, added up
##   over the passes: a request that waited an hour for CPU still waits for
##   its room. Then it starts with the room there is, down to the floor, and
##   its queue reason says so beforehand;
## * while it is held, work behind it does not take the room it waits for.
##
## Each case names the change to the daemon that makes it fail.
##
## NO MOCKS: a real `RunQuotaDaemon` object; leases are made and released
## through the daemon's own procedures, as its request handlers do. Time is
## moved by dating the queued requests and the last pass back, not by
## sleeping.

import std/[os, strutils, tables, unittest]

import runquota_core
import runquota_ipc
import runquota_persistence
import runquota_protocol
import runquota_daemon {.all.}
import runquota_daemon/host_config

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  MiB = 1024'u64 * 1024'u64
  Budget = 32'u64 * GiB
  MaxWait = 1_000_000'i64 # far longer than the test runs

var scratchRoots: seq[string]

proc testDaemon(tag: string; ciReserves = 0'u64;
                loadFile = ""): RunQuotaDaemon =
  let root = getTempDir() / ("runquota-roomwait-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  scratchRoots.add(root)
  var reservations = initOrderedTable[string, ClassReservation]()
  if ciReserves > 0'u64:
    reservations["ci"] = ClassReservation(memoryBytes: ciReserves, lend: true)
  result = initDaemon(DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(16000),
    memoryBytes: bytes(Budget),
    ioSlots: 64'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    pressureSource: pressureSourceUnavailable,
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.db",
    admissionMaxWaitMillis: MaxWait,
    loadLimit: (if loadFile.len > 0: 1.5 else: 0.0),
    loadFile: loadFile,
    reservations: reservations))

proc session(daemon: var RunQuotaDaemon; id: uint64; group: string;
             className = ""): SessionId =
  let key = daemon.joinSessionGroup(PeerIdentity(),
    SessionGroupDeclaration(name: group, priority: sessionPriorityNormal,
      className: className))
  daemon.sessions[id] = SessionRow(id: sessionId(id), name: group,
    groupKey: key)
  sessionId(id)

proc recordPeak(daemon: var RunQuotaDaemon; session: SessionId; key: string;
                recent = 0'u64; breach = 0'u64) =
  let scope = sessionScope(daemon.sessions[session.value])
  daemon.estimates[estimateTableKey(scope, key)] = LearnedEstimateRow(
    scope: scope, commandStatsId: key, recentPeakMemoryBytes: recent,
    lastBreachPeakBytes: breach, sampleCount: 1'u32)

proc ask(daemon: var RunQuotaDaemon; session: SessionId; key: string;
         memory: uint64; cpu = 1000'u32): uint64 =
  var reason = ""
  let resources = resourceVector(milliCpu(cpu), bytes(memory))
  doAssert daemon.possible(resources, "?", reason,
    daemon.sessionClass(session)), reason
  let lease = daemon.createQueuedLease(session, 1'u64, "t", key, resources,
    priorityNormal, leasePurposeWork)
  discard daemon.tryPromoteQueued()
  lease.id.value

proc granted(daemon: RunQuotaDaemon; id: uint64): bool =
  daemon.leases.hasKey(id) and daemon.leases[id].state.isResourceActive

proc pass(daemon: var RunQuotaDaemon; afterMillis: int64) =
  ## An admission pass `afterMillis` after the last one, with nothing in
  ## between.
  for lease in daemon.leases.mvalues:
    if lease.state == leaseStateQueued:
      lease.queuedAtMillis -= afterMillis
  daemon.capRoomPassMillis -= afterMillis
  discard daemon.tryPromoteQueued()

suite "waiting for memory room ends":
  test "the room asked for is what other classes' reservations leave":
    # The command once reached 26 GiB; the class `ci` keeps 8 of 32, so no
    # request outside it can ever have more than 24. Mutation: a clamp at
    # the machine budget alone waits for 26 on an empty machine, for ever.
    var daemon = testDaemon("reserved", ciReserves = 8'u64 * GiB)
    let s = daemon.session(1, "work")
    daemon.recordPeak(s, "big", breach = 26'u64 * GiB)
    let id = daemon.ask(s, "big", 512'u64 * MiB)
    check daemon.granted(id)
    check daemon.leases[id].memoryCap.capBytes == 24'u64 * GiB

  test "a class is not held to its own reservation":
    # Mutation: every reservation taken off, the request's class included,
    # asks for 24 and starts the class's command into less than it needs.
    var daemon = testDaemon("own", ciReserves = 8'u64 * GiB)
    let other = daemon.session(1, "work")
    let ci = daemon.session(2, "ci-work", className = "ci")
    let busy = daemon.ask(other, "small", 7'u64 * GiB)
    check daemon.granted(busy)
    daemon.recordPeak(ci, "big", breach = 26'u64 * GiB)
    let id = daemon.ask(ci, "big", 512'u64 * MiB)
    check not daemon.granted(id)
    daemon.releaseLease(leaseId(busy))
    discard daemon.tryPromoteQueued()
    check daemon.granted(id)

  test "a peak past the budget beside a long-lived lease: a bounded wait":
    # Mutation: a recorded peak without the bound waits as long as the other
    # lease lives, and the small request behind it waits too.
    var daemon = testDaemon("bounded")
    let s = daemon.session(1, "work")
    let longLived = daemon.ask(s, "service", 4'u64 * GiB)
    check daemon.granted(longLived)
    daemon.recordPeak(s, "big", recent = 40'u64 * GiB)
    let big = daemon.ask(s, "big", 512'u64 * MiB)
    check not daemon.granted(big)
    let why = daemon.capRoomHeld[big]
    check "waiting for memory room" in why.message
    check "at most" in why.detail
    # Starved, so it is held, and nothing behind it takes memory.
    daemon.pass(MaxWait + 1000)
    check not daemon.granted(big)
    check daemon.backfillHeldId == big
    let small = daemon.ask(s, "small", 1'u64 * GiB)
    check not daemon.granted(small)
    # The bound: it starts with the room there is, and the queue moves.
    daemon.pass(MaxWait)
    check daemon.granted(big)
    check daemon.leases[big].memoryCap.capBytes == 28'u64 * GiB
    discard daemon.tryPromoteQueued()
    check daemon.granted(small)
    check daemon.granted(longLived)

  test "time that ends behind the load ceiling does not count":
    # Held for room only, and by the next pass the host is over its load
    # ceiling too, for a request of its own class's reservation as well as
    # for any other. Mutation: counting as soon as the ledger fits starts it
    # when the load falls, with the room it was waiting for still missing.
    for (className, reserved) in [("", 0'u64), ("ci", 24'u64 * GiB)]:
      let load = getTempDir() / ("rq-roomwait-load-" & $getCurrentProcessId())
      proc setLoad(daemon: var RunQuotaDaemon; text: string) =
        writeFile(load, text & " 0.00 0.00 1/100 4242\n")
        daemon.hostLoad.read = false
      writeFile(load, "0.00 0.00 0.00 1/100 4242\n")
      defer: removeFile(load)
      var daemon = testDaemon("ceiling" & className, ciReserves = reserved,
        loadFile = load)
      let s = daemon.session(1, "work", className)
      let service = daemon.ask(s, "service", 20'u64 * GiB)
      check daemon.granted(service)
      daemon.recordPeak(s, "big", breach = 20'u64 * GiB)
      let big = daemon.ask(s, "big", 512'u64 * MiB)
      check daemon.capRoomHeld.hasKey(big)
      daemon.setLoad("100000.00")
      daemon.pass(4 * MaxWait)
      check not daemon.capRoomHeld.hasKey(big)
      daemon.setLoad("0.00")
      daemon.pass(1000)
      check not daemon.granted(big)
      check daemon.capRoomHeld.hasKey(big)
      # Held for room at both ends: that counts, and ends.
      daemon.pass(2 * MaxWait)
      check daemon.granted(big)

  test "an hour behind CPU does not use the wait for room up":
    # All CPU is held for hours; the room is short as well. Once the CPU is
    # free, only the room is missing, and the bound begins there. Mutation:
    # counting from when it was queued starts it at once into 12 of the 20
    # GiB it is known to reach.
    var daemon = testDaemon("behind-cpu")
    let s = daemon.session(1, "work")
    let service = daemon.ask(s, "service", 20'u64 * GiB)
    let cpuHog = daemon.ask(s, "hog", 1'u64 * MiB, cpu = 15000)
    daemon.recordPeak(s, "big", breach = 20'u64 * GiB)
    let big = daemon.ask(s, "big", 512'u64 * MiB)
    daemon.pass(4 * MaxWait)
    check not daemon.granted(big)
    # Short of CPU, so that is what its queue reason names.
    check not daemon.capRoomHeld.hasKey(big)
    check "memory room" notin daemon.waitingDiagnostic(
      daemon.leases[big]).message
    daemon.releaseLease(leaseId(cpuHog))
    discard daemon.tryPromoteQueued()
    check not daemon.granted(big)
    check "waiting for memory room" in daemon.waitingDiagnostic(
      daemon.leases[big]).message
    # Nearly the whole bound, and it still waits; then it ends.
    daemon.pass(2 * MaxWait - 60_000)
    check not daemon.granted(big)
    daemon.pass(61_000)
    check daemon.granted(big)
    check daemon.granted(service)

  test "a queue that changes neither restarts the wait nor uses it up":
    # Room alone, then CPU short too, then room alone again: the first and
    # the third count, the second does not. Mutation: a wait that starts
    # again after each interruption does not end; one that counts the time
    # between ends too soon.
    var daemon = testDaemon("changing")
    let s = daemon.session(1, "work")
    discard daemon.ask(s, "service", 4'u64 * GiB)
    daemon.recordPeak(s, "big", recent = 40'u64 * GiB)
    let big = daemon.ask(s, "big", 512'u64 * MiB, cpu = 2000)
    # (Less than one max-wait, so it is not yet held for.)
    daemon.pass(MaxWait - 100_000)
    let cpuHog = daemon.ask(s, "hog", 1'u64 * MiB, cpu = 14000)
    check daemon.granted(cpuHog)
    daemon.pass(10 * MaxWait)
    check not daemon.granted(big)
    daemon.releaseLease(leaseId(cpuHog))
    discard daemon.tryPromoteQueued()
    daemon.pass(MaxWait)
    check not daemon.granted(big)
    daemon.pass(110_000)
    check daemon.granted(big)

  test "the bound never goes below the floor":
    # 512 MiB free and a floor of 1 GiB. Mutation: a bound that drops the
    # whole room rule starts the command into 512 MiB, the first defect.
    var daemon = testDaemon("floor")
    let s = daemon.session(1, "work")
    let most = daemon.ask(s, "service", Budget - 512'u64 * MiB)
    daemon.recordPeak(s, "big", recent = 40'u64 * GiB)
    let big = daemon.ask(s, "big", 128'u64 * MiB)
    daemon.pass(10 * MaxWait)
    check not daemon.granted(big)
    daemon.releaseLease(leaseId(most))
    discard daemon.tryPromoteQueued()
    check daemon.granted(big)

  test "work behind it does not take the room it waits for":
    # It needs 20 of 32 GiB and 16 are held: 16 are free, but only 12 may
    # go to work behind it. Mutation: counting its 512 MiB reservation
    # instead of the room in `fitsBackfillRoom` grants the 13 GiB request,
    # and the room does not form when the first lease ends.
    var daemon = testDaemon("backfill")
    let s = daemon.session(1, "work")
    let first = daemon.ask(s, "service", 16'u64 * GiB)
    daemon.recordPeak(s, "big", breach = 20'u64 * GiB)
    let big = daemon.ask(s, "big", 512'u64 * MiB)
    daemon.pass(MaxWait + 1000)
    check daemon.backfillHeldId == big
    let tooMuch = daemon.ask(s, "wide", 13'u64 * GiB)
    check not daemon.granted(tooMuch)
    let fits = daemon.ask(s, "small", 8'u64 * GiB)
    check daemon.granted(fits)
    check not daemon.granted(big)
    daemon.releaseLease(leaseId(first))
    discard daemon.tryPromoteQueued()
    check daemon.granted(big)

  test "the waiting message names the way out in the launcher's own words":
    # The short message, not only the detail, says how to be judged by a
    # stated peak, with the flag of the command that is waiting; a request
    # that stated one is not told to. Mutation: the hint only in the detail
    # fails the message checks; one fixed wording fails the launcher
    # checks; a hint for a stated peak fails the last.
    for (launcher, flag) in [
        ("runquota run", "runquota run --expect-mem SIZE"),
        ("runquota jobserver", "runquota jobserver --expect-mem SIZE"),
        ("runquota acquire", "state its expected peak with the request"),
        ("a build tool", "state its expected peak with the request")]:
      checkpoint launcher
      var daemon = testDaemon("wayout")
      let s = daemon.session(1, launcher)
      discard daemon.ask(s, "service", 31'u64 * GiB + 512'u64 * MiB)
      let fresh = daemon.ask(s, "fresh", 64'u64 * MiB)
      check not daemon.granted(fresh)
      let why = daemon.capRoomHeld[fresh]
      check why.message.startsWith("waiting for memory room: ")
      check flag in why.message
      check flag in why.detail
    var daemon = testDaemon("stated")
    let s = daemon.session(1, "runquota run")
    discard daemon.ask(s, "service", 31'u64 * GiB + 512'u64 * MiB)
    let stated = daemon.ask(s, "stated", 64'u64 * MiB)
    daemon.leases[stated].expectedMemoryBytes = 2'u64 * GiB
    daemon.pass(1)
    check not daemon.granted(stated)
    let why = daemon.capRoomHeld[stated]
    check "--expect-mem" notin why.message
    check "--expect-mem" notin why.detail
    check "judged by the peak it stated" in why.detail

for root in scratchRoots:
  removeDir(root)
