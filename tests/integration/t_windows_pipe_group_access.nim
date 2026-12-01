## OPERATOR DECISION, 2026-12-01 (recorded in full in `reprobuild-pm`
## `issues/2026-11-12-the-windows-host-wide-pipe-is-neither-shared-nor-protected-against-squatting.md`):
## "a runquota group, matching Linux and macOS... owner = the daemon
## account (LocalSystem or the configured service account); DACL = the
## daemon account and SYSTEM full control, the runquota group read/write,
## nobody else; the same for class pipes."
##
## THE BUG THIS CLOSES. `createServerPipe` passed a `nil` security
## descriptor, so Windows computed the pipe's owner from the creating
## token's `TokenOwner` -- `BUILTIN\Administrators` for an elevated or
## `LocalSystem` token, not the account actually running the daemon
## (`TokenUser`). The client's owner check (`connectEndpoint.
## requireTrustedPipeOwner`, landed earlier) is `TokenUser`-based, so it
## refused the real, properly-installed daemon's own pipe -- not only a
## squatter's. And the pipe's DACL admitted only its creator (and SYSTEM),
## so no second account could even reach it to be judged.
##
## THIS TEST: a real daemon, a real local group created for the test (not
## the literal name `runquota`, so it never collides with one a real
## install already has; named via `RUNQUOTA_ENDPOINT_GROUP`, the SAME
## variable `rendezvousPolicy`'s POSIX branch reads, matching Linux and
## macOS), and the daemon's own pipe handle's REAL owner and DACL read
## back with `GetSecurityInfo` -- never `GetNamedPipeServerProcessId`.
##
## NO MOCKS: `windows_daemon_fixture`'s real `runquotad`, a real Windows
## local group made and removed with `net localgroup`, and the daemon's
## own pipe handle, not a constructed stand-in.
when defined(windows):
  import std/[os, osproc, sequtils, unittest, winlean]

  import runquota_ipc
  import runquota_host_windows/security as windowsSecurity
  import windows_daemon_fixture
  from runquota_core/child_process import readToEnd

  const TestGroupPrefix = "rqm-pipe-group-test-"

  proc netLocalGroup(args: varargs[string]): int =
    var argSeq: seq[string] = @["localgroup"]
    for a in args: argSeq.add(a)
    var process = startProcess("net.exe", args = argSeq,
      options = {poStdErrToStdOut})
    discard process.outputStream.readToEnd()
    result = process.waitForExit()
    process.close()

  proc makeTestGroup(name: string): bool =
    netLocalGroup(name, "/add") == 0

  proc removeTestGroup(name: string) =
    discard netLocalGroup(name, "/delete")

  suite "the daemon's named pipe carries the operator's decided security":
    test "the pipe's owner is this daemon's own account, not an elevated token's default":
      ## Closes the "refuses the real daemon" half directly: before this
      ## fix, an elevated/LocalSystem daemon's own pipe measured owner
      ## `BUILTIN\Administrators`, which the client's `TokenUser`-based
      ## check never accepts. NOT A MUTATION GUARD ON EVERY HOST: reverting
      ## `createServerPipe` to pass `nil` again was confirmed, on THIS
      ## test's own session, to leave this assertion green -- an ordinary
      ## interactive elevation here does not reproduce the `TokenOwner !=
      ## TokenUser` split the issue measured on the shipped MSI service's
      ## true `LocalSystem` token, so this check alone cannot be trusted
      ## to catch that regression on every host. The next test (the
      ## group's DACL entry) DOES go red on the same revert, on every
      ## host, because it is the same descriptor being withheld either
      ## way -- that is this fix's real mutation guard; this one is a
      ## positive confirmation of the owner this host's daemon actually
      ## gets, kept because it is still the one assertion ct-review's own
      ## wording ("lets the real elevated daemon pass the client owner
      ## check") is literally about.
      var daemon = startDaemon("rqm-pipe-owner", 4000)
      defer: stop(daemon)
      let endpoint = Endpoint(kind: endpointNamedPipe, path: daemon.pipe)
      var conn = connectEndpoint(endpoint)
      defer: conn.close()
      let handle = Handle(conn.pipeHandle)
      let info = windowsSecurity.kernelObjectSecurity(handle)
      check info.errorCode == 0
      check info.ownerSid == windowsSecurity.processUserSid()

    test "a member of a configured group reaches the pipe at the DACL, even though it is not the daemon's own account":
      ## The OS-level half: the DACL's ALLOW entries name the configured
      ## group with read+write, which is what lets a genuinely different
      ## account's `CreateFileW` succeed at all -- the client-side owner
      ## check (a separate, already-tested layer) is what then decides
      ## whether that account is TRUSTED, which is not this test's
      ## question. Mutation: dropping the group entry from
      ## `initPipeSecurity`'s ACL -- the DACL no longer names this test's
      ## group at all.
      let groupName = TestGroupPrefix & $getCurrentProcessId()
      let madeGroup = makeTestGroup(groupName)
      if not madeGroup:
        echo "  NOT RUN: could not create a local group (net localgroup " &
          "/add failed) -- needs the right to manage local groups"
        check false
      else:
        defer: removeTestGroup(groupName)
        putEnv("RUNQUOTA_ENDPOINT_GROUP", groupName)
        defer: delEnv("RUNQUOTA_ENDPOINT_GROUP")
        var daemon = startDaemon("rqm-pipe-group", 4000)
        defer: stop(daemon)
        let endpoint = Endpoint(kind: endpointNamedPipe, path: daemon.pipe)
        var conn = connectEndpoint(endpoint)
        defer: conn.close()
        let handle = Handle(conn.pipeHandle)
        let info = windowsSecurity.kernelObjectSecurity(handle)
        check info.errorCode == 0
        let groupSid = lookupLocalAccountSid(groupName)
        check groupSid.len > 0
        let groupSidText = sidText(groupSid)
        let granted = info.aces.anyIt(it.sidKnown and it.sid == groupSidText and
          it.aceType == 0) # ACCESS_ALLOWED_ACE_TYPE
        check granted

    test "a group that does not resolve degrades: the daemon still serves its own account, the DACL simply names no group":
      ## The POSIX-matching degradation rule (`rendezvousPolicy`'s own:
      ## "a host without that group yields -1... changes the scope" --
      ## here, there is no scope to change, only a DACL entry to omit):
      ## an unprovisioned host's missing group must never refuse to
      ## serve, and must never crash building the descriptor. Mutation:
      ## `initPipeSecurity` raising, or `createServerPipe` refusing, when
      ## `lookupLocalAccountSid` returns empty.
      let missingGroup = TestGroupPrefix & "missing-" & $getCurrentProcessId()
      putEnv("RUNQUOTA_ENDPOINT_GROUP", missingGroup)
      defer: delEnv("RUNQUOTA_ENDPOINT_GROUP")
      var daemon = startDaemon("rqm-pipe-group-missing", 4000)
      defer: stop(daemon)
      let endpoint = Endpoint(kind: endpointNamedPipe, path: daemon.pipe)
      var conn = connectEndpoint(endpoint)
      defer: conn.close()
      check conn.pipeHandle != 0
      let info = windowsSecurity.kernelObjectSecurity(Handle(conn.pipeHandle))
      check info.errorCode == 0
      check info.ownerSid == windowsSecurity.processUserSid()
      let groupSid = lookupLocalAccountSid(missingGroup)
      check groupSid.len == 0

when not defined(windows):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_windows_pipe_group_access", "Windows",
    "it tests the explicit owner and DACL a Windows named pipe is created with")
