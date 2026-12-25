## A SUBORDINATE-ID USER NAMESPACE CAN BE MADE FROM A SESSION WHOSE REAL GID
## IS NOT THE ACCOUNT'S PRIMARY GROUP, so the suite runs from any session of
## the account.
##
## `newuidmap(1)` refuses a target process whose real gid is not its
## account's primary group ("Target process is owned by a different user"),
## and agent sessions on the fleet run with gid `runquota`. Every test that
## maps subordinate ids (`t_class_sockets`, `t_session_group_admission`,
## `t_nix_hook_holder_groups`) therefore starts `unshare` through
## `tests/support/user_namespaces.underPrimaryGroup`. This test holds that
## helper to it, under exactly the condition the tests failed in:
##
## * `the_session_has_another_real_gid` -- the condition, recreated: when
##   this process already runs with its primary gid, it re-executes itself
##   under `sg <one of the account's supplementary groups>`, so the cases
##   below always run with another real gid whatever session started the
##   suite. It runs `sg` through `user_namespaces.runWithoutTerminal`, and
##   tries each group in turn: `sg` wants a password for a group whose
##   `/etc/gshadow` entry does not list the account, and that prompt must
##   fail at once rather than wait.
##   When the condition cannot be recreated (no `sg`, or no group `sg` lets
##   the account into), this case runs alone and fails, naming the missing
##   prerequisite.
## * `a_raw_unshare_is_refused` -- the negative control, and what makes the
##   next case mean something: the same `unshare --map-auto` started
##   directly is refused by `newuidmap`. Without it a host that accepted any
##   gid would pass the next case vacuously.
## * `the_helper_maps_subordinate_ids` -- the regression: the same command
##   through `underPrimaryGroup` exits 0 and the namespace maps a
##   subordinate range, not only this user's own id. Mutation that fails it:
##   returning the command unchanged (the fault before the fix).
## * `the_helper_keeps_the_process_id` -- the process `startedProcessId`
##   names is the one that enters the namespace (the shell `sg` starts
##   `exec`s `unshare`), so a test that signals the daemon or `nsenter`s it
##   by pid reaches it. Where `sg` stays as the parent (Debian and Ubuntu),
##   that is not `Process.processID`: read there, this case failed on
##   GitHub's hosted runner once the hang below was gone (CI run
##   48028799972). Mutation that fails it: dropping the `exec`, through the
##   check that the shell command starts with it. The pid check alone cannot
##   catch that mutation where `/bin/sh` is bash (NixOS), which replaces
##   itself with the lone command of `sh -c` without being told to; the
##   `exec` is what holds for a shell that forks instead.
## * `a_forking_sg_is_seen_through` -- the same, against a stand-in `sg`
##   that stays as the parent, so it holds on a host whose `sg` execs:
##   `startedProcessId` names the child, which runs the command. Mutation
##   that fails it: `startedProcessId` returning `processID`.
## * `sg_is_started_by_its_own_name` -- the regression for the hang this
##   test had on GitHub's hosted `ubuntu-24.04` (CI run 47934361963: its
##   whole 600 s bound, printing nothing). There `/usr/bin/sg` is a symlink
##   to `newgrp`, `hostTool` resolved it, and `newgrp <group> -c <command>`
##   started a login shell reading the stdin pipe nobody wrote. The case
##   recreates that layout in a directory of its own and checks that
##   `hostTool` and `underPrimaryGroup` name `sg`, and that the program
##   started through it sees the name `sg`. Mutation that fails it:
##   `findExe` with its default `followSymlinks = true`.
## * `a_group_password_prompt_cannot_block` -- the other way `sg` can wait
##   without end: `sg` to a group whose
##   password it wants, started as `startProcess` starts it under a terminal,
##   is still waiting after 3 s (the negative control, proving the prompt is
##   real here), while the same `sg` through `runWithoutTerminal` exits
##   non-zero within 20 s. Mutation that fails it: starting `sg` in
##   `runWithoutTerminal` without dropping the terminal (the prompt then
##   waits on it), or with stdin left as a pipe nobody writes (where shadow
##   reads the password with `getpass(3)`, as Ubuntu's 4.13 does).
## * `the_refusal_names_sg` -- where `sg(1)` cannot be found, the helper
##   refuses naming it instead of starting a command that would fail inside
##   `newuidmap`. Run only where the fallback `/usr/bin/sg` does not exist,
##   since that fallback is what the helper is meant to find.
##
## PREREQUISITES, which fail the test rather than skip it: `unshare` with
## `--map-auto`, `sg`, `script(1)`, subordinate id ranges for this user, a
## supplementary group `sg` lets the account into without a password to
## recreate the condition from a primary-gid session, and a group it is not
## a member of.
##
## No mocks: the real `sg`, `script`, `unshare`, `newuidmap` and kernel.

