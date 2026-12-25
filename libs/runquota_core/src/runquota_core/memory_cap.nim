## The per-task memory cap: the figures shared by the daemon that computes a
## lease's cap, the protocol that carries it, and the launchers that enforce
## it on each OS.
##
## WHAT A CAP IS. A host lease is granted with a memory cap: a ceiling on the
## memory its process tree may use, which the launching client enforces with
## the platform's own mechanism (a cgroup v2 leaf's `memory.max` on Linux, a
## Job Object's job-memory limit on Windows, a footprint walk on macOS) and
## which kills only that tree when it is exceeded. The cap is NOT admission:
## admission charges a lease's effective memory to the host ledger before it
## starts; the cap stops a tree that grows far past what the command has used
## before. Exceeding it is reported as an issue to the user and is never
## learned as the command's new size.
##
## Static-helper library rules apply (no `ref` types): `runquota_core` is
## linked into the static helpers.
import std/strutils


const
  DefaultMemoryCapFactorMilli* = 2_000'u32
    ## The cap is this factor (in thousandths) times the command's
    ## corroborated peak, unless the host file says otherwise.
  MinMemoryCapFactorMilli* = 1_500'u32
    ## A factor below 1.5 would kill healthy runs on ordinary run-to-run
    ## noise, so a host file that asks for one does not parse.
  MinLearnedMemoryCapBytes* = 1'u64 shl 30
    ## A learned cap is never below 1 GiB. A command whose work depends on
    ## what is fresh (cargo, nim, any incremental compiler) can succeed at a
    ## few MiB when nothing needed rebuilding; twice that is no bound on the
    ## next cold compile, which a real rustc or C compiler needs hundreds of
    ## MiB for (a 46.6 MiB cap from a 23.3 MiB no-op success killed a cargo
    ## build at its first crate).
  MinLearnedCapFinishes* = 3'u32
    ## How many peaks a command's peak window must hold before its
    ## corroborated peak P is defined (since 2026-12-10; before, how many
    ## finishes of any kind armed a cap from the largest peak). P is the
    ## second-largest peak in the window, so with three it is the middle
    ## one and no single run can set it. Until then the command has no
    ## learned admission figure and no learned cap: one run may have done
    ## no work, or have been an outlier.
  MinDeclaredMemoryCapBytes* = 1'u64 shl 20
    ## The smallest size `runquota expect-growth --to` accepts (1 MiB): a
    ## smaller declaration is a typo, not an expectation.
  MemoryCapEnvVar* = "RUNQUOTA_MEMORY_CAP"
    ## The launcher's per-run override: `off` lifts the cap for this run,
    ## `none` turns the mode off for it (nothing measured), a size is this
    ## run's cap, `advisory` / `kill` set the mode.
  MemoryCapStageEnvVar* = "RUNQUOTA_MEMORY_CAP_STAGE"
    ## Overhead gate only: how much of the Linux mechanism a launch applies,
    ## so each stage can be measured separately.

