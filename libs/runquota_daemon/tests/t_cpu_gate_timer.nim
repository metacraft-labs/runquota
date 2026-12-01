## The CPU pressure gate's timer on held requests (reprobuild-pm
## Build-Engine-And-Scheduler.md, "CPU pressure gates declared-width
## admission too": "No starvation").
##
## The integration test (`t_cpu_pressure_holds_declared_grants`) drives the
## timer through a real daemon. This pins what it cannot set up without a
## race against the daemon's own passes: a request held, then left waiting
## on the ledger while the gate opens, must not go past the gate the moment
## it closes again.
##
## * EACH REQUEST KEEPS ITS OWN TIME, and one whose time has run out passes
##   only if no request passed within the last `pressure-max-hold`.
##   Mutation: dropping the host-wide interval (`lastGateTimerGrantMillis`)
##   lets the second through at once.
## * A WAIT COUNTS ONLY FROM THE CURRENT CLOSURE. Mutation: dropping
##   `since < closedAtMillis` from `gateTimerDue` lets a request held before
##   an opening through as soon as the gate closes again. (The CPU gate's
##   own closure is what the admission pass hands it when only that gate
##   holds a request.)
## * THE OLDEST HELD WAIT IS ONLY OVER WHAT THE LAST PASS HELD. Mutation:
##   reading every queued lease's stamp in `oldestGateHeldMillis` reports a
##   request that now waits on the ledger.
##
## No mocks: the daemon's own procedures on a daemon built by `initDaemon`;
## the pressure readings are folded in with the gate's own `observe`.

import std/[os, sets, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/cpu_pressure

proc testDaemon(root: string): RunQuotaDaemon =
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
    pressureMaxHoldMillis: 1_000'i64))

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
