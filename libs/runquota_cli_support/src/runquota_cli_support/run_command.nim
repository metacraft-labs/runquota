## `runquota run`: take a CPU lease, hand the grant to the command through an
## adapter, run it, release the lease.
##
##   runquota run [--width MIN[:PREF]] [--mem SIZE] [--stats-key KEY]
##                [--expect-mem SIZE] [--state-dependent-peak]
##                [--adapter NAME] [--cap] [--lane NAME] [--label TEXT]
##                [--time-limit DURATION]
##                [--verbose]
##                -- COMMAND [ARG...]
##
## This is the bridge for build tools that have no RunQuota client of
## their own: the tool keeps its own parallelism, and this wrapper makes
## that parallelism as wide as the lease it holds (see `run_adapters` for the
## per-tool rules). The lease/session/launch machinery is the same that
## `runquota acquire` uses; the differences are that the child inherits the
## terminal (its output streams instead of being captured and replayed) and
## that the width is negotiated rather than fixed.
##
## EXPECTED PEAK. The wrapper cannot know the tool's footprint, so its lease
## declares a nominal `RunLeaseMemoryBytes` and the daemon raises it to the
## figure it learned under the stats key. A caller that knows the command's
## peak before the daemon has measured it says so with `--expect-mem SIZE`:
## the request then carries SIZE as its expected peak (`withExpectedMemory`),
## which sizes admission whether or not the key has a learned memory figure.
## It is a hint, never a cap, and the lease's reservation is unchanged. A
## daemon too old to read it is not sent it, and that is said on stderr
## before the command starts; with no daemon there is nothing to size. When
## the grant carries the key's corroborated peak and SIZE is far under or
## far over it (`declarationMismatch`), one line says so on stderr: before
## the command starts when SIZE is far under, after it ended when SIZE is far
## over; admission is unchanged.
##
## A COMMAND THAT ONLY WAITED for work done elsewhere (`systemd-run --wait`,
## the client of a build daemon) was not measured: its finish carries no
## figures to learn from, one line on stderr says so and names the remedy,
## and SIZE is not called too large (`runquota_exec/waiting_client`).
##
## STATE-DEPENDENT PEAK. `--state-dependent-peak` says the command's peak
## memory depends on state the command line does not name -- an incremental
## tool's kept output, cargo's target directory -- so a run that found
## nothing to do says nothing about the next run's size. The request then
## carries the bit (`withStateDependentPeak`) and the daemon grants the lease
## the memory cap of a command with no recorded maximum, never one learned
## from the command's history. A daemon too old to read it is not sent it,
## and that is said on stderr before the command starts. A sub-lease has no
## cap of its own, so it carries none.
##
## TIME LIMIT. `--time-limit 10m` ends the command when it has run that long,
## counted from its start and not from the request: SIGTERM, then the stop
## grace, then its cgroup is ended, as after a stop of `run` itself.
##
## EXIT STATUS
##   the child's exit status when it ran;
##   128 + N when the child was killed by signal N (as `acquire` reports);
##   124 when the command was ended at its `--time-limit`;
##   2   bad arguments;
##   1   the daemon refused or lost the lease, so the command never ran; or,
##       with `RUNQUOTA_STRICT`, no lease could be had or `--cap` could not
##       be enforced, and the command was not started;
##   127 the command could not be started.
## A daemon lost after the command was reported running changes none of
## this: the command runs to its end, its status is the exit status, and the
## loss is said once on stderr (the run's statistics are lost with it).
## SIGTERM and SIGHUP sent to the wrapper are forwarded to the command;
## SIGINT is left to the terminal, which delivers it to the command itself.
## A command started in the background by a script (`runquota run ... &`)
## inherits SIGINT ignored and keeps it, as without `run`: Ctrl-C does not
## end it; SIGTERM does.
## No daemon answering is NOT an error: the command runs unchanged and
## unbounded, as `acquire` does, because the absence of an authority is not a
## failure of the work. An endpoint that EXISTS and cannot be used (no
## permission, nothing listening, a failed trust check, a refused Hello) is
## said in one warning line first, and with `RUNQUOTA_STRICT` set any failure
## to get a lease exits 1 without starting the command
## (`runquota_client.unleasedFallback`). With no endpoint at all it is quiet,
## except when a resource flag (`--width`, `--cap`, `--mem`, `--expect-mem`)
## asked for a limit it cannot give: that is said in one line, and the
## command still runs (`resourcesAsked`).
##
## BELOW ADMISSION (Linux). The command's tree is created in its session
## group's cgroup, whose `cpu.weight` follows the group's priority, or in the
## reclaimed subtree for a reclaimed grant (`runquota_exec.treePlacement`),
## so a tool that starts more processes than it was granted competes at its
## group's priority. `--cap` gives the tree a leaf of its own whose
## `cpu.max` is the granted width. On Windows `--cap` is a Job Object CPU
## rate cap at the granted width instead. Where neither can be done (Linux
## placement off or unavailable, macOS, or inside a parent lease's tree)
## the command still runs, at the nice fallback, and an unenforced `--cap`
## is reported on stderr in one warning line: refusing by default would make
## `--cap` unusable in a command line shared across operating systems, and
## the gap is in the capability record. With `RUNQUOTA_STRICT` set it is
## refused instead, before the command starts and with the lease given back
## (exit 1, `StrictRefusalExitCode`): inside a jobserver bridge's tree, with
## no cgroup target, and when the child could not join its leaf
## (`capNotEnforced`). With no daemon, strict mode has already refused.
## macOS has no hard CPU cap at all: there `--cap` is said as a platform
## limit and the command runs, under `RUNQUOTA_STRICT` too.
##
## LANE. `--lane NAME` puts the step in session group NAME, its lane: a
## group named for a line of work, whose priority agents set. It is
## `RUNQUOTA_SESSION=NAME` for this step and everything below it: set in
## this process's environment before anything connects, so the session
## registers in the lane and the command, and the RunQuota clients it starts,
## inherit it. It replaces an inherited `RUNQUOTA_SESSION`; the group's
## priority and cache deadline follow the usual rules (the environment's,
## applied only by the session that creates the group). A step started as its
## own service unit inherits none of its agent's environment, and without a
## lane it is in a group named after the unit. A name the group rule
## refuses is a bad argument, refused before anything starts.
##
## LABEL. `--label TEXT` names this one run -- a job id, a ticket -- on its
## lease, where `runquota leases` shows it, in place of the default `run
## <program>`. It is never part of the stats key: runs with different labels
## and one key are recorded and learned as one command (`runStatsKey`).
## Callers that had only the key put each run's id into it, so no key ever
## had a second run to learn from. The label takes letters, digits and
## `. _ : / @ -`, at most 80 bytes (`runLabelProblem`); anything else is a bad
## argument, refused before anything starts. It is one argument, shown as
## given, and never read by a shell.
##
## NESTED. Started under a parent lease (`RUNQUOTA_PARENT_LEASE`, which a
## supervising client exports to the tree it launches), the lease is a
## SUB-LEASE of that parent, taken out of the parent's width and memory and
## never from the host ledger: asking the host would wait behind the
## parent whenever it holds the budget. It reserves no memory of its own
## unless `--mem` is given, and a sub-lease the parent can never hold
## (`denied`) exits 1 at once. A variable that names no live lease (refused
## as an invalid argument) is said and falls through to what follows; a
## daemon that predates sub-leases is refused: `run` exits 1 unrun and names
## the upgrade, since a host lease would wait behind the parent. No
## `--expect-mem` peak is sent for a sub-lease, whose memory the parent was
## already charged (with `--verbose` it says so). Started
## inside a `runquota jobserver` bridge's tree, it takes its width as the
## bridge's tokens instead and never asks the host (`bridge_join`).
import std/[cpuinfo, options, os, strutils]
when defined(posix):
  import std/posix

import runquota_client
import runquota_core
import runquota_exec
import runquota_exec/waiting_client
import runquota_process
when defined(posix):
  import runquota_process/stop_forwarding
import runquota_protocol
import runquota_cli_support/run_adapters
import runquota_cli_support/launcher_enforcement
import runquota_cli_support/bridge_join
import runquota_cli_support/time_limit
from runquota_cli_support/sizing_command import parseDuration
import runquota_core/byte_sizes
import runquota_daemon/host_config
import runquota_process/cgroup_placement
import runquota_process/memory_cap_unit
import runquota_core/memory_cap
import runquota_core/standard_streams
import runquota_core/byte_sizes

export launcher_enforcement

