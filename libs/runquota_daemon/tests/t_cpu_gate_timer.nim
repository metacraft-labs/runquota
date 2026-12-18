## The CPU pressure gate's timer on held requests: the gate must not starve
## a held request.
##
## The integration test (`t_cpu_pressure_holds_declared_grants`) drives the
## timer through a real daemon. This pins what it cannot set up without a
## race against the daemon's own passes: a request held, then left waiting
## on the ledger while the gate opens, must not go past the gate the moment
## it closes again.
##
## * EACH REQUEST KEEPS ITS OWN TIME, and one whose time has run out passes
##   only while fewer than `pressure-hold-grants` passed in the last
##   `pressure-max-hold`, a SLIDING window. Mutations: never counting the
##   window (`gateTimerGrantsWithin` always 0) lets the second through at
##   once with a limit of one and a third with a limit of two; never letting
##   a grant age out of it keeps the third out for good; a FIXED interval
##   from its first grant lets the fourth through 10 ms after the third,
##   within one hold of the second.
## * A WAIT COUNTS ONLY FROM THE CURRENT CLOSURE. Mutation: dropping
##   `since < closedAtMillis` from `gateTimerDue` lets a request held before
##   an opening through as soon as the gate closes again. (The CPU gate's
##   own closure is what the admission pass hands it when only that gate
##   holds a request.)
## * THE DEFAULT GRANTS PER INTERVAL are one per eight CPU slots, at
##   least two; a configured value wins.
## * THE OLDEST HELD WAIT IS ONLY OVER WHAT THE LAST PASS HELD. Mutation:
##   reading every queued lease's stamp in `oldestGateHeldMillis` reports a
##   request that now waits on the ledger.
## * THE GATE IS DECIDED BEFORE HOST MEMORY, AND ONLY A GRANT TAKES THE
##   INTERVAL (Linux, through the daemon's own admission pass). Mutations:
##   asking `hostMemoryAllows` before the gate reads a memory sample in every
##   pass that holds the request; noting the timer grant before the memory
##   check lets a request host memory then refuses use up the interval; and
##   dropping the `grantedOnGateTimer` mark leaves the lease unmarked.
##
## No mocks: the daemon's own procedures on a daemon built by `initDaemon`;
## the pressure readings are folded in with the gate's own `observe`. The
## pass case reads the CPU pressure and host memory from scratch files laid
## out as the kernel's (`cpuPressureFile`, and `/proc` through the daemon's
## `RUNQUOTA_PROC_ROOT` test hook), so the figures are exact and change on
## cue.

