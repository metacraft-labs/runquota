## `runquotad --idle-exit-after N` and a client whose connection is ALREADY
## QUEUED on the listener when the period runs out.
##
## WHY THIS EXISTS. The idle exit decides once no admitted connection has been
## open for the period, and the accept loop counts a connection only once it
## has accepted it. A client whose `connect(2)` had completed -- so it sits in
## the listener's backlog -- in the instant the period ran out was accepted
## by the loop only to be closed unserved, and saw "daemon closed the RQSP
## connection" before its `HelloOk`, though it had reached a live daemon
## (reprobuild-pm
## `issues/2026-11-25-a-client-connecting-while-the-shared-runquotad-idle-exits-gets-daemon-closed-the-rqsp-connection.md`;
## `spec/RunQuota-Host-Configuration.md`, "The shared per-user daemon
## (POSIX)", "The idle period"). The clause: a connection queued on the
## listener when the period expires is use. It is served, the daemon stays
## alive while it is open, and the period starts again once it closes.
##
## HOW THE INSTANT IS MADE TO HAPPEN, WITHOUT A HOOK IN THE DAEMON. The test
## stops the daemon with `SIGSTOP` once it listens, waits until well past the
## period, and then connects and sends its `Hello`: `connect(2)` on a
## listening `AF_UNIX` socket completes into the backlog without the server
## running, and the frame waits in the socket buffer. `SIGCONT` then wakes the
## daemon with BOTH things due at once -- the idle watcher's sleep is over and
## its period has passed, and the accept loop's `poll` has a connection to
## report -- so the two race exactly as they do in the field, but every time
## instead of once in a long while. Before the fix the watcher won that race
## in most trials (it has the shorter path to its decision) and the client
## was closed unserved; the trial is repeated `Trials` times so the unfixed
## daemon fails this test reliably rather than occasionally. After the fix
## the watcher sees the queued connection and does not decide, whoever runs
## first.
##
## Each trial then holds the served connection past the period (the daemon
## must not exit under it), closes it, and requires the exit to come a period
## after the close: the restart of the period must not leave the daemon
## immortal either.
##
## A PRIVATE DAEMON, ALWAYS: an explicit `--socket` in a scratch `0700`
## directory under `RUNQUOTA_ENDPOINT_SCOPE=private`
## (`tests/support/private_daemon_fixture`). Nothing here touches the real
## per-user endpoint, and the only processes signalled are the daemons this
## test started.
##
## NO MOCKS. The built `runquotad`, a real socket, real signals, and the RQSP
## `Hello` frame encoded by the protocol library the client uses -- sent by
## hand rather than through `runquota_client.connect` only because the test
## must connect, then resume the daemon, then read, and `connect` does all
## three in one call. Linux and macOS: the per-user daemon is the POSIX row.

