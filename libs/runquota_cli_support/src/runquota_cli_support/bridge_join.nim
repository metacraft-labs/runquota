## A supervising client (`runquota run`, `runquota acquire`) started inside a
## `runquota jobserver` bridge's tree JOINS the bridge instead of asking the
## host for a lease.
##
## WHY. A bridge hands its whole width out as jobserver tokens and removes
## `RUNQUOTA_PARENT_LEASE` from its command's environment. A client in its
## tree that asked the host would, when the bridge holds the budget, wait
## behind its own ancestor for ever (hold and wait); when it did not, the
## same slots would be counted twice. A recursive make in the same place
## takes tokens from the jobserver it inherited, and so does this.
##
## HOW, in order (`runInsideBridge`):
##
## 1. The width. The client holds one implicit token, as every jobserver
##    client does (its parent in the bridge's tree started it with one), and
##    that is its minimum here, whatever MIN it was given.
##    - It takes further tokens ONLY WHEN IT PASSES THE WIDTH TO ITS COMMAND
##      EXPLICITLY (`explicitWidth`: `run`'s adapters, `-j N`,
##      `--parallelBuild:N`). Otherwise it holds just the implicit token and
##      leaves the bridge's tokens to its command, which reaches the bridge
##      through `MAKEFLAGS` itself (make, cargo and ninja are jobserver
##      clients): a client that held them would leave its own make waiting
##      for tokens nobody returns until the make ends.
##    - It takes them only while they are free, up to `PREF - 1` (PREF
##      clamped to the bridge's `-jN`), and starts its command within
##      `TokenWaitMillis` (plus `GrowAnswerMillis` when it asked the bridge
##      to grow, below) with whatever it got. It never blocks for more: a
##      client already holding tokens would otherwise starve a nested one,
##      whose tokens come back only when its own ancestor ends.
##    - Short of that width, it asks the bridge to grow when the bridge
##      offers it (`askBridgeToGrow`: a bridge that narrowed itself while
##      its command idled, has not asked to grow since, and is below its
##      preferred width), and then
##      collects for up to `GrowAnswerMillis` more. Without the request a
##      CI step's `run; sleep 1; run` ran its second run at width 1: the
##      bridge acts on demand it only guesses at after two looks a poll
##      apart, and the client had started by then.
##    - A marker whose path is GONE is no bridge at all: `inheritedJobserver`
##      reports none, and the client asks the host, so leftover variables
##      never skip admission. A path that exists but cannot be opened, or is
##      not a FIFO (something else is at the bridge's path), is not used and
##      never written: the client says so once and runs at width 1 on its
##      implicit token, as GNU make runs `-j1` when its jobserver is
##      unavailable.
##    - A NEARER JOBSERVER keeps it inside the bridge too. When the bridge's
##      marker is set but the first variable naming a jobserver names
##      another one (a sub-make run with its own `-jN`), its implicit token
##      belongs to that jobserver: it runs at width 1, takes no bridge
##      tokens, and never asks the host, which a full bridge has left with
##      nothing (`InheritedJobserver.nearer`).
## 2. The record. It reports itself to the daemon as a REPORTING-ONLY
##    sub-lease of the bridge's lease (`RUNQUOTA_BRIDGE_LEASE`;
##    `requestReportingSubLease`): one thousandth of a slot and no memory, taken
##    out of the bridge's lease and so nothing from the host ledger. It is
##    started, finished with the command's totals and released like any
##    lease, so the run is recorded under its statistics key. Without the
##    variable, against a daemon that predates sub-leases, or when the
##    sub-lease is refused, denied or not granted within two seconds, the
##    command runs unreported.
## 3. The command, given the width it took (the caller builds it: `run`'s
##    adapters, `RUNQUOTA_RUN_WIDTH`), without `RUNQUOTA_PARENT_LEASE`: the
##    width is out as tokens, as the bridge's is. Its tree stays where the
##    bridge's is: no placement and no memory cap of its own, the bridge's
##    covering it.
## 4. The tokens go back as the command ends: on success, on failure, when
##    it cannot be started, and when the client is sent a signal whose
##    default would end it (`forwardedSignals`, `keyboardSignals`). While
##    the command runs, such a signal is forwarded to it, and the tokens go
##    back when it ends; SIGINT and SIGQUIT, which a terminal already sends
##    the command (it shares the client's process group), are not sent a
##    second time. Before the command runs, the signal ends the collecting
##    of tokens, the tokens read go back, and the client exits 128 + the
##    signal. A signal the client inherited IGNORED is set ignored again
##    explicitly (`nohup`, a background job's SIGINT): the Nim runtime
##    replaced SIGINT with a handler of its own at startup, and leaving that
##    in place would let SIGINT end the client with its tokens unreturned.
##    SIGPIPE cannot end the client at all: the runtime ignores it at
##    startup (a write to a closed pipe returns EPIPE), so it is not
##    handled here, and the launch restores its default for the command.
##
## A client killed by SIGKILL (or stopped and never continued) loses its
## tokens, as any jobserver client does; nothing can run in it then. The
## bridge counts what came back when its command ends.
import std/[monotimes, options, os, times]
when defined(runquotaTestKnobs):
  import std/strutils