import std/[os, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/cpu_pressure
import runquota_daemon/host_config
import runquota_ipc

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  MiB = 1024'u64 * 1024'u64

proc testDaemon(root: string; holdGrants = 1'u32): RunQuotaDaemon =
  initDaemon(DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(8000),
    memoryBytes: bytes(8_000_000_000'u64),
    ioSlots: 8'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.db",
    pressureHighPct: DefaultPressureHighPct,
    pressureLowPct: DefaultPressureLowPct,
    pressureMaxHoldMillis: 1_000'i64,
    pressureHoldGrantsLimit: holdGrants))

proc reading(pct: float64): CpuPressureSample =
  CpuPressureSample(available: true, someAvg10Pct: pct)

proc due(daemon: var RunQuotaDaemon; id: uint64; now: int64): bool =
  ## The timer as the admission pass asks it when only the CPU gate holds
  ## the request: against the CPU gate's own closure.
  daemon.gateTimerDue(id, now, daemon.cpuPressure.closedAtMillis)

proc queued(id: uint64): LeaseRow =
  LeaseRow(id: leaseId(id), state: leaseStateQueued)

suite "the CPU pressure gate's timer":
  test "one request per interval, each from its own time and closure":
    let root = getTempDir() / ("rq-gate-timer-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    var daemon = testDaemon(root)
    daemon.leases[5'u64] = queued(5'u64)
    daemon.leases[6'u64] = queued(6'u64)
    daemon.cpuPressure.observe(reading(50.0), DefaultPressureHighPct,
      DefaultPressureLowPct, 100'i64)
    check daemon.cpuPressure.closedAtMillis == 100'i64

    # Both first held at 200: each records it, neither passes yet.
    check not daemon.due(5'u64, 200'i64)
    check not daemon.due(6'u64, 200'i64)
    check daemon.leases[5'u64].gateHeldSinceMillis == 200'i64
    check not daemon.due(5'u64, 1_199'i64)
    # Waited the hold: the first passes, and takes the interval.
    check daemon.due(5'u64, 1_200'i64)
    daemon.noteGateTimerGrant(5'u64, 1_200'i64)
    check daemon.leases[5'u64].grantedOnGateTimer
    check daemon.gateTimerGrants == 1'u64
    # The second has waited as long, but one passed within the interval.
    check not daemon.due(6'u64, 1_300'i64)
    check daemon.due(6'u64, 2_200'i64)

    # The gate opens while the second waits (on the ledger, say), then
    # closes again: its wait starts over from the new closure.
    daemon.cpuPressure.observe(reading(1.0), DefaultPressureHighPct,
      DefaultPressureLowPct, 2_300'i64)
    check not daemon.cpuPressure.closed
    daemon.cpuPressure.observe(reading(50.0), DefaultPressureHighPct,
      DefaultPressureLowPct, 5_000'i64)
    check not daemon.due(6'u64, 5_000'i64)
    check daemon.leases[6'u64].gateHeldSinceMillis == 5_000'i64
    check not daemon.due(6'u64, 5_999'i64)
    check daemon.due(6'u64, 6_000'i64)

  test "several requests per interval, in a sliding window":
    let root = getTempDir() / ("rq-gate-grants-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    var daemon = testDaemon(root, holdGrants = 2'u32)
    for id in 1'u64 .. 4'u64:
      daemon.leases[id] = queued(id)
    daemon.cpuPressure.observe(reading(50.0), DefaultPressureHighPct,
      DefaultPressureLowPct, 100'i64)
    for id in 1'u64 .. 4'u64:
      check not daemon.due(id, 200'i64)
    # All four have waited the hold: two pass in this interval.
    check daemon.due(1'u64, 1_200'i64)
    daemon.noteGateTimerGrant(1'u64, 1_200'i64)
    check daemon.due(2'u64, 1_250'i64)
    daemon.noteGateTimerGrant(2'u64, 1_250'i64)
    check daemon.gateTimerGrantsWithin(1_250'i64) == 2'u32
    check not daemon.due(3'u64, 1_300'i64)
    check not daemon.due(3'u64, 2_199'i64)
    # The first grant has left the window: one slot is free again.
    check daemon.due(3'u64, 2_200'i64)
    daemon.noteGateTimerGrant(3'u64, 2_200'i64)
    check daemon.gateTimerGrantsWithin(2_200'i64) == 2'u32
    check daemon.gateTimerGrantTimes == @[1_250'i64, 2_200'i64]
    # The second (1 250) is still within a hold: no third yet, as a fixed
    # interval begun at 2 200 would allow.
    check not daemon.due(4'u64, 2_210'i64)
    check daemon.due(4'u64, 2_250'i64)
    check daemon.gateTimerGrants == 3'u64

  test "the default grants per interval follow the CPU budget":
    # One per eight CPU slots, at least two; a configured value wins.
    # Mutations: a fixed default, or dropping the lower bound, fail here.
    let root = getTempDir() / ("rq-gate-default-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    var daemon = testDaemon(root, holdGrants = 0'u32)
    check daemon.effectivePressureHoldGrants() == 2'u32
    daemon.config.cpuSlots = milliCpu(64000)
    check daemon.effectivePressureHoldGrants() == 8'u32
    daemon.config.cpuSlots = milliCpu(1000)
    check daemon.effectivePressureHoldGrants() == 2'u32
    daemon.config.pressureHoldGrantsLimit = 3'u32
    check daemon.effectivePressureHoldGrants() == 3'u32

  test "the oldest held wait is over what the last pass held":
    let root = getTempDir() / ("rq-gate-oldest-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    var daemon = testDaemon(root)
    var waitsOnLedger = queued(7'u64)
    waitsOnLedger.gateHeldSinceMillis = 100'i64
    daemon.leases[7'u64] = waitsOnLedger
    var held = queued(8'u64)
    held.gateHeldSinceMillis = 900'i64
    daemon.leases[8'u64] = held
    check daemon.oldestGateHeldMillis(1_000'i64) == -1'i64
    daemon.noteGateHeld(8'u64)
    check daemon.gateHeldInLastPass == 1'u64
    check daemon.oldestGateHeldMillis(1_000'i64) == 100'i64

when defined(linux):
  proc writeMeminfo(procRoot: string; total, available: uint64) =
    let tmp = procRoot / "meminfo.tmp"
    writeFile(tmp, "MemTotal:       " & $(total div 1024) & " kB\n" &
      "MemFree:        " & $(available div 2048) & " kB\n" &
      "MemAvailable:   " & $(available div 1024) & " kB\n")
    moveFile(tmp, procRoot / "meminfo")

  proc passDaemon(root: string): RunQuotaDaemon =
    ## An 8-slot ledger with far more memory than any request, a pressure
    ## floor of one slot, the CPU pressure read from ``root/cpu`` and host
    ## memory from ``root/proc``. The caller restores the environment.
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_PROC_ROOT", root / "proc")
    writeFile(root / "runquotad.toml",
      "schema = \"runquota.host-config.v1\"\n" &
      "[memory]\nwarning = \"99\"\ncritical = \"99\"\n")
    var config = defaultDaemonConfig(unixEndpoint(root / "rq.sock"))
    config.cpuSlots = milliCpu(8000)
    config.memoryBytes = bytes(64'u64 * GiB)
    config.builtinCpuSlots = milliCpu(8000)
    config.builtinMemoryBytes = bytes(64'u64 * GiB)
    config.pressureSource = pressureSourceHost
    config.estimateDbPath = root / "estimates.db"
    config.observationDbPath = root / "observations.db"
    config.hostConfigPath = root / "runquotad.toml"
    config.writeStatsDisabled = true
    config.resolveBudget(readHostConfig(config.hostConfigPath))
    config.cpuPressureFile = root / "cpu"
    # The host load is read from a file the test never writes: an
    # unreadable load applies no host-load ceiling, so the gate's own
    # behaviour is what this case sees, whatever the host's load.
    config.loadFile = root / "load"
    config.pressureFloorMilli = 1000'u32
    config.pressureMaxHoldMillis = 3_600_000'i64
    config.admissionMaxWaitMillis = 3_600_000'i64
    result = initDaemon(config)
    result.sessions[1'u64] = SessionRow(id: sessionId(1'u64), name: "s",
      peer: PeerIdentity(kind: peerIdentityUser, processId: 4242'u64,
        userId: 1001'u64, groupId: 1001'u64))

  proc offer(daemon: var RunQuotaDaemon; cpuMilli: int;
             memory: uint64): uint64 =
    let lease = daemon.createQueuedLease(sessionId(1'u64),
      daemon.nextLeaseId, "job", "",
      resourceVector(milliCpu(cpuMilli), bytes(memory)), priorityNormal,
      leasePurposeWork)
    discard daemon.tryPromoteQueued()
    lease.id.value

  suite "the CPU pressure gate in the admission pass":
    test "held before host memory is read, and a memory refusal takes no interval":
      let root = getTempDir() / ("rq-gate-pass-" & $getCurrentProcessId())
      removeDir(root)
      createDir(root / "proc")
      var saved: seq[tuple[name: string; present: bool; value: string]]
      for name in ["RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_PROC_ROOT"]:
        saved.add((name, existsEnv(name), getEnv(name)))
      defer:
        for entry in saved:
          if entry.present: putEnv(entry.name, entry.value)
          else: delEnv(entry.name)
        removeDir(root)
      writeFile(root / "cpu", "some avg10=50.00 avg60=0.00 avg300=0.00 " &
        "total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
      # 2 GiB available: an 8 GiB request does not fit, though the host
      # could hold it once memory frees up.
      writeMeminfo(root / "proc", 64'u64 * GiB, 2'u64 * GiB)
      var daemon = passDaemon(root)

      # Below the floor nothing is held: the first lease charges two slots.
      let running = daemon.offer(2000, 100'u64 * MiB)
      check daemon.leases[running].state == leaseStateGranted
      # Above it, with the gate closed, the heavy request is held on the
      # gate, and no pass that holds it reads host memory.
      let samplesBefore = daemon.memorySamples
      let heavy = daemon.offer(1000, 8'u64 * GiB)
      check daemon.cpuPressure.closed
      check daemon.leases[heavy].state == leaseStateQueued
      check daemon.gateHeldInLastPass == 1'u64
      for _ in 1 .. 3:
        discard daemon.tryPromoteQueued()
        check daemon.gateHeldInLastPass == 1'u64
      check daemon.memorySamples == samplesBefore

      # Its time runs out: it goes past the gate to host memory, which
      # refuses it. That refusal uses no interval.
      daemon.config.pressureMaxHoldMillis = 0'i64
      discard daemon.tryPromoteQueued()
      check daemon.leases[heavy].state == leaseStateQueued
      check daemon.gateHeldInLastPass == 0'u64
      check daemon.memorySamples == samplesBefore + 1'u64
      check daemon.gateTimerGrants == 0'u64
      check daemon.gateTimerGrantTimes.len == 0
      check not daemon.leases[heavy].grantedOnGateTimer

      # Memory frees up: it is granted on its timer, and says so.
      writeMeminfo(root / "proc", 64'u64 * GiB, 40'u64 * GiB)
      discard daemon.tryPromoteQueued()
      check daemon.leases[heavy].state == leaseStateGranted
      check daemon.gateTimerGrants == 1'u64
      check daemon.leases[heavy].grantedOnGateTimer
