## The launcher's half of the per-task memory cap, shared by every launcher
## that runs a tree under a RunQuota lease (`runquota run`, `runquota acquire
## -- CMD`, `runquota jobserver`, `runWithLease`, and Reprobuild's per-action
## launch): what cap to apply, what to report with the finish, and how to say
## that a tree passed it.
##
## THE DAEMON COMPUTES THE CAP; THE LAUNCHER DECIDES WHAT TO DO WITH IT. The
## grant carries the figure (`GrantMemoryCap`). Whether it is enforced,
## measured or lifted is the host file's `[enforcement] memoryCap` and the
## per-run variable `RUNQUOTA_MEMORY_CAP`, both read by the launching client,
## and the enforcement is the platform's own mechanism in `runquota_process`.
## So this module is pure policy: no process is touched here.
##
## Static-helper rules apply (no `ref` types): `runquota_exec` is linked into
## the static helpers.

import std/[strutils, times]

import runquota_core/byte_sizes
import runquota_core/memory_cap
import runquota_process/types as processTypes
import runquota_protocol/types as protocolTypes

type
  MemoryCapResolution* = object
    ## What a launch does with the memory cap (`resolveMemoryCap`).
    capBytes*: uint64
      ## The cap to apply; 0 for none (`CommandSpec.memoryCapBytes`).
    action*: MemoryCapAction
      ## Enforce, or only measure and report (`CommandSpec.memoryCapAction`).
    measure*: bool
      ## Measure the tree with the cap's own mechanism, cap or not
      ## (`CommandSpec.memoryCapMeasure`): true whenever the tree is capped,
      ## and for a run whose cap is lifted where the host file has it on.
    modeOff*: bool
      ## The mode is off for this launch, so nothing about its memory is
      ## measured (`CommandSpec.memoryUnmeasured`). NOT the same as "no cap":
      ## a launch whose mode is on but that has no cap to apply (a daemon
      ## that granted none) is still measured where its tree is placed.
    basis*: MemoryCapBasis
      ## Where the applied cap came from: the grant's basis, or `run-size` /
      ## `run-lifted` from the variable. `mcbNone` when nothing is applied.
    warnBytes*: uint64
      ## WARN FIRST, KILL AT THE BUDGET: in kill mode, a `learned` or
      ## `declared` cap is a warning threshold, and `capBytes` is then the
      ## grant's kill figure. A tree whose peak passes this figure without
      ## reaching `capBytes` finishes with its own conclusion and a block
      ## flagged `exceededAdvisory`. 0 when the applied cap is itself the
      ## only figure (advisory mode, a `budget` cap, a run's size).
    reason*: string
      ## Why no cap is applied (empty when one is): for the launcher's
      ## verbose output and the capability record, never an error.
    fallback*: string
      ## Why a cap in KILL mode fell back to advisory, or "": a `learned` or
      ## `declared` grant whose kill figure the grant does not carry
      ## (`killFigureBytes` is 0). The tree is then measured and warned
      ## about, never killed. The launcher says this every time, and refuses
      ## the run under `RUNQUOTA_STRICT`. Worded by what the grant lacks;
      ## the launcher adds the daemon's protocol minor when that is the
      ## cause.
    error*: string
      ## A value of `RUNQUOTA_MEMORY_CAP` that is none of the accepted ones.
      ## The launcher refuses to launch and prints this: a typo in a switch
      ## that decides whether a tree may be killed must not be guessed at.

proc killFigureBytes*(grant: GrantMemoryCap): uint64 =
  ## The figure a kill-mode launcher enforces for a `learned` or `declared`
  ## grant: the grant's kill figure (`WarnFirstMinor`), never below its cap;
  ## from a daemon below the minor, which sends none, the machine's whole
  ## budget, since this client cannot know what other leases hold. 0 for
  ## any other grant, and when neither figure is known.
  if not grant.known or grant.basis notin {mcbLearned, mcbDeclared}:
    return 0'u64
  if grant.killBytes > 0'u64: max(grant.killBytes, grant.capBytes)
  elif grant.budgetBytes > 0'u64: max(grant.budgetBytes, grant.capBytes)
  else: 0'u64