when defined(posix):
  import std/posix

import runquota_client
import runquota_core
import runquota_exec
import runquota_process
import runquota_protocol
import runquota_cli_support/jobserver_env

export jobserver_env

proc hiddenBridgeParent*(jobserver: InheritedJobserver):
    Option[ParentLeaseRef] =
  ## The lease a client should ask a sub-lease of when the bridge's marker
  ## names a FIFO that is gone but `RUNQUOTA_BRIDGE_LEASE` is set: the
  ## bridge's own lease. The bridge may be live and its FIFO only hidden from
  ## this process (a private `/tmp`, a sandbox); asking the host would then
  ## queue behind the bridge's own lease. A daemon that refuses it with
  ## `invalid argument` (the bridge has ended) sends the client to the host,
  ## as for any parent that is not live. None otherwise.
  if jobserver.markerGone: bridgeLeaseFromEnvironment()
  else: none(ParentLeaseRef)

type
  BridgeRun* = object
    ## What `runInsideBridge` did, for the caller's report.
    code*: int                     ## the exit status the client returns
    completion*: ProcessCompletion ## the command's, when it ran
    ran*: bool
    width*: int                    ## the width the command was given
    reportedLeaseId*: uint64       ## the reporting sub-lease, 0 when unreported

  CommandForWidth* = proc (width: int): CommandSpec {.closure.}
    ## Builds the command for the width the client took.

when defined(runquotaTestKnobs):
  const
    TokenWaitTestVar = "RUNQUOTA_TEST_TOKEN_WAIT_MS"
      ## Test-only, and compiled only into a test build
      ## (`-d:runquotaTestKnobs`, which `scripts/run_tests.sh` asks
      ## `scripts/build_apps.sh` for): milliseconds a client collects tokens
      ## instead of `TokenWaitMillis`, clamped to `MaxTokenWaitTestMillis`
      ## and said on stderr when applied. The real wait is too short for a
      ## test to send a signal into it reliably. A shipped binary ignores
      ## the variable.
    GrowWaitTestVar = "RUNQUOTA_TEST_GROW_WAIT_MS"
      ## Independent of the initial collection window: a test of the
      ## bridge's answer can let the daemon and bridge run even on a busy
      ## host, without delaying a client when no grow FIFO is offered.
    MaxTokenWaitTestMillis = 10_000

const TokenWaitMillis* = 100
  ## How long a client collects free tokens before it starts its command
  ## with what it has: one resize poll of the bridge
  ## (`jobserver_command.ResizePollMillis`), so tokens a widening bridge
  ## writes at that moment are still taken.

const GrowAnswerMillis* = 2 * TokenWaitMillis
  ## How much longer a client waits for tokens after asking a narrowed
  ## bridge to grow (`askBridgeToGrow`): the bridge takes the request within
  ## a fifth of a resize poll, the daemon answers a grow in the request's own
  ## admission pass, and the bridge writes the tokens at once, so on a host
  ## with the width free they come well within this. On a host without it
  ## the client starts with what it has, at most this much later.

proc bridgeWidthWanted*(preferredWidth, bridgeJobs: int): int =
  ## The width a client inside a bridge of `bridgeJobs` slots (0 when the
  ## bridge did not say) tries for: its PREF, at least 1, at most the
  ## bridge's width.
  result = max(1, preferredWidth)
  if bridgeJobs > 0:
    result = min(result, bridgeJobs)

