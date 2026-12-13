## With `RUNQUOTA_CLASS` set, no failure to reach the class ends with the
## command running unleased.
##
## RAN ON: Linux (x86_64); the second case also on macOS (aarch64). The
## third runs on any POSIX host. The daemon serves class sockets only where
## `runquota_protocol.ClassSocketsServed` is true (Linux). Where it serves
## none, the third case links the class's path to the shared socket, whose
## daemon answers for no class there, and the declared class is served over
## the shared socket, which the client falls back to when a class has no
## socket. That form passed on macOS (aarch64) before its refusal-cause
## checks were added; with them it has run on Linux only.
##
## A launcher that cannot reach a daemon usually warns and runs its command
## without a lease. Work that names a class asked for a reservation, and
## running it outside every budget is what a class refusal exists to
## prevent, so once a class is named every failure stops the launcher
## (`runquota run` exits 1 and does not start the command), naming the class
## and its socket:
##
## * a class outside the class-name rule;
## * a class socket path too long for the platform;
## * a class socket nobody listens on (a crashed daemon's leftover);
## * a class socket whose daemon never answers the Hello;
## * a class socket whose daemon answers for another class;
## * no class socket and no daemon at all (a cleanly stopped daemon, which
##   unlinked both) -- not standalone mode;
##
## and, with the same daemon running, the class is served. Mutation:
## classifying any of these as an ordinary connect failure (the launcher's
## warn-and-run) makes the command run and fails its case.
##
## THE REFUSAL SAYS WHICH PATH FAILED AND HOW (`ClassSocketRefusedError`'s
## `cause`, `failedEndpoint` and `osError`), read from the failure itself,
## so a launcher never has to guess it from the message or a second look at
## the filesystem: case "a class refusal carries its cause, the path that
## failed and its errno", in this process through the client library. Its
## cases, each with the mutation that fails it:
##
## * nothing at all: `crcNoAnswer` at the SHARED endpoint with `ENOENT`,
##   while `socketPath` still names the class socket (failing the shared
##   connect with the class socket's path makes `failedEndpoint` wrong);
## * an invalid class: `crcInvalidClass`, no path tried;
## * a leftover class socket: `crcNoAnswer`, `ECONNREFUSED`;
## * a class socket of mode `0000` under the private policy:
##   `crcUntrusted` with no errno -- the client's own trust check refused
##   it before any connect, so it is NOT a kernel denial (classifying every
##   failure whose path `access(2)` refuses as `crcKernelDenied` fails it);
## * a wedged class socket: `crcNoAnswer` (no errno: the Hello timed out);
## * a class socket whose daemon answers the Hello with an RQSP `Error`:
##   `crcDaemonRefused` (treating every Hello failure as no answer fails it);
## * a link and a socket of another class (with the real daemon, in the
##   second case): `crcUntrusted` and `crcWrongClass`;
## * a shared endpoint whose path does not fit `sun_path`, beside a class
##   socket path that does: `crcPathTooLong` at the shared endpoint, no
##   errno; and a class socket path that does not fit: `crcPathTooLong`,
##   nothing tried. Mutation: the connect's own "socket path too long"
##   (a `ValueError`, or an `OSError` with no code) read as `crcNoAnswer`,
##   which a launcher retries, fails the first;
## * an endpoint kind with no class sockets (`endpointUnsupported`):
##   `crcUnsupportedEndpoint`, whose hint does not ask for a valid class
##   (mapping it to `crcInvalidClass`, as before, fails it);
## * a pipe name longer than `windowsPipeNameLimit`: `connectEndpoint`
##   raises `EndpointPathTooLongError` before any open, on every host (the
##   bound is the name's), so a Windows launcher reads it as
##   `crcPathTooLong`, not as no answer; a name at the bound is not refused
##   for its length.
##
## The messages say where the client went: one reached by falling back to
## the shared endpoint does not claim the client "does not fall back to the
## shared socket", and a shared endpoint whose path does not fit is not "no
## daemon answered ... either".
##
## THE LAUNCHER DECIDES FROM THE CAUSE AND NAMES THE PATH THAT FAILED
## (`tryConnectDefault`, `failureHint`), in case "no class failure runs the
## command unleased": with no daemon at all, `runquota run` names the SHARED
## endpoint (`cannot use the RunQuota daemon at <shared>: class ci refused,
## ENOENT`) and says the class has no socket of its own; a path too long
## for the platform, of the class socket or of the shared endpoint, is told
## to shorten the endpoint's directory and never to start a daemon; an
## invalid class is told to name a valid one. Mutation: the launcher
## reporting `socketPath` and one hint for every cause, as before, fails
## each.
##
## The kernel's own denial, `crcKernelDenied` with `EACCES`, needs a second
## account and is in `t_class_sockets` (`class_refusal_says_why`).
##
## THE LISTENERS THAT NEVER ANSWER OR ANSWER WRONGLY ARE THE TEST'S OWN
## SOCKETS, standing in for a wedged daemon, for a daemon that refuses every
## Hello, and for a daemon of another class: no real daemon can be made to
## do any of these on demand. The refusing one is this binary in a role
## (`RefusingListenerRole`) that answers each Hello with the RQSP `Error`
## frame a real daemon sends (`runquota_daemon.sendError`'s encoding).
## Everything else is the shipped CLI and a real `runquotad` on a private
## socket in a scratch directory (`tests/support/private_daemon_fixture`).

