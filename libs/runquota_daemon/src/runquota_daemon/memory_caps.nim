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
from runquota_protocol import WarnFirstMinor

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

proc grantMemoryCap*(maxPeakBytes, declaredBytes, budgetBytes,
                     othersBytes: uint64; factorMilli: uint32;
                     recordedFinishes = MinLearnedCapFinishes;
                     maxPeakUnixMillis = 0'u64;
                     maxPeakSession = "";
                     stateDependentPeak = false): GrantMemoryCap =
  ## The cap of a host lease with a memory dimension, from the command's
  ## largest successful peak (M), its declared cap (D), the target machine's
  ## memory budget (B) and what admission keeps from this lease on that
  ## machine at the grant (H): the memory every OTHER lease there holds, plus
  ## the reserved memory of every other class that the class does not hold
  ## (the same figure admission charges it, `protectedFrom` in the daemon):
  ##
  ## * M > 0 and at least `MinLearnedCapFinishes` finishes recorded:
  ##   min(B, max(⌈f × M⌉, 1 GiB, D)), basis `learned`, or `declared` when D
  ##   is the larger. The 1 GiB floor (`MinLearnedMemoryCapBytes`) and the
  ##   finish count keep a peak from a run that did no work (an incremental
  ##   compiler finding everything fresh) from capping the next real one;
  ## * M > 0 with fewer finishes recorded: as if M were 0, below;
  ## * a lease whose request said its peak depends on state outside the
  ##   command (`stateDependentPeak`, `StateDependentPeakBit`): as if M were
  ##   0, below, however many finishes are recorded. Arming and the floor
  ##   cannot settle such a command: an up-to-date cargo run peaks at 25 MiB
  ##   and the next one that compiles at 1.3 GiB, so after three no-op
  ##   finishes even the 1 GiB floor kills it. Only the client knows its
  ##   command keeps state between runs, so it is the client that says so;
  ## * M = 0, D > 0: min(B, max(D, B − H)), basis `declared` when D is the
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
    previousMaxSession: maxPeakSession)
  # `previousMaxBytes` above still reports M for a state-dependent lease:
  # the report and the inspection output name the largest successful peak
  # even where it is not used as a bound.
  if maxPeakBytes > 0'u64 and recordedFinishes >= MinLearnedCapFinishes and
      not stateDependentPeak:
    let learned = max(learnedCapBytes(maxPeakBytes, factor), MinLearnedMemoryCapBytes)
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
  ## the kill figure goes (`WarnFirstMinor`). A client below the minor kills
  ## at the cap it is given, so a `learned` or `declared` cap with a kill
  ## figure goes to it as that figure with basis `budget`: it then kills
  ## only where a current client would, never warns, and its measured
  ## successes still raise M (the learned figures do not depend on the
  ## basis of a clean finish). Every other block goes as it is.
  result = cap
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