const
  RunLeaseMemoryBytes* = 128'u64 * 1024'u64 * 1024'u64
    ## What the lease declares for memory. The wrapper cannot know the
    ## tool's footprint; this is the same nominal figure `acquire` uses, and
    ## a learned estimate (when the daemon has one under the stats key)
    ## raises it on the daemon side, unless an `--expect-mem` peak above it
    ## sizes the admission instead (EXPECTED PEAK above).
  DefaultPreferredWidthCap* = 8
    ## `PREF` defaults to the host's logical CPU count capped here: a
    ## single build or test run seldom scales past it, and the remainder
    ## stays available to the other sessions sharing the budget.
  WidthEnvVar* = "RUNQUOTA_RUN_WIDTH"
    ## Exported to the child: the grant in slots, for scripts and tools that
    ## no adapter covers.
  StatsKeyEnvVar* = "RUNQUOTA_RUN_STATS_KEY"

type
  RunOptions* = object
    minWidth*: int
    preferredWidth*: int
      ## 0 until resolved: the default depends on the host.
    widthGiven*: bool
      ## `--width` was passed, whatever its value.
    memoryBytes*: uint64
    memoryGiven*: bool
      ## `--mem`: the lease's memory. Without it a host lease declares
      ## `RunLeaseMemoryBytes` and a sub-lease none of its own.
    statsKey*: string
    project*: string
    entryPoint*: string
      ## Sizing declarations for the session (`--project`,
      ## `--entry-point`); empty leaves `RUNQUOTA_PROJECT` /
      ## `RUNQUOTA_ENTRY_POINT` to the client library.
    adapter*: string ## "" = detect, "none" = no adaptation
    cap*: bool
    ioClass*: IoClass
    ioClassDeclared*: bool
      ## `--io-class`: the class is DECLARED (charged IO slots when not
      ## `normal`, and never replaced by a learned one). Absent, the daemon
      ## applies the class it learned for the command.
    expectedMemoryBytes*: uint64
      ## `--expect-mem SIZE`: the expected peak to send, or 0 for none (the
      ## parser refuses a SIZE of zero, so 0 is never a size given).
    stateDependentPeak*: bool
      ## `--state-dependent-peak`: the command's peak depends on state it
      ## does not name; its lease gets no learned memory cap (STATE-DEPENDENT
      ## PEAK above).
    lane*: string
      ## `--lane NAME`: the session group this step runs in, or "" to keep
      ## the inherited `RUNQUOTA_SESSION` (LANE above).
    timeLimitMillis*: int
      ## `--time-limit DURATION` in milliseconds; 0 when not given.
    stopGraceMillis*: int
      ## `--stop-grace SECONDS` (or `RUNQUOTA_STOP_GRACE`), in milliseconds;
      ## -1 until given, and then the default (`DefaultStopGraceMillis`).
    label*: string
      ## `--label TEXT`: this run's name on its lease, or "" for the default
      ## `run <program>` (LABEL above). Never part of the stats key.
    verbose*: bool
    listAdapters*: bool
    command*: seq[string]

when defined(posix):
  # THE TARGET AND THE PENDING SIGNAL live in `stop_forwarding`, shared
  # with `acquire`: forwarding ends before the command's root is reaped, so
  # no forward reaches a process that reused its number.

  proc forwardTerminationSignal(signal: cint) {.noconv.} =
    ## SIGTERM and SIGHUP sent to the wrapper alone would otherwise end it
    ## with the child still running and its lease already released, so the
    ## child would keep consuming CPU the daemon no longer accounts for.
    ## Forwarded to the one pid we started. ONE THAT ARRIVES BEFORE THERE
    ## IS A CHILD is kept (the handler is installed before the launch, which
    ## places the tree and so can take a while): the launcher then starts no
    ## command at all, or forwards it the moment the child exists
    ## (`childStarted`). Dropping it, as this once did, left a launcher that
    ## had been told to stop running its command to the end. One that
    ## arrives once the root has exited is kept too, and sent nowhere.
    forwardStop(signal)

  proc pendingTerminationSignal*(): cint =
    ## The SIGTERM or SIGHUP that found no child to go to, or 0.
    pendingStop()

  proc childStarted*(pid: int) =
    ## Make `pid` the target of forwarded signals, and send it one that
    ## arrived before it existed. For tests: the launch itself goes through
    ## `launchForwarding`, which also ends forwarding before the reap.
    forwardStopTo(pid)

  proc childEnded*() =
    endForwarding()

  proc terminationHandlerForTests*(signal: cint) =
    ## The handler itself, for tests that cannot time a real signal into
    ## the window before the launch.
    forwardTerminationSignal(signal)

  proc resetTerminationForTests*() =
    resetStopForTests()

  proc ignoreInterruptHere(signal: cint) {.noconv.} =
    ## SIGINT from a terminal already reaches the child, which shares this
    ## process's group; forwarding it too would deliver it twice and tools
    ## treat a second interrupt as "abort now". A HANDLER rather than
    ## SIG_IGN, because an ignored disposition survives exec and the child
    ## would inherit it.
    discard

  proc installSignalForwarding() =
    # Under `nohup` a SIGHUP is passed on, and the command ignores it: it
    # is no stop of this launcher, and starts no stop grace.
    setHangupNotAStop(ignoredAtStart(SIGHUP))
    signal(SIGTERM, forwardTerminationSignal)
    signal(SIGHUP, forwardTerminationSignal)
    signal(SIGINT, ignoreInterruptHere)

  proc installSignalForwardingForTests*() =
    ## `run`'s own handlers, as it installs them, for tests.
    installSignalForwarding()

when defined(posix):
  proc installAcquireForwarding() =
    # A signal this process was started with ignored (`nohup`, a background
    # job) stays ignored, for it and for the command. `acquire` starts its
    # command in a process group of its own, so a terminal's Ctrl-C reaches
    # `acquire` alone: it goes on to the whole group, as the terminal would
    # have sent it.
    for sig in [SIGTERM, SIGHUP]:
      signal(sig, if ignoredAtStart(sig): SIG_IGN else: forwardStop)
    signal(SIGINT, if ignoredAtStart(SIGINT): SIG_IGN else: forwardStopToGroup)

proc keepInterruptIgnored*() =
  ## Nim's runtime installs a SIGINT handler of its own at start-up, also
  ## over a SIGINT this process was started with ignored. Ignores it again,
  ## so that a background `acquire` does not end while its request waits.
  when defined(posix):
    if ignoredAtStart(SIGINT): signal(SIGINT, SIG_IGN)

proc endAcquireForwarding*() =
  ## The command has ended and its lease is given back: a signal is
  ## `acquire`'s own again. Kept for a command that is gone, it would leave
  ## an `acquire` whose output nobody reads impossible to stop.
  when defined(posix):
    for sig in [SIGTERM, SIGHUP, SIGINT]:
      if not ignoredAtStart(sig): signal(sig, SIG_DFL)

proc acquireTerminationHooks*(stopGraceMillis = -1): TerminationHooks =
  ## `runquota acquire -- CMD` passes SIGTERM and SIGHUP to its command and
  ## SIGINT to the command's process group, from the moment the lease is
  ## granted until the command is reaped. Before that a signal ends
  ## `acquire`, which withdraws its request. On Windows there is nothing to
  ## pass on.
  when defined(posix):
    result.beforeLaunch = proc (): int {.gcsafe, raises: [].} =
      installAcquireForwarding()
      int(pendingStop())
    result.launch = proc (spec: CommandSpec): LaunchedProcess {.gcsafe.} =
      launchForwarding(spec)
    # A stop of `acquire` ends the step (protocol spec, "A step ends with
    # its launcher's stop").
    result.stopEndsLeaf = true
    result.stopGraceGiven = stopGraceMillis

proc stoppedBeforeStart*(verb: string; signal: int): int =
  ## Says that `signal` came before the command was started; the exit status.
  sayNotice("runquota " & verb & ": stopped by signal " & $signal &
    " before the command started")
  128 + signal

proc cExit(status: cint) {.importc: "exit", header: "<stdlib.h>", noreturn.}

proc exitWithStatus*(status: int) {.noreturn.} =
  ## Ends the process with `status` unchanged. Nim's own `quit` narrows a
  ## POSIX status to the range of a signed byte (Nim 2.2.4: `quit 143`
  ## exits 127), which would turn every `128 + signal` this wrapper reports
  ## into 127. The C `exit` keeps the low eight bits and still flushes
  ## stdio.
  stdout.flushFile()
  stderr.flushFile()
  if status in 0 .. 127:
    quit(status)
  when defined(posix):
    # The low eight bits of 256 are 0: a failure must not read as success.
    if status notin 0 .. 255: cExit(255)
  cExit(cint(status))

