## The nix build hook's holder drop, FOR REAL, as root in a user namespace:
## the group list a dropped holder gets, and whether it can then reach a
## host endpoint that its group gates.
##
## WHAT IS UNDER TEST. A root hook's holder drops to the requester. The
## host endpoint's directory is mode 0750 and owned by a group (`runquota`
## on the fleet), so a holder keeps that group exactly when its requester
## is a member of it, and nothing else:
##
## * `a_member_keeps_the_endpoint_group_and_connects` -- for the invoking
##   user's account, `endpointGroupFor` names the group that owns the
##   endpoint's directory (one of the account's own supplementary groups),
##   the real drop (`setgroups`, `setgid`, `setuid`) leaves exactly that
##   group in `/proc/self/status`, and the dropped process registers a
##   session with a `runquotad` behind that 0750 directory. Mutation that
##   fails it: a drop that leaves the group out (the connect is refused).
## * `the_root_hook_passes_the_group_to_its_holder` -- the shipped hook, as
##   namespace root with this process as its worker and a client process
##   of the member's uid on the connection: the hook finds the requester,
##   computes the group from its own endpoint and policy, passes
##   `--endpoint-group`, and its holder keeps exactly that group and is
##   granted the lease. Mutation that fails it: a hook that does not pass
##   the group (its holder cannot connect; the build is declined
##   unadmitted, no lease).
## * `a_non_member_keeps_no_group_and_cannot_connect` -- for `nobody`,
##   not a member, no group is kept (`Groups` empty) and the connect is
##   refused. Mutation that fails it: keeping the group for a non-member.
##
## HOW IT IS ROOT. The test re-executes itself under `unshare --map-auto
## --map-root-user`: root of
## a user namespace whose ids 1..65535 map to the invoking user's
## subordinate ranges, with `setgroups` allowed. Account names and group
## memberships come from the host's `/etc/passwd` and `/etc/group`, read
## inside the namespace by the same numbers. The scratch directory is made
## in `/tmp`, not under TMPDIR: the dropped ids are other uids, and a
## private TMPDIR (`nix develop` makes a 0700 one) would refuse them before
## the endpoint could. Nothing outside the scratch
## directory is touched, and nothing is signalled but the daemon this test
## started. NO MOCKS: the drop, the lookups, the daemon and the connect are
## the real ones.
##
## PREREQUISITES, which fail each case rather than skip it, naming what is
## missing: `unshare` with `--map-auto` (util-linux >= 2.38, and subordinate
## id ranges for this user) whose namespace root can `chown` (probed by doing
## it); `sg(1)` and a named primary group, when this process's real gid is
## not its account's primary group (`newuidmap(1)` refuses it, so `unshare`
## is started under `sg <primary group>`); an account `nobody`; a
## supplementary group of the invoking account below 65536 that is not its
## primary group.
##
## Linux only: darwin has no user namespaces; the same drop was run there
## as real root with `sudo`.

