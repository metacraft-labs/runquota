## No learned admission figure from a single run (since 2026-12-10).
##
## A command's learned row keeps a PEAK WINDOW: the tree peaks of its last
## `PeakWindowSize` (8) finishes that ran to their own end. The corroborated
## peak P is the SECOND-LARGEST of them, defined once the window holds
## `MinCorroboratingPeaks` (3); the admission figure is 1.25 × P, recomputed
## on every finish, so it also falls when the command's runs shrink. One OOM
## kill or kill at the kill figure is recorded only; a second among the last
## 8 finishes raises the figure to 2 × max(the larger kill's peak, the
## lease's memory).
##
## WHAT IS GUARDED, each with the mutation that turns it red:
##
## 1. Seven runs at 1 GiB and one at 20 GiB: admission 1.25 GiB, and never
##    above it at any step. A key whose only run peaked at 20 GiB has no
##    learned figure. Mutations: P = the largest peak (25 GiB), P from one
##    peak (arming at 1).
## 2. Admission falls as the window moves to smaller runs. Mutation: the
##    figure kept as max(current, 1.25 × P) (never decreases).
## 3. One OOM kill leaves admission unchanged; a second within the last 8
##    finishes doubles it; once 8 finishes have passed the first, it falls
##    back. A kill at the kill figure (a `budget` cap kill) counts the same;
##    a timeout neither enters the window nor counts. Mutations: doubling on
##    one kill; counting every recorded kill rather than the last 8.
##    An OOM kill with no measured peak counts too, at the lease's memory.
##    Mutation: dropping a finish with no peak before it is recorded.
## 4. A row learned before the window keeps nothing it cannot corroborate:
##    its next finish recomputes the figure.
## 5. A run that went on past a warning enters the window; one stopped at a
##    cap does not.
##
## 6. A peak that covers only part of the tree (`partialTree`: the root was
##    signalled and nothing counted the tree) is a lower bound: it founds no
##    figure, lowers none, and raises one it exceeds. Mutations: taking it
##    as any other peak (three of them then found a figure, and a run of
##    them drags P down); never taking it (it then raises nothing).
##
## Written against the rule's figures only (`learnFromFinish` and the row's
## `conservativeMemoryBytes`), so it compiled and failed against the code
## before the rule. NO MOCKS: pure functions over values.

import std/unittest

import runquota_core/memory_cap
import runquota_persistence/types
import runquota_protocol/types as protocolTypes
import runquota_daemon/memory_caps

const
  MiB = 1'u64 shl 20
  GiB = 1'u64 shl 30
  LeaseMemory = 512'u64 * MiB

