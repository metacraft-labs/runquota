## The memory-pressure gate on the daemon's own admission pass: what it
## holds, what it never holds, its max hold, its opening window, and that
## the starvation rule beside it is unchanged.
##
## WHY IN-PROCESS. The gate's times are the decided defaults (min-hold
## 30 s, max-hold 300 s, open step 10 s); a real daemon would need minutes
## to show them. Here the gate's own timestamps are moved back instead
## (`passMinHold`, `passMaxHold`, `passOpenStep`, `passOpeningWindow`),
## exactly as the time passing would, and a request's wait is aged the same
## way (`age`). The wait lines and the status through a real daemon are
## `tests/integration/t_memory_pressure_gate`; the state machine alone is
## `t_memory_pressure`.
##
## WHAT IS GUARDED, each with the mutation that turns it red:
##
## 1. THE MAX HOLD LETS THE OLDEST REQUEST THROUGH, not a smaller one
##    that came later and goes first in the admission order, and its window
##    starts again with that grant. Mutations: the max hold lets a smaller
##    later request through; the window does not restart.
## 2. AN OLDEST REQUEST THAT DOES NOT FIT LETS NOTHING ELSE THROUGH.
##    Mutation: the max hold passes the first request that fits.
## 3. THE STARVATION RULE IS UNCHANGED: the same sequence with the gate
##    on and off. While the gate is closed nothing is granted, the starved
##    request is still the hold (it waits for capacity, not for the gate),
##    and its waiting time counts on; once the gate opens, what is granted
##    and what is held are what they are without the gate. Mutations: the
##    gate judging a request before the ledger does (the starved request
##    that does not fit is then never the hold while closed); restarting a
##    held request's wait; backfill granted past the closed gate.
## 4. THE OPENING WINDOW: one grant per step, the next request waiting
##    with `waiting on memory pressure (opened NNs ago: one grant per
##    10s)`; past the window, everything that fits; a rise above high closes
##    the gate at once. Mutations: the opening window ignored; closing that
##    waits for min-hold.
## 5. THE CLASS-RESERVED PASS IS HELD TOO. Mutation: dropping the gate from
##    the reserved pass grants the request there.
## 6. A SUB-LEASE OF A RUNNING LEASE IS NOT HELD. Mutation: applying the
##    gate in `promoteQueuedSubLeases`.
## 7. OFF, NOTHING IS READ OR HELD and the status member is `null`.
##    Mutation: reading the signal regardless of the measurement.
##
## NO MOCKS: a real `RunQuotaDaemon` built by `initDaemon`, driven through
## its own procedures as the request handlers drive it. The memory, CPU
## pressure and load signals are scratch files in their kernel formats,
## read through the daemon's supported overrides.

import std/[os, strutils, tables, unittest]

import runquota_admission
import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/host_config
import runquota_ipc
import runquota_protocol

const
  MiB = 1024'u64 * 1024'u64
  GiB = 1024'u64 * MiB
  MaxWaitMillis = 60_000'i64
  ClosedLine = "waiting on memory pressure (full 80% > 40%)"
  NextLine = "waiting on memory pressure (next request in 300s)"
  OpeningPrefix = "waiting on memory pressure (opened "
  OpeningSuffix = "s ago: one grant per 10s)"

var scratchRoots: seq[string] = @[]

proc isOpeningLine(line: string): bool =
  ## The opening window's wait line, whatever whole number of seconds has
  ## passed since the gate opened (the passes move the gate's clock).
  if not (line.startsWith(OpeningPrefix) and line.endsWith(OpeningSuffix)):
    return false
  let secs = line[OpeningPrefix.len ..< line.len - OpeningSuffix.len]
  secs.len > 0 and secs.allCharsInSet({'0'..'9'})

proc writeAtomic(path, text: string) =
  writeFile(path & ".tmp", text)
  moveFile(path & ".tmp", path)

proc writeMemoryPsi(root: string; full: float64) =
  ## `/proc/pressure/memory`'s format. The `some` line is far from the
  ## `full` one, so a gate that read the wrong line would decide otherwise.
  writeAtomic(root / "memory", "some avg10=" &
    formatFloat(100.0 - full, ffDecimal, 2) &
    " avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=" & formatFloat(full, ffDecimal, 2) &
    " avg60=0.00 avg300=0.00 total=0\n")