proc warnFirstKillBytes*(resolution: MemoryCapResolution): uint64 =
  ## The kill figure of a warn-first launch, for its report; 0 otherwise.
  if resolution.warnBytes > 0'u64: resolution.capBytes else: 0'u64

proc applies*(resolution: MemoryCapResolution): bool =
  ## Whether the launch has anything to do for the cap: apply one, or
  ## measure a lifted run.
  resolution.capBytes > 0'u64 or resolution.measure

proc actionOf(mode: MemoryCapMode): MemoryCapAction =
  if mode == mcmAdvisory: mcaAdvisory else: mcaKill

proc resolveMemoryCap*(grant: GrantMemoryCap; hostMode: MemoryCapMode;
                       envValue: string; nested: bool;
                       modeReason = ""): MemoryCapResolution =
  ## THE SWITCH AND THE PER-RUN OVERRIDE. `hostMode` is the host file's
  ## `[enforcement] memoryCap` (`defaultMemoryCapMode` when absent or
  ## unreadable: `kill` on Linux and macOS, `off` on Windows);
  ## `envValue` is `RUNQUOTA_MEMORY_CAP` (empty when unset); `nested` is true
  ## for a launcher that itself runs inside a leased tree
  ## (`RUNQUOTA_PARENT_LEASE` set). `modeReason` says why `hostMode` is
  ## what it is when the launcher narrowed a default
  ## (`MemoryCapModeChoice.reason`); it is the reason given when that mode
  ## is off.
  ##
  ## * unset: the host file decides; with it on, the grant's cap in its mode.
  ## * `off`: the cap is LIFTED for this run. Where the host file has the cap
  ##   on, the tree is still measured as a capped tree would be, so a
  ##   successful run records its peak and the next cap follows it; where the
  ##   file has it off there is nothing to measure with.
  ## * `<size>` (`runquota_core/byte_sizes`): this run's
  ##   cap is that size, in the host file's mode, or `kill` when the file
  ##   leaves the cap off -- asking for a size is asking for a cap.
  ## * `advisory` / `kill`: that mode for this run, whatever the file says,
  ##   with the grant's cap.
  ## * `none`: the cap mode is off for this run, whatever the file says:
  ##   no cap and no measurement, the tree launched exactly as with the
  ##   host file's `memoryCap = "off"`. Unlike `off`, which lifts the cap
  ##   but still measures the tree so the next cap follows it. The cap is
  ##   on by default on Linux and macOS, so this is how a single run (the
  ##   overhead gate's bottom arm, a user ruling the cap out) runs without
  ##   the mechanism at all.
  ## * anything else is refused, naming the variable (`error`).
  ##
  ## A NESTED LAUNCHER APPLIES NO CAP, as it applies no placement: its tree
  ## is already inside its parent's, and so inside its parent's cap. A grant
  ## without a cap (an older daemon, a lease without a memory dimension)
  ## leaves nothing to apply unless the variable names a size.
  let value = envValue.strip()
  var runSize = 0'u64
  var mode = hostMode
  var lifted = false
  var noneForRun = false
  case value
  of "":
    discard
  of "off":
    lifted = true
  of "none":
    mode = mcmOff
    noneForRun = true
  of "advisory":
    mode = mcmAdvisory
  of "kill":
    mode = mcmKill
  else:
    if not parseByteSize(value, runSize):
      result.error = MemoryCapEnvVar & " must be off, none, advisory, " &
        "kill or a size (" & ByteSizeForms & "), got `" & envValue & "`"
      return
  if nested:
    result.reason = "inside the tree of a parent lease, whose launcher " &
      "applies the cap"
    return
  if lifted:
    result.basis = mcbRunLifted
    result.capBytes = 0'u64
    result.measure = hostMode != mcmOff
    result.modeOff = hostMode == mcmOff
    result.action = actionOf(hostMode)
    result.reason = "lifted for this run by " & MemoryCapEnvVar & "=off"
    return
  if runSize > 0'u64:
    result.capBytes = runSize
    result.basis = mcbRunSize
    result.measure = true
    result.action = if hostMode == mcmOff: mcaKill else: actionOf(hostMode)
    return
  if mode == mcmOff:
    result.modeOff = true
    result.reason =
      if noneForRun: "memory cap off for this run (" & MemoryCapEnvVar &
        "=none)"
      elif modeReason.len > 0: modeReason
      else: "memory cap off (the host file's [enforcement] memoryCap is " &
        "off, or absent on an OS where the cap is off by default)"
    return
  if not grant.known:
    result.reason = "the daemon granted no memory cap"
    return
  if grant.capBytes == 0'u64:
    # A budget cap on a machine every byte of which other leases hold. The
    # lease was admitted, so this cannot arise unless the budget shrank
    # under it; a 0 cap would kill the tree on its first page, so none.
    result.reason = "the granted memory cap is 0 bytes"
    return
  result.capBytes = grant.capBytes
  result.basis = grant.basis
  result.measure = true
  result.action = actionOf(mode)
  # WARN FIRST, KILL AT THE BUDGET (operator decision 2026-12-07): a kill
  # at a cap learned from the command's history, or declared for it, cost
  # legitimate work whenever one command id covered runs of unlike size. So
  # in kill mode such a cap only warns, and the mechanism enforces the
  # memory nobody else was promised. Without a kill figure the cap is not
  # enforced at all: measured and reported, as in advisory mode.
  if result.action == mcaKill and grant.basis in {mcbLearned, mcbDeclared}:
    let kill = killFigureBytes(grant)
    if kill > 0'u64:
      result.warnBytes = grant.capBytes
      result.capBytes = kill
    else:
      result.action = mcaAdvisory
      result.fallback = "the grant's " &
        (if grant.basis == mcbLearned: "learned" else: "declared") &
            " cap of " &
        $grant.capBytes & " bytes comes with no kill figure and no memory " &
        "budget, so nothing can be enforced: the cap is advisory"

