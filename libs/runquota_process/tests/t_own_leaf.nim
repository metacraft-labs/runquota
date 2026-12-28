## A tree placed outside its caller's unit has a leaf of its own, reached
## only through the descriptor the launch took when it created the leaf.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * Pure: `callerUnitDir` finds the deepest `.service` / `.scope` of the
##   launcher's cgroup; `leafWithinCaller` says in or below it, and treats an
##   unknown caller as containing nothing; `ownLeafTarget` gives a placed,
##   shared target a fresh `cap-<pid>-<n>` leaf and leaves a cap leaf alone.
## * Linux: a plain launch (no CPU cap, memory unmeasured) whose caller is a
##   unit and whose root lies outside it is placed in a leaf of its own, with
##   a descriptor and an inode recorded. Mutation: the own-leaf step in
##   `launchProcess` removed (the tree lands in `shared`).
## * Negative control: the same launch from a caller whose unit CONTAINS the
##   root keeps the shared leaf and records no descriptor.
## * Linux: `killNow` on a launch that made its own process group ends a
##   descendant that left that group (`setsid`) in the leaf; the launcher and
##   a sibling outside the leaf survive. Mutation: `killNow` skipping the
##   leaf when the group was made (the descendant outlives the kill).
## * Linux: after the tree has ended and its leaf was removed and created
##   again under the same name by someone else, a kill through the old
##   descriptor reaches nothing: the new leaf's process lives. Mutation: the
##   kill written through the leaf's path (the decoy dies).
##
## * Linux: `cancelTree`, called by a launcher that got no signal, ends a
##   child that ignores TERM although its root has gone, and leaves a decoy
##   outside the leaf alone. Mutation: `cancelAndWait` in its place (the
##   child outlives the cancel).
## * Its grace counts from the cancel. Mutation: the time already run left
##   out of the wait (a job older than its grace is killed in its TERM
##   handler).
##
## The launcher is a fork of this test that leads a process group of its own
## and, for the placement cases, moves itself into a cgroup named like a
## unit (`caller-<pid>.scope`) inside the test root: so "the caller's unit"
## is known and the trees' group lies outside it wherever the suite runs.
## The fork reports through its exit status: 0 when every expectation held,
## a distinct code for each one that did not.
##
## NO MOCKS: real processes, real cgroups of a test-owned root below the
## user's delegated subtree (`delegatedTestRoot`; SKIPPED with the reason
## where the host gives the user none).

import std/[os, strutils, times, unittest]
import runquota_process

suite "own leaf: pure rules":
  test "callerUnitDir finds the deepest unit":
    check callerUnitDir("0::/user.slice/user-1000.slice/user@1000.service/" &
      "app.slice/kit.service\n") ==
      "/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/app.slice/kit.service"
    # A holder moved the launcher into L/caller: the unit is still L.
    check callerUnitDir("0::/a.slice/kit.service/caller\n") ==
      "/sys/fs/cgroup/a.slice/kit.service"
    check callerUnitDir("0::/a.slice/tmux-spawn-1.scope\n") ==
      "/sys/fs/cgroup/a.slice/tmux-spawn-1.scope"
    # No unit on the path: the launcher's own cgroup.
    check callerUnitDir("0::/a.slice/b\n") == "/sys/fs/cgroup/a.slice/b"
    # Never the user's service manager: a launcher inside a placed step has
    # its own cgroup as its caller.
    check callerUnitDir("0::/user.slice/user-1000.slice/user@1000.service/" &
      "runquota.slice/group-x/cap-1-1\n") ==
      "/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/runquota.slice/group-x/cap-1-1"
    check not leafWithinCaller("/sys/fs/cgroup/user.slice/user-1000.slice/" &
      "user@1000.service/runquota.slice/group-y/shared", callerUnitDir(
      "0::/user.slice/user-1000.slice/user@1000.service/runquota.slice/" &
      "group-x/cap-1-1\n"))
    # Only cgroup v1 lines: no answer.
    check callerUnitDir("1:name=systemd:/x\n") == ""

  test "leafWithinCaller: in or below the unit, and never for an unknown caller":
    let unit = "/sys/fs/cgroup/a.slice/kit.service"
    check leafWithinCaller(unit & "/runquota/group-x/shared", unit)
    check not leafWithinCaller(
      "/sys/fs/cgroup/user.slice/runquota.slice/group-x/shared", unit)
    # A sibling whose name merely starts the same is not inside.
    check not leafWithinCaller("/sys/fs/cgroup/a.slice/kit.service2/x", unit)
    check not leafWithinCaller(unit & "/x", "")
    check not leafWithinCaller("/sys/fs/cgroup/x", "/sys/fs/cgroup")

  test "ownLeafTarget gives a shared target a fresh leaf, and keeps a cap leaf":
    var shared = CgroupTarget(root: "/sys/fs/cgroup/r",
      dirName: "group-x", leafName: SharedLeafName)
    let own = ownLeafTarget(shared, 4242, 7)
    check own.leafName == "cap-4242-7"
    check own.freshLeaf
    check own.isCapLeaf
    var capped = shared
    capped.leafName = "cap-1-1"
    check ownLeafTarget(capped, 4242, 7).leafName == "cap-1-1"
    let unplaced = CgroupTarget()
    check ownLeafTarget(unplaced, 4242, 7).leafName == unplaced.leafName