proc success(peak: uint64): LeaseFinishedMessage =
  ## A measured success, as a Linux launcher reports it.
  LeaseFinishedMessage(finish: succeeded(), peakMemoryBytes: peak,
    memoryCap: FinishMemoryCap(present: true, basis: mcbBudget,
      capBytes: 16'u64 * GiB, treePeakBytes: peak, peakSource: mpsCgroup))

proc oomKill(peak: uint64): LeaseFinishedMessage =
  LeaseFinishedMessage(finish: oomKilled(killedBySignal(9'u32)),
    peakMemoryBytes: peak)

proc killAtK(peak: uint64): LeaseFinishedMessage =
  ## Killed at the kill figure: reported as a breach of a `budget` cap.
  LeaseFinishedMessage(finish: capExceeded(killedBySignal(9'u32)),
    peakMemoryBytes: peak,
    memoryCap: FinishMemoryCap(present: true, basis: mcbBudget,
      capBytes: peak, treePeakBytes: peak, peakSource: mpsCgroup))

proc learn(row: var LearnedEstimateRow; finish: LeaseFinishedMessage;
           at: uint64; leaseMemory = LeaseMemory) =
  let peak = max(finish.peakMemoryBytes, finish.memoryCap.treePeakBytes)
  doAssert learnFromFinish(row, finish, peak, leaseMemory, at)

proc quarter(bytes: uint64): uint64 = bytes + bytes div 4'u64

suite "the admission figure needs corroboration":
  test "one outlier among eight runs never raises admission":
    var row: LearnedEstimateRow
    var at = 0'u64
    for i in 1 .. 3:
      inc at
      row.learn(success(GiB), at)
    check row.conservativeMemoryBytes == quarter(GiB)
    inc at
    row.learn(success(20'u64 * GiB), at)
    checkpoint "after the outlier " & $row.conservativeMemoryBytes
    check row.conservativeMemoryBytes == quarter(GiB)
    for i in 1 .. 4:
      inc at
      row.learn(success(GiB), at)
      check row.conservativeMemoryBytes <= quarter(GiB)
    check row.conservativeMemoryBytes == quarter(GiB)
    # M is still recorded: the largest successful peak.
    check row.maxObservedPeakBytes == 20'u64 * GiB

  test "a key whose only run peaked at 20 GiB has no learned figure":
    var row: LearnedEstimateRow
    row.learn(success(20'u64 * GiB), 1'u64)
    check row.conservativeMemoryBytes == 0'u64
    row.learn(success(20'u64 * GiB), 2'u64)
    check row.conservativeMemoryBytes == 0'u64
    # The third corroborates: two runs at 20 GiB set it.
    row.learn(success(GiB), 3'u64)
    check row.conservativeMemoryBytes == quarter(20'u64 * GiB)

  test "admission falls as the window moves to smaller runs":
    var row: LearnedEstimateRow
    var at = 0'u64
    for i in 1 .. 8:
      inc at
      row.learn(success(4'u64 * GiB), at)
    check row.conservativeMemoryBytes == 5'u64 * GiB
    for i in 1 .. 6:
      inc at
      row.learn(success(GiB), at)
    # [4, 4, 1 × 6]: two runs still at 4 GiB.
    check row.conservativeMemoryBytes == 5'u64 * GiB
    inc at
    row.learn(success(GiB), at)
    # [4, 1 × 7]: one run at 4 GiB is no longer corroborated.
    check row.conservativeMemoryBytes == quarter(GiB)

suite "a stated peak is never learned":
  # A run that states 1 MiB (`--expect-mem`) holds 1 MiB. What it reached is
  # learned, never what it stated.
  test "runs that reached more than they stated":
    var row: LearnedEstimateRow
    for i in 1 .. 3:
      row.learn(success(GiB), uint64(i), leaseMemory = MiB)
    check row.conservativeMemoryBytes == quarter(GiB)

  test "runs whose peak nobody measured teach nothing":
    var row: LearnedEstimateRow
    for i in 1 .. 3:
      check not learnFromFinish(row, success(0), 0, MiB, uint64(i))
    check row == LearnedEstimateRow()

suite "a peak of part of the tree is a lower bound":
  proc partial(peak: uint64): LeaseFinishedMessage =
    ## A signalled root with no leaf: only what it had waited for.
    LeaseFinishedMessage(finish: crashed(15'u32), peakMemoryBytes: peak,
      partialTree: true)

  test "it founds no figure, however often it repeats":
    var row: LearnedEstimateRow
    for i in 1 .. 8:
      row.learn(partial(17'u64 * MiB), uint64(i))
    check row.conservativeMemoryBytes == 0'u64
    check row.peakWindow.len == 0
    check row.recentPeakMemoryBytes == 0'u64

  test "it lowers no figure":
    var row: LearnedEstimateRow
    for i in 1 .. 3:
      row.learn(success(4'u64 * GiB), uint64(i))
    for i in 4 .. 14:
      row.learn(partial(17'u64 * MiB), uint64(i))
      check row.conservativeMemoryBytes == 5'u64 * GiB
    check row.recentPeakMemoryBytes == 4'u64 * GiB

  test "above the figure's peak it raises it, under the same corroboration":
    var row: LearnedEstimateRow
    for i in 1 .. 3:
      row.learn(success(4'u64 * GiB), uint64(i))
    row.learn(partial(8'u64 * GiB), 4'u64)
    # One run alone still sets nothing.
    check row.conservativeMemoryBytes == 5'u64 * GiB
    row.learn(partial(8'u64 * GiB), 5'u64)
    check row.conservativeMemoryBytes == 10'u64 * GiB

  test "a run that did not enter the window is not the figure's origin":
    # The origin is the newest run with exactly P. A partial run can reach
    # P too, and is then newer than the run P came from.
    # Mutation: recording every finish as an origin.
    var row: LearnedEstimateRow
    for i in 1 .. 3:
      row.learn(success(4'u64 * GiB), uint64(i))
    for peak in [4'u64 * GiB, 1'u64 * GiB]:
      row.learn(partial(peak), 9'u64)
      let origin = corroboratedPeakOrigin(row)
      check origin.ending == reSucceeded
      check origin.unixMillis == 3'u64
      check origin.windowPeaks == 3'u32
    # Control: above P it enters, twice sets P, and is the origin then.
    for at in [10'u64, 11'u64]:
      row.learn(partial(8'u64 * GiB), at)
    check corroboratedPeakOrigin(row).ending == reCrashed
    check corroboratedPeakOrigin(row).unixMillis == 11'u64

  test "a whole tree that failed keeps its own rule beside it":
    # Counted whole, a failure founds a figure and never lowers one.
    # Mutation: one condition for both kinds of finish.
    var row: LearnedEstimateRow
    var failure = partial(2'u64 * GiB)
    failure.partialTree = false
    for i in 1 .. 3:
      row.learn(failure, uint64(i))
    check row.conservativeMemoryBytes == quarter(2'u64 * GiB)
    failure.peakMemoryBytes = 17'u64 * MiB
    for i in 4 .. 14:
      row.learn(failure, uint64(i))
    check row.conservativeMemoryBytes == quarter(2'u64 * GiB)
    # Nor did one of them enter the window, where it would lower the figure
    # at the next success, which recomputes it.
    check row.peakWindow.len == 3
    row.learn(success(2'u64 * GiB), 15'u64)
    check row.conservativeMemoryBytes == quarter(2'u64 * GiB)

  test "the peak of the tree's own leaf counts whole beside the mark":
    # The recorded peak covers part of the tree, the cap block's all of it.
    # Mutation: judging the finish by the mark alone (no figure is founded).
    var row: LearnedEstimateRow
    var killed = partial(17'u64 * MiB)
    killed.memoryCap = FinishMemoryCap(present: true, basis: mcbBudget,
      capBytes: 16'u64 * GiB, treePeakBytes: 2'u64 * GiB,
      peakSource: mpsCgroup)
    for i in 1 .. 3:
      row.learn(killed, uint64(i))
    check row.conservativeMemoryBytes == quarter(2'u64 * GiB)
    # Not a walk's, which can miss a process. Mutation: any block's peak.
    var walked: LearnedEstimateRow
    killed.memoryCap.peakSource = mpsPoll
    for i in 1 .. 3:
      walked.learn(killed, uint64(i))
    check walked.conservativeMemoryBytes == 0'u64

  test "it is no success, even when it reports one":
    # Mutation: taking the reported success at its word.
    var claimed = partial(17'u64 * MiB)
    claimed.finish = succeeded()
    # An old row's figure has no window behind it.
    var old = LearnedEstimateRow(sampleCount: 4'u32,
      conservativeMemoryBytes: 5'u64 * GiB)
    old.learn(claimed, 1'u64)
    check old.conservativeMemoryBytes == 5'u64 * GiB
    # Two memory kills keep their say, however many such finishes follow.
    var killed: LearnedEstimateRow
    for i in 1 .. 2:
      killed.learn(oomKill(3'u64 * GiB), uint64(i))
    let figure = killed.conservativeMemoryBytes
    check figure > 0'u64
    for i in 3 .. 14:
      killed.learn(claimed, uint64(i))
    check killed.conservativeMemoryBytes == figure
    # It never raises M, and the row still names the outcome reported.
    claimed.memoryCap = FinishMemoryCap(present: true, basis: mcbBudget,
      capBytes: 16'u64 * GiB, treePeakBytes: 17'u64 * MiB,
      peakSource: mpsPoll)
    killed.learn(claimed, 15'u64)
    check killed.maxObservedPeakBytes == 0'u64
    check killed.lastOutcome == uint32(ord(lfSucceeded))

  test "a partly counted memory kill is still a memory kill":
    # Mutation: leaving every partly counted finish out of the two-kill rule.
    var row: LearnedEstimateRow
    for i in 1 .. 3:
      row.learn(success(4'u64 * GiB), uint64(i))
    row.learn(oomKill(4'u64 * GiB), 4'u64)
    check row.conservativeMemoryBytes == 5'u64 * GiB
    var kill = oomKill(4'u64 * GiB)
    kill.partialTree = true
    row.learn(kill, 5'u64)
    check row.conservativeMemoryBytes == 8'u64 * GiB

  test "control: the same finishes with the whole tree counted do count":
    var row: LearnedEstimateRow
    for i in 1 .. 3:
      var whole = partial(17'u64 * MiB)
      whole.partialTree = false
      row.learn(whole, uint64(i))
    check row.conservativeMemoryBytes == quarter(17'u64 * MiB)

suite "kills need a second kill":
  proc settled(): LearnedEstimateRow =
    for i in 1 .. 3:
      result.learn(success(GiB), uint64(i))
    doAssert result.conservativeMemoryBytes == quarter(GiB)

  test "one OOM kill is recorded; a second within the last 8 doubles":
    var row = settled()
    row.learn(oomKill(3'u64 * GiB), 10'u64)
    check row.conservativeMemoryBytes == quarter(GiB)
    check row.lastOutcome == uint32(ord(lfOomKilled))
    row.learn(oomKill(2'u64 * GiB), 11'u64)
    # 2 × max(the larger kill's peak, the lease's memory)
    check row.conservativeMemoryBytes == 6'u64 * GiB

  test "a kill at the kill figure counts as a kill; a timeout does not":
    var row = settled()
    row.learn(killAtK(3'u64 * GiB), 10'u64)
    check row.conservativeMemoryBytes == quarter(GiB)
    let timeout = LeaseFinishedMessage(finish: timedOut(killedBySignal(9'u32)),
      peakMemoryBytes: 8'u64 * GiB)
    row.learn(timeout, 11'u64)
    # Not a peak of the command, and not a memory kill.
    check row.conservativeMemoryBytes == quarter(GiB)
    row.learn(oomKill(GiB), 12'u64)
    check row.conservativeMemoryBytes == 6'u64 * GiB

  test "the lease's memory, when larger than both kills' peaks":
    var row = settled()
    row.learn(oomKill(100'u64 * MiB), 10'u64, leaseMemory = 2'u64 * GiB)
    row.learn(oomKill(200'u64 * MiB), 11'u64, leaseMemory = 2'u64 * GiB)
    check row.conservativeMemoryBytes == 4'u64 * GiB

  test "an OOM kill with no measured peak still counts":
    # A launcher that measured nothing still reports the kill, and the
    # figure uses max(peak, the lease's memory), which a peak of 0 leaves
    # meaningful. Mutation: dropping a finish with no peak before it is
    # recorded (it then teaches nothing, and the row is never written).
    var row: LearnedEstimateRow
    let unmeasured = LeaseFinishedMessage(
      finish: oomKilled(killedBySignal(9'u32)))
    check learnFromFinish(row, unmeasured, 0'u64, 2'u64 * GiB, 1'u64)
    check row.conservativeMemoryBytes == 0'u64
    check learnFromFinish(row, unmeasured, 0'u64, 2'u64 * GiB, 2'u64)
    check row.conservativeMemoryBytes == 4'u64 * GiB
    check row.peakWindow.len == 0

  test "a kill older than the last 8 finishes no longer counts":
    var row = settled()
    row.learn(oomKill(3'u64 * GiB), 10'u64)
    row.learn(oomKill(2'u64 * GiB), 11'u64)
    check row.conservativeMemoryBytes == 6'u64 * GiB
    for i in 1 .. 6:
      row.learn(success(GiB), 20'u64 + uint64(i))
    # Both kills are still among the last 8.
    check row.conservativeMemoryBytes == 6'u64 * GiB
    row.learn(success(GiB), 30'u64)
    # The first kill has 8 finishes after it: one kill left.
    check row.conservativeMemoryBytes == quarter(GiB)

suite "rows learned before the window, warnings and stops":
  test "an old row's figure is recomputed by its next finish":
    var row = LearnedEstimateRow(conservativeMemoryBytes: 10'u64 * GiB,
      recentPeakMemoryBytes: 8'u64 * GiB, maxObservedPeakBytes: 8'u64 * GiB,
      sampleCount: 40'u32)
    row.learn(success(GiB), 1'u64)
    # One peak in the window: no learned figure yet.
    check row.conservativeMemoryBytes == 0'u64
    check row.maxObservedPeakBytes == 8'u64 * GiB

  test "a run past a warning enters the window; one stopped at a cap does not":
    var row: LearnedEstimateRow
    let warned = LeaseFinishedMessage(finish: succeeded(),
      peakMemoryBytes: 2'u64 * GiB,
      memoryCap: FinishMemoryCap(present: true, basis: mcbLearned,
        capBytes: GiB, treePeakBytes: 2'u64 * GiB, peakSource: mpsCgroup,
        exceededAdvisory: true))
    for i in 1 .. 3:
      row.learn(warned, uint64(i))
    check row.conservativeMemoryBytes == quarter(2'u64 * GiB)
    # A warning is not learned as the command's size.
    check row.maxObservedPeakBytes == 0'u64
    let refused = LeaseFinishedMessage(finish: failed(1'u32),
      peakMemoryBytes: 30'u64 * GiB,
      memoryCap: FinishMemoryCap(present: true, basis: mcbLearned,
        capBytes: GiB, treePeakBytes: 30'u64 * GiB, peakSource: mpsCgroup,
        capReached: true))
    for i in 4 .. 8:
      row.learn(refused, uint64(i))
    check row.conservativeMemoryBytes == quarter(2'u64 * GiB)
    check row.lastBreachPeakBytes == 30'u64 * GiB
