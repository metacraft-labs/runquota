## The daemon's half of the per-task memory cap: the figure a grant carries,
## and what a finish teaches the command's learned row.
##
## PURE, AND SEPARATE FROM THE DAEMON, so each rule can be stated over plain
## numbers and asserted without a socket; `runquota_daemon` supplies the
## figures it holds (the machine's budget, what other leases hold, the
## command's row) and stores what comes back.
##
## THE CAP IS NOT ADMISSION. Admission charges a lease's effective memory to
## the host ledger before it starts; the cap is a ceiling the LAUNCHER puts on
## the tree once it runs, which kills only that tree when it is passed. The
## cap is therefore never raised to the reservation, to a client estimate or
## to the conservative figure, and it never lowers them: a cap below the
## effective memory (after a host OOM raised the conservative figure) is
## possible and correct, because admission over-reserves and the cap still
## catches a regression. `runquotad` computes the figure and never touches a
## cgroup, a job or a process.

import runquota_core/memory_cap
import runquota_persistence/types
import runquota_protocol/types as protocolTypes
from runquota_protocol import WarnFirstMinor, CorroboratedPeakMinor,
  PeakOriginMinor

const DeclarationScope* = "declared:"
  ## The estimate-table scope that holds GROWTH DECLARATIONS
  ## (`runquota expect-growth`). A declaration is about a COMMAND, not about
  ## which launcher ran it: the learned rows are scoped by the launching
  ## session's name (`session:runquota run`, `session:reprobuild action`, ...)
  ## and a request to declare growth names no session, so a declaration kept
  ## in one launcher's scope would be invisible to the others. One row per
  ## command stats id in this scope holds the declaration (its other figures
  ## stay 0), and every grant of that id reads it whichever launcher asked.
  ## A session scope always starts with `session:`, so no session can name
  ## this one.

const MaxDeclarations* = 4096
  ## The most growth declarations one daemon holds. Each is kept in memory
  ## and read by every grant of its command, and any local peer may make
  ## one, so the number is bounded; a declaration past it is refused with a
  ## message saying so, never silently dropped.

const MaxDeclarationsPerUid* = 256
  ## The most of those `MaxDeclarations` one uid other than root holds.
  ## The table is host-wide and a declaration can be freed only by the uid
  ## that made it or by root, so without a per-uid share one user could
  ## take every place and leave the others unable to declare until root
  ## reset them. Root has no share of its own: it is the one that can free
  ## any place. A declaration past the share is refused naming it.

proc saturatingMul(a, b: uint64): uint64 =
  if a != 0'u64 and b > high(uint64) div a: high(uint64) else: a * b

proc learnedCapBytes*(maxPeakBytes: uint64; factorMilli: uint32): uint64 =
  ## ⌈f × M⌉ with the factor in thousandths, saturating instead of wrapping:
  ## a peak large enough to overflow is clamped to the budget by the caller
  ## anyway, and a wrapped product would be a tiny cap that kills the run.
  let product = saturatingMul(maxPeakBytes, uint64(factorMilli))
  if product == high(uint64): high(uint64)
  else: product div 1000'u64 + (if product mod 1000'u64 != 0'u64: 1'u64
    else: 0'u64)

proc effectiveFactorMilli*(configured: uint32): uint32 =
  ## The factor in force: the configured one, or the default when nothing
  ## configured one (0, a configuration that never went through the host
  ## file's reader). The reader refuses a factor below the floor, so a
  ## non-zero value here is always at least `MinMemoryCapFactorMilli`.
  if configured == 0'u32: DefaultMemoryCapFactorMilli else: configured

const BudgetCapRoomFloorDivisor* = 16'u64
  ## On a machine whose budget is under 16 GiB the room floor is a
  ## sixteenth of the budget rather than 1 GiB (`budgetCapRoomFloor`).

