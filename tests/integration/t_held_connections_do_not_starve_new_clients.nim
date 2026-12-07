## Connections that are open and silent never keep another client from being
## served.
##
## WHY THIS EXISTS. `runquotad` served each connection on one worker thread
## for the connection's whole life, from a fixed pool of
## `max(4, min(32, countProcessors()))` workers, and its accept loop queued
## every connection it admitted whether or not a worker was free. Every
## `repro` invocation holds a connection to the per-user daemon for its whole
## run (an adopted daemon is held, so that a daemon from another build can
## tell when it may make way), so a host with as
## many concurrent invocations as the pool had workers left the next client's
## `Hello` queued and unread: it blocked in `unix_stream_read` at 0 s CPU
## until whatever bounded it from outside, a 90-minute timeout in the field.
## The queued connection was also counted as open, so a retiring daemon could
## never reach zero connections and go.
##
## THE CLAUSE. Every connection the daemon admits is served. `HeldConnections`
## connections -- twice the largest fixed pool there was -- each complete a
## `Hello` and are then held open without another word, exactly as an
## adopter's hold is. Each must be answered, and with all of them still open a
## fresh `runquota status` must succeed. The fixed pool fails the first check
## at the connection after its last worker (the 33rd on a host with 32 or more
## processors, the 5th on a single-processor one). Once they close, the daemon
## still serves: the workers that served them are reused, not leaked.
##
## A PRIVATE DAEMON, ALWAYS: an explicit `--socket` in a scratch `0700`
## directory under `RUNQUOTA_ENDPOINT_SCOPE=private`
## (`tests/support/private_daemon_fixture`). Nothing here touches the real
## per-user or host endpoint, and the only process stopped is the daemon this
## test started.
##
## NO MOCKS. The built `runquotad` and `runquota`, real sockets, and the RQSP
## `Hello` frame encoded by the protocol library the client uses. The holds
## are sent by hand rather than through `runquota_client.connect` because the
## test needs a per-connection bound on the answer: `connect` would wait for
## it without one, and on the unfixed daemon the test would hang instead of
## failing.

when defined(posix):
  import std/[os, osproc, posix, streams, strtabs, unittest]

  import runquota_core
  import runquota_ipc
  import runquota_protocol
  import daemon_binary
  import private_daemon_fixture

  const
    HeldConnections = 64
      ## Twice the largest fixed pool (`min(32, countProcessors())`), so the
      ## unfixed daemon fails on every host, whatever its processor count.
    HelloTimeoutMillis = 10_000
      ## Generous for one `Hello` on a loaded host; a queued, unread
      ## connection never answers at all.
    CliBudgetMillis = 30_000

  proc setClientPolicy(): tuple[had: bool, value: string] =
    ## The holds are opened in this process, whose endpoint policy is read
    ## from the environment as `repro`'s is. Returns what to put back.
    result = (existsEnv("RUNQUOTA_ENDPOINT_SCOPE"),
      getEnv("RUNQUOTA_ENDPOINT_SCOPE"))
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")

  proc restoreClientPolicy(saved: tuple[had: bool, value: string]) =
    if saved.had: putEnv("RUNQUOTA_ENDPOINT_SCOPE", saved.value)
    else: delEnv("RUNQUOTA_ENDPOINT_SCOPE")

  proc helloFrame(): string =
    ## The opening `Hello`, as `runquota_client.connect` builds it.
    let hello = HelloMessage(
      clientName: "t_held_connections_do_not_starve_new_clients",
      clientVersion: "0.1.0",
      minProtocolMajor: RqspProtocolMajor,
      maxProtocolMajor: RqspProtocolMajor,
      processId: uint64(getCurrentProcessId()),
      userId: uint64(getuid()),
      desiredCapabilities: withNamespaceTokens(
        "m1-lease " & clientMinorAnnouncement(), currentNamespaces()))
    encodeFrame(rqHello, FrameFlagRequest, 1'u64, encodeHello(hello))

  proc helloAnswered(connection: var LocalConnection; why: var string): bool =
    ## Sends a `Hello` and waits, at most `HelloTimeoutMillis`, for `HelloOk`.
    var problem: Diagnostic
    if not connection.sendFrame(helloFrame(), problem, 5_000):
      why = "cannot send the Hello: " & problem.message
      return false
    var frame: RqspFrame
    problem = okDiagnostic()
    if not connection.receiveFrame(frame, problem, HelloTimeoutMillis):
      why = "no HelloOk within " & $HelloTimeoutMillis & " ms (" &
        problem.message & " " & problem.detail & ")"
      return false
    if frame.header.messageKind != rqHelloOk:
      why = "answered " & $frame.header.messageKind & " instead of HelloOk"
      return false
    true

  proc statusWithin(env: StringTableRef; budgetMillis: int):
      tuple[code: int, output: string] =
    ## `runquota status`, bounded: a client the daemon never reads would
    ## otherwise hang the suite. A run still going at the end of the budget
    ## is killed and reads as -1.
    var process = startProcess(cliPath(), env = env, args = ["status"],
      options = {poStdErrToStdOut})
    defer: process.close()
    let code = process.waitForExit(budgetMillis)
    if process.running:
      process.kill()
      discard process.waitForExit(5_000)
      return (-1, "runquota status did not finish within " &
        $budgetMillis & " ms")
    (code, process.outputStream.readAll())

  suite "held connections":
    test "connections held open never keep a new client from being served":
      let saved = setClientPolicy()
      defer: restoreClientPolicy(saved)
      let root = scratchDir("rqh")
      defer: removeDir(root)
      let socket = root / "ep" / "d.sock"
      let env = privateEnv(socket)
      let daemon = launch(root, socket, env)
      defer: stopOwned(daemon)
      prerequisite awaitSocket(daemon, socket),
        daemon.startupContext("the daemon did not bind " & socket)

      var held: seq[LocalConnection] = @[]
      defer:
        for connection in held.mitems: connection.close()
      for i in 1 .. HeldConnections:
        var connection = connectEndpoint(endpointForPath(socket))
        var why = ""
        let answered = connection.helloAnswered(why)
        held.add(connection)
        if not answered:
          checkpoint "held connection " & $i & " of " & $HeldConnections &
            " was not served: " & why
          fail()
          break
      check held.len == HeldConnections

      # Every hold is open and silent: a new client is still served.
      let during = statusWithin(env, CliBudgetMillis)
      checkpoint "runquota status with " & $held.len &
        " connections held -> " & $during.code & "\n" & during.output
      check during.code == 0

      # Released, the daemon goes on serving with the workers it has.
      for connection in held.mitems: connection.close()
      held.setLen(0)
      let after = statusWithin(env, CliBudgetMillis)
      checkpoint "runquota status after the holds closed -> " & $after.code &
        "\n" & after.output
      check after.code == 0
      check daemon.running

when not defined(posix):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_held_connections_do_not_starve_new_clients", "Linux and macOS",
    "it holds open Unix-domain socket connections to a private per-user daemon")