when defined(linux):
  import std/[os, osproc, posix, streams, strtabs, strutils, tempfiles,
    unittest]

  import std/json

  import daemon_binary
  import own_processes
  import private_daemon_fixture
  import runquota_client
  import user_namespaces
  import runquota_cli_support/nix_hook

  proc flockCall(fd: cint; operation: cint): cint {.
    importc: "flock", header: "<sys/file.h>".}
  proc prctlDumpable(option: cint; arg2: culong): cint {.
    varargs, importc: "prctl", header: "<sys/prctl.h>".}

  const
    RoleVar = "RUNQUOTA_TEST_HOLDER_GROUPS_ROLE"
    AccountVar = "RUNQUOTA_TEST_HOLDER_GROUPS_ACCOUNT"

  proc accountGroups(name: string; gid: int): seq[int] =
    var groups: seq[int] = @[]
    if systemGroupOps().groupsOf(name, gid, groups): groups else: @[]

  proc dropAndConnect(uid, gid, endpointGroup: int; root: string):
      tuple[status: string; dropped: string; connected: string;
            reach: string] =
    ## In a forked child: the real drop, then a session. The child writes
    ## its findings to a pipe; the parent (still root) reads them.
    var channel: array[2, cint]
    doAssert pipe(channel) == 0
    let child = fork()
    if child == 0:
      discard posix.close(channel[0])
      var report = ""
      try:
        report.add("dropped=" & dropPrivilegesWith(systemCredentialOps(),
          uid, gid, endpointGroup) & "\n")
      except CatchableError as e:
        report.add("dropped=REFUSED " & e.msg & "\n")
      for line in readFile("/proc/self/status").splitLines():
        if line.startsWith("Groups:"):
          report.add("groups=" & line["Groups:".len .. ^1].strip() & "\n")
      try:
        # The control for the refusal: the dropped process can reach the
        # scratch directory itself, so a refused connect is the endpoint
        # directory's group at work and not an unreachable ancestor.
        report.add("reach=" & (if access(root.cstring, X_OK) == 0: "ok"
          else: "denied " & $strerror(errno)) & "\n")
        var client = connectDefault()
        var session = client.registerSession("holder-groups", "test")
        session.closeSession()
        client.close()
        report.add("connected=yes\n")
      except CatchableError as e:
        report.add("connected=no " & e.msg.replace('\n', ' ') & "\n")
      discard posix.write(channel[1], report.cstring, report.len)
      exitnow(0)
    discard posix.close(channel[1])
    var text = ""
    var chunk = newString(4096)
    while true:
      let n = posix.read(channel[0], addr chunk[0], chunk.len)
      if n <= 0: break
      text.add(chunk[0 ..< n])
    discard posix.close(channel[0])
    var status: cint
    discard waitpid(child, status, 0)
    for line in text.splitLines():
      if line.startsWith("groups="): result.status = line[7 .. ^1]
      elif line.startsWith("dropped="): result.dropped = line[8 .. ^1]
      elif line.startsWith("connected="): result.connected = line[10 .. ^1]
      elif line.startsWith("reach="): result.reach = line[6 .. ^1]

  proc statusField(pid: int; key: string): string =
    ## One field of `/proc/<pid>/status`; empty when the process is gone.
    try:
      for line in readFile("/proc" / $pid / "status").splitLines():
        if line.startsWith(key & ":"):
          return line[key.len + 1 .. ^1].strip()
    except CatchableError:
      discard

  proc groupsOfHolder(hook: int): string =
    ## The `Groups` of the process that holds the lease for `hook`. The hook
    ## starts a watcher, which keeps its rights, and the watcher forks the
    ## holder, which drops them. Both have the same command line, and other
    ## hooks may run on the host, so the holder is found by its descent: the
    ## one child of the hook's one child. Anything else is named, never
    ## guessed. Both are alive while this asks: the hook waits for the next
    ## request, and the holder for the lock this process holds.
    let watchers = childrenOf(hook)
    if not watchers.known:
      return "the kernel does not list the hook's children"
    if watchers.pids.len != 1:
      return "the hook has " & $watchers.pids.len & " children, not 1"
    let holders = childrenOf(watchers.pids[0])
    if not holders.known:
      return "the kernel does not list the watcher's children"
    if holders.pids.len != 1:
      return "the watcher has " & $holders.pids.len & " children, not 1"
    statusField(holders.pids[0], "Groups")

  proc clientTheHookFound(transcript: string): string =
    ## The process id the hook names as its requester's ("client pid N", in
    ## the line that says for whom it asks); empty when it names none. The
    ## hook reads that process's real ids and environment, so it must be the
    ## client this test forked and no other.
    const Named = "(client pid "
    let at = transcript.find(Named)
    if at < 0: return ""
    for c in transcript[at + Named.len .. ^1]:
      if c notin Digits: break
      result.add(c)

  proc hookCase(root: string; env: StringTableRef; uid, gid, gate: int) =
    ## The shipped hook, run as root of the namespace with this process as
    ## its worker: a client process of the requester's uid connects to a
    ## socket this process accepts (the shape of a nix-daemon connection),
    ## the hook finds the requester, computes the endpoint's group from its
    ## own endpoint (the environment it was started with) and passes it to
    ## its holder, which drops and takes the lease from the runquotad
    ## behind the 0750 directory. What is checked is the holder's own
    ## `Groups` and the lease the daemon granted.
    let listenPath = root / "daemon.sock"
    var address: Sockaddr_un
    address.sun_family = TSa_Family(AF_UNIX)
    for i, c in listenPath: address.sun_path[i] = c
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    doAssert bindSocket(listener, cast[ptr SockAddr](addr address),
      SockLen(sizeof(address))) == 0
    doAssert listen(listener, 1) == 0
    # The client runs as the requester: it needs write access to connect.
    doAssert chmod(listenPath.cstring, 0o666) == 0
    let client = fork()
    if client == 0:
      # The requester's client: its own uid, findable in /proc.
      discard setgid(Gid(gid))
      discard setuid(Uid(uid))
      discard prctlDumpable(cint(4), culong(1))
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      if connect(fd, cast[ptr SockAddr](addr address),
          SockLen(sizeof(address))) != 0:
        exitnow(3)
      discard posix.sleep(60)
      exitnow(0)
    # Bounded: a client that could not connect must not hang the case.
    var ready = [TPollfd(fd: cint(listener), events: POLLIN)]
    if poll(addr ready[0], Tnfds(1), 10_000) <= 0:
      echo "case hook answer=NO-CLIENT groups=[] granted=none"
      discard kill(client, SIGKILL)
      return
    let accepted = accept(listener, nil, nil)
    doAssert cint(accepted) >= 0
    # A derivation in a `real=` store and its output lock, held by this
    # process as the worker would.
    let store = root / "store"
    createDir(store)
    doAssert chmod(store.cstring, 0o755) == 0
    let drv = "/nix/store/" & repeat('d', 32) & "-g.drv"
    let output = "/nix/store/" & repeat('o', 32) & "-g"
    writeFile(store / extractFilename(drv),
      "Derive([(\"out\",\"" & output & "\",\"\",\"\")],[],[]," &
      "\"x86_64-linux\",\"/bin/sh\",[],[])")
    let lock = store / extractFilename(output) & ".lock"
    writeFile(lock, "")
    doAssert chmod(lock.cstring, 0o644) == 0
    let lockFd = posix.open(lock.cstring, O_RDWR or O_CLOEXEC)
    doAssert lockFd >= 0 and flockCall(lockFd, cint(2)) == 0
    var hook = startProcess(cliPath(), args = [HookVerb, "0"], env = env,
      options = {poStdErrToStdOut})
    let preamble = wireU64(1) & wireString("cores") & wireString("1") &
      wireU64(1) & wireString("max-jobs") & wireString("2") &
      wireU64(1) & wireString("build-poll-interval") & wireString("1") &
      wireU64(1) & wireString("store") & wireString("local?real=" & store) &
      wireU64(0)
    hook.inputStream.write(preamble)
    var answer = ""
    var transcript = ""
    var holderGroups = "?"
    var granted = "?"
    for _ in 0 ..< 10:
      hook.inputStream.write(wireString("try") & wireU64(1) &
        wireString("x86_64-linux") & wireString(drv) & wireStrings([]))
      hook.inputStream.flush()
      answer = ""
      var line = ""
      # A hook that died ends the stream: readLine answers false, and the
      # case reports what it said instead of waiting forever.
      while hook.outputStream.readLine(line):
        transcript.add(line & " | ")
        if line.startsWith("# "):
          answer = line[2 .. ^1]
          break
      if answer != "postpone": break
      sleep(300)
    if answer == "decline":
      holderGroups = groupsOfHolder(hook.processID)
      let (code, text) = cli(env)
      granted = if code == 0:
          $parseJson(text)["capacity"]["host"]["cpu_granted_milli"].getInt()
        else: "status failed: " & text.replace('\n', ' ')
    echo "case hook answer=", answer, " groups=[", holderGroups,
      "] granted=", granted, " client=", client, " found=",
      clientTheHookFound(transcript), " transcript=", transcript
    discard flockCall(lockFd, cint(8))
    discard posix.close(lockFd)
    try:
      hook.inputStream.close()
      discard hook.waitForExit(5000)
      hook.close()
    except CatchableError:
      discard
    discard kill(client, SIGKILL)
    var status: cint
    discard waitpid(client, status, 0)
    discard posix.close(cint(accepted))
    discard posix.close(cint(listener))

  proc gateGroup(account: string; gid: int): int =
    ## The account's supplementary group the endpoint directory is given to:
    ## not its primary group, and inside the namespace's 16-bit id map.
    result = -1
    for group in accountGroups(account, gid):
      if group != gid and group > 0 and group < 65536: result = group

  proc probeInsideNamespace(): int =
    ## THE PREREQUISITE PROBE, run as root of the same kind of namespace the
    ## cases use: the one privileged operation they need first -- giving a
    ## directory to root and the account's supplementary group, as
    ## `insideNamespace` does with the endpoint directory. A namespace that
    ## is created but grants its root no capability (Ubuntu 24.04's AppArmor
    ## restriction on unprivileged user namespaces) passes a probe that only
    ## enters it, and then fails that `chown`. Prints why on failure; exit 0
    ## when the operation succeeded.
    let account = getEnv(AccountVar)
    let entry = getpwnam(account.cstring)
    if entry == nil:
      echo "no account " & account & " inside the namespace"
      return 1
    let gate = gateGroup(account, int(entry.pw_gid))
    if gate <= 0:
      echo account & " has no usable supplementary group"
      return 1
    let dir = getEnv("RUNQUOTA_TEST_HOLDER_GROUPS_DIR") / "probe"
    createDir(dir)
    defer: removeDir(dir)
    if chown(dir.cstring, 0, Gid(gate)) != 0:
      echo "root of the user namespace cannot chown a directory to 0:" &
        $gate & " (" & $strerror(errno) & "): the namespace gives its " &
        "root no capabilities here"
      return 1
    0

  proc insideNamespace() =
    ## Root of the user namespace. Prints one `case <name> <verdict>` line
    ## per case for the outer test to check.
    let account = getEnv(AccountVar)
    let entry = getpwnam(account.cstring)
    doAssert entry != nil, "no account " & account
    let uid = int(entry.pw_uid)
    let gid = int(entry.pw_gid)
    let gate = gateGroup(account, gid)
    doAssert gate > 0, account & " has no usable supplementary group"
    let nobody = getpwnam("nobody")
    doAssert nobody != nil, "no account nobody"
    doAssert gate notin accountGroups("nobody", int(nobody.pw_gid)),
      "nobody is a member of " & $gate
    let root = getEnv("RUNQUOTA_TEST_HOLDER_GROUPS_DIR")
    doAssert chmod(root.cstring, 0o755) == 0
    let endpointDir = root / "ep"
    createDir(endpointDir)
    doAssert chown(endpointDir.cstring, 0, Gid(gate)) == 0
    doAssert chmod(endpointDir.cstring, 0o750) == 0
    let socket = endpointDir / "rq.sock"
    var env = cleanEnvironment()
    env["RUNQUOTA_ENDPOINT_SCOPE"] = "host"
    env["RUNQUOTA_SOCKET"] = socket
    env["RUNQUOTA_ENDPOINT_GROUP"] = $gate
    env["RUNQUOTA_ENDPOINT_OWNER_UID"] = "0"
    for key, value in env: putEnv(key, value)
    var daemon = startProcess(daemonPath(), env = env,
      args = daemonArgs(root, socket), options = {poStdErrToStdOut})
    defer: stopOwned(daemon)
    if not awaitSocket(daemon, socket):
      echo "case daemon FAILED ", startupContext(daemon, "did not bind")
      return
    # Member.
    let member = endpointGroupFor(systemGroupOps(), socket, false, uid, gid,
      gate)
    let m = dropAndConnect(uid, gid, member.group, root)
    echo "case member group=", member.group, " gate=", gate, " diag=",
      member.diagnostic, " reach=[", m.reach, "] status=[", m.status,
      "] dropped=", m.dropped,
      " connected=", m.connected
    # Non-member.
    let nuid = int(nobody.pw_uid)
    let ngid = int(nobody.pw_gid)
    let other = endpointGroupFor(systemGroupOps(), socket, false, nuid, ngid,
      gate)
    let o = dropAndConnect(nuid, ngid, other.group, root)
    echo "case nonmember group=", other.group, " diag=", other.diagnostic,
      " reach=[", o.reach, "] status=[", o.status, "] dropped=", o.dropped,
      " connected=",
      o.connected
    hookCase(root, env, uid, gid, gate)

  if getEnv(RoleVar) == "inside":
    insideNamespace()
    quit(0)
  if getEnv(RoleVar) == "probe":
    quit(probeInsideNamespace())

  proc field(line, key: string): string =
    let at = line.find(key & "=")
    if at < 0: return ""
    let rest = line[at + key.len + 1 .. ^1]
    if rest.startsWith("["): rest[1 ..< rest.find(']')]
    else: rest.split(' ')[0]

  template whenPrerequisites(problem: string; body: untyped) =
    ## Runs `body`, the case, when the prerequisites hold. Otherwise the case
    ## FAILS, with `problem` -- what is missing -- in its report, and the
    ## binary goes on to the next case. A failure, not a skip. Not `require`
    ## and not a suite-level `prerequisite`: either ends the whole binary at
    ## the first one, so the report shows an exception instead of the cases.
    if problem.len > 0:
      checkpoint "MISSING PREREQUISITE: " & problem
      fail()
    else:
      body

  proc inNamespace(unshare, root, role: string): tuple[code: int;
      output: string] =
    ## This binary again, in `role`, as root of a user namespace whose ids
    ## 1..65535 map to this user's subordinate ids (`--map-auto`). Started
    ## under `sg <primary group>` where this process's real gid is not its
    ## account's primary group (`underPrimaryGroup`), which `newuidmap`
    ## requires.
    var env = newStringTable(modeCaseSensitive)
    for key, value in envPairs(): env[key] = value
    env[RoleVar] = role
    env[AccountVar] = $getpwuid(getuid()).pw_name
    env["RUNQUOTA_TEST_HOLDER_GROUPS_DIR"] = root
    let launch = underPrimaryGroup([unshare, "--map-auto", "--map-root-user",
      getAppFilename()]).command
    let inner = startProcess(launch[0], workingDir = getCurrentDir(),
      env = env, args = launch[1 .. ^1], options = {poStdErrToStdOut})
    result.output = inner.outputStream.readAll()
    result.code = inner.waitForExit()
    inner.close()

  suite "the holder's groups, as root in a user namespace":
    discard cliPath() # refuse a stale build before anything starts
    # THE PREREQUISITES, each named, and each failing every case that needs
    # it rather than ending the binary: `unshare` on PATH; a way to start it
    # as this account's primary group (`newuidmap` refuses a process whose
    # real gid is not that group -- a shell under `sg <group>` or `newgrp`,
    # an agent session started with gid `runquota` -- so `unshare` is
    # started under `sg <primary group>` when the gid differs, and only a
    # session that cannot switch fails, naming why: `user_namespaces`); the
    # scratch directory's ancestors searchable by other users; and a user
    # namespace whose root can do what the cases need. That last one is
    # asked by DOING it (`inNamespace`): a host without subordinate ids
    # refuses everyone, and a host may create the namespace yet give its
    # root no capabilities, which only the operation itself shows.
    let unshare = findExe("unshare")
    var problem = ""
    if unshare.len == 0:
      problem = "unshare is not on PATH"
    else:
      let launch = underPrimaryGroup([unshare, "--map-auto",
        "--map-root-user", "true"])
      if launch.refused.len > 0:
        problem = launch.refused
    # THE SCRATCH DIRECTORY MUST BE REACHABLE BY THE DROPPED IDS: they are
    # other uids, and a private TMPDIR (`nix develop` sets a 0700
    # `/tmp/nix-shell.*`) would refuse them on its way to the endpoint,
    # for a reason that has nothing to do with the endpoint's group. So it
    # is made in `/tmp` itself, whatever TMPDIR says, and every ancestor is
    # checked to be searchable by others.
    let root = createTempDir("rqgrp", "", "/tmp")
    defer: removeDir(root)
    if problem.len == 0:
      var ancestor = root
      while true:
        ancestor = parentDir(ancestor)
        if ancestor.len == 0: break
        var info: Stat
        if stat(ancestor.cstring, info) != 0 or
            (int(info.st_mode) and 0o001) == 0:
          problem = ancestor & " is not searchable by other users"
          break
        if ancestor == "/": break
    if problem.len == 0:
      # `chmod` first, as `insideNamespace` does: the probe's directory is
      # created inside `root`, which the namespace's root must reach.
      discard chmod(root.cstring, 0o755)
      let probe = inNamespace(unshare, root, "probe")
      if probe.code != 0:
        problem = "a user namespace with mapped ids whose root can chown " &
          "(run outside sg/newgrp; unshare exited " & $probe.code & "): " &
          probe.output.strip()
    var output = ""
    var code = 0
    if problem.len == 0:
      (code, output) = inNamespace(unshare, root, "inside")
    var memberLine, otherLine = ""
    for line in output.splitLines():
      if line.startsWith("case member "): memberLine = line
      elif line.startsWith("case nonmember "): otherLine = line
    if problem.len == 0 and
        (memberLine.len == 0 or otherLine.len == 0 or code != 0):
      echo output

    test "a_member_keeps_the_endpoint_group_and_connects":
      whenPrerequisites(problem):
        echo memberLine
        let gate = memberLine.field("gate")
        check gate.len > 0
        check memberLine.field("group") == gate
        check " dropped=as uid " in memberLine
        check memberLine.field("status") == gate
        check memberLine.field("reach") == "ok"
        check memberLine.field("connected") == "yes"

    test "the_root_hook_passes_the_group_to_its_holder":
      whenPrerequisites(problem):
        # The whole chain: the hook's own endpoint, its policy, the requester
        # lookup, `--endpoint-group`, the holder's drop and its lease.
        var hookLine = ""
        for line in output.splitLines():
          if line.startsWith("case hook "): hookLine = line
        echo hookLine
        check hookLine.field("answer") == "decline"
        check hookLine.field("groups") == memberLine.field("gate")
        check hookLine.field("granted") == "1000"
        # Another process of the client's uid was not taken for it.
        check hookLine.field("client").len > 0
        check hookLine.field("found") == hookLine.field("client")

    test "a_non_member_keeps_no_group_and_cannot_connect":
      whenPrerequisites(problem):
        echo otherLine
        check otherLine.field("group") == "-1"
        check "not a member" in otherLine
        check " dropped=as uid " in otherLine
        check otherLine.field("status") == ""
        check otherLine.field("reach") == "ok"
        check otherLine.field("connected") == "no"

when not defined(linux):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_nix_hook_holder_groups", "Linux",
    "it runs the holder drop as root in a Linux user namespace")