proc budgetCapRoomFloor*(budgetBytes: uint64): uint64 =
  ## The least room a first run is granted into: 1 GiB
  ## (`MinLearnedMemoryCapBytes`, the floor a learned cap never goes below
  ## either), or a sixteenth of the budget on a machine under 16 GiB, where
  ## 1 GiB would be most of it and a queue of small first runs could only
  ## run one or two at a time.
  min(MinLearnedMemoryCapBytes, budgetBytes div BudgetCapRoomFloorDivisor)

proc budgetCapRoomNeeded*(statedBytes, conservativeBytes, recentPeakBytes,
                          lastBreachPeakBytes, budgetBytes: uint64;
                          reservedElsewhereBytes = 0'u64): uint64 =
  ## The room a lease whose cap would have basis `budget` must be granted
  ## into: the cap is that room, and a run that grows past it is killed.
  ##
  ## * when the client stated the run's peak (an expected peak,
  ##   `--expect-mem`), THE STATEMENT ALONE, below the floor or a recorded
  ##   figure too: the caller's statement about this run decides, as it does
  ##   for admission. Otherwise an old large run would hold every later one,
  ##   with nothing its caller could say to lower it;
  ## * otherwise the floor (`budgetCapRoomFloor`), raised to everything
  ##   recorded for the command: its conservative figure, its recent peak,
  ##   and the peak of its last breach -- a KILLED run's peak counts,
  ##   because it is a lower bound of what the command needs;
  ## * never above the budget less `reservedElsewhereBytes`, what other
  ##   classes' reservations keep from this request for good: that is the
  ##   most room it can ever have, on an empty machine, so a figure past it
  ##   would make it wait for ever. A recorded peak is not checked against
  ##   the machine when a request is made, so it can be past it.
  ##
  ## Limited, not refused: a recorded peak is history. Refusing on it would
  ## shut the command out for good, with the most this machine can give
  ## never tried.
  let attainable =
    if reservedElsewhereBytes >= budgetBytes: 0'u64
    else: budgetBytes - reservedElsewhereBytes
  if statedBytes > 0'u64:
    return min(statedBytes, attainable)
  result = max(budgetCapRoomFloor(budgetBytes), max(conservativeBytes,
    max(recentPeakBytes, lastBreachPeakBytes)))
  result = min(result, attainable)

proc grantMemoryCap*(corroboratedPeakBytes, declaredBytes, budgetBytes,
                     othersBytes: uint64; factorMilli: uint32;
                     maxPeakBytes = 0'u64;
                     maxPeakUnixMillis = 0'u64;
                     maxPeakSession = "";
                     stateDependentPeak = false): GrantMemoryCap =
  ## The cap of a host lease with a memory dimension, from the command's
  ## corroborated peak (P, `corroboratedPeakBytes`), its declared cap (D),
  ## the target machine's memory budget (B) and what admission keeps from
  ## this lease on that machine at the grant (H): the memory every OTHER
  ## lease there holds, plus the reserved memory of every other class that
  ## the class does not hold (the same figure admission charges it,
  ## `protectedFrom` in the daemon). The command's largest successful peak
  ## (M, `maxPeakBytes`) and where it came from are reported in the grant
  ## and bound nothing (since 2026-12-10; before, the cap was f × M):
  ##
  ## * P > 0: min(B, max(⌈f × P⌉, 1 GiB, D)), basis `learned`, or
  ##   `declared` when D is the larger. P is defined only once three runs
  ##   of the command corroborate it (`corroboratedPeakBytes`), so no single
  ##   run, an outlier or one that did no work, sets a cap; the 1 GiB floor
  ##   (`MinLearnedMemoryCapBytes`) keeps several no-op runs (an incremental
  ##   compiler finding everything fresh) from capping the next real one;
  ## * a lease whose request said its peak depends on state outside the
  ##   command (`stateDependentPeak`, `StateDependentPeakBit`): as if P were
  ##   0, below. Corroboration and the floor cannot settle such a command:
  ##   an up-to-date cargo run peaks at 25 MiB and the next one that
  ##   compiles at 1.3 GiB, so after three no-op runs even the 1 GiB floor
  ##   kills it. Only the client knows its command keeps state between
  ##   runs, so it is the client that says so;
  ## * P = 0, D > 0: min(B, max(D, B − H)), basis `declared` when D is the
  ##   larger and `budget` otherwise -- a declaration only ever raises a cap;
  ## * otherwise B − H, basis `budget`: the memory admission had not promised
  ##   to anyone else, another lease or another class's reservation, when
  ##   this lease was granted. The lease was admitted, so
  ##   this is at least its own effective memory, and the cap never undercuts
  ##   what admission charged. A breach of it is not a regression: the
  ##   command has no recorded maximum and the host was short.
  ##
  ## WARN FIRST, KILL AT THE BUDGET (operator decision 2026-12-07). A
  ## `learned` or `declared` cap is a warning threshold, and the grant also
  ## carries the kill figure K = min(B, max(the cap, B − H)) in `killBytes`:
  ## a kill-mode launcher enforces K and only warns at the cap. K is never
  ## below the cap, so no run is killed sooner than the cap alone would
  ## have killed it, and it is fixed at the grant like the `budget` cap. A
  ## `budget` cap has none: its cap already is B − H.
  let factor = effectiveFactorMilli(factorMilli)
  let free =
    if othersBytes >= budgetBytes: 0'u64 else: budgetBytes - othersBytes
  result = GrantMemoryCap(known: true, previousMaxBytes: maxPeakBytes,
    factorMilli: factor, budgetBytes: budgetBytes,
    provenanceKnown: maxPeakUnixMillis > 0'u64,
    previousMaxUnixMillis: maxPeakUnixMillis,
    previousMaxSession: maxPeakSession,
    corroboratedPeakBytes: corroboratedPeakBytes)
  # `previousMaxBytes` and `corroboratedPeakBytes` above are reported for a
  # state-dependent lease too: the report and the inspection output name
  # them even where they are not used as a bound.
  if corroboratedPeakBytes > 0'u64 and not stateDependentPeak:
    let learned = max(learnedCapBytes(corroboratedPeakBytes, factor),
      MinLearnedMemoryCapBytes)
    if declaredBytes > learned:
      result.capBytes = min(budgetBytes, declaredBytes)
      result.basis = mcbDeclared
    else:
      result.capBytes = min(budgetBytes, learned)
      result.basis = mcbLearned
  else:
    # A DECLARATION ONLY RAISES A CAP. With no recorded maximum the cap
    # would otherwise be the free budget, and a declaration smaller than
    # that would LOWER it -- turning "this command is expected to grow" into
    # a tighter limit than the command had before anyone said anything. So
    # the declaration stands only where it is the larger figure.
    if declaredBytes > free:
      result.capBytes = min(budgetBytes, declaredBytes)
      result.basis = mcbDeclared
    else:
      result.capBytes = free
      result.basis = mcbBudget
  if result.basis in {mcbLearned, mcbDeclared}:
    result.killBytes = min(budgetBytes, max(result.capBytes, free))

proc capForClientMinor*(cap: GrantMemoryCap; clientMinor: uint16):
    GrantMemoryCap =
  ## The cap block a client that announced `clientMinor` is sent, as far as
  ## the kill figure (`WarnFirstMinor`) and the corroborated peak
  ## (`CorroboratedPeakMinor`) go. A client below `WarnFirstMinor` kills
  ## at the cap it is given, so a `learned` or `declared` cap with a kill
  ## figure goes to it as that figure with basis `budget`: it then kills
  ## only where a current client would, never warns, and its measured
  ## successes still raise M (the learned figures do not depend on the
  ## basis of a clean finish). A client below `CorroboratedPeakMinor`
  ## would refuse the bytes of P after the block, so it is sent none; one
  ## below `PeakOriginMinor` likewise the origin after P.
  ## Every other block goes as it is.
  result = cap
  if clientMinor < CorroboratedPeakMinor:
    result.corroboratedPeakBytes = 0'u64
  if clientMinor < PeakOriginMinor:
    result.corroboratedPeakOrigin = PeakOrigin()
  if clientMinor < WarnFirstMinor and cap.known and cap.killBytes > 0'u64:
    result.capBytes = cap.killBytes
    result.basis = mcbBudget
    result.killBytes = 0'u64

proc finishBreachesCap*(finish: LeaseFinishedMessage): bool =
  ## A finish that passed its cap: killed by it, or a block that says an
  ## allocation was refused at it or that it was passed in advisory mode.
  finish.finish.kind == lfCapExceeded or finish.memoryCap.breached

proc doubledFor(peakBytes, leaseMemoryBytes: uint64): uint64 =
  saturatingMul(max(peakBytes, leaseMemoryBytes), 2'u64)

proc withQuarter(bytes: uint64): uint64 =
  ## 1.25 × `bytes`, saturating, and never below `bytes` itself.
  max(bytes, saturatingMul(bytes, 125'u64) div 100'u64)

proc corroboratedPeakBytes*(window: openArray[uint64]): uint64 =
  ## THE CORROBORATED PEAK P of a peak window: its SECOND-LARGEST entry,
  ## defined only once it holds `MinLearnedCapFinishes` (3) peaks; 0
  ## before. One run alone can never set it: it takes two runs at a level.
  ## With 8 peaks it is about the 88th percentile; with 3, the middle one.
  if window.len < int(MinLearnedCapFinishes):
    return 0'u64
  var largest, second = 0'u64
  for peak in window:
    if peak >= largest:
      second = largest
      largest = peak
    elif peak > second:
      second = peak
  second

proc corroboratedPeakBytes*(row: LearnedEstimateRow): uint64 =
  ## The row's P (`corroboratedPeakBytes` over its `peakWindow`).
  corroboratedPeakBytes(row.peakWindow)

proc corroboratedPeakOrigin*(row: LearnedEstimateRow): PeakOrigin =
  ## The run the row's P is the peak of: the newest of its `peakRuns` with
  ## exactly that peak. Not recorded when the row has no P, or when P comes
  ## from a peak recorded before origins were.
  let p = corroboratedPeakBytes(row.peakWindow)
  if p == 0'u64:
    return
  for i in countdown(row.peakRuns.high, 0):
    if row.peakRuns[i].peakBytes == p:
      return PeakOrigin(ending: row.peakRuns[i].ending,
        endingCode: row.peakRuns[i].endingCode,
        unixMillis: row.peakRuns[i].unixMillis,
        windowPeaks: uint32(row.peakWindow.len))

proc memoryKillFigure(finishes: openArray[MemoryFinish]): uint64 =
  ## What a command's memory kills raise its admission figure to: 2 × max(the
  ## larger kill's peak, the memory the killed lease held) once at least two
  ## of `finishes` are memory kills; 0 before.
  var kills = 0
  for finish in finishes:
    if finish.kind == mfMemoryKill:
      inc kills
      result = max(result,
        doubledFor(finish.peakBytes, finish.leaseMemoryBytes))
  if kills < 2:
    result = 0'u64

proc corroboratedAdmissionBytes*(row: LearnedEstimateRow): uint64 =
  ## THE LEARNED ADMISSION FIGURE (the row's conservative figure) under
  ## corroboration: 1.25 × P, or 0 when the row has no P. When at least two
  ## of the command's recent finishes (`recentFinishes`, the last
  ## `PeakWindowSize`) were memory kills, it is at least 2 × max(the larger
  ## kill's peak, the memory the killed lease held). One kill alone is
  ## recorded and raises nothing: the host may have been short for reasons
  ## of its own, and a kill corroborated by another kill is evidence.
  max(withQuarter(corroboratedPeakBytes(row)),
    memoryKillFigure(row.recentFinishes))

proc grantMemoryCapFor*(row: LearnedEstimateRow; declaredBytes, budgetBytes,
                        othersBytes: uint64; factorMilli: uint32;
                        stateDependentPeak = false): GrantMemoryCap =
  ## `grantMemoryCap` from a command's learned row: its P, its M and M's
  ## provenance.
  grantMemoryCap(corroboratedPeakBytes(row), declaredBytes, budgetBytes,
    othersBytes, factorMilli, row.maxObservedPeakBytes,
    row.maxPeakUnixMillis, row.maxPeakSession, stateDependentPeak)

proc memoryFinishKind(finish: LeaseFinishedMessage): MemoryFinishKind =
  ## How a finish ended as far as the command's memory goes. A tree that
  ## ran to its own end (succeeded, failed by its exit status, crashed, or
  ## ran on past a warning) is a run of the command. A tree stopped for
  ## memory by something other than a cap of its own (an OOM kill; a kill
  ## or a refused allocation at the kill figure, which the launcher reports
  ## as a breach of a `budget` cap) is a memory kill. Anything else stopped
  ## it (a timeout, a cancellation, a failed launch, or its own learned,
  ## declared or per-run cap) and says nothing about either.
  let capBlock = finish.memoryCap
  let budget = capBlock.present and capBlock.basis == mcbBudget
  case finish.finish.kind
  of lfOomKilled:
    mfMemoryKill
  of lfCapExceeded:
    if budget: mfMemoryKill else: mfStopped
  of lfTimedOut, lfCancelled, lfLaunchFailed:
    mfStopped
  of lfSucceeded, lfFailed, lfCrashed:
    if capBlock.present and capBlock.capReached:
      if budget: mfMemoryKill else: mfStopped
    else:
      mfRanToEnd

proc keepNewest[T](items: var seq[T]; item: T) =
  ## Append `item`, keeping at most `PeakWindowSize` of the newest.
  items.add(item)
  while items.len > PeakWindowSize:
    items.delete(0)

proc peakRun(finish: LeaseFinish; peakBytes, nowMillis: uint64): PeakRun =
  ## The run a window peak came from. Only a finish that ran to its own end
  ## has one (`mfRanToEnd`): it succeeded, failed or crashed.
  result = PeakRun(peakBytes: peakBytes, unixMillis: nowMillis)
  case finish.kind
  of lfFailed:
    result.ending = reFailed
    result.endingCode = finish.exitCode
  of lfCrashed:
    result.ending = reCrashed
    result.endingCode = finish.crashSignal
  else:
    result.ending = reSucceeded

proc keepMemoryKill(finishes: var seq[MemoryFinish]; kill: MemoryFinish) =
  ## Append a memory kill, keeping at most `PeakWindowSize` finishes: the
  ## oldest one goes whose loss does not lower what the kills say
  ## (`memoryKillFigure`). Usually that is simply the oldest; when the oldest
  ## is a larger kill the figure rests on, a kill that says less must not
  ## take its place. The search always ends: without `kill` itself the list
  ## is the one it started from.
  let before = memoryKillFigure(finishes)
  finishes.add(kill)
  if finishes.len <= PeakWindowSize:
    return
  for i in 0 ..< finishes.len:
    var kept = finishes
    kept.delete(i)
    if memoryKillFigure(kept) >= before:
      finishes = kept
      return

proc jobLeftItsCgroup*(finish: LeaseFinishedMessage): bool =
  ## Whether a finish shows that the command ran, at least in part, outside
  ## the cgroup its launcher measured: one process alone was larger
  ## (`ru_maxrss`) than the whole cgroup's peak. A command that moves itself
  ## to another cgroup does that (`systemd-run --scope`): its processes are
  ## still the launcher's descendants, and their memory is charged elsewhere.
  finish.memoryCap.present and
    finish.memoryCap.peakSource == mpsCgroup and
    finish.memoryCap.treePeakBytes > 0'u64 and
    finish.totals.known and
    finish.totals.maxRssBytes > finish.memoryCap.treePeakBytes

proc blockCoversTree(finish: LeaseFinishedMessage): bool =
  ## Whether the finish's memory-cap block carries a peak that counted every
  ## process of the tree, reaped or not: its own cgroup leaf's or its job's,
  ## when the command stayed in it. The macOS walk can miss a process.
  finish.memoryCap.present and finish.memoryCap.treePeakBytes > 0'u64 and
    finish.memoryCap.peakSource in {mpsCgroup, mpsJob} and
    not jobLeftItsCgroup(finish)

proc learnFromFinish*(row: var LearnedEstimateRow; finish: LeaseFinishedMessage;
                      observedPeakBytes, leaseMemoryBytes,
                      nowMillis: uint64; sessionName = ""): bool =
  ## Fold one finish into the command's learned row. Returns false when the
  ## finish teaches nothing and the row must not be written (no peak was
  ## observed, nothing was breached, and it was not an OOM kill): a row is
  ## never created out of a finish that carried no figure.
  ##
  ## CORROBORATION (since 2026-12-10): no learned figure rests on one run.
  ##
  ## 1. THE PEAK WINDOW. A finish that ran to its own end (`mfRanToEnd`:
  ##    succeeded, failed by exit status, crashed, or ran on past a
  ##    warning) adds its peak to the row's window of the last
  ##    `PeakWindowSize`: the memory-cap block's tree peak when the block
  ##    is present, else the observed peak. A block that missed the command
  ##    (`jobLeftItsCgroup`) gives way to the observed peak, the largest of
  ##    all figures; otherwise the block's is taken even when tree sampling
  ##    saw more, because a sum of resident sets counts a shared page once
  ##    for each process. Successes and memory kills are
  ##    also recorded among the last `PeakWindowSize` finishes
  ##    (`recentFinishes`), a memory kill with its peak and its lease's
  ##    memory.
  ## 2. THE ADMISSION FIGURE is recomputed on every finish
  ##    (`corroboratedAdmissionBytes`): 1.25 × P, the window's
  ##    second-largest peak once it holds three, and 0 without P. So it
  ##    falls when the command's runs shrink, and an outlier never raises
  ##    it. Two memory kills among the recent finishes raise it to 2 ×
  ##    max(the larger kill's peak, the lease's memory); one does not.
  ##    A row learned before the window keeps its old figure until its
  ##    next success, which recomputes it under these rules.
  ##    ONLY A SUCCESS LOWERS IT. A run that failed or crashed may have
  ##    stopped before its real work, so its small peak says nothing; a
  ##    large one was really used. Its peak therefore enters the window only
  ##    when it is above P (there it can only raise P), and a finish that is
  ##    neither a success nor a memory kill does not count among the recent
  ##    finishes, where it would push an older kill out. A memory kill
  ##    never replaces a larger one the figure rests on (`keepMemoryKill`).
  ## 3. A BREACH IS RECORDED: a cap-exceeded finish, or a block flagged
  ##    `capReached` or `exceededAdvisory`, records the outcome and the
  ##    breach's cap, peak and time, so the report can say what was
  ##    exceeded and when. It never changes M.
  ## 4. ONLY A MEASURED SUCCESS RAISES M: max(M, the block's tree peak) for
  ##    an `lfSucceeded` finish whose block is present and flags no breach.
  ##    A peak from `ru_maxrss` or tree sampling never feeds M: those are
  ##    lower bounds of another mechanism. M is reported; it no longer sets
  ##    the cap, which is computed from P (`grantMemoryCap`).
  ## 5. A PEAK OF PART OF THE TREE IS A LOWER BOUND
  ##    (`LeaseFinishedMessage.partialTree`): it enters the window only when
  ##    the row has a P and the peak is above it, so it can raise the figure
  ##    and never lower it or found one. It is not the recent peak either.
  ##    Such a finish is no success for these rules, whatever it reports: as
  ##    one it would push an old memory kill out of the recent finishes, and
  ##    recompute an old row's figure from a window it did not fill.
  ##    THE CAP BLOCK MAY STILL HOLD THE WHOLE TREE'S PEAK, counted by the
  ##    tree's own leaf or job. These rules learn from that one, so the
  ##    finish is then judged as one that covers its tree.
  let capBlock = finish.memoryCap
  let partial = finish.partialTree and not blockCoversTree(finish)
  let breach = finishBreachesCap(finish)
  let succeededRun = finish.finish.kind == lfSucceeded and
    not partial
  let measuredSuccess = succeededRun and capBlock.present and not breach
  # AN OOM KILL ALWAYS TEACHES: it counts toward the two-kill rule, and
  # its figure is max(peak, the lease's memory), which a launcher that
  # measured nothing (peak 0) still leaves meaningful.
  if observedPeakBytes == 0'u64 and not breach and
      not (measuredSuccess and capBlock.treePeakBytes > 0'u64) and
      finish.finish.kind != lfOomKilled:
    return false
  row.sampleCount += 1'u32
  row.lastOutcome = uint32(ord(finish.finish.kind))
  row.updatedUnixMillis = nowMillis
  # The peak the cap's own mechanism measured, when the launcher sent one.
  let treePeak =
    if capBlock.present and capBlock.treePeakBytes > 0'u64 and
        not jobLeftItsCgroup(finish): capBlock.treePeakBytes
    else: observedPeakBytes
  if breach:
    row.lastBreachCapBytes = capBlock.capBytes
    # What passed the cap is what the cap's own mechanism measured.
    row.lastBreachPeakBytes =
      if capBlock.present and capBlock.treePeakBytes > 0'u64:
        capBlock.treePeakBytes
      else: observedPeakBytes
    row.lastBreachUnixMillis = nowMillis
  elif observedPeakBytes > 0'u64 and not partial:
    row.recentPeakMemoryBytes = observedPeakBytes
  let figureBefore = row.conservativeMemoryBytes
  let kind = memoryFinishKind(finish)
  case kind
  of mfRanToEnd:
    # Above P, a peak can only raise P, whichever older one it pushes out:
    # P or something larger stays in the window beside it. Without a P (0)
    # every peak is above it, and there is nothing to lower. A peak of part
    # of the tree founds no figure, so it also needs a P to be above.
    let corroborated = corroboratedPeakBytes(row)
    let entersWindow =
      if partial:
        corroborated > 0'u64 and treePeak > corroborated
      else:
        treePeak > 0'u64 and (succeededRun or treePeak > corroborated)
    if entersWindow:
      row.peakWindow.keepNewest(treePeak)
      row.peakRuns.keepNewest(peakRun(finish.finish, treePeak, nowMillis))
    if succeededRun:
      row.recentFinishes.keepNewest(MemoryFinish(kind: mfRanToEnd))
  of mfMemoryKill:
    row.recentFinishes.keepMemoryKill(MemoryFinish(kind: mfMemoryKill,
      peakBytes: treePeak, leaseMemoryBytes: leaseMemoryBytes))
  of mfStopped:
    discard
  row.conservativeMemoryBytes = corroboratedAdmissionBytes(row)
  if not succeededRun:
    # An old row's figure has no window behind it to recompute it from.
    row.conservativeMemoryBytes = max(row.conservativeMemoryBytes,
      figureBefore)
  if measuredSuccess:
    if capBlock.treePeakBytes > row.maxObservedPeakBytes:
      # where the new maximum came from (CapProvenanceMinor)
      row.maxPeakUnixMillis = nowMillis
      row.maxPeakSession = sessionName
    row.maxObservedPeakBytes = max(row.maxObservedPeakBytes,
      capBlock.treePeakBytes)
  true