type
  MemoryCapBasis* = enum
    ## Where a cap's figure came from. The first three are decided by the
    ## daemon at the grant; the last two by the launcher, from
    ## `RUNQUOTA_MEMORY_CAP`.
    mcbNone = 0
      ## No cap was computed (no memory dimension, or a daemon that does not
      ## compute one).
    mcbLearned = 1
      ## The factor times the command's corroborated peak (the
      ## second-largest of its recent run peaks), never below 1 GiB.
    mcbDeclared = 2
      ## A growth declaration (`runquota expect-growth --to`), larger than
      ## the learned figure or standing in for a missing one.
    mcbBudget = 3
      ## No successful peak is recorded: the machine's memory budget minus
      ## the effective memory every OTHER lease held at the grant. A breach
      ## of this cap is not a regression.
    mcbRunSize = 4
      ## `RUNQUOTA_MEMORY_CAP=<size>` for this run.
    mcbRunLifted = 5
      ## `RUNQUOTA_MEMORY_CAP=off` for this run: measured, not capped.

  MemoryPeakSource* = enum
    ## Which mechanism measured a tree's peak. Each is the mechanism that
    ## enforces the cap on its OS, so a learned maximum and the cap it
    ## produces are always in the same units.
    mpsNone = 0
    mpsCgroup = 1
      ## The task leaf's `memory.peak` (Linux).
    mpsJob = 2
      ## The Job Object's `PeakJobMemoryUsed`: commit (Windows).
    mpsPoll = 3
      ## The launcher's footprint walk (macOS).

  MemoryCapAction* = enum
    ## What a launcher does when its tree passes the cap.
    mcaAdvisory = 0
      ## Measure and report; never kill.
    mcaKill = 1
      ## Enforce: the tree is killed (or, on Linux, the kernel's OOM killer
      ## kills it inside its leaf).

  MemoryCapMode* = enum
    ## The host file's `[enforcement] memoryCap`, as the launcher resolves it.
    mcmOff = "off"
    mcmAdvisory = "advisory"
    mcmKill = "kill"

  RunEnding* = enum
    ## How the run a figure came from ended. Only runs that ended by
    ## themselves have a peak, so there are no others. The numbers are the
    ## stored and the wire form.
    reNotRecorded = 0
    reSucceeded = 1
    reFailed = 2
    reCrashed = 3

  PeakOrigin* = object
    ## WHERE A CORROBORATED PEAK CAME FROM (protocol minor
    ## `PeakOriginMinor`), so a caller told that a declaration disagrees
    ## with it can judge the evidence. It names neither the run's session
    ## nor its user: those are the business of whoever ran it.
    ending*: RunEnding
      ## `reNotRecorded` when the origin is not known; the other fields
      ## then mean nothing.
    endingCode*: uint32
      ## The exit status of a run that failed, the signal of one that
      ## crashed, 0 of one that succeeded.
    unixMillis*: uint64
      ## When its finish was recorded.
    windowPeaks*: uint32
      ## How many run peaks the corroborated peak is the second-largest of.

  GrantMemoryCap* = object
    ## The cap a grant carries (protocol minor `MemoryCapMinor`).
    known*: bool
      ## False when the grant carried no cap block (an older daemon, or a
      ## lease with no memory dimension).
    capBytes*: uint64
    basis*: MemoryCapBasis
    previousMaxBytes*: uint64
      ## The command's largest successful tree peak, 0 when none is recorded.
    factorMilli*: uint32
      ## The factor the daemon applied, in thousandths.
    budgetBytes*: uint64
      ## The target machine's memory budget at the grant. With a `budget`
      ## basis the cap is this minus what other leases held, so a report can
      ## say how the free memory came about without a second question to
      ## the daemon.
    provenanceKnown*: bool
      ## The grant says where `previousMaxBytes` came from (protocol minor
      ## `CapProvenanceMinor`): false from an older daemon, toward an older
      ## client, and for a row written before the provenance columns.
    previousMaxUnixMillis*: uint64
      ## When the finish that set the largest successful peak was recorded
      ## (Unix milliseconds); 0 when not recorded.
    previousMaxSession*: string
      ## The name of the session that ran it; "" when not recorded.
    killBytes*: uint64
      ## WARN FIRST, KILL AT THE BUDGET (protocol minor `WarnFirstMinor`):
      ## for a `learned` or `declared` cap, the figure a kill-mode launcher
      ## enforces, min(B, max(the cap, B − H)): the memory admission had not
      ## promised to anyone else at the grant. The cap itself is then a
      ## warning threshold. 0 for a `budget` cap (its cap already is
      ## B − H), and from a daemon below the minor.
    corroboratedPeakBytes*: uint64
      ## THE COMMAND'S CORROBORATED PEAK P (protocol minor
      ## `CorroboratedPeakMinor`): the second-largest tree peak among its
      ## last runs that ran to their own end, defined once three are
      ## recorded. What its learned cap and admission figure are computed
      ## from; a launcher compares it with an expected peak the request
      ## declared and says when they disagree. 0 when the command has no P,
      ## toward a client below the minor, and from a daemon below it.
    corroboratedPeakOrigin*: PeakOrigin
      ## The run P is the peak of. Not recorded without a P, for a peak
      ## learned before origins were, toward a client below
      ## `PeakOriginMinor`, and from a daemon below it.

  FinishMemoryCap* = object
    ## What a launcher that enforced or measured a cap reports with the
    ## finish (protocol minor `MemoryCapMinor`).
    present*: bool
    capBytes*: uint64
      ## The cap the launcher applied; 0 when the run was lifted.
    basis*: MemoryCapBasis
    treePeakBytes*: uint64
      ## The tree's peak as the enforcing mechanism measured it.
    peakSource*: MemoryPeakSource
    capReached*: bool
      ## An allocation was refused at the cap and nothing was killed
      ## (Linux `ENOMEM` at `memory.max`, a Windows commit refused).
    exceededAdvisory*: bool
      ## The tree passed the cap in advisory mode and was not killed.

proc breached*(cap: FinishMemoryCap): bool =
  ## Whether the block reports any breach short of a kill. A kill is the
  ## finish's own conclusion (`lfCapExceeded`), not a flag.
  cap.present and (cap.capReached or cap.exceededAdvisory)

const CurrentMemoryCapOs* =
  # This build's OS, spelled as `defaultMemoryCapMode` takes it.
  when defined(linux): "linux"
  elif defined(macosx): "macos"
  elif defined(windows): "windows"
  else: hostOS