when defined(posix):
  var pendingSignal: cint = 0
    ## A termination signal received before the command was started.
  var signalTarget: cint = 0
    ## The pid of the command this process started, or 0. Plain integers:
    ## a signal handler may touch nothing else.

  let
    forwardedSignals = [SIGTERM, SIGHUP, SIGALRM, SIGUSR1, SIGUSR2, SIGXCPU,
      SIGXFSZ]
      ## Signals whose default would end the client with its tokens unread
      ## back, sent to the command while it runs. Not SIGPIPE, which the
      ## runtime ignores (module header).
    keyboardSignals = [SIGINT, SIGQUIT]
      ## The same, but sent by a terminal to the whole foreground process
      ## group, the command included: not sent to it a second time.

  proc onReturnSignal(signal: cint) {.noconv.} =
    if signalTarget > 0:
      discard kill(Pid(signalTarget), signal)
    elif pendingSignal == 0:
      pendingSignal = signal

  proc onKeyboardSignal(signal: cint) {.noconv.} =
    if signalTarget == 0 and pendingSignal == 0:
      pendingSignal = signal

  proc sigactionQuery(sig: cint; act, old: ptr Sigaction): cint {.
    importc: "sigaction", header: "<signal.h>".}
    ## `sigaction(2)` with a null new action: asks without changing.
    ## `std/posix` binds no form that takes a null one.

  proc ignoredAtStart(sig: cint): bool =
    ## Whether `sig` was ignored when this process started. SIGINT and
    ## SIGQUIT are asked of `runquota_process.inheritedIgnored`, recorded
    ## before the Nim runtime replaced SIGINT with its own handler. The
    ## runtime sets no other signal this module handles (it ignores
    ## SIGPIPE, which is not handled here), so for those the current
    ## disposition is the inherited one.
    if sig == SIGINT or sig == SIGQUIT:
      return inheritedIgnored(sig)
    var current: Sigaction
    sigactionQuery(sig, nil, addr current) == 0 and
      current.sa_handler == SIG_IGN

  proc installBridgeSignals() =
    # Handlers, not SIG_IGN, for a signal the client was not told to
    # ignore: an ignored disposition survives exec and the command would
    # inherit it. One it inherited ignored is set ignored EXPLICITLY: for
    # SIGINT the runtime's own handler is in place by now, and that handler
    # would end the client with its tokens unreturned.
    for sig in forwardedSignals:
      if ignoredAtStart(sig): signal(sig, SIG_IGN)
      else: signal(sig, onReturnSignal)
    for sig in keyboardSignals:
      if ignoredAtStart(sig): signal(sig, SIG_IGN)
      else: signal(sig, onKeyboardSignal)

  proc tokenWaitMillis(who: string; grow = false): int =
    ## The initial or post-request wait, overridden only in a test build.
    result = if grow: GrowAnswerMillis else: TokenWaitMillis
    when defined(runquotaTestKnobs):
      let name = if grow: GrowWaitTestVar else: TokenWaitTestVar
      let text = getEnv(name)
      if text.len > 0:
        try:
          result = max(0, min(parseInt(text), MaxTokenWaitTestMillis))
          stderr.writeLine(who & ": test knob " & name & "=" &
            $result & " applied")
        except ValueError:
          discard

  proc pathExists(path: string): bool =
    ## Whether anything is at `path`, a FIFO included (`lstat`). Nim's
    ## `fileExists` answers only for regular files, and so called a live
    ## bridge's FIFO missing.
    var info: Stat
    lstat(path.cstring, info) == 0

  type BridgeTokens* = object
    ## Tokens read from a bridge's FIFO, held until they are given back.
    fd*: cint
    held*: string ## the bytes read, written back as they were

  proc openBridgeFifo*(path: string; why: var string): cint =
    ## The FIFO, read-write (this process both takes and returns tokens) and
    ## non-blocking (the wait below polls, so a signal can end it). -1, with
    ## `why`, when it cannot be opened or what is there is not a FIFO:
    ## writing tokens into a file that happens to be at the path would
    ## change it, and reading it would take its bytes for tokens.
    result = posix.open(path.cstring, O_RDWR or O_NONBLOCK or O_CLOEXEC)
    if result < 0:
      why = $strerror(errno)
      return
    var info: Stat
    if fstat(result, info) != 0 or not S_ISFIFO(info.st_mode):
      why = "not a FIFO"
      discard posix.close(result)
      result = -1

  proc openBridgeFifo*(path: string): cint =
    ## `openBridgeFifo` without the reason.
    var why = ""
    openBridgeFifo(path, why)

  proc takeTokens*(tokens: var BridgeTokens; wanted: int;
                   waitMillis = TokenWaitMillis): bool =
    ## Reads free tokens, up to `wanted` held, for at most `waitMillis`,
    ## never waiting past that for one. False when a termination signal
    ## ended it (what was read is still held, for the caller to give back).
    ## A read error other than "nothing there" ends it with what is held.
    var buffer: array[256, char]
    let deadline = getMonoTime() + initDuration(milliseconds = waitMillis)
    while tokens.held.len < wanted:
      if pendingSignal != 0:
        return false
      let room = min(wanted - tokens.held.len, buffer.len)
      let got = posix.read(tokens.fd, addr buffer[0], room)
      if got > 0:
        for i in 0 ..< got:
          tokens.held.add buffer[i]
        continue
      if got < 0 and errno != EAGAIN and errno != EWOULDBLOCK and
          errno != EINTR:
        break
      let left = inMilliseconds(deadline - getMonoTime())
      if left <= 0:
        break
      var pfd = TPollfd(fd: tokens.fd, events: POLLIN)
      discard posix.poll(addr pfd, 1, cint(left))
    pendingSignal == 0

  proc askBridgeToGrow*(bridgeFifo: string): bool =
    ## Asks the bridge whose token FIFO is `bridgeFifo` to grow: one byte
    ## into its grow-request FIFO (`jobserver_env.growRequestPath`). True when
    ## it was written. False when there is none -- the bridge is at its
    ## preferred width, does not narrow itself, or predates requests -- or
    ## when what is there is not a FIFO, which is never written: the client
    ## then starts with what it has, as it always did. Never blocks: the
    ## bridge holds the FIFO open for reading, and one byte always fits.
    let path = growRequestPath(bridgeFifo)
    if path.len == 0:
      return false
    let fd = posix.open(path.cstring, O_WRONLY or O_NONBLOCK or O_CLOEXEC)
    if fd < 0:
      return false
    defer: discard posix.close(fd)
    var info: Stat
    if fstat(fd, info) != 0 or not S_ISFIFO(info.st_mode):
      return false
    var request = 'g'
    posix.write(fd, addr request, 1) == 1

  proc giveTokensBack*(tokens: var BridgeTokens) =
    ## Writes every held token back and closes the FIFO. Idempotent. The
    ## FIFO's buffer is far wider than any width, and the bridge holds it
    ## open, so the write neither blocks nor fails short.
    if tokens.fd < 0:
      return
    if tokens.held.len > 0:
      discard posix.write(tokens.fd, tokens.held.cstring, tokens.held.len)
      tokens.held = ""
    discard posix.close(tokens.fd)
    tokens.fd = -1

  proc exitCodeOf(completion: ProcessCompletion): int =
    if completion.exited: completion.exitCode
    elif completion.signaled: 128 + completion.signal
    else: 1

  proc reportUnder(client: var RunQuotaClient; connected: var bool;
                   session: var RunQuotaSession; lease: var RunQuotaLease;
                   who, clientVersion, label, statsKey: string;
                   verbose: bool): bool =
    ## Takes the reporting-only sub-lease of the bridge's lease into
    ## `lease`. False when there is none: the run is then unreported, and
    ## the connection is closed so that a request left queued is withdrawn.
    let bridgeLease = bridgeLeaseFromEnvironment()
    var why = ""
    if bridgeLease.isNone:
      why = BridgeLeaseEnvVar & " is not set"
    elif not client.supportsSubLeases():
      why = "the daemon predates sub-leases"
    else:
      try:
        session = client.registerSession(who, clientVersion)
        lease = session.requestReportingSubLease(bridgeLease.get(), label,
          statsKey)
        return true
      except RunQuotaClientError as failure:
        why = "no reporting sub-lease of lease " & $bridgeLease.get() &
          ": " & failure.msg
    if verbose:
      stderr.writeLine(who & ": running unreported: " & why)
    client.close()
    connected = false
    false

  proc runInsideBridge*(jobserver: InheritedJobserver; who, clientVersion,
                        label, statsKey: string;
                        minWidth, preferredWidth: int; explicitWidth: bool;
                        verbose: bool; commandFor: CommandForWidth):
      BridgeRun =
    ## Runs the command inside the bridge `jobserver` names, as the module
    ## header describes. `who` prefixes what is said ("runquota run").
    ## `explicitWidth` says whether the command is given its width
    ## explicitly (a flag); only then are tokens taken for it.
    ## Exit status: the command's, 128 + N for a command killed by signal
    ## N or a wait for tokens ended by signal N, 127 when the command cannot
    ## be started.
    # MIN is not waited for here: the implicit token is the minimum.
    discard minWidth
    let wanted =
      if explicitWidth and not jobserver.nearer:
        bridgeWidthWanted(preferredWidth, jobserver.jobs)
      else: 1
    installBridgeSignals()
    var why = ""
    var tokens = BridgeTokens(fd: -1)
    if jobserver.nearer:
      # The bridge's FIFO is not this process's jobserver: nothing to open
      # or check.
      if verbose:
        stderr.writeLine(who & ": inside a jobserver bridge, under a " &
          "nearer jobserver: running at width 1 on the implicit token")
    elif wanted > 1:
      tokens.fd = openBridgeFifo(jobserver.fifo, why)
    elif not pathExists(jobserver.fifo):
      # Nothing taken, so nothing opened; a path that is gone is still said.
      why = "it does not exist"
    defer: tokens.giveTokensBack()
    if why.len > 0:
      stderr.writeLine(who & ": cannot use the jobserver at " &
        jobserver.fifo & " (" & why & "); running at width 1")
    elif tokens.fd >= 0:
      var collected = tokens.takeTokens(wanted - 1, tokenWaitMillis(who))
      # Short of its width, it asks a narrowed bridge to grow and waits a
      # little longer for the answer: a bridge that narrowed itself over an
      # idle gap would otherwise give every later nested client width 1.
      if collected and tokens.held.len < wanted - 1 and
          askBridgeToGrow(jobserver.fifo):
        if verbose:
          stderr.writeLine(who & ": asked the jobserver bridge to grow (" &
            $(1 + tokens.held.len) & " of " & $wanted & " collected)")
        collected = tokens.takeTokens(wanted - 1, tokenWaitMillis(who, grow = true))
      if not collected:
        tokens.giveTokensBack()
        result.code = 128 + int(pendingSignal)
        return
    result.width = 1 + tokens.held.len
    if verbose and why.len == 0 and not jobserver.nearer:
      stderr.writeLine(who & ": joined the jobserver at " & jobserver.fifo &
        ": width " & $result.width & " (" & $tokens.held.len &
        " tokens and the implicit one" &
        (if explicitWidth: ")" else: "; the command takes its own)"))

    var client: RunQuotaClient
    var failure: ConnectFailure
    var connected = tryConnectDefault(client, failure)
    defer:
      if connected: client.close()
    var session: RunQuotaSession
    var lease: RunQuotaLease
    var reported = false
    if connected:
      reported = reportUnder(client, connected, session, lease, who,
        clientVersion, label, statsKey, verbose)
    elif verbose:
      stderr.writeLine(who & ": running unreported: no daemon reached (" &
        failureReason(failure) & ")")
    if reported:
      result.reportedLeaseId = lease.id.value
      if verbose:
        stderr.writeLine(who & ": reporting as sub-lease " &
          $result.reportedLeaseId & " of the bridge's lease")

    proc lost(what: string; error: ref CatchableError) =
      # Losing the daemon only leaves the run unreported; it never changes
      # whether the command runs or what it returns.
      stderr.writeLine(who & ": the run's report was lost (" & what &
        "): " & error.msg)
      reported = false

    if pendingSignal != 0:
      # Arrived after the wait for tokens: nothing has started yet.
      result.code = 128 + int(pendingSignal)
      if reported:
        try:
          lease.release()
          session.closeSession()
        except RunQuotaClientError:
          discard
      return
    var spec = commandFor(result.width)
    # The width is out as tokens, as the bridge's is: nothing below may
    # take a sub-lease against it. `MAKEFLAGS` stays, so descendants join
    # the same bridge.
    spec.unsetEnv.add ParentLeaseEnvVar
    spec.unsetEnv.add ParentCpuMilliEnvVar
    spec.unsetEnv.add ParentMemoryBytesEnvVar
    if reported:
      try:
        lease.markStarting()
      except RunQuotaClientError as error:
        lost("starting", error)
    var child: LaunchedProcess
    try:
      child = launchProcess(spec)
    except CatchableError as error:
      if reported:
        try:
          lease.finish(outcome = launchFailed())
          lease.release()
          session.closeSession()
        except RunQuotaClientError:
          discard
      stderr.writeLine(who & ": cannot start " & spec.argv[0] & ": " &
        error.msg)
      result.code = 127
      return
    signalTarget = cint(child.info.processId)
    if pendingSignal != 0:
      # Arrived between the last check and the launch: the command is told
      # at once, as it would have been had it already been running.
      discard kill(Pid(signalTarget), pendingSignal)
    if reported:
      try:
        lease.markRunning(childProcessId = child.info.processId)
      except RunQuotaClientError as error:
        lost("running", error)
    let completion = child.waitForCompletion()
    signalTarget = 0
    child.close()
    result.completion = completion
    result.ran = true
    result.code = exitCodeOf(completion)
    if reported:
      try:
        lease.finish(outcome = finishOutcome(completion),
          peakMemoryBytes = completion.peakResidentMemoryBytes,
          processCount = completion.processCount,
          totals = completion.totals,
          cpuProfile = completion.cpuProfile,
          sizing = completion.finishSizing(),
          partialTree = completion.figuresCoverPartOfTree())
        lease.release()
        session.closeSession()
      except RunQuotaClientError as error:
        lost("finishing", error)