when defined(posix):
  import std/[monotimes, os, osproc, posix, strutils, times, unittest]

  import runquota_core
  import runquota_ipc
  import runquota_protocol
  import private_daemon_fixture

  const
    PeriodSeconds = 1
    Trials = 20
      ## Enough that a daemon which loses the race even a fifth of the time
      ## fails the test with near certainty (0.8^20 < 1.2%). Measured
      ## against the unfixed daemon in the change that added this test.
    StoppedMillis = 1_600
      ## How long the daemon stays stopped before the client connects: more
      ## than the period, so the watcher's deadline has passed when it runs
      ## again.
    HelloTimeoutMillis = 30_000
      ## The client library's own handshake bound; generous on a loaded host.
    ExitBudgetMillis = 60_000

  proc setClientPolicy(): tuple[had: bool, value: string] =
    ## The in-process client reads its endpoint policy from the environment,
    ## as `repro`'s does. Returns what to put back.
    result = (existsEnv("RUNQUOTA_ENDPOINT_SCOPE"),
      getEnv("RUNQUOTA_ENDPOINT_SCOPE"))
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")

  proc restoreClientPolicy(saved: tuple[had: bool, value: string]) =
    if saved.had: putEnv("RUNQUOTA_ENDPOINT_SCOPE", saved.value)
    else: delEnv("RUNQUOTA_ENDPOINT_SCOPE")

  proc helloFrame(): string =
    ## The opening `Hello`, as `runquota_client.connect` builds it.
    let hello = HelloMessage(
      clientName: "t_idle_exit_queued_connection",
      clientVersion: "0.1.0",
      minProtocolMajor: RqspProtocolMajor,
      maxProtocolMajor: RqspProtocolMajor,
      processId: uint64(getCurrentProcessId()),
      userId: uint64(getuid()),
      desiredCapabilities: withNamespaceTokens(
        "m1-lease " & clientMinorAnnouncement(), currentNamespaces()))
    encodeFrame(rqHello, FrameFlagRequest, 1'u64, encodeHello(hello))

  type TrialOutcome = object
    served: bool
    why: string
      ## When not served: what the client saw instead of `HelloOk`.

  proc signalDaemon(daemon: Process; sig: cint) =
    ## Only ever a daemon this test started and still owns.
    prerequisite posix.kill(Pid(daemon.processID), sig) == 0,
      "cannot signal the daemon: " & $strerror(errno)

  proc runTrial(trial: int): TrialOutcome =
    let root = scratchDir("rqq")
    defer: removeDir(root)
    let socket = root / "ep" / "d.sock"
    let daemon = launch(root, socket, privateEnv(socket),
      ["--idle-exit-after", $PeriodSeconds])
    var stopped = false
    defer:
      # A stopped daemon cannot act on SIGTERM; resume it first.
      if stopped:
        try: daemon.signalDaemon(SIGCONT)
        except CatchableError: discard
      stopOwned(daemon)
    prerequisite awaitSocket(daemon, socket),
      daemon.startupContext("the daemon did not bind " & socket)
    daemon.signalDaemon(SIGSTOP)
    stopped = true
    sleep(StoppedMillis)
    # The daemon is stopped: this connect completes into the listener's
    # backlog, and the Hello waits in the socket buffer.
    var connection = connectEndpoint(endpointForPath(socket))
    defer: connection.close()
    var sendProblem: Diagnostic
    prerequisite connection.sendFrame(helloFrame(), sendProblem, 5_000),
      "cannot send the Hello: " & sendProblem.message
    daemon.signalDaemon(SIGCONT)
    stopped = false
    var frame: RqspFrame
    var problem = okDiagnostic()
    if not connection.receiveFrame(frame, problem, HelloTimeoutMillis):
      let log = (discard daemon.exitWithin(ExitBudgetMillis); daemon.output)
      return TrialOutcome(served: false,
        why: "trial " & $trial & ": no HelloOk (" & problem.message & " " &
          problem.detail & "); daemon output:\n" & log)
    if frame.header.messageKind != rqHelloOk:
      return TrialOutcome(served: false,
        why: "trial " & $trial & ": answered " & $frame.header.messageKind)
    var helloOk: HelloOkMessage
    if not decodeHelloOk(frame.payload, helloOk):
      return TrialOutcome(served: false,
        why: "trial " & $trial & ": undecodable HelloOk")
    # SERVED. It must not idle out under the open connection...
    sleep(PeriodSeconds * 1500)
    if not daemon.running:
      return TrialOutcome(served: false, why: "trial " & $trial &
        ": the daemon exited under an open, served connection:\n" &
        daemon.output)
    # ...and must still exit once it closes, a period later.
    connection.close()
    let closedAt = getMonoTime()
    let code = daemon.exitWithin(ExitBudgetMillis)
    let sinceClose = getMonoTime() - closedAt
    let log = daemon.output
    if code != 0 or "runquotad: idle exit: no client connection for " &
        $PeriodSeconds & " s" notin log:
      return TrialOutcome(served: false, why: "trial " & $trial &
        ": after the close the daemon ended with " & $code & ":\n" & log)
    if sinceClose < initDuration(seconds = PeriodSeconds):
      return TrialOutcome(served: false, why: "trial " & $trial &
        ": exited " & $sinceClose.inMilliseconds & " ms after the close, " &
        "before a whole period")
    if pathExists(socket) or lockState(lockPathOf(socket)) != lockFree:
      return TrialOutcome(served: false, why: "trial " & $trial &
        ": the idle exit left its socket or lifetime lock behind")
    TrialOutcome(served: true)

  suite "idle exit with a connection queued":
    test "a connection queued when the period ends is served, not closed":
      let saved = setClientPolicy()
      defer: restoreClientPolicy(saved)
      var failures: seq[string] = @[]
      for trial in 1 .. Trials:
        let outcome = runTrial(trial)
        if not outcome.served:
          failures.add(outcome.why)
      checkpoint $failures.len & " of " & $Trials &
        " trials did not serve the queued client"
      for failure in failures:
        checkpoint failure
      check failures.len == 0
else:
  echo "t_idle_exit_queued_connection: POSIX only (the per-user daemon is " &
    "the POSIX row)"