func defaultMemoryCapMode*(os = CurrentMemoryCapOs): MemoryCapMode =
  ## The mode a launcher applies when the host file does not set
  ## `[enforcement] memoryCap`: `kill` on Linux and macOS, `off` on Windows
  ## and on every other OS.
  ##
  ## WHY ON. On Linux and macOS no overhead gate run has measured a cost the
  ## operator's rule lets stand: macOS passed, and Linux's runs are
  ## inconclusive on a shared host. The gate stays open there: a conclusive
  ## cost on a dedicated host, or one that a second run reproduces, turns
  ## this default off again. Windows stays off until its own gate run
  ## settles.
  ##
  ## This is the platform's default before a launch's own facts narrow it;
  ## a launcher applies `narrowedDefaultMemoryCapMode`.
  case os
  of "linux", "macos": mcmKill
  else: mcmOff

type
  MemoryCapDefaultFacts* = object
    ## What a launch knows that narrows the default mode
    ## (`narrowedDefaultMemoryCapMode`). Only consulted when the host file
    ## does not set `[enforcement] memoryCap` and `RUNQUOTA_MEMORY_CAP`
    ## names no mode or size for the run.
    os*: string
      ## `CurrentMemoryCapOs` spelling.
    explicitStatsKey*: bool
      ## The launch's command id was given (`--stats-key`, Reprobuild's
      ## per-action id), not derived as `run/<program>@<project>`.
    placementOff*: bool
      ## Linux: placement is off (the host file or `RUNQUOTA_CGROUP_ROOT=off`
      ## turns it off, or it is on only by default and this host cannot
      ## place trees), so there is no cgroup root to cap in.
    placementReason*: string
      ## Why placement is off, for the reason this rule gives.
    unitUnsafe*: string
      ## Linux: why a kill below the systemd unit enclosing the root could
      ## stop the whole unit (`OOMPolicy=stop`, missing delegation, or a
      ## policy that could not be read); "" when safe or not consulted.

  MemoryCapModeChoice* = object
    ## The mode a launch applies, and why when the default was narrowed.
    mode*: MemoryCapMode
    reason*: string
      ## "" when the mode is the host file's or the platform default as is.

func narrowedDefaultMemoryCapMode*(facts: MemoryCapDefaultFacts):
    MemoryCapModeChoice =
  ## The default mode for one launch: `defaultMemoryCapMode` narrowed for
  ## safety, never widened. The rules, in order:
  ##
  ## 1. Off where the platform default is off (Windows).
  ## 2. Linux, placement off: off. The cap is a cgroup leaf, so without a
  ##    root it could not be enforced, and a default the user never chose
  ##    must not print "not enforced" on every launch. A launch where
  ##    placement is on gets the cap.
  ## 3. A derived command id: advisory. `run/<program>@<project>` is shared
  ##    by unrelated commands (`make help` and `make all`), so a cap learned
  ##    from the smaller one would kill the larger one on every attempt (a
  ##    breach is never learned). Advisory still measures and reports.
  ## 4. Linux, a kill unsafe below the enclosing unit: advisory. systemd
  ##    applies the unit's `OOMPolicy=` to an OOM kill anywhere below it, so
  ##    one task's cap kill could stop the whole unit.
  ## 5. Otherwise the platform default, `kill`.
  ##
  ## An explicit host-file mode or per-run mode is never narrowed: those are
  ## choices, and `runquota status` reports a unit that makes them unsafe.
  let base = defaultMemoryCapMode(facts.os)
  if base == mcmOff:
    return MemoryCapModeChoice(mode: mcmOff, reason:
      "memory cap off (off by default on " & facts.os & ")")
  if facts.os == "linux" and facts.placementOff:
    return MemoryCapModeChoice(mode: mcmOff, reason:
      "memory cap off (it follows placement, which is " &
      (if facts.placementReason.len > 0: facts.placementReason else: "off") &
      ")")
  if not facts.explicitStatsKey:
    return MemoryCapModeChoice(mode: mcmAdvisory, reason:
      "advisory by default for a derived command id, which unrelated " &
      "commands share (give --stats-key for a kill cap)")
  if facts.os == "linux" and facts.unitUnsafe.len > 0:
    return MemoryCapModeChoice(mode: mcmAdvisory, reason:
      "advisory by default: a kill is unsafe below the enclosing unit (" &
      facts.unitUnsafe & ")")
  MemoryCapModeChoice(mode: base)

func narrowsDefault*(envValue: string): bool =
  ## Whether a launch whose `RUNQUOTA_MEMORY_CAP` is `envValue` takes the
  ## narrowed default: unset, or `off` (which lifts the cap and measures in
  ## the default's mode). A size, `advisory`, `kill` or `none` is the run's
  ## own choice.
  let value = envValue.strip()
  value.len == 0 or value == "off"
