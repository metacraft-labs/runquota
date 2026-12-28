## `runquota jobserver`: hold one lease for a command and serve it a GNU make
## jobserver whose tokens are that lease's slots.
##
##   runquota jobserver [--width MIN[:PREF]] [--mem SIZE] [--expect-mem SIZE]
##                      [--stats-key KEY] [--verbose] -- COMMAND [ARG...]
##
## `--mem` is a reservation, which the command's learned memory figure may
## raise. `--expect-mem SIZE` states the run's peak, as `runquota run`'s
## does: a host lease is then admitted at the larger of the reservation and
## SIZE, and the learned figure is not consulted for admission (it still
## sets the cap). It is not sent for a sub-lease, whose memory the parent
## was already charged, nor to a daemon that predates it; both are said.
##
## This is the bridge for tools that already speak the GNU make jobserver
## protocol (GNU make 4.4, cargo and rustc, ninja 1.13, GCC's
## `-flto=jobserver`). Unlike `runquota run`, nothing about the tool's command
## line has to be known: the tool asks the jobserver for a token before each
## extra job and gives it back afterwards, so its parallelism follows the
## lease by construction.
##
## TOKEN ARITHMETIC. A jobserver client holds one IMPLICIT token for itself
## and reads a token from the jobserver only for each job beyond the first
## (GNU make's protocol, and cargo's: an inherited jobserver of three tokens
## gives four concurrent rustc). An N-slot grant therefore serves N - 1
## tokens; serving N would run N + 1 jobs.
##
## THE TRANSPORT is the GNU make 4.4 named FIFO,
## `--jobserver-auth=fifo:PATH`
## (https://www.gnu.org/software/make/manual/html_node/POSIX-Jobserver.html).
## The bridge creates it in a fresh 0700 directory, keeps it open read-write
## for the command's whole life (so token writes never block and a reader
## never sees end-of-file), and removes it when the command ends.
##
## ON WINDOWS the transport is a named semaphore instead, the form GNU make
## 4.4 and cargo's `jobserver` crate both use there: `--jobserver-auth=NAME`
## with no `fifo:`/`sem:` prefix, NAME created with `CreateSemaphoreA` and
## joined by a client with `OpenSemaphoreA`. A token is a unit of the
## semaphore's count; acquiring is `WaitForSingleObject` and returning is
## `ReleaseSemaphore`. A semaphore's maximum count is fixed at creation, so
## the bridge creates it with a generous ceiling and keeps its own handle open
## for the command's whole life; the semaphore is destroyed once the last
## handle (the bridge's and the command tree's) closes. The platform
## differences in leftover cleanup, terminal handling and nested joining are
## noted at the Windows procs below.
##
## NESTING. With `RUNQUOTA_PARENT_LEASE` set (by `runquota acquire`,
## `runquota run` or another supervising client), the lease is a SUB-LEASE of
## that parent: its slots come out of the parent's grant and never from the
## host ledger, so a nested tool cannot queue on the host behind its own
## parent. Against a daemon that predates sub-leases it exits 1 unrun and
## names the upgrade, rather than queue on the host behind that parent.
## Inside a bridge the jobserver itself is the nesting mechanism: the
## bridge removes `RUNQUOTA_PARENT_LEASE` from its command's environment (its
## whole width is already out as tokens), and a `runquota jobserver` started
## inside another bridge's tree joins that bridge's jobserver, as a recursive
## make joins its parent's. A `runquota run` or `runquota acquire` started
## there takes its width from the bridge's tokens too, and reports itself
## under the bridge's lease, which the bridge exports for that alone as
## `RUNQUOTA_BRIDGE_LEASE` (`bridge_join`).
##
## A MOVING WIDTH. Against a daemon that negotiates widths, a host lease is
## one request for the range MIN..PREF, declared resizable: the daemon may
## widen it while slots are free and narrow it back towards its grant when
## other work waits. The bridge reports the width it holds every
## `ResizePollMillis` (`LeaseResized`) and follows the target in each
## answer: widening by writing the extra tokens into the FIFO at once,
## narrowing by reading tokens back as the command returns them and keeping
## them. A token a running process holds is never taken and no process is
## signalled; while a narrowing is owed the bridge waits on the FIFO, so it
## is a reader of each returned token like the tool's own.
##
## GIVING UNUSED WIDTH BACK (`SelfNarrowing`). The grant is the widest width
## that is free, so a command that never reads a token -- a single-threaded
## step under a `1:8` bridge -- would otherwise hold a whole idle host from
## other work: four such bridges on 8 CPUs ran one after another. Against a
## daemon that lets a lease's holder lower its own target (protocol minor
## `ClientNarrowMinor`, `supportsClientNarrowing`), a host lease's bridge
## therefore:
##   - narrows itself, while at least half of its tokens have sat unused in
##     the FIFO for one `ResizePollMillis`, to its minimum plus the tokens in
##     use (`narrowTo`). Only the target moves at once; the charge follows
##     the width reported as the idle tokens are read back, so the freed
##     slots go to waiting work in that report's admission pass. A token a
##     running process holds is never taken, and the new target becomes the
##     lease's floor;
##   - asks to grow back to its preferred width (`requestGrow`) when every
##     token is out and a reader has been waiting for one for one
##     `ResizePollMillis`. What it regains that way is lent: the daemon may
##     narrow it back to the floor when other work waits. Once it has, the
##     bridge may ask again (still under the backoff below).
## A sub-lease cannot narrow itself (its width is its parent's), and against
## an older daemon nothing changes: the lease keeps its target until the
## daemon narrows it. "A reader waiting" (`demandSeen`) is observed on
## Linux (`ReaderWatch`, through `/proc`). macOS offers no way to see
## it, so there every token being out for the poll counts as a waiting
## reader. Neither guess is certain (ninja holds the FIFO open and sleeps in
## `ppoll` while it wants no token), so growth backs off everywhere
## (`GrowBackoff`): after a grow whose tokens were narrowed back unused, the
## next waits twice as long as the last, from one poll up to
## `MaxGrowBackoffMillis`, and the wait resets only once the command takes a
## token from a grow -- holds more than it held when the grow was asked. A
## granted grow's tokens are not narrowed back within a grace
## (`growGraceMillis`) that grows with that wait, from one poll up to the
## same cap: ninja takes a token only when one of its jobs ends. The reader
## check runs only while a grow could be asked, at most once per poll. It
## reads the wait channels of the processes known to hold the FIFO, and
## walks the command's tree for them only every `HolderRebuildMillis`
## (backing off to `MaxHolderRebuildMillis` while none does); a holder seen
## waiting between walks counts only once it is checked to be the same
## process, still holding the FIFO. When the tree cannot be read (no
## `children` files, a live process whose descriptors are hidden, or a
## holder thread asleep whose wait channel is absent or reads `0` at
## `UnknownWaitLooks` looks in a row spanning `UnknownWaitMillis` -- one
## such reading is the kernel's answer for a sleeper still on its run
## queue, not a hidden wait) the bridge stops narrowing and asks for its
## preferred width back. A zombie, or a process
## that has given up its memory map on its way out, holds nothing and does
## not count as hidden -- once every thread of it has; a process whose main
## thread alone has exited (`pthread_exit`) is read through its live
## threads (`holdsFile`), whether its leader's own descriptor directory
## could not be opened or, as root, opened empty. Where the bridge is the
## reaper of what its command orphans, the orphans are walked too; where it
## leads its own group (job control) and is not their reaper, a jobserver
## client that leaves the command's tree by a double fork is not seen, and
## under such a command the bridge may stay narrowed.
##
## A NESTED SUPERVISING CLIENT ASKS (`openGrowRequests`). While a grow
## request could change anything (`growRequestsUseful`: the bridge narrowed
## itself since it last asked to grow, and is below its preferred width), a
## FIFO named `jobserver_env.GrowRequestName` sits beside the token FIFO. A
## nested `runquota run` or `runquota acquire` that could not collect the
## width it wanted writes one byte into it and waits a little longer
## (`bridge_join.GrowAnswerMillis`); the bridge asks to grow at once on such
## a request, without the second look and the backoff guessed demand needs.
## The client starts within about one resize poll whatever it got, so it was
## gone before guessed demand was ever acted on, and after any idle gap a
## CI step's nested runs ran at width 1. RunQuota grows a lease toward the
## width it was last asked to grow to whenever CPU is free, and only the
## lease's own narrowing lowers that width, so at any other time the FIFO is
## withdrawn: a request would cost the client two polls and change nothing.
## Requests are read at every turn (`growRequestsThisTurn`), and dropped
## while the tokens are still on their way to the target in force.
##
## Narrowing gives back CPU only: the memory reserved at the grant stays
## charged. A narrowing takes the idle tokens out of the FIFO before it
## lowers the target, to what is then still served. A narrowing the daemon
## clamped (to what the lease's sub-leases hold) is not asked for again
## while the target stays where it was clamped.
## A daemon lost while narrowed gets the tokens the bridge withheld by its
## own narrowing written back, up to the grant; a target the daemon set is
## kept, also when it lowered the target after one of those narrowings
## (`noteDaemonTarget`). Elsewhere the bridge does not narrow, because a narrowed make it
## could not see waiting would stay at its minimum for the rest of its run.
##
## WHO DOES JOB CONTROL (`leadsItsGroup`). A bridge that leads its own
## process group -- a job-control shell made it a job, or a supervisor
## started it in a session or group of its own -- gives its command a group
## of its own and stands between the shell and the command the way a shell
## stands between its own parent and a job: when its group is in front of
## the session's controlling terminal it hands the terminal to the command's
## group; when that group stops by a signal the terminal sent it (^Z, or a
## read from the terminal in the background) the bridge takes the terminal
## back and stops itself with the same signal, so the shell sees a stopped
## job; when the bridge is continued (`fg`, `bg`) it hands the terminal back
## if it is in front, and continues the command's group. The lease stays
## held while the job is stopped: the job still exists. The job's two
## groups share the terminal as one group would: whichever of them touches
## it while the job is in front gets it (`followOwnGroup`, `followStop`),
## so the rest of a pipeline (`cmd | less`) reads the terminal as it would
## without the bridge. A `fg` of the running bridge (SIGCONT) hands the
## terminal on again. A bridge whose own group is orphaned does not stop
## for its command: it continues it, and on Linux first joins the
## command's group, so the command is refused the terminal (EIO) as it
## would be alone (`joinCommandGroup`). A bridge that does not lead its
## group -- inside a script, a make -- leaves its command in that group,
## the caller's, where ^Z, ^C, a background read and a group kill reach the
## command and the bridge together, exactly as without it.
##
## A KILLED BRIDGE. Supervisors (`timeout(1)`, IDE build runners, test
## harnesses) end work by killing the process group they started. When the
## command has a group of its own that kill does not reach it, so a guard
## process (`startGroupGuard`) ends the command's group when the bridge dies
## without having ended it itself.
##
## LEFTOVERS. What the command leaves running when it exits is ended
## (SIGTERM, then SIGKILL after two seconds): its whole group when it has
## one; otherwise, since that group is the caller's, by pid (`endDescendants`)
## -- on Linux every remaining descendant, the bridge being their reaper
## (`becomeSubreaper`); on macOS, which re-parents an orphan to launchd at
## once, what is still below the bridge and every process of the user that
## carries this bridge's FIFO path in the `RUNQUOTA_JOBSERVER_TREE` list of
## its environment (`markLeftovers`), so only a process executed without that variable
## escapes there.
##
## EXIT STATUS: as `runquota run` -- the command's status, 128 + N for a
## command killed by signal N, 2 for bad arguments, 1 when no lease could be
## had, 127 when the command could not be started. A command that died by
## SIGINT, SIGTERM, SIGHUP or SIGQUIT is mirrored by the bridge dying by the
## same signal once the lease is released -- for a group leader whose
## command held the terminal, an interrupt the terminal sent by sending it
## to the bridge's own process group, where the terminal would have sent it
## -- so a calling shell script stops as it would have for the command
## itself (http://www.cons.org/cracauer/sigint.html). With no daemon
## answering the command runs unchanged, with no jobserver.
##
## A QUEUED REQUEST. Once the lease request has queued for
## `QueueNoticeMillis` when standard error is a terminal (a console on
## Windows), or for `QueueNoticeOffTerminalMillis` when it is not, the bridge
## says on one line that the command is waiting for a lease and why (the
## daemon's diagnostic for the queued lease), on one more line each time that
## reason changes, and on another when it is granted. A person would
## otherwise see a command that hangs, and a script's log would not say why
## it waited. Nothing is printed when the grant comes sooner.
import std/[monotimes, options, os, strutils, times]
when defined(linux):
  import std/tables
when defined(posix):
  import std/posix
when defined(windows):
  import std/winlean

  proc getConsoleMode(hConsoleHandle: Handle; lpMode: ptr uint32): WINBOOL {.
    stdcall, dynlib: "kernel32", importc: "GetConsoleMode".}

  proc stderrIsConsole(): bool =
    ## Whether standard error is a console: the Windows form of
    ## `isatty(STDERR_FILENO)`. `GetConsoleMode` succeeds only on a console
    ## handle, whereas the C runtime's `_isatty` also answers yes for any
    ## character device (`NUL` among them).
    ## https://learn.microsoft.com/en-us/windows/console/getconsolemode
    var mode: uint32
    getConsoleMode(getStdHandle(STD_ERROR_HANDLE), addr mode) != 0

import runquota_client
import runquota_core
import runquota_core/byte_sizes
import runquota_exec
import runquota_process
when defined(macosx):
  import runquota_host_macos
import runquota_protocol
import runquota_cli_support/run_command
import runquota_cli_support/jobserver_env

export jobserver_env

const
  JobserverTreeEnvVar* = "RUNQUOTA_JOBSERVER_TREE"
    ## Exported to the command: the FIFO paths of every bridge the command
    ## runs under, outermost first, ':'-separated. A nested bridge appends
    ## its own path rather than replacing the list (as it replaces
    ## `JobserverFifoEnvVar`), so every process of a bridge's tree, a nested
    ## bridge's tree included, carries that bridge's path: on macOS it is
    ## how the bridge recognises what its command left once launchd has
    ## adopted it (`markLeftovers`).
  JobserverSemaphoreEnvVar* = "RUNQUOTA_JOBSERVER_SEMAPHORE"
    ## The Windows sibling of `JobserverFifoEnvVar`: the bridge's semaphore
    ## name. A nested `runquota jobserver` that finds it, and finds `MAKEFLAGS`
    ## still naming it, joins this jobserver instead of taking its own lease.
  GuardFailureTestVar = "RUNQUOTA_TEST_FAIL_GROUP_GUARD"
    ## Test-only: "1" makes the bridge skip its guard process, the state a
    ## failed fork of it leaves (no test can fail that one fork alone). Said
    ## on stderr when applied.
  NoMemoryPerSlotTestVar = "RUNQUOTA_TEST_NO_MEMORY_PER_SLOT"
    ## Test-only: "1" makes the bridge treat the daemon as one between
    ## `NegotiatedWidthsMinor` and `MemoryPerSlotMinor`: the range goes out
    ## with the preferred width's total, as such a daemon is sent it, so the
    ## ladder that follows its refusal can be tested against the current
    ## daemon (no test can start a daemon of an older minor). Said on stderr
    ## when applied.
  MarkRunningDelayTestVar = "RUNQUOTA_TEST_MARK_RUNNING_DELAY_MS"
    ## Test-only: milliseconds the bridge waits, once the command runs and
    ## holds the terminal, before telling the daemon it runs -- the window in
    ## which a test can lose the daemon at exactly that point. Clamped to
    ## `MaxMarkRunningDelayMillis`; said on stderr when applied.
  MaxMarkRunningDelayMillis = 10_000
  GuessDemandTestVar = "RUNQUOTA_TEST_GUESS_DEMAND"
    ## Test-only: "1" makes a Linux bridge guess demand as a macOS bridge
    ## does (every token out for a poll), so the macOS rule can be driven
    ## where it can be tested. Said on stderr when applied.
  AssumeDaemonMinorTestVar = "RUNQUOTA_TEST_ASSUME_DAEMON_MINOR"
    ## Test-only: a protocol minor the bridge takes the daemon to be at when
    ## it decides whether it may narrow itself, applied only when lower than
    ## the daemon's own -- so a test can show that against a daemon older
    ## than client-initiated narrowing nothing changes. Said on stderr when
    ## applied.
  DefaultMemoryPerSlot* = 512'u64 * 1024'u64 * 1024'u64
    ## What a host lease reserves per granted slot when `--mem` is not
    ## given. A nominal figure: the bridge cannot know the tool's footprint,
    ## and the daemon's learned estimate under the stats key raises it once
    ## the key has history.
    ## Sent per slot (`withMemoryPerSlot`) to a daemon that reads it so, which
    ## then fits the range against memory as it does against CPU.
  TokenByte = '+'
    ## GNU make writes `+`; clients hand back whatever byte they read, so
    ## the value only matters for being one byte.
  LeftoverGraceMillis = 2000
  ResizePollMillis* = 100
    ## How often a resizable bridge reports its width and fetches the target.
    ## RQSP is request and response, so this bounds how long a target set in
    ## an admission pass waits before the jobserver follows it. One small
    ## exchange per tenth of a second is far inside the measurement budget.
  OwedPollMillis = 5
    ## How long one wait on the FIFO lasts while a narrowing is owed, between
    ## checks on the command.
  QueueNoticeMillis* = 1000
    ## How long a request queues before a bridge on a terminal says it is
    ## waiting. Shorter waits are a normal admission and say nothing.
  QueueNoticeOffTerminalMillis* = 5000
    ## The same when standard error is not a terminal (a script, a CI job,
    ## a non-interactive ssh session): longer, so short waits stay out of
    ## logs, but a long wait is never silent.
  StopFreshnessMillis = 1000
    ## How recent the guard's report of a stop signal must be, when the
    ## command is seen stopped, for the stop to count as the terminal's.
    ## A stop by the default action follows its signal at once.
  InterruptFreshnessMillis = 5000
    ## The same for an interrupt, counted back from when the command is
    ## seen dead: a command may clean up for a while before it dies by the
    ## interrupt it received (make waiting for its recipes).
  WitnessWaitMillis = 2000
    ## How long the bridge waits at most for the guard's report of an
    ## interrupt to the command's whole group once the command died by it,
    ## or of a stop once the command stopped. The wait ends as soon as the
    ## report is in, so only a signal sent to the command alone waits it
    ## out; a loaded host can delay the guard's report well past 100 ms.
  SupervisePollMillis = 10
    ## How often a bridge whose lease does not resize checks its command for
    ## an exit or a stop.
    ## How long what is left of the command's process group gets between
    ## SIGTERM and SIGKILL once the command itself has exited.

type
  JobserverOptions* = object
    minWidth*: int
    preferredWidth*: int ## 0 until resolved
    memoryBytes*: uint64 ## 0 = the default for the lease kind
    memoryGiven*: bool
    expectedMemoryBytes*: uint64
      ## `--expect-mem SIZE`: the expected peak to send on a host lease, or
      ## 0 for none.
    statsKey*: string
    project*: string
    entryPoint*: string
      ## Sizing declarations for the session (`--project`,
      ## `--entry-point`); empty leaves `RUNQUOTA_PROJECT` /
      ## `RUNQUOTA_ENTRY_POINT` to the client library.
    verbose*: bool
    command*: seq[string]