proc reread(daemon: var RunQuotaDaemon) =
  ## The next pass reads the memory signal afresh, as it would 500 ms later.
  daemon.memoryPressure.read = false

proc passMinHold(daemon: var RunQuotaDaemon) =
  ## The gate has been closed for `memory-pressure-min-hold`.
  daemon.memoryPressure.closedAtMillis -=
    daemon.config.memoryPressureMinHoldMillis

proc passMaxHold(daemon: var RunQuotaDaemon) =
  ## The max-hold window has run.
  daemon.memoryPressure.maxHoldFromMillis -=
    daemon.config.memoryPressureMaxHoldMillis

proc passOpenStep(daemon: var RunQuotaDaemon) =
  ## A `memory-pressure-open-step` since the opening window's last grant.
  daemon.memoryPressure.openGrantAtMillis -=
    daemon.config.memoryPressureOpenStepMillis

proc passOpeningWindow(daemon: var RunQuotaDaemon) =
  ## `memory-pressure-min-hold` since the gate opened: the window is over.
  daemon.memoryPressure.openedAtMillis -=
    daemon.config.memoryPressureMinHoldMillis

proc age(daemon: var RunQuotaDaemon; id: uint64; millis: int64) =
  ## The request has waited `millis` longer.
  var row = daemon.leases[id]
  row.queuedAtMillis -= millis
  daemon.leases[id] = row

proc testDaemon(tag: string; memoryOn = true;
                reservations: openArray[(string, ClassReservation)] = []):
    (RunQuotaDaemon, string) =
  ## An 8-slot ledger with ample memory; the memory signal from
  ## `root/memory` (zero until a case writes it), the CPU pressure and the
  ## load from zero files. The gate's times are the decided defaults.
  let root = getTempDir() / ("rq-memory-gate-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  scratchRoots.add(root)
  writeMemoryPsi(root, 0.0)
  writeAtomic(root / "cpu", "some avg10=0.00 avg60=0.00 avg300=0.00 " &
    "total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
  writeAtomic(root / "load", "0.00 0.00 0.00 1/100 4242\n")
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
    admissionMaxWaitMillis: MaxWaitMillis,
    admissionOrder: @DefaultAdmissionOrder,
    reservations: table,
    pressureHighPct: DefaultPressureHighPct,
    pressureLowPct: DefaultPressureLowPct,
    pressureFloorMilli: 2000'u32,
    pressureMaxHoldMillis: 3_600_000'i64,
    pressureHoldGrantsLimit: 4'u32,
    cpuPressureFile: root / "cpu",
    loadFile: root / "load",
    memoryPressureOn: memoryOn,
    memoryPsiFile: root / "memory",
    memoryPressureHighPct: DefaultMemoryPressureHighPct,
    memoryPressureLowPct: DefaultMemoryPressureLowPct,
    memoryPressureMinHoldMillis: DefaultMemoryPressureMinHoldMillis,
    memoryPressureMaxHoldMillis: DefaultMemoryPressureMaxHoldMillis,
    memoryPressureOpenStepMillis: DefaultMemoryPressureOpenStepMillis))
  (daemon, root)

proc session(daemon: var RunQuotaDaemon; id: uint64; group: string;
             priority = sessionPriorityNormal; className = ""): SessionId =
  let key = daemon.joinSessionGroup(PeerIdentity(),
    SessionGroupDeclaration(name: group, priority: priority,
      priorityPresent: true, className: className))
  daemon.sessions[id] = SessionRow(id: sessionId(id), name: group,
    groupKey: key)
  sessionId(id)