proc learnFromFinish*(row: var LearnedEstimateRow; finish: LeaseFinishedMessage;
                      observedPeakBytes, leaseMemoryBytes,
                      nowMillis: uint64; sessionName = ""): bool =
  ## Fold one finish into the command's learned row. Returns false when the
  ## finish teaches nothing and the row must not be written (no peak was
  ## observed and nothing was breached): a row is never created out of a
  ## finish that carried no figure.
  ##
  ## THE RULES (each one is a sentence of the memory-cap design, in order):
  ##
  ## 1. A BREACH DOES NOT CHANGE M. A cap-exceeded finish, or a block
  ##    flagged `capReached` or `exceededAdvisory`, of basis `learned`,
  ##    `declared`, `run-size` or `run-lifted`, leaves M alone: exceeding the
  ##    cap is an issue to report, and learning it would make the next cap
  ##    follow the regression. The row records the outcome and the breach's
  ##    cap, peak and time, so the report can say what was exceeded and
  ##    when. A tree that passed its cap and RAN ON (`exceededAdvisory`
  ##    without a kill: a warning under warn-first, or an advisory breach)
  ##    raises the conservative figure to 1.25 × its peak, since admission
  ##    must charge what it used (amended 2026-12-08).
  ## 2. A BREACH OF A `budget` CAP THAT STOPPED THE TREE (a cap kill or a
  ##    `capReached` block; one that only warned takes rule 1's 1.25 ×) is
  ##    not a regression -- the command has no recorded maximum and the host
  ##    was short -- so it is treated as an outside kill: the conservative figure becomes max(current, 2 ×
  ##    max(peak, the lease's memory)), so the next run waits for more room;
  ##    M is unchanged and the breach is recorded.
  ## 3. AN `lfOomKilled` FINISH raises the admission figure only: max(current,
  ##    2 × max(peak, the lease's memory)); M never changes.
  ## 4. ANY OTHER FINISH sets the conservative figure to max(1.25 × peak,
  ##    current).
  ## 5. ONLY A MEASURED SUCCESS RAISES M: max(M, the block's tree peak) for an
  ##    `lfSucceeded` finish whose block is present and flags no breach. A
  ##    peak from `ru_maxrss` or tree sampling never feeds M: those are lower
  ##    bounds of another mechanism, and a cap computed from one would kill a
  ##    healthy tree whose memory is spread over several processes.
  ##
  ## The conservative figure never decreases, as before.
  let capBlock = finish.memoryCap
  let breach = finishBreachesCap(finish)
  let measuredSuccess = finish.finish.kind == lfSucceeded and
    capBlock.present and not breach
  if observedPeakBytes == 0'u64 and not breach and
      not (measuredSuccess and capBlock.treePeakBytes > 0'u64):
    return false
  row.sampleCount += 1'u32
  row.lastOutcome = uint32(ord(finish.finish.kind))
  row.updatedUnixMillis = nowMillis
  if breach:
    # The peak that passed the cap is the one the cap's own mechanism
    # measured; a launcher that sent no block (impossible for a cap kill,
    # which the decoder refuses without one) leaves the observed peak.
    let breachPeak =
      if capBlock.present and capBlock.treePeakBytes > 0'u64: capBlock.treePeakBytes
      else: observedPeakBytes
    row.lastBreachCapBytes = capBlock.capBytes
    row.lastBreachPeakBytes = breachPeak
    row.lastBreachUnixMillis = nowMillis
    # A `budget` block with `capReached` is a tree held at the memory not
    # promised to others (an allocation refused there): the host was short,
    # so it doubles below. Any other block flagged `exceededAdvisory`
    # whose tree was not killed ran on.
    let ranOn = capBlock.exceededAdvisory and
      finish.finish.kind != lfCapExceeded and
      not (capBlock.basis == mcbBudget and capBlock.capReached)
    if ranOn:
      # A TREE THAT PASSED ITS CAP AND RAN ON (a warning in kill mode, or
      # an advisory breach, of any basis) used that memory: admission must
      # charge it, or a command that keeps warning is admitted at its old
      # size while it runs at the new one. M stays: the breach is still
      # not learned as the command's size. Checked BEFORE the budget rule:
      # doubling is for a tree the host's shortage stopped, and nothing
      # stopped this one (clarified 2026-12-09; doubling an advisory
      # `budget` breach made one key's admission figure 97% of a host).
      let scaled = saturatingMul(breachPeak, 125'u64) div 100'u64
      row.conservativeMemoryBytes = max(row.conservativeMemoryBytes,
        max(breachPeak, scaled))
    elif capBlock.basis == mcbBudget:
      row.conservativeMemoryBytes = max(row.conservativeMemoryBytes,
        doubledFor(breachPeak, leaseMemoryBytes))
    return true
  if observedPeakBytes > 0'u64:
    row.recentPeakMemoryBytes = observedPeakBytes
  if finish.finish.kind == lfOomKilled:
    row.conservativeMemoryBytes = max(row.conservativeMemoryBytes,
      doubledFor(observedPeakBytes, leaseMemoryBytes))
  elif observedPeakBytes > 0'u64:
    let scaled = saturatingMul(observedPeakBytes, 125'u64) div 100'u64
    row.conservativeMemoryBytes = max(row.conservativeMemoryBytes,
      max(observedPeakBytes, scaled))
  if measuredSuccess:
    if capBlock.treePeakBytes > row.maxObservedPeakBytes:
      # where the new maximum came from (CapProvenanceMinor)
      row.maxPeakUnixMillis = nowMillis
      row.maxPeakSession = sessionName
    row.maxObservedPeakBytes = max(row.maxObservedPeakBytes,
      capBlock.treePeakBytes)
  true