proc defaultPreferredWidth*(): int =
  max(1, min(countProcessors(), DefaultPreferredWidthCap))

proc parseWidthRange*(text: string; minWidth, preferredWidth: var int):
    bool =
  ## `N` is a fixed width (MIN = PREF = N); `MIN:PREF` a range; `MIN:`
  ## leaves PREF to the default (0 here, resolved later); `:PREF` leaves
  ## MIN at 1. Widths are whole slots from 1 up.
  proc number(part: string; value: var int): bool =
    if part.len == 0 or part.len > 6: return false
    for ch in part:
      if ch notin {'0' .. '9'}: return false
    value = parseInt(part)
    value >= 1
  let colon = text.find(':')
  if colon < 0:
    if not number(text, minWidth): return false
    preferredWidth = minWidth
    return true
  let left = text[0 ..< colon]
  let right = text[colon + 1 .. ^1]
  minWidth = 1
  preferredWidth = 0
  if left.len > 0 and not number(left, minWidth): return false
  if right.len > 0 and not number(right, preferredWidth): return false
  preferredWidth == 0 or preferredWidth >= minWidth

proc resourcesAsked*(options: RunOptions): bool =
  ## Whether the caller asked for a limit or a reservation, so that running
  ## without a lease is not what it counts on. The stats key, adapter, lane
  ## and I/O class do not count: they name or place the work.
  options.widthGiven or options.cap or options.memoryGiven or
    options.expectedMemoryBytes > 0'u64

const RunLabelMaxBytes* = 80
  ## The longest `--label` taken (LABEL above).

proc runLabelProblem*(text: string): string =
  ## Why `text` is not a run label, or "" when it is one: 1 to
  ## `RunLabelMaxBytes` bytes of ASCII letters, digits and `. _ : / @ -`.
  ## The text itself is not repeated: a refused one may hold anything.
  if text.len == 0:
    return "a label must not be empty"
  if text.len > RunLabelMaxBytes:
    return "a label is at most " & $RunLabelMaxBytes & " bytes, got " &
      $text.len
  for ch in text:
    if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '.', '_', ':', '/', '@', '-'}:
      return "a label takes only letters, digits and . _ : / @ -"
  ""

proc parseRunArgs*(args: seq[string]; options: var RunOptions;
                   error: var string): bool =
  options = RunOptions(minWidth: 1, stopGraceMillis: -1)
  var i = 0
  while i < args.len:
    let arg = args[i]
    case arg
    of "--width":
      if i + 1 >= args.len or
          not parseWidthRange(args[i + 1], options.minWidth,
            options.preferredWidth):
        error = "--width takes N or MIN:PREF with whole numbers from 1 " &
          "(MIN <= PREF)"
        return false
      options.widthGiven = true
      i += 2
    of "--mem":
      let given = if i + 1 < args.len: args[i + 1] else: ""
      if not parseByteSize(given, options.memoryBytes):
        error = byteSizeRefusal("--mem", given)
        return false
      options.memoryGiven = true
      i += 2
    of "--project":
      if i + 1 >= args.len or args[i + 1].len == 0:
        error = "--project needs a value"
        return false
      options.project = args[i + 1]
      i += 2
    of "--entry-point":
      if i + 1 >= args.len or args[i + 1].len == 0:
        error = "--entry-point needs a value"
        return false
      options.entryPoint = args[i + 1]
      i += 2
    of "--stats-key":
      if i + 1 >= args.len or args[i + 1].len == 0:
        error = "--stats-key needs a value"
        return false
      options.statsKey = args[i + 1]
      i += 2
    of "--adapter":
      if i + 1 >= args.len:
        error = "--adapter needs a name (or list, none)"
        return false
      let name = args[i + 1]
      if name == "list":
        options.listAdapters = true
      elif name != "none" and findAdapter(name) < 0:
        error = "unknown adapter '" & name & "'; try --adapter list"
        return false
      else:
        options.adapter = name
      i += 2
    of "--cap":
      options.cap = true
      inc i
    of "--io-class":
      if i + 1 >= args.len or not parseIoClassName(args[i + 1],
          options.ioClass):
        error = "--io-class takes normal, io-heavy or exclusive-io"
        return false
      options.ioClassDeclared = true
      i += 2
    of "--expect-mem":
      # The one size parser every RunQuota command line shares, so
      # `--expect-mem 4G` and `--mem 4G` cannot mean two different sizes.
      var size = 0'u64
      let given = if i + 1 < args.len: args[i + 1] else: ""
      if not parseByteSize(given, size):
        error = byteSizeRefusal("--expect-mem", given)
        return false
      options.expectedMemoryBytes = size
      i += 2
    of "--state-dependent-peak":
      options.stateDependentPeak = true
      inc i
    of "--time-limit":
      let given = if i + 1 < args.len: args[i + 1] else: ""
      var millis = 0'u64
      if not parseDuration(given, millis) or millis > MaxTimeLimitMillis:
        error = "--time-limit: '" & given & "' is not a duration such as " &
          "90s, 10m or 2h (at most 7d)"
        return false
      options.timeLimitMillis = int(millis)
      i += 2
    of "--stop-grace":
      if i + 1 >= args.len:
        error = "--stop-grace needs a number of seconds"
        return false
      let millis = parseStopGrace(args[i + 1])
      if millis < 0:
        error = "--stop-grace: '" & args[i + 1] & "' is not a number of " &
          "seconds (0 to 3600)"
        return false
      options.stopGraceMillis = millis
      i += 2
    of "--lane":
      # THE GROUP-NAME RULE, checked here rather than at registration: a
      # name the daemon would refuse must stop the step before its command
      # starts, with the reason, and not after a connect.
      if i + 1 >= args.len:
        error = "--lane needs a session group name"
        return false
      let problem = sessionGroupNameProblem(args[i + 1])
      if problem.len > 0:
        error = "--lane: " & problem
        return false
      options.lane = args[i + 1]
      i += 2
    of "--label":
      # Checked here, before anything connects or starts: a label is shown
      # wherever leases are listed, so only a short, plain form is taken.
      if i + 1 >= args.len:
        error = "--label needs a value"
        return false
      let problem = runLabelProblem(args[i + 1])
      if problem.len > 0:
        error = "--label: " & problem
        return false
      options.label = args[i + 1]
      i += 2
    of "--verbose", "-v":
      options.verbose = true
      inc i
    of "--":
      options.command = args[i + 1 .. ^1]
      i = args.len
    else:
      error = "unknown run argument: " & arg
      return false
  if options.listAdapters:
    return true
  if options.command.len == 0:
    error = "missing command; usage: runquota run [--width MIN[:PREF]] " &
      "[--mem SIZE] [--stats-key KEY] [--expect-mem SIZE] " &
      "[--state-dependent-peak] [--io-class CLASS] [--adapter NAME] " &
      "[--lane NAME] [--time-limit DURATION] [--stop-grace SECONDS] " &
      "[--label TEXT] -- COMMAND [ARG...]"
    return false
  true

proc projectNameOf*(dir: string): string =
  ## The project a working directory belongs to: the base name of the
  ## nearest ancestor holding a `.git` entry (directory or file, so
  ## worktrees count), else the base name of the directory itself.
  var current = absolutePath(dir)
  while true:
    if dirExists(current / ".git") or fileExists(current / ".git"):
      return extractFilename(current)
    let parent = parentDir(current)
    if parent.len == 0 or parent == current: break
    current = parent
  extractFilename(absolutePath(dir))

proc deriveStatsKey*(command: seq[string]; cwd: string): string =
  ## `run/<program>@<project>`: the program's base name plus the project of
  ## the working directory, so the same tool in different projects learns
  ## separate shapes. The `run/` prefix keeps these apart from keys other
  ## clients choose.
  let program = if command.len > 0: baseName(command[0]) else: "command"
  "run/" & program & "@" & projectNameOf(cwd)

proc runStatsKey*(options: RunOptions; cwd: string): string =
  ## The key the run is recorded and learned under: `--stats-key`, else the
  ## derived one. `--label` never enters it (LABEL above).
  if options.statsKey.len > 0: options.statsKey
  else: deriveStatsKey(options.command, cwd)

proc runLeaseLabel*(options: RunOptions): string =
  ## The lease's label: `--label`, else `run <program>`.
  if options.label.len > 0: options.label
  else: "run " & baseName(options.command[0])