# ---------------------------------------------------------------------------
# Pure helpers (unit-tested in tests/unit/t_jobserver_bridge.nim)
# ---------------------------------------------------------------------------

proc tokensForSlots*(slots: int): int =
  ## The tokens an N-slot grant serves: N - 1, since the command holds the
  ## Nth implicitly. Never negative.
  max(0, slots - 1)

proc isJobserverWord(word: string): bool =
  ## The `MAKEFLAGS` words that describe a jobserver or a job count. The
  ## bridge drops them all before adding its own: a stale count or an
  ## outer make's jobserver must not survive beside the bridge's.
  word.startsWith("-j") or word.startsWith("--jobs") or
    word.startsWith("--jobserver-auth=") or
    word.startsWith("--jobserver-fds=")

proc bridgeMakeflags*(inherited: string; slots: int; fifoPath: string):
    string =
  ## The `MAKEFLAGS` (and `CARGO_MAKEFLAGS`) the command receives: the
  ## inherited words that are not about jobs, then ` -jN
  ## --jobserver-auth=fifo:PATH`, which is how GNU make 4.4 itself spells a
  ## FIFO jobserver to its children. The leading space matters to make: a
  ## first word without a dash is read as single-letter flags.
  var kept: seq[string] = @[]
  for word in inherited.splitWhitespace():
    if not isJobserverWord(word):
      kept.add word
  result = (if kept.len > 0: " " & kept.join(" ") else: "")
  result.add " -j" & $max(1, slots) & " --jobserver-auth=fifo:" & fifoPath

proc bridgeMakeflagsWindows*(inherited: string; slots: int; semName: string):
    string =
  ## The Windows sibling of `bridgeMakeflags`: the inherited words that are not
  ## about jobs, then ` -j --jobserver-fds=NAME --jobserver-auth=NAME`. This is
  ## exactly what cargo's `jobserver` crate emits on Windows
  ## (`mflags_env`): a BARE `-j` with no number, both flag spellings, and the
  ## BARE semaphore name with no `fifo:`/`sem:` prefix.
  ##
  ## The `-j` carries NO number on purpose. On Windows cargo treats a numeric
  ## `-jN` as an additional hard cap, so a `-jN` equal to the grant would make
  ## the jobserver redundant and mask the token count; a bare `-j` leaves the
  ## semaphore the sole authority over parallelism, as the protocol intends and
  ## as `slots` is otherwise unused here (it stays in the signature to mirror
  ## the POSIX `bridgeMakeflags`). GNU make 4.4 reads the same spelling.
  discard slots
  var kept: seq[string] = @[]
  for word in inherited.splitWhitespace():
    if not isJobserverWord(word):
      kept.add word
  result = (if kept.len > 0: " " & kept.join(" ") else: "")
  result.add " -j --jobserver-fds=" & semName & " --jobserver-auth=" & semName

proc semaphoreNamedByMakeflags*(makeflags: string): string =
  ## The semaphore a `MAKEFLAGS` names (its last `--jobserver-auth=` word), or
  ## "". The bare name after `=`, with no `fifo:` prefix to strip -- a value
  ## that still carries the POSIX `fifo:` form is not a Windows semaphore name
  ## and is rejected, so an inherited POSIX `MAKEFLAGS` cannot be mistaken for
  ## one of ours.
  for word in makeflags.splitWhitespace():
    const prefix = "--jobserver-auth="
    if word.startsWith(prefix):
      let value = word[prefix.len .. ^1]
      result = if value.startsWith("fifo:"): "" else: value

proc joinsInheritedBridgeWindows*(makeflags, bridgeSemaphore: string): bool =
  ## The Windows sibling of `joinsInheritedBridge`: the bridge's marker names
  ## a semaphore and the `MAKEFLAGS` the tools below it pass on still names the
  ## same one. A marker alone is not enough -- a tool in between may have
  ## started its own jobserver, and then that one owns this process's implicit
  ## token.
  bridgeSemaphore.len > 0 and
    semaphoreNamedByMakeflags(makeflags) == bridgeSemaphore

proc isWidthFlagProgram*(program: string): bool =
  ## The jobserver clients whose explicit width flag OVERRIDES an inherited
  ## jobserver. Measured 2026-11-14 against a 3-token FIFO: `make -j`,
  ## `make -j8` and `ninja -j8` each ran 8 jobs; without the flag, 4.
  let name = extractFilename(program)
  name in ["make", "gmake", "ninja"]

proc stripWidthFlags*(command: seq[string]; removed: var seq[string]):
    seq[string] =
  ## `command` without `-j`, `-jN`, `-j N`, `--jobs`, `--jobs=N` and
  ## `--jobs N` when its program is make or ninja; unchanged otherwise.
  ## Only those spellings: a flag cluster such as `-kj8` is left alone, and
  ## nothing after a `--` is touched.
  if command.len == 0 or not isWidthFlagProgram(command[0]):
    return command
  proc allDigits(text: string): bool =
    text.len > 0 and text.allCharsInSet({'0' .. '9'})
  result = @[command[0]]
  var i = 1
  while i < command.len:
    let arg = command[i]
    if arg == "--":
      result.add command[i .. ^1]
      break
    if arg == "-j" or arg == "--jobs":
      removed.add arg
      if i + 1 < command.len and allDigits(command[i + 1]):
        removed.add command[i + 1]
        inc i
    elif (arg.startsWith("-j") and allDigits(arg[2 .. ^1])) or
        (arg.startsWith("--jobs=") and allDigits(arg[7 .. ^1])):
      removed.add arg
    else:
      result.add arg
    inc i

proc parseJobserverArgs*(args: seq[string]; options: var JobserverOptions;
                         error: var string): bool =
  options = JobserverOptions(minWidth: 1)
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
      i += 2
    of "--mem":
      let given = if i + 1 < args.len: args[i + 1] else: ""
      if not parseByteSize(given, options.memoryBytes):
        error = byteSizeRefusal("--mem", given)
        return false
      options.memoryGiven = true
      i += 2
    of "--expect-mem":
      # The size parser every RunQuota command line shares, as `run`'s.
      var size = 0'u64
      let given = if i + 1 < args.len: args[i + 1] else: ""
      if not parseByteSize(given, size):
        error = byteSizeRefusal("--expect-mem", given)
        return false
      options.expectedMemoryBytes = size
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
    of "--verbose", "-v":
      options.verbose = true
      inc i
    of "--":
      options.command = args[i + 1 .. ^1]
      i = args.len
    else:
      error = "unknown jobserver argument: " & arg
      return false
  if options.command.len == 0:
    error = "missing command; usage: runquota jobserver [--width MIN[:PREF]] " &
      "[--mem SIZE] [--expect-mem SIZE] [--stats-key KEY] -- COMMAND [ARG...]"
    return false
  true

# ---------------------------------------------------------------------------
# The FIFO
# ---------------------------------------------------------------------------

type
  JobserverFifo* = object
    dir*: string
    path*: string
    fd*: cint
      ## Read-write: tokens are written and withheld through it, and it
      ## keeps the FIFO open between the command's readers.
    countFd*: cint
      ## Read-only, never read from: what `idleTokens` counts through.
      ## XNU answers FIONREAD on a read-write FIFO descriptor with the
      ## write side's count, always 0 (`idleTokens`).
    served*: int
    growOpen*: bool
      ## Whether the grow-request FIFO (`openGrowRequests`) is in place.
    growFd: cint ## its read end, while `growOpen`

when defined(posix):
  proc mkdtemp(pattern: cstring): cstring {.importc, header: "<stdlib.h>".}

  proc openJobserverFifo*(tokens: int): JobserverFifo =
    ## A fresh FIFO holding `tokens` bytes, in a fresh 0700 directory under
    ## the temporary directory, opened read-write and close-on-exec by this
    ## process. The command opens it by path; this descriptor is what keeps
    ## the tokens alive between their readers. A second, read-only
    ## descriptor (`countFd`) is opened only to count the idle tokens.
    var pattern = getTempDir() / "runquota-js.XXXXXX"
    let made = mkdtemp(pattern.cstring)
    if made.isNil:
      raise newException(OSError, "cannot create a directory for the " &
        "jobserver: " & $strerror(errno))
    result.dir = $made
    result.path = result.dir / "fifo"
    result.fd = -1
    result.countFd = -1
    if mkfifo(result.path.cstring, Mode(0o600)) != 0:
      let reason = $strerror(errno)
      discard rmdir(result.dir.cstring)
      raise newException(OSError, "cannot create the jobserver FIFO: " &
        reason)
    result.fd = posix.open(result.path.cstring,
      O_RDWR or O_NONBLOCK or O_CLOEXEC)
    if result.fd < 0:
      let reason = $strerror(errno)
      discard unlink(result.path.cstring)
      discard rmdir(result.dir.cstring)
      raise newException(OSError, "cannot open the jobserver FIFO: " & reason)
    # A non-blocking read-only open of a FIFO returns at once on Linux and
    # on macOS, writer or not (POSIX open(2), O_NONBLOCK). It never waits
    # for a writer.
    result.countFd = posix.open(result.path.cstring,
      O_RDONLY or O_NONBLOCK or O_CLOEXEC)
    if result.countFd < 0:
      let reason = $strerror(errno)
      discard posix.close(result.fd)
      discard unlink(result.path.cstring)
      discard rmdir(result.dir.cstring)
      raise newException(OSError, "cannot open the jobserver FIFO for " &
        "counting: " & reason)
    if tokens > 0:
      let bytes = repeat(TokenByte, tokens)
      # A FIFO's buffer is at least PIPE_BUF (4 KiB) and a grant is far
      # narrower than that, so one write puts every token in at once.
      if posix.write(result.fd, bytes.cstring, bytes.len) != bytes.len:
        let reason = $strerror(errno)
        discard posix.close(result.countFd)
        discard posix.close(result.fd)
        discard unlink(result.path.cstring)
        discard rmdir(result.dir.cstring)
        raise newException(OSError, "cannot fill the jobserver FIFO: " &
          reason)
    result.served = tokens

  proc drainTokens*(fifo: JobserverFifo): int =
    ## How many tokens are back in the FIFO. Read once the command's tree
    ## is gone: every token a process still held went with it.
    var buffer: array[256, char]
    while true:
      let got = posix.read(fifo.fd, addr buffer[0], buffer.len)
      if got <= 0: break
      result += got

  proc openGrowRequests*(fifo: var JobserverFifo): bool =
    ## Puts the grow-request FIFO (`jobserver_env.growRequestPath`) beside
    ## the token FIFO, opened read-write (so a client's write never fails
    ## for want of a reader) and non-blocking. A nested supervising client
    ## that finds it writes one byte there when it could not collect the
    ## tokens it wanted, and the bridge asks to grow at once
    ## (`takeGrowRequests`). False when it cannot be made: clients then
    ## start with what they got, as at a bridge that never narrowed.
    if fifo.growOpen:
      return true
    if fifo.path.len == 0:
      return false
    let path = growRequestPath(fifo.path)
    if mkfifo(path.cstring, Mode(0o600)) != 0 and errno != EEXIST:
      return false
    let fd = posix.open(path.cstring, O_RDWR or O_NONBLOCK or O_CLOEXEC)
    if fd < 0:
      discard unlink(path.cstring)
      return false
    var info: Stat
    if fstat(fd, info) != 0 or not S_ISFIFO(info.st_mode):
      discard posix.close(fd)
      return false
    fifo.growFd = fd
    fifo.growOpen = true
    true

  proc closeGrowRequests*(fifo: var JobserverFifo) =
    ## Removes the grow-request FIFO: unlinked first, so a client that
    ## looks for it from now on finds none and starts with what it got.
    ## A request written just before is dropped with it, which costs that
    ## client only its short wait. Idempotent.
    if not fifo.growOpen:
      return
    if fifo.path.len > 0:
      discard unlink(growRequestPath(fifo.path).cstring)
    discard posix.close(fifo.growFd)
    fifo.growOpen = false

  proc takeGrowRequests*(fifo: var JobserverFifo): int =
    ## How many requests to grow nested clients have written since the last
    ## call, read out so each is answered once. 0 while there is no
    ## grow-request FIFO.
    if not fifo.growOpen:
      return 0
    var buffer: array[64, char]
    while true:
      let got = posix.read(fifo.growFd, addr buffer[0], buffer.len)
      if got <= 0: break
      result += got

  proc closeJobserverFifo*(fifo: var JobserverFifo) =
    ## Removes the FIFO and its directory. A process that still has the
    ## FIFO open keeps its descriptor, but no new one can find it.
    fifo.closeGrowRequests()
    if fifo.countFd >= 0:
      discard posix.close(fifo.countFd)
      fifo.countFd = -1
    if fifo.fd >= 0:
      discard posix.close(fifo.fd)
      fifo.fd = -1
    # Idempotent: the names are forgotten once removed, so a second call
    # (the deferred one) cannot remove a path someone has made since.
    if fifo.path.len > 0:
      discard unlink(fifo.path.cstring)
      fifo.path = ""
    if fifo.dir.len > 0:
      discard rmdir(fifo.dir.cstring)
      fifo.dir = ""

  proc issueTokens*(fifo: var JobserverFifo; count: int): int =
    ## Puts `count` more tokens into circulation (widening): written at once,
    ## as the target asks. Answers how many went in.
    if count <= 0:
      return 0
    let bytes = repeat(TokenByte, count)
    let wrote = posix.write(fifo.fd, bytes.cstring, bytes.len)
    if wrote > 0:
      fifo.served += wrote
      result = wrote

  proc withholdTokens*(fifo: var JobserverFifo; count: int;
                       waitMillis = 0): int =
    ## Takes up to `count` tokens out of circulation (narrowing), from those
    ## the command has RETURNED to the FIFO: a token a running process holds
    ## is not in the FIFO and cannot be taken. With `waitMillis` > 0 the
    ## bridge first waits that long for one to come back, so it reads a
    ## returned token as promptly as the tool itself would. Answers how many
    ## it took.
    if count <= 0:
      return 0
    if waitMillis > 0:
      var pfd = TPollfd(fd: fifo.fd, events: POLLIN)
      if posix.poll(addr pfd, 1, cint(waitMillis)) <= 0:
        return 0
    var buffer: array[256, char]
    let got = posix.read(fifo.fd, addr buffer[0], min(count, buffer.len))
    if got > 0:
      fifo.served -= got
      result = got

  var FIONREAD {.importc, header: "<sys/ioctl.h>".}: culong
  proc ioctlCount(fd: cint; request: culong; count: ptr cint): cint {.
    importc: "ioctl", header: "<sys/ioctl.h>".}

  proc idleTokens*(fifo: JobserverFifo): int =
    ## How many tokens sit in the FIFO unused right now, without taking any:
    ## the bytes waiting to be read (`FIONREAD`), asked of the READ-ONLY
    ## `countFd`. Linux answers any FIFO descriptor. XNU answers one opened
    ## read-write twice, first with the read side's count and then,
    ## overwriting it, with the write side's, which is always 0
    ## (`fifo_ioctl`:
    ## https://github.com/apple-oss-distributions/xnu/blob/main/bsd/miscfs/fifofs/fifo_vnops.c).
    ## `fstat`'s `st_size` is no substitute: both kernels report 0 for a
    ## FIFO. 0 when the count cannot be had, which reads as "all in use":
    ## it never narrows, and a grow request still needs a reader seen
    ## waiting.
    var count: cint = 0
    if fifo.countFd < 0 or
        ioctlCount(fifo.countFd, FIONREAD, addr count) != 0:
      return 0
    max(0, int(count))

  proc settleTokens*(fifo: var JobserverFifo; target: int) =
    ## Brings the tokens in circulation to `target` slots (the implicit one
    ## and `target - 1` served) as far as can be done now: the missing ones
    ## written at once, the ones owed taken from those back in the FIFO
    ## without waiting. Run after every resize request, answered or failed,
    ## so a clamp or a refusal puts back what was taken out for it.
    let owed = fifo.served + 1 - target
    if owed > 0:
      discard fifo.withholdTokens(owed)
    elif owed < 0:
      discard fifo.issueTokens(-owed)

  type NarrowOutcome* = object
    withheld*: int ## idle tokens taken out of the FIFO for the narrowing
    asked*: int    ## the target asked for; 0 when nothing was asked
    inForce*: int  ## the target in force after the answer

  proc narrowIdleOut*(fifo: var JobserverFifo; target, slots: int;
                      ask: proc (asked: int): int): NarrowOutcome =
    ## A narrowing from `target` to `slots`, IN THIS ORDER: the idle tokens
    ## are read out of the FIFO first, and only then is the narrowing asked
    ## (`ask`, the daemon's `LeaseNarrow`, answering the target in force)
    ## for what is still served. `slots` was worked out from an idle count
    ## read a moment ago; a reader that took one of those tokens since would
    ## otherwise leave the target below what the command holds, a token
    ## owed, and no grow can be asked while one is. Nothing read out,
    ## nothing asked: `inForce` is then `target`. `ask` may raise; the
    ## tokens read out stay withheld, and the caller's `settleTokens` to the
    ## target in force puts them back.
    result.withheld = fifo.withholdTokens(target - slots)
    result.inForce = target
    if result.withheld <= 0:
      result.withheld = 0
      return
    result.asked = fifo.served + 1
    result.inForce = ask(result.asked)

  proc growRequestsThisTurn*(fifo: var JobserverFifo; settled: bool): bool =
    ## Whether a nested client asked to grow since the last turn. Read at
    ## EVERY turn of the bridge's loop, so requests never pile up; those
    ## read while the tokens are not yet `settled` at the target in force
    ## (a token owed, or one to issue) are dropped rather than kept as
    ## stale demand for a later turn, where they would skip the backoff.
    fifo.takeGrowRequests() > 0 and settled

# ---------------------------------------------------------------------------
# The semaphore (Windows)
# ---------------------------------------------------------------------------

const JobserverSemaphoreCeiling* = 1024
  ## The fixed maximum count a bridge semaphore is created with. A semaphore
  ## cannot be released past the maximum set at creation, and the jobserver
  ## has to WIDEN past its initial grant when a resizable lease is negotiated
  ## upward, so the ceiling must sit above any width a single lease could ever
  ## reach on this host. A single lease is at most the host's CPU budget, and
  ## 1024 is far above any core count a single machine grants one lease today;
  ## the cost of the headroom is nil (a semaphore reserves nothing per unit of
  ## unused count), so it is set generously rather than tuned.

