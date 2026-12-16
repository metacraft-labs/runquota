## A path too long for the platform is a class refusal for that cause, even
## when it is raised outside `connectForClass`.
##
## RAN ON: every host (a pipe name is bounded on every host; a Unix socket
## path additionally on POSIX).
##
## `tryConnectDefault` turns every failure into a class refusal once
## `RUNQUOTA_CLASS` is named (`asClassRefusal`), so nothing that named a
## class runs unleased. An `EndpointPathTooLongError` that reaches its
## `OSError` arm (`osConnectFailure`) carries `ENAMETOOLONG` (or Windows'
## `ERROR_FILENAME_EXCED_RANGE`), which reads as `cfkOther`; mapping that to
## `crcNoAnswer` told the user to start a daemon -- and a launcher that
## retries on no answer retried for nothing -- for a path no daemon can
## ever listen at. It must map to `crcPathTooLong`, whose hint says to
## shorten the endpoint's directory.
##
## WHY THIS DRIVES THE TWO HALVES AND NOT `tryConnectDefault` ITSELF.
## Through the public entry points that path cannot be reached today:
## `defaultEndpoint` never raises `EndpointPathTooLongError`, and once a
## class is named `connectForClass` catches every such error itself
## (`attemptConnect`, `classEndpoint`) and raises a `ClassSocketRefusedError`
## with `crcPathTooLong` already. The mapping exists for the failures that
## arrive by another route, so this file raises a REAL
## `EndpointPathTooLongError` from `connectEndpoint` and hands it through the
## same two procs `tryConnectDefault` hands it through. Mutation: mapping
## `cfkOther` to `crcNoAnswer` whatever its error code (as before) fails
## the two path-too-long cases -- the "other failures keep their causes"
## case passes under that mutation, and guards the opposite one (mapping
## every OS error to `crcPathTooLong`); keeping `osError` makes the refusal
## claim a connect that was never made, and fails the `osError == 0` check.
##
## THE ROUTE THAT IS REACHABLE IS DRIVEN WHOLE. A class socket path too long
## for the platform reaches `tryConnectDefault` as a `ClassSocketRefusedError`
## with `crcPathTooLong`, and its `ConnectFailure` must say `pathTooLong`
## too: a caller that reads the flag must not get a different answer from
## the one `classCause` gives. The last suite points `RUNQUOTA_SOCKET` at an
## endpoint whose own path fits but whose class socket path does not, names
## a class, and calls `tryConnectDefault`. Mutation: leaving `pathTooLong`
## false in that arm (as before) fails it. No daemon is needed: nothing is
## connected, because the path is refused before any connect.
##
## No mocks: the error is the one the client's own connect raises.

import std/[os, strutils, unittest]
import runquota_client
import runquota_ipc

proc pathTooLongFailure(endpoint: Endpoint;
    raised: var string): ConnectFailure =
  ## What `tryConnectDefault`'s `OSError` arm makes of connecting to
  ## `endpoint`; `raised` names what the connect raised, which must be
  ## `EndpointPathTooLongError`.
  try:
    discard connectEndpoint(endpoint)
    raised = "nothing"
  except EndpointPathTooLongError as error:
    raised = "EndpointPathTooLongError"
    return osConnectFailure(endpoint.path, error.errorCode, error.msg,
      pathTooLong = true)
  except CatchableError as error:
    raised = $error.name & ": " & error.msg

# Templates, not procs: `check` marks the enclosing test failed only when
# it expands inside the test's body.
template checkPathTooLong(failure: ConnectFailure; path: string) =
  let refusal = asClassRefusal(failure, "ci")
  check refusal.kind == cfkClassRefused
  check $refusal.classCause == "crcPathTooLong"
  check refusal.endpoint == path
  check refusal.osError == 0
  check "class ci refused" in refusal.errorName
  let hint = failureHint(refusal)
  checkpoint hint
  check "shorten the endpoint's directory" in hint
  check "start it" notin hint

suite "a path too long outside connectForClass is a class refusal for it":
  test "an overlong pipe name":
    let name = "\\\\.\\pipe\\" & repeat('p', windowsPipeNameLimit)
    var raised = ""
    let failure = pathTooLongFailure(Endpoint(kind: endpointNamedPipe,
      path: name), raised)
    check raised == "EndpointPathTooLongError"
    checkpoint failure.errorName & ": " & failure.detail
    check failure.detail.contains("too long")
    checkPathTooLong(failure, name)

  when defined(posix):
    test "a Unix socket path that does not fit sun_path":
      let path = "/tmp/" & repeat('d', 200) & "/runquotad.sock"
      var raised = ""
      let failure = pathTooLongFailure(Endpoint(kind: endpointUnixSocket,
        path: path), raised)
      check raised == "EndpointPathTooLongError"
      checkpoint failure.errorName & ": " & failure.detail
      check failure.errorName == "ENAMETOOLONG"
      checkPathTooLong(failure, path)

  test "other failures keep their causes":
    # Mutation: mapping every OS error to crcPathTooLong fails this.
    let notListening = ConnectFailure(kind: cfkNotListening,
      endpoint: "/x.sock", errorName: "ECONNREFUSED", osError: 111)
    check $asClassRefusal(notListening, "ci").classCause == "crcNoAnswer"
    let other = ConnectFailure(kind: cfkOther, endpoint: "/x.sock",
      errorName: "error", detail: "something else")
    check $asClassRefusal(other, "ci").classCause == "crcNoAnswer"
    check not asClassRefusal(other, "ci").pathTooLong

proc withEnv(name, value: string; body: proc ()) =
  ## Runs `body` with `name` set to `value`, restoring what was there.
  let had = existsEnv(name)
  let previous = getEnv(name)
  putEnv(name, value)
  try:
    body()
  finally:
    if had: putEnv(name, previous)
    else: delEnv(name)

suite "tryConnectDefault: a class socket path too long says pathTooLong":
  test "the ClassSocketRefusedError route sets pathTooLong with its cause":
    # An endpoint whose own path fits the platform but whose class socket
    # path, `class-ci.sock` (or `class-ci`) in place of its last component,
    # does not.
    let endpoint =
      when defined(windows):
        # 9 + 240 + 2 = 251 code units; the class pipe is 9 + 240 + 9 = 258.
        "\\\\.\\pipe\\" & repeat('p', 240) & "\\s"
      else:
        # Shorter than `unixSocketPathLimit` by its NUL; the class socket
        # path is 12 bytes longer, past it.
        "/" & repeat('d', unixSocketPathLimit - 5) & "/s"
    var failure: ConnectFailure
    var client: RunQuotaClient
    var connected = true
    withEnv("RUNQUOTA_SOCKET", endpoint, proc () =
      withEnv(ClassEnvVar, "ci", proc () =
        connected = tryConnectDefault(client, failure)))
    check not connected
    checkpoint failure.errorName & ": " & failure.detail
    check failure.kind == cfkClassRefused
    check $failure.classCause == "crcPathTooLong"
    check failure.pathTooLong
    check failure.osError == 0
    check "shorten the endpoint's directory" in failureHint(failure)