proc preferredWidthFor*(options: RunOptions): int =
  ## The width asked for first: an explicit PREF, else the host default;
  ## never below MIN. THE LEARNED WIDTH IS THE DAEMON'S: `runquota run`'s
  ## host request marks this default as one when no PREF was given
  ## (`withPreferredDefault`), and a daemon at `LearnedWidthMinor` puts the
  ## command's learned width in its place, from the CPU profiles of the
  ## key's earlier runs. The client has nothing to learn from itself.
  let wanted =
    if options.preferredWidth > 0: options.preferredWidth
    else: defaultPreferredWidth()
  max(wanted, options.minWidth)

proc widthLadder*(preferred, minimum: int): seq[int] =
  ## The widths to try, widest first: PREF, then halves of it, ending at
  ## MIN. A daemon that predates negotiated widths grants a lease whole or
  ## refuses it, so against one a range is negotiated by asking again lower
  ## after a refusal.
  var width = preferred
  while width > minimum:
    result.add width
    width = max(minimum, width div 2)
  result.add minimum

proc grantedSlots(lease: RunQuotaLease): int =
  ## Whole slots in a grant (a fractional grant rounds up: it was paid for).
  let milli = int(lease.resources.cpu.value)
  max(1, (milli + 999) div 1000)

proc exitCodeOf(completion: ProcessCompletion): int =
  if completion.exited: completion.exitCode
  elif completion.signaled: 128 + completion.signal
  else: 1

proc runUnleased(command: seq[string]; env: seq[string];
                 options: RunOptions): int =
  ## No daemon: run the command as given. STOP SIGNALS AS WITH A LEASE: the
  ## same handlers and the same launch, so a SIGTERM or SIGHUP is forwarded
  ## and the command's own end is reported, one before the launch starts
  ## nothing, and one that reaches the child before its exec ends it there
  ## (`launchProcess`). Without them the signal ended this process at once
  ## and left the command running, no longer waited for.
  when defined(posix):
    installSignalForwarding()
    let early = pendingTerminationSignal()
    if early != 0:
      sayNotice("runquota run: stopped by signal " & $early &
        " before the command started")
      return 128 + int(early)
  try:
    var spec = commandSpec(command, env = env, stdio = inheritStdio,
      createProcessGroup = false)
    spec.timeLimitMillis = options.timeLimitMillis
    var graceProblem = ""
    spec.stopGraceMillis = stopGraceMillisFor(options.stopGraceMillis,
      graceProblem)
    if options.timeLimitMillis > 0 and graceProblem.len > 0:
      # Without a limit the grace has no use here: no leaf of its own.
      sayNotice("runquota run: " & graceProblem)
    var child = launchForwarding(spec)
    let completion = child.waitForCompletion()
    when defined(posix):
      childEnded()
    child.close()
    if child.timeLimitHit: child.sayTimeLimit("runquota run") else: exitCodeOf(completion)
  except CatchableError as error:
    sayNotice("runquota run: cannot start " & command[0] & ": " &
      error.msg)
    127

var hostFileProblemSaid = false
  ## Whether this process has said that the host file could not be read
  ## for the memory cap's mode (`launcherMemoryCapSetting`).

proc launcherMemoryCapSetting*(): Option[MemoryCapMode] =
  ## The host file's `[enforcement] memoryCap` for RunQuota's CLI launchers,
  ## or none when the file does not set it. A file that cannot be read or
  ## parsed is treated as not setting it (a launcher never fails over a
  ## setting it only consults), and that is said once per process: the
  ## default it falls back to is kill on Linux and macOS, so a file that
  ## meant `off` must not change what a launch does without a word.
  var problem = ""
  result = enforcementMemoryCapSetting(problem)
  if problem.len > 0 and not hostFileProblemSaid:
    hostFileProblemSaid = true
    sayNotice("runquota: warning: " & (
      if " is ignored and the built-in defaults are used: " in problem: problem
      else: "cannot read " & hostConfigPath & " (" & problem & ")") &
      "; the memory cap is at its default (" &
      $defaultMemoryCapMode() & " on this OS, narrowed for each launch)")

proc launcherMemoryCapMode*(explicitStatsKey: bool;
                            root: CgroupRoot): MemoryCapModeChoice =
  ## The memory-cap mode for one launch by RunQuota's CLI launchers: the
  ## host file's mode when it sets one; otherwise, when
  ## `RUNQUOTA_MEMORY_CAP` names no mode or size of its own
  ## (`narrowsDefault`), the platform default narrowed by this launch's facts
  ## (`defaultMemoryCapModeAt`: off on Linux without placement, advisory for
  ## a derived command id or below an unsafe unit); else the platform
  ## default as is, for the variable to refine. `explicitStatsKey` is
  ## whether the command id was given with `--stats-key`; `root` is where
  ## placement puts the tree.
  let setting = launcherMemoryCapSetting()
  if setting.isSome:
    return MemoryCapModeChoice(mode: setting.get)
  if not narrowsDefault(memoryCapFromEnvironment()):
    return MemoryCapModeChoice(mode: defaultMemoryCapMode())
  defaultMemoryCapModeAt(explicitStatsKey, root)

proc memoryCapEnvRefusal*(): string =
  ## Why this process's `RUNQUOTA_MEMORY_CAP` is not a value a launcher
  ## accepts, or "" when it is (or is unset). Asked BEFORE the daemon is
  ## contacted, so a typo never costs a lease or a queue wait: a value is
  ## valid or not whatever the grant turns out to be.
  resolveMemoryCap(GrantMemoryCap(known: false), mcmOff,
    memoryCapFromEnvironment(), nested = false).error

proc daemonLostAfterCommandNotice*(reason: string): string =
  ## The one line a launcher (`run`, `acquire -- CMD`) writes, after its
  ## verb, when the daemon was lost at the finish, the release or the close
  ## after its command had ended. The command's exit status and output stand,
  ## as for the jobserver bridge: the command ran under a granted lease, and
  ## what is lost is the record of the run, which the daemon learns sizes
  ## from.
  "the daemon was lost after the command ran (" & reason &
    "); the command's status stands, the run's statistics are lost with it"

proc closeSessionAfterCommand*(session: var RunQuotaSession;
                               verb: string): bool =
  ## Close `session` once its command has ended. A daemon lost by then does
  ## not fail the launcher: the loss is said once on stderr (prefixed with
  ## `verb`, e.g. "runquota acquire") and false is returned. Every transport
  ## error counts as the daemon lost, a client error and the socket's own
  ## (EPIPE) alike.
  try:
    session.closeSession()
    true
  except CatchableError as lost:
    sayNotice(verb & ": " & daemonLostAfterCommandNotice(lost.msg))
    false

proc printMemoryCapReport*(report: string) =
  ## The report of a tree that passed its memory cap, on stderr, as the
  ## command ends (empty: nothing to say).
  if report.len > 0:
    sayNoticeText(report)

proc memoryCapFallbackNote(memoryCap: MemoryCapResolution;
                           daemonMinor: uint16): string =
  ## A kill-mode cap that fell back to advisory (`fallback`), with the
  ## daemon's protocol minor named when that is why the grant lacks the
  ## kill figure: a daemon below `WarnFirstMinor` sends none. "" when the
  ## cap did not fall back.
  if memoryCap.fallback.len == 0:
    return ""
  result = memoryCap.fallback
  if daemonMinor < WarnFirstMinor:
    result.add("; the daemon speaks protocol minor " & $daemonMinor &
      ", older than the kill figure (minor " & $WarnFirstMinor &
      "): a newer daemon sends it")

proc memoryControllerProblem(root: CgroupRoot): string =
  ## Linux: why the memory controller cannot reach a tree placed under
  ## `root`, or "". A root inside a caller's limited cgroup L (`holder`) is
  ## made ready by the launch, which enables `memory` below L where L has
  ## it (`prepareHolder`), so L's own controllers decide; any other root,
  ## its own or, before it exists, its parent's (`probeMemory`).
  when defined(linux):
    if root.holder.len > 0:
      let path = root.holder / "cgroup.controllers"
      var listed = ""
      try:
        listed = readFile(path)
      except IOError, OSError:
        return "the memory controller cannot be checked in " & root.holder &
          ": its cgroup.controllers could not be read (" &
          getCurrentExceptionMsg() & ")"
      if "memory" notin listed.splitWhitespace():
        return "the memory controller is not available in " & root.holder &
          " (missing from its cgroup.controllers)"
      return ""
    let probe = probeMemory(root)
    if probe.available: "" else: probe.problem
  else:
    ""

