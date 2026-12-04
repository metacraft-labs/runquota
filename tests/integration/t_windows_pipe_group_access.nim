## OPERATOR DECISION, 2026-12-01, so that the Windows host-wide pipe is both
## shared and protected against squatting: "a runquota group, matching Linux and macOS... owner = the daemon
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
  import std/[os, osproc, sequtils, strutils, unittest, winlean]

  import runquota_ipc
  import runquota_host_windows/security as windowsSecurity
  import windows_daemon_fixture
  import daemon_binary
  import pinned_cpu_pressure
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

  proc addGroupMember(group, member: string): bool =
    netLocalGroup(group, member, "/add") == 0

  # ---------------------------------------------------------------------
  # A one-shot Windows SERVICE (`sc.exe create`/`start`/`delete`) running
  # `tests/support/rq_identity_service`: the only way anything runs as a
  # well-known account with no interactive logon (`NT AUTHORITY\
  # NetworkService`, the never-administrator identity below) or as
  # `LocalSystem` specifically, rather than this session's own elevated
  # account. Built once, in the preflight.
  var identityServiceBinary = ""
  var scratchDir = ""
  var preflightOk = false

  proc grantEveryoneModify(path: string): bool =
    ## The real bug behind the empty-output failures below, found only
    ## after two quoting-based hypotheses were tried and disproven by
    ## rebuild-and-rerun: `%LOCALAPPDATA%\Temp` carries NO ace for
    ## anyone but SYSTEM, Administrators, and this session's own account
    ## (confirmed with `icacls`) -- so `NT AUTHORITY\NetworkService`
    ## cannot even traverse into a scratch dir placed there, and
    ## `StartService` fails with `ERROR_ACCESS_DENIED` BEFORE the
    ## identity-service process ever runs, before it ever touches the
    ## pipe. Confirmed by hand: granting `Everyone:(OI)(CI)M` on the
    ## scratch dir turned that same failing `sc start` into
    ## `START_PENDING` with a real PID. Every path the non-member and
    ## LocalSystem-reader tests hand to `runAsAccount`/`startDaemonService`
    ## (the identity-service binary, each `outFile`/`.bat` script, each
    ## daemon's own output/stop-flag files) must live under a directory
    ## granted here, not bare `getTempDir()`.
    var process = startProcess("icacls.exe",
      args = [path, "/grant", "Everyone:(OI)(CI)M"],
      options = {poStdErrToStdOut})
    let output = process.outputStream.readToEnd()
    let code = process.waitForExit()
    process.close()
    if code != 0:
      echo "  icacls grant on " & path & " failed: " & output
    code == 0

  proc scRun(args: varargs[string]): tuple[code: int, output: string] =
    var argSeq: seq[string] = @[]
    for a in args: argSeq.add(a)
    var process = startProcess("sc.exe", args = argSeq,
      options = {poStdErrToStdOut})
    let text = process.outputStream.readToEnd()
    result = (process.waitForExit(), text)
    process.close()

  proc serviceStopped(name: string): bool =
    let (_, output) = scRun("query", name)
    "STOPPED" in output or "does not exist" in output or "1060" in output

  proc deleteServiceIfPresent(name: string) =
    discard scRun("delete", name)

  proc runAsAccount(name, account, outFile: string;
                    commandParts: openArray[string]; waitSeconds = 60):
      string =
    ## `rq_identity_service run`: `cmd.exe /c <script>` as `account`,
    ## waited on until it reports stopped. The actual command goes into a
    ## tiny .bat FILE, not inline in the service's own `binPath` --
    ## `binPath` already needs quoting for the embedded `outFile` path
    ## (which contains no spaces here but is quoted defensively), and a
    ## second, DIFFERENT round of quoting for a multi-token inline
    ## command (`set X=Y && "C:\...\runquota.exe" ...`) breaks on the
    ## nested quotes: confirmed empirically -- the service ran, but with
    ## a mis-assembled command line, producing empty output instead of
    ## the real refusal text a manual, carefully-quoted `sc.exe create`
    ## of the exact same command produces. One path, no embedded quotes
    ## for `sc.exe`'s own command line to mis-split.
    removeFile(outFile)
    let scriptPath = outFile & ".bat"
    writeFile(scriptPath, commandParts.join(" ") & "\r\n")
    deleteServiceIfPresent(name)
    # NEITHER path is quoted here, even though both are passed on to
    # `sc.exe create`'s own `binPath=` as ONE value that DOES need
    # quoting (it contains spaces, from " run " and the separators) --
    # that quoting is `scRun`'s job (via `startProcess`'s own argument
    # escaping), done exactly once. Adding a second, inner pair of
    # literal `"` characters around `outFile` here, as an earlier version
    # did, confused that escaping: the service ran, but received a
    # mis-split command line and produced no output, confirmed by
    # reproducing it by hand and removing the inner quotes to fix it.
    # Neither path actually contains a space, so neither needs its own
    # quoting regardless.
    let binPath = identityServiceBinary & " run " & outFile & " " &
      scriptPath
    discard scRun("create", name, "binPath=", binPath, "obj=", account,
      "type=", "own", "start=", "demand")
    discard scRun("start", name)
    for _ in 0 ..< waitSeconds * 10:
      if serviceStopped(name): break
      sleep(100)
    deleteServiceIfPresent(name)
    if fileExists(outFile): readFile(outFile) else: ""

  proc setServiceEnvironment(name: string; vars: openArray[(string, string)]):
      bool =
    ## The SCM gives a service process a fresh environment built from the
    ## machine defaults, NOT this test process's own (`putEnv`'d)
    ## environment -- a `daemonize`d `runquotad` under `LocalSystem` never
    ## sees `RUNQUOTA_ENDPOINT_GROUP` otherwise, and builds its pipe's DACL
    ## from the default `runquota` group instead of this test's own
    ## dynamically-created one, so every reader this test expects to be
    ## admitted gets `CreateFileW`-refused -- confirmed empirically (the
    ## identity-service process WAS running as the right account by then;
    ## the failure moved from `StartService` denial, fixed separately
    ## above, to `CreateFileW` denial here). `reg.exe`'s own `\0`
    ## separator convention sets the standard, documented per-service
    ## `Environment` REG_MULTI_SZ value that the SCM merges into the
    ## service process's environment on every subsequent start -- and from
    ## there, plain inheritance (`startProcess` with no explicit `env=`)
    ## carries it on into the daemon `rq_identity_service` launches.
    var value = "" # `reg.exe`'s own literal `\0` text marks a REG_MULTI_SZ
                    # separator; an actual embedded NUL byte here would
                    # truncate the argument before it ever reaches reg.exe.
    for (key, val) in vars:
      if value.len > 0: value.add("\\0")
      value.add(key & "=" & val)
    let keyPath = "HKLM\\SYSTEM\\CurrentControlSet\\Services\\" & name
    var process = startProcess("reg.exe",
      args = ["add", keyPath, "/v", "Environment", "/t", "REG_MULTI_SZ",
        "/d", value, "/f"],
      options = {poStdErrToStdOut})
    let output = process.outputStream.readToEnd()
    let code = process.waitForExit()
    process.close()
    if code != 0:
      echo "  reg add on " & keyPath & " failed: " & output
    code == 0

  proc startDaemonService(name, account, outFile, stopFlag, exePath: string;
                          args: openArray[string];
                          env: openArray[(string, string)] = []) =
    removeFile(outFile)
    removeFile(stopFlag)
    deleteServiceIfPresent(name)
    var allArgs = @["daemonize", outFile, stopFlag, exePath]
    for a in args: allArgs.add(a)
    let binPath = identityServiceBinary & " " & allArgs.join(" ")
    discard scRun("create", name, "binPath=", binPath, "obj=", account,
      "type=", "own", "start=", "demand")
    if env.len > 0:
      discard setServiceEnvironment(name, env)
    discard scRun("start", name)

  proc stopDaemonService(name, stopFlag: string) =
    try: writeFile(stopFlag, "stop\n")
    except CatchableError: discard
    for _ in 0 ..< 300:
      if serviceStopped(name): break
      sleep(100)
    deleteServiceIfPresent(name)

  suite "pipe_group_access_preflight":
    test "the identity-service helper builds (needed for the non-member and LocalSystem cases)":
      let compiler = findExe("nim")
      check compiler.len > 0
      if compiler.len > 0:
        let toolDir = getTempDir() / ("rqpipesec" & $getCurrentProcessId())
        createDir(toolDir)
        let granted = grantEveryoneModify(toolDir)
        check granted
        let binaryPath = toolDir / "rq_identity_service.exe"
        let args = @["c", "--os:windows", "--threads:on", "--hints:off",
          "--nimcache:build/nimcache/rq_identity_service_preflight",
          "--out:" & binaryPath, "tests/support/rq_identity_service.nim"]
        let build = execProcess(compiler, args = args,
          options = {poStdErrToStdOut})
        if not fileExists(binaryPath):
          echo "  failed to build rq_identity_service:"
          echo build
        check fileExists(binaryPath)
        identityServiceBinary = binaryPath
        scratchDir = toolDir
        preflightOk = granted and fileExists(binaryPath)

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

    test "a non-member account is refused by the DACL, not merely by trust":
      ## Attack-shaped: a real, never-administrator
      ## account (`NT AUTHORITY\NetworkService`, which has no interactive
      ## logon -- reached through a one-shot Windows service, the only way
      ## anything runs as it) that is NOT a member of this test's group
      ## gets `ERROR_ACCESS_DENIED` straight out of `CreateFileW`, before
      ## `requireTrustedPipeOwner` ever runs -- the DACL itself is the
      ## gate, not only the client-side owner check layered on top of it.
      ## Mutation: dropping the group entry (or widening the DACL to
      ## Everyone) in `initPipeSecurity` -- NetworkService would then
      ## reach the owner check instead, and get refused for a DIFFERENT
      ## reason (not trusted), which this test's exact message check
      ## would catch.
      if not preflightOk:
        echo "  NOT RUN: the identity-service preflight did not succeed"
        check false
      else:
        var daemon = startDaemon("rqm-pipe-nonmember", 4000)
        defer: stop(daemon)
        let outFile = scratchDir / ("rqpipesec-nonmember-" &
          $getCurrentProcessId() & ".txt")
        let command = @["set", "RUNQUOTA_SOCKET=" & daemon.pipe, "&&",
          absolutePath(cliPath()), "status", "--json"]
        let output = runAsAccount("RqPipeSecNonMember",
          "NT AUTHORITY\\NetworkService", outFile, command)
        checkpoint "NetworkService's attempt: " & output
        check "denied" in output or "Access is denied" in output

    test "the real LocalSystem service's pipe passes the client's owner check":
      ## Closes the gap the owner-only test above cannot: `runquotad` run
      ## as a genuine Windows SERVICE under `LocalSystem` (not merely this
      ## session's own elevated account, which happened not to reproduce
      ## the `TokenOwner != TokenUser` split) is reached by a reader that
      ## is DEFINITELY not the daemon's own account and DEFINITELY not
      ## literally `LocalSystem` either (`NT AUTHORITY\NetworkService`,
      ## a member of the test group so the DACL admits it) -- so a
      ## successful connection can only be explained by
      ## `requireTrustedPipeOwner`'s literal `LocalSystemSid` anchor
      ## firing. (NetworkService, not this test's own long-running
      ## process: Windows tokens are fixed at logon, so THIS process
      ## could never observe a group it joins mid-run -- confirmed
      ## empirically -- while a fresh SCM logon, which is what starting
      ## NetworkService as a service is, always reads current
      ## membership.) Mutation: as the owner test above, or dropping the
      ## `LocalSystemSid` anchor from `trustedDaemonOwnerSids`.
      if not preflightOk:
        echo "  NOT RUN: the identity-service preflight did not succeed"
        check false
      else:
        let groupName = TestGroupPrefix & "ls-" & $getCurrentProcessId()
        let madeGroup = makeTestGroup(groupName)
        if not madeGroup:
          echo "  NOT RUN: could not create a local group"
          check false
        else:
          defer: removeTestGroup(groupName)
          check addGroupMember(groupName, "NT AUTHORITY\\NetworkService")
          putEnv("RUNQUOTA_ENDPOINT_GROUP", groupName)
          defer: delEnv("RUNQUOTA_ENDPOINT_GROUP")
          let pipe = r"\\.\pipe\rqm-pipe-localsystem-" & $getCurrentProcessId()
          let root = scratchDir / "ls"
          createDir(root)
          let daemonOut = root / "daemon-out.txt"
          let stopFlag = root / "daemon-stop.flag"
          var daemonArgs = @["--socket", pipe,
            "--host-config", root / "host.toml",
            "--host-identity-file", root / "host-id",
            "--no-write-stats", "--ambient-sample-interval-millis", "0",
            "--memory-pressure-source", "unavailable"]
          daemonArgs.add(pinnedCpuPressureArgs(root))
          startDaemonService("RqPipeSecLocalSystem", "LocalSystem",
            daemonOut, stopFlag, absolutePath(daemonPath()), daemonArgs,
            [("RUNQUOTA_ENDPOINT_GROUP", groupName)])
          defer: stopDaemonService("RqPipeSecLocalSystem", stopFlag)
          let readerOut = root / "reader-out.txt"
          var output = ""
          for _ in 0 ..< 100:
            let command = @["set", "RUNQUOTA_SOCKET=" & pipe, "&&",
              absolutePath(cliPath()), "status", "--json"]
            output = runAsAccount("RqPipeSecLsReader",
              "NT AUTHORITY\\NetworkService", readerOut, command, 20)
            if "active_sessions" in output: break
            sleep(200)
          checkpoint "NetworkService's attempt against the LocalSystem daemon: " &
            output
          check "active_sessions" in output
          check "owned by" notin output

when not defined(windows):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_windows_pipe_group_access", "Windows",
    "it tests the explicit owner and DACL a Windows named pipe is created with")
