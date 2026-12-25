## The host-load ceiling over every admission grant, on the daemon's own
## admission pass.
##
## WHY IT EXISTS. The CPU pressure gate delays grants but never bounds them:
## below its pressure floor it grants without reading its signal, and its
## no-starvation timer lets a request past it after `pressure-max-hold`
## whatever the reading. On a host whose load is several times its
## processors both escapes keep granting. The ceiling is the bound: while the
## one-minute load is above `admission.load-limit` x the logical processors,
## no new host lease is granted.
##
## WHAT IS GUARDED, each with the change that breaks it:
##
## 1. ABOVE THE CEILING THE FLOOR GRANTS NOTHING: with nothing charged (so
##    below the pressure floor) and the CPU gate closed, a fitting request
##    waits, says `waiting on host load (<load1> > <limit_load>)`, and is
##    granted at once when the load falls to the limit. Mutation: making
##    `hostLoadCeilingHolds` return false grants it at once.
## 2. ABOVE THE CEILING THE TIMER GRANTS NOTHING: a request the closed CPU
##    gate holds, whose `pressure-max-hold` has run out, is not granted while
##    the load stays above the limit, and no timer grant is counted; below
##    it, it goes past the gate on the timer as before (the negative
##    control). Same mutation.
## 3. A CLASS RESERVATION WAITS TOO: a request within its class's unused
##    reservation is held above the ceiling and granted below it. Mutation:
##    dropping the check from the reserved pass.
## 4. A SUB-LEASE IS NOT HELD: its CPU is its parent's, already charged.
##    Mutation: applying the ceiling to `promoteQueuedSubLeases`.
## 5. NO LEASE IS WIDENED above the ceiling, and it is widened below it.
##    Mutation: dropping the check from `widenIntoFreeSlots`.
##    A RECLAIMED GRANT WAITS TOO: a request that fits only the CPU a
##    running lease's tail is predicted to leave free is held above the
##    ceiling and granted, reclaimed, below it. Mutation: applying the
##    ceiling to requests that fit the ledger only.
##    `last_reclaim_decision` THEN SAYS WHAT HELD IT, the ceiling or the I/O
##    gate, beside the predicted figures, and drops that once it is granted.
##    Mutation: leaving the predicted figures alone, which reads as if
##    nothing had held the request.
## 6. `"off"` APPLIES NOTHING, AND AN UNREADABLE LOAD HOLDS NOTHING (and is
##    reported unavailable, with the reason).
## 7. COST: a pass with nothing to grant reads no load, and the load is
##    read at most every 500 ms.
## 8. THE STATUS reports `admission_prediction.load_limit` with every field
##    `runquota status --json` documents.
## 9. THE PURE PARTS: the `/proc/loadavg` parser, the strict comparison (at
##    the limit exactly it admits: no hysteresis), the Windows sample and its
##    damped average, and the `load-limit` spelling.
##
## NO MOCKS: a real `RunQuotaDaemon` built by `initDaemon`, driven through
## its own procedures as the request handlers drive it. The load and the CPU
## pressure are read from scratch files in their kernel formats through the
## daemon's supported overrides (`loadFile`, `cpuPressureFile`), so the test
## never reads the shared host's own load, and the figures change on cue.

