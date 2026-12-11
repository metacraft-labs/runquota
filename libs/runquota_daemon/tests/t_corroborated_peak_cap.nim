## The learned warning cap is computed from the corroborated peak P, not from
## the largest successful peak M (since 2026-12-10).
##
## The learned cap is max(⌈f × P⌉, the 1 GiB floor, the declared cap),
## clamped to the budget, and armed when P is defined: once the command's
## peak window holds three peaks. M is still recorded and reported in the
## grant (`previousMaxBytes`); it no longer sets the cap. The grant also
## carries P (`corroboratedPeakBytes`), 0 when the key has none.
##
## WHAT IS GUARDED, each with the mutation that turns it red:
##
## 1. Seven runs at 1 GiB and one at 20 GiB: P = 1 GiB, the cap is f × P
##    (2 GiB), and M = 20 GiB is still reported. Mutation: the cap from M
##    (40 GiB, clamped to the 64 GiB budget: 40 GiB).
## 2. With P above the floor, f × P exactly (3 GiB runs, one at 10 GiB):
##    6 GiB. Mutation: the cap from the largest peak in the window.
## 3. A key whose only run peaked at 20 GiB has no learned cap (basis
##    `budget`), and no P. Mutation: arming on one peak.
## 4. A row learned before the window, however many finishes it counts,
##    has no learned cap until three peaks are in its window. Mutation:
##    arming on `sampleCount` (the rule this replaces).
## 5. A declaration larger than f × P still governs.
##
## NO MOCKS: pure functions over values.

import std/unittest

import runquota_core/memory_cap
import runquota_persistence/types
import runquota_protocol/types as protocolTypes
import runquota_daemon/memory_caps

const
  GiB = 1'u64 shl 30
  Budget = 64'u64 * GiB

proc success(peak: uint64): LeaseFinishedMessage =
  LeaseFinishedMessage(finish: succeeded(), peakMemoryBytes: peak,
    memoryCap: FinishMemoryCap(present: true, basis: mcbBudget,
      capBytes: Budget, treePeakBytes: peak, peakSource: mpsCgroup))

proc rowOf(peaks: openArray[uint64]): LearnedEstimateRow =
  for i, peak in peaks:
    doAssert learnFromFinish(result, success(peak), peak, GiB, uint64(i + 1))

proc capOf(row: LearnedEstimateRow; declared = 0'u64): GrantMemoryCap =
  grantMemoryCapFor(row, declared, Budget, 0'u64, 2_000'u32)

suite "the learned cap is f × P":
  test "one outlier among eight runs never raises the cap":
    let row = rowOf([GiB, GiB, GiB, 20'u64 * GiB, GiB, GiB, GiB, GiB])
    check corroboratedPeakBytes(row) == GiB
    check row.maxObservedPeakBytes == 20'u64 * GiB
    let cap = capOf(row)
    checkpoint $cap
    check cap.basis == mcbLearned
    check cap.capBytes == 2'u64 * GiB
    check cap.previousMaxBytes == 20'u64 * GiB
    check cap.corroboratedPeakBytes == GiB

  test "above the floor the cap is exactly f × P":
    let row = rowOf([3'u64 * GiB, 10'u64 * GiB, 3'u64 * GiB, 3'u64 * GiB])
    check corroboratedPeakBytes(row) == 3'u64 * GiB
    let cap = capOf(row)
    check cap.basis == mcbLearned
    check cap.capBytes == 6'u64 * GiB

  test "a key with one run has no P and no learned cap":
    let row = rowOf([20'u64 * GiB])
    check corroboratedPeakBytes(row) == 0'u64
    let cap = capOf(row)
    check cap.basis == mcbBudget
    check cap.capBytes == Budget
    check cap.corroboratedPeakBytes == 0'u64
    # Two runs still do not arm it.
    check capOf(rowOf([20'u64 * GiB, 20'u64 * GiB])).basis == mcbBudget

  test "a row learned before the window is not armed by its finish count":
    let old = LearnedEstimateRow(conservativeMemoryBytes: 4'u64 * GiB,
      maxObservedPeakBytes: 3'u64 * GiB, sampleCount: 40'u32)
    let cap = capOf(old)
    check cap.basis == mcbBudget
    check cap.previousMaxBytes == 3'u64 * GiB

  test "a declaration larger than f × P governs":
    let row = rowOf([GiB, GiB, GiB])
    let cap = capOf(row, declared = 8'u64 * GiB)
    check cap.basis == mcbDeclared
    check cap.capBytes == 8'u64 * GiB
    check cap.corroboratedPeakBytes == GiB

  test "P is the second-largest peak, defined from three":
    check corroboratedPeakBytes(newSeq[uint64]()) == 0'u64
    check corroboratedPeakBytes([5'u64, 9'u64]) == 0'u64
    check corroboratedPeakBytes([5'u64, 9'u64, 7'u64]) == 7'u64
    check corroboratedPeakBytes([9'u64, 9'u64, 1'u64]) == 9'u64
    check corroboratedPeakBytes([1'u64, 2, 3, 4, 5, 6, 7, 100]) == 7'u64
