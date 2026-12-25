## A run that did not succeed never lowers what a command has learned.
##
## A run that ends with an error has often stopped before its real work, at a
## check or a missing input, so a small peak of it says nothing about what the
## command needs. A LARGE one does: the memory was really used. So a finish
## that did not succeed (failed, crashed, stopped or killed) may raise the
## admission figure and the corroborated peak P, and never lowers either.
##
## There are two ways it could lower them, and both are guarded:
##
## * its peak pushes an older, larger one out of the peak window;
## * it pushes an older memory kill out of the last finishes, so the figure
##   that two kills raised falls back.
##
## Mutations that must turn this red: the guard on the window removed; the
## guard on the recent finishes removed; the guard applied to every finish
## (then nothing falls any more); peaks of failed runs left out altogether
## (then nothing rises); the origin taken from the newest run rather than
## from the run with P's peak; an old row's figure dropped by a failed run; the
## oldest finish always the one a memory kill pushes out.
##
## NO MOCKS: pure functions over values.

import std/unittest

import runquota_core/memory_cap
import runquota_persistence/types
import runquota_protocol/types as protocolTypes
import runquota_daemon/memory_caps

const
  MiB = 1'u64 shl 20
  GiB = 1'u64 shl 30
  LeaseMemory = 512'u64 * MiB
  Small = 100'u64 * MiB

type Ending = enum
  eSucceeded, eFailed, eCrashed, eTimedOut, eOomKilled, eKilledByItsCap,
  eKilledAtTheBudget, eCancelled, eLaunchFailed