proc memoryCapRefusal(memoryCap: MemoryCapResolution; fallbackNote: string;
                      placement: TreePlacement; root: CgroupRoot): string =
  ## Why `RUNQUOTA_STRICT` refuses this run's memory cap, or "": a cap
  ## in kill mode that nothing would enforce.
  ##
  ## * It fell back to advisory: the grant carries no kill figure
  ##   (`fallbackNote`, `memoryCapFallbackNote`).
  ## * Linux: the tree is placed, but the memory controller does not reach
  ##   its leaf, so no `memory.max` can be written
  ##   (`memoryControllerProblem`).
  ##
  ## Not refused here: a cap off or advisory by choice, a run whose cap is
  ## lifted (`RUNQUOTA_MEMORY_CAP=off`), and a nested launcher (its
  ## parent's cap holds it).
  ##
  ## NOT REFUSED YET: a kill-mode cap on a tree that is not placed at all
  ## (no cgroup root). Nothing enforces it either; the launch says "memory
  ## cap not enforced" and runs. Refusing it would also refuse every STRICT
  ## run that has no placement today, so it comes as a change of its own,
  ## once those runs are placed.
  if fallbackNote.len > 0:
    return fallbackNote
  if memoryCap.error.len > 0 or memoryCap.capBytes == 0'u64 or
      memoryCap.action != mcaKill:
    return ""
  when defined(linux):
    if placement.target.placed:
      let problem = memoryControllerProblem(root)
      if problem.len > 0:
        return "the tree's cgroup leaf can hold no memory limit: " & problem
  ""

proc capNotEnforced(why, effect, wayOut: string): bool =
  ## A `--cap` this run cannot enforce, said before the command starts.
  ## With `RUNQUOTA_STRICT` set it is a REFUSAL: one line naming the reason
  ## and the way out, and true, upon which the caller gives back what it
  ## holds and exits `StrictRefusalExitCode` without starting the command.
  ## Without it, a warning that `effect` (the width is booked) while the
  ## tree is not held to it, and false: the command runs.
  if strictRequested():
    sayNotice("runquota run: " & StrictEnvVar & " is set and --cap " &
      "cannot be enforced: " & why & "; not running the command. " & wayOut)
    return true
  sayNotice("runquota run: warning: --cap not enforced: " & why &
    "; " & effect & ". " & wayOut & " Set " & StrictEnvVar &
    "=1 to refuse instead.")
  false

proc capWayOut(): string =
  ## How to get a `--cap` that is enforced, where this host's placement
  ## gave none.
  when not defined(posix):
    "Run without --cap."
  else:
    if parentLeaseFromEnvironment().isSome:
      "The tree is a parent lease's, placed by its own launcher: cap the " &
        "outer run, or run this one without --cap."
    else:
      # The path to set is the one a launch would use itself: runquota.slice
      # in this user's manager (`defaultRootFor`).
      var own = ""
      try:
        own = parseOwnCgroup(readFile("/proc/self/cgroup"))
      except IOError, OSError:
        discard
      let slice = defaultRootFor(own, int(posix.geteuid()))
      if slice.len > 0:
        "Start the caller with -p Delegate=yes (systemd-run) and set " &
          CgroupRootEnvVar & "=" & slice & ", or run without --cap."
      else:
        # Not inside its user manager's subtree (an ssh session's scope, a
        # system service): only a user unit can be delegated to it.
        let uid = $int(posix.geteuid())
        "Start it as a user unit, systemd-run --user -p Delegate=yes, " &
          "with " & CgroupRootEnvVar & "=" & CgroupMountPoint &
          "/user.slice/user-" & uid & ".slice/user@" & uid &
          ".service/runquota.slice, or run without --cap."

proc chooseAdapter(options: RunOptions): int =
  case options.adapter
  of "none": -1
  of "": detectAdapter(options.command)
  else: findAdapter(options.adapter)

when defined(posix):
  proc runInsideBridge(options: RunOptions; statsKey: string;
                       adapterIndex: int; clientVersion: string;
                       jobserver: InheritedJobserver): int =
    ## `run` inside a jobserver bridge's tree: the width is the bridge's
    ## tokens (`bridge_join`), handed to the command through the adapter
    ## and `RUNQUOTA_RUN_WIDTH` exactly as a granted width would be. A
    ## command no adapter bounds gets width 1 here, and takes the bridge's
    ## tokens itself.
    if options.cap:
      # The tree is the bridge's; a leaf of its own would move it out. Said
      # before any token is taken, so a refusal holds nothing to give back.
      if capNotEnforced("the command runs inside a jobserver bridge's tree",
          "it runs at the width of the bridge's tokens it takes, and the " &
            "bridge's tree is not held to that width",
          "Run it outside the bridge, or without --cap."):
        return StrictRefusalExitCode
    if options.verbose and options.expectedMemoryBytes > 0'u64:
      # NOTHING TO SIZE: the bridge's lease already holds the memory its
      # tree uses, and the report is a fixed reporting-only sub-lease.
      sayNotice("runquota run: --expect-mem not sent: the command " &
        "joins a jobserver bridge, whose lease already holds the memory " &
        "its tree uses")
    let adapters = registry()
    let preferred = preferredWidthFor(options)
    # Tokens are taken only for a command given its width explicitly: one
    # an adapter recognises and bounds (`widthUseInsideBridge`). Anything
    # else (make, a script) is left to take the bridge's tokens itself
    # through `MAKEFLAGS`, and so is a tool that is itself a jobserver
    # client (cargo under `cargo nextest`, through `CARGO_MAKEFLAGS`): the
    # client takes no tokens for it, since its own cargo would then wait for
    # them. What the jobserver does not bound (nextest's test threads) is
    # still bounded, at the width the client holds
    # (`applyAdapterInsideBridge`).
    let use = widthUseInsideBridge(adapterIndex, options.command)
    let commandFor = proc (width: int): CommandSpec =
      var command = options.command
      var env = @[WidthEnvVar & "=" & $width, StatsKeyEnvVar & "=" & statsKey]
      if use in {bwuExplicit, bwuJobserverClient}:
        let outcome = applyAdapterInsideBridge(adapters[adapterIndex],
          options.command,
          adapterWidthInsideBridge(use, width, jobserver.jobs))
        command = outcome.argv
        env.add outcome.env
        if options.verbose:
          for note in outcome.notes:
            sayNotice("runquota run: " & adapters[adapterIndex].name &
              ": " & note)
      if options.verbose:
        sayNotice("runquota run: width " & $width & ": " &
          command.join(" "))
      result = commandSpec(command, env = env, stdio = inheritStdio,
        createProcessGroup = false)
      if options.timeLimitMillis > 0:
        var graceProblem = ""
        result.timeLimitMillis = options.timeLimitMillis
        result.stopGraceMillis = stopGraceMillisFor(options.stopGraceMillis,
          graceProblem)
        if graceProblem.len > 0:
          sayNotice("runquota run: " & graceProblem)
    let explicitWidth = use == bwuExplicit
    runInsideBridge(jobserver, "runquota run", clientVersion,
      runLeaseLabel(options), statsKey, options.minWidth,
      preferred, explicitWidth, options.verbose, commandFor).code

