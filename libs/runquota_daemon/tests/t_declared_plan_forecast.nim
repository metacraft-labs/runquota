## A lease's declared plan reaches its forecast (protocol minor 21,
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
## * A RECLAIMED LEASE stays at its charge even with a plan: it was granted
##   into predicted slack already. Mutation: taking the plan branch before
##   the `reclaimed` exclusion forecasts its 1-slot tail.
## * NO PHASE IS FORECAST BELOW WHAT THE LEASE'S SUB-LEASES HOLD: they are
##   carved from its charge, and the reclaim view counts host leases only.
##   A 1-slot tail under a 3-slot sub-lease is forecast at 3. Mutation:
##   dropping the clamp in `forecastOf` forecasts 1.
##
## And the granted width, not the charge, is what a finish is learned at and
## what an expected duration is read at (the same rule as the execution
## row's `cpu_granted_milli`, which `t_client_narrowing` pins end to end):
##
## * `foldFinishAtGrant` folds an uncontended run of a lease granted 8 and
##   narrowed to a charge of 3 into the duration ring at 8. Mutation: folding
##   at `resources.cpu` puts it at 3.
## * `expectedUncontendedMillis` reads that lease's expected duration at 8.
##   Mutation: reading it at `resources.cpu` finds no run at 3 and answers 0.
##
## The verdict is handed to `foldFinishAtGrant`; judging contention reads
## the host's ambient samples, which `foldCpuEstimateFromFinish` does
## before calling it.
##
## No mocks: the daemon's own procs on a daemon built by `initDaemon`.

import std/[os, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/prediction
import runquota_daemon/cpu_shape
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

    lease.plan = @[LeasePlanPhase(cpuMilli: 8000, expectedMillis: 2_000),
                   LeasePlanPhase(cpuMilli: 1000, expectedMillis: 0)]
    lease.reclaimed = true
    let reclaimed = daemon.forecastOf(lease, now)
    check reclaimed.plan.len == 0
    check reclaimed.predictedDemandMilli(1_000) == 8000'u32

  test "no phase is forecast below what the lease's sub-leases hold":
    let root = getTempDir() / ("rq-plan-sub-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    var daemon = testDaemon(root)
    let now = 100_000'i64
    # Declared when it held no sub-lease; a 3-slot one was granted since.
    var lease = LeaseRow(resizable: true,
      resources: resourceVector(milliCpu(8000), bytes(1_000_000'u64)),
      grantedAtMillis: now - 10_000,
      plan: @[LeasePlanPhase(cpuMilli: 8000, expectedMillis: 2_000),
              LeasePlanPhase(cpuMilli: 1000, expectedMillis: 0)],
      planDeclaredAtMillis: now - 5_000,
      subHeldCpuMilli: 3000'u32)
    let planned = daemon.forecastOf(lease, now)
    check planned.plan.len == 2
    # In the tail, which was declared at 1 slot.
    check planned.predictedDemandMilli(1_000) == 3000'u32
    # The wider bulk is not lowered by the clamp.
    check planned.plan[0].cpuMilli == 8000'u32

suite "a finish is learned at the width it was granted":
  test "the fold and the expected duration read the grant, not the charge":
    let root = getTempDir() / ("rq-plan-grant-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    var daemon = testDaemon(root)
    daemon.sessions[7'u64] = SessionRow(id: sessionId(7), name: "engine")
    let lease = LeaseRow(sessionId: sessionId(7), commandStatsId: "suite",
      resizable: true, grantCpuMilli: 8000, floorCpuMilli: 3000,
      resources: resourceVector(milliCpu(3000), bytes(1_000_000'u64)))
    let key = estimateTableKey(daemon.sessions[7'u64].sessionScope(), "suite")
    let finish = LeaseFinishedMessage(sessionId: sessionId(7),
      totals: FinishTotals(known: true, cpuUserMicros: 20_000_000'u64,
        durationMillis: 5_000'u64),
      cpuProfile: noCpuProfile())
    daemon.foldFinishAtGrant(key, lease, finish, cvUncontended)
    check daemon.cpuEstimates[key].expectedDurationMillis(8000) > 0'u64
    check daemon.cpuEstimates[key].expectedDurationMillis(3000) == 0'u64
    check daemon.expectedUncontendedMillis(lease) ==
      daemon.cpuEstimates[key].expectedDurationMillis(8000)