proc finished(ending: Ending; peak: uint64): LeaseFinishedMessage =
  let finish =
    case ending
    of eSucceeded: succeeded()
    of eFailed: failed(1'u32)
    of eCrashed: crashed(11'u32)
    of eTimedOut: timedOut(killedBySignal(15'u32))
    of eOomKilled: oomKilled(killedBySignal(9'u32))
    of eKilledByItsCap, eKilledAtTheBudget:
      capExceeded(killedBySignal(9'u32))
    of eCancelled: cancelled()
    of eLaunchFailed: launchFailed()
  result = LeaseFinishedMessage(finish: finish, peakMemoryBytes: peak)
  if ending in {eKilledByItsCap, eKilledAtTheBudget}:
    result.memoryCap = FinishMemoryCap(present: true,
      basis: (if ending == eKilledByItsCap: mcbLearned else: mcbBudget),
      capBytes: peak, treePeakBytes: peak, peakSource: mpsCgroup,
      capReached: true)

proc learn(row: var LearnedEstimateRow; ending: Ending; peak: uint64;
           times = 1) =
  for _ in 1 .. times:
    doAssert learnFromFinish(row, finished(ending, peak), peak, LeaseMemory,
      row.updatedUnixMillis + 1'u64)

proc quarter(bytes: uint64): uint64 = bytes + bytes div 4'u64

suite "a run that did not succeed never lowers the learned figure":
  test "no end but a success, however often, lowers the figure or P":
    for ending in succ(eSucceeded) .. high(Ending):
      checkpoint $ending
      var row: LearnedEstimateRow
      row.learn(eSucceeded, 4'u64 * GiB, times = 8)
      check row.conservativeMemoryBytes == quarter(4'u64 * GiB)
      for _ in 1 .. 2 * PeakWindowSize:
        row.learn(ending, Small)
        check row.conservativeMemoryBytes == quarter(4'u64 * GiB)
        check corroboratedPeakBytes(row) == 4'u64 * GiB
      check row.lastOutcome == uint32(ord(finished(ending, Small).finish.kind))

  test "small SUCCESSFUL runs still lower it":
    var row: LearnedEstimateRow
    row.learn(eSucceeded, 4'u64 * GiB, times = 8)
    row.learn(eFailed, Small, times = 3)
    row.learn(eSucceeded, Small, times = 8)
    check row.conservativeMemoryBytes == quarter(Small)

  test "large failed runs raise it":
    var row: LearnedEstimateRow
    row.learn(eSucceeded, 1'u64 * GiB, times = 3)
    row.learn(eFailed, 4'u64 * GiB)
    check row.conservativeMemoryBytes == quarter(1'u64 * GiB)
    row.learn(eFailed, 4'u64 * GiB)
    check row.conservativeMemoryBytes == quarter(4'u64 * GiB)

  test "a full window: a large failed run raises it as well":
    var row: LearnedEstimateRow
    row.learn(eSucceeded, 1'u64 * GiB, times = 8)
    row.learn(eFailed, 4'u64 * GiB, times = 2)
    check row.conservativeMemoryBytes == quarter(4'u64 * GiB)

  test "failed and timed-out runs do not push two memory kills out":
    for ending in [eFailed, eTimedOut]:
      var row: LearnedEstimateRow
      row.learn(eOomKilled, 4'u64 * GiB, times = 2)
      check row.conservativeMemoryBytes == 8'u64 * GiB
      row.learn(ending, Small, times = 2 * PeakWindowSize)
      check row.conservativeMemoryBytes == 8'u64 * GiB
      # Nor did they use up the finishes both kills still have.
      row.learn(eSucceeded, Small, times = PeakWindowSize - 2)
      check row.conservativeMemoryBytes == 8'u64 * GiB
      row.learn(eSucceeded, Small)
      check row.conservativeMemoryBytes == quarter(Small)

  test "a smaller memory kill does not replace a larger one":
    var row: LearnedEstimateRow
    row.learn(eOomKilled, 8'u64 * GiB)
    row.learn(eOomKilled, 1'u64 * GiB)
    row.learn(eSucceeded, Small, times = PeakWindowSize - 2)
    check row.conservativeMemoryBytes == 16'u64 * GiB
    row.learn(eOomKilled, 1'u64 * GiB)
    check row.conservativeMemoryBytes == 16'u64 * GiB
    # Still so once a success recomputes the figure.
    check corroboratedAdmissionBytes(row) == 16'u64 * GiB

  test "the origin of P is the run it is the peak of":
    var row: LearnedEstimateRow
    row.learn(eSucceeded, 1'u64 * GiB, times = 2)
    check corroboratedPeakOrigin(row) == PeakOrigin()
    row.learn(eSucceeded, 2'u64 * GiB)
    # P is the middle one, 1 GiB; the newer of its two runs is named.
    check corroboratedPeakOrigin(row) == PeakOrigin(ending: reSucceeded,
      unixMillis: 2'u64, windowPeaks: 3'u32)
    row.learn(eFailed, 3'u64 * GiB)
    row.learn(eCrashed, 4'u64 * GiB)
    check corroboratedPeakOrigin(row) == PeakOrigin(ending: reFailed,
      endingCode: 1'u32, unixMillis: 4'u64, windowPeaks: 5'u32)
    row.learn(eSucceeded, 9'u64 * GiB)
    check corroboratedPeakOrigin(row) == PeakOrigin(ending: reCrashed,
      endingCode: 11'u32, unixMillis: 5'u64, windowPeaks: 6'u32)
    # A run whose peak was not kept leaves no origin either.
    row.learn(eFailed, Small)
    check row.peakRuns.len == 6

  test "a peak recorded before origins were has none":
    var row = LearnedEstimateRow(peakWindow: @[GiB, 2'u64 * GiB, 3'u64 * GiB])
    row.learn(eSucceeded, Small)
    check corroboratedPeakBytes(row) == 2'u64 * GiB
    check corroboratedPeakOrigin(row) == PeakOrigin()

  test "an old row without a window keeps its figure until a run succeeds":
    for ending in succ(eSucceeded) .. high(Ending):
      checkpoint $ending
      var row = LearnedEstimateRow(conservativeMemoryBytes: 6'u64 * GiB)
      row.learn(ending, Small)
      check row.conservativeMemoryBytes == 6'u64 * GiB
      row.learn(eSucceeded, Small)
      check row.conservativeMemoryBytes == 0'u64