proc ask(daemon: var RunQuotaDaemon; session: SessionId;
         cpu: uint32; memory = 128'u64 * MiB): uint64 =
  ## Queue one request and run the admission pass, as a request handler
  ## does. Returns the lease id.
  let lease = daemon.createQueuedLease(session, 1'u64, "t", "",
    resourceVector(milliCpu(cpu), bytes(memory)), priorityNormal,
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

suite "the memory-pressure gate's max hold":
  test "the oldest goes through, not a smaller later one; the window restarts":
    var (daemon, root) = testDaemon("maxhold")
    let normal = daemon.session(1, "a")
    # A group that goes FIRST in the admission order: its request is
    # smaller and later, and would be tried first. Both fit the ledger
    # throughout (2000 + 4000 + 1000 of 8000), so only the gate holds them.
    let urgent = daemon.session(2, "b", priority = sessionPriorityUrgent)
    let holder = daemon.ask(normal, 2000)
    check daemon.granted(holder)
    writeMemoryPsi(root, 80.0)
    daemon.reread()
    let big = daemon.ask(normal, 4000)
    check daemon.memoryPressure.closed
    check not daemon.granted(big)
    check daemon.diagnosticOf(big) == NextLine
    let small = daemon.ask(urgent, 1000)
    check not daemon.granted(small)
    check daemon.diagnosticOf(small) == ClosedLine
    check daemon.memoryGateOldestId == big
    check daemon.memoryGateHeldIds.getOrDefault(small) == mghClosed
    check daemon.memoryGateHeldIds.getOrDefault(big) == mghNextRequest
    # Before the max hold has run, nothing goes through.
    for _ in 1 .. 3:
      discard daemon.tryPromoteQueued()
      check not daemon.granted(big)
      check not daemon.granted(small)
    daemon.passMaxHold()
    discard daemon.tryPromoteQueued()
    check daemon.granted(big)
    check not daemon.granted(small)
    # The window started again with that grant: the small request is the
    # oldest from the next pass on, and waits a whole window.
    discard daemon.tryPromoteQueued()
    check daemon.memoryGateOldestId == small
    check daemon.diagnosticOf(small) == NextLine
    for _ in 1 .. 3:
      discard daemon.tryPromoteQueued()
      check not daemon.granted(small)
    daemon.passMaxHold()
    discard daemon.tryPromoteQueued()
    check daemon.granted(small)

  test "an oldest request that does not fit lets nothing else through":
    var (daemon, root) = testDaemon("maxhold-fit")
    let normal = daemon.session(1, "a")
    let urgent = daemon.session(2, "b", priority = sessionPriorityUrgent)
    let holder = daemon.ask(normal, 6000)
    check daemon.granted(holder)
    writeMemoryPsi(root, 80.0)
    daemon.reread()
    let big = daemon.ask(normal, 4000)
    let small = daemon.ask(urgent, 1000)
    check daemon.memoryPressure.closed
    daemon.passMaxHold()
    for _ in 1 .. 3:
      discard daemon.tryPromoteQueued()
      check not daemon.granted(big)
      check not daemon.granted(small)
      check daemon.diagnosticOf(small) == ClosedLine
    # Once it fits, the oldest goes through on the max hold, and only it.
    daemon.releaseLease(daemon.leases[holder].id)
    discard daemon.tryPromoteQueued()
    check daemon.granted(big)
    check not daemon.granted(small)

  test "an oldest request passed over before the gate does not stop it":
    # The oldest request is memory-heavy and host memory pressure passes it
    # over (here: the signal is required and missing), so it never reaches
    # the gate. The max hold lets the next oldest through instead.
    # Mutation: choosing the oldest of all queued requests, which leaves
    # every later request waiting as long as the stall lasts.
    var (daemon, root) = testDaemon("maxhold-passed-over")
    daemon.config.pressureRequired = true
    daemon.config.memoryPressureHeavyBytes = bytes(1'u64 * GiB)
    let normal = daemon.session(1, "a")
    writeMemoryPsi(root, 80.0)
    daemon.reread()
    let heavy = daemon.ask(normal, 1000, memory = 2'u64 * GiB)
    let small = daemon.ask(normal, 1000)
    check daemon.memoryPressure.closed
    check not daemon.granted(heavy)
    check not daemon.granted(small)
    daemon.passMaxHold()
    discard daemon.tryPromoteQueued()
    check daemon.granted(small)
    check not daemon.granted(heavy)

  test "an oldest request host memory refuses after the gate does not stop it":
    # The default host memory source: the memory-heavy oldest request
    # passes the gate on its max hold, and host memory then refuses it
    # (`fitMemoryWidth`). The next max hold goes to the next request.
    # Mutation: not marking such a request passed over, which leaves every
    # later request waiting as long as the stall lasts.
    when defined(linux) or defined(macosx):
      let procRoot = getTempDir() / ("rq-memory-gate-proc-" &
        $getCurrentProcessId())
      removeDir(procRoot)
      createDir(procRoot)
      scratchRoots.add(procRoot)
      writeFile(procRoot / "meminfo", "MemTotal:       " &
        $(64'u64 * 1024'u64 * 1024'u64) & " kB\nMemFree:        " &
        $(256'u64 * 1024'u64) & " kB\nMemAvailable:   " &
        $(512'u64 * 1024'u64) & " kB\n")
      let savedRoot = getEnv("RUNQUOTA_PROC_ROOT")
      let hadRoot = existsEnv("RUNQUOTA_PROC_ROOT")
      putEnv("RUNQUOTA_PROC_ROOT", procRoot)
      defer:
        if hadRoot: putEnv("RUNQUOTA_PROC_ROOT", savedRoot)
        else: delEnv("RUNQUOTA_PROC_ROOT")
      var (daemon, root) = testDaemon("maxhold-host-memory")
      daemon.config.pressureSource = pressureSourceHost
      daemon.config.memoryPressureHeavyBytes = bytes(1'u64 * GiB)
      let normal = daemon.session(1, "a")
      writeMemoryPsi(root, 80.0)
      daemon.reread()
      let heavy = daemon.ask(normal, 1000, memory = 2'u64 * GiB)
      let small = daemon.ask(normal, 1000)
      check daemon.memoryPressure.closed
      daemon.passMaxHold()
      discard daemon.tryPromoteQueued()
      check not daemon.granted(heavy)
      check not daemon.granted(small)
      daemon.passMaxHold()
      discard daemon.tryPromoteQueued()
      check daemon.granted(small)
      check not daemon.granted(heavy)
    else:
      skip()

suite "the starvation rule beside the memory-pressure gate":
  test "closed: no grant, the wait counts on; open: the hold as without it":
    for gated in [true, false]:
      checkpoint "the memory-pressure measurement " &
        (if gated: "on" else: "off")
      var (daemon, root) = testDaemon("starve-" & $gated, memoryOn = gated)
      let s = daemon.session(1, "a")
      let holder = daemon.ask(s, 6000)
      check daemon.granted(holder)
      writeMemoryPsi(root, 80.0)
      daemon.reread()
      # Waits for capacity (2000 free), and starves.
      let big = daemon.ask(s, 4000)
      check not daemon.granted(big)
      daemon.age(big, 2 * MaxWaitMillis)
      let queuedAt = daemon.leases[big].queuedAtMillis
      # Fits the ledger and the hold's backfill room.
      let small = daemon.ask(s, 1000)
      # The starvation rule as ever: the starved request that waits for
      # capacity is held for, with the gate closed or not.
      check daemon.backfillHeldId == big
      if gated:
        check daemon.memoryPressure.closed
        check not daemon.granted(small)
        check daemon.diagnosticOf(small) == ClosedLine
        check not daemon.memoryGateHeldIds.hasKey(big)
        for _ in 1 .. 3:
          daemon.reread()
          discard daemon.tryPromoteQueued()
          check not daemon.granted(small)
          check not daemon.granted(big)
          check daemon.backfillHeldId == big
        # Its waiting time counted on through the closure.
        check daemon.leases[big].queuedAtMillis == queuedAt
        check daemon.pendingRequest(daemon.leases[big],
          monoMillis()).waitedMillis >= 2 * MaxWaitMillis
        writeMemoryPsi(root, 5.0)
        daemon.passMinHold()
        daemon.reread()
        discard daemon.tryPromoteQueued()
        check not daemon.memoryPressure.closed
      # From here, the same with the gate and without it: the starved
      # request is first and still held for, the light one is granted within
      # the backfill room, and the held one once the holder ends.
      check daemon.granted(small)
      check not daemon.granted(big)
      check daemon.backfillHeldId == big
      daemon.releaseLease(daemon.leases[holder].id)
      if gated:
        daemon.passOpenStep()
      discard daemon.tryPromoteQueued()
      check daemon.granted(big)
      check daemon.backfillHeldId == 0'u64

suite "the memory-pressure gate's opening window":
  test "one grant per step, then all that fit; above high it closes at once":
    var (daemon, root) = testDaemon("opening")
    let s = daemon.session(1, "a")
    writeMemoryPsi(root, 80.0)
    daemon.reread()
    let a = daemon.ask(s, 1000)
    let b = daemon.ask(s, 1000)
    check not daemon.granted(a)
    check not daemon.granted(b)
    # Below low before min-hold: still closed.
    writeMemoryPsi(root, 5.0)
    daemon.reread()
    discard daemon.tryPromoteQueued()
    check daemon.memoryPressure.closed
    check not daemon.granted(a)
    # After min-hold it opens: the oldest first, one grant.
    daemon.passMinHold()
    daemon.reread()
    discard daemon.tryPromoteQueued()
    check not daemon.memoryPressure.closed
    check daemon.granted(a)
    check not daemon.granted(b)
    check daemon.diagnosticOf(b).isOpeningLine
    check daemon.memoryGateHeldIds.getOrDefault(b) == mghOpening
    discard daemon.tryPromoteQueued()
    check not daemon.granted(b)
    # A step later, the next one.
    daemon.passOpenStep()
    discard daemon.tryPromoteQueued()
    check daemon.granted(b)
    let c = daemon.ask(s, 1000)
    check not daemon.granted(c)
    check daemon.diagnosticOf(c).isOpeningLine
    # Past the window, everything that fits.
    daemon.passOpeningWindow()
    discard daemon.tryPromoteQueued()
    check daemon.granted(c)
    let d = daemon.ask(s, 1000)
    check daemon.granted(d)
    # Above high again: closed at once, whatever happened just before.
    writeMemoryPsi(root, 80.0)
    daemon.reread()
    let e = daemon.ask(s, 1000)
    check daemon.memoryPressure.closed
    check not daemon.granted(e)

suite "what the memory-pressure gate holds and what it does not":
  test "a request within its class's reservation waits too":
    var (daemon, root) = testDaemon("class", reservations = [
      ("ci", ClassReservation(cpuMilli: 2000'u64, memoryBytes: 0'u64,
        lend: true))])
    let s = daemon.session(1, "ci-group", className = "ci")
    writeMemoryPsi(root, 80.0)
    daemon.reread()
    let reserved = daemon.ask(s, 1000)
    check not daemon.granted(reserved)
    check daemon.memoryGateHeldIds.hasKey(reserved)
    check daemon.diagnosticOf(reserved) == NextLine
    writeMemoryPsi(root, 5.0)
    daemon.passMinHold()
    daemon.reread()
    discard daemon.tryPromoteQueued()
    check daemon.granted(reserved)

  test "a sub-lease of a running lease is granted while the gate is closed":
    var (daemon, root) = testDaemon("sub")
    let s = daemon.session(1, "a")
    let parent = daemon.ask(s, 3000)
    check daemon.granted(parent)
    writeMemoryPsi(root, 80.0)
    daemon.reread()
    # A new top-level request waits ...
    let host = daemon.ask(s, 1000)
    check daemon.memoryPressure.closed
    check not daemon.granted(host)
    # ... but a sub-lease, whose memory its parent already holds, does not.
    let sub = daemon.askSub(parent, 1000)
    check daemon.granted(sub)
    check not daemon.memoryGateHeldIds.hasKey(sub)
    check not daemon.granted(host)

  test "with the measurement off nothing is read or held":
    var (daemon, root) = testDaemon("off", memoryOn = false)
    writeMemoryPsi(root, 95.0)
    daemon.reread()
    let s = daemon.session(1, "a")
    let first = daemon.ask(s, 1000)
    let second = daemon.ask(s, 1000)
    check daemon.granted(first)
    check daemon.granted(second)
    check not daemon.memoryPressure.read
    check daemon.memoryGateHeldIds.len == 0
    check daemon.memoryPressureJson() == "null"

for root in scratchRoots:
  removeDir(root)
