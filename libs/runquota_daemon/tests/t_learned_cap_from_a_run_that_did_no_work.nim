## A learned memory cap must not come from a run that did no work.
##
## The cap of a command with a recorded maximum is f × its largest successful
## peak (`memory_caps.grantMemoryCap`). A command whose work depends on what is
## fresh — cargo finding every crate built, an incremental compiler with
## nothing to do — succeeds at a few MiB; f × that is no bound on its next cold
## run. Observed: a 23.3 MiB no-op success gave a cargo build a 46.6 MiB
## cap, and the next real build was killed at its first crate.
##
## The rules this pins: a learned cap is armed only once
## `MinLearnedCapFinishes` finishes of the command are recorded (until then
## the budget's cap stands), and it is never below `MinLearnedMemoryCapBytes`.
## Before them, the first case below was capped at 46.6 MiB and killed.
##
## ARMING AND THE FLOOR DO NOT SETTLE IT. Measured with cargo 1.95 on codetracer's plugin host engine: a cold
## compile peaks at 1.3 GiB, an up-to-date rerun at 25.4 MiB. After three
## no-op finishes the learned cap is the 1 GiB floor, and the next compile is
## killed. A request that says its peak depends on state outside the command
## (`stateDependentPeak`) is granted the cap of a command with no recorded
## maximum instead, whatever its row holds. Before that rule the marked case
## below was capped at 1 GiB, under the 1.3 GiB it needs.

import std/unittest

import runquota_core/memory_cap
import runquota_persistence/types
import runquota_protocol/types as protocolTypes
import runquota_daemon/memory_caps

const
  MiB = 1'u64 shl 20
  GiB = 1'u64 shl 30
  Budget = 64'u64 * GiB
  NoOpPeak = 23'u64 * MiB + 307'u64 * 1024'u64   # 23.3 MiB
  RealPeak = 20'u64 * NoOpPeak                    # what the next cold run needs

proc measuredSuccess(treePeak: uint64): LeaseFinishedMessage =
  LeaseFinishedMessage(finish: succeeded(), peakMemoryBytes: treePeak,
    memoryCap: FinishMemoryCap(present: true, capBytes: 0'u64, basis: mcbBudget,
                               treePeakBytes: treePeak))

proc capAfter(row: LearnedEstimateRow): GrantMemoryCap =
  grantMemoryCap(row.maxObservedPeakBytes, 0'u64, Budget, 0'u64, 0'u32,
                 row.sampleCount)

suite "a learned cap from a run that did no work":

  test "one no-op success does not cap the next real run":
    var row: LearnedEstimateRow
    check learnFromFinish(row, measuredSuccess(NoOpPeak), NoOpPeak, 0'u64, 1'u64)
    check row.maxObservedPeakBytes == NoOpPeak
    let cap = capAfter(row)
    checkpoint "cap " & $cap.capBytes & " basis " & $cap.basis
    check cap.basis == mcbBudget
    check cap.capBytes == Budget
    check RealPeak <= cap.capBytes

  test "after enough finishes the cap is learned, and never below the floor":
    var row: LearnedEstimateRow
    for i in 1 .. int(MinLearnedCapFinishes):
      check learnFromFinish(row, measuredSuccess(NoOpPeak), NoOpPeak, 0'u64, uint64(i))
    let cap = capAfter(row)
    checkpoint "cap " & $cap.capBytes & " basis " & $cap.basis
    check cap.basis == mcbLearned
    check cap.capBytes == MinLearnedMemoryCapBytes
    check RealPeak <= cap.capBytes

  test "a command with a large recorded peak still gets f × that peak":
    var row: LearnedEstimateRow
    for i in 1 .. int(MinLearnedCapFinishes):
      check learnFromFinish(row, measuredSuccess(3'u64 * GiB), 3'u64 * GiB, 0'u64, uint64(i))
    let cap = capAfter(row)
    check cap.basis == mcbLearned
    check cap.capBytes == 6'u64 * GiB

suite "a command whose peak depends on state outside it":
  const
    CargoNoOp = 25'u64 * MiB + 410'u64 * 1024'u64   # 25.4 MiB
    CargoCold = 1331'u64 * MiB                     # 1.3 GiB

  proc noOpRow(): LearnedEstimateRow =
    for i in 1 .. int(MinLearnedCapFinishes):
      doAssert learnFromFinish(result, measuredSuccess(CargoNoOp), CargoNoOp,
        0'u64, uint64(i))

  test "marked: the budget's cap after any number of no-op finishes":
    let row = noOpRow()
    let cap = grantMemoryCap(row.maxObservedPeakBytes, 0'u64, Budget, 0'u64,
      0'u32, row.sampleCount, stateDependentPeak = true)
    checkpoint "cap " & $cap.capBytes & " basis " & $cap.basis
    check cap.basis == mcbBudget
    check cap.capBytes == Budget
    check CargoCold <= cap.capBytes
    # M is still reported beside the cap, though it bounds nothing.
    check cap.previousMaxBytes == CargoNoOp

  test "marked: the free budget, never below what other leases leave":
    let row = noOpRow()
    let held = 60'u64 * GiB
    let cap = grantMemoryCap(row.maxObservedPeakBytes, 0'u64, Budget, held,
      0'u32, row.sampleCount, stateDependentPeak = true)
    check cap.basis == mcbBudget
    check cap.capBytes == Budget - held

  test "marked: a larger declaration still governs":
    let row = noOpRow()
    let declared = 8'u64 * GiB
    let cap = grantMemoryCap(row.maxObservedPeakBytes, declared, Budget,
      60'u64 * GiB, 0'u32, row.sampleCount, stateDependentPeak = true)
    check cap.basis == mcbDeclared
    check cap.capBytes == declared

  test "unmarked: the same row still arms a learned cap at the floor":
    let row = noOpRow()
    let cap = grantMemoryCap(row.maxObservedPeakBytes, 0'u64, Budget, 0'u64,
      0'u32, row.sampleCount)
    check cap.basis == mcbLearned
    check cap.capBytes == MinLearnedMemoryCapBytes
    # Which is the kill the issue reports: the floor is below the real peak.
    check cap.capBytes < CargoCold

  test "marked: a successful finish still teaches M":
    var row = noOpRow()
    check learnFromFinish(row, measuredSuccess(CargoCold), CargoCold, 0'u64,
      10'u64)
    check row.maxObservedPeakBytes == CargoCold

suite "where the largest successful peak came from":
  test "a finish that raises M records its time and session; one that does not, nothing":
    var row: LearnedEstimateRow
    check learnFromFinish(row, measuredSuccess(2'u64 * GiB), 2'u64 * GiB, 0'u64,
                          1_000'u64, "first")
    check row.maxPeakUnixMillis == 1_000'u64
    check row.maxPeakSession == "first"
    check learnFromFinish(row, measuredSuccess(1'u64 * GiB), 1'u64 * GiB, 0'u64,
                          2_000'u64, "smaller")
    check row.maxPeakUnixMillis == 1_000'u64
    check row.maxPeakSession == "first"
    check learnFromFinish(row, measuredSuccess(3'u64 * GiB), 3'u64 * GiB, 0'u64,
                          3_000'u64, "larger")
    check row.maxPeakUnixMillis == 3_000'u64
    check row.maxPeakSession == "larger"
    let cap = grantMemoryCap(row.maxObservedPeakBytes, 0'u64, Budget, 0'u64,
      0'u32, row.sampleCount, row.maxPeakUnixMillis, row.maxPeakSession)
    check cap.provenanceKnown
    check cap.previousMaxSession == "larger"