when defined(posix):
  import std/[os, osproc, posix, strtabs, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_ipc
  import runquota_protocol
  import host_true_command
  import private_daemon_fixture

  const
    Head = "schema = \"runquota.host-config.v1\"\n"
    RefusingListenerRole = "RUNQUOTA_TEST_REFUSING_LISTENER"
      ## This binary as a daemon stand-in that refuses every Hello at the
      ## path the variable names, until it is killed.

  if existsEnv(RefusingListenerRole):
    # The refusing stand-in: a listener bound the way a daemon binds, which
    # answers each connection's first frame with an RQSP `Error`.
    let path = getEnv(RefusingListenerRole)
    var listener = bindEndpoint(unixEndpoint(path))
    writeFile(path & ".ready", "")
    while true:
      var connection = acceptConnection(listener)
      var frame: RqspFrame
      var frameDiagnostic: Diagnostic
      try:
        if connection.receiveFrame(frame, frameDiagnostic, 5_000):
          let payload = encodeProtocolError(ProtocolErrorMessage(
            diagnostic: diagnostic(diagDenied,
              "this stand-in refuses every client")))
          discard connection.writeFrame(encodeFrame(rqError,
            FrameFlagResponse or FrameFlagError, frame.header.requestId,
            payload), frameDiagnostic, 5_000)
      except CatchableError:
        discard
      connection.close()

  proc listenOn(path: string): cint =
    ## A listening Unix socket at `path`, owner-only, as a daemon's would be.
    result = cint(posix.socket(AF_UNIX, SOCK_STREAM, 0))
    var address: Sockaddr_un
    address.sun_family = TSa_Family(AF_UNIX)
    copyMem(addr address.sun_path[0], unsafeAddr path[0], path.len)
    prerequisite bindSocket(SocketHandle(result),
      cast[ptr SockAddr](addr address), SockLen(sizeof(address))) == 0,
      "bind " & path
    discard chmod(path.cstring, Mode(0o600))
    prerequisite listen(SocketHandle(result), 8) == 0

  proc runWithClass(env: StringTableRef; className: string):
      tuple[code: int; output: string] =
    ## `runquota run -- true` with `RUNQUOTA_CLASS` set.
    let local = newStringTable(modeCaseSensitive)
    for key, value in env: local[key] = value
    local["RUNQUOTA_CLASS"] = className
    local["RUNQUOTA_HANDSHAKE_TIMEOUT_MS"] = "1500"
    cli(local, ["run", "--", trueCommand()])

  template refused(run: tuple[code: int; output: string]; className: string;
                   socket: string) =
    ## A template, not a proc: `check` must expand in the test's own body,
    ## or a failed check prints beside an `[OK]` and fails only through the
    ## exit code.
    let result = run
    checkpoint result.output
    check result.code == StrictRefusalExitCode
    check "not running the command" in result.output
    check ("class " & className) in result.output
    if socket.len > 0:
      check socket in result.output

  type Refusal = object
    ## What `connectForClass` raised, as plain strings and numbers.
    raised: bool
    msg, socketPath, failedEndpoint, cause: string
    osError: int32

  proc refusalOf(className, socket: string): Refusal =
    ## `connectForClass` in this process, for `className` beside `socket`.
    try:
      var client = connectForClass(className, unixEndpoint(socket), "rqcr")
      client.close()
    except ClassSocketRefusedError as error:
      result.raised = true
      result.msg = error.msg
      result.socketPath = error.socketPath
      when compiles(error.cause):
        result.cause = $error.cause
        result.failedEndpoint = error.failedEndpoint
        result.osError = error.osError
      else:
        result.cause = "(this client does not say why)"
    checkpoint "class " & className & " beside " & socket & ": " & $result

  template withClientEnv(body: untyped) =
    ## The private policy and a short Hello deadline for this process's own
    ## clients, put back afterwards.
    let keys = ["RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_HANDSHAKE_TIMEOUT_MS"]
    var saved: seq[(string, bool, string)] = @[]
    for key in keys: saved.add((key, existsEnv(key), getEnv(key)))
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_HANDSHAKE_TIMEOUT_MS", "1500")
    try:
      body
    finally:
      for (key, present, value) in saved:
        if present: putEnv(key, value) else: delEnv(key)

  suite "class_socket_client_refusals":
    test "a class refusal carries its cause, the path that failed and its errno":
      let root = scratchDir("clscause")
      defer: removeDir(root)
      let socket = root / "rq.sock"
      let ciSocket = root / "class-ci.sock"
      withClientEnv:
        # Nothing at all: the client went on to the shared endpoint, which is
        # the path that failed, and nobody answered there.
        let nothing = refusalOf("ci", socket)
        check nothing.raised
        check nothing.cause == "crcNoAnswer"
        check nothing.socketPath == ciSocket
        check nothing.failedEndpoint == socket
        check nothing.osError == ENOENT
        # An invalid class: nothing was tried.
        let invalid = refusalOf("c i", socket)
        check invalid.cause == "crcInvalidClass"
        check invalid.failedEndpoint == ""
        # A leftover class socket nobody listens on.
        let leftover = listenOn(ciSocket)
        discard posix.close(leftover)
        let stale = refusalOf("ci", socket)
        check stale.cause == "crcNoAnswer"
        check stale.failedEndpoint == ciSocket
        check stale.osError == ECONNREFUSED
        discard posix.unlink(ciSocket.cstring)
        # Mode 0000 under the private policy: the client's own trust check
        # refuses it before any connect. Not a kernel denial, although
        # `access(2)` on the path says EACCES.
        let unreadable = listenOn(ciSocket)
        prerequisite chmod(ciSocket.cstring, Mode(0)) == 0
        prerequisite access(ciSocket.cstring, W_OK) != 0 and errno == EACCES
        let untrusted = refusalOf("ci", socket)
        check untrusted.cause == "crcUntrusted"
        check untrusted.osError == 0
        check untrusted.failedEndpoint == ciSocket
        check "refusing mode 0000" in untrusted.msg
        discard posix.close(unreadable)
        discard posix.unlink(ciSocket.cstring)
        # A class socket whose "daemon" never answers the Hello.
        let wedged = listenOn(ciSocket)
        let silent = refusalOf("ci", socket)
        check silent.cause == "crcNoAnswer"
        check silent.failedEndpoint == ciSocket
        check silent.osError == 0
        discard posix.close(wedged)
        discard posix.unlink(ciSocket.cstring)
        # A shared endpoint whose path does not fit `sun_path`, beside a
        # class socket path that does: no class socket, so the client went
        # to the shared endpoint and could not even form its address. That
        # is not "no answer", which a launcher answers by starting a daemon
        # and trying again.
        let longShared = root / (repeat('s', 110) & ".sock")
        prerequisite ciSocket.len < 100 and not fileExists(ciSocket),
          "the class socket beside it fits, and there is none"
        let tooLong = refusalOf("ci", longShared)
        check tooLong.cause == "crcPathTooLong"
        check tooLong.failedEndpoint == longShared
        check tooLong.osError == 0
        # A class socket path that does not fit: nothing was tried.
        let deep = root / repeat('d', 60) / repeat('e', 40)
        createDir(deep)
        let deepClass = refusalOf(repeat('c', 40), deep / "rq.sock")
        check deepClass.cause == "crcPathTooLong"
        check deepClass.failedEndpoint == ""
        # THE MESSAGE SAYS WHERE THE CLIENT WENT. A refusal at the class
        # socket says the client did not fall back to the shared one; a
        # refusal reached by falling back to the shared endpoint must not
        # say that, and a shared endpoint whose path cannot even be formed
        # is not "no daemon answered".
        check "does not fall back to the shared socket" in stale.msg
        check "does not fall back to the shared socket" notin nothing.msg
        check "does not fall back to the shared socket" notin tooLong.msg
        check "no daemon answered" notin tooLong.msg
        check "does not fit this platform's socket address" in tooLong.msg
        # An endpoint kind with no class sockets at all (`endpointUnsupported`,
        # what `defaultEndpoint` answers on a platform with neither Unix
        # sockets nor named pipes): not an invalid class, and its hint must
        # not tell the user to name a valid one.
        try:
          var client = connectForClass("ci", Endpoint(
              kind: endpointUnsupported),
            "rqcr")
          client.close()
          check false
        except ClassSocketRefusedError as error:
          checkpoint error.msg
          check $error.cause == "crcUnsupportedEndpoint"
          check error.failedEndpoint == ""
          let hint = failureHint(ConnectFailure(kind: cfkClassRefused,
            endpoint: error.failedEndpoint, classCause: error.cause,
            classSocket: error.socketPath))
          checkpoint hint
          check "Name a valid class" notin hint
          check "no RunQuota endpoint" in hint
        # A pipe name longer than Windows allows is refused as too long
        # before any open, as a Unix socket path that does not fit
        # `sun_path` is, and not left to `CreateFileW`'s own error, which a
        # launcher would read as "no answer". The bound is the name's own,
        # so it is checked the same way on every host.
        let pipePrefix = "\\\\.\\pipe\\"
        let overlong = pipePrefix & repeat('p', windowsPipeNameLimit -
          pipePrefix.len + 1)
        let longest = pipePrefix & repeat('p', windowsPipeNameLimit -
          pipePrefix.len)
        var overlongRaised = ""
        try:
          discard connectEndpoint(Endpoint(kind: endpointNamedPipe,
            path: overlong))
        except EndpointPathTooLongError:
          overlongRaised = "EndpointPathTooLongError"
        except CatchableError as error:
          overlongRaised = $error.name & ": " & error.msg
        check overlongRaised == "EndpointPathTooLongError"
        var longestRaised = ""
        try:
          discard connectEndpoint(Endpoint(kind: endpointNamedPipe,
            path: longest))
        except EndpointPathTooLongError:
          longestRaised = "EndpointPathTooLongError"
        except CatchableError:
          longestRaised = "another error"
        check longestRaised == "another error"
        # A class socket whose daemon answers the Hello with an RQSP Error.
        let env = newStringTable(modeCaseSensitive)
        for key, value in envPairs(): env[key] = value
        env[RefusingListenerRole] = ciSocket
        var standIn = startProcess(getAppFilename(), env = env,
          options = {poParentStreams})
        defer: stopOwned(standIn)
        for _ in 0 ..< 1200:
          if fileExists(ciSocket & ".ready") or not standIn.running: break
          sleep(25)
        prerequisite fileExists(ciSocket & ".ready"),
          "the refusing stand-in is listening"
        let answeredNo = refusalOf("ci", socket)
        check answeredNo.cause == "crcDaemonRefused"
        check answeredNo.failedEndpoint == ciSocket
        check "refuses every client" in answeredNo.msg

    test "no class failure runs the command unleased":
      let root = scratchDir("clsrefuse")
      defer: removeDir(root)
      let socket = root / "rq.sock"
      let env = privateEnv(socket)
      # Nothing at all: no daemon, no class socket. The hint names starting
      # the daemon, not only the host file's say over who may claim.
      let nothing = runWithClass(env, "ci")
      refused(nothing, "ci", root / "class-ci.sock")
      check "runquota daemon start" in nothing.output
      # The launcher names the path whose connect failed: the shared
      # endpoint, since there was no class socket to connect to.
      check ("cannot use the RunQuota daemon at " & socket & ": class ci " &
        "refused, ENOENT") in nothing.output
      check "The class has no socket of its own" in nothing.output
      # An invalid class.
      let invalid = runWithClass(env, "c i")
      refused(invalid, "c i", "")
      check "Name a valid class in RUNQUOTA_CLASS" in invalid.output
      # A class socket path too long for the platform.
      let deep = root / repeat('d', 60) / repeat('e', 40)
      createDir(deep)
      let deepEnv = privateEnv(deep / "rq.sock")
      let deepRun = runWithClass(deepEnv, repeat('c', 40))
      refused(deepRun, repeat('c', 40), "")
      check "shorten the endpoint's directory" in deepRun.output
      check "runquota daemon start" notin deepRun.output
      # A shared endpoint too long for the platform, beside a class socket
      # path that fits: refused, and not told to start a daemon that could
      # never be reached there.
      let longShared = root / (repeat('s', 110) & ".sock")
      let longRun = runWithClass(privateEnv(longShared), "ci")
      refused(longRun, "ci", longShared)
      check "shorten the endpoint's directory" in longRun.output
      check "runquota daemon start" notin longRun.output
      # A leftover class socket nobody listens on.
      let leftover = listenOn(root / "class-ci.sock")
      discard posix.close(leftover)
      refused(runWithClass(env, "ci"), "ci", root / "class-ci.sock")
      discard posix.unlink((root / "class-ci.sock").cstring)
      # A class socket whose "daemon" never answers the Hello.
      let wedged = listenOn(root / "class-ci.sock")
      refused(runWithClass(env, "ci"), "ci", root / "class-ci.sock")
      discard posix.close(wedged)
      discard posix.unlink((root / "class-ci.sock").cstring)

    test "a class socket that answers for another class is refused":
      let root = scratchDir("clswrong")
      defer: removeDir(root)
      let socket = root / "rq.sock"
      let env = privateEnv(socket)
      # A real daemon declaring `gpu`, whose socket is linked where `ci`'s
      # would be: the HelloOk names gpu (no class, where the daemon serves
      # no class sockets and the shared socket is linked instead).
      writeFile(root / "host.toml", Head & "[reservation.gpu]\n")
      var daemon = launchOwned(root, socket, env,
        daemonArgs(root, socket, @["--cpu-milli", "4000"]),
        what = "the private daemon")
      var stopped = false
      defer:
        if not stopped: stopOwned(daemon)
      prerequisite symlinkExists(root / "class-ci.sock") == false
      createSymlink(root / "class-gpu.sock", root / "class-ci.sock")
      # A link is not a socket: refused before any connect.
      refused(runWithClass(env, "ci"), "ci", root / "class-ci.sock")
      withClientEnv:
        let link = refusalOf("ci", socket)
        check link.cause == "crcUntrusted"
        check link.failedEndpoint == root / "class-ci.sock"
      discard posix.unlink((root / "class-ci.sock").cstring)
      # The socket that answers in `ci`'s place: `gpu`'s class socket where
      # the daemon serves class sockets, its shared socket (which answers
      # for no class) where it serves none.
      let (answering, answeredFor) =
        if ClassSocketsServed: (root / "class-gpu.sock", "answered for class gpu")
        else: (socket, "answered for no class")
      prerequisite posix.link(answering.cstring,
        (root / "class-ci.sock").cstring) == 0
      refused(runWithClass(env, "ci"), "ci", root / "class-ci.sock")
      check answeredFor in runWithClass(env, "ci").output
      withClientEnv:
        let wrong = refusalOf("ci", socket)
        check wrong.cause == "crcWrongClass"
        check wrong.failedEndpoint == root / "class-ci.sock"
      discard posix.unlink((root / "class-ci.sock").cstring)
      # And the declared class is served, the command run under a lease:
      # on its class socket where the daemon serves them, on the shared
      # socket where it serves none (the client falls back there when the
      # class has no socket, and such a daemon accepts the class block).
      let served = runWithClass(env, "gpu")
      checkpoint served.output
      check served.code == 0
      # A stopped daemon (both sockets unlinked): refused, not standalone.
      stopOwned(daemon)
      stopped = true
      check not isSocket(root / "class-gpu.sock")
      refused(runWithClass(env, "gpu"), "gpu", root / "class-gpu.sock")

when not defined(posix):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_class_socket_client_refusals", "POSIX",
    "class sockets are Unix-domain sockets")