when defined(linux):
  import std/posix
  import ../../../tests/support/host_true_command
  import runquota_core
  import cgroup_test_root
  var O_DIRECTORY {.importc, header: "<fcntl.h>".}: cint
  import runquota_process/stop_forwarding

  let sleepExe = findExe("sleep", followSymlinks = false)
  doAssert sleepExe.len > 0, "the test needs `sleep` on PATH"

  proc runInOwnGroup(body: proc (): int): (bool, cint) =
    ## `body` in a fork that leads a process group of its own; its result is
    ## the fork's exit status. The fork's group is killed afterwards.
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
    if WIFEXITED(status): (true, WEXITSTATUS(status))
    else: (false, WTERMSIG(status))

  proc writeText(path, text: string): bool =
    try:
      writeFile(path, text)
      true
    except IOError, OSError:
      false

  proc enterCaller(testRoot, name: string): bool =
    ## Moves this process into `testRoot/name`, a cgroup named like a unit.
    createDir(testRoot / name)
    writeText(testRoot / name / "cgroup.procs", $getpid())

  proc waitForPid(marker: string): Pid =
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
    for _ in 0 ..< millis div 10:
      if kill(pid, 0) != 0:
        return true
      sleep(10)
    false

  proc plainSpec(argv: openArray[string]; root, group: string;
                 ownGroup = false): CommandSpec =
    ## A launch with no CPU cap and no memory measurement: today's shared
    ## leaf, unless the own-leaf rule applies.
    result = commandSpec(argv, stdio = inheritStdio,
      createProcessGroup = ownGroup)
    result.cgroup = targetFor(CgroupRoot(state: crsExplicit, path: root),
      group, sessionPriorityNormal, reclaimed = false)
    result.memoryUnmeasured = true

  suite "own leaf: what counts as a stop":
    test "under nohup a SIGHUP starts no stop grace; a SIGTERM still does":
      # In a fork with no command: the signals are kept as pending and only
      # the stop's arrival is looked at.
      let (exited, code) = runInOwnGroup(proc (): int =
        resetStopForTests()
        setHangupNotAStop(true)
        signal(SIGHUP, forwardStop)
        signal(SIGTERM, forwardStop)
        discard kill(getpid(), SIGHUP)
        sleep(50)
        if stopArrivedMonoNs() != 0: return 50 # a nohup SIGHUP counted
        discard kill(getpid(), SIGTERM)
        sleep(50)
        if stopArrivedMonoNs() == 0: return 51 # control: SIGTERM counts
        resetStopForTests()
        discard kill(getpid(), SIGHUP)
        sleep(50)
        if stopArrivedMonoNs() == 0: return 52 # control: a plain SIGHUP counts
        0)
      check exited
      check code == 0

  suite "own leaf (Linux cgroups)":
    var reason = ""
    let testRoot = delegatedTestRoot(reason)

    test "a plain tree outside its caller's unit gets its own leaf and descriptor":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let (exited, code) = runInOwnGroup(proc (): int =
          if not enterCaller(testRoot, "caller-" & $getpid() & ".scope"):
            return 30 # the premise (a caller unit inside the root) failed
          var child = launchProcess(plainSpec([sleepExe, "2"], testRoot,
            "own-leaf-outside"))
          if child.info.cgroupPath.len == 0:
            return 20 # not placed
          if not child.cgroupTarget.isCapLeaf:
            return 21 # the shared leaf: the own-leaf rule did not apply
          if child.ownLeafInode == 0'u64 or child.ownLeafFd < 0:
            return 22 # no descriptor recorded
          if inodeOf(cint(child.ownLeafFd)) != child.ownLeafInode:
            return 23
          discard child.waitForCompletion()
          child.close()
          0)
        check exited
        check code == 0

    test "control: a tree inside its caller's unit keeps the shared leaf":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let (exited, code) = runInOwnGroup(proc (): int =
          # The caller unit CONTAINS the root the trees go to.
          let unit = "inner-" & $getpid() & ".scope"
          createDir(testRoot / unit)
          createDir(testRoot / unit / "caller")
          if not writeText(testRoot / unit / "caller" / "cgroup.procs",
              $getpid()):
            return 30
          let innerRoot = testRoot / unit / "trees"
          createDir(innerRoot)
          # Controllers for the trees below the unit, as a holder has them:
          # one per write, as the kernel refuses a whole write for one
          # controller it cannot give.
          for controller in ["+cpu", "+memory", "+pids"]:
            discard writeText(testRoot / unit / "cgroup.subtree_control",
              controller)
          var child = launchProcess(plainSpec([sleepExe, "1"], innerRoot,
            "own-leaf-inside"))
          if child.info.cgroupPath.len == 0:
            echo "not placed: " & child.info.cgroupProblem
            return 20
          if child.cgroupTarget.isCapLeaf:
            return 24 # a leaf of its own where the unit already covers it
          if child.ownLeafInode != 0'u64:
            return 25
          discard child.waitForCompletion()
          child.close()
          0)
        check exited
        check code == 0

    test "killNow ends a setsid descendant in the leaf when the launch made its own group":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let (exited, code) = runInOwnGroup(proc (): int =
          if not enterCaller(testRoot, "caller-" & $getpid() & ".scope"):
            return 30
          let sibling = fork()
          if sibling == 0:
            discard execv(cstring(sleepExe),
              allocCStringArray([sleepExe, "30"]))
            exitnow(126)
          let marker = getTempDir() / ("rq-own-leaf-" & $getpid())
          removeFile(marker)
          var child = launchProcess(plainSpec(["/bin/sh", "-c",
            "setsid " & sleepExe & " 30 & echo $! > '" & marker & "'; wait"],
            testRoot, "own-leaf-group", ownGroup = true))
          if not child.cgroupTarget.isCapLeaf:
            return 21
          if not child.signalsOwnGroup:
            return 26 # the premise: the launch made its own group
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
            return 12 # the leaf was not killed
          if kill(sibling, 0) != 0:
            return 13 # something outside the leaf was reached
          discard kill(sibling, SIGKILL)
          child.close()
          0)
        check exited
        check code == 0

    test "a kill through the old descriptor never reaches a leaf created again under the same name":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let (exited, code) = runInOwnGroup(proc (): int =
          if not enterCaller(testRoot, "caller-" & $getpid() & ".scope"):
            return 30
          var child = launchProcess(plainSpec([trueCommand()], testRoot,
            "own-leaf-reuse"))
          if child.ownLeafInode == 0'u64:
            return 22
          discard child.waitForCompletion()
          let leaf = child.cgroupTarget.leafPath
          # The tree is gone: the leaf is removed and made again, and a
          # decoy that is not the tree's is put in it.
          discard rmdir(cstring(leaf))
          if dirExists(leaf):
            return 31 # could not remove the empty leaf: premise failed
          createDir(leaf)
          let decoy = fork()
          if decoy == 0:
            discard execv(cstring(sleepExe),
              allocCStringArray([sleepExe, "30"]))
            exitnow(126)
          if not writeText(leaf / "cgroup.procs", $decoy):
            discard kill(decoy, SIGKILL)
            return 32
          let killed = child.killOwnLeafOf()
          sleep(300)
          let decoyAlive = kill(decoy, 0) == 0
          discard kill(decoy, SIGKILL)
          var st: cint
          discard waitpid(decoy, st, 0)
          if killed:
            return 14 # the old descriptor claimed a kill
          if not decoyAlive:
            return 15 # the decoy in the new leaf was reached
          discard rmdir(cstring(leaf))
          child.close()
          0)
        check exited
        check code == 0

    proc stoppedRun(script: string; graceMillis: int; marker: string;
                    settle: var LeafSettle; descendant: var Pid;
                    waitedMillis: var int): int =
      ## Launches `script` with the stop rule, waits for its marker, stops
      ## THIS launcher with SIGTERM (through the forwarding handler), and
      ## settles the leaf. 0, or a code for a premise that failed.
      signal(SIGTERM, forwardStop)
      var spec = plainSpec(["/bin/sh", "-c", script], testRoot,
        "own-leaf-stop")
      spec.stopEndsLeaf = true
      spec.stopGraceMillis = graceMillis
      var child = launchForwarding(spec)
      if child.ownLeafInode == 0'u64:
        return 22
      descendant = waitForPid(marker)
      removeFile(marker)
      if descendant <= 0:
        return 11
      let started = epochTime()
      discard kill(getpid(), SIGTERM)
      # Bounded: without the grace kill a step that ignores TERM would run
      # its whole 30 s, and the case fails by its code, not by hanging.
      discard child.waitForCompletion(timeout = 8000)
      endForwarding()
      settle = child.settleOwnLeaf(boundMillis = 3000)
      waitedMillis = int((epochTime() - started) * 1000.0)
      child.close()
      0

    test "a stop ends a step that ignores TERM, and its setsid child, after the grace":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let (exited, code) = runInOwnGroup(proc (): int =
          if not enterCaller(testRoot, "caller-" & $getpid() & ".scope"):
            return 30
          # The decoy: this launcher's own child, OUTSIDE the leaf.
          let decoy = fork()
          if decoy == 0:
            discard execv(cstring(sleepExe),
              allocCStringArray([sleepExe, "30"]))
            exitnow(126)
          let marker = getTempDir() / ("rq-own-stop-" & $getpid())
          removeFile(marker)
          var settle: LeafSettle
          var descendant: Pid
          var waited = 0
          # SIG_IGN is inherited across exec: the shell, its sleep and the
          # setsid child all ignore TERM.
          let premise = stoppedRun("trap '' TERM; setsid " & sleepExe &
            " 30 & echo $! > '" & marker & "'; " & sleepExe & " 30", 400,
            marker, settle, descendant, waited)
          if premise != 0:
            discard kill(decoy, SIGKILL)
            return premise
          let descendantGone = endsWithin(descendant, 2000)
          let decoyAlive = kill(decoy, 0) == 0
          discard kill(decoy, SIGKILL)
          if not descendantGone:
            discard kill(descendant, SIGKILL)
            return 12 # the setsid child outlived the stop
          if not settle.stopped: return 40
          if settle.killedCount < 2: return 41 # shell + sleep + setsid child
          if not settle.leafEmpty: return 42
          if waited < 400: return 43 # killed before the grace ran out
          if waited > 6000: return 44 # not by the grace: by the timeout
          if not decoyAlive: return 13 # reached outside the leaf
          0)
        check exited
        check code == 0

    test "control: a step that ends on TERM within its grace has nothing killed":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let (exited, code) = runInOwnGroup(proc (): int =
          if not enterCaller(testRoot, "caller-" & $getpid() & ".scope"):
            return 30
          let marker = getTempDir() / ("rq-own-stop-ok-" & $getpid())
          removeFile(marker)
          var settle: LeafSettle
          var descendant: Pid
          var waited = 0
          # The root (the shell's exec'd sleep) ends at once on TERM; the
          # background child gets nothing but exits by itself within the
          # grace.
          let premise = stoppedRun("(" & sleepExe & " 0.3) & echo $! > '" &
            marker & "'; exec " & sleepExe & " 30", 3000, marker, settle,
            descendant, waited)
          if premise != 0:
            return premise
          if not settle.stopped: return 40
          if settle.killedCount != 0: return 46 # killed within the grace
          if not settle.leafEmpty: return 42
          if waited >= 3000: return 47 # waited the whole grace for nothing
          0)
        check exited
        check code == 0

    proc cancelledRun(script: string; ranMillis, graceMillis: int): int =
      ## Launches `script` WITHOUT the stop rule, lets it run `ranMillis`,
      ## cancels it with `cancelTree`. No signal reaches this launcher. 0, or
      ## the code of the first expectation that did not hold; a script that
      ## traps TERM must have its descendant killed, any other must not.
      let stubborn = script.startsWith("setsid")
      let decoy = fork()
      if decoy == 0:
        discard execv(cstring(sleepExe), allocCStringArray([sleepExe, "30"]))
        exitnow(126)
      defer:
        discard kill(decoy, SIGKILL)
      let marker = getTempDir() / ("rq-own-cancel-" & $getpid())
      removeFile(marker)
      var child = launchProcess(plainSpec(["/bin/sh", "-c",
        script.replace("MARKER", marker)], testRoot, "own-leaf-cancel"))
      if child.ownLeafInode == 0'u64:
        return 22
      let descendant = waitForPid(marker)
      removeFile(marker)
      if descendant <= 0:
        return 11
      sleep(ranMillis)
      let started = epochTime()
      let cancelled = child.cancelTree(graceMillis, boundMillis = 3000)
      let waited = int((epochTime() - started) * 1000.0)
      child.close()
      let gone = endsWithin(descendant, 1000)
      if not gone:
        discard kill(descendant, SIGKILL)
        return 12 # the descendant outlived the cancel
      if not cancelled.hasOwnLeaf: return 48
      if not cancelled.treeEnded: return 42
      if kill(decoy, 0) != 0: return 13 # reached outside the leaf
      if stubborn:
        if cancelled.killedCount < 1: return 41
        if not cancelled.graceRanOut: return 45
        if waited < graceMillis: return 43 # killed before the grace ran out
        if waited > graceMillis + 2500: return 44
      else:
        if cancelled.killedCount != 0 or cancelled.graceRanOut:
          return 46 # killed within the grace
        if waited >= graceMillis: return 47 # waited the grace for nothing
      0

    test "cancelTree ends a child that ignores TERM after its root has gone":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        # The root ends on TERM at once; its setsid child ignores TERM.
        let (exited, code) = runInOwnGroup(proc (): int =
          if not enterCaller(testRoot, "caller-" & $getpid() & ".scope"):
            return 30
          cancelledRun("setsid /bin/sh -c \"trap '' TERM; echo \\$\\$ > " &
            "'MARKER'; exec " & sleepExe & " 30\" & exec " & sleepExe &
            " 30", 0, 500))
        check exited
        check code == 0

    test "control: cancelTree kills nothing that ends within the grace":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        # It has run longer than the grace when it is cancelled: the grace
        # counts from the cancel, so its TERM handler still has time.
        let (exited, code) = runInOwnGroup(proc (): int =
          if not enterCaller(testRoot, "caller-" & $getpid() & ".scope"):
            return 30
          cancelledRun("trap '" & sleepExe & " 1.4; exit 0' TERM; echo $$ > " &
            "'MARKER'; while :; do " & sleepExe & " 0.1; done", 2500, 2200))
        check exited
        check code == 0

    test "a SIGKILLed launcher's step ends by its guard; a decoy outside lives":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        # The launcher is killed by its PID alone: the step's root shares
        # the launcher's process group (as under `runquota run`), so a group
        # kill would end the step without any guard.
        let marker = getTempDir() / ("rq-own-guard-" & $getpid())
        removeFile(marker)
        let decoy = fork()
        if decoy == 0:
          discard execv(cstring(sleepExe), allocCStringArray([sleepExe, "30"]))
          exitnow(126)
        let launcher = fork()
        doAssert launcher >= 0
        if launcher == 0:
          discard setpgid(0, 0)
          if not enterCaller(testRoot, "caller-" & $getpid() & ".scope"):
            exitnow(30)
          var spec = plainSpec(["/bin/sh", "-c", "trap '' TERM; setsid " &
            sleepExe & " 30 & echo $! > '" & marker & ".step'; " & sleepExe &
            " 30"], testRoot, "own-leaf-guard")
          spec.stopEndsLeaf = true
          spec.stopGraceMillis = 500
          var child = launchForwarding(spec)
          let guarded = child.leafGuardPid > 0
          let besideStep = child.leafGuardLeaf.len > 0
          let descendant = waitForPid(marker & ".step")
          writeFile(marker, $descendant & " " & $child.pid & " " &
            $ord(guarded) & " " & $ord(besideStep) & "\n")
          while true:
            sleep(1000)
        let line = block:
          var text = ""
          for _ in 0 ..< 500:
            if fileExists(marker):
              text = readFile(marker)
              if text.endsWith("\n"): break
            sleep(10)
          text.strip()
        let fields = line.splitWhitespace()
        check fields.len == 4
        if fields.len == 4:
          let descendant = Pid(parseInt(fields[0]))
          let root = Pid(parseInt(fields[1]))
          check fields[2] == "1" # a guard was started
          check fields[3] == "1" # in a leaf of its own beside the step
          check descendant > 0
          discard kill(launcher, SIGKILL)
          var st: cint
          discard waitpid(launcher, st, 0)
          # The guard waits the 500 ms stop grace first.
          sleep(150)
          check kill(descendant, 0) == 0
          let descendantGone = endsWithin(descendant, 4000)
          let rootGone = endsWithin(root, 4000)
          check descendantGone
          check rootGone
          check kill(decoy, 0) == 0 # outside the leaf: untouched
          if not descendantGone: discard kill(descendant, SIGKILL)
          if not rootGone: discard kill(root, SIGKILL)
        discard kill(decoy, SIGKILL)
        var st2: cint
        discard waitpid(decoy, st2, 0)
        removeFile(marker)
        removeFile(marker & ".step")

    test "control: a launcher that ends normally retires its guard; the leftover lives":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let (exited, code) = runInOwnGroup(proc (): int =
          if not enterCaller(testRoot, "caller-" & $getpid() & ".scope"):
            return 30
          let marker = getTempDir() / ("rq-own-retire-" & $getpid())
          removeFile(marker)
          var spec = plainSpec(["/bin/sh", "-c", "setsid " & sleepExe &
            " 30 & echo $! > '" & marker & "'"], testRoot, "own-leaf-retire")
          spec.stopEndsLeaf = true
          spec.stopGraceMillis = 5000
          var child = launchForwarding(spec)
          if child.leafGuardPid <= 0: return 27
          let guard = Pid(child.leafGuardPid)
          discard child.waitForCompletion(timeout = 5000)
          endForwarding()
          let left = waitForPid(marker)
          removeFile(marker)
          if left <= 0: return 11
          let settle = child.settleOwnLeaf()
          child.close() # retires the guard
          if kill(guard, 0) == 0: return 28 # the guard still runs
          sleep(300)
          let leftAlive = kill(left, 0) == 0
          discard kill(left, SIGKILL)
          if settle.leftoverCount < 1: return 29 # not named
          if not leftAlive: return 16 # a normal end ended the leftover
          0)
        check exited
        check code == 0

    test "a descriptor that names another leaf than the recorded inode reaches nothing":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        # The inode check alone guards this: both leaves are live, so the
        # kernel would let either write through.
        let recorded = testRoot / "inode-recorded"
        let other = testRoot / "inode-other"
        createDir(recorded)
        createDir(other)
        let recordedFd = posix.open(cstring(recorded),
          O_RDONLY or O_DIRECTORY or O_CLOEXEC)
        let otherFd = posix.open(cstring(other),
          O_RDONLY or O_DIRECTORY or O_CLOEXEC)
        check recordedFd >= 0 and otherFd >= 0
        let inode = inodeOf(recordedFd)
        check inode != 0'u64 and inode != inodeOf(otherFd)
        let decoy = fork()
        if decoy == 0:
          discard execv(cstring(sleepExe), allocCStringArray([sleepExe, "30"]))
          exitnow(126)
        check writeText(other / "cgroup.procs", $decoy)
        var problem = ""
        check not killOwnLeaf(otherFd, inode, problem)
        check problem.len > 0
        check not killOwnLeafRaw(otherFd, inode)
        sleep(200)
        check kill(decoy, 0) == 0
        discard kill(decoy, SIGKILL)
        var st: cint
        discard waitpid(decoy, st, 0)
        discard posix.close(recordedFd)
        discard posix.close(otherFd)

    test "the freeze fallback kills exactly the leaf's own members and thaws it":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        # Driven directly: this kernel has cgroup.kill, so the launch path
        # would not reach the fallback.
        let leaf = testRoot / "freeze-fallback"
        createDir(leaf)
        var inside: seq[Pid]
        for _ in 0 ..< 3:
          let p = fork()
          if p == 0:
            discard execv(cstring(sleepExe), allocCStringArray([sleepExe, "30"]))
            exitnow(126)
          inside.add(p)
          check writeText(leaf / "cgroup.procs", $p)
        let decoy = fork()
        if decoy == 0:
          discard execv(cstring(sleepExe), allocCStringArray([sleepExe, "30"]))
          exitnow(126)
        let fd = posix.open(cstring(leaf), O_RDONLY or O_DIRECTORY or O_CLOEXEC)
        check fd >= 0
        check killFrozenProcsRaw(fd)
        for p in inside:
          var st: cint
          check waitpid(p, st, 0) == p
          check WIFSIGNALED(st) and WTERMSIG(st) == SIGKILL
        check kill(decoy, 0) == 0 # outside the leaf: untouched
        check readFile(leaf / "cgroup.freeze").strip() == "0" # thawed
        discard kill(decoy, SIGKILL)
        var st: cint
        discard waitpid(decoy, st, 0)
        discard posix.close(fd)

    test "leafCanBeEnded: this kernel can end a leaf below the test root":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        check leafCanBeEnded(testRoot)
        # A root placement would create is asked through its parent.
        check leafCanBeEnded(testRoot / "not-made-yet" / "below")
        # Not a cgroup, or only the hierarchy's root: nothing is known, so
        # this check refuses nothing (placement fails its own way).
        check leafCanBeEnded(getTempDir() / "rq-not-a-cgroup")
        check leafCanBeEnded("/sys/fs/cgroup/rq-absent-" & $getpid() / "x")
        # A cgroup v2 directory as an old kernel shows it (no cgroup.kill,
        # no cgroup.freeze): refused. Mimicked with plain files.
        let old = getTempDir() / ("rq-old-kernel-" & $getpid())
        createDir(old)
        writeFile(old / "cgroup.controllers", "cpu memory\n")
        writeFile(old / "cgroup.events", "populated 0\n")
        check not leafCanBeEnded(old / "not-made-yet")
        writeFile(old / "cgroup.freeze", "0\n")
        check leafCanBeEnded(old / "not-made-yet") # freeze alone suffices
        removeDir(old)

    test "remove the test root":
      if testRoot.len > 0:
        check removeTestRoot(testRoot) == ""
