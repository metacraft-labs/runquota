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
##   suite.
## * `a_raw_unshare_is_refused` -- the negative control, and what makes the
##   next case mean something: the same `unshare --map-auto` started
##   directly is refused by `newuidmap`. Without it a host that accepted any
##   gid would pass the next case vacuously.
## * `the_helper_maps_subordinate_ids` -- the regression: the same command
##   through `underPrimaryGroup` exits 0 and the namespace maps a
##   subordinate range, not only this user's own id. Mutation that fails it:
##   returning the command unchanged (the fault before the fix).
## * `the_helper_keeps_the_process_id` -- the started process is the one
##   that enters the namespace (`sg` execs the shell, which `exec`s
##   `unshare`), so a test that signals the daemon or `nsenter`s it by pid
##   reaches it. Mutation that fails it: dropping the `exec`, through the
##   check that the shell command starts with it. The pid check alone cannot
##   catch that mutation where `/bin/sh` is bash (NixOS), which replaces
##   itself with the lone command of `sh -c` without being told to; the
##   `exec` is what holds for a shell that forks instead.
## * `the_refusal_names_sg` -- where `sg(1)` cannot be found, the helper
##   refuses naming it instead of starting a command that would fail inside
##   `newuidmap`. Run only where the fallback `/usr/bin/sg` does not exist,
##   since that fallback is what the helper is meant to find.
##
## PREREQUISITES, which fail the test rather than skip it: `unshare` with
## `--map-auto`, `sg`, subordinate id ranges for this user, and a named
## supplementary group to recreate the condition from a primary-gid session.
##
## No mocks: the real `sg`, `unshare`, `newuidmap` and kernel.

when defined(linux):
  import std/[os, osproc, posix, streams, strutils, unittest]

  import user_namespaces

  const ReexecVar = "RUNQUOTA_TEST_PRIMARY_GROUP_REEXEC"
    ## Set on the copy re-executed under `sg`, so it never re-executes again.

  proc run(command: openArray[string]): tuple[code: int, output: string] =
    try:
      let p = startProcess(command[0], args = command[1 .. ^1],
        options = {poStdErrToStdOut})
      result.output = p.outputStream.readAll()
      result.code = p.waitForExit()
      p.close()
    except OSError as e:
      result = (code: -1, output: e.msg)

  proc otherNamedGroup(): string =
    ## A supplementary group of this process with a name, other than the
    ## account's primary group, or "".
    let primary = Gid(primaryGroupId())
    var groups: array[0 .. 255, Gid]
    let count = getgroups(cint(groups.len), addr groups)
    for i in 0 ..< max(count, 0):
      if groups[i] != primary:
        let entry = getgrgid(groups[i])
        if entry != nil: return $entry.gr_name
    ""

  let primary = Gid(primaryGroupId())
  if getgid() == primary and getEnv(ReexecVar).len == 0:
    # Recreate the condition: the account's primary gid is the only one
    # `newuidmap` accepts, so run the cases with another one.
    let group = otherNamedGroup()
    let sg = hostTool("sg")
    if group.len == 0 or sg.len == 0:
      echo "PREREQUISITE MISSING: recreating a non-primary real gid needs " &
        "sg(1) (found '" & sg & "') and a named supplementary group other " &
        "than the primary one (found '" & group & "')"
      quit(1)
    putEnv(ReexecVar, "1")
    let (code, output) = run([sg, group, "-c",
      "exec " & quoteShellCommand([getAppFilename()])])
    stdout.write(output)
    quit(code)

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
      defer:
        if p.running: p.kill()
        discard p.waitForExit()
        p.close()
      let mine = expandSymlink("/proc/self/ns/user")
      var theirs = mine
      for _ in 0 ..< 200:
        if not p.running: break
        # While the process is still the set-user-id `sg` its `/proc`
        # entries are root's and the read is refused; keep polling.
        try:
          theirs = expandSymlink("/proc/" & $p.processID & "/ns/user")
        except OSError:
          discard
        if theirs != mine: break
        sleep(50)
      check p.running
      check theirs != mine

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
