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
## * a recorded peak holds a request for at most two `admission.max-wait`
##   from when it was queued (one until it is starved, one held). Then it
##   starts with the room there is, down to the floor, and its queue reason
##   says so beforehand;
## * while it is held, work behind it does not take the room it waits for.
##
## Each case names the change to the daemon that makes it fail.
##
## NO MOCKS: a real `RunQuotaDaemon` object; leases are made and released
## through the daemon's own procedures, as its request handlers do. Time is
## moved by dating a queued request back, not by sleeping.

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

proc testDaemon(tag: string; ciReserves = 0'u64): RunQuotaDaemon =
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
         memory: uint64): uint64 =
  var reason = ""
  let resources = resourceVector(milliCpu(1000), bytes(memory))
  doAssert daemon.possible(resources, "?", reason,
    daemon.sessionClass(session)), reason
  let lease = daemon.createQueuedLease(session, 1'u64, "t", key, resources,
    priorityNormal, leasePurposeWork)
  discard daemon.tryPromoteQueued()
  lease.id.value

proc granted(daemon: RunQuotaDaemon; id: uint64): bool =
  daemon.leases.hasKey(id) and daemon.leases[id].state.isResourceActive

proc waitedSince(daemon: var RunQuotaDaemon; id: uint64; millis: int64) =
  ## As if `id` had been queued `millis` ago; then a pass.
  daemon.leases[id].queuedAtMillis = monoMillis() - millis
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
    daemon.waitedSince(big, MaxWait + 1000)
    check not daemon.granted(big)
    check daemon.backfillHeldId == big
    let small = daemon.ask(s, "small", 1'u64 * GiB)
    check not daemon.granted(small)
    # The bound: it starts with the room there is, and the queue moves.
    daemon.waitedSince(big, 2 * MaxWait)
    check daemon.granted(big)
    check daemon.leases[big].memoryCap.capBytes == 28'u64 * GiB
    discard daemon.tryPromoteQueued()
    check daemon.granted(small)
    check daemon.granted(longLived)

  test "the bound never goes below the floor":
    # 512 MiB free and a floor of 1 GiB. Mutation: a bound that drops the
    # whole room rule starts the command into 512 MiB, the first defect.
    var daemon = testDaemon("floor")
    let s = daemon.session(1, "work")
    let most = daemon.ask(s, "service", Budget - 512'u64 * MiB)
    daemon.recordPeak(s, "big", recent = 40'u64 * GiB)
    let big = daemon.ask(s, "big", 128'u64 * MiB)
    daemon.waitedSince(big, 10 * MaxWait)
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
    daemon.waitedSince(big, MaxWait + 1000)
    check daemon.backfillHeldId == big
    let tooMuch = daemon.ask(s, "wide", 13'u64 * GiB)
    check not daemon.granted(tooMuch)
    let fits = daemon.ask(s, "small", 8'u64 * GiB)
    check daemon.granted(fits)
    check not daemon.granted(big)
    daemon.releaseLease(leaseId(first))
    discard daemon.tryPromoteQueued()
    check daemon.granted(big)

for root in scratchRoots:
  removeDir(root)