proc applyMemoryCap*(spec: var CommandSpec; resolution: MemoryCapResolution) =
  ## Put the resolved cap on a launch. Nothing is applied for a resolution
  ## that carries an error: the launcher refuses before it gets here.
  if resolution.error.len > 0:
    return
  spec.memoryCapBytes = resolution.capBytes
  spec.memoryCapAction = resolution.action
  spec.memoryCapMeasure = resolution.measure
  spec.memoryUnmeasured = resolution.modeOff

proc platformMemoryCapGap(): string =
  ## Why this platform's launcher applies no memory cap at all yet, for a
  ## launch that did not say why itself.
  when defined(linux):
    "this build's launcher did not apply it"
  elif defined(macosx):
    "this build's launcher did not apply it"
  elif defined(windows):
    "this build's launcher did not apply it"
  else:
    "not implemented on this platform yet"

proc memoryCapNotEnforced*(resolution: MemoryCapResolution;
                           launch: LaunchResult): string =
  ## "memory cap not enforced: <why>" when the launch was asked to apply a
  ## kill-mode cap (or to measure a lifted run of a kill-mode host, "memory
  ## cap not measured: <why>") and the platform layer did not; "" when it
  ## did, when nothing was asked, or when the cap is advisory.
  ##
  ## SAID, NEVER SILENT. A cap the host file turned on and the grant
  ## carried, but that nothing enforces, is the state a user must be able
  ## to see: a regression would then run unchecked while every figure in
  ## the verbose output says it is capped. The launch never fails over it
  ## (the tree runs regardless), exactly as an unenforceable `--cap` does.
  ## The reason is the launch's own (`LaunchResult.memoryCapProblem`), or,
  ## where the platform has no mechanism yet, that it has none.
  ##
  ## ONLY FOR KILL MODE. An advisory cap asks for no enforcement, whether
  ## the caller chose it (`RUNQUOTA_MEMORY_CAP=advisory`), the host file
  ## did, or the launcher narrowed a default to it, so a launch that could
  ## not put it in place has failed at nothing the caller asked for and
  ## says nothing; otherwise every leased step on a host without a cgroup
  ## root would print a failure for a requested mode. The capability record
  ## (`runquota status`) still says what the host cannot do.
  if resolution.error.len > 0 or not resolution.applies or
      resolution.action == mcaAdvisory or launch.memoryCapApplied:
    return ""
  var why =
    if launch.memoryCapProblem.len > 0: launch.memoryCapProblem
    else: platformMemoryCapGap()
  # The platform layer reports a bare reason, but a layer below it may
  # already have said what failed; say it once.
  for prefix in ["memory cap not enforced: ", "memory cap not applied: ",
                 "memory cap not measured: "]:
    if why.startsWith(prefix):
      why = why[prefix.len .. ^1]
  if resolution.capBytes > 0'u64: "memory cap not enforced: " & why
  else: "memory cap not measured: " & why