when defined(windows):
  type
    JobserverSemaphore* = object
      name*: string
      handle*: Handle
      served*: int

  proc createSemaphoreA(lpAttributes: pointer; lInitialCount, lMaximumCount: int32;
                        lpName: cstring): Handle {.
    stdcall, dynlib: "kernel32", importc: "CreateSemaphoreA".}

  proc openSemaphoreA(dwDesiredAccess: uint32; bInheritHandle: WINBOOL;
                      lpName: cstring): Handle {.
    stdcall, dynlib: "kernel32", importc: "OpenSemaphoreA".}

  proc releaseSemaphore(hSemaphore: Handle; lReleaseCount: int32;
                        lpPreviousCount: ptr int32): WINBOOL {.
    stdcall, dynlib: "kernel32", importc: "ReleaseSemaphore".}

  const WaitObject0 = 0'i32
    ## `WAIT_OBJECT_0`: `waitForSingleObject` acquired the token.

  var semaphoreCounter {.global.}: int

  proc uniqueSemaphoreName(): string =
    ## A name no concurrent bridge can collide with: this process's id, a
    ## per-process counter, and the low bits of the monotonic clock. Not the
    ## `jobserver` crate's literal scheme -- only the wire FORM has to match
    ## (a bare name created with `CreateSemaphoreA`), not the name itself.
    inc semaphoreCounter
    "runquota-jobserver-" & $getCurrentProcessId() & "-" & $semaphoreCounter &
      "-" & $(getMonoTime().ticks and 0x7fffffff)

  proc openJobserverSemaphore*(tokens: int): JobserverSemaphore =
    ## A fresh named semaphore holding `tokens` available units, created with
    ## the fixed ceiling so a later widening has room, and kept open by this
    ## process (the handle keeps the semaphore alive between its clients'
    ## waits). The command opens it by name through `--jobserver-auth=`.
    result.name = uniqueSemaphoreName()
    result.handle = 0
    let initial = max(0, tokens)
    result.handle = createSemaphoreA(nil, int32(initial),
      int32(JobserverSemaphoreCeiling), result.name.cstring)
    if result.handle == 0:
      raise newException(OSError, "cannot create the jobserver semaphore: " &
        $osLastError().int)
    result.served = initial

  proc drainTokens*(sem: JobserverSemaphore): int =
    ## How many tokens are back in the semaphore. Read once the command's tree
    ## is gone: every token a process still held went with it, unreturned, so
    ## this counts only the ones handed back. Acquired without waiting and not
    ## released again -- the handle is about to close.
    while waitForSingleObject(sem.handle, 0) == WaitObject0:
      inc result

  proc closeJobserverSemaphore*(sem: var JobserverSemaphore) =
    ## Drops this process's handle. The kernel destroys the semaphore once the
    ## last handle (this one and any the command tree still holds) is gone, so
    ## no new client can open it by name afterwards. Idempotent.
    if sem.handle != 0:
      discard closeHandle(sem.handle)
      sem.handle = 0

  proc issueTokens*(sem: var JobserverSemaphore; count: int): int =
    ## Puts `count` more tokens into circulation (widening): one
    ## `ReleaseSemaphore` of `count`, which the fixed ceiling leaves room for.
    ## Answers how many went in.
    if count <= 0:
      return 0
    if releaseSemaphore(sem.handle, int32(count), nil) != 0:
      sem.served += count
      result = count

  proc withholdTokens*(sem: var JobserverSemaphore; count: int;
                       waitMillis = 0): int =
    ## Takes up to `count` tokens out of circulation (narrowing), from those
    ## the command has RETURNED: each is acquired with a non-blocking wait and
    ## simply kept, so a token a running process holds is not in the semaphore
    ## and cannot be taken. With `waitMillis` > 0 the bridge first waits that
    ## long for one to come back, reading a returned token as promptly as the
    ## tool itself would. No process is signalled. Answers how many it took.
    if count <= 0:
      return 0
    var taken = 0
    if waitMillis > 0 and
        waitForSingleObject(sem.handle, int32(waitMillis)) == WaitObject0:
      inc taken
    while taken < count and waitForSingleObject(sem.handle, 0) == WaitObject0:
      inc taken
    sem.served -= taken
    result = taken

proc treeItem*(path: string): string =
  ## A FIFO path as an item of `JobserverTreeEnvVar`: '%' written `%25` and
  ## ':' written `%3A`, so a ':' in the temporary directory cannot split
  ## the path into two items of the ':'-separated list. Each bridge looks
  ## for its own path encoded the same way, so items are only ever
  ## compared whole and never decoded.
  for c in path:
    case c
    of '%': result.add "%25"
    of ':': result.add "%3A"
    else: result.add c

proc treeWith*(inherited, path: string): string =
  ## `JobserverTreeEnvVar` for a bridge's command: the inherited list with
  ## the bridge's own FIFO path appended (`treeItem`).
  if inherited.len > 0: inherited & ":" & treeItem(path) else: treeItem(path)

