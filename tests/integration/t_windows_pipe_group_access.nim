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
  import std/[monotimes, os, sequtils, strutils, times, unittest, winlean]

  import runquota_ipc
  import runquota_host_windows/security as windowsSecurity
  import bounded_tool_windows
  import windows_daemon_fixture
  import daemon_binary
  import named_host_file
  import pinned_cpu_pressure

  const TestGroupPrefix = "rqm-pipe-group-test-"

  proc netLocalGroup(args: varargs[string]): int =
    var argSeq: seq[string] = @["localgroup"]
    for a in args: argSeq.add(a)
    runStep("net localgroup " & args.join(" "), "net.exe", argSeq).code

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
  var stagedCli = ""
    ## The CLI's copy in the scratch dir: the checkout may be closed to the
    ## accounts the services run as.
  var helperReady = false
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
    let (code, output) = runStep("icacls " & path, "icacls.exe",
      [path, "/grant", "Everyone:(OI)(CI)M"])
    if code != 0:
      echo "  icacls grant on " & path & " failed: " & output
    code == 0

  proc scRun(args: varargs[string]): tuple[code: int, output: string] =
    var argSeq: seq[string] = @[]
    for a in args: argSeq.add(a)
    runStep("sc " & args.join(" "), "sc.exe", argSeq)

  proc askService(verb, name: string): string =
    ## What the SCM says about the service; asked many times, so not announced.
    runStep("sc " & verb & " " & name, "sc.exe", [verb, name],
      announce = false).output

  proc serviceStopped(name: string): bool =
    let output = askService("query", name)
    "STOPPED" in output or "does not exist" in output or "1060" in output

  proc deleteServiceIfPresent(name: string) =
    discard scRun("delete", name)

  proc textOf(path: string): string =
    ## What the file holds, or why it cannot be read.
    try: readFile(path)
    except CatchableError as error: "(" & error.msg & ")"

  proc servicePid(name: string): string =
    ## The process the SCM names for this service, or "" when it has none.
    for line in askService("queryex", name).splitLines:
      let parts = line.split(':')
      if parts.len == 2 and parts[0].strip() == "PID":
        let pid = parts[1].strip()
        if pid != "0": return pid

  proc awaitServiceStopped(step, name, outFile: string; limitSeconds: int) =
    ## Waits until the service has stopped. After ``limitSeconds`` it ends the
    ## service's own process and raises `StepTimeout`, with what the SCM and
    ## the helper say. Deleting the service alone would leave its process
    ## running and its name taken: every later `sc create` then fails.
    let deadline = getMonoTime() + initDuration(seconds = limitSeconds)
    while true:
      try:
        if serviceStopped(name): return
      except StepTimeout as error:
        # The question itself hung; the service still has to be ended below.
        echo "  " & error.msg
      if getMonoTime() >= deadline:
        let state = askService("queryex", name)
        let pid = servicePid(name)
        if pid.len > 0:
          discard runStep("taskkill " & name, "taskkill.exe",
            ["/PID", pid, "/T", "/F"])
        deleteServiceIfPresent(name)
        raise newException(StepTimeout, "the step '" & step & "' (service " &
          name & ") did not end within " & $limitSeconds & " s\n" & state &
          "\noutput: " & textOf(outFile) & "\nhelper: " &
          textOf(outFile & ".debug"))
      sleep(100)

  proc startService(name: string) =
    ## A start that fails is printed here, never mixed into the command's own
    ## output: a case that looks for "denied" must not find it there.
    let (code, output) = scRun("start", name)
    if code != 0:
      echo "  sc start " & name & " ended with " & $code & ": " & output

  proc createService(name, account, binPath: string) =
    let (code, output) = scRun("create", name, "binPath=", binPath, "obj=",
      account, "type=", "own", "start=", "demand")
    if code != 0:
      echo "  sc create " & name & " ended with " & $code & ": " & output

  proc runAsAccount(step, name, account, outFile: string;
                    commandParts: openArray[string]; limitSeconds = 60):
      string =
    ## `rq_identity_service run`: `cmd.exe /c <script>` as `account`,
    ## waited on until it reports stopped; raises `StepTimeout` naming
    ## ``step`` when it does not. The actual command goes into a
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
    announceStep(step)
    removeFile(outFile)
    removeFile(outFile & ".debug")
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
    createService(name, account, binPath)
    startService(name)
    awaitServiceStopped(step, name, outFile, limitSeconds)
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
    let (code, output) = runStep("reg add " & keyPath, "reg.exe",
      ["add", keyPath, "/v", "Environment", "/t", "REG_MULTI_SZ",
        "/d", value, "/f"])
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
    createService(name, account, binPath)
    if env.len > 0:
      discard setServiceEnvironment(name, env)
    startService(name)

  proc stopDaemonService(name, stopFlag, outFile: string) =
    ## Never raises: it runs from `defer`, where an error would hide the
    ## case's own.
    try:
      writeFile(stopFlag, "stop\n")
      awaitServiceStopped("stopping the daemon service", name, outFile, 30)
      deleteServiceIfPresent(name)
    except CatchableError as error:
      echo "  " & error.msg

  suite "pipe_group_access_preflight":
    test "a step that does not end is ended, and the error names it and shows its output":
      ## The control of the time limits below: `ping` prints a line every
      ## second for a minute, and its limit here is two seconds.
      var message = ""
      let begin = getMonoTime()
      try:
        discard runStep("a ping of one minute", "ping.exe",
          ["-n", "60", "127.0.0.1"], limitSeconds = 2)
      except StepTimeout as error:
        message = error.msg
      checkpoint message
      check "a ping of one minute" in message
      check "127.0.0.1" in message
      check getMonoTime() - begin < initDuration(seconds = 30)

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
        let build = runStep("building rq_identity_service", compiler, args,
          limitSeconds = 300).output
        if not fileExists(binaryPath):
          echo "  failed to build rq_identity_service:"
          echo build
        check fileExists(binaryPath)
        identityServiceBinary = binaryPath
        scratchDir = toolDir
        let cli = absolutePath(cliPath())
        stagedCli = toolDir / extractFilename(cli)
        copyFile(cli, stagedCli)
        for dll in walkFiles(parentDir(cli) / "*.dll"):
          copyFile(dll, toolDir / extractFilename(dll))
        helperReady = granted and fileExists(binaryPath)

    test "the CLI starts as NetworkService":
      ## Without this, "Access is denied." in the cases below could come from
      ## `cmd.exe`, which may not start the CLI, and not from the pipe.
      if helperReady:
        let output = runAsAccount("the CLI's version as NetworkService",
          "RqPipeSecVersion", "NT AUTHORITY\\NetworkService",
          scratchDir / "version.txt", [stagedCli, "--version"])
        checkpoint "its answer: " & output
        # `cmd.exe` prints the script's command first, so a whole line counts.
        preflightOk = output.splitLines.anyIt(it.startsWith("runquota "))
      check preflightOk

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
          stagedCli, "status", "--json"]
        let output = runAsAccount("the CLI as an account outside the group",
          "RqPipeSecNonMember",
          "NT AUTHORITY\\NetworkService", outFile, command)
        checkpoint "NetworkService's attempt: " & output
        # The IPC library's own words: the pipe was asked, and refused.
        check "CreateFileW failed for " & daemon.pipe in output
        check "denied" in output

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
            "--host-config", namedHostFile(root / "host.toml"),
            "--host-identity-file", root / "host-id",
            "--no-write-stats", "--ambient-sample-interval-millis", "0",
            "--memory-pressure-source", "unavailable"]
          daemonArgs.add(pinnedCpuPressureArgs(root))
          startDaemonService("RqPipeSecLocalSystem", "LocalSystem",
            daemonOut, stopFlag, absolutePath(daemonPath()), daemonArgs,
            [("RUNQUOTA_ENDPOINT_GROUP", groupName)])
          defer: stopDaemonService("RqPipeSecLocalSystem", stopFlag, daemonOut)
          let readerOut = root / "reader-out.txt"
          let command = @["set", "RUNQUOTA_SOCKET=" & pipe, "&&",
            stagedCli, "status", "--json"]
          # The daemon needs a moment to create its pipe, so the reader tries
          # again until it answers. All tries share one limit; the first and
          # the last error are printed, because they need not be the same.
          let deadline = getMonoTime() + initDuration(seconds = 180)
          var output, firstError = ""
          var tries = 0
          var answered = false
          while true:
            inc tries
            let left = int((deadline - getMonoTime()).inSeconds)
            try:
              output = runAsAccount("the CLI against the LocalSystem " &
                "daemon, try " & $tries, "RqPipeSecLsReader",
                "NT AUTHORITY\\NetworkService", readerOut, command,
                limitSeconds = max(5, min(60, left)))
              answered = "active_sessions" in output
            except StepTimeout as error:
              output = error.msg
            if answered: break
            if tries == 1:
              firstError = output
              echo "  the first try failed: " & firstError
            if getMonoTime() >= deadline: break
            sleep(200)
          if not answered:
            echo "  no try succeeded in 3 minutes, of " & $tries &
              "; the last error: " & output
          checkpoint "tries: " & $tries & "; the first error: " &
            firstError & "; the last answer: " & output
          if not answered:
            checkpoint "the daemon's service: " &
              askService("queryex", "RqPipeSecLocalSystem") &
              "\nits helper: " & textOf(daemonOut & ".debug")
          check answered
          check "owned by" notin output

when not defined(windows):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_windows_pipe_group_access", "Windows",
    "it tests the explicit owner and DACL a Windows named pipe is created with")