proc finishMemoryCap*(completion: ProcessCompletion;
                      resolution: MemoryCapResolution): FinishMemoryCap =
  ## The finish's memory-cap block: present when the launch measured the
  ## tree with the cap's mechanism (`completion.memoryCapMeasured`), and
  ## then the cap the launch applied, the basis it came from, the peak the
  ## mechanism measured and the breach flags. A launch that could not apply
  ## or measure the cap (no cgroup root, an OS leg not built yet) sends no
  ## block, and the daemon then learns no maximum from it.
  if not completion.memoryCapMeasured or resolution.basis == mcbNone:
    return FinishMemoryCap(present: false)
  # KILLED FOR THE CAP ONLY WITH KILL EVIDENCE, the same test the finish's
  # conclusion takes (`lfCapExceeded` needs a signal or a non-zero exit
  # status). A launcher may report its tree killed for the cap while the
  # root itself ended cleanly before the kill (macOS: a breach first read
  # from the root's zombie). Then the finish is the root's own conclusion,
  # and the breach must ride in the block as a flag; otherwise the daemon
  # would take a peak above the cap for a clean measured success and learn
  # it as the command's new size.
  let killedForCap = completion.capKilled and
    ((completion.signaled and completion.signal > 0) or
     (completion.exited and completion.exitCode > 0))
  if resolution.warnBytes > 0'u64:
    # WARN FIRST. The enforced figure is the kill figure: a tree killed or
    # refused an allocation there took memory promised to others, which is
    # a breach of the budget (the daemon counts a tree killed or held there
    # as a memory kill, and the peak of one that ended on its own as a run
    # of the command). Short of that, the block names the warning
    # cap and flags a tree that passed it, so the daemon records the
    # breach and does not learn the peak as the command's new size.
    # `capExceeded` counts too: the macOS poll can see the tree past K and
    # find it gone before its kill lands, and that tree still took memory
    # promised to others.
    if completion.capKilled or completion.capReached or
        completion.capExceeded:
      return FinishMemoryCap(
        present: true,
        capBytes: completion.memoryCapBytes,
        basis: mcbBudget,
        treePeakBytes: completion.memoryPeakBytes,
        peakSource: completion.memoryPeakSource,
        capReached: completion.capReached and not killedForCap,
        exceededAdvisory: (completion.capKilled or completion.capExceeded) and
          not killedForCap)
    return FinishMemoryCap(
      present: true,
      capBytes: resolution.warnBytes,
      basis: resolution.basis,
      treePeakBytes: completion.memoryPeakBytes,
      peakSource: completion.memoryPeakSource,
      exceededAdvisory: completion.memoryPeakBytes > resolution.warnBytes)
  FinishMemoryCap(
    present: true,
    capBytes: completion.memoryCapBytes,
    basis: resolution.basis,
    treePeakBytes: completion.memoryPeakBytes,
    peakSource: completion.memoryPeakSource,
    capReached: completion.capReached and not killedForCap,
    exceededAdvisory: completion.capExceeded and not killedForCap)

proc finishMemoryFigures*(completion: ProcessCompletion): FinishMemoryFigures =
  ## The memory figures of the finish: what the launcher read of the tree's
  ## own cgroup, each with its flag. With `memory-need` off nothing was read
  ## and the finish has no such block.
  let need = completion.memoryNeed
  FinishMemoryFigures(
    needKnown: need.known, needBytes: need.bytes,
    needCoversRun: need.coversRun,
    leafPeakKnown: need.leafPeakKnown, leafPeakBytes: need.leafPeakBytes,
    leafSwapPeakKnown: need.leafSwapPeakKnown,
    leafSwapPeakBytes: need.leafSwapPeakBytes)

