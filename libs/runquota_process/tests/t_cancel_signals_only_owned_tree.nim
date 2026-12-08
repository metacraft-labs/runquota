## Cancelling a launched command signals only what the launch owns: the
## process group only when the launch created it.
##
## A launch with `createProcessGroup = false` (how `runquota run` and
## `runquota jobserver` launch) leaves its child in the LAUNCHER's process
## group, so the group id `launchProcess` records is the launcher's. A
## `terminate` / `killNow` that signals `-processGroupId` then ends the
## launcher itself, its other children and, for an interactive launch, the
## user's whole shell job. `waitForCompletion(timeout)` reaches both.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * A launch without a group of its own, waited for with a timeout, ends
##   its command, and the launcher and a sibling in the launcher's group
##   survive. Mutation: `terminate` / `killNow` signalling
##   `-processGroupId` whatever the launch made (the launcher dies of
##   SIGTERM before it can report).
## * The same through an explicit `killNow` (SIGKILL, no grace).
##   Mutation: the group kill in `killNow` alone.
## * Negative control: a launch WITH a group of its own still has its whole
##   group signalled -- a grandchild the command forked into that group dies
##   too -- while the launcher survives. Mutation: signalling the pid alone
##   in every case.
## * Linux: a launch without a group of its own whose tree is in a cap leaf
##   (a leaf that holds that tree alone) has the whole leaf killed by
##   `killNow` through `cgroup.kill`, so a descendant that left the child's
##   session and group dies too, and the launcher survives. Mutation: no
##   `killCapLeaf` in `killNow` (the descendant outlives the kill).
##
## The launcher is a fork of this test that leads a process group of its
## own, so that the mutation, which signals the launcher's group, can never
## reach the test runner. The fork reports through its exit status: 0 when
## every expectation held, a distinct code for each one that did not, and
## death by a signal when the cancel reached the launcher.
##
## NO MOCKS: real processes, real signals, the real launcher, and for the
## cap leaf a real cgroup of a test-owned root below the user's delegated
## subtree (`delegatedTestRoot`; SKIPPED with the reason where the host
## gives the user none). POSIX only: Windows cancels through the tree's Job
## Object and has no process groups.

import std/[os, strutils, times, unittest]

when defined(linux):
  import runquota_core
  import cgroup_test_root
