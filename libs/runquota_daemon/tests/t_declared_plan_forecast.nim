## A lease's declared plan reaches its forecast (protocol minor 16,
## `DeclareLeasePlan`).
##
## The arithmetic of a plan's predicted demand is pinned in
## `t_predictive_admission_rules`. This pins the wiring the integration test
## cannot see without predictive admission's whole setup: `forecastOf`
## hands a running lease's declared plan, and the time since it was
## declared, to the prediction, even for a resizable lease, which without a
## plan is predicted at its charge (its width moves under any learned
## shape).
##
## * A RESIZABLE LEASE WITH A PLAN is forecast from the plan. Mutation:
##   dropping the plan branch of `forecastOf` leaves `plan` empty, and the
##   predicted demand is the charge instead of the plan's tail.
## * WITHOUT ONE it is forecast at its charge, as before.
##
## No mocks: the daemon's own `forecastOf` on a daemon built by `initDaemon`.

import std/[os, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/prediction
import runquota_protocol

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
    observationDbPath: root / "observations.db"))

suite "a declared plan reaches the forecast":
  test "a resizable lease with a plan is forecast from it":
    let root = getTempDir() / ("rq-plan-forecast-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    var daemon = testDaemon(root)
    let now = 100_000'i64
    var lease = LeaseRow(resizable: true,
      resources: resourceVector(milliCpu(8000), bytes(1_000_000'u64)),
      grantedAtMillis: now - 10_000,
      plan: @[LeasePlanPhase(cpuMilli: 8000, expectedMillis: 2_000),
              LeasePlanPhase(cpuMilli: 1000, expectedMillis: 0)],
      planDeclaredAtMillis: now - 5_000)
    let planned = daemon.forecastOf(lease, now)
    check planned.plan.len == 2
    check planned.planElapsedMillis == 5_000'i64
    # Five seconds in: past the 2 s bulk, in the 1-slot tail.
    check planned.predictedDemandMilli(1_000) == 1000'u32

    lease.plan = @[]
    let unplanned = daemon.forecastOf(lease, now)
    check unplanned.plan.len == 0
    check not unplanned.shapeKnown
    check unplanned.predictedDemandMilli(1_000) == 8000'u32
