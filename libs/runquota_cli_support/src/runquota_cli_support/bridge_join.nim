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
##    that is its minimum here, whatever MIN it was given. It takes further
##    tokens only while they are free, up to `PREF - 1` (PREF clamped to the
##    bridge's `-jN`), and starts its command within `TokenWaitMillis` with
##    whatever it got. It never blocks for more: a client already holding
##    tokens would otherwise starve a nested one, whose tokens come back
##    only when its own ancestor ends. If the FIFO cannot be opened (the
##    bridge is gone and left its variables behind), it runs at width 1 on
##    its implicit token, as GNU make runs `-j1` when its jobserver is
##    unavailable; it never asks the host.
## 2. The record. It reports itself to the daemon as a REPORTING-ONLY
##    sub-lease of the bridge's lease (`RUNQUOTA_BRIDGE_LEASE`;
##    `requestReportingSubLease`): one thousandth of a slot and 4 KiB, taken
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
##    it cannot be started, and when the client is sent SIGTERM or SIGHUP
##    (forwarded to the command, which ends; then the tokens go back). A
##    termination signal that arrives while the client still collects
##    tokens ends that, and the tokens already read go back.
##
## A client killed by SIGKILL loses its tokens, as any jobserver client
## does; the bridge counts what came back when its command ends.
import std/[monotimes, options, os, times]
when defined(posix):
  import std/posix

import runquota_client
import runquota_core
import runquota_exec
import runquota_process
import runquota_protocol
import runquota_cli_support/jobserver_env

export jobserver_env

type
  BridgeRun* = object
    ## What `runInsideBridge` did, for the caller's report.
    code*: int ## the exit status the client returns
    completion*: ProcessCompletion ## the command's, when it ran
    ran*: bool
    width*: int ## the width the command was given
    reportedLeaseId*: uint64 ## the reporting sub-lease, 0 when unreported

  CommandForWidth* = proc (width: int): CommandSpec {.closure.}
    ## Builds the command for the width the client took.

const TokenWaitMillis* = 100
  ## How long a client collects free tokens before it starts its command
  ## with what it has: one resize poll of the bridge
  ## (`jobserver_command.ResizePollMillis`), so tokens a widening bridge
  ## writes at that moment are still taken.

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

  proc onTermination(signal: cint) {.noconv.} =
    if signalTarget > 0:
      discard kill(Pid(signalTarget), signal)
    elif pendingSignal == 0:
      pendingSignal = signal

  proc onInterrupt(signal: cint) {.noconv.} =
    ## SIGINT from a terminal reaches a command in this process's group by
    ## itself; forwarding it too would deliver it twice. Before there is a
    ## command it ends the wait for tokens.
    if signalTarget == 0 and pendingSignal == 0:
      pendingSignal = signal

  proc installBridgeSignals() =
    # Handlers, not SIG_IGN: an ignored disposition survives exec and the
    # command would inherit it.
    signal(SIGTERM, onTermination)
    signal(SIGHUP, onTermination)
    signal(SIGINT, onInterrupt)

  type BridgeTokens* = object
    ## Tokens read from a bridge's FIFO, held until they are given back.
    fd*: cint
    held*: string ## the bytes read, written back as they were

  proc openBridgeFifo*(path: string): cint =
    ## The FIFO, read-write (this process both takes and returns tokens) and
    ## non-blocking (the wait below polls, so a signal can end it). -1 when
    ## it cannot be opened.
    posix.open(path.cstring, O_RDWR or O_NONBLOCK or O_CLOEXEC)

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
        why = "no reporting sub-lease of lease " & $bridgeLease.get().value &
          ": " & failure.msg
    if verbose:
      stderr.writeLine(who & ": running unreported: " & why)
    client.close()
    connected = false
    false

  proc runInsideBridge*(jobserver: InheritedJobserver; who, clientVersion,
                        label, statsKey: string;
                        minWidth, preferredWidth: int;
                        verbose: bool; commandFor: CommandForWidth):
      BridgeRun =
    ## Runs the command inside the bridge `jobserver` names, as the module
    ## header describes. `who` prefixes what is said ("runquota run").
    ## Exit status: the command's, 128 + N for a command killed by signal
    ## N or a wait for tokens ended by signal N, 127 when the command cannot
    ## be started.
    # MIN is not waited for here: the implicit token is the minimum.
    discard minWidth
    let wanted = bridgeWidthWanted(preferredWidth, jobserver.jobs)
    installBridgeSignals()
    var tokens = BridgeTokens(fd: openBridgeFifo(jobserver.fifo))
    defer: tokens.giveTokensBack()
    if tokens.fd < 0:
      stderr.writeLine(who & ": cannot open the jobserver at " &
        jobserver.fifo & " (" & $strerror(errno) &
        "); running at width 1")
    elif not tokens.takeTokens(wanted - 1):
      tokens.giveTokensBack()
      result.code = 128 + int(pendingSignal)
      return
    result.width = 1 + tokens.held.len
    if verbose:
      stderr.writeLine(who & ": joined the jobserver at " & jobserver.fifo &
        ": width " & $result.width & " (" & $tokens.held.len &
        " tokens and the implicit one)")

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
          sizing = completion.finishSizing())
        lease.release()
        session.closeSession()
      except RunQuotaClientError as error:
        lost("finishing", error)