proc factorText(factorMilli: uint32): string =
  ## `2`, `1.5`, `2.25`: the factor as the host file writes it.
  result = $(factorMilli div 1000'u32)
  var fraction = factorMilli mod 1000'u32
  if fraction != 0'u32:
    var digits = align($fraction, 3, '0')
    while digits.endsWith("0"):
      digits.setLen(digits.len - 1)
    result.add("." & digits)


proc printableName*(name: string): string =
  ## A stats key or a session name as it may stand inside one line on a
  ## terminal: every control character as `\xNN`, and a backslash doubled so
  ## that the text is unambiguous. The daemon takes both as a client sends
  ## them; a newline in one would start a line of its own, and an escape
  ## sequence could recolour or erase what is there. The two-byte UTF-8
  ## forms of U+0080..U+009F are control characters too; all other text,
  ## UTF-8 included, stays as it is.
  var i = 0
  while i < name.len:
    let c = name[i]
    if c == '\\':
      result.add("\\\\")
    elif c < ' ' or c == '\x7F':
      result.add("\\x" & toHex(ord(c), 2))
    elif c == '\xC2' and i + 1 < name.len and
        name[i + 1] in {'\x80' .. '\x9F'}:
      result.add("\\x" & toHex(ord(name[i + 1]), 2))
      inc i
    else:
      result.add(c)
    inc i

proc provenanceText*(grant: GrantMemoryCap): string =
  ## Where the largest successful peak came from (`CapProvenanceMinor`):
  ## " (recorded 2026-12-03 21:14 UTC by session `name`)", or
  ## " (not recorded)" from an older daemon or a row from before the
  ## provenance columns, so the report can always be checked.
  if not grant.provenanceKnown or grant.previousMaxUnixMillis == 0'u64:
    return " (not recorded)"
  let at = fromUnix(int64(grant.previousMaxUnixMillis div 1000'u64)).utc
  " (recorded " & at.format("yyyy-MM-dd HH:mm") & " UTC" &
    (if grant.previousMaxSession.len > 0:
      " by session `" & printableName(grant.previousMaxSession) &
          "`" else: "") & ")"

proc learnedText(grant: GrantMemoryCap): string =
  ## How a `learned` cap was derived. Since 2026-12-10 the daemon computes it
  ## from the command's corroborated peak P (the second-largest peak of its
  ## last runs): "2 × the corroborated peak P, 1.0 GiB (the second-largest
  ## of the last runs); the largest successful peak was 3.0 GiB (recorded
  ## ...)", or, where the 1 GiB floor raised it above f × P, "the 1.0 GiB
  ## floor (2 × the corroborated peak P, 65.0 MiB (...), is less); ...".
  ## The floor is tested against the figure the cap was computed from: a
  ## cap the floor set is never described as "2 ×" a much smaller peak.
  ## The largest successful peak M is still named, with where it came from,
  ## since it is what `runquota expect-growth` reports.
  ##
  ## A grant with no P comes from a daemon below `CorroboratedPeakMinor`,
  ## which computed the cap from M; it is described that way.
  let usesP = grant.corroboratedPeakBytes > 0'u64
  let basisPeak = if usesP: grant.corroboratedPeakBytes
                  else: grant.previousMaxBytes
  let product = basisPeak * uint64(grant.factorMilli)
  let scaled = product div 1000'u64 +
    (if product mod 1000'u64 != 0'u64: 1'u64 else: 0'u64)
  let fromPeak =
    if usesP:
      factorText(grant.factorMilli) & " × the corroborated peak P, " &
        formatBinaryBytes(basisPeak) & " (the second-largest of the last runs)"
    else:
      factorText(grant.factorMilli) & " × the largest successful peak, " &
        formatBinaryBytes(basisPeak) & provenanceText(grant)
  let largest =
    if usesP and grant.previousMaxBytes > 0'u64:
      "; the largest successful peak was " &
        formatBinaryBytes(grant.previousMaxBytes) & provenanceText(grant)
    else: ""
  if grant.capBytes == MinLearnedMemoryCapBytes and
      scaled < MinLearnedMemoryCapBytes:
    "the " & formatBinaryBytes(MinLearnedMemoryCapBytes) & " floor (" &
      fromPeak & ", is less)" & largest
  else:
    fromPeak & largest


proc expectMemFigure*(bytes: uint64): string =
  ## `bytes` as an `--expect-mem` argument, rounded UP to a whole 64 MiB
  ## (`1280MiB`, `3GiB`): a figure a person can type, never below `bytes`.
  const step = 64'u64 * 1024'u64 * 1024'u64
  let mib = 1024'u64 * 1024'u64
  let gib = 1024'u64 * mib
  if bytes > high(uint64) - step:
    return $(bytes div gib) & "GiB"
  let rounded = max(step, (bytes + step - 1'u64) div step * step)
  if rounded mod gib == 0'u64: $(rounded div gib) & "GiB"
  else: $(rounded div mib) & "MiB"

proc memoryCapReport*(command, commandStatsId: string; grant: GrantMemoryCap;
                      finishBlock: FinishMemoryCap; killed: bool;
                      killBytes = 0'u64): string =
  ## The report a launcher prints (the `runquota` CLI on stderr; Reprobuild
  ## with the action's failure) when a tree passed its memory cap: killed by
  ## it (`killed`, an `lfCapExceeded` finish), or, short of a kill, a block
  ## flagged `exceededAdvisory` or `capReached`. Empty when there was no
  ## breach.
  ##
  ## TWO SHAPES. A cap learned from the command's history (or declared, or
  ## set for the run) that was passed is a possible MEMORY REGRESSION: the
  ## report says so and gives both ways to declare that the growth is
  ## expected. A cap computed from the free BUDGET was not learned from
  ## anything -- no successful run is recorded -- so the report says what it
  ## was and that it is not a regression, lest a healthy first run near the
  ## budget be blamed for one.
  ##
  ## WARN FIRST. `killBytes` is the launch's kill figure when its learned or
  ## declared cap only warned (`warnFirstKillBytes`): a breach of that cap
  ## is then reported as a warning naming the figure the tree would be
  ## killed at, and a kill at that figure as the budget shape, naming the
  ## cap it passed first.
  let breached = killed or finishBlock.breached
  if not breached:
    return ""
  let capBytes =
    if finishBlock.present: finishBlock.capBytes else: grant.capBytes
  let basis =
    if finishBlock.present: finishBlock.basis else: grant.basis
  let peakText =
    if finishBlock.present: formatBinaryBytes(finishBlock.treePeakBytes)
    else: "unknown"
  let warning = not killed and finishBlock.exceededAdvisory and
    killBytes > 0'u64 and finishBlock.basis in {mcbLearned, mcbDeclared}
  let outcome =
    if killed: "killed"
    elif warning:
      "not killed: a warning; killed only past " &
        formatBinaryBytes(killBytes) & ", the memory not promised to other work"
    elif finishBlock.exceededAdvisory: "not killed (advisory)"
    else: "an allocation was refused at the cap"
  let subject = command & " (command id " &
    printableName(commandStatsId) & ")"
  if basis == mcbBudget:
    let others =
      if grant.budgetBytes > capBytes: grant.budgetBytes - capBytes
      else: 0'u64
    let headline =
      if killed: "stopped at the memory free when it started"
      elif finishBlock.exceededAdvisory:
        "passed the memory free when it started, not killed (advisory)"
      else: "an allocation was refused at the memory free when it started"
    # WHY THERE WAS NO LEARNED CAP. Either nothing is recorded, or a
    # maximum is recorded and was not used as a bound: too few finishes to
    # arm it, or a request that said the command's peak depends on state
    # outside it (`StateDependentPeakBit`). Saying "nothing is recorded" in
    # the second case would contradict `runquota expect-growth`'s answer.
    if grant.basis in {mcbLearned, mcbDeclared}:
      # Killed at the kill figure after passing a learned or declared cap.
      let passed =
        if grant.basis == mcbLearned:
          "  it passed its learned cap of " & formatBinaryBytes(
              grant.capBytes) &
            " first (" & learnedText(grant) & ")"
        else:
          "  it passed its declared cap of " & formatBinaryBytes(
              grant.capBytes) &
            " first (runquota expect-growth)"
      # Which figure K was: the cap itself (B − H was no larger, so the cap
      # could not only warn), the whole budget (nothing else held memory,
      # or an older daemon that sends no K), or the budget less what others
      # held.
      if capBytes <= grant.capBytes:
        return "runquota: " & headline & ": " & subject & "\n" &
          "  cap " & formatBinaryBytes(capBytes) & " = its " &
          (if grant.basis == mcbLearned: "learned" else: "declared") &
          " cap (" & (if grant.basis == mcbLearned: learnedText(grant)
            else: "runquota expect-growth") & "):\n" &
          "  other work held the rest of the host budget " &
          formatBinaryBytes(grant.budgetBytes) &
          ", so the cap could not only warn.\n" &
          "  The next run waits for more free memory.\n"
      let figure =
        if capBytes >= grant.budgetBytes: " = the host budget " &
          formatBinaryBytes(grant.budgetBytes) & ";\n"
        else: " = the host budget " & formatBinaryBytes(grant.budgetBytes) &
          " minus " & formatBinaryBytes(others) & " granted to other work;\n"
      return "runquota: " & headline & ": " & subject & "\n" &
        "  cap " & formatBinaryBytes(capBytes) & figure &
        passed & ", which only warns. The next run waits for more free " &
        "memory.\n"
    let why =
      if grant.previousMaxBytes == 0'u64:
        "  no successful run of this command is recorded yet, so it had no " &
          "learned\n" &
          "  cap. "
      else:
        "  its largest successful peak, " &
          formatBinaryBytes(grant.previousMaxBytes) &
          ", set no cap for it (too few runs\n" &
          "  recorded, or its peak depends on state outside the command).\n" &
          "  "
    # A KILL NAMES THE DECLARATION THAT PREVENTS THE NEXT ONE. Until the
    # command has a successful run, its cap is whatever room is left when
    # it is granted; a stated peak is the figure the next grant waits
    # for. The figure is twice the peak this run reached (the cap, when no
    # peak was measured): the daemon itself waits only for that peak after
    # one kill, and the run needs more than it.
    let declare =
      if killed:
        let reached =
          if finishBlock.present and finishBlock.treePeakBytes > 0'u64:
            finishBlock.treePeakBytes
          else: capBytes
        "  Declare its memory until it has a successful run: " &
          "runquota run --expect-mem " & expectMemFigure(2'u64 * reached) &
          " (twice the " & formatBinaryBytes(reached) & " it reached; use " &
          "its real peak plus a quarter if you know it).\n"
      else: ""
    return "runquota: " & headline & ": " & subject & "\n" &
      "  cap " & formatBinaryBytes(capBytes) & " = the host budget " &
      formatBinaryBytes(grant.budgetBytes) & " minus " &
      formatBinaryBytes(others) & " granted to other work;\n" &
      why & "This is not a regression. The next run waits for more free " &
      "memory.\n" & declare
  let derivation =
    case basis
    of mcbLearned:
      " = " & learnedText(grant)
    of mcbDeclared:
      " = the declared growth (runquota expect-growth)" &
        (if grant.previousMaxBytes > 0'u64:
          "; the largest successful peak is " &
            formatBinaryBytes(grant.previousMaxBytes)
        else: "")
    of mcbRunSize:
      " = " & MemoryCapEnvVar & " for this run"
    of mcbRunLifted:
      " (lifted for this run)"
    of mcbNone, mcbBudget:
      ""
  let headline =
    if warning: "memory cap passed (warning)"
    elif killed or finishBlock.exceededAdvisory: "memory cap exceeded"
    else: "memory cap reached"
  "runquota: " & headline & ": " & subject & "\n" &
    "  cap " & formatBinaryBytes(capBytes) & derivation & "; peak " &
    peakText & "; " & outcome & "\n" &
    "  If this growth is expected:\n" &
    "    for one run:     " & MemoryCapEnvVar & "=off   (or " &
    MemoryCapEnvVar & "=<size>)\n" &
    "    from now on:     runquota expect-growth " &
    printableName(commandStatsId) &
    " --to <size>\n" &
    "  Otherwise it is a memory regression: report it to the project that " &
    "owns\n" &
    "  this command.\n"

type
  DeclarationMismatch* = enum
    ## How a declared expected peak D compares with the command's
    ## corroborated peak P (`declarationMismatch`).
    dmNone
      ## They agree well enough, or either figure is missing.
    dmUnderDeclared
      ## P > 1.5 × D and P − D ≥ 512 MiB: the command's recent runs use
      ## half again what it declares, so admission at D overcommits the
      ## host.
    dmOverDeclared
      ## D > 3 × P and D − P ≥ 2 GiB: the declaration holds at least three
      ## times what recent runs use, and at least 2 GiB of it, back from
      ## other work.

const
  UnderDeclaredFloorBytes* = 512'u64 * 1024'u64 * 1024'u64
    ## The least P − D an under-declaration is said for.
  OverDeclaredFloorBytes* = 2'u64 * 1024'u64 * 1024'u64 * 1024'u64
    ## The least D − P an over-declaration is said for.

proc declarationMismatch*(expectedBytes,
                          corroboratedBytes: uint64): DeclarationMismatch =
  ## Whether a declared expected peak (D, `--expect-mem`) disagrees with
  ## the command's corroborated peak (P, carried by the grant), in either
  ## direction. Both rest on P, which is defined only once three runs of
  ## the command agree, so neither is ever said on the strength of one run;
  ## with no P (0) or no D (0), nothing is. The byte floors keep small
  ## commands quiet: a 100 MiB tool declared at 1 GiB wastes nothing worth
  ## a line. The ratios are compared in integers, without a product that
  ## could overflow.
  let d = expectedBytes
  let p = corroboratedBytes
  if d == 0'u64 or p == 0'u64:
    return dmNone
  # P > 1.5 × D  <=>  2 × (P − D) > D  <=>  P − D > D div 2 (for an odd D,
  # 2 × (P − D) > 2k + 1 holds exactly when P − D > k).
  if p > d:
    let over = p - d
    if over > d div 2'u64 and over >= UnderDeclaredFloorBytes:
      return dmUnderDeclared
  # D > 3 × P  <=>  D div 3 > P, or D div 3 == P with a remainder.
  if d > p:
    let ratioPassed = d div 3'u64 > p or
      (d div 3'u64 == p and d mod 3'u64 != 0'u64)
    if ratioPassed and d - p >= OverDeclaredFloorBytes:
      return dmOverDeclared
  dmNone

proc originText*(origin: PeakOrigin): string =
  ## Where a corroborated peak came from, in words: "the second-largest of
  ## its last 5 runs, from a run that failed with exit status 1 at
  ## 2026-12-24T20:11:03Z". Without a recorded origin (an older daemon, or a
  ## peak learned before origins were) "the second-largest of its last runs".
  if origin.ending == reNotRecorded:
    return "the second-largest of its last runs"
  let ended =
    case origin.ending
    of reFailed: "failed with exit status " & $origin.endingCode
    of reCrashed: "crashed on signal " & $origin.endingCode
    of reSucceeded, reNotRecorded: "succeeded"
  # A time no calendar holds is left out rather than shown wrong.
  const LastMillis = 253_402_300_799_999'u64 # the end of the year 9999
  let at =
    if origin.unixMillis == 0'u64 or origin.unixMillis > LastMillis: ""
    else: " at " & fromUnix(int64(origin.unixMillis div 1000'u64)).utc.format(
      "yyyy-MM-dd'T'HH:mm:ss'Z'")
  "the second-largest of its last " & $origin.windowPeaks &
    " runs, from a run that " & ended & at

proc declarationMismatchLine*(commandStatsId: string; expectedBytes,
                              corroboratedBytes: uint64;
                              origin = PeakOrigin()): string =
  ## The one line a launcher prints when its
  ## declared expected peak disagrees with the corroborated peak
  ## (`declarationMismatch`); "" when it does not. It names the run the
  ## corroborated peak came from (`originText`): a caller told to change a
  ## declaration must be able to see that the evidence is, say, a run that
  ## failed. Admission is unchanged either way: the declaration still sizes
  ## the run.
  let expected = formatBinaryBytes(expectedBytes)
  let corroborated = formatBinaryBytes(corroboratedBytes)
  case declarationMismatch(expectedBytes, corroboratedBytes)
  of dmNone: ""
  of dmUnderDeclared:
    "under-declared: " & printableName(commandStatsId) &
        " is expected to peak at " &
      expected & ", but its recent runs peak at " & corroborated &
      " (" & originText(origin) & "); admitting it at " &
      expected & " overcommits the host. Raise the expected peak."
  of dmOverDeclared:
    "over-declared: " & printableName(commandStatsId) &
        " is expected to peak at " &
      expected & ", but its recent runs peak at " & corroborated &
      " (" & originText(origin) & "); the declaration holds " &
      formatBinaryBytes(expectedBytes - corroboratedBytes) &
      " back from other work. Lower the expected peak."
