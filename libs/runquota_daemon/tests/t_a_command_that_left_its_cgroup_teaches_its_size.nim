## A command that moves itself out of the cgroup its launcher measures
## (`systemd-run --scope`) still teaches its real peak.
##
## The launcher's cgroup then holds only the small client that started the
## command, so its `memory.peak` is a few MiB. The command's processes are
## still the launcher's descendants, and the largest of them is in the wait's
## `ru_maxrss`. One process larger than the whole cgroup's peak shows that the
## cgroup missed the command, and the larger figure is learned.
##
## Mutations that must turn this red: always learning the cgroup's figure (the
## first case); always learning the largest figure (the second: a sum of
## resident sets counts a shared page once for each process); taking a figure
## of another mechanism for a cgroup's (the third); recording the larger
## figure as the peak that passed a cap (the fourth); recording the origin of
## the figure that was not learned (the fifth).
##
## NO MOCKS: pure functions over values.

import std/unittest

import runquota_core
import runquota_core/memory_cap
import runquota_persistence/types
import runquota_protocol/types as protocolTypes
import runquota_daemon/memory_caps

const
  MiB = 1'u64 shl 20
  GiB = 1'u64 shl 30

proc finishOf(cgroupPeak, largestProcess, sampledTree: uint64;
              source = mpsCgroup): LeaseFinishedMessage =
  LeaseFinishedMessage(finish: succeeded(), peakMemoryBytes: sampledTree,
    totals: FinishTotals(known: true, maxRssBytes: largestProcess),
    memoryCap: FinishMemoryCap(present: true, basis: mcbBudget,
      capBytes: 64'u64 * GiB, treePeakBytes: cgroupPeak, peakSource: source))

proc learnThree(finish: LeaseFinishedMessage): LearnedEstimateRow =
  ## Three runs, with the observed peak the daemon computes: the largest of
  ## the three figures.
  let observed = max(finish.peakMemoryBytes,
    max(finish.totals.maxRssBytes, finish.memoryCap.treePeakBytes))
  for i in 1'u64 .. 3'u64:
    doAssert learnFromFinish(result, finish, observed, 128'u64 * MiB, i)

suite "a command that left its launcher's cgroup":
  test "its peak is learned from its processes, not from the cgroup":
    let row = learnThree(finishOf(2'u64 * MiB, 3'u64 * GiB, 4'u64 * GiB))
    check corroboratedPeakBytes(row) == 4'u64 * GiB
    check row.conservativeMemoryBytes == 5'u64 * GiB

  test "a command that stayed teaches the cgroup's figure":
    # Sampling saw more: four processes that share most of their pages.
    let row = learnThree(finishOf(4'u64 * GiB, 3'u64 * GiB, 9'u64 * GiB))
    check corroboratedPeakBytes(row) == 4'u64 * GiB

  test "only a cgroup can be left":
    let finish = finishOf(2'u64 * GiB, 3'u64 * GiB, 3'u64 * GiB, mpsJob)
    check not jobLeftItsCgroup(finish)
    check corroboratedPeakBytes(learnThree(finish)) == 2'u64 * GiB

  test "the peak recorded with a breach stays the cap mechanism's":
    var finish = finishOf(3'u64 * GiB, 4'u64 * GiB, 4'u64 * GiB)
    finish.memoryCap.basis = mcbLearned
    finish.memoryCap.capBytes = 2'u64 * GiB
    finish.memoryCap.exceededAdvisory = true
    let row = learnThree(finish)
    check row.lastBreachPeakBytes == 3'u64 * GiB

  test "the run a peak came from is known, whichever figure was learned":
    for finish in [finishOf(4'u64 * GiB, 3'u64 * GiB, 9'u64 * GiB),
        finishOf(2'u64 * MiB, 3'u64 * GiB, 4'u64 * GiB)]:
      let origin = corroboratedPeakOrigin(learnThree(finish))
      check origin.ending == reSucceeded
      check origin.unixMillis == 3'u64