proc runRun*(args: seq[string];
             describeFailure: proc(message: string; last: Diagnostic): string;
             clientVersion: string): int =
  ## The `run` verb. `describeFailure` renders a client error the way the
  ## rest of the CLI does (message plus the daemon's detail).
  var options: RunOptions
  var error = ""
  if not parseRunArgs(args, options, error):
    sayNotice("runquota run: " & error)
    return 2
  let capRefusal = memoryCapEnvRefusal()
  if capRefusal.len > 0:
    sayNotice("runquota run: " & capRefusal)
    return 2
  if options.listAdapters:
    echo renderAdapterList()
    return 0
  # THE LANE IS SET BEFORE ANYTHING CONNECTS OR STARTS (LANE above): every
  # path below -- a session registered here, a sub-lease under a parent or a
  # bridge, the unleased fallback -- then runs the command with it.
  if options.lane.len > 0:
    putEnv(SessionGroupEnvVar, options.lane)
  else:
    # THE SERVICE UNIT'S GROUP IS PASSED DOWN LIKE A LANE: the command runs in
    # a cgroup of its own, where the clients it starts could not find it.
    let group = sessionGroupFromEnvironment()
    if group.name.len > 0:
      putEnv(SessionGroupEnvVar, group.name)
  let statsKey = runStatsKey(options, getCurrentDir())
  let adapterIndex = chooseAdapter(options)
  let adapters = registry()

  # THE NEAREST SUPERVISOR DECIDES WHERE THE WIDTH COMES FROM. A bridge
  # removes `RUNQUOTA_PARENT_LEASE` from its command's environment, so a
  # parent lease seen here was exported below any bridge this process runs
  # in, and is the nearer of the two.
  var parent = parentLeaseFromEnvironment()
  var parentVar = ParentLeaseEnvVar
  when defined(posix):
    let jobserver = inheritedJobserver()
    # Inside a bridge's tree: joined to it, or under a nearer jobserver
    # inside it. Either way the host is not asked.
    if parent.isNone and (jobserver.fifo.len > 0 or jobserver.nearer):
      return runInsideBridge(options, statsKey, adapterIndex, clientVersion,
        jobserver)
    # A BRIDGE WHOSE FIFO THIS PROCESS CANNOT SEE: a sub-lease of the
    # bridge's lease first, as under a parent lease; the host only when the
    # daemon says that lease is not live (`hiddenBridgeParent`).
    if parent.isNone:
      parent = hiddenBridgeParent(jobserver)
      if parent.isSome:
        parentVar = BridgeLeaseEnvVar

  var client: RunQuotaClient
  var failure: ConnectFailure
  if not tryConnectDefault(client, failure):
    # An endpoint that exists and refuses is warned about; strict mode
    # refuses instead (`unleasedFallback`, shared by every launcher).
    let fallback = unleasedFallback("runquota run", failure)
    if fallback.message.len > 0:
      sayNotice(fallback.message)
    elif options.verbose:
      sayNotice("runquota run: no daemon reached (" &
        failureReason(failure) & "); running the command unchanged")
    elif options.resourcesAsked():
      # No endpoint at all, the one failure `unleasedFallback` is quiet
      # about, but this caller asked for a limit it does not get.
      sayNotice("runquota run: no RunQuota daemon at " &
        failure.endpoint & "; running the command without a lease. Set " &
        StrictEnvVar & "=1 to refuse instead.")
    if not fallback.run:
      return StrictRefusalExitCode
    if options.cap:
      # No grant, so no width to cap at; never silently.
      sayNotice("runquota run: --cap not enforced: no daemon " &
        "answered, so there is no granted width to cap at")
    return runUnleased(options.command, @[StatsKeyEnvVar & "=" & statsKey],
      options)
  defer: client.close()
  # AN ENDPOINT REACHED BY ITS ATTESTATION IS SAID SO, where the caller
  # asked to hear how the connection was made (`attestationNotice`).
  let attestedNotice = client.attestationNotice("runquota run")
  if attestedNotice.len > 0 and (options.verbose or strictRequested()):
    sayNotice(attestedNotice)

  # Only here, where the step asks the host for a lease of its own: under a
  # parent lease or a bridge its group decides nothing. A terminal of the
  # user's own is `interactive`'s and is not warned; a command over ssh
  # carries nothing of who sent it.
  if getEnv(SessionGroupEnvVar).len == 0 and getEnv(ClassEnvVar).len == 0 and
      getEnv("SSH_CONNECTION").len > 0:
    sayNotice("runquota run: warning: this step names no session group and " &
      "runs over ssh, so it joins your interactive group; name its lane " &
      "(--lane NAME) or set " & SessionGroupEnvVar)
  var session = client.registerSession("runquota run", clientVersion,
    options.project, options.entryPoint)
  # THE EXPECTED PEAK goes only on a HOST lease, and only to a daemon that
  # reads it: an older one refuses the requester flag that announces it, and
  # would refuse the whole request. Said before the command starts, never
  # silently, since the caller asked for a sizing the daemon will not apply.
  # A sub-lease carries none (below), so this is said only once the request
  # is known to be a host lease.
  let sendExpected = options.expectedMemoryBytes > 0'u64 and
    client.supportsExpectedMemory()
  # THE STATE-DEPENDENT-PEAK BIT likewise goes only to a daemon that reads
  # it; an older one would refuse the request. Said before the command
  # starts: the caller asked that no learned cap bound it, and that daemon
  # may grant one.
  let sendStateDependent = options.stateDependentPeak and
    client.supportsStateDependentPeak()
  proc noteExpectedForHostLease() =
    if options.stateDependentPeak and not sendStateDependent:
      sayNotice("runquota run: --state-dependent-peak not sent: the " &
        "daemon predates it, and may cap the command from its history")
    if options.expectedMemoryBytes > 0'u64:
      if not sendExpected:
        sayNotice("runquota run: --expect-mem not sent: the daemon " &
          "predates expected-peak hints")
      elif options.verbose:
        sayNotice("runquota run: expected peak " &
          $options.expectedMemoryBytes & " bytes (" &
          formatBinaryBytes(options.expectedMemoryBytes) & ") sent")
  # Build-wait pressure: the queue wait, reported at the grant
  # (`pressure-reports`, off by default).
  var pressure = startSingleCommandPressure()
  var lease: RunQuotaLease
  var granted = false
  # Whether the granted lease is a host lease whose request carried the
  # expected peak: only then is the declaration compared with the grant's
  # corroborated peak.
  var expectedSent = false
  try:
    pressure.noteRequested()
    let preferred = preferredWidthFor(options)
    let label = runLeaseLabel(options)
    if parent.isSome and client.supportsSubLeases():
      # A SUB-LEASE OF THE PARENT, never a host lease: the parent holds the
      # width this tree may use, and the host may have nothing else left.
      # No memory of its own unless `--mem` says otherwise.
      try:
        # MIN clamped to the parent's grant when its supervisor said what
        # that was; otherwise as asked, and a minimum wider than the parent
        # is denied.
        #
        # UNDER A HIDDEN BRIDGE, THE IMPLICIT TOKEN ONLY: one slot, no
        # memory, whatever `--width` and `--mem` say -- what a client that
        # sees the FIFO runs on. The bridge's width is out as tokens, so more
        # would count it twice, and a request sized by these flags could be
        # denied where that client runs.
        let hidden = parentVar == BridgeLeaseEnvVar
        let minMilli =
          if hidden: 1000'u32
          else: clampMinToParent(uint32(options.minWidth) * 1000'u32)
        let preferredMilli =
          if hidden: 1000'u32
          else: max(minMilli, uint32(preferred) * 1000'u32)
        # MEMORY clamped to what the parent has free, by the daemon, with a
        # one-line notice (to its total, by this client, against an older
        # daemon; `subLeaseMemory`): a lease's memory is a reservation, not
        # a limit, and the host already admitted the parent.
        let memory = client.subLeaseMemory(
          if options.memoryGiven and not hidden: options.memoryBytes
          else: 0'u64)
        lease = session.requestSubLeaseWaiting(parent.get(), label, statsKey,
          milliCpu(minMilli), milliCpu(preferredMilli), bytes(memory.bytes),
          memoryClampable = memory.clampable)
        granted = true
        # THE NOTICE ONLY ONCE THE CLAMPED SUB-LEASE IS HELD, naming what
        # was granted: a parent the daemon refuses as unusable sends this
        # client to a host lease with the memory asked for, and a notice
        # printed before the request would then be false.
        let memoryNotice = memory.memoryClampNotice(
          lease.resources.memory.value, $parent.get())
        if memoryNotice.len > 0:
          sayNotice("runquota run: " & memoryNotice)
        if options.verbose:
          sayNotice("runquota run: sub-lease " & $lease.id.value &
            " of parent lease " & $parent.get())
          if options.expectedMemoryBytes > 0'u64:
            # NOTHING TO SIZE: a sub-lease draws on memory the parent was
            # already charged, so the request carried no expected peak.
            sayNotice("runquota run: --expect-mem not sent: the " &
              "lease is a sub-lease of parent lease " & $parent.get() &
              ", whose memory the host already charged")
      except RunQuotaClientError as refusal:
        if client.lastDiagnostic.code != diagInvalidArgument:
          when defined(posix):
            if parentVar == BridgeLeaseEnvVar:
              # A HIDDEN BRIDGE WHOSE LEASE CANNOT HOLD ONE SLOT: a client
              # that saw its FIFO would run on its implicit token, so this
              # one does too, at width 1, never asking the host
              # (`bridge_join`, as under a nearer jobserver).
              sayNotice("runquota run: " & BridgeLeaseEnvVar & "=" &
                $parent.get() & " cannot hold one slot (" & refusal.msg &
                "); running at width 1 on the implicit token")
              session.closeSession()
              client.close()
              return runInsideBridge(options, statsKey, adapterIndex,
                clientVersion, InheritedJobserver(nearer: true))
          # `denied`: the parent can never hold it. Final, at once: a host
          # lease would not make it fit, and waiting would not either.
          sayNotice("runquota run: no sub-lease of " &
            (if parentVar == BridgeLeaseEnvVar: "bridge lease "
              else: "parent lease ") & $parent.get() & ": " &
            describeFailure(refusal.msg, client.lastDiagnostic))
          return 1
        # THE PARENT IS UNUSABLE -- stale, ended, or another user's. There
        # is nothing to wait behind; a leftover variable must not make the
        # command unrunnable.
        sayNotice("runquota run: " & parentVar & "=" &
          $parent.get() & " cannot be used (" & refusal.msg & ")" &
          (when defined(posix):
            (if jobserver.fifo.len > 0 or jobserver.nearer:
              "; joining the jobserver bridge"
            else: "; taking a host lease")
          else: "; taking a host lease"))
        when defined(posix):
          if jobserver.fifo.len > 0 or jobserver.nearer:
            session.closeSession()
            client.close()
            return runInsideBridge(options, statsKey, adapterIndex,
              clientVersion, jobserver)
    elif parent.isSome:
      # NEVER A HOST LEASE UNDER A PARENT: it would wait behind the
      # parent's own reservation. Final, before the command runs.
      sayNotice("runquota run: " &
        client.subLeaseUpgradeRefusal(parent.get()))
      return 1
    # A daemon that negotiates widths is asked once, for the range: it
    # grants the widest width that is free. An older one grants a single
    # value whole or refuses it, so the range is walked down a ladder.
    if not granted:
      noteExpectedForHostLease()
    let ladder =
      if granted: @[]
      elif client.supportsNegotiatedWidths(): @[preferred]
      else: widthLadder(preferred, options.minWidth)
    var lastError = ""
    for width in ladder:
      var request = resourceRequest(label,
        milliCpu(uint32(width) * 1000'u32),
        bytes(if options.memoryGiven: options.memoryBytes
              else: RunLeaseMemoryBytes))
      if client.supportsNegotiatedWidths():
        # Not resizable: the width reaches the command once, as a flag.
        request = request.withWidthRange(
          milliCpu(uint32(options.minWidth) * 1000'u32),
          milliCpu(uint32(width) * 1000'u32))
        # The command is launched below at the lower weight when the grant
        # is reclaimed (`reclaimedNice`), so this launcher may receive one.
        request = request.acceptingReclaimed()
        # NO PREF GIVEN: the default may give way to the command's learned
        # width. Only on the one request a negotiating daemon is sent; the
        # ladder for an older daemon asks for widths as given.
        if options.preferredWidth == 0 and client.supportsLearnedWidth():
          request = request.withPreferredDefault()
      request.commandStatsId = statsKey
      if not options.memoryGiven:
        request = request.withDefaultMemory()
      if sendExpected:
        request = request.withExpectedMemory(options.expectedMemoryBytes)
      if sendStateDependent:
        request = request.withStateDependentPeak()
      if options.timeLimitMillis > 0:
        # Enforced here whatever the daemon; one that reads it may take the
        # command for a short one. An older one is not sent it. A wrong
        # `RUNQUOTA_STOP_GRACE` is reported at the launch.
        var unread = ""
        request = request.withTimeLimit(statedLimitMillis(
          options.timeLimitMillis,
          stopGraceMillisFor(options.stopGraceMillis, unread)))
      if options.ioClassDeclared:
        request = request.withIoClass(options.ioClass)
      try:
        lease = session.requestLeaseWaiting(request)
        granted = true
        expectedSent = sendExpected
        break
      except RunQuotaClientError as refusal:
        lastError = describeFailure(refusal.msg, client.lastDiagnostic)
    if not granted:
      sayNotice("runquota run: no lease at width " &
        $options.minWidth & " or above: " & lastError)
      return 1
    pressure.reportGranted(session)
  except RunQuotaClientError as failure:
    sayNotice("runquota run: " &
      describeFailure(failure.msg, client.lastDiagnostic))
    return 1

  # A DECLARATION THAT DISAGREES WITH THE COMMAND'S RECENT RUNS, in either
  # direction, is said in one line before the command starts. The grant
  # carries the corroborated peak only from a daemon at
  # `CorroboratedPeakMinor` and only once three runs agree, so neither
  # warning rests on one run; admission is unchanged, the declaration
  # still sizes the run. An over-declaration is said when the command has
  # ended: a command that only waited for work done elsewhere was never
  # measured, so the recent peaks it is compared with are not its size.
  var overDeclared = ""
  if expectedSent:
    let mismatch = declarationMismatchLine(statsKey,
      options.expectedMemoryBytes, lease.memoryCap.corroboratedPeakBytes,
      lease.memoryCap.corroboratedPeakOrigin)
    if declarationMismatch(options.expectedMemoryBytes,
        lease.memoryCap.corroboratedPeakBytes) == dmOverDeclared:
      overDeclared = mismatch
    elif mismatch.len > 0:
      sayNotice("runquota run: " & mismatch)
  let slots = grantedSlots(lease)
  var command = options.command
  var env = @[WidthEnvVar & "=" & $slots, StatsKeyEnvVar & "=" & statsKey,
    lease.parentLeaseEnvEntry(), lease.parentCpuEnvEntry(),
    lease.parentMemoryEnvEntry()]
  if adapterIndex >= 0:
    let outcome = applyAdapter(adapters[adapterIndex], options.command, slots)
    command = outcome.argv
    env.add outcome.env
    if options.verbose:
      for note in outcome.notes:
        sayNotice("runquota run: " & adapters[adapterIndex].name &
          ": " & note)
  if options.verbose:
    sayNotice("runquota run: lease " & $lease.id & " width " &
      $slots & (if lease.reclaimed: " (reclaimed, nice +" &
        $lease.reclaimedNice() & ")" else: "") &
      (when defined(windows): (if options.cap: " (CPU cap " &
        $int(lease.resources.cpu.value) & " milli-CPU)" else: "") else: "") &
      ": " & command.join(" "))
  # Where the tree runs below admission; with `--cap`, a leaf of its own at
  # the granted width.
  var placement: TreePlacement
  # One root for the placement and the memory cap's default, which follows
  # it on Linux (`launcherMemoryCapMode`).
  let cgroupRoot = launcherCgroupRoot()
  try:
    placement = session.treePlacement(lease,
      capMilli = (if options.cap: uint64(
          lease.resources.cpu.value) else: 0'u64),
      root = cgroupRoot,
      jobPriorityOn = launcherJobPriorityOn(),
      qosOn = launcherQosOn())
  except RunQuotaClientError as failure:
    sayNotice("runquota run: " &
      describeFailure(failure.msg, client.lastDiagnostic))
    return 1

  # THE MEMORY CAP: the grant's, as the host file and `RUNQUOTA_MEMORY_CAP`
  # say to apply it. The variable was validated before the daemon was asked.
  let capMode = launcherMemoryCapMode(options.statsKey.len > 0, cgroupRoot)
  let memoryCap = resolveMemoryCap(lease.memoryCap, capMode.mode,
    memoryCapFromEnvironment(),
    nested = parentLeaseFromEnvironment().isSome, modeReason = capMode.reason)
  if options.verbose:
    sayNotice("runquota run: memory cap " &
      (if memoryCap.capBytes > 0'u64:
        $memoryCap.capBytes & " bytes (" & $memoryCap.basis & ", " &
          $memoryCap.action & ")" &
          (if memoryCap.warnBytes > 0'u64:
            "; warns past " & $memoryCap.warnBytes & " bytes (" &
              $memoryCap.basis & "), kills past " & $memoryCap.capBytes &
              " bytes"
          else: "")
      elif memoryCap.measure: "lifted; measured"
        else: "none: " & memoryCap.reason) &
      (if memoryCap.capBytes > 0'u64 and capMode.reason.len > 0:
        "; " & capMode.reason else: ""))

  # A MEMORY CAP IN KILL MODE THAT NOTHING WILL ENFORCE is refused under
  # RUNQUOTA_STRICT, before anything starts and with the lease given back,
  # as an unenforceable `--cap` is (`memoryCapRefusal`). A cap that fell
  # back to advisory is said every time, STRICT or not.
  let capFallback = memoryCap.memoryCapFallbackNote(
    client.capabilities.protocolMinor)
  if capFallback.len > 0:
    sayNotice("runquota run: memory cap falls back to advisory: " &
      capFallback)
  if strictRequested():
    let refusal = memoryCapRefusal(memoryCap, capFallback, placement,
      cgroupRoot)
    if refusal.len > 0:
      sayNotice("runquota run: " & StrictEnvVar & " is set and the " &
        "memory cap cannot be enforced: " & refusal & "; not running the " &
        "command. Run with " & MemoryCapEnvVar & "=advisory to have it " &
        "measured only, or without " & StrictEnvVar & ".")
      lease.release()
      session.closeSession()
      return StrictRefusalExitCode

  # A --cap THIS LAUNCH CANNOT ENFORCE (`capNotEnforced`). With no cgroup
  # target the launch could not hold the tree to the width, and under
  # RUNQUOTA_STRICT that is refused here, the lease given back as it was
  # granted, before anything starts. With a target, the strict launch is
  # told the placement is required (`requirePlacement`): a child that could
  # not join its leaf ends before it executes the command, and is refused
  # below. Windows enforces `--cap` through the Job Object's CPU rate.
  var requirePlacement = false
  when not defined(windows) and not defined(macosx):
    if options.cap and strictRequested():
      if not placement.target.placed:
        discard capNotEnforced(placement.placementNote(LaunchResult(
            fallbackNice: placement.fallbackNice,
            qosTier: placement.qosTier)),
          "", capWayOut())
        lease.release()
        session.closeSession()
        return StrictRefusalExitCode
      requirePlacement = true

  var code = 0
  var ran = false
  when defined(posix):
    installSignalForwarding()
  try:
    when defined(posix):
      # Told to stop while the lease was being granted or the handler armed:
      # start nothing.
      let early = pendingTerminationSignal()
      if early != 0:
        # Nothing ran, so there is no execution to finish: the lease is
        # given back as it was granted.
        lease.release()
        session.closeSession()
        return stoppedBeforeStart("run", int(early))
    lease.markStarting()
    var child: LaunchedProcess
    try:
      var spec = commandSpec(command, env = env,
        stdio = inheritStdio, createProcessGroup = false)
      spec.niceIncrement = lease.reclaimedNice()
      when defined(windows):
        if options.cap:
          # The granted width in milli-CPU becomes a hard Job Object CPU-rate
          # cap on the tree (the same quantity `slots` rounds up from).
          spec.cpuRateCapMilli = uint32(lease.resources.cpu.value)
      spec.applyPlacement(placement)
      spec.requirePlacement = requirePlacement
      spec.applyMemoryCap(memoryCap)
      # A STOP OF THIS LAUNCHER ENDS THE STEP: after the stop grace its own
      # leaf is killed, and the lease is finished only once the leaf is
      # empty (protocol spec, "A step ends with its launcher's stop").
      spec.stopEndsLeaf = true
      spec.stopVerb = "runquota run"
      spec.timeLimitMillis = options.timeLimitMillis
      var graceProblem = ""
      spec.stopGraceMillis = stopGraceMillisFor(options.stopGraceMillis,
        graceProblem)
      if graceProblem.len > 0:
        sayNotice("runquota run: " & graceProblem)
      child = launchForwarding(spec)
    except CatchableError as failure:
      lease.finish(outcome = launchFailed())
      lease.release()
      session.closeSession()
      sayNotice("runquota run: cannot start " & command[0] & ": " &
        failure.msg)
      return 127
    when defined(macosx):
      # A PLATFORM LIMIT, NOT A REFUSAL: macOS has no hard CPU cap for a
      # process tree, so `--cap` is said and the command runs, also under
      # RUNQUOTA_STRICT. The memory cap is this launcher's own there
      # (`memory_cap`), and one it cannot enforce is said loudly below.
      if options.cap:
        sayNotice("runquota run: --cap not enforced: " &
          placement.placementNote(child.info) & "; a platform limit: the " &
          "width is booked, the tree is not held to it, and the command " &
          "runs also under " & StrictEnvVar)
    elif not defined(windows):
      # (Windows enforces `--cap` through the Job Object's CPU rate above.)
      if options.cap and child.info.cgroupPath.len == 0:
        # Said as the command starts, never silently: the user asked for a
        # cap this host cannot give. Under RUNQUOTA_STRICT the placement was
        # required, so the child ended without executing the command: the
        # run is refused like a launch that failed.
        if capNotEnforced(placement.placementNote(child.info),
            "the width is booked, but the command's tree is not held to it",
            capWayOut()):
          discard child.waitForCompletion()
          when defined(posix):
            childEnded()
          child.close()
          lease.finish(outcome = launchFailed())
          lease.release()
          session.closeSession()
          return StrictRefusalExitCode
    if options.verbose:
      sayNotice("runquota run: " & placement.placementNote(child.info))
    # A cap that applies but that the platform did not enforce is said as
    # the command starts, never silently (as an unenforceable `--cap` is).
    let capNote = memoryCap.memoryCapNotEnforced(child.info)
    if capNote.len > 0:
      sayNotice("runquota run: " & capNote)
    try:
      lease.markRunning(childProcessId = child.info.processId,
        witnessPath = child.info.witnessPath)
    except CatchableError:
      # The daemon did not answer the report: the command may be charged by
      # no lease file, so it is ended rather than left running unleased
      # (`endChildOfUnansweredLease`). The error then reports as before.
      when defined(posix):
        endForwarding()
      child.endChildOfUnansweredLease()
      child.close()
      raise
    var completion = child.waitForCompletion()
    when defined(posix):
      childEnded()
    # THE OWN LEAF, settled before the lease is finished: after a stop it
    # must read empty (killed when the grace ran out); after a normal end,
    # what the command left behind is named.
    let settle = child.settleOwnLeaf()
    # The guard is retired AT ONCE, before anything here can fail: past this
    # point the launcher settled the leaf itself, and a later error (a
    # closed stderr, say) must not let the guard end what a normal end
    # leaves running.
    when defined(linux):
      child.stopLeafGuard()
    for line in leafSettleLines("runquota run", settle,
        child.stopGraceMillis, verbose = options.verbose):
      sayNotice(line)
    child.close()
    # The command's verdict, settled before anything that talks to the
    # daemon: a daemon lost at the finish must not change it.
    code =
      if child.timeLimitHit: child.sayTimeLimit(
          "runquota run") else: exitCodeOf(completion)
    ran = true
    if not settle.leafEmpty:
      # Processes of the stopped step are still there: the lease is NOT
      # finished, and the session is not closed either (the daemon refuses
      # to close a session that still owns a lease). The connection ends
      # with this process, so the daemon holds the lease (supervisor lost)
      # while the leaf it was told of (the witness) is populated.
      return code
    # The tree's totals and (with `profiles` on) its CPU profile, as
    # `runquota acquire -- CMD` sends them: they are what the daemon learns
    # a command's shape from, and predictive admission reads that shape.
    var outcome = finishOutcome(completion)
    if child.timeLimitHit:
      outcome = timeLimitOutcome(outcome)
    var capBlock = completion.finishMemoryCap(memoryCap)
    # THE REPORT FIRST: it is about the command that just ended, and it
    # must be said even when the daemon is gone by the time the finish is
    # sent.
    printMemoryCapReport(memoryCapReport(options.command.join(" "),
      statsKey, lease.memoryCap, capBlock,
      killed = outcome.kind == lfCapExceeded,
        killBytes = memoryCap.warnFirstKillBytes))
    if completion.onlyWaited():
      sayNotice("runquota run: " & onlyWaitedLine(statsKey,
        completion))
      completion = completion.withoutLearnableFigures()
      capBlock = completion.finishMemoryCap(memoryCap)
    elif overDeclared.len > 0:
      sayNotice("runquota run: " & overDeclared)
    if completion.leafCpuProblem.len > 0:
      sayNotice("runquota run: " & completion.leafCpuNote())
    lease.finish(outcome = outcome,
      peakMemoryBytes = completion.peakResidentMemoryBytes,
      processCount = completion.processCount,
      totals = completion.totals,
      cpuProfile = completion.cpuProfile,
      sizing = completion.finishSizing(),
      memoryCap = capBlock,
      partialTree = completion.figuresCoverPartOfTree(),
      memoryFigures = completion.finishMemoryFigures())
    lease.release()
    pressure.reportEnded(session)
    session.closeSession()
  except CatchableError as failure:
    # Every transport error counts as the daemon lost: a client error, and
    # the socket's own (a write into a closed connection: EPIPE), which is
    # not a `RunQuotaClientError`. Before the command ran it is the failure
    # `run` exits 1 for; after, the command's verdict stands and the loss is
    # said once (the EXIT STATUS list in this module's header).
    let reason =
      if failure of RunQuotaClientError:
        describeFailure(failure.msg, client.lastDiagnostic)
      else: failure.msg
    if ran:
      sayNotice("runquota run: " & daemonLostAfterCommandNotice(reason))
    else:
      sayNotice("runquota run: " & reason)
      code = 1
  code