when defined(posix):
  # The helpers and the first three cases are POSIX: process groups and
  # their signals are the same on Linux and macOS, and 2dd16b0's rule is in
  # the shared POSIX launcher. Only the cap-leaf case below is Linux's.
  import std/posix
  import runquota_process

  let sleepExe = findExe("sleep", followSymlinks = false)
  doAssert sleepExe.len > 0, "the test needs `sleep` on PATH"

  proc alive(pid: Pid): bool =
    ## Whether `pid` exists and has not exited: a reaped or zombie child is
    ## not alive. Reaps `pid` if it is our exited child.
    var status: cint = 0
    let waited = waitpid(pid, status, WNOHANG)
    if waited == pid:
      return false
    kill(pid, 0) == 0

  proc spawnSibling(): Pid =
    ## A process in the launcher's own group, as the user's other job
    ## members or the launcher's other children would be.
    result = fork()
    if result == 0:
      discard execv(cstring(sleepExe), allocCStringArray([sleepExe, "30"]))
      exitnow(126)

  proc runInOwnGroup(body: proc (): int): (bool, cint) =
    ## Run `body` in a fork that leads a process group of its own; the
    ## fork's exit status is `body`'s result. Returns (exited normally,
    ## exit code or terminating signal). The fork's group is killed
    ## afterwards, whatever happened.
    let launcher = fork()
    doAssert launcher >= 0
    if launcher == 0:
      discard setpgid(0, 0)
      var code = 99
      try:
        code = body()
      except CatchableError:
        code = 98
      exitnow(cint(code))
    discard setpgid(launcher, launcher)
    var status: cint = 0
    while waitpid(launcher, status, 0) < 0 and errno == EINTR:
      discard
    discard kill(Pid(-launcher), SIGKILL)
    if WIFEXITED(status):
      (true, WEXITSTATUS(status))
    else:
      (false, WTERMSIG(status))

  proc waitForPid(marker: string): Pid =
    ## The pid the command wrote to `marker` (a whole line), or 0 after
    ## five seconds.
    for _ in 0 ..< 500:
      if fileExists(marker):
        try:
          let text = readFile(marker)
          if text.len > 1 and text[^1] == '\n':
            return Pid(parseInt(text.strip()))
        except IOError, ValueError: discard
      sleep(10)
    Pid(0)

  proc endsWithin(pid: Pid; millis: int): bool =
    ## Whether `pid` (not our child) is gone within `millis`.
    for _ in 0 ..< millis div 10:
      if kill(pid, 0) != 0:
        return true
      sleep(10)
    false

  suite "cancel signals only what the launch owns":
    test "timeout on a launch without its own group spares the launcher":
      let (exited, code) = runInOwnGroup(proc (): int =
        let sibling = spawnSibling()
        var child = launchProcess(commandSpec([sleepExe, "30"],
          stdio = inheritStdio, createProcessGroup = false))
        if child.processGroupId != int(getpgrp()):
          return 10   # the premise: the child shares the launcher's group
        let started = epochTime()
        let completion = child.waitForCompletion(timeout = 200)
        if epochTime() - started > 10.0:
          return 11   # the command was not ended
        if not completion.timedOut:
          return 12
        if not alive(sibling):
          return 13   # the sibling in the launcher's group was signalled
        child.close()
        0)
      check exited
      check code == 0

    test "killNow on a launch without its own group spares the launcher":
      let (exited, code) = runInOwnGroup(proc (): int =
        let sibling = spawnSibling()
        var child = launchProcess(commandSpec([sleepExe, "30"],
          stdio = inheritStdio, createProcessGroup = false))
        if child.processGroupId != int(getpgrp()):
          return 10
        child.killNow()
        var status: cint = 0
        while waitpid(Pid(child.pid), status, 0) < 0 and errno == EINTR:
          discard
        if not WIFSIGNALED(status) or WTERMSIG(status) != SIGKILL:
          return 11   # the command was not the one killed
        if not alive(sibling):
          return 13
        child.close()
        0)
      check exited
      check code == 0

    test "a launch with its own group still has the whole group signalled":
      let (exited, code) = runInOwnGroup(proc (): int =
        let sibling = spawnSibling()
        let marker = getTempDir() / ("rq-owned-group-" & $getpid())
        removeFile(marker)
        # The command forks a grandchild into its group and records its
        # pid; the grandchild survives the command unless the group is
        # signalled.
        var child = launchProcess(commandSpec(["/bin/sh", "-c",
          "sleep 30 & echo $! > '" & marker & "'; wait"],
          stdio = inheritStdio, createProcessGroup = true))
        if child.processGroupId != child.pid:
          return 10
        let grandchild = waitForPid(marker)
        removeFile(marker)
        if grandchild <= 0:
          return 11
        discard child.waitForCompletion(timeout = 200)
        if not endsWithin(grandchild, 3000):
          discard kill(grandchild, SIGKILL)
          return 12   # the group the launch made was not signalled
        if not alive(sibling):
          return 13
        child.close()
        0)
      check exited
      check code == 0

when not defined(posix):
  import ../../../tests/support/reasoned_skip
  platformUnavailable(
    "t_cancel_signals_only_owned_tree", "POSIX",
    "it tests process-group signalling; Windows cancels through the " &
    "tree's Job Object and has no process groups")

when defined(linux):
  suite "cancel signals only what the launch owns (Linux cap leaf)":
    var reason = ""
    let testRoot = delegatedTestRoot(reason)

    test "killNow ends a cap leaf's whole tree, not the launcher's group":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let (exited, code) = runInOwnGroup(proc (): int =
          let sibling = spawnSibling()
          let marker = getTempDir() / ("rq-cap-leaf-" & $getpid())
          removeFile(marker)
          # The descendant leaves the child's session and group, so only
          # the leaf reaches it.
          var spec = commandSpec(["/bin/sh", "-c",
            "setsid " & sleepExe & " 30 & echo $! > '" & marker & "'; wait"],
            stdio = inheritStdio, createProcessGroup = false)
          spec.cgroup = targetFor(CgroupRoot(state: crsExplicit,
            path: testRoot), "cancel-leaf", sessionPriorityNormal,
            reclaimed = false, capMilli = 4000,
            launcherPid = int(getpid()), capSequence = 1)
          var child = launchProcess(spec)
          if child.info.cgroupPath.len == 0:
            return 20   # not placed: the premise does not hold
          if not child.cgroupTarget.isCapLeaf:
            return 21
          let descendant = waitForPid(marker)
          removeFile(marker)
          if descendant <= 0:
            return 11
          child.killNow()
          var status: cint = 0
          while waitpid(Pid(child.pid), status, 0) < 0 and errno == EINTR:
            discard
          if not endsWithin(descendant, 3000):
            discard kill(descendant, SIGKILL)
            return 12   # the leaf was not killed
          if not alive(sibling):
            return 13
          child.close()
          0)
        check exited
        check code == 0
        check removeTestRoot(testRoot) == ""
