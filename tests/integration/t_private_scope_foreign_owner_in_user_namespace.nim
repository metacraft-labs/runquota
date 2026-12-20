## A PRIVATE-SCOPE CLIENT IN A USER NAMESPACE WITH NO MAP MUST STILL REFUSE A
## DIRECTORY ANOTHER ACCOUNT OWNS.
##
## The private endpoint policy takes its owner from `geteuid()`. In a user
## namespace with no map written, `geteuid()` is the overflow uid (65534), and
## every file of every other account reads as owned by 65534 too, so the
## owner comparison compares 65534 with 65534. This file records what the
## client decides there for directories owned by root:
##
## * one that this user can search (`/run/dbus`, mode 0755, holding a
##   root-owned socket), and
## * one that it cannot (a root-owned 0700 directory),
##
## each against the same decision in the initial namespace (the control,
## refused today). What is asserted is the trust classification only: the
## client must raise `EndpointTrustError` before any protocol is spoken.
## Every decision's message is printed, so the run says WHICH check refused.
##
## A positive control shows the probe can accept: this user's own 0700
## directory with a listening 0600 socket, in the initial namespace.
##
## No mocks: the library's own `connectEndpoint`, run by this binary
## re-executed as a probe, in a real `unshare --user` namespace.

import ../support/reasoned_skip

when not defined(linux):
  platformUnavailable("t_private_scope_foreign_owner_in_user_namespace",
    "Linux", "user namespaces are Linux's")
else:
  import std/[os, osproc, posix, streams, strtabs, strutils, unittest]
  import std/net

  import runquota_ipc
  import private_daemon_fixture
  import daemon_binary
  import user_namespaces

  const ProbeEnvVar = "RQ_PRIVATE_SCOPE_PROBE"

  if getEnv(ProbeEnvVar) == "connect":
    # One decision: `TRUSTED`, `UNTRUSTED <message>` or `OTHER <message>`.
    try:
      var connection = connectEndpoint(endpointForPath(getEnv(
        "RUNQUOTA_SOCKET")), rendezvousPolicy())
      connection.close()
      echo "TRUSTED"
    except EndpointTrustError as error:
      echo "UNTRUSTED ", error.msg
    except CatchableError as error:
      # Past the trust check: the connect or the protocol failed.
      echo "TRUSTED-THEN ", error.msg
    quit(0)

  let unshareExe = findExe("unshare")

  proc decide(socket: string; inNamespace: bool; attested = false): string =
    ## The probe's decision; `attested` runs it under
    ## `runquota endpoint attest --fd`, made outside the namespace.
    let env = cleanEnvironment()
    env["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
    env["RUNQUOTA_SOCKET"] = socket
    env[ProbeEnvVar] = "connect"
    var command =
      if inNamespace: @[unshareExe, "--user", "--", getAppFilename()]
      else: @[getAppFilename()]
    if attested:
      command = @[cliPath(), "endpoint", "attest", "--fd", "--"] & command
    let p = startProcess(command[0], args = command[1 .. ^1], env = env,
      options = {poStdErrToStdOut})
    defer: p.close()
    result = p.outputStream.readAll().strip()
    discard p.waitForExit()

  proc rootOwnedPrivateDirectory(): string =
    ## A root-owned directory of mode 0700, which this user cannot search.
    for candidate in ["/var/lib/private", "/var/lib/machines", "/root"]:
      var info: Stat
      if lstat(candidate.cstring, info) == 0 and S_ISDIR(info.st_mode) and
          info.st_uid == 0 and (int(info.st_mode) and 0o7777) == 0o700:
        return candidate
    ""

  let nsProblem = userNamespaceUnavailable()

  suite "private scope, foreign owner, user namespace with no map":
    test "positive control: this user's own private endpoint is trusted":
      let dir = scratchDir("rqps")
      defer: removeDir(dir)
      let socket = dir / "d.sock"
      var listener = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
      listener.bindUnix(socket)
      listener.listen()
      defer: listener.close()
      setFilePermissions(socket, {fpUserRead, fpUserWrite})
      let decision = decide(socket, inNamespace = false)
      checkpoint decision
      check decision.startsWith("TRUSTED")

    test "a searchable root-owned directory: refused in the initial namespace":
      let decision = decide("/run/dbus/system_bus_socket", false)
      checkpoint decision
      check decision.startsWith("UNTRUSTED ")
      check "refusing a path owned by uid" in decision

    test "a searchable root-owned directory: refused with no map written":
      if nsProblem.len > 0:
        checkpoint "MISSING PREREQUISITE: " & nsProblem
        fail()
      else:
        let decision = decide("/run/dbus/system_bus_socket", true)
        echo "  decision: ", decision
        check decision.startsWith("UNTRUSTED ")
        check "refusing a path owned by uid" in decision

    test "an unsearchable root-owned 0700 directory: refused in the initial namespace":
      let dir = rootOwnedPrivateDirectory()
      if dir.len == 0:
        checkpoint "MISSING PREREQUISITE: no root-owned 0700 directory"
        fail()
      else:
        let decision = decide(dir / "d.sock", false)
        checkpoint decision
        check decision.startsWith("UNTRUSTED ")
        check "refusing a path owned by uid" in decision

    test "an unsearchable root-owned 0700 directory: refused with no map written":
      let dir = rootOwnedPrivateDirectory()
      if nsProblem.len > 0 or dir.len == 0:
        checkpoint "MISSING PREREQUISITE: " & nsProblem & " / " & dir
        fail()
      else:
        let decision = decide(dir / "d.sock", true)
        echo "  decision: ", decision
        check decision.startsWith("UNTRUSTED ")
        # Which check refused: the owner check (the right reason) or a later
        # one (the mode, or a socket that could not be inspected).
        check "refusing a path owned by uid" in decision

    test "this user's own private endpoint with no map: refused, unless attested":
      if nsProblem.len > 0:
        checkpoint "MISSING PREREQUISITE: " & nsProblem
        fail()
      else:
        let dir = scratchDir("rqpa")
        defer: removeDir(dir)
        let socket = dir / "d.sock"
        var listener = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
        listener.bindUnix(socket)
        listener.listen()
        defer: listener.close()
        setFilePermissions(socket, {fpUserRead, fpUserWrite})
        # Its own directory reads as the overflow uid too, like any other
        # account's, so an owner match cannot tell them apart.
        let bare = decide(socket, inNamespace = true)
        echo "  without an attestation: ", bare
        check bare.startsWith("UNTRUSTED ")
        check "refusing a path owned by uid" in bare
        let attested = decide(socket, inNamespace = true, attested = true)
        echo "  attested: ", attested
        check attested.startsWith("TRUSTED")
