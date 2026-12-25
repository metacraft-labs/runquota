## A NEW `runquota leases release --force` AGAINST AN OLDER DAEMON.
##
## `force` is one more byte of the request. A daemon from before it refuses
## the message and releases nothing; the person who typed the flag must read
## that this daemon does not know it, not that a payload was invalid.
##
## THE STUB, AND WHY IT IS ONE. An older `runquotad` cannot be built by a test
## of this tree, and the wording is the client's. So this binary, started
## again, listens in the daemon's place, frames its answers with the
## protocol's own encoders, and answers the request as such a daemon does.
## The client is the built `runquota`.
##
## CONTROLS: the same answer to a request without the flag, and another
## refusal to one with it, are passed on in the daemon's own words.
## Mutations: rewording every error of a forced request fails the third case,
## and rewording every malformed-payload answer the second.

when defined(posix):
  import std/[os, osproc, strtabs, strutils, unittest]

  import runquota_core
  import runquota_ipc
  import runquota_protocol
  import daemon_restart_fixture

  const
    StubVar = "RUNQUOTA_TEST_RELEASE_STUB"
    StubModeVar = "RUNQUOTA_TEST_RELEASE_STUB_MODE"
    OldWords = "invalid ReleaseLostLease payload"

  proc runStub(socketPath, mode: string) =
    ## One connection: `HelloOk`, then the refusal to the next request.
    var listener = bindEndpoint(unixEndpoint(socketPath))
    var connection = acceptConnection(listener)
    var frame: RqspFrame
    if not connection.receiveFrame(frame): quit(4)
    connection.sendFrame(encodeFrame(rqHelloOk, FrameFlagResponse,
      frame.header.requestId, encodeHelloOk(HelloOkMessage(
        selectedProtocolMajor: RqspProtocolMajor,
        selectedProtocolMinor: RqspProtocolMinor, daemonId: 7'u64,
        daemonVersion: "0.old",
        capabilities: defaultCapabilities("linux", "unix-socket",
          milliCpu(4000), bytes(1'u64 shl 30)),
        flow: defaultFlowControlLimits()))))
    if not connection.receiveFrame(frame): quit(5)
    let refusal =
      if mode == "malformed": diagnostic(diagProtocol, OldWords)
      else: diagnostic(diagDenied, "this client is refused")
    connection.sendFrame(encodeFrame(rqError,
      FrameFlagResponse or FrameFlagError, frame.header.requestId,
      encodeProtocolError(ProtocolErrorMessage(diagnostic: refusal))))
    let asked = frame.header.messageKind
    # Until the client is gone.
    discard connection.receiveFrame(frame)
    connection.close()
    listener.close()
    quit(if asked == rqReleaseLostLease: 0 else: 6)

  if getEnv(StubVar).len > 0:
    runStub(getEnv(StubVar), getEnv(StubModeVar))

  proc release(mode: string; flags: openArray[string]):
      tuple[code: int; output: string] =
    var scene = newScene("rqforce")
    defer: scene.cleanup()
    scene.prepareEndpointDir()
    var env = newStringTable(modeCaseSensitive)
    for key, value in scene.env: env[key] = value
    env[StubVar] = scene.socket
    env[StubModeVar] = mode
    let stub = startProcess(getAppFilename(), env = env,
      options = {poParentStreams})
    defer: killAndClose(stub)
    for _ in 0 ..< 500:
      if describePath(scene.socket) != "nothing": break
      sleep(10)
    result = scene.runquota(@["leases", "release", "7"] & @flags)
    # The stub ends with 0 only when it was asked for a release.
    doAssert stub.finishedWithin(10_000) and stub.peekExitCode() == 0,
      "the stub was not asked for a release: " & result.output

  suite "a daemon that does not know --force":
    test "the refusal says so in plain words, and that nothing was released":
      let answer = release("malformed", ["--force"])
      checkpoint answer.output
      check answer.code == 1
      check "does not know --force" in answer.output
      check "nothing was released" in answer.output
      check "0.old" in answer.output
      check "without the flag it releases" in answer.output
      check "payload" notin answer.output

    test "control: without the flag its own words are passed on":
      let answer = release("malformed", [])
      checkpoint answer.output
      check answer.code == 1
      check OldWords in answer.output
      check "--force" notin answer.output

    test "control: another refusal of a forced request is passed on":
      let answer = release("denied", ["--force"])
      checkpoint answer.output
      check answer.code == 1
      check "this client is refused" in answer.output
      check "does not know" notin answer.output
else:
  import ../support/reasoned_skip
  platformUnavailable("t_a_daemon_that_does_not_know_force", "POSIX",
    "its stub listens on a Unix-domain socket")