proc slotsForTarget*(targetMilli: uint32): int =
  ## The whole slots a target asks for: never more than it allows (a token
  ## too many would run a job nothing reserved), never fewer than one (the
  ## command's own implicit token is not the bridge's to take).
  max(1, int(targetMilli div 1000'u32))

proc idleEnoughToNarrow*(tokens, idle: int): bool =
  ## Whether enough of a bridge's `tokens` (those it serves, the implicit one
  ## not counted) sit unused in its FIFO (`idle`) for it to give width back:
  ## at least half of them, and at least one.
  idle > 0 and idle * 2 >= tokens

proc narrowedSlots*(minSlots, tokens, idle: int): int =
  ## The width a bridge narrows itself to: its minimum plus the tokens its
  ## command holds (served but not in the FIFO). The command's implicit token
  ## is part of the minimum, which is never below one.
  max(1, minSlots) + max(0, tokens - idle)

# ---------------------------------------------------------------------------
# Signals, the terminal, and what the command leaves behind
# ---------------------------------------------------------------------------

when defined(posix):
  var forwardTarget: cint = 0
    ## Where a forwarded signal goes: minus the command's process group when
    ## the command has a group of its own, the command's pid when it shares
    ## the bridge's group, 0 when there is no command. Plain integer because
    ## a signal handler may touch nothing else.
  var forwardKeyboard: bool = true
    ## Whether SIGINT and SIGQUIT are forwarded too. Not when the command
    ## shares the bridge's group: the terminal sent them to both, and tools
    ## read a second interrupt as "abort now".
  var receivedSignals: cint = 0
    ## A bit (1 shl N) for each signal N the bridge itself received and
    ## forwarded. Written by the handler only.
  type Disposition = proc (s: cint) {.noconv.}
  var inheritedDispositions: array[4, Disposition]
    ## What the forwarded signals were set to when the bridge started.
  let forwardedSignals = [SIGTERM, SIGHUP, SIGINT, SIGQUIT]

  var forwardsInFlight: int32 = 0
    ## Handlers between reading `forwardTarget` and finishing their `kill`.

  proc forwardSignal(signal: cint) {.noconv.} =
    ## A signal sent to the bridge alone would otherwise not reach the
    ## command, and the bridge would release the lease with the command
    ## still running. Recorded either way, for `mirroredDeath`.
    receivedSignals = receivedSignals or (cint(1) shl signal)
    discard atomicAddFetch(addr forwardsInFlight, 1, ATOMIC_SEQ_CST)
    let target = atomicLoadN(addr forwardTarget, ATOMIC_SEQ_CST)
    if target != 0 and
        (forwardKeyboard or (signal != SIGINT and signal != SIGQUIT)):
      discard kill(Pid(target), signal)
    discard atomicSubFetch(addr forwardsInFlight, 1, ATOMIC_SEQ_CST)

  proc endJobForwarding() {.nimcall, gcsafe, raises: [].} =
    ## The command's `beforeReap`: FORWARDING ENDS BEFORE ITS ROOT IS REAPED,
    ## while the root's pid, and so its group's number, is still taken
    ## (`runquota_process/stop_forwarding`). A signal after this is still
    ## recorded for `mirroredDeath` but sent nowhere: what is left in the
    ## group is ended by the bridge itself (`endLeftovers`,
    ## `endDescendants`). Returns once no handler is still sending.
    atomicStoreN(addr forwardTarget, 0, ATOMIC_SEQ_CST)
    while atomicLoadN(addr forwardsInFlight, ATOMIC_SEQ_CST) != 0:
      cpuRelax()

  proc swapDisposition(sig: cint; handler: proc (s: cint) {.noconv.}): proc (
      s: cint) {.noconv.} {.
    importc: "signal", header: "<signal.h>".}
    ## C `signal`, for the previous disposition `std/posix` does not return.

  proc isIgnored(handler: Disposition): bool =
    cast[pointer](handler) == cast[pointer](SIG_IGN)

  template unstoppableWrites*(body: untyped) =
    ## Runs `body`, the bridge's own writes to standard error, with SIGTTOU
    ## BLOCKED, and drops any error they raise. With the terminal's TOSTOP
    ## set, a write from a group not in front of it stops the writer with
    ## SIGTTOU; a bridge that catches SIGTTOU (`installJobSignals`) would
    ## have the kernel restart the refused write after each one, for ever.
    ## A blocked SIGTTOU makes the kernel allow the write instead (POSIX,
    ## "General Terminal Interface" 11.1.4, "Terminal Access Control",
    ## https://pubs.opengroup.org/onlinepubs/9799919799/basedefs/V1_chap11.html),
    ## and one the job's other members cause meanwhile stays pending for the
    ## bridge's handler. A failed write (a closed or broken standard error)
    ## must never end the command the bridge supervises.
    block:
      var blocked, previous: Sigset
      discard sigemptyset(blocked)
      discard sigaddset(blocked, SIGTTOU)
      discard pthread_sigmask(SIG_BLOCK, blocked, previous)
      try:
        body
      except IOError, OSError:
        discard
      finally:
        var unused: Sigset
        discard pthread_sigmask(SIG_SETMASK, previous, unused)

  proc say(line: string) =
    ## One line of the bridge's own to standard error, written whatever the
    ## terminal and standard error are (`unstoppableWrites`).
    unstoppableWrites:
      stderr.writeLine(line)
      stderr.flushFile()

  proc installForwarding(target: cint; keyboard: bool) =
    ## Forwards each of the signals to `target` (`forwardTarget`), except
    ## one the bridge inherited IGNORED: a command started in the background
    ## by a shell without job control has SIGINT and SIGQUIT ignored,
    ## inherits that through the exec (`launchProcess` keeps it so), and
    ## must not be interrupted through the bridge either. Whether SIGINT was
    ## inherited ignored is asked of `inheritedIgnored`, recorded before the
    ## Nim runtime replaced it with its own handler; what `signal` returns
    ## for SIGINT here is that handler.
    # The keyboard flag first: a signal between the two writes must not find
    # the new target with the old flag. Atomic stores, as the handler and
    # `endJobForwarding` read it.
    forwardKeyboard = keyboard
    atomicStoreN(addr forwardTarget, target, ATOMIC_SEQ_CST)
    for i, sig in forwardedSignals:
      inheritedDispositions[i] = swapDisposition(sig, forwardSignal)
      if inheritedDispositions[i].isIgnored or inheritedIgnored(sig):
        inheritedDispositions[i] = SIG_IGN
        discard swapDisposition(sig, SIG_IGN)

  # ----- The job's own signals (a bridge that leads its group) -----

  var ownGroupSignals: cint = 0
    ## A bit (1 shl N) for each of SIGTSTP, SIGTTIN and SIGTTOU the bridge
    ## received while its command ran: the terminal sent it to the bridge's
    ## own group (a member of the job other than the command touched the
    ## terminal, or ^Z reached the job while the bridge's group was in
    ## front). Written by the handler only; taken with an atomic exchange.
  var continuedFlag: cint = 0
    ## Set when the bridge is continued (SIGCONT): the shell's `fg` or `bg`.
  let jobSignals = [SIGTSTP, SIGTTIN, SIGTTOU, SIGCONT]
  var jobDispositions: array[4, Disposition]
  var jobSignalsInstalled = false

  proc noteJobSignal(signal: cint) {.noconv.} =
    if signal == SIGCONT:
      continuedFlag = 1
    else:
      discard atomicFetchOr(addr ownGroupSignals, cint(1) shl signal,
        ATOMIC_SEQ_CST)

  proc installJobSignals() =
    ## A bridge doing job control catches the terminal's stops sent to its
    ## own group instead of stopping at once, so it can tell which member of
    ## the job wants the terminal (`followOwnGroup`), and SIGCONT, so a
    ## `fg` after `bg` hands the terminal back. A signal it inherited
    ## ignored stays ignored.
    for i, sig in jobSignals:
      jobDispositions[i] = swapDisposition(sig, noteJobSignal)
      if jobDispositions[i].isIgnored:
        discard swapDisposition(sig, SIG_IGN)
    jobSignalsInstalled = true

  proc removeJobSignals() =
    if jobSignalsInstalled:
      for i, sig in jobSignals:
        discard swapDisposition(sig, jobDispositions[i])
      jobSignalsInstalled = false

  proc stopSelfBy(sig: cint) =
    ## Stops the bridge's whole group by `sig`, the way the terminal would
    ## have, with the default action for the bridge itself (its handler is
    ## set aside around the `kill`). Returns once the bridge is continued,
    ## or at once when the kernel discards the stop.
    let previous = swapDisposition(sig, SIG_DFL)
    discard kill(Pid(0), sig)
    discard swapDisposition(sig, previous)

  proc removeForwarding() =
    ## Once the group is gone there is nothing to forward to, and a handler
    ## left in place would make the bridge itself deaf to SIGINT, SIGTERM,
    ## SIGHUP and SIGQUIT while it finishes and releases the lease. Each
    ## signal gets back the disposition the bridge inherited.
    atomicStoreN(addr forwardTarget, 0, ATOMIC_SEQ_CST)
    for i, sig in forwardedSignals:
      discard swapDisposition(sig, inheritedDispositions[i])

  proc receivedItself(sig: cint): bool =
    ## Whether the bridge itself received `sig` (and forwarded it).
    (receivedSignals and (cint(1) shl sig)) != 0

when defined(windows):
  proc say(line: string) =
    ## One line of the bridge's own to standard error. A failed write (a
    ## closed or broken standard error) must never end the command the
    ## bridge supervises.
    try:
      stderr.writeLine(line)
      stderr.flushFile()
    except IOError, OSError:
      discard

type
  MirroredDeath* = object
    ## How the bridge ends after its command died by a signal it mirrors.
    signal*: cint  ## 0: it does not; it exits with its status
    toGroup*: bool ## the signal goes to the bridge's whole process group

when defined(posix):
  proc mirroredDeath*(completion: ProcessCompletion; heldTerminal,
                      groupReceived, bridgeReceived: bool): MirroredDeath =
    ## The signal the bridge dies by after its command did: the interrupt
    ## and termination signals, whose death a caller acts on. Any other
    ## signal is reported as the status 128 + N, as before.
    ##
    ## A KEYBOARD SIGNAL GOES TO THE BRIDGE'S GROUP when it is what the
    ## terminal sent: the command's group held the terminal
    ## (`heldTerminal`), the whole group received the signal, as the
    ## terminal sends it, and not just the command (`groupReceived`, the
    ## guard's witness), and the bridge did not receive it itself and
    ## forward it (`bridgeReceived`). The bridge handed the terminal over
    ## only because its own group was in front of it, so without the
    ## hand-over the terminal would have sent that ^C (SIGINT) or ^\
    ## (SIGQUIT) to the bridge's whole group. The bridge has the command
    ## held only when it leads that group, as a job, so the group is the
    ## bridge and the job's other members -- the rest of a pipeline such as
    ## `cmd | less` -- which would otherwise never see the interrupt. The
    ## calling shell is not in it: a job-control shell learns of the
    ## interrupt from the job's death by SIGINT (bash's "wait and
    ## cooperative exit", http://www.cons.org/cracauer/sigint.html), which
    ## the bridge's own death gives it. A command that interrupts only
    ## itself, or an interrupt sent to the bridge, never reached the other
    ## members without a bridge, so neither reaches them through one: the
    ## bridge then dies by the signal alone.
    if completion.signaled and cint(completion.signal) in
        [SIGINT, SIGTERM, SIGHUP, SIGQUIT]:
      result.signal = cint(completion.signal)
      result.toGroup = heldTerminal and groupReceived and
        not bridgeReceived and result.signal in [SIGINT, SIGQUIT]

  var RlimitCore {.importc: "RLIMIT_CORE", header: "<sys/resource.h>".}: cint
    ## Not exported by `std/posix`.

  proc dieBySignal(death: MirroredDeath) =
    ## Ends this process by `death.signal` with its default action, so
    ## whoever waits for it sees death by that signal rather than an exit
    ## status; with `toGroup`, by sending it to this process's whole group
    ## (`mirroredDeath`). SIGQUIT's default action dumps core; the bridge's
    ## core is of no use to anyone, so the limit is lowered first. Returns
    ## only if the signal did not end the process.
    let sig = death.signal
    stdout.flushFile()
    stderr.flushFile()
    if sig == SIGQUIT:
      var limit: RLimit
      if getrlimit(RlimitCore, limit) == 0:
        limit.rlim_cur = 0
        discard setrlimit(RlimitCore, limit)
    signal(sig, SIG_DFL)
    var mask, previous: Sigset
    discard sigemptyset(mask)
    discard sigaddset(mask, sig)
    discard sigprocmask(SIG_UNBLOCK, mask, previous)
    discard kill(if death.toGroup: Pid(0) else: getpid(), sig)

  proc leadsItsGroup*(): bool =
    ## Whether the bridge leads its own process group: a job-control shell
    ## made it a job, or a supervisor started it in a session or group of
    ## its own. Only then does it give its command a group of its own and
    ## do job control for it. Otherwise its group is its caller's -- a
    ## script, a make -- whose other members may need the terminal, and the
    ## command stays in that group, where the kernel treats it exactly as
    ## it would without the bridge: ^Z, ^C, a background read and a group
    ## kill reach the command and the bridge together.
    getpgrp() == getpid()

  proc testMarkRunningDelayMillis(): int =
    ## `MarkRunningDelayTestVar`, clamped to 0 .. `MaxMarkRunningDelayMillis`;
    ## 0 when unset or not a whole number.
    try:
      clamp(parseInt(getEnv(MarkRunningDelayTestVar, "0")), 0,
        MaxMarkRunningDelayMillis)
    except ValueError:
      0

  proc openControllingTerminal(): cint =
    ## The session's controlling terminal (`/dev/tty`), whatever the
    ## standard streams are, or -1 when the session has none. A tool
    ## reaches it through `/dev/tty` (a credential prompt, `stty`) even when
    ## its stdin is a pipe or /dev/null. Close-on-exec, so the command does
    ## not inherit it; no controlling terminal is made of it.
    posix.open(cstring("/dev/tty"), O_RDWR or O_NOCTTY or O_CLOEXEC)

  proc handTerminalTo(terminal: cint; group: Pid): bool =
    ## Puts `group` in front of `terminal`, as a shell does for a job it
    ## starts, when the bridge's group is in front of it; answers whether
    ## it did. Without it a tool that reads or reconfigures the terminal (a
    ## credential prompt, a progress bar that sets modes, `stty`) would be
    ## stopped by SIGTTIN or SIGTTOU in its background group.
    ##
    ## SIGTTOU IS NOT IGNORED around the change: a bridge in front makes it
    ## without one, and a bridge moved to the background between the check
    ## and the change is stopped by the kernel like any job, rather than
    ## taking the terminal from whoever is in front now.
    ##
    ## The DEFAULT action is put back for SIGTTOU around the change while
    ## the bridge catches it (`installJobSignals`): with a handler the
    ## kernel would restart the refused call after each SIGTTOU, for ever.
    if terminal < 0 or tcgetpgrp(terminal) != getpgrp():
      return false
    let previous = swapDisposition(SIGTTOU, SIG_DFL)
    if previous.isIgnored:
      discard swapDisposition(SIGTTOU, SIG_IGN)
    result = tcsetpgrp(terminal, group) == 0
    discard swapDisposition(SIGTTOU, previous)
    if result:
      # The command may have touched the terminal before it was in front
      # and been stopped for it; it is in front now.
      discard kill(Pid(-group), SIGCONT)

  proc takeTerminalBack(terminal: cint; group: Pid) =
    ## Gives the terminal back to the bridge's group, only while `group`
    ## (the command's, which the bridge put there) is still in front: it is
    ## the bridge's to return, and nobody else's to take. SIGTTOU is ignored
    ## around the call because the bridge's group is then in the background.
    if terminal < 0 or tcgetpgrp(terminal) != group:
      return
    let previous = swapDisposition(SIGTTOU, SIG_IGN)
    discard tcsetpgrp(terminal, getpgrp())
    discard swapDisposition(SIGTTOU, previous)

  type JobControl = object
    ## What the bridge knows of its command's job while it runs.
    leader: bool      ## the bridge leads its group and does job control
    group: Pid        ## the command's group when the bridge leads, else 0
    command: Pid      ## the command's pid
    terminal: cint    ## the session's controlling terminal, or -1
    handed: bool      ## the bridge put the command's group in front
    joined: bool      ## the bridge joined the command's group (orphaned)
    parent: Pid       ## the bridge's parent when it last looked
    orphaned: bool    ## the bridge's own group was orphaned then
    joinRefused: bool ## the kernel refused the join (a session leader)

  proc ownGroupOrphaned(): bool =
    ## Whether the bridge's own process group is ORPHANED: no member has a
    ## parent in another group of the same session, so nothing could
    ## continue it, and the kernel discards the terminal's stops sent to it
    ## and refuses its members the terminal with EIO instead (POSIX,
    ## "orphaned process group",
    ## https://pubs.opengroup.org/onlinepubs/9799919799/basedefs/V1_chap03.html#tag_03_265,
    ## and "General Terminal Interface" 11.1.4). Judged by the bridge's own
    ## parent: a script that made the bridge a job (`set -m`) and exited
    ## leaves it with a parent outside the session (init, or a subreaper of
    ## another session). Another member of the group with a parent that
    ## qualifies (a pipeline started by a shell that is gone, whose other
    ## member was started by one that is not) is not looked for.
    let parent = getppid()
    let session = getsid(0)
    let theirs = getsid(parent)
    theirs < 0 or theirs != session or getpgid(parent) == getpgrp()

  proc joinCommandGroup(job: var JobControl): bool =
    ## For a bridge whose group is orphaned: joins the command's group,
    ## which is orphaned then too (its only member with a parent outside
    ## it, the bridge, has its parent outside the session), so the kernel
    ## treats the command exactly as it would treat it alone in an orphaned
    ## group -- its terminal access fails with EIO rather than stopping it.
    ## From here the bridge does no job control, forwards the termination
    ## signals to the command alone (forwarding to a group it is in would
    ## reach itself), and leaves the group before it ends what is left of
    ## it (`leaveCommandGroup`). False when the kernel refuses (a session
    ## leader cannot change its group).
    if setpgid(0, job.group) != 0:
      job.joinRefused = true
      return false
    job.joined = true
    job.handed = false
    # The keyboard flag first (as in `installForwarding`): a terminal's
    # SIGINT between the two writes would otherwise reach the command twice.
    forwardKeyboard = false
    atomicStoreN(addr forwardTarget, cint(job.command), ATOMIC_SEQ_CST)
    true

  proc joinWhenNoneStopped(job: var JobControl): bool =
    ## Joins the command's group (`joinCommandGroup`) only while none of
    ## its members is stopped, on macOS. A group that becomes orphaned with
    ## a stopped member is sent SIGHUP and SIGCONT (POSIX, `_exit`
    ## "consequences of process termination", and XNU's `fixjobc`, which
    ## applies the rule to `setpgid` as well:
    ## https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/kern_proc.c),
    ## and SIGHUP would end the command where the kernel should only refuse
    ## it the terminal. Linux applies the rule only at a process's exit,
    ## not at `setpgid`, so there the bridge joins at once. What remains on
    ## macOS is the instant between looking at the members and the join.
    if job.joined or job.joinRefused:
      return job.joined
    when defined(macosx):
      if macosGroupHasStoppedMember(int32(job.group)):
        return false
    joinCommandGroup(job)

  proc leaveCommandGroup(job: var JobControl) =
    ## Back out of the command's group (`joinCommandGroup`) into a group of
    ## the bridge's own, before that group is ended.
    if job.joined:
      discard setpgid(0, 0)
      job.joined = false

  proc followOwnGroup(job: var JobControl) =
    ## The terminal sent SIGTSTP, SIGTTIN or SIGTTOU to the bridge's own
    ## group (`ownGroupSignals`): a member of the job other than the
    ## command -- the rest of a pipeline -- touched the terminal while the
    ## command's group held it, or ^Z reached the job while the bridge's
    ## group was in front. Without the bridge the job is one group, so:
    ##
    ## * SIGTTIN or SIGTTOU while the job is in front (the command's group
    ##   or the bridge's holds the terminal): the terminal comes back to the
    ##   bridge's group and the member that asked is continued. The command
    ##   gets it again when it next touches it (`followStop`). Whichever
    ##   part of the job last needed the terminal has it, as two members of
    ##   one group would share it.
    ## * SIGTTIN or SIGTTOU while the job is in the background, and
    ##   SIGTSTP: the whole job stops. The same signal goes to the command's
    ##   group, whose stop is then followed as any terminal stop is.
    let bits = atomicExchangeN(addr ownGroupSignals, cint(0), ATOMIC_SEQ_CST)
    if bits == 0 or job.terminal < 0 or job.joined:
      return
    proc has(bits: cint; sig: cint): bool = (bits and (cint(1) shl sig)) != 0
    if bits.has(SIGTSTP):
      discard kill(Pid(-job.group), SIGTSTP)
      return
    let sig = if bits.has(SIGTTIN): SIGTTIN else: SIGTTOU
    let front = tcgetpgrp(job.terminal)
    if front == job.group or front == getpgrp():
      if job.handed:
        takeTerminalBack(job.terminal, job.group)
        job.handed = false
      discard kill(Pid(0), SIGCONT)
      # The bridge received that SIGCONT itself; it is not a `fg`.
      continuedFlag = 0
    else:
      discard kill(Pid(-job.group), sig)

  proc followStop(child: var LaunchedProcess; job: var JobControl;
                  guard: var GroupGuard) =
    ## Passes a terminal stop of the command on to whoever waits for the
    ## bridge, as a shell does for a job, and continues the command when the
    ## bridge is continued. Without this a ^Z stops only the command's
    ## group, which owns the terminal: the bridge goes on waiting, the shell
    ## above it never learns of a stopped job, and nothing can be typed to
    ## recover.
    ##
    ## ONLY TERMINAL STOPS, AND ONLY UNDER JOB CONTROL: SIGTSTP, SIGTTIN or
    ## SIGTTOU, sent to the command's whole group as the terminal sends
    ## them -- the guard reported one at most `StopFreshnessMillis` before
    ## the stop -- while the bridge leads its group and its session has a
    ## controlling terminal. With no guard (its fork failed) a terminal stop
    ## is followed on its signal alone. Any other stop -- SIGSTOP (a
    ## supervisor's, or a shell's own `suspend`), a stop sent to the command
    ## alone, a stop with no terminal, a stop that comes more than a second
    ## after the terminal's signal -- is left to whoever sent it: the bridge
    ## keeps waiting, its lease held, and the command finishes once that
    ## sender continues it. Stopping the bridge for such a stop would leave
    ## it stopped for good, since its sender continues the command and not
    ## the bridge.
    ##
    ## WHAT IS DONE with a terminal stop depends on where the terminal is:
    ##
    ## * SIGTTIN or SIGTTOU while the bridge's own group is in front of the
    ##   terminal (the job is in front, but the shell or another member of
    ##   the job has the terminal): the command wanted it, so it is handed
    ##   to the command's group, which is continued. Nothing stops.
    ## * The bridge's group is orphaned: nobody could continue a stop of it,
    ##   and the kernel discards one. A SIGTSTP is then discarded for the
    ##   command too (it is continued). For SIGTTIN or SIGTTOU on Linux the
    ##   bridge joins the command's group (`joinCommandGroup`) and continues
    ##   it, so its terminal access, which Linux restarts, fails with EIO, as
    ##   it would alone; on macOS it only continues it, and the interrupted
    ##   access fails with EINTR.
    ## * Otherwise the stop is the job's: the terminal comes back to the
    ##   bridge's group, the bridge sends the same signal to its own group,
    ##   as the terminal would have had the bridge not handed it on, and is
    ##   stopped. Once continued it hands the terminal back if its group is
    ##   in front (`fg`) and continues the command's group (`fg` or `bg`).
    ##
    ## A STOP'S REPORTS ARE CLEARED BEFORE ANYTHING ELSE IS DONE with it --
    ## whatever the group received around it, such as a tool that re-sends
    ## its stop to its group as vi does, is spent -- and never after the
    ## command is continued: a command that touches the terminal again at
    ## once makes a fresh report, which is the next stop's.
    # Every turn, so each report is stamped within a turn of its arrival.
    discard guard.drainWitness()
    let stopSignal = child.takeStopSignal()
    if stopSignal == 0 or job.terminal < 0 or job.joined or
        stopSignal notin [SIGTSTP, SIGTTIN, SIGTTOU]:
      return
    let since = getMonoTime() -
      initDuration(milliseconds = StopFreshnessMillis)
    if guard.witnessing and
        not guard.reportedSince(stopSignal, since, WitnessWaitMillis):
      return
    guard.forgetReports([SIGTSTP, SIGTTIN, SIGTTOU])
    if stopSignal != SIGTSTP and tcgetpgrp(job.terminal) == getpgrp():
      job.handed = handTerminalTo(job.terminal, job.group)
      if job.handed:
        return
    if job.orphaned or ownGroupOrphaned():
      job.orphaned = true
      # Linux joins first: the continued command restarts its terminal
      # access at once and must find its group orphaned already, and Linux
      # sends no SIGHUP for a stopped member at a join. macOS joins only
      # once nothing in the group is stopped (`joinWhenNoneStopped`), so it
      # continues the command first; if the command stops again before the
      # join, the next turn continues it and tries again.
      when defined(linux):
        if stopSignal != SIGTSTP:
          discard joinWhenNoneStopped(job)
        discard kill(Pid(-job.group), SIGCONT)
      else:
        discard kill(Pid(-job.group), SIGCONT)
        if stopSignal != SIGTSTP:
          discard joinWhenNoneStopped(job)
      return
    if job.handed:
      takeTerminalBack(job.terminal, job.group)
      job.handed = false
    stopSelfBy(stopSignal)
    # The continuation is handled here; the SIGCONT that brought it is not
    # a further `fg`.
    continuedFlag = 0
    job.handed = handTerminalTo(job.terminal, job.group)
    if not job.handed:
      discard kill(Pid(-job.group), SIGCONT)

  proc jobTurn(child: var LaunchedProcess; job: var JobControl;
               guard: var GroupGuard) =
    ## One turn of the bridge's wait for its command: job control for a
    ## leader, the reaping of adopted orphans otherwise.
    if not job.leader:
      reapAdoptedOrphans(int(job.command))
      return
    if continuedFlag != 0:
      # `fg` or `bg` of the running bridge (after a `bg`, the command runs
      # without the terminal): hand it on if the job is now in front.
      continuedFlag = 0
      if not job.handed and not job.joined and job.terminal >= 0:
        job.handed = handTerminalTo(job.terminal, job.group)
    if job.terminal >= 0 and not job.joined and not job.joinRefused:
      # An orphaned group is joined as soon as it is seen, before the
      # command touches the terminal, so the command is refused it (EIO)
      # as it would be alone rather than stopped first. The parent is
      # looked at every turn; the group is judged again when it changes.
      let parent = getppid()
      if parent != job.parent:
        job.parent = parent
        job.orphaned = ownGroupOrphaned()
      if job.orphaned:
        discard joinWhenNoneStopped(job)
    followOwnGroup(job)
    followStop(child, job, guard)

  proc superviseCommand(child: var LaunchedProcess; job: var JobControl;
                        guard: var GroupGuard) =
    ## Waits for a command whose lease does not resize, following its stops.
    while not child.pollCompletion():
      jobTurn(child, job, guard)
      sleep(SupervisePollMillis)

  proc groupAlive(group: Pid): bool =
    kill(Pid(-group), 0) == 0

  proc endLeftovers*(group: Pid): bool =
    ## Ends what is left of the command's process group after the command
    ## itself has exited: SIGTERM (with SIGCONT, so a stopped member acts
    ## on it), then SIGKILL after a grace period, only while the group still
    ## exists (its id may name another group once it has emptied). Answers
    ## whether anything was left.
    ##
    ## THESE PROCESSES ARE THE COMMAND'S OWN: the group was created for it
    ## by this process and nothing else joins it. They would otherwise go
    ## on using CPU, and holding tokens, after the lease is released, where
    ## no reservation accounts for them -- a killed `make` leaves its
    ## recipes running, a killed `cargo` its rustc. A process that means to
    ## outlive the build leaves the group (`setsid`), as daemons do, and is
    ## not touched.
    if group <= 0 or not groupAlive(group):
      return false
    result = true
    discard kill(Pid(-group), SIGTERM)
    discard kill(Pid(-group), SIGCONT)
    var waited = 0
    while waited < LeftoverGraceMillis and groupAlive(group):
      sleep(20)
      waited += 20
    if groupAlive(group):
      discard kill(Pid(-group), SIGKILL)

  proc execInPlace(command: seq[string]): int =
    ## Replaces this process with `command`, environment unchanged. Returns
    ## only when the exec failed.
    stdout.flushFile()
    stderr.flushFile()
    let argv = allocCStringArray(command)
    defer: deallocCStringArray(argv)
    # The runtime ignores SIGPIPE for itself; the command gets its default,
    # as `launchProcess` gives it. SIGINT and SIGQUIT get back what this
    # process inherited: the runtime replaced SIGINT with its own handler,
    # which the exec would reset to the default even when it was inherited
    # ignored (`inheritedIgnored`).
    signal(SIGPIPE, SIG_DFL)
    for sig in [SIGINT, SIGQUIT]:
      if inheritedIgnored(sig):
        signal(sig, SIG_IGN)
    discard execvp(command[0].cstring, argv)
    say("runquota jobserver: cannot start " & command[0] & ": " &
      $strerror(errno))
    127

# ---------------------------------------------------------------------------
# The verb
# ---------------------------------------------------------------------------

proc exitCodeOf(completion: ProcessCompletion): int =
  if completion.exited: completion.exitCode
  elif completion.signaled: 128 + completion.signal
  else: 1

proc slotsOf(lease: RunQuotaLease): int =
  ## Whole slots in a grant (a fractional grant rounds up: it was paid for).
  max(1, (int(lease.resources.cpu.value) + 999) div 1000)

proc runUnbridged(command: seq[string]): int =
  ## No daemon: run the command as given, with no jobserver.
  try:
    var child = launchProcess(commandSpec(command, stdio = inheritStdio,
      createProcessGroup = false))
    let completion = child.waitForCompletion()
    child.close()
    exitCodeOf(completion)
  except CatchableError as error:
    say("runquota jobserver: cannot start " & command[0] & ": " &
      error.msg)
    127

type
  QueueNotice* = ref object
    ## The waiting notice of one bridge's lease request: what it said, and
    ## when.
    terminal*: bool ## standard error is a terminal (a console on Windows)
    said*: bool
    reasonSaid*: string ## the last reason printed, as `reasonWords` has it
    startedAt*: MonoTime ## the first request: a ladder may queue several

proc newQueueNotice*(stderrIsTerminal: bool): QueueNotice =
  QueueNotice(terminal: stderrIsTerminal, startedAt: getMonoTime())

proc noticeAfterMillis*(notice: QueueNotice): int64 =
  ## How long a request queues before the bridge says it waits: a second on
  ## a terminal, where a person watches; five seconds otherwise, so a
  ## script's ordinary short waits stay quiet and a long one is on record.
  if notice.terminal: QueueNoticeMillis else: QueueNoticeOffTerminalMillis

proc waitedMillis(notice: QueueNotice): int64 =
  inMilliseconds(getMonoTime() - notice.startedAt)

proc waitingLine*(notice: QueueNotice; what: string;
                  reason: Diagnostic): string =
  ## What the bridge says after this poll, or "": the waiting line once the
  ## wait reaches `noticeAfterMillis`, naming what was asked for and the
  ## daemon's reason; after it, one line each time the reason's MESSAGE
  ## changes. A figure that changes inside the same words, or a detail
  ## that changes under them, says nothing new. Records what it said.
  if notice.isNil:
    return ""
  let because =
    if reason.message.len > 0: ": " & reasonText(reason) else: ""
  if not notice.said:
    # The whole wait since the first request, not this request's queueing:
    # a width ladder queues once per width it tries.
    if notice.waitedMillis < notice.noticeAfterMillis:
      return ""
    notice.said = true
    notice.reasonSaid = reasonWords(reason.message)
    return "runquota jobserver: waiting for " & what & because
  if reason.message.len > 0 and
      reasonWords(reason.message) != notice.reasonSaid:
    notice.reasonSaid = reasonWords(reason.message)
    return "runquota jobserver: still waiting for " & what & because
  ""

proc hookFor(notice: QueueNotice; what: string): QueuedReasonHook =
  ## The client library's reason hook for one request: says what
  ## `waitingLine` gives. Nil (no hook) for a nil notice.
  if notice.isNil:
    return nil
  result = proc (queuedMillis: int64; reason: Diagnostic) =
    let line = notice.waitingLine(what, reason)
    if line.len > 0:
      say(line)

proc grantedText*(notice: QueueNotice; slots: int): string =
  ## The line said at the grant after a waiting line, or "".
  if notice.isNil or not notice.said:
    return ""
  "runquota jobserver: lease granted after " &
    formatFloat(float(notice.waitedMillis) / 1000.0, ffDecimal, 1) &
    " s (width " & $slots & ")"

proc widthText(minWidth, preferred: int): string =
  if minWidth == preferred: $minWidth else: $minWidth & ".." & $preferred

proc hostMemoryFor(options: JobserverOptions; slots: int): uint64 =
  if options.memoryGiven: options.memoryBytes
  else: DefaultMemoryPerSlot * uint64(slots)

proc acquireBridgeLease(session: var RunQuotaSession;
                        client: var RunQuotaClient;
                        options: JobserverOptions; statsKey: string;
                        describeFailure: proc(message: string;
                          last: Diagnostic): string;
                        lease: var RunQuotaLease; resizable: var bool;
                        preferredSlots: var int; error: var string;
                        implicitOnly: var bool;
                        notice: QueueNotice = nil): bool =
  ## A sub-lease of the inherited parent when there is a usable one, else a
  ## host lease: one resizable request for the range when the daemon
  ## negotiates widths, otherwise negotiated down the same ladder as
  ## `runquota run`'s. Under a parent and a daemon that predates
  ## sub-leases, neither: false, with `error` naming the upgrade. Under a
  ## hidden bridge whose lease cannot hold one slot (`denied`): false with
  ## `implicitOnly` set, and the caller runs the command on its implicit
  ## token, as under a nearer jobserver. `preferredSlots` receives the
  ## preferred width asked for: the width a narrowed bridge grows back
  ## towards.
  let label = "jobserver " & extractFilename(options.command[0])
  let preferred = preferredWidthFor(RunOptions(minWidth: options.minWidth,
    preferredWidth: options.preferredWidth))
  preferredSlots = preferred
  var parent = parentLeaseFromEnvironment()
  var hidden = false
  when defined(posix):
    # A BRIDGE WHOSE FIFO THIS PROCESS CANNOT SEE (its marker names a path
    # that is gone): a sub-lease of the bridge's lease first, as a nested
    # `run` takes one (`bridge_join.hiddenBridgeParent`); the host only
    # when the daemon says that lease is not live.
    if parent.isNone and inheritedJobserver().markerGone:
      parent = bridgeLeaseFromEnvironment()
      hidden = parent.isSome
  let parentVar = if hidden: BridgeLeaseEnvVar else: ParentLeaseEnvVar
  if parent.isSome and client.supportsSubLeases():
    try:
      # MIN clamped to the parent's grant when its supervisor said what
      # that was; the daemon fits the grant into the range. Under a hidden
      # bridge, the implicit token only (one slot, no memory), whatever
      # `--width` and `--mem` say, as a nested `run` asks there: the
      # bridge's width is already out as tokens.
      let minMilli =
        if hidden: 1000'u32
        else: clampMinToParent(uint32(options.minWidth) * 1000'u32)
      let preferredMilli =
        if hidden: 1000'u32
        else: max(minMilli, uint32(preferred) * 1000'u32)
      # Inside the parent's reservation unless the caller says otherwise,
      # and an explicit `--mem` clamped to what the parent has free, by the
      # daemon (to its total, by this client, against an older daemon;
      # `subLeaseMemory`), with a one-line notice: a lease's memory is a
      # reservation, not a limit, and the host already admitted the parent.
      let memory = client.subLeaseMemory(
        if options.memoryGiven and not hidden: options.memoryBytes
        else: 0'u64)
      lease = session.requestSubLeaseWaiting(parent.get(), label, statsKey,
        milliCpu(minMilli), milliCpu(preferredMilli), bytes(memory.bytes),
        whyQueued = notice.hookFor("a sub-lease of lease " &
          $parent.get() & (if hidden:
        " (1000m, no memory: the implicit token of a bridge whose " &
          "FIFO this process cannot see)"
      else:
        " (width " & widthText(options.minWidth, preferred) &
          ", memory " &
          (if not options.memoryGiven: "within the parent's"
            elif memory.clampable:
              "up to " & formatBinaryBytes(memory.bytes) &
                " of what the parent has free"
            else: formatBinaryBytes(memory.bytes)) & ")")),
        memoryClampable = memory.clampable)
      # Only once the clamped sub-lease is held, naming what was granted:
      # an unusable parent sends the bridge to a host lease with the memory
      # asked for, and the notice would then be false.
      let memoryNotice = memory.memoryClampNotice(
        lease.resources.memory.value, $parent.get())
      if memoryNotice.len > 0:
        say("runquota jobserver: " & memoryNotice)
      if options.verbose:
        say("runquota jobserver: sub-lease " & $lease.id.value &
          " of parent lease " & $parent.get())
      if options.expectedMemoryBytes > 0'u64:
        # NOTHING TO SIZE: a sub-lease draws on memory the parent was
        # already charged, so the request carried no expected peak.
        say("runquota jobserver: --expect-mem not sent: the lease is a " &
          "sub-lease of parent lease " & $parent.get() & ", whose memory " &
          "the host already charged")
      return true
    except RunQuotaClientError as refusal:
      if client.lastDiagnostic.code != diagInvalidArgument:
        error = describeFailure(refusal.msg, client.lastDiagnostic)
        if hidden:
          # A HIDDEN BRIDGE WHOSE LEASE CANNOT HOLD ONE SLOT: a client that
          # saw its FIFO would run on its implicit token, so this one does
          # too, never asking the host. One line, as `run` and `acquire`
          # say it.
          implicitOnly = true
          error = parentVar & "=" & $parent.get() & " cannot hold one " &
            "slot (" & refusal.msg & "); running the command on the " &
            "implicit token"
        return false
      # THE PARENT IS UNUSABLE -- stale, ended, or another user's. There is
      # nothing to wait behind, so the host is the right place to ask; a
      # leftover variable must not make the command unrunnable.
      say("runquota jobserver: " & parentVar & "=" &
        $parent.get() & " cannot be used (" & refusal.msg &
        "); taking a host lease")
  elif parent.isSome:
    # NEVER A HOST LEASE UNDER A PARENT: it would wait behind the parent's
    # own reservation. The caller says this and exits 1 unrun.
    error = client.subLeaseUpgradeRefusal(parent.get())
    return false
  var lastError = ""
  # THE EXPECTED PEAK goes only on a host lease, and only to a daemon that
  # reads it: an older one refuses the requester flag that announces it,
  # and would refuse the whole request. Said, never silently dropped.
  let sendExpected = options.expectedMemoryBytes > 0'u64 and
    client.supportsExpectedMemory()
  if options.expectedMemoryBytes > 0'u64 and not sendExpected:
    say("runquota jobserver: --expect-mem not sent: the daemon predates " &
      "expected-peak hints")
  if client.supportsNegotiatedWidths():
    # ONE REQUEST FOR THE RANGE, RESIZABLE: the daemon grants the widest
    # width that is free and moves it while the command runs; the ladder
    # below is for a daemon that can only grant one value whole.
    #
    # THE DEFAULT MEMORY IS PER SLOT. Sent as one total for the preferred
    # width, a range is judged against that total, so a budget that holds
    # the minimum's memory but not the preferred width's refuses the whole
    # range. A daemon at `MemoryPerSlotMinor` reads it per slot and fits the
    # range against memory as it does against CPU. An older one gets the
    # preferred width's total, and the ladder after a refusal.
    let olderTest = getEnv(NoMemoryPerSlotTestVar) == "1"
    if olderTest:
      say("runquota jobserver: " & NoMemoryPerSlotTestVar &
        "=1 applied: the range is sent as one total")
    let perSlot = not options.memoryGiven and not olderTest and
      client.supportsMemoryPerSlot()
    var request = resourceRequest(label,
      milliCpu(uint32(preferred) * 1000'u32),
      bytes(options.hostMemoryFor(preferred))).withWidthRange(
        milliCpu(uint32(options.minWidth) * 1000'u32),
        milliCpu(uint32(preferred) * 1000'u32), resizable = true)
    if perSlot:
      request = request.withMemoryPerSlot(bytes(DefaultMemoryPerSlot))
    if not options.memoryGiven:
      request = request.withDefaultMemory()
    if sendExpected:
      request = request.withExpectedMemory(options.expectedMemoryBytes)
    request.commandStatsId = statsKey
    let memoryText =
      if perSlot: formatBinaryBytes(DefaultMemoryPerSlot) & " per slot"
      else: formatBinaryBytes(options.hostMemoryFor(preferred))
    try:
      lease = session.requestLeaseWaiting(request,
        whyQueued = notice.hookFor("a lease (width " &
          widthText(options.minWidth, preferred) & ", memory " &
          memoryText & ")"))
      resizable = true
      return true
    except RunQuotaClientError as refusal:
      lastError = describeFailure(refusal.msg, client.lastDiagnostic)
      if perSlot or options.memoryGiven or preferred == options.minWidth:
        # Nothing narrower would be judged differently.
        error = "no lease at width " & $options.minWidth & " or above: " &
          lastError
        return false
      # An older daemon judged the whole range at the preferred width's
      # memory: each narrower width, with its own memory, may still fit.
      if options.verbose:
        say("runquota jobserver: the range was refused (" & lastError &
          "); trying each width down to " & $options.minWidth)
  for width in widthLadder(preferred, options.minWidth):
    if lastError.len > 0 and width == preferred:
      # The preferred width, with its memory, is what was just refused.
      continue
    var request = resourceRequest(label,
      milliCpu(uint32(width) * 1000'u32),
      bytes(options.hostMemoryFor(width)))
    if not options.memoryGiven:
      request = request.withDefaultMemory()
    if sendExpected:
      request = request.withExpectedMemory(options.expectedMemoryBytes)
    request.commandStatsId = statsKey
    try:
      lease = session.requestLeaseWaiting(request,
        whyQueued = notice.hookFor("a lease (width " & $width &
          ", memory " & formatBinaryBytes(options.hostMemoryFor(width)) & ")"))
      return true
    except RunQuotaClientError as refusal:
      lastError = describeFailure(refusal.msg, client.lastDiagnostic)
  error = "no lease at width " & $options.minWidth & " or above: " & lastError
  false

when defined(linux):
  const TokenWaitChannels = ["anon_pipe_read", "pipe_read", "pipe_wait",
    "pipe_wait_readable", "poll_schedule_timeout", "do_select",
    "core_sys_select", "do_sys_poll", "do_poll", "ep_poll", "do_epoll_wait"]
    ## The kernel functions a thread sleeps in (`/proc/<pid>/task/<tid>/wchan`)
    ## while it waits to read a pipe: a blocking `read` (`anon_pipe_read`,
    ## which Linux 6.18.55 reports for a read blocked on a FIFO such as the
    ## jobserver's, as well as on an anonymous pipe; `pipe_read` on older
    ## kernels, and `pipe_wait` before Linux 5.x's `pipe_wait_readable`),
    ## `select`/`pselect` (GNU make's jobserver wait) and `poll`/`ppoll`
    ## (cargo's `jobserver` crate, ninja), which Linux 6.18.55 reports as
    ## `poll_schedule_timeout` for both and older kernels as `do_select`,
    ## `core_sys_select`, `do_sys_poll` or `do_poll`, and `epoll_wait`
    ## (`ep_poll`, `do_epoll_wait`). Each was read from a thread blocked on
    ## a FIFO on 6.18.55. A name may carry a compiler suffix
    ## (`poll_schedule_timeout.constprop.0`), so only the part before the
    ## first `.` is compared.
  const MaxTreeProcesses = 4096
    ## A bound on how much of the command's tree one look walks, so a fork
    ## storm cannot make the bridge's poll arbitrarily slow.

  proc readSmall(path: string): string =
    ## A small `/proc` file, or "" when the process or thread has gone.
    try: readFile(path) except IOError, OSError: ""

  proc statFields(text: string): seq[string] =
    ## The fields of a `/proc/<pid>/stat` (or `task/<tid>/stat`) line after
    ## the parenthesised command name, which may itself hold spaces and `)`:
    ## `[0]` is the state (field 3 of proc(5)), `[19]` the start time (field
    ## 22). Empty when the file could not be read.
    ## https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html
    let close = text.rfind(')')
    if close < 0 or close + 2 >= text.len:
      return @[]
    text[close + 2 .. ^1].splitWhitespace()

  proc startTimeOf(pid, procRoot: string): string =
    ## When `pid` started (ticks since boot), or "" once it has gone: with
    ## the pid it names one process, since a reused pid starts later.
    let fields = statFields(readSmall(procRoot / pid / "stat"))
    if fields.len > 19: fields[19] else: ""

  type ThreadWait* = enum
    waitNo      ## not asleep where a pipe reader waits (or gone)
    waitOnPipe  ## asleep where a pipe reader waits (`TokenWaitChannels`)
    waitUnknown ## asleep, but where cannot be read

  proc classifyWait*(channel, state: string): ThreadWait =
    ## One thread's wait, from its `wchan` (`channel`) and its state letter
    ## (`state`, field 3 of its `stat`). The kernel prints `0` both for a
    ## thread that is not asleep and for one whose wait channel it will not
    ## show (a failed ptrace access check). Without kallsyms the file
    ## itself is absent. Either reading from a thread asleep (`S`, `D`)
    ## says nothing: `waitUnknown`. A vanished task has no state either.
    ## A zero can also mean a thread set its sleeping state but is still
    ## on a run queue, which a loaded host can keep it on for tens of
    ## milliseconds: `stat` already says `S`, and `get_wchan` answers `0`
    ## for any task still queued. `ReaderWatch.look` tells that passing
    ## reading from a hidden wait by asking again at later looks.
    ## https://man7.org/linux/man-pages/man5/proc_pid_wchan.5.html
    ## https://github.com/torvalds/linux/blob/v6.18/kernel/sched/core.c
    ## (`get_wchan`)
    let name = channel.strip()
    if name notin ["", "0"]:
      if name.split('.')[0] in TokenWaitChannels: waitOnPipe else: waitNo
    elif state in ["S", "D"]:
      waitUnknown
    else:
      waitNo

  proc holderWait(pid, procRoot: string; unknown: var seq[string]): ThreadWait =
    ## Whether a thread of `pid` sleeps where a pipe reader waits. One read
    ## of `wchan` per thread on the common path. Only an absent or zero
    ## channel needs a second read bracketed by the task's state.
    ## Identify each unknown sleeper by its directory and start time so
    ## that a thread reusing a tid starts a fresh count.
    result = waitNo
    proc stateOf(task: string): tuple[state, started: string] =
      let fields = statFields(readSmall(task / "stat"))
      if fields.len > 19: result = (fields[0], fields[19])
    for kind, task in walkDir(procRoot / pid / "task"):
      var channel = readSmall(task / "wchan")
      var state, started: string
      if channel.strip() in ["", "0"]:
        # A thread can be on its way to sleep or already gone. Count an
        # unreadable channel only if the task is asleep in the same state
        # before and after the second read.
        let before = stateOf(task)
        channel = readSmall(task / "wchan")
        let after = stateOf(task)
        if before == after:
          (state, started) = after
      case classifyWait(channel, state)
      of waitOnPipe: return waitOnPipe
      of waitUnknown:
        result = waitUnknown
        unknown.add task & ":" & started
      of waitNo: discard

  const
    UnknownWaitLooks* = 3
      ## How many looks in a row a thread of a FIFO holder must read asleep
      ## with a missing or zero wait channel before the watch is blind...
    UnknownWaitMillis* = 1_000
      ## ...and for how long, from the first of them. A wait the kernel
      ## hides stays hidden at every look while the thread sleeps. A thread
      ## caught still queued after setting its sleeping state
      ## (`classifyWait`) reads normally once the scheduler has dequeued
      ## it: within 20 ms on a quiet host, but up to 183 ms measured at load
      ## 213 on 32 cores, longer than a resize poll. So the rule is
      ## measured in time as well as in looks, with a margin of five over
      ## the longest seen.

  type UnknownWaits* = object
    ## The threads that read `waitUnknown` at the last look, each with the
    ## number of looks in a row it has read so and when the first of them
    ## was (`ReaderWatch.look`).
    tasks: Table[string, tuple[looks: int; since: int64]]

  proc noteLook*(waits: var UnknownWaits; unknown: seq[string];
                 nowMillis: int64): bool =
    ## Records one look, at monotonic `nowMillis`, at which the threads
    ## `unknown` (task identities) read `waitUnknown`. True when one of
    ## them has read so at `UnknownWaitLooks` looks in a row, this one
    ## included, spanning at least `UnknownWaitMillis`. A thread not in
    ## `unknown` starts again from nothing.
    # Without kallsyms every sleeping thread may be here. Index the last
    # look so that comparing two looks costs one lookup per sleeper.
    var next: typeof(waits.tasks)
    for task in unknown:
      var entry = waits.tasks.getOrDefault(task, (looks: 0, since: nowMillis))
      inc entry.looks
      next[task] = entry
      if entry.looks >= UnknownWaitLooks and
          nowMillis - entry.since >= UnknownWaitMillis:
        result = true
    waits.tasks = next

  proc taskHasLeft(task: string): bool =
    ## Whether the task whose procfs directory is `task` (`/proc/<pid>` for
    ## a process's leader, `/proc/<pid>/task/<tid>` for any of its threads)
    ## is gone, a zombie, or so far into its exit that it has given up its
    ## memory map. Such a task can wait on nothing.
    let fields = statFields(readSmall(task / "stat"))
    if fields.len == 0 or fields[0] in ["Z", "X", "x"]:
      return true
    # A live task has a memory map, which `status` shows as `VmSize`.
    "\nVmSize:" notin readSmall(task / "status")

  type FileHold* = enum
    holdNo         ## it does not have the file open, or it has gone
    holdYes
    holdUnreadable ## alive, but its descriptors cannot be read

  proc fdTableHolds(fdDir: string; device: Dev; inode: Ino;
                    entries: var int): FileHold =
    ## Whether the descriptor directory `fdDir` (`/proc/<pid>/fd`, or a
    ## thread's `/proc/<pid>/task/<tid>/fd`) names the file `device`/`inode`;
    ## `holdUnreadable` when the directory cannot be opened. `entries`: how
    ## many descriptors it listed before it answered.
    entries = 0
    try:
      for kind, fd in walkDir(fdDir, checkDir = true):
        inc entries
        var info: Stat
        if stat(fd.cstring, info) == 0 and info.st_dev == device and
            info.st_ino == inode:
          return holdYes
    except OSError:
      return holdUnreadable
    holdNo

  proc holdsFile*(pid: string; device: Dev; inode: Ino;
                  procRoot = "/proc"): FileHold =
    ## Whether `pid` has the file `device`/`inode` open. Compared by identity,
    ## not by the path a descriptor names: that path is resolved, so a FIFO
    ## made under a symlinked temporary directory would never match its own.
    ## A process whose `/proc/<pid>/fd` cannot be opened while it lives with
    ## a memory map -- a non-dumpable one, or one running with another
    ## user's credentials (a set-user-ID program) -- is `holdUnreadable`:
    ## nothing can be said of it.
    ##
    ## A LEADER THAT HAS LEFT (`taskHasLeft`: a zombie, or so far into its
    ## exit that it gave up its memory map) has no descriptor table. Its
    ## `fd` is root's and 0500 (procfs gives a task with no memory map
    ## root's credentials), so to this user it cannot be opened, and to
    ## root, or a process with CAP_DAC_READ_SEARCH (a root CI container), it
    ## opens EMPTY. Either way it says nothing about the process. The live
    ## threads do: a process whose main thread called `pthread_exit` reads
    ## exactly like a zombie at its leader and is alive, its other threads
    ## holding the memory map and the table, perhaps waiting for a token.
    ## So such a process is read through its live threads' own `fd`
    ## directories. It is `holdNo` when every thread has left (it waits for
    ## nothing), and `holdUnreadable` only when no live thread's table can
    ## be read either.
    ## https://man7.org/linux/man-pages/man3/pthread_exit.3.html
    ##
    ## `procRoot` is where procfs is read; tests lay out root's view there.
    let leader = procRoot / pid
    var entries = 0
    result = fdTableHolds(leader / "fd", device, inode, entries)
    if result == holdYes or (result == holdNo and entries > 0):
      # A table was listed: the leader has one, which its threads share.
      return
    # Empty or unreadable. Only now is the leader's state read, so a walk
    # over live processes with descriptors costs nothing more.
    if not taskHasLeft(leader):
      # A live leader: an empty table holds nothing, and an unreadable one
      # is hidden.
      return
    # THE LEADER HAS LEFT. Only the live threads can say anything; each has
    # its own `fd` directory, owned as its own memory map makes it, and
    # threads made by `pthread_create` share one table. When every thread
    # has left, nothing is held.
    result = holdNo
    for kind, task in walkDir(procRoot / pid / "task"):
      if taskHasLeft(task):
        continue
      case fdTableHolds(task / "fd", device, inode, entries)
      of holdYes: return holdYes
      of holdUnreadable: result = holdUnreadable
      of holdNo: discard

  const
    HolderRebuildMillis* = 1_000
      ## How often the command's tree is walked again for processes holding
      ## the FIFO while some do: new jobserver clients start as the build
      ## goes on.
    MaxHolderRebuildMillis* = 4_000
      ## The longest the walk is put off while no process holds the FIFO
      ## (doubling from `HolderRebuildMillis`): a command that holds none,
      ## such as a single-threaded step, is checked rarely.

  type
    ReaderLook* = enum
      lookNotWaiting ## no holder of the FIFO waits
      lookWaiting    ## a holder of the FIFO sleeps where a pipe reader waits
      lookBlind      ## the tree cannot be seen, so a reader could be missed
    FifoHolder = object
      pid: string
      started: string ## its start time, so a reused pid is not taken for it
    ReaderWatch* = object
      ## The processes of a command's tree that hold the bridge's FIFO,
      ## found by a walk of the tree that is repeated only every
      ## `HolderRebuildMillis` (backing off to `MaxHolderRebuildMillis` while
      ## none holds it). Between walks only the holders' threads are read,
      ## and a holder seen waiting is checked to be the same process and to
      ## hold the FIFO still before it counts.
      commandPid: int
      procRoot: string
      fifoPath: string
      reaperPid: int
        ## The bridge, when it is the reaper of what its command orphans
        ## (`becomeSubreaper`), else 0. Its other children are then the
        ## command's orphans, which the walk covers too.
      skipPids: seq[int] ## the bridge's own helpers, never walked
      device: Dev
      inode: Ino
      holders: seq[FifoHolder]
      nextWalk: int64 ## monotonic milliseconds; 0: walk at the next look
      walkEvery: int ## the current interval between walks
      blind: bool
      unknownWaits: UnknownWaits
        ## Holder threads asleep where the kernel showed no wait channel,
        ## and for how long (`UnknownWaitLooks`, `UnknownWaitMillis`).

  proc initReaderWatch*(commandPid: int; fifoPath: string; reaperPid = 0;
                        skipPids: seq[int] = @[];
                        procRoot = "/proc"): ReaderWatch =
    ## A watch over `commandPid`'s tree for readers of `fifoPath`, and over
    ## the other children of `reaperPid` (not 0 when the bridge is the
    ## reaper of what the command orphans) but `skipPids`. Read procfs
    ## under `procRoot`, as in `holdsFile`.
    ReaderWatch(commandPid: commandPid, fifoPath: fifoPath,
      procRoot: procRoot,
      reaperPid: reaperPid, skipPids: skipPids,
      walkEvery: HolderRebuildMillis)

  proc holderCount*(watch: ReaderWatch): int =
    ## How many processes the watch knows to hold the FIFO.
    watch.holders.len

  proc walkInterval*(watch: ReaderWatch): int =
    ## The interval, in milliseconds, until the walk after the last one.
    watch.walkEvery

  proc isBlind*(watch: ReaderWatch): bool =
    ## Whether the last look could not see the whole tree.
    watch.blind

  proc childrenOf(pid, procRoot: string): seq[string] =
    ## The children of every thread of `pid`.
    for kind, task in walkDir(procRoot / pid / "task"):
      for child in readSmall(task / "children").splitWhitespace():
        result.add child

  proc noteHolder(watch: var ReaderWatch; pid: string) =
    let started = startTimeOf(pid, watch.procRoot)
    if started.len > 0:
      watch.holders.add FifoHolder(pid: pid, started: started)

  proc walkTree(watch: var ReaderWatch) =
    ## Finds the processes of the command's tree that hold the FIFO, down
    ## from the command through `/proc/<pid>/task/<tid>/children`. When the
    ## bridge is the reaper of what its command orphans (`reaperPid`), the
    ## walk starts from its other children too: a client that left the tree
    ## by a double fork was re-parented there. The bridge's own helpers
    ## (`skipPids`; its group guard is a forked helper that waits on a pipe
    ## of its own) are never walked. A holder's file descriptors are read
    ## from its leader's `fd` directory, which its threads share, so the walk
    ## costs one `fd` directory per process plus one `children` file per
    ## thread. Only when the leader has left (`pthread_exit`, see
    ## `holdsFile`) are the `fd` directories of its live threads read
    ## instead. Blind when the kernel has no `children` files
    ## (`CONFIG_PROC_CHILDREN` off) or a live process's descriptors cannot be
    ## read.
    watch.holders.setLen(0)
    watch.blind = false
    var fifo: Stat
    if stat(watch.fifoPath.cstring, fifo) != 0:
      return
    watch.device = fifo.st_dev
    watch.inode = fifo.st_ino
    let root = $watch.commandPid
    if dirExists(watch.procRoot / root) and
        not fileExists(watch.procRoot / root / "task" / root / "children"):
      watch.blind = true
      return
    var pending = @[root]
    if watch.reaperPid > 0:
      for child in childrenOf($watch.reaperPid, watch.procRoot):
        var pid = 0
        try: pid = parseInt(child)
        except ValueError: continue
        if child != root and pid notin watch.skipPids:
          pending.add child
    var seen = 0
    while pending.len > 0 and seen < MaxTreeProcesses:
      let pid = pending.pop()
      inc seen
      case holdsFile(pid, watch.device, watch.inode, watch.procRoot)
      of holdYes: watch.noteHolder(pid)
      of holdUnreadable: watch.blind = true
      of holdNo: discard
      for child in childrenOf(pid, watch.procRoot):
        pending.add child

  proc stillHolds(watch: ReaderWatch; holder: FifoHolder): bool =
    ## Whether a holder found earlier is the same process (same start time)
    ## and still has the FIFO open: between walks a holder may have closed
    ## it, or ended and its pid been given to an unrelated process.
    startTimeOf(holder.pid, watch.procRoot) == holder.started and
      holdsFile(holder.pid, watch.device, watch.inode, watch.procRoot) == holdYes

  proc look*(watch: var ReaderWatch; nowMillis: int64): ReaderLook =
    ## Whether a process of the command's tree waits to read a token: it has
    ## the bridge's FIFO open and one of its threads sleeps where a pipe
    ## reader waits (`TokenWaitChannels`). A process that holds the FIFO and
    ## waits on something else in the same `select` or `poll` reads as
    ## waiting too -- ninja does, while it wants no token -- which is why
    ## growth backs off (`GrowBackoff`). Blind when a thread of a holder
    ## sleeps where its wait channel cannot be read (`classifyWait`) at
    ## `UnknownWaitLooks` looks in a row over `UnknownWaitMillis`. Until
    ## then such a thread is not taken for a waiting reader, nor does it end
    ## the watch: a hidden reader waits on and reads the same at every look,
    ## while a thread caught on its way to sleep reads normally once the
    ## scheduler has dequeued it.
    if nowMillis >= watch.nextWalk:
      watch.walkTree()
      watch.walkEvery =
        if watch.holders.len > 0 or watch.blind: HolderRebuildMillis
        elif watch.nextWalk == 0: HolderRebuildMillis
        else: min(MaxHolderRebuildMillis, watch.walkEvery * 2)
      watch.nextWalk = nowMillis + watch.walkEvery
    elif not watch.blind:
      # The command itself is checked at every look, at the cost of one
      # `fd` directory: a command that becomes the jobserver client in
      # place (`sh -c '...; exec make'`) is seen at once, not at the next
      # walk.
      let root = $watch.commandPid
      var known = false
      for holder in watch.holders:
        if holder.pid == root: known = true
      if not known:
        case holdsFile(root, watch.device, watch.inode, watch.procRoot)
        of holdYes: watch.noteHolder(root)
        of holdUnreadable: watch.blind = true
        of holdNo: discard
    if watch.blind:
      return lookBlind
    var unknown: seq[string]
    var i = 0
    while i < watch.holders.len:
      var unknownHere: seq[string]
      let wait = holderWait(watch.holders[i].pid, watch.procRoot, unknownHere)
      if wait == waitNo:
        inc i
        continue
      # Only a holder that seems to wait is checked again, so the cost
      # between walks stays one `wchan` per holder thread.
      if not watch.stillHolds(watch.holders[i]):
        watch.holders.delete(i)
        continue
      if wait == waitOnPipe:
        # A reader is seen; hidden waits keep their count.
        return lookWaiting
      unknown.add unknownHere
      inc i
    # ASLEEP WHERE THE KERNEL WILL NOT SAY, LOOK AFTER LOOK: a reader could
    # be missed. A `0` at one look alone is no such sign: under load a
    # thread that has just set its sleeping state can stay queued for tens
    # of milliseconds or more, and `get_wchan` answers `0` for it
    # (`classifyWait`). Taken at once, such a reading turned narrowing off
    # for good in 2 to 5 of 20 runs of a nested-client case on a loaded
    # host.
    if watch.unknownWaits.noteLook(unknown, nowMillis):
      watch.blind = true
      return lookBlind
    lookNotWaiting

  proc tokenReaderWaiting*(commandPid: int; fifoPath: string): bool =
    ## One fresh look (`ReaderWatch`): whether a process of `commandPid`'s
    ## tree waits to read a token from `fifoPath`.
    var watch = initReaderWatch(commandPid, fifoPath)
    watch.look(0) == lookWaiting

when not defined(linux):
  type ReaderWatch = object
    ## Nothing to watch: no platform but Linux shows a waiting reader.
  proc initReaderWatch(commandPid: int; fifoPath: string; reaperPid = 0;
                       skipPids: seq[int] = @[]): ReaderWatch =
    discard

type
  ReaderEvidence* = enum
    ## What a bridge on this platform takes as a reader waiting for a token.
    evidenceNone           ## nothing: the bridge does not narrow itself
    evidenceObservedReader ## a reader seen waiting (`tokenReaderWaiting`)
    evidenceAllTokensOut   ## every token out of the FIFO, the reader unseen

const PlatformReaderEvidence* =
  when defined(linux): evidenceObservedReader
  elif defined(macosx): evidenceAllTokensOut
  else: evidenceNone

proc demandSeen*(evidence: ReaderEvidence; idle: int;
                 readerWaiting: bool): bool =
  ## Whether one look shows the command waiting for a token it cannot have:
  ## every token out of the FIFO (`idle` is 0) and, where a reader can be
  ## observed, one seen waiting. Asked to grow once it holds for a poll.
  case evidence
  of evidenceNone: false
  of evidenceObservedReader: idle == 0 and readerWaiting
  of evidenceAllTokensOut: idle == 0

const MaxGrowBackoffMillis* = 30_000
  ## The longest a bridge waits between grow requests whose tokens went
  ## unused.

type
  GrowBackoff* = object
    ## Spacing of grow requests. Demand is never certain -- macOS guesses
    ## it, and on Linux a reader seen waiting may want something else -- so
    ## a grow whose tokens go unused makes the next one wait. Times are
    ## milliseconds on any monotonic clock.
    waitMillis*: int ## the wait after the last unused grow; 0: none
    notBefore*: int64 ## the next grow may be asked from here on
    standing*: bool ## a grow was asked and none of its tokens taken yet
    inUseAtGrow*: int ## the tokens in use when it was asked

proc mayGrow*(backoff: GrowBackoff; nowMillis: int64): bool =
  ## Whether a grow may be asked now.
  nowMillis >= backoff.notBefore

proc noteGrow*(backoff: var GrowBackoff; inUse: int) =
  ## A grow was asked while the command held `inUse` tokens.
  backoff.standing = true
  backoff.inUseAtGrow = inUse

proc noteInUse*(backoff: var GrowBackoff; inUse: int) =
  ## The command holds `inUse` tokens now. More than it held when the grow
  ## standing was asked means it took one of the grow's: the demand was
  ## real, so the next grow waits for nothing. Merely holding tokens it
  ## already had does not count.
  if backoff.standing and inUse > backoff.inUseAtGrow:
    backoff.standing = false
    backoff.waitMillis = 0
    backoff.notBefore = 0

proc noteNarrowed*(backoff: var GrowBackoff; nowMillis: int64) =
  ## The bridge narrowed itself. With a grow standing, none of whose tokens
  ## was taken, the demand was not real: the next grow waits twice as long
  ## as the last (one poll the first time), at most `MaxGrowBackoffMillis`.
  if backoff.standing:
    backoff.standing = false
    backoff.waitMillis =
      if backoff.waitMillis == 0: ResizePollMillis
      else: min(backoff.waitMillis * 2, MaxGrowBackoffMillis)
    backoff.notBefore = nowMillis + backoff.waitMillis

type
  SelfNarrowing* = object
    ## The state of a bridge giving back width its command does not use
    ## (the module header's GIVING UNUSED WIDTH BACK). Times are
    ## milliseconds on a monotonic clock; -1 is "not since anything".
    enabled*: bool
    evidence*: ReaderEvidence
    minSlots*, preferredSlots*: int
    idleSince: int64 ## since when half the tokens sat unused
    waitingSince: int64 ## since when demand has been seen
    lastLook: int64 ## when the reader check last ran
    growAsked: bool ## a grow request stands since the last narrowing
    askedAt: int ## the target when that grow was asked
    grownTo: int ## the widest target seen since, above `askedAt`; 0: none
    clampedTo: int ## the target a narrowing was last clamped to; 0: none
    graceUntil: int64 ## no narrowing before this, after a grow was granted
    restoreTo: int
      ## The widest target in force just before one of the bridge's own
      ## narrowings, lowered to any target the daemon set below it since
      ## (`noteDaemonTarget`); 0 while it has never narrowed itself. A lost
      ## daemon gives the command back up to this (`widthAfterDaemonLost`).
    narrowedSinceGrow: bool
      ## The bridge has narrowed itself since it last asked to grow. Only
      ## its own narrowing lowers the width RunQuota grows the lease toward
      ## (the daemon's narrowing for a waiter does not), so only now can a
      ## grow request change anything (`growRequestsUseful`).
    backoff*: GrowBackoff
  DemandAction* = enum
    demandNone
    demandNarrow ## ask `narrowTo(slots)`
    demandGrow   ## ask `requestGrow(slots)`
  DemandStep* = object
    action*: DemandAction
    slots*: int
    requested*: bool ## a grow a nested client asked for, not one guessed

proc initSelfNarrowing*(minSlots, preferredSlots: int;
                        evidence: ReaderEvidence): SelfNarrowing =
  ## Narrowing state for a bridge of range `minSlots`..`preferredSlots`,
  ## enabled unless `evidence` is `evidenceNone`.
  SelfNarrowing(enabled: evidence != evidenceNone, evidence: evidence,
    minSlots: max(1, minSlots), preferredSlots: max(preferredSlots, minSlots),
    idleSince: -1, waitingSince: -1, lastLook: -1)

proc growGraceMillis*(backoff: GrowBackoff): int =
  ## How long the tokens of a grow granted now may sit unread before the
  ## bridge narrows them back: twice the backoff's current wait, at least
  ## one `ResizePollMillis` and at most `MaxGrowBackoffMillis`. So every grow
  ## whose tokens went unused doubles the next grace with the next wait.
  min(MaxGrowBackoffMillis, max(ResizePollMillis, 2 * backoff.waitMillis))

proc growRequestsUseful*(narrowing: SelfNarrowing; target: int): bool =
  ## Whether a nested client's request to grow could change anything, and
  ## so whether the bridge offers its grow-request FIFO
  ## (`openGrowRequests`) and acts on a request: narrowing itself is on,
  ## the target is below the preferred width, and the bridge has narrowed
  ## itself since it last asked to grow.
  ##
  ## RunQuota widens a resizable lease toward the width it was last asked
  ## to grow to whenever CPU is free (initially its preferred width), and
  ## only the lease's own `LeaseNarrow` lowers that width. So a bridge that
  ## never narrowed itself, or that asked to grow since -- whether that grow
  ## still waits, came back short of the preferred width (the budget is
  ## smaller), or was taken back for a waiter -- would ask for what its
  ## lease already grows toward, and every nested client short of tokens
  ## would wait two more polls for nothing.
  narrowing.enabled and narrowing.narrowedSinceGrow and
    target < narrowing.preferredSlots

proc decideDemand*(narrowing: var SelfNarrowing; tokens, idle, target: int;
                   nowMillis: int64;
                   readerWaiting: proc (): bool;
                   requested = false): DemandStep =
  ## One look at how the command uses its tokens, while the width held is
  ## the target (`tokens` served besides the implicit one, `idle` of them in
  ## the FIFO): narrow when at least half have sat unused for one
  ## `ResizePollMillis`, but not within a granted grow's grace
  ## (`growGraceMillis`); ask to grow when demand (`demandSeen`) has held
  ## that long, no grow stands, the target is below the preferred width and
  ## the backoff allows it. `readerWaiting` (the `/proc` walk) runs only then,
  ## and at most once per poll. A grow returned is taken as asked; a
  ## narrowing returned is settled by `noteNarrowAnswer`. A grow stands until
  ## the bridge narrows itself, or until it was granted and the target then
  ## fell back below what it reached (RunQuota narrowing lent width for a
  ## waiter). Nothing while `enabled` is off.
  ##
  ## `requested`: a nested supervising client asked for more tokens than
  ## were free (`takeGrowRequests`). That demand is CERTAIN, not guessed, so
  ## it is not held for a second look a poll later, and the backoff does not
  ## delay it: the bridge asks to grow at once, but only while such a
  ## request could change anything (`growRequestsUseful`: it narrowed
  ## itself since it last asked, and is below its preferred width). A
  ## client starts within a few polls whatever it got, so a rule that wants
  ## demand at two looks a poll apart never saw it at all.
  if not narrowing.enabled:
    return
  let poll = ResizePollMillis
  let inUse = max(0, tokens - idle)
  narrowing.backoff.noteInUse(inUse)
  if narrowing.clampedTo != 0 and target != narrowing.clampedTo:
    # The target left the value the daemon clamped a narrowing to. What
    # clamped it (the lease's sub-leases) may be gone by the time it is
    # back there, so a narrowing may be asked again then.
    narrowing.clampedTo = 0
  if narrowing.growAsked:
    if narrowing.grownTo == 0 or target >= narrowing.grownTo:
      # Not granted yet, or granted (possibly in steps): note how far.
      if target > narrowing.askedAt:
        if narrowing.grownTo == 0:
          # GRANTED: the grown tokens get a grace before they can be
          # narrowed back. A reader may take a token only when one of its
          # own jobs ends (ninja does), so one poll is far too short for an
          # edge of a second or more; the grace grows with the backoff,
          # from one poll to `MaxGrowBackoffMillis`.
          narrowing.graceUntil = nowMillis + growGraceMillis(narrowing.backoff)
        narrowing.grownTo = max(narrowing.grownTo, target)
    else:
      # THE GROW WAS GRANTED AND RUNQUOTA HAS TAKEN IT BACK (for a waiter):
      # it no longer stands, so the bridge may ask again when demand is
      # seen. A grow whose tokens went unused backs off as if the bridge
      # had narrowed itself, so a command that never takes them is not
      # widened and narrowed back every two polls.
      narrowing.growAsked = false
      narrowing.grownTo = 0
      narrowing.backoff.noteNarrowed(nowMillis)
  if requested and narrowing.growRequestsUseful(target):
    # Asking a grow ends `narrowedSinceGrow`, so a grow still waiting at the
    # daemon is never asked for twice.
    narrowing.idleSince = -1
    narrowing.waitingSince = -1
    narrowing.growAsked = true
    narrowing.narrowedSinceGrow = false
    narrowing.askedAt = target
    narrowing.grownTo = 0
    narrowing.backoff.noteGrow(inUse)
    return DemandStep(action: demandGrow, slots: narrowing.preferredSlots,
      requested: true)
  if nowMillis < narrowing.graceUntil:
    narrowing.idleSince = -1
  elif idleEnoughToNarrow(tokens, idle):
    if narrowing.idleSince < 0:
      narrowing.idleSince = nowMillis
    elif nowMillis - narrowing.idleSince >= poll:
      narrowing.idleSince = -1
      let wanted = narrowedSlots(narrowing.minSlots, tokens, idle)
      # Only ever lower: a narrowing at or above the target in force is not
      # a no-op to rely on (it may withdraw a standing grow request). And not
      # again while the target is the one the daemon clamped the last
      # narrowing to: it would answer the same. A target moved since (a
      # grow, or the daemon narrowing it) may be narrowed again.
      if wanted < target and target != narrowing.clampedTo:
        return DemandStep(action: demandNarrow, slots: wanted)
  else:
    narrowing.idleSince = -1
  if narrowing.growAsked or idle != 0 or
      target >= narrowing.preferredSlots or
      not narrowing.backoff.mayGrow(nowMillis):
    narrowing.waitingSince = -1
    return
  var waiting = false
  case narrowing.evidence
  of evidenceNone:
    return
  of evidenceAllTokensOut:
    waiting = demandSeen(evidenceAllTokensOut, idle, false)
  of evidenceObservedReader:
    if narrowing.lastLook >= 0 and nowMillis - narrowing.lastLook < poll:
      return # between looks, demand stands as last seen
    narrowing.lastLook = nowMillis
    waiting = demandSeen(evidenceObservedReader, idle, readerWaiting())
  if not waiting:
    narrowing.waitingSince = -1
  elif narrowing.waitingSince < 0:
    narrowing.waitingSince = nowMillis
  elif nowMillis - narrowing.waitingSince >= poll:
    narrowing.waitingSince = -1
    narrowing.growAsked = true
    narrowing.narrowedSinceGrow = false
    narrowing.askedAt = target
    narrowing.grownTo = 0
    narrowing.backoff.noteGrow(inUse)
    result = DemandStep(action: demandGrow, slots: narrowing.preferredSlots)

proc noteNarrowAnswer*(narrowing: var SelfNarrowing; asked, inForce: int;
                       nowMillis: int64; before = 0) =
  ## The daemon answered a narrowing to `asked`, from the target `before`,
  ## with the target `inForce`. A standing grow ends (and backs off, if its
  ## tokens went unused); a target clamped above what was asked is not asked
  ## for again.
  if inForce < before:
    narrowing.restoreTo = max(narrowing.restoreTo, before)
  narrowing.growAsked = false
  narrowing.grownTo = 0
  # Any narrowing answered, clamped or not, has lowered the width RunQuota
  # grows the lease toward: a grow request can bring it back.
  narrowing.narrowedSinceGrow = true
  narrowing.backoff.noteNarrowed(nowMillis)
  if inForce > asked:
    narrowing.clampedTo = inForce

proc noteDaemonTarget*(narrowing: var SelfNarrowing; before, after: int) =
  ## The daemon moved the target from `before` to `after` on its own (the
  ## answer to a report, not to one of the bridge's narrowings). A target
  ## it LOWERED is one a lost daemon must leave in force
  ## (`widthAfterDaemonLost`), even after a narrowing of the bridge's own
  ## and a grow back: what is restored is at most that target. A target it
  ## raised changes nothing to restore.
  if after < before and narrowing.restoreTo > after:
    narrowing.restoreTo = after

proc widthAfterDaemonLost*(narrowing: SelfNarrowing;
                           target, grantedSlots: int): int =
  ## The target a bridge follows once its daemon is lost. Only tokens the
  ## bridge withheld by narrowing ITSELF go back to the command: a lost
  ## daemon can never grow it back, and a narrowed make would stay at its
  ## minimum for the rest of its run. A target the daemon set by its own
  ## narrowing (for a waiter, against a daemon too old for client
  ## narrowing, or with self-narrowing off) is kept, as a bridge without
  ## self-narrowing keeps it. Never above the grant.
  if narrowing.restoreTo > target:
    min(grantedSlots, narrowing.restoreTo)
  else:
    target

proc readerEvidenceFor(): ReaderEvidence =
  ## The platform's evidence, or `evidenceAllTokensOut` on Linux when
  ## `GuessDemandTestVar` is "1", so a test can drive the macOS rule there.
  result = PlatformReaderEvidence
  if getEnv(GuessDemandTestVar) == "1" and
      result == evidenceObservedReader:
    say("runquota jobserver: test knob " & GuessDemandTestVar & "=1 applied")
    result = evidenceAllTokensOut

proc daemonMinorForNarrowing(client: RunQuotaClient): uint16 =
  ## The daemon's protocol minor, or `AssumeDaemonMinorTestVar` when that is
  ## set and lower.
  result = client.capabilities.protocolMinor
  let assumed = getEnv(AssumeDaemonMinorTestVar)
  if assumed.len > 0:
    try:
      let minor = parseInt(assumed)
      if minor >= 0 and minor < int(result):
        say("runquota jobserver: test knob " & AssumeDaemonMinorTestVar &
          "=" & assumed & " applied")
        result = uint16(minor)
    except ValueError:
      discard

proc selfNarrowingFor(client: RunQuotaClient; options: JobserverOptions;
                      preferredSlots: int): SelfNarrowing =
  ## Whether and how a resizable HOST lease's bridge narrows itself. Off
  ## against a daemon older than client-initiated narrowing, and where a
  ## waiting reader cannot be observed; said once, under `--verbose`.
  let minor = client.daemonMinorForNarrowing()
  if minor < ClientNarrowMinor:
    if options.verbose:
      say("runquota jobserver: the daemon (protocol minor " & $minor &
        ") predates client-initiated narrowing; the lease keeps its " &
        "target until the daemon narrows it")
    return initSelfNarrowing(options.minWidth, preferredSlots, evidenceNone)
  let evidence = readerEvidenceFor()
  if evidence == evidenceNone and options.verbose:
    say("runquota jobserver: a reader waiting for a token cannot be " &
      "observed on this platform; the lease keeps its target until the " &
      "daemon narrows it")
  initSelfNarrowing(options.minWidth, preferredSlots, evidence)

proc monoMillis(at: MonoTime): int64 =
  ## `at` in milliseconds, for `SelfNarrowing`.
  at.ticks div 1_000_000

when defined(posix):
  proc followDemand(narrowing: var SelfNarrowing; lease: var RunQuotaLease;
                    fifo: var JobserverFifo; watch: var ReaderWatch;
                    target: var int; verbose: bool; now: MonoTime;
                    requested: bool) =
    ## `decideDemand` over the FIFO, and the request it asks for.
    ## `requested`: a nested client asked to grow this turn
    ## (`growRequestsThisTurn`). Raises the client's transport errors, as
    ## `reportResized` does. A narrowing gives back CPU only: the memory
    ## reserved at the grant stays charged.
    let tokens = fifo.served
    let idle = fifo.idleTokens()
    let nowMillis = monoMillis(now)
    var blind = false
    let watched = addr watch
    let step = narrowing.decideDemand(tokens, idle, target, nowMillis,
      proc (): bool =
      when defined(linux):
        let seen = watched[].look(nowMillis)
        if seen == lookBlind: blind = true
        seen == lookWaiting
      else: false,
      requested)
    if blind:
      # A READER THAT CANNOT BE SEEN MAY BE WAITING: the command's tree
      # cannot be read (no `children` files, or a process whose descriptors
      # are hidden), so demand is unknown. The bridge stops narrowing and
      # asks for its preferred width back, as a bridge that never narrowed
      # itself would hold it.
      narrowing.enabled = false
      if verbose:
        say("runquota jobserver: the command's processes cannot all be " &
          "read in /proc, so a reader waiting for a token could be missed; " &
          "no longer narrowing the lease")
      if target < narrowing.preferredSlots:
        let answer = lease.requestGrow(
          milliCpu(uint32(narrowing.preferredSlots) * 1000'u32))
        target = slotsForTarget(answer.cpuTargetMilli)
      return
    case step.action
    of demandNone:
      discard
    of demandNarrow:
      # THE IDLE TOKENS ARE TAKEN OUT FIRST, THEN THE TARGET LOWERED to what
      # is still served (`narrowIdleOut`): nothing withheld, nothing asked.
      let leaseRef = addr lease
      let outcome = fifo.narrowIdleOut(target, step.slots,
        proc (asked: int): int =
        slotsForTarget(leaseRef[].narrowTo(
          milliCpu(uint32(asked) * 1000'u32)).cpuTargetMilli))
      if outcome.asked == 0:
        return
      narrowing.noteNarrowAnswer(outcome.asked, outcome.inForce, nowMillis,
        before = target)
      if verbose:
        say("runquota jobserver: lease " & $lease.id.value & " narrowed " &
          "itself to " & $outcome.inForce & " (" & $outcome.withheld &
          " of " & $tokens & " tokens unused)")
      target = outcome.inForce
    of demandGrow:
      let answer = lease.requestGrow(milliCpu(uint32(step.slots) * 1000'u32))
      let inForce = slotsForTarget(answer.cpuTargetMilli)
      if verbose:
        say("runquota jobserver: lease " & $lease.id.value & " asked to " &
          "grow to " & $step.slots &
          (if step.requested: " (a nested client asked for tokens)"
            else: " (every token out, a reader waiting)") &
          "; target " & $inForce)
      target = inForce

  proc followLeaseWidth(child: var LaunchedProcess; lease: var RunQuotaLease;
                        fifo: var JobserverFifo; grantedSlots: int;
                        verbose: bool; job: var JobControl;
                        guard: var GroupGuard;
                        narrowing: var SelfNarrowing; reaperPid = 0) =
    ## `reaperPid`: this bridge, when it is the reaper of what its command
    ## orphans, else 0 (`ReaderWatch`).
    ##
    ## While the command runs, keep the tokens in circulation equal to the
    ## lease's target: report the width held (`LeaseResized`) every
    ## `ResizePollMillis` and whenever it changes, and follow each answer.
    ## Widening writes the extra tokens at once; narrowing keeps tokens the
    ## command returns until the width is down to the target. Returns when
    ## the command has exited; `waitForCompletion` then reads its status.
    var target = grantedSlots
    var lastReported = -1
    var nextReport = getMonoTime()
    var daemonLost = false
    var watch = initReaderWatch(int(child.info.processId), fifo.path,
      reaperPid, skipPids = (if guard.pid > 0: @[int(guard.pid)] else: @[]))
    while not child.pollCompletion():
      # A stopped command returns no tokens and the width it holds stays
      # reported: the job, and its lease, still exist.
      jobTurn(child, job, guard)
      # A lost daemon can neither narrow the lease nor grow it back, so the
      # tokens the bridge withheld by narrowing ITSELF go back to the
      # command, up to the width it was granted. A target the daemon
      # narrowed is kept, as a bridge that never narrows itself keeps it.
      if daemonLost:
        target = narrowing.widthAfterDaemonLost(target, grantedSlots)
      let held = fifo.served + 1
      if held < target:
        discard fifo.issueTokens(target - held)
      elif held > target:
        discard fifo.withholdTokens(held - target, OwedPollMillis)
      # NESTED CLIENTS MAY ASK THIS BRIDGE TO GROW only while that could
      # change anything (`growRequestsUseful`): it narrowed itself since it
      # last asked to grow, and its target is below its preferred width.
      # Otherwise there is no grow-request FIFO, and a client that could not
      # collect its width starts at once with what it got.
      let offerGrow = not daemonLost and narrowing.growRequestsUseful(target)
      if offerGrow and not fifo.growOpen:
        discard fifo.openGrowRequests()
      elif not offerGrow and fifo.growOpen:
        fifo.closeGrowRequests()
      let now = getMonoTime()
      let settled = fifo.served + 1 == target
      let requested = fifo.growRequestsThisTurn(settled)
      if narrowing.enabled and not daemonLost and settled:
        try:
          narrowing.followDemand(lease, fifo, watch, target, verbose, now,
            requested)
        except RunQuotaClientError as failure:
          # Refused (or the connection is gone, which the report below
          # finds too): stop narrowing and keep following the daemon's
          # target, as a bridge that never narrowed itself does.
          narrowing.enabled = false
          if verbose:
            say("runquota jobserver: cannot resize the lease (" &
              failure.msg & "); no longer narrowing it")
        except OSError, IOError:
          # As for a report below, and said the same way: the daemon went
          # away, so the command keeps (or gets back) its width and finishes.
          let failure = getCurrentException()
          daemonLost = true
          if verbose:
            say("runquota jobserver: cannot report the width (" &
              failure.msg & "); keeping " & $(fifo.served + 1))
        # A narrowing just set reads its idle tokens back at once, so the
        # report below already gives the slots back; one clamped or refused
        # gets what it took out put back.
        fifo.settleTokens(target)
      let width = fifo.served + 1
      if not daemonLost and (width != lastReported or now >= nextReport):
        try:
          let answer = lease.reportResized(milliCpu(uint32(width) * 1000'u32))
          let wanted = slotsForTarget(answer.cpuTargetMilli)
          if verbose and wanted != target:
            say("runquota jobserver: lease " & $lease.id.value &
              " target " & $wanted & " (holding " & $width & ")")
          # A target the daemon lowered stays in force if it is lost later.
          narrowing.noteDaemonTarget(before = target, after = wanted)
          target = wanted
          lastReported = width
        except RunQuotaClientError, OSError, IOError:
          # The daemon went away: keep the width held, as a lease of fixed
          # width would, and let the command finish. Every transport error
          # means that: a client error, and the socket's own (a write into
          # a connection the daemon closed fails with EPIPE, which std/net
          # raises as an OSError).
          let failure = getCurrentException()
          daemonLost = true
          if verbose:
            say("runquota jobserver: cannot report the width (" &
              failure.msg & "); keeping " & $width)
        nextReport = now + initDuration(milliseconds = ResizePollMillis)
      if fifo.served + 1 <= target:
        sleep(OwedPollMillis * 4)
    # The command has ended: no client is left to ask for a grow.
    fifo.closeGrowRequests()

when defined(windows):
  proc followLeaseWidth(child: var LaunchedProcess; lease: var RunQuotaLease;
                        sem: var JobserverSemaphore; grantedSlots: int;
                        verbose: bool) =
    ## The Windows sibling of the FIFO `followLeaseWidth`: identical loop over
    ## the semaphore. Keep the tokens in circulation equal to the lease's
    ## target, report the width held (`LeaseResized`) every `ResizePollMillis`
    ## and whenever it changes, and follow each answer -- widening releases the
    ## extra tokens at once, narrowing keeps the tokens the command returns.
    var target = grantedSlots
    var lastReported = -1
    var nextReport = getMonoTime()
    var daemonLost = false
    while not child.pollCompletion():
      let held = sem.served + 1
      if held < target:
        discard sem.issueTokens(target - held)
      elif held > target:
        discard sem.withholdTokens(held - target, OwedPollMillis)
      let now = getMonoTime()
      let width = sem.served + 1
      if not daemonLost and (width != lastReported or now >= nextReport):
        try:
          let answer = lease.reportResized(milliCpu(uint32(width) * 1000'u32))
          let wanted = slotsForTarget(answer.cpuTargetMilli)
          if verbose and wanted != target:
            say("runquota jobserver: lease " & $lease.id.value &
              " target " & $wanted & " (holding " & $width & ")")
          target = wanted
          lastReported = width
        except RunQuotaClientError as failure:
          daemonLost = true
          if verbose:
            say("runquota jobserver: cannot report the width (" &
              failure.msg & "); keeping " & $width)
        nextReport = now + initDuration(milliseconds = ResizePollMillis)
      if sem.served + 1 <= target:
        sleep(OwedPollMillis * 4)

proc runJobserverVerb(args: seq[string];
                      describeFailure: proc(message: string;
                        last: Diagnostic): string;
                      clientVersion: string;
                      death: var MirroredDeath): int =
  ## The `jobserver` verb, but for the death by a mirrored signal, which
  ## `runJobserver` carries out once everything here (the jobserver, the
  ## daemon connection) is closed. Sets `death` to it, or leaves it empty.
  var options: JobserverOptions
  var error = ""
  if not parseJobserverArgs(args, options, error):
    say("runquota jobserver: " & error)
    return 2
  let capRefusal = memoryCapEnvRefusal()
  if capRefusal.len > 0:
    say("runquota jobserver: " & capRefusal)
    return 2
  var removed: seq[string] = @[]
  let command = stripWidthFlags(options.command, removed)
  if removed.len > 0 and options.verbose:
    say("runquota jobserver: removed " & removed.join(" ") &
      " from the command line: an explicit width overrides the jobserver")

  when defined(posix):
    let inherited = inheritedJobserver()
    if inherited.fifo.len > 0:
      if options.verbose:
        say("runquota jobserver: joining the jobserver at " &
          getEnv(JobserverFifoEnvVar))
      return execInPlace(command)
    if inherited.nearer:
      # INSIDE A BRIDGE'S TREE, UNDER A NEARER JOBSERVER (a sub-make run
      # with its own `-jN`): this process's implicit token is that
      # jobserver's, and the bridge's whole width is out as tokens. The
      # command runs on the implicit token, `MAKEFLAGS` still naming the
      # nearer jobserver, as a recursive make joins its parent's. Asking the
      # host from here would wait behind the bridge for ever.
      if options.verbose:
        say("runquota jobserver: inside a jobserver bridge, under a " &
          "nearer jobserver: running the command on the implicit token")
      return execInPlace(command)

    let statsKey =
      if options.statsKey.len > 0: options.statsKey
      else: deriveStatsKey(command, getCurrentDir())

    var client: RunQuotaClient
    var failure: ConnectFailure
    if not tryConnectDefault(client, failure):
      let fallback = unleasedFallback("runquota jobserver", failure)
      if fallback.message.len > 0:
        say(fallback.message)
      elif options.verbose:
        say("runquota jobserver: no daemon reached (" &
          failureReason(failure) & "); running the command unchanged")
      if not fallback.run:
        return StrictRefusalExitCode
      return runUnbridged(command)
    defer: client.close()
    block:
      let attestedNotice = client.attestationNotice("runquota jobserver")
      if attestedNotice.len > 0 and (options.verbose or strictRequested()):
        say(attestedNotice)

    var session: RunQuotaSession
    var lease: RunQuotaLease
    var resizable = false
    var preferredSlots = 0
    var pressure: SingleCommandPressure
    let notice = newQueueNotice(isatty(STDERR_FILENO) != 0)
    try:
      session = client.registerSession("runquota jobserver", clientVersion,
        options.project, options.entryPoint)
      # Build-wait pressure: the queue wait, reported at the grant
      # (`pressure-reports`, off by default).
      pressure = startSingleCommandPressure()
      pressure.noteRequested()
      var implicitOnly = false
      if not acquireBridgeLease(session, client, options, statsKey,
          describeFailure, lease, resizable, preferredSlots, error,
          implicitOnly, notice):
        if implicitOnly:
          say("runquota jobserver: " & error)
          session.closeSession()
          client.close()
          return execInPlace(command)
        say("runquota jobserver: " & error)
        return 1
      pressure.reportGranted(session)
    except RunQuotaClientError as failure:
      say("runquota jobserver: " &
        describeFailure(failure.msg, client.lastDiagnostic))
      return 1

    let slots = lease.slotsOf()
    let granted = notice.grantedText(slots)
    if granted.len > 0:
      say(granted)
    var fifo: JobserverFifo
    try:
      fifo = openJobserverFifo(tokensForSlots(slots))
    except OSError as failure:
      say("runquota jobserver: " & failure.msg)
      try:
        lease.release()
        session.closeSession()
      except RunQuotaClientError:
        discard
      return 1
    defer: fifo.closeJobserverFifo()

    let makeflags = bridgeMakeflags(getEnv("MAKEFLAGS"), slots, fifo.path)
    let env = @["MAKEFLAGS=" & makeflags, "CARGO_MAKEFLAGS=" & makeflags,
      JobserverFifoEnvVar & "=" & fifo.path,
      JobserverTreeEnvVar & "=" & treeWith(getEnv(JobserverTreeEnvVar),
        fifo.path),
      WidthEnvVar & "=" & $slots, StatsKeyEnvVar & "=" & statsKey,
      # The bridge's own lease, for a nested `runquota run` or `acquire`
        # that joins it to report under; never `RUNQUOTA_PARENT_LEASE`
        # (removed below), since the bridge's width is out as tokens.
      BridgeLeaseEnvVar & "=" & lease.parentLeaseValue()]
    if options.verbose:
      say("runquota jobserver: lease " & $lease.id.value &
        " width " & $slots & ", " & $fifo.served & " tokens at " & fifo.path &
        ": " & command.join(" "))

    var code = 0
    var ran = false
    # JOB CONTROL ONLY FOR A GROUP LEADER (`leadsItsGroup`). A leader gives
    # its command a group of its own, hands it the terminal, follows its
    # terminal stops and runs a guard; otherwise the command shares the
    # bridge's group, and what is left of it is ended by pid: on Linux below
    # this process, which becomes its orphans' reaper for that; on macOS
    # also wherever launchd adopted it, recognised by the FIFO path in its
    # environment (`markLeftovers`).
    #
    # A BRIDGE ALREADY ORPHANED DOES NO JOB CONTROL. When its own group is
    # orphaned as it starts (a script made it a job and has exited, or it
    # leads a session of its own), nothing could continue a stop of that
    # group, and the kernel refuses its members the terminal (EIO) rather
    # than stopping them. A command in a group of its own would instead be
    # stopped, since the bridge, its parent, sits outside that group in the
    # same session. So the command stays in the bridge's group, where the
    # kernel treats it exactly as it would alone.
    let leads = leadsItsGroup()
    let sessionTerminal = if leads: openControllingTerminal() else: cint(-1)
    let orphanedAtStart = sessionTerminal >= 0 and ownGroupOrphaned()
    let leader = leads and not orphanedAtStart
    if orphanedAtStart:
      discard posix.close(sessionTerminal)
      if options.verbose:
        say("runquota jobserver: this job's process group is orphaned; " &
          "the command runs in it, with no job control")
    let terminal = if leader: sessionTerminal else: cint(-1)
    defer:
      if terminal >= 0: discard posix.close(terminal)
    # The reaper of what the command orphans, outside job control: its
    # leftovers stay below it (`endDescendants`), and a jobserver client
    # that left the command's tree by a double fork is still seen waiting.
    let subreaper = not leader and becomeSubreaper()
    var guard = noGroupGuard()
    defer: guard.standDown()
    var job = JobControl(leader: leader, terminal: terminal)
    defer: removeJobSignals()
    var child: LaunchedProcess
    var launched = false
    var mark: LeftoverMark
    try:
      lease.markStarting()
      var spec = commandSpec(command, env = env, stdio = inheritStdio,
        createProcessGroup = leader)
      # The bridge's whole width is out as tokens: a sub-lease of its lease
      # would count the same slots twice (see the module header).
      spec.unsetEnv = @[ParentLeaseEnvVar, ParentCpuMilliEnvVar,
        ParentMemoryBytesEnvVar]
      # Below admission: the tree runs in its session group's cgroup where
      # this host allows it; a bridge inside a parent lease's tree stays
      # where its parent put it (`runquota_exec.treePlacement`).
      let cgroupRoot = launcherCgroupRoot()
      let placement = session.treePlacement(lease, root = cgroupRoot,
        jobPriorityOn = launcherJobPriorityOn(),
        qosOn = launcherQosOn())
      spec.applyPlacement(placement)
      # The memory cap, as `runquota run` applies it; a bridge inside a
      # parent lease's tree applies none (its parent's cap covers it).
      let capMode = launcherMemoryCapMode(options.statsKey.len > 0,
        cgroupRoot)
      let memoryCap = resolveMemoryCap(lease.memoryCap, capMode.mode,
        memoryCapFromEnvironment(),
        nested = parentLeaseFromEnvironment().isSome,
        modeReason = capMode.reason)
      spec.applyMemoryCap(memoryCap)
      try:
        child = launchProcess(spec)
        child.beforeReap = endJobForwarding
        launched = true
      except CatchableError as failure:
        lease.finish(outcome = launchFailed())
        lease.release()
        session.closeSession()
        say("runquota jobserver: cannot start " & command[0] &
          ": " & failure.msg)
        return 127
      if options.verbose:
        say("runquota jobserver: " &
          placement.placementNote(child.info))
      let capNote = memoryCap.memoryCapNotEnforced(child.info)
      if capNote.len > 0:
        say("runquota jobserver: " & capNote)
      job.command = Pid(child.info.processId)
      if leader:
        job.group = Pid(child.processGroupId)
        # Before anything that can block: from here a kill of the bridge
        # ends the command's group too. (The guard is a fork of the bridge,
        # so it shows as a second `runquota jobserver` in the command's
        # group.)
        if getEnv(GuardFailureTestVar) == "1":
          say("runquota jobserver: test knob " &
            GuardFailureTestVar & "=1 applied: no guard process")
        else:
          guard = startGroupGuard(int(job.group), LeftoverGraceMillis)
        installForwarding(-cint(job.group), keyboard = true)
        if terminal >= 0:
          installJobSignals()
        job.handed = handTerminalTo(terminal, job.group)
      else:
        installForwarding(cint(child.info.processId), keyboard = false)
        # The FIFO path is in a fresh 0700 `mkdtemp` directory that exists
        # until this bridge removes it, so no process outside the command's
        # tree can carry this entry.
        mark = markLeftovers(int(child.info.processId), JobserverTreeEnvVar,
          treeItem(fifo.path))
      let markDelay = testMarkRunningDelayMillis()
      if markDelay > 0:
        say("runquota jobserver: test knob " &
          MarkRunningDelayTestVar & "=" & $markDelay & " applied")
        sleep(markDelay)
      lease.markRunning(childProcessId = child.info.processId,
        processGroupId = child.info.processGroupId,
        witnessPath = child.info.witnessPath)
      if resizable:
        var narrowing = selfNarrowingFor(client, options, preferredSlots)
        followLeaseWidth(child, lease, fifo, slots, options.verbose, job,
          guard, narrowing, reaperPid = (if subreaper: int(getpid()) else: 0))
      else:
        superviseCommand(child, job, guard)
      let completion = child.waitForCompletion()
      launched = false
      removeJobSignals()
      job.leaveCommandGroup()
      let heldTerminal = job.handed
      if job.handed:
        takeTerminalBack(terminal, job.group)
        job.handed = false
      # The command's verdict, settled before anything that talks to the
      # daemon: a daemon lost at the finish must not change it.
      code = exitCodeOf(completion)
      ran = true
      # Whether the whole group was interrupted -- asked only where it can
      # matter: the command held the terminal, died by an interrupt, and
      # the bridge did not receive (and forward) that interrupt itself --
      # and before the guard, a member of the group, is retired so the
      # leftovers can be ended.
      let deathSignal = cint(completion.signal)
      let groupInterrupted = heldTerminal and completion.signaled and
        deathSignal in [SIGINT, SIGQUIT] and
        not receivedItself(deathSignal) and
        guard.reportedSince(deathSignal, getMonoTime() -
          initDuration(milliseconds = InterruptFreshnessMillis),
          WitnessWaitMillis)
      guard.standDown()
      death = mirroredDeath(completion, heldTerminal, groupInterrupted,
        receivedItself(deathSignal))
      let leftovers =
        if leader: endLeftovers(job.group)
        else: endDescendants(LeftoverGraceMillis, mark)
      removeForwarding()
      child.close()
      let returned = fifo.drainTokens()
      if options.verbose:
        say("runquota jobserver: returned " & $returned & " of " &
          $fifo.served & " tokens" &
          (if leftovers: "; ended what the command left in its group" else: ""))
      # The FIFO goes before the finish and the release, in the order the
      # specification gives: nothing may find it once the slots are back.
      fifo.closeJobserverFifo()
      let outcome = finishOutcome(completion)
      let capBlock = completion.finishMemoryCap(memoryCap)
      unstoppableWrites:
        printMemoryCapReport(memoryCapReport(command.join(" "), statsKey,
          lease.memoryCap, capBlock, killed = outcome.kind == lfCapExceeded,
        killBytes = memoryCap.warnFirstKillBytes))
        if completion.leafCpuProblem.len > 0:
          say("runquota jobserver: " & completion.leafCpuNote())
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
      # The command already ran (or never started); losing the daemon at the
      # end must not change its verdict: `code` and `death` were settled as
      # soon as it ended. A daemon that went away can surface as a client
      # error or as the socket's own (a write into a closed connection:
      # EPIPE), so both are handled here.
      say("runquota jobserver: " &
        (if failure of RunQuotaClientError:
          describeFailure(failure.msg, client.lastDiagnostic)
        else: failure.msg))
      if not ran: code = 1
      if launched:
        # Lost while the command still runs (marking it running failed):
        # nothing would hold its lease or end it, so the terminal comes
        # back and the command is ended as its leftovers would be.
        removeJobSignals()
        job.leaveCommandGroup()
        if job.handed:
          takeTerminalBack(terminal, job.group)
        guard.standDown()
        if leader:
          discard endLeftovers(job.group)
        else:
          discard kill(Pid(child.info.processId), SIGTERM)
          discard endDescendants(LeftoverGraceMillis, mark)
        removeForwarding()
        discard child.waitForCompletion()
        child.close()
    code
  elif defined(windows):
    discard death
    if joinsInheritedBridgeWindows(getEnv("MAKEFLAGS"),
        getEnv(JobserverSemaphoreEnvVar)):
      if options.verbose:
        say("runquota jobserver: joining the jobserver at " &
          getEnv(JobserverSemaphoreEnvVar))
      # POSIX replaces this process with the command (`execvp`) so there is no
      # extra layer; Windows has no such primitive, so the command runs as a
      # normal child and this process exits with its exact status. One more
      # process in the tree, but the OBSERVABLE behaviour is identical: no new
      # lease is taken and the inherited semaphore (named in `MAKEFLAGS`) is
      # the one used.
      return runUnbridged(command)

    let statsKey =
      if options.statsKey.len > 0: options.statsKey
      else: deriveStatsKey(command, getCurrentDir())

    var client: RunQuotaClient
    var failure: ConnectFailure
    if not tryConnectDefault(client, failure):
      let fallback = unleasedFallback("runquota jobserver", failure)
      if fallback.message.len > 0:
        say(fallback.message)
      elif options.verbose:
        say("runquota jobserver: no daemon reached (" &
          failureReason(failure) & "); running the command unchanged")
      if not fallback.run:
        return StrictRefusalExitCode
      return runUnbridged(command)
    defer: client.close()
    block:
      let attestedNotice = client.attestationNotice("runquota jobserver")
      if attestedNotice.len > 0 and (options.verbose or strictRequested()):
        say(attestedNotice)

    var session: RunQuotaSession
    var lease: RunQuotaLease
    var resizable = false
    var preferredSlots = 0
    var pressure: SingleCommandPressure
    let notice = newQueueNotice(stderrIsConsole())
    try:
      session = client.registerSession("runquota jobserver", clientVersion,
        options.project, options.entryPoint)
      pressure = startSingleCommandPressure()
      pressure.noteRequested()
      var implicitOnly = false
      if not acquireBridgeLease(session, client, options, statsKey,
          describeFailure, lease, resizable, preferredSlots, error,
          implicitOnly, notice):
        say("runquota jobserver: " & error)
        return 1
      pressure.reportGranted(session)
    except RunQuotaClientError as failure:
      say("runquota jobserver: " &
        describeFailure(failure.msg, client.lastDiagnostic))
      return 1

    let slots = lease.slotsOf()
    let granted = notice.grantedText(slots)
    if granted.len > 0:
      say(granted)
    var sem: JobserverSemaphore
    try:
      sem = openJobserverSemaphore(tokensForSlots(slots))
    except OSError as failure:
      say("runquota jobserver: " & failure.msg)
      try:
        lease.release()
        session.closeSession()
      except RunQuotaClientError:
        discard
      return 1
    defer: sem.closeJobserverSemaphore()

    let makeflags = bridgeMakeflagsWindows(getEnv("MAKEFLAGS"), slots, sem.name)
    let env = @["MAKEFLAGS=" & makeflags, "CARGO_MAKEFLAGS=" & makeflags,
      JobserverSemaphoreEnvVar & "=" & sem.name,
      WidthEnvVar & "=" & $slots, StatsKeyEnvVar & "=" & statsKey,
      # The bridge's own lease, for a nested `runquota run` or `acquire`
        # that joins it to report under; never `RUNQUOTA_PARENT_LEASE`
        # (removed below), since the bridge's width is out as tokens.
      BridgeLeaseEnvVar & "=" & lease.parentLeaseValue()]
    if options.verbose:
      say("runquota jobserver: lease " & $lease.id.value &
        " width " & $slots & ", " & $sem.served & " tokens via semaphore " &
        sem.name & ": " & command.join(" "))

    var code = 0
    var ran = false
    try:
      lease.markStarting()
      # Windows `CreateProcess` without `CREATE_NEW_CONSOLE` /
      # `CREATE_NEW_PROCESS_GROUP` already shares the parent's console, so the
      # command reaches the terminal with no explicit handoff (the POSIX
      # `handTerminalTo` has nothing to do here). There is likewise no
      # process-group signal forwarding: Windows has no SIGTERM/SIGINT to a
      # group to forward, and a console Ctrl+C already reaches the shared
      # console's processes, so there is no reasonable equivalent to wire up.
      var spec = commandSpec(command, env = env, stdio = inheritStdio,
        createProcessGroup = false)
      # The bridge's whole width is out as tokens: a sub-lease of its lease
      # would count the same slots twice (see the module header).
      spec.unsetEnv = @[ParentLeaseEnvVar, ParentCpuMilliEnvVar,
        ParentMemoryBytesEnvVar]
      # No cgroups on Windows: the root only says placement is off.
      let capMode = launcherMemoryCapMode(options.statsKey.len > 0,
        launcherCgroupRoot())
      let memoryCap = resolveMemoryCap(lease.memoryCap, capMode.mode,
        memoryCapFromEnvironment(),
        nested = parentLeaseFromEnvironment().isSome,
        modeReason = capMode.reason)
      spec.applyMemoryCap(memoryCap)
      var child: LaunchedProcess
      try:
        child = launchProcess(spec)
      except CatchableError as failure:
        lease.finish(outcome = launchFailed())
        lease.release()
        session.closeSession()
        say("runquota jobserver: cannot start " & command[0] &
          ": " & failure.msg)
        return 127
      let capNote = memoryCap.memoryCapNotEnforced(child.info)
      if capNote.len > 0:
        say("runquota jobserver: " & capNote)
      try:
        lease.markRunning(childProcessId = child.info.processId,
          processGroupId = child.info.processGroupId,
          witnessPath = child.info.witnessPath)
      except CatchableError:
        # Lost before the command was reported running: nothing would hold
        # its lease or end it, so it is ended here, as on POSIX (the whole
        # Job Object), and the semaphore goes with it.
        child.endChildOfUnansweredLease()
        discard endJobLeftovers(child)
        child.close()
        sem.closeJobserverSemaphore()
        raise
      if resizable:
        followLeaseWidth(child, lease, sem, slots, options.verbose)
      let completion = child.waitForCompletion()
      # What the command left running in its Job Object is ended before the
      # tokens go back, as on POSIX.
      let leftovers = endJobLeftovers(child)
      child.close()
      let returned = sem.drainTokens()
      if options.verbose:
        say("runquota jobserver: returned " & $returned & " of " &
          $sem.served & " tokens" &
          (if leftovers: "; ended what the command left in its job" else: ""))
      # The semaphore handle goes before the finish and the release, in the
      # order the specification gives: nothing may find it once the slots are
      # back.
      sem.closeJobserverSemaphore()
      let outcome = finishOutcome(completion)
      let capBlock = completion.finishMemoryCap(memoryCap)
      printMemoryCapReport(memoryCapReport(command.join(" "), statsKey,
        lease.memoryCap, capBlock, killed = outcome.kind == lfCapExceeded,
        killBytes = memoryCap.warnFirstKillBytes))
      lease.finish(outcome = outcome,
        peakMemoryBytes = completion.peakResidentMemoryBytes,
        processCount = completion.processCount,
        totals = completion.totals,
        cpuProfile = completion.cpuProfile,
        sizing = completion.finishSizing(),
        memoryCap = capBlock,
        partialTree = completion.figuresCoverPartOfTree(),
        memoryFigures = completion.finishMemoryFigures())
      code = exitCodeOf(completion)
      ran = true
      lease.release()
      pressure.reportEnded(session)
      session.closeSession()
    except RunQuotaClientError as failure:
      say("runquota jobserver: " &
        describeFailure(failure.msg, client.lastDiagnostic))
      if not ran: code = 1
    code
  else:
    say("runquota jobserver: not available on this platform " &
      "yet (the named-semaphore jobserver has not shipped)")
    return 2

proc runJobserver*(args: seq[string];
                   describeFailure: proc(message: string;
                     last: Diagnostic): string;
                   clientVersion: string): int =
  ## The `jobserver` verb. On POSIX, a command that died by SIGINT, SIGTERM,
  ## SIGHUP or SIGQUIT is mirrored here, after the lease is released and
  ## everything the verb opened is closed: the bridge dies by the same
  ## signal. Returns its exit status otherwise.
  var death: MirroredDeath
  result = runJobserverVerb(args, describeFailure, clientVersion, death)
  when defined(posix):
    if death.signal != 0:
      dieBySignal(death)