when defined(linux):
  import std/[os, osproc, posix, streams, strutils, tempfiles, unittest]

  import user_namespaces

  const ReexecVar = "RUNQUOTA_TEST_PRIMARY_GROUP_REEXEC"
    ## Set on the copy re-executed under `sg`, so it never re-executes again,
    ## to a file the copy creates first thing.

  proc run(command: openArray[string]): tuple[code: int, output: string] =
    try:
      let p = startProcess(command[0], args = command[1 .. ^1],
        options = {poStdErrToStdOut})
      result.output = p.outputStream.readAll()
      result.code = p.waitForExit()
      p.close()
    except OSError as e:
      result = (code: -1, output: e.msg)

  proc groupThatWantsAPassword(): string =
    ## A named group, `root` where it qualifies, that this account is neither
    ## in nor listed as a member of, so `sg` asks for its password; or "".
    let user = getpwuid(getuid())
    if user == nil: return ""
    var mine: array[0 .. 255, Gid]
    let count = getgroups(cint(mine.len), addr mine)
    proc qualifies(entry: ptr Group): bool =
      if entry == nil or entry.gr_gid == user.pw_gid: return false
      for i in 0 ..< max(count, 0):
        if mine[i] == entry.gr_gid: return false
      if entry.gr_mem != nil:
        var k = 0
        while entry.gr_mem[k] != nil:
          if $entry.gr_mem[k] == $user.pw_name: return false
          inc k
      true
    if qualifies(getgrnam("root")): return "root"
    setgrent()
    defer: endgrent()
    while true:
      let entry = getgrent()
      if entry == nil: return ""
      if qualifies(entry): return $entry.gr_name

  const ProbeVar = "RUNQUOTA_TEST_SG_PROBE_GROUP"
    ## Set by `a_group_password_prompt_cannot_block` on the copy it starts
    ## under a terminal: that copy only runs `sg <group> -c true` the way the
    ## re-execution below does, and exits with its status.

  if getEnv(ProbeVar).len > 0:
    quit(runWithoutTerminal([hostTool("sg"), getEnv(ProbeVar), "-c", "true"]))

  let primary = Gid(primaryGroupId())

  proc failForPrerequisite(message: string) {.noreturn.} =
    ## Report a missing prerequisite as a failed case, then stop. Quitting
    ## before any suite left no result line at all, which the runner's
    ## verdict (`scripts/test_case_verdict.sh`) refuses as "no case ran".
    ## The prerequisites fail the test rather than skip it (header), so the
    ## case they belong to runs and fails, naming what is missing.
    suite "a subordinate-id namespace from another real gid":
      test "the_session_has_another_real_gid":
        echo message
        fail()
    quit(1)

  if getgid() == primary and getEnv(ReexecVar).len == 0:
    # Recreate the condition: the account's primary gid is the only one
    # `newuidmap` accepts, so run the cases with another one. `sg` asks for
    # a password where the account is not a member of the group as shadow
    # reads it, so it runs without a terminal and fails at once there
    # (`runWithoutTerminal`), and the next group is tried. Its output is not
    # captured: the copy's cases print as they run.
    let groups = supplementaryGroupsToSwitchTo()
    let sg = hostTool("sg")
    if groups.len == 0 or sg.len == 0:
      failForPrerequisite("PREREQUISITE MISSING: recreating a non-primary " &
        "real gid needs sg(1) (found '" & sg & "') and a named " &
        "supplementary group other than the primary one (found none)")
    # The copy creates this file before anything else, which tells a case
    # that failed from an `sg` that never started the copy.
    # It lives in a fresh private directory, so no other account can plant
    # it or a symbolic link in its place.
    let markerDir = createTempDir("runquota-primary-group-", "")
    let started = markerDir / "started"
    putEnv(ReexecVar, started)
    var refusals: seq[string]
    for group in groups:
      removeFile(started)
      let code = runWithoutTerminal([sg, group, "-c",
        "exec " & quoteShellCommand([getAppFilename()])])
      if fileExists(started):
        removeDir(markerDir)
        quit(code)
      refusals.add "sg " & group & " exited " & $code
    removeDir(markerDir)
    failForPrerequisite("PREREQUISITE MISSING: sg(1) let this account into " &
      "none of its supplementary groups without a password (" &
      refusals.join("; ") & "). A group password cannot be given to a " &
      "test; make the account a member of one of them in /etc/gshadow " &
      "(`gpasswd -a`)")

  if getEnv(ReexecVar).len > 0:
    writeFile(getEnv(ReexecVar), "")

  let unshare = findExe("unshare")
  let mapAuto = [unshare, "--map-auto", "--map-root-user", "--", "cat",
    "/proc/self/uid_map"]

  suite "a subordinate-id namespace from another real gid":
    test "the_session_has_another_real_gid":
      check unshare.len > 0
      check getgid() != primary
      echo "  real gid ", getgid(), ", primary gid ", primary

    test "a_raw_unshare_is_refused":
      let (code, output) = run(mapAuto)
      echo output.strip().indent(2)
      check code != 0
      check "newuidmap" in output

    test "the_helper_maps_subordinate_ids":
      let switched = underPrimaryGroup(mapAuto)
      check switched.refused == ""
      check switched.command != @mapAuto
      let (code, output) = run(switched.command)
      echo output.strip().indent(2)
      check code == 0
      # Root maps to this uid; the subordinate range starts at inner id 1.
      var subordinate = false
      for line in output.splitLines():
        let fields = line.splitWhitespace()
        if fields.len == 3 and fields[0] == "1" and fields[1] != $getuid():
          subordinate = true
      check subordinate

    test "the_helper_keeps_the_process_id":
      let switched = underPrimaryGroup([unshare, "--map-auto",
        "--map-root-user", "--", "sleep", "30"])
      check switched.refused == ""
      # The shell `sg` starts must replace itself, whatever `/bin/sh` is.
      check switched.command.len == 4
      check switched.command[^1].startsWith("exec ")
      let p = startProcess(switched.command[0],
        args = switched.command[1 .. ^1], options = {poStdErrToStdOut})
      var started = 0
      defer:
        # Below an `sg` that stays as the parent, killing `p` would leave
        # the command running.
        if started > 0 and started != p.processID:
          discard posix.kill(Pid(started), SIGKILL)
        if p.running: p.kill()
        discard p.waitForExit()
        p.close()
      started = startedProcessId(p)
      echo "  started as pid ", p.processID, ", the command is pid ", started
      let mine = expandSymlink("/proc/self/ns/user")
      var theirs = mine
      for _ in 0 ..< 200:
        if not p.running: break
        # While the process is still the set-user-id `sg` its `/proc`
        # entries are root's and the read is refused; keep polling.
        try:
          theirs = expandSymlink("/proc/" & $started & "/ns/user")
        except OSError:
          discard
        if theirs != mine: break
        sleep(50)
      check p.running
      check theirs != mine

    test "a_forking_sg_is_seen_through":
      # Debian's and Ubuntu's `sg` (`SYSLOG_SG_ENAB yes`), recreated where
      # it can be: a stand-in named `sg` that runs the command as its child
      # and stays as the parent. Where the host's `sg` execs instead, the
      # previous case cannot tell `startedProcessId` from `processID`.
      let dir = createTempDir("runquota-forking-sg-", "")
      defer: removeDir(dir)
      writeFile(dir / "sg",
        "#!/bin/sh\n/bin/sh -c \"$3\"\nstatus=$?\nexit $status\n")
      setFilePermissions(dir / "sg", {fpUserRead, fpUserWrite, fpUserExec})
      let p = startProcess(dir / "sg", args = ["group", "-c", "exec sleep 30"],
        options = {poStdErrToStdOut})
      var started = 0
      defer:
        if started > 0 and started != p.processID:
          discard posix.kill(Pid(started), SIGKILL)
        if p.running: p.kill()
        discard p.waitForExit()
        p.close()
      started = startedProcessId(p)
      check started != p.processID
      # The child may still be the shell, about to exec `sleep`.
      var comm = ""
      for _ in 0 ..< 200:
        try: comm = readFile("/proc/" & $started & "/comm").strip()
        except IOError, OSError: discard
        if comm == "sleep": break
        sleep(50)
      check comm == "sleep"
      # Ending the command ends the stand-in, as it does the real `sg`.
      discard posix.kill(Pid(started), SIGTERM)
      check p.waitForExit(10_000) != 0
      check not p.running

    test "sg_is_started_by_its_own_name":
      # Debian's and Ubuntu's layout, recreated where it can be: `sg` a
      # symlink to `newgrp`, one program that acts by the name it is started
      # under. The stand-in `newgrp` prints that name.
      let dir = createTempDir("runquota-sg-name-", "")
      defer: removeDir(dir)
      writeFile(dir / "newgrp", "#!/bin/sh\necho \"${0##*/}\"\n")
      setFilePermissions(dir / "newgrp", {fpUserRead, fpUserWrite, fpUserExec})
      createSymlink("newgrp", dir / "sg")
      let path = getEnv("PATH")
      putEnv("PATH", dir)
      var found: string
      var switched: tuple[command: seq[string], refused: string]
      try:
        found = hostTool("sg")
        switched = underPrimaryGroup(mapAuto)
      finally:
        putEnv("PATH", path)
      check found == dir / "sg"
      check switched.refused == ""
      check switched.command.len > 0 and switched.command[0] == dir / "sg"
      let (code, output) = run([found])
      check code == 0
      check output.strip() == "sg"

    test "a_group_password_prompt_cannot_block":
      # `sg` to a group whose password it wants, with a terminal to ask on
      # and stdin held open by a parent that never writes it.
      let script = hostTool("script")
      let sg = hostTool("sg")
      let group = groupThatWantsAPassword()
      check script.len > 0
      check sg.len > 0
      check group.len > 0
      if script.len > 0 and sg.len > 0 and group.len > 0:
        proc underTerminal(command: string): Process =
          startProcess(script, args = ["-q", "-e", "-c", command, "/dev/null"],
            options = {poStdErrToStdOut})
        proc exitsWithin(p: Process, seconds: int): bool =
          for _ in 0 ..< seconds * 20:
            if not p.running: return true
            sleep(50)
          false
        # The negative control: `sg` started as `startProcess` starts it does
        # wait for the password. Without this, a host where `sg` never asked
        # would pass the next check vacuously.
        let direct = underTerminal(quoteShellCommand([sg, group, "-c", "true"]))
        let directBlocked = not direct.exitsWithin(3)
        if direct.running: direct.kill()
        discard direct.waitForExit()
        direct.close()
        check directBlocked
        # The regression: the form the re-execution uses fails at once.
        let probe = underTerminal(quoteShellCommand(["env",
          ProbeVar & "=" & group, getAppFilename()]))
        let probeExited = probe.exitsWithin(20)
        if probe.running: probe.kill()
        let probeCode = probe.waitForExit()
        let said = probe.outputStream.readAll().strip()
        if said.len > 0: echo said.indent(2)
        probe.close()
        check probeExited
        check probeCode != 0

    test "the_refusal_names_sg":
      if fileExists("/usr/bin/sg"):
        echo "  NOT APPLICABLE: /usr/bin/sg exists, and the helper finds it"
      else:
        let path = getEnv("PATH")
        putEnv("PATH", "")
        let switched = underPrimaryGroup(mapAuto)
        putEnv("PATH", path)
        check "sg(1) is not installed" in switched.refused
        check "PREREQUISITE MISSING" in switched.refused

when not defined(linux):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_user_namespace_primary_group", "Linux",
    "newuidmap and user namespaces are Linux facilities")
