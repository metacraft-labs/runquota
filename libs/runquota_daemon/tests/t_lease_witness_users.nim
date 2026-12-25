## WHOSE CGROUP IT IS, WHERE THE DAEMON CANNOT TELL USERS APART.
##
## A witness is taken only when the client, its child and the cgroup's owner
## are one user. In a user namespace every id without a mapping reads as the
## overflow uid, so two users can look like one there: no witness then. And a
## `/proc` mounted with `hidepid` keeps other users' processes from the
## daemon, which is said in the refusal, for only an administrator can
## change it.
##
## THE NAMESPACE IS REAL: this program, started again under `unshare --user`
## with no mapping, asks about a real cgroup with a real process. The control
## is the same question outside it. `hidepid` is tested on the texts the
## kernel writes, since mounting `/proc` needs more rights than a test has.
## Mutation: without the rule, the case in the namespace gets a witness.

when defined(linux):
  import std/[options, os, osproc, strutils, unittest]
  from std/posix import getuid

  import runquota_daemon/child_identity
  import cgroup_test_root
  import user_namespaces

  const ProbeVar = "RUNQUOTA_TEST_WITNESS_PROBE"
  let usual = some(65534'u64) ## the overflow id of most hosts

  if getEnv(ProbeVar).len > 0:
    let child = uint64(parseBiggestUInt(paramStr(2)))
    var problem = ""
    # A client that is gone: it is in no cgroup.
    let witness = registerWitness(paramStr(1), child, processStartStamp(child),
      uint64(high(int32)), uint64(getuid()), [], problem)
    echo "path=", witness.path
    echo "problem=", problem
    quit(0)

  proc probe(leaf: string; child: int; inNamespace: bool): string =
    let command =
      (if inNamespace: @[findExe("unshare"), "--user", "--"] else: @[]) &
      @["env", ProbeVar & "=1", getAppFilename(), leaf, $child]
    execCmdEx(quoteShellCommand(command)).output

  suite "a witness needs users that can be told apart":
    test "an id that stands for everybody is nobody's":
      check userRefusal(1000, some(1000'u64), usual, false) == ""
      check "cannot be told apart" in
        userRefusal(65534, some(65534'u64), usual, false)
      # The number is the kernel's setting, not a constant.
      check userRefusal(65534, some(65534'u64), some(65533'u64), false) == ""
      check "another user" in userRefusal(1000, some(65534'u64), usual, false)
      check "another user" in userRefusal(1000, some(1001'u64), usual, false)
      # A setting that cannot be read is not taken for the usual number.
      check "may look alike" in
        userRefusal(1000, some(1000'u64), none(uint64), false)
      check overflowUser("/proc/no-such-file") == none(uint64)
      check overflowUser("/proc/version") == none(uint64)
      check overflowUser().isSome

    test "an unreadable child names hidepid where that is the reason":
      let unread = userRefusal(1000, none(uint64), usual, false)
      check "cannot be read" in unread
      # Advice that would not help is not given.
      check "hidepid" notin unread
      let hidden = userRefusal(1000, none(uint64), usual, true)
      check "hidepid" in hidden
      check "gid=" in hidden
      # The option alone is no reason: the daemon may be in the group.
      check userRefusal(1000, some(1000'u64), usual, true) == ""

    test "the mount table says whether /proc hides other users' processes":
      const Plain = "26 32 0:24 / /proc rw,nosuid shared:5 - proc proc rw"
      check not hidesOtherUsers(Plain)
      for (options, hides) in [("rw,hidepid=1", true), ("rw,hidepid=2", true),
          ("rw,gid=26,hidepid=invisible", true), ("rw,hidepid=noaccess", true),
          ("rw,hidepid=0", false), ("rw,hidepid=off", false)]:
        checkpoint options
        let line = "26 32 0:24 / /proc rw shared:5 - proc proc " & options
        check hidesOtherUsers(line) == hides
        # Not another mount's option, and the last mount on /proc counts.
        check not hidesOtherUsers(line.replace(" /proc ", " /mnt/proc "))
        check hidesOtherUsers(Plain & "\n" & line & "\n") == hides
        check not hidesOtherUsers(line & "\n" & Plain & "\n")
      check not hidesOtherUsers("")

    test "in a namespace without a mapping there is no witness":
      # A host without user namespaces fails here: the rule is about them.
      check userNamespaceUnavailable() == ""
      var reason = ""
      let root = delegatedTestRoot(reason)
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let leaf = root / "leaf"
        createDir(leaf)
        let child = startProcess("sleep", args = ["60"], options = {poUsePath})
        defer:
          child.kill()
          discard child.waitForExit()
          child.close()
          let left = removeTestRoot(root)
          check left == ""
        writeFile(leaf / "cgroup.procs", $child.processID)
        let outside = probe(leaf, child.processID, false)
        checkpoint "outside: " & outside
        check ("path=" & leaf) in outside
        let inside = probe(leaf, child.processID, true)
        checkpoint "inside: " & inside
        # THE CLAUSE.
        check "path=\n" in inside
        check "cannot be told apart" in inside
else:
  import ../../../tests/support/reasoned_skip
  platformUnavailable("t_lease_witness_users", "Linux",
    "cgroups and user namespaces exist only there")