import std/[cpuinfo, json, math, options, os, sets, strutils, tables,
  unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/host_config
import runquota_ipc
import runquota_protocol

const
  MiB = 1024'u64 * 1024'u64
  GiB = 1024'u64 * MiB
  Limit = 1.5

let processors = max(1, countProcessors())
let limitLoadNow = Limit * float64(processors)

var scratchRoots: seq[string] = @[]

proc writeAtomic(path, text: string) =
  writeFile(path & ".tmp", text)
  moveFile(path & ".tmp", path)

proc writeLoad(root: string; load: float64) =
  ## `/proc/loadavg`'s format; only the first field is read.
  writeAtomic(root / "load", formatFloat(load, ffDecimal, 2) &
    " 0.00 0.00 1/100 4242\n")

proc writePressure(root: string; pct: float64) =
  writeAtomic(root / "cpu", "some avg10=" & formatFloat(pct, ffDecimal, 2) &
    " avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")

proc reread(daemon: var RunQuotaDaemon) =
  ## The next pass reads both files afresh, as it would 500 ms later.
  daemon.hostLoad.read = false
  daemon.cpuPressure.read = false

proc testDaemon(tag: string; limit = Limit; maxHoldMillis = 3_600_000'i64;
                reservations: openArray[(string, ClassReservation)] = []):
    (RunQuotaDaemon, string) =
  ## An 8-slot ledger with ample memory, a pressure floor of two slots, the
  ## CPU pressure read from `root/cpu` and the load from `root/load`.
  let root = getTempDir() / ("rq-load-ceiling-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  scratchRoots.add(root)
  var table = initOrderedTable[string, ClassReservation]()
  for (name, r) in reservations:
    table[name] = r
  let daemon = initDaemon(DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(8000),
    memoryBytes: bytes(64'u64 * GiB),
    ioSlots: 64'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    pressureSource: pressureSourceUnavailable,
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.db",
    admissionMaxWaitMillis: 3_600_000'i64,
    reservations: table,
    pressureHighPct: DefaultPressureHighPct,
    pressureLowPct: DefaultPressureLowPct,
    pressureFloorMilli: 2000'u32,
    pressureMaxHoldMillis: maxHoldMillis,
    pressureHoldGrantsLimit: 4'u32,
    cpuPressureFile: root / "cpu",
    loadLimit: limit,
    loadFile: root / "load"))
  (daemon, root)

proc session(daemon: var RunQuotaDaemon; id: uint64; group: string;
             className = ""): SessionId =
  let key = daemon.joinSessionGroup(PeerIdentity(),
    SessionGroupDeclaration(name: group, priority: sessionPriorityNormal,
      className: className))
  daemon.sessions[id] = SessionRow(id: sessionId(id), name: group,
    groupKey: key)
  sessionId(id)

proc ask(daemon: var RunQuotaDaemon; session: SessionId;
         cpu: uint32): uint64 =
  ## Queue one request and run the admission pass, as a request handler
  ## does. Returns the lease id.
  let lease = daemon.createQueuedLease(session, 1'u64, "t", "",
    resourceVector(milliCpu(cpu), bytes(128'u64 * MiB)), priorityNormal,
    leasePurposeWork)
  discard daemon.tryPromoteQueued()
  lease.id.value

proc askSub(daemon: var RunQuotaDaemon; parent: uint64; cpu: uint32): uint64 =
  ## Queue a sub-lease of `parent` the way the `RequestSubLease` handler
  ## does, and run the admission pass.
  let id = daemon.nextLeaseId
  inc daemon.nextLeaseId
  let order = daemon.nextQueueOrder
  inc daemon.nextQueueOrder
  let parentRow = daemon.leases[parent]
  var resources = resourceVector(milliCpu(cpu), bytes(16'u64 * MiB))
  resources.machineId = parentRow.resources.machineId
  daemon.leases[id] = LeaseRow(id: leaseId(id),
    sessionId: parentRow.sessionId, label: "sub", resources: resources,
    priority: parentRow.priority, purpose: leasePurposeWork,
    queueOrder: order, state: leaseStateQueued, peer: parentRow.peer,
    finish: cancelled(), finishDiagnostic: okDiagnostic(),
    queueDiagnostic: okDiagnostic(), groupKey: parentRow.groupKey,
    queuedAtMillis: monoMillis(), parentLeaseId: parent,
    subCpuMinMilli: cpu)
  discard daemon.tryPromoteQueued()
  id

proc granted(daemon: RunQuotaDaemon; id: uint64): bool =
  daemon.leases.hasKey(id) and daemon.leases[id].state.isResourceActive

proc diagnosticOf(daemon: RunQuotaDaemon; id: uint64): string =
  daemon.leases[id].queueDiagnostic.message

proc hostLoadDiagnostic(load: float64): string =
  "waiting on host load (" & formatFloat(load, ffDecimal, 2) & " > " &
    formatFloat(limitLoadNow, ffDecimal, 2) & ")"

proc loadLimitStatus(daemon: RunQuotaDaemon): JsonNode =
  parseJson(daemon.admissionPredictionJson())["load_limit"]

let above = limitLoadNow + 50.0
  ## Well above the ceiling on any host this runs on.
let below = 0.5

suite "the host-load ceiling holds every new host lease":
  test "above the ceiling the pressure floor grants nothing":
    var (daemon, root) = testDaemon("floor")
    writePressure(root, 50.0)
    writeLoad(root, above)
    let s = daemon.session(1, "a")
    # Nothing is charged, so the request is below the pressure floor: the
    # CPU gate alone would grant it at once.
    let held = daemon.ask(s, 1000)
    check not daemon.granted(held)
    check daemon.diagnosticOf(held) == hostLoadDiagnostic(above)
    check held in daemon.loadHeldIds
    check daemon.hostLoad.holding
    check daemon.hostLoad.passesHeld == 1'u64
    # It stays held, pass after pass, while the load stays above.
    for _ in 1 .. 3:
      daemon.reread()
      discard daemon.tryPromoteQueued()
      check not daemon.granted(held)
    check daemon.hostLoad.passesHeld == 4'u64
    # At the limit exactly it admits: no hysteresis.
    writeLoad(root, limitLoadNow)
    daemon.reread()
    discard daemon.tryPromoteQueued()
    check daemon.granted(held)
    check not daemon.hostLoad.holding
    check daemon.loadHeldIds.len == 0

  test "above the ceiling the gate's timer grants nothing; below it, it does":
    var (daemon, root) = testDaemon("timer")
    writePressure(root, 50.0)
    writeLoad(root, below)
    let s = daemon.session(1, "a")
    # Below the ceiling, as before: the first lease is granted within the
    # floor, the second (3 slots charged, above the floor of 2) is held by
    # the closed CPU gate.
    let running = daemon.ask(s, 3000)
    check daemon.granted(running)
    let gated = daemon.ask(s, 1000)
    check not daemon.granted(gated)
    check daemon.diagnosticOf(gated) == "waiting on CPU pressure"
    # Its hold runs out, but the load is now above the ceiling: the timer
    # lets nothing through, however many passes run.
    daemon.config.pressureMaxHoldMillis = 0'i64
    writeLoad(root, above)
    for _ in 1 .. 4:
      daemon.reread()
      discard daemon.tryPromoteQueued()
      check not daemon.granted(gated)
      check daemon.diagnosticOf(gated) == hostLoadDiagnostic(above)
    check daemon.gateTimerGrants == 0'u64
    check daemon.gateTimerGrantTimes.len == 0
    # NEGATIVE CONTROL: below the ceiling the gate and its timer behave
    # exactly as they did: the request goes past the closed gate on its
    # timer, at its minimum, and is marked so.
    writeLoad(root, below)
    daemon.reread()
    discard daemon.tryPromoteQueued()
    check daemon.granted(gated)
    check daemon.gateTimerGrants == 1'u64
    check daemon.leases[gated].grantedOnGateTimer

  test "below the ceiling the floor grants as before (negative control)":
    var (daemon, root) = testDaemon("control")
    writePressure(root, 50.0)
    writeLoad(root, below)
    let s = daemon.session(1, "a")
    let first = daemon.ask(s, 1000)
    check daemon.granted(first)
    check not daemon.hostLoad.holding
    check daemon.hostLoad.passesHeld == 0'u64
    check daemon.hostLoad.lastSample.available
    check daemon.hostLoad.lastSample.load1 == below

  test "a request within its class's reservation waits too":
    var (daemon, root) = testDaemon("class", reservations = [
      ("ci", ClassReservation(cpuMilli: 2000'u64, memoryBytes: 0'u64,
        lend: true))])
    writePressure(root, 0.0)
    writeLoad(root, above)
    let s = daemon.session(1, "ci-group", className = "ci")
    let reserved = daemon.ask(s, 1000)
    check not daemon.granted(reserved)
    check daemon.diagnosticOf(reserved) == hostLoadDiagnostic(above)
    check reserved in daemon.loadHeldIds
    writeLoad(root, below)
    daemon.reread()
    discard daemon.tryPromoteQueued()
    check daemon.granted(reserved)

  test "a sub-lease is granted above the ceiling":
    var (daemon, root) = testDaemon("sub")
    writePressure(root, 0.0)
    writeLoad(root, below)
    let s = daemon.session(1, "a")
    let parent = daemon.ask(s, 3000)
    check daemon.granted(parent)
    writeLoad(root, above)
    daemon.reread()
    # A new host lease waits ...
    let host = daemon.ask(s, 1000)
    check not daemon.granted(host)
    # ... but a sub-lease, carved from the parent's charged width, does not.
    let sub = daemon.askSub(parent, 1000)
    check daemon.granted(sub)
    check sub notin daemon.loadHeldIds
    check not daemon.granted(host)

  test "no lease is widened above the ceiling":
    var (daemon, root) = testDaemon("widen")
    writePressure(root, 0.0)
    writeLoad(root, below)
    let s = daemon.session(1, "a")
    let id = daemon.ask(s, 1000)
    check daemon.granted(id)
    var lease = daemon.leases[id]
    lease.resizable = true
    lease.growWantedMilli = 4000'u32
    daemon.leases[id] = lease
    writeLoad(root, above)
    daemon.reread()
    discard daemon.tryPromoteQueued()
    check daemon.leases[id].cpuTargetMilli == 1000'u32
    check daemon.hostLoad.holding
    writeLoad(root, below)
    daemon.reread()
    discard daemon.tryPromoteQueued()
    check daemon.leases[id].cpuTargetMilli == 4000'u32
    check not daemon.hostLoad.holding

  test "a reclaimed grant waits above the ceiling":
    var (daemon, root) = testDaemon("reclaim")
    writePressure(root, 0.0)
    writeLoad(root, below)
    writeAtomic(root / "busy", "0\n")
    daemon.config.predictiveAdmission = true
    daemon.config.admissionHorizonMillis = 1_000'i64
    daemon.config.hostBusyFile = root / "busy"
    let s = daemon.session(1, "a")
    # The whole ledger, held by a lease that says it now needs one CPU.
    let wide = daemon.ask(s, 8000)
    check daemon.granted(wide)
    var row = daemon.leases[wide]
    row.plan = @[LeasePlanPhase(cpuMilli: 1000, expectedMillis: 0)]
    row.planDeclaredAtMillis = monoMillis()
    daemon.leases[wide] = row
    writeLoad(root, above)
    daemon.reread()
    let tail = daemon.ask(s, 1000)
    row = daemon.leases[tail]
    row.acceptsReclaimed = true
    daemon.leases[tail] = row
    for _ in 1 .. 3:
      daemon.reread()
      discard daemon.tryPromoteQueued()
      check not daemon.granted(tail)
      check tail in daemon.loadHeldIds
      check daemon.diagnosticOf(tail) == hostLoadDiagnostic(above)
    check daemon.reclaimedGranted == 0
    # THE CONTROL: only the ceiling held it. Below the limit the same
    # request, with the ledger still full, is granted into the tail.
    writeLoad(root, below)
    daemon.reread()
    discard daemon.tryPromoteQueued()
    check daemon.granted(tail)
    check daemon.leases[tail].reclaimed
    check daemon.reclaimedGranted == 1

  test "the last reclaim decision names what held the request":
    proc lastDecision(daemon: RunQuotaDaemon): string =
      parseJson(daemon.admissionPredictionJson())[
        "last_reclaim_decision"].getStr
    var (daemon, root) = testDaemon("decision")
    writePressure(root, 0.0)
    writeLoad(root, below)
    writeAtomic(root / "busy", "0\n")
    daemon.config.predictiveAdmission = true
    daemon.config.admissionHorizonMillis = 1_000'i64
    daemon.config.hostBusyFile = root / "busy"
    daemon.config.ioPressureOn = true
    daemon.config.ioPressureHighPct = DefaultIoPressureHighPct
    daemon.config.ioPressureLowPct = DefaultIoPressureLowPct
    daemon.ioPressureReader = initIoPressureReader(root / "io")
    proc writeIo(pct: float64) =
      writeAtomic(root / "io", "some avg10=" & formatFloat(pct, ffDecimal, 2) &
        " avg60=0.00 avg300=0.00 total=0\n" & "full avg10=" &
        formatFloat(pct, ffDecimal, 2) & " avg60=0.00 avg300=0.00 total=0\n")
    writeIo(95.0)
    let s = daemon.session(1, "a")
    let wide = daemon.ask(s, 8000)
    check daemon.granted(wide)
    var row = daemon.leases[wide]
    row.plan = @[LeasePlanPhase(cpuMilli: 1000, expectedMillis: 0)]
    row.planDeclaredAtMillis = monoMillis()
    daemon.leases[wide] = row
    let tail = daemon.ask(s, 1000)
    row = daemon.leases[tail]
    row.acceptsReclaimed = true
    row.effectiveIoClass = ioHeavy
    daemon.leases[tail] = row
    # The CPU is predicted free each time; what holds the request differs.
    let figures = "lease " & $tail & ": minimum 1000m, predicted free 7000m"
    # Above the ceiling, which is judged before the I/O gate.
    writeLoad(root, above)
    for _ in 1 .. 2:
      daemon.reread()
      discard daemon.tryPromoteQueued()
      check not daemon.granted(tail)
      checkpoint daemon.lastDecision()
      check daemon.lastDecision().startsWith(figures)
      check daemon.lastDecision().endsWith("; not granted: " &
        hostLoadDiagnostic(above))
    # Below it, the saturated disk holds the io-heavy request.
    writeLoad(root, below)
    daemon.reread()
    daemon.ioPressure.read = false
    discard daemon.tryPromoteQueued()
    check not daemon.granted(tail)
    checkpoint daemon.lastDecision()
    check daemon.lastDecision().startsWith(figures)
    check daemon.lastDecision().endsWith(
      "; not granted: waiting on I/O pressure")
    # With nothing left to hold it, it is granted and the text says so.
    writeIo(0.0)
    daemon.reread()
    daemon.ioPressure.read = false
    discard daemon.tryPromoteQueued()
    check daemon.granted(tail)
    check daemon.leases[tail].reclaimed
    checkpoint daemon.lastDecision()
    check daemon.lastDecision().startsWith(figures)
    check "not granted" notin daemon.lastDecision()

  test "\"off\" applies no ceiling, and an unreadable load holds nothing":
    var (offDaemon, offRoot) = testDaemon("off", limit = LoadLimitOff)
    writePressure(offRoot, 0.0)
    writeLoad(offRoot, above)
    let s = offDaemon.session(1, "a")
    check offDaemon.granted(offDaemon.ask(s, 1000))
    # Off reads nothing at all.
    check not offDaemon.hostLoad.read
    let offStatus = offDaemon.loadLimitStatus()
    check offStatus["limit_x"].getStr() == "off"
    check offStatus["limit_load"].kind == JNull
    check not offStatus["available"].getBool()

    var (missing, missingRoot) = testDaemon("unreadable")
    writePressure(missingRoot, 0.0)
    let m = missing.session(1, "a")
    check missing.granted(missing.ask(m, 1000))
    check missing.hostLoad.read
    check not missing.hostLoad.lastSample.available
    let status = missing.loadLimitStatus()
    check not status["available"].getBool()
    check status["load1"].kind == JNull
    check "cannot read" in status["detail"].getStr()
    check not status["holding"].getBool()

  test "a pass with nothing to grant reads nothing; reads are rate limited":
    var (daemon, root) = testDaemon("cost")
    writePressure(root, 0.0)
    writeLoad(root, above)
    discard daemon.tryPromoteQueued()
    check not daemon.hostLoad.read
    let s = daemon.session(1, "a")
    writeLoad(root, below)
    let big = daemon.ask(s, 8000)
    check daemon.granted(big)
    check daemon.hostLoad.read
    # A request that does not fit the ledger is not one the pass would
    # grant: nothing is read for it.
    daemon.hostLoad.read = false
    writeLoad(root, above)
    let waits = daemon.ask(s, 1000)
    check not daemon.granted(waits)
    check not daemon.hostLoad.read
    check daemon.loadHeldIds.len == 0
    # Once it fits, the load is read, and found above the ceiling.
    daemon.releaseLease(leaseId(big))
    discard daemon.tryPromoteQueued()
    check daemon.hostLoad.read
    check not daemon.granted(waits)
    check waits in daemon.loadHeldIds
    # Within 500 ms the reading is not taken again: a lower load written
    # now is not seen by the next pass.
    let readAt = daemon.hostLoad.lastReadMillis
    writeLoad(root, below)
    discard daemon.tryPromoteQueued()
    check daemon.hostLoad.lastReadMillis == readAt
    check not daemon.granted(waits)

  test "the status reports every field of load_limit":
    var (daemon, root) = testDaemon("status")
    writePressure(root, 0.0)
    writeLoad(root, above)
    let s = daemon.session(1, "a")
    let held = daemon.ask(s, 1000)
    let status = daemon.loadLimitStatus()
    check status["source"].getStr() == root / "load"
    check status["available"].getBool()
    check status["detail"].getStr() == ""
    check abs(status["load1"].getFloat() - above) < 0.01
    check status["logical_processors"].getInt() == processors
    check status["limit_x"].getFloat() == Limit
    check abs(status["limit_load"].getFloat() - limitLoadNow) < 1e-9
    check status["holding"].getBool()
    check status["held"].getInt() == 1
    check status["held_leases"].getElems().len == 1
    check status["held_leases"][0].getBiggestInt() == BiggestInt(held)
    check status["passes_held"].getInt() == 1
    for key in ["source", "available", "detail", "load1",
        "logical_processors", "limit_x", "limit_load", "holding", "held",
        "held_leases", "passes_held"]:
      check status.hasKey(key)
    check status.len == 11

suite "the host-load signal and limit":
  test "the /proc/loadavg format":
    check parseLoadAvg("1.25 0.80 0.40 2/345 6789\n").load1 == 1.25
    check parseLoadAvg("300\n").available
    for bad in ["", "   ", "high 1 2", "-1 0 0", "nan 0 0", "inf 0 0"]:
      check not parseLoadAvg(bad).available

  test "strictly above the limit, never at it":
    check not ceilingExceeded(48.0, 1.5, 32)
    check ceilingExceeded(48.01, 1.5, 32)
    check not ceilingExceeded(1.0e6, LoadLimitOff, 32)
    check limitLoad(3.0, 32) == 96.0

  test "the Windows sample and its damped average":
    # 2 threads waiting, half of 8 processors busy: 6.
    check windowsLoadSample(2.0, 50.0, 8) == 6.0
    check windowsLoadSample(-1.0, 150.0, 4) == 4.0
    # One time constant moves the average 1 - 1/e of the way.
    let moved = dampedLoad(0.0, 10.0, 60.0)
    check abs(moved - 10.0 * (1.0 - exp(-1.0))) < 1e-9
    check dampedLoad(5.0, 100.0, 0.0) == 5.0
    var average = 0.0
    for _ in 1 .. 1200:
      average = dampedLoad(average, 32.0, 0.5)
    check abs(average - 32.0) < 0.01

  test "the load-limit spelling":
    var limit = -1.0
    check parseLoadLimit("1.5", limit) and limit == 1.5
    check parseLoadLimit("3", limit) and limit == 3.0
    check parseLoadLimit("0.1", limit) and limit == 0.1
    check parseLoadLimit("1000", limit) and limit == 1000.0
    check parseLoadLimit("off", limit) and limit == LoadLimitOff
    for bad in ["", "0", "0.05", "1000.5", "-1", "1e2", "inf", ".5", "1.",
        "1.2.3", "on", "1,5", " "]:
      check not parseLoadLimit(bad, limit)

for root in scratchRoots:
  removeDir(root)
