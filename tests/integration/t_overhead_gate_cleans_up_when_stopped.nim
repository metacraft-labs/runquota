## The overhead gate removes its cgroup roots when it is stopped, and a
## later gate removes the roots of gates that no longer run.
##
## THE DEFECT. The gate is run on shared hosts and stopped when the host
## turns noisy (`systemctl --user stop`: SIGTERM; Ctrl-C: SIGINT). Either
## signal ended it on the spot, so its clean-up never ran: the cgroup roots
## it made below the user's delegated subtree (`runquota-gate-<pid>.slice`
## for `--switch=cgroups`, `runquota-gate-<pid>-off.slice` and `-on.slice`
## for `--switch=memory-cap`) stayed there, empty, for good, and so did its
## scratch directory in `TMPDIR`.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * A gate stopped by SIGTERM (`--switch=cgroups`) or SIGINT
##   (`--switch=memory-cap:controller`, two roots) removes its roots and its
##   scratch directory, says `STOPPED`, and ends BY the signal (not with an
##   exit status), so whoever stopped it sees it stopped. Each signal is
##   sent during set-up (the cgroups switch's migration probe; the memory
##   cap's as soon as both roots exist) and in a round whose actions would
##   run for hours. Mutations: dropping
##   `armStopSignals()` from the gate's `main` (the signal then ends the
##   gate where it stands, and its roots stay: exactly the issue's
##   observation); making `signalRunGroup` a no-op (the gate then waits for
##   the round and misses the deadline); the migration probe raising on an
##   interrupted read (the probe, interrupted in-process by a stream of
##   SIGTERMs, then raises a failed join instead of `GateStopped`; the
##   end-to-end set-up stop then reports `ERROR:` when its signal lands in
##   that read, which is up to the scheduler).
## * A gate run removes the empty root of a gate that no longer runs, from
##   the real delegated subtree it places under. Mutation: dropping the
##   `sweepDeadGateCgroups` call from `main`.
## * `sweepDeadGateCgroups` on its own, over real cgroups of a test-owned
##   directory: an empty dead gate's root goes, nested cgroups first; a
##   live gate's root, a populated dead one, and directories that are not
##   gate roots stay; the populated one goes once its tree has ended.
##   Mutation: not checking whether the owner is alive (the live gate's
##   root is then taken).
##
## NOTHING OUTLIVES A CASE. Each gate runs in a test-owned cgroup it joins
## before it execs, and the case ends everything in that cgroup and in the
## gate's roots however the gate ended: a gate that dies by the signal
## without its clean-up (the regression this file catches) would otherwise
## leave a round of hours-long loops running on the host. The same cgroup
## is how the cases check that the stopped gate left no process behind.
##
## NO MOCKS. The real gate binary, compiled from
## `benchmarks/lib/runquota_overhead_gate.nim` by this test in its own
## build mode, the real `runquota` CLI and `runquotad` (`daemon_binary`), and
## real cgroups. Linux only: the roots are cgroup v2 directories.
##
## WHERE THIS CANNOT RUN. The gate places beside `runquota.slice`, so a gate
## under a limited cgroup gets no root (`gateCgroupRoot`), and the end-to-end
## cases skip with that reason, as every placing test does
## (`cgroup_test_root.delegatedTestRoot`): under `systemd-run --scope -p
## MemoryMax=...`, name the scope's unit in `RUNQUOTA_AGENT_SESSION_SCOPE` to
## run them.

import reasoned_skip

when defined(linux):
  import std/[algorithm, os, osproc, posix, strutils, times]

  import runquota_core
  import runquota_process
  import cgroup_test_root
  import daemon_binary

  import ../../benchmarks/lib/runquota_overhead_gate as gate
  import ../../benchmarks/lib/runquota_overhead_gate/process_cost

  proc delegatedParent(jail: string): string =
    ## The directory the gate makes its roots in: the parent of the default
    ## root, resolved as the gate resolves it, from the cgroup it runs in
    ## (`jail`, a directory under `CgroupMountPoint`): its
    ## `/proc/self/cgroup` is that cgroup's single cgroup v2 line.
    let own = "0::/" & jail.relativePath(CgroupMountPoint) & "\n"
    let default = resolveCgroupRoot("", own,
      int(getuid()), hostSwitchOn = true,
      agentScope = getEnv(AgentSessionScopeEnvVar).strip(), mayAsk = false)
    if default.usable: default.path.parentDir else: ""

  proc gateRootsOf(parent: string; pid: int): seq[string] =
    for kind, name in walkDir(parent, relative = true):
      if kind == pcDir and gateCgroupOwner(name) == pid:
        result.add(parent / name)

  proc anyPopulated(roots: seq[string]): bool =
    for root in roots:
      if "populated 1" in readFile(root / "cgroup.events"):
        return true

  proc joinCgroup(dir: string; pid: int) =
    ## Move `pid` into the cgroup `dir`, checked: `writeFile` would drop
    ## the kernel's refusal, which `write(2)` reports.
    let fd = posix.open(cstring(dir / "cgroup.procs"), O_WRONLY or O_CLOEXEC)
    if fd < 0:
      raiseOSError(osLastError(), "open " & dir / "cgroup.procs")
    let text = $pid
    let wrote = posix.write(fd, cstring(text), text.len)
    let err = osLastError()
    discard posix.close(fd)
    if wrote != text.len:
      raiseOSError(err, "join " & dir)

  proc deadPid(): int =
    ## The pid of a process that has exited and been reaped.
    let p = startProcess(findExe("true", followSymlinks = false))
    discard p.waitForExit()
    result = p.processID
    p.close()

  var gateBinary = ""

  proc compileGate(): string =
    ## The gate, built from this checkout in this test's build mode.
    let outPath = getCurrentDir() / "build" / "test-bin" /
      "overhead_gate_stop_test_gate"
    var args = @["c", "--threads:on", "--hints:off",
      "--nimcache:build/nimcache/overhead_gate_stop_test_gate",
      "--out:" & outPath]
    when defined(release):
      args.add("-d:release")
    args.add("benchmarks/lib/runquota_overhead_gate.nim")
    let build = execProcess(findExe("nim"), args = args,
      options = {poStdErrToStdOut})
    if not fileExists(outPath):
      echo build
      return ""
    outPath

  proc childEnv(tmp: string): seq[string] =
    for key, value in envPairs():
      if key != "TMPDIR":
        result.add(key & "=" & value)
    result.add("TMPDIR=" & tmp)

  type
    Trigger = enum
      atRoots
        ## As soon as the switch's roots exist: before the rounds, while
        ## the case is being set up.
      inProbe
        ## While the cgroups switch's migration probe runs (its group's
        ## directory exists under the root only then): the probe waits on
        ## each child it forks, and a stop interrupts those waits.
      inRound
        ## Once a round's driver shell (the gate's own child, `/bin/sh`)
        ## runs, with actions long enough that the round would outlast the
        ## test's deadline unless the gate ends it.

    StopOutcome = object
      ## What a stopped gate did, for the test body to check (a `check` in
      ## a plain proc would not fail the case it runs in).
      reachedTrigger: bool
        ## The roots existed (and, `inRound`, a round ran) when signalled.
      rootsBefore: seq[string]
      staleSwept: bool
        ## The dead gate's root this test planted was gone by then.
      exitedInTime: bool
      status: cint
      output: string
      rootsAfter: seq[string]
      scratchLeft: seq[string]
      processesLeft: string
        ## The processes still in the gate's own cgroup some seconds after
        ## it exited ("" when none): its daemons, a round's driver, the
        ## launchers and their trees, wherever they were reparented to.

  const
    InRoundTurns = 2_000_000_000
      ## Loop turns per action for `inRound`: hours of shell arithmetic per
      ## action, so a gate that waited for the round instead of ending it
      ## could not exit before `StopDeadlineSeconds`.
    StopDeadlineSeconds = 90.0
    SetUpAttempts = 3

  proc removeTree(dir: string) =
    ## Remove the cgroup `dir` and the cgroups below it, deepest first.
    ## (`cgroup_test_root.removeTestRoot` takes only `runquota-test-` roots.)
    if not dirExists(dir):
      return
    var dirs = cgroupDirsBelow(dir)
    dirs.sort(proc (a, b: string): int = cmp(b.len, a.len))
    dirs.add(dir)
    for d in dirs:
      discard removeEmptyCgroup(d)

  proc childrenOf(pid: int): seq[int] =
    ## The children of every thread of `pid`.
    for kind, task in walkDir("/proc/" & $pid & "/task"):
      let text = try: readFile(task / "children") except IOError: ""
      for child in text.splitWhitespace():
        try: result.add(parseInt(child)) except ValueError: discard

  proc roundRunning(pid: int): bool =
    ## Whether the gate `pid` has a round's driver shell as its child.
    let children = try:
        readFile("/proc/" & $pid & "/task/" & $pid & "/children")
      except IOError: ""
    for child in children.splitWhitespace():
      let comm = try: readFile("/proc/" & child & "/comm").strip()
        except IOError: ""
      if comm == "sh":
        return true

  proc stopGate(switch: string; sig: cint; rootCount: int;
                trigger: Trigger): StopOutcome =
    ## Start the gate on `run-64 --switch=<switch>`, wait until its
    ## `rootCount` roots exist (each arm's is made by its first launch) and
    ## `trigger` holds, send `sig`, and report what it left.
    # THE GATE RUNS IN A CGROUP OF THE TEST'S OWN, joined before it execs,
    # so every process it starts -- its daemons, a round's driver, the
    # launchers and their trees, reparented or not -- can be found and
    # ended however the gate ends. A gate that died by the signal without
    # its clean-up (what this test exists to catch) leaves a round of
    # hours-long loops behind, and only the cgroup still holds them. The
    # cgroup has no limit, so the gate still gets its roots
    # (`gateCgroupRoot`).
    var jailReason = ""
    let jail = delegatedTestRoot(jailReason, checkLimits = false)
    if jail.len == 0:
      return
    createDir(jail)
    defer:
      try: writeFile(jail / "cgroup.kill", "1")
      except IOError: discard
      let left = removeTestRoot(jail, waitMillis = 10_000)
      if left.len > 0:
        echo left
    # Where the gate makes its roots, resolved from the jail, the cgroup the
    # gate runs in, not from this process's: under a limited, delegated unit
    # (`systemd-run -p MemoryMax=... -p Delegate=yes`) the two differ, and a
    # test looking in its own unit would never see the gate's roots.
    let parent = delegatedParent(jail)
    if parent.len == 0:
      return
    # A dead gate's root, which this run must sweep.
    let stale = parent / (GateCgroupPrefix & $deadPid() & "-on.slice")
    createDir(stale / "leaf")
    defer: removeTree(stale)
    # Short: the arms' sockets live in the scratch directory under it.
    let tmp = "/tmp/rqgs-" & $getpid() & "-" & $sig & "-" & $trigger
    createDir(tmp)
    defer: removeDir(tmp)
    let log = tmp & ".log"
    defer: removeFile(log)
    var argv = @[gateBinary, "--case=run-64", "--switch=" & switch,
      "--cli=" & cliPath(), "--daemon=" & daemonPath(), "--max-rounds=200"]
    if trigger == inRound:
      argv.add("--action-turns=" & $InRoundTurns)
    argv = @[findExe("sh", followSymlinks = false), "-c",
      "echo $$ > \"$0/cgroup.procs\" && exec \"$@\"", jail] & argv
    let pid = spawnChild(argv, childEnv(tmp), getCurrentDir(), log)
    var reaped = false
    proc tryReap(status: var cint): bool =
      if not reaped and waitpid(Pid(pid), status, WNOHANG) == Pid(pid):
        reaped = true
      reaped
    defer:
      # Whatever happened: end the gate if it still runs, then everything
      # in its cgroup and in its roots (placed trees), and remove the roots.
      if not reaped:
        discard posix.kill(Pid(pid), SIGKILL)
        var status: cint
        discard waitpid(Pid(pid), status, 0)
      try: writeFile(jail / "cgroup.kill", "1")
      except IOError: discard
      for root in gateRootsOf(parent, pid):
        try: writeFile(root / "cgroup.kill", "1")
        except IOError: discard
        let emptyBy = epochTime() + 10
        while epochTime() < emptyBy and anyPopulated(@[root]):
          sleep(20)
        removeTree(root)
    let deadline = epochTime() + 300
    while epochTime() < deadline and not tryReap(result.status):
      let roots = gateRootsOf(parent, pid)
      let reached =
        case trigger
        of atRoots: true
        of inProbe:
          roots.len > 0 and
            dirExists(roots[0] / groupDirName(MigrationProbeGroup))
        of inRound: roundRunning(pid)
      if roots.len >= rootCount and reached:
        result.reachedTrigger = true
        result.rootsBefore = roots
        break
      # The set-up triggers poll without pausing: the windows they aim at
      # last a fraction of a second.
      if trigger == inRound:
        sleep(5)
    result.staleSwept = not dirExists(stale)
    if result.reachedTrigger:
      discard posix.kill(Pid(pid), sig)
      let stopDeadline = epochTime() + StopDeadlineSeconds
      while epochTime() < stopDeadline and not tryReap(result.status):
        sleep(50)
      result.exitedInTime = reaped
    result.output = readFile(log)
    result.rootsAfter = gateRootsOf(parent, pid)
    if reaped:
      # What the gate started has had its own signal; give it time to end.
      let quietBy = epochTime() + 10
      while epochTime() < quietBy and anyPopulated(@[jail]):
        sleep(50)
      for line in readFile(jail / "cgroup.procs").splitLines():
        if line.len > 0:
          let comm = try: readFile("/proc/" & line & "/comm").strip()
            except IOError: "?"
          result.processesLeft.add(line & " (" & comm & ") ")
    for _, path in walkDir(tmp):
      result.scratchLeft.add(path)

  template checkStopped(run: StopOutcome; sig: cint; rootCount: int) =
    let outcome = run
    if not (outcome.exitedInTime and WIFSIGNALED(outcome.status) and
        WTERMSIG(outcome.status) == sig and outcome.rootsAfter.len == 0 and
        ("STOPPED: stopped by signal " & $sig) in outcome.output):
      echo outcome.output
    # Not vacuous: the gate had made its roots (and was where the trigger
    # says) when the signal came.
    require outcome.reachedTrigger
    check outcome.rootsBefore.len == rootCount
    check outcome.staleSwept
    # Promptly: an `inRound` round runs for hours unless the gate ends it.
    require outcome.exitedInTime
    # Ended by the signal it got, after its clean-up said so (never as an
    # error, whatever the signal interrupted).
    check WIFSIGNALED(outcome.status)
    check WTERMSIG(outcome.status) == sig
    check ("STOPPED: stopped by signal " & $sig) in outcome.output
    check "ERROR:" notin outcome.output
    # THE ISSUE: no root of this gate is left, nor its scratch directory
    # (`rqgate*`, with the arms' daemons' files).
    check outcome.rootsAfter.len == 0
    for root in outcome.rootsBefore:
      check not dirExists(root)
    check outcome.scratchLeft.len == 0
    # Nor any process it started: the round it ended, its daemons.
    check outcome.processesLeft == ""

  proc gateBuilt(): bool =
    if gateBinary.len == 0:
      gateBinary = compileGate()
    gateBinary.len > 0

  suite "the overhead gate stopped by a signal":
    test "SIGTERM in a round (--switch=cgroups): the round's run is ended, its root and scratch go, and it ends by SIGTERM":
      var reason = ""
      if delegatedTestRoot(reason).len == 0:
        skipBecause("no delegated cgroup v2 subtree to place in: " & reason)
      else:
        require gateBuilt()
        checkStopped(stopGate("cgroups", SIGTERM, 1, inRound), SIGTERM, 1)

    test "SIGTERM during the migration probe (--switch=cgroups, set-up): reported and ended as a stop":
      var reason = ""
      if delegatedTestRoot(reason).len == 0:
        skipBecause("no delegated cgroup v2 subtree to place in: " & reason)
      else:
        require gateBuilt()
        # Repeated: which of the probe's waits the signal interrupts is up
        # to the scheduler (each stop takes about a second).
        for attempt in 1 .. SetUpAttempts:
          checkStopped(stopGate("cgroups", SIGTERM, 1, inProbe), SIGTERM, 1)

    test "SIGINT in a round (--switch=memory-cap:controller): both roots go":
      var reason = ""
      if delegatedMemoryTestRoot(reason).len == 0:
        skipBecause("no delegated memory controller to cap with: " & reason)
      else:
        require gateBuilt()
        checkStopped(stopGate("memory-cap:controller", SIGINT, 2, inRound),
          SIGINT, 2)

    test "SIGINT as soon as both roots exist (--switch=memory-cap:controller)":
      var reason = ""
      if delegatedMemoryTestRoot(reason).len == 0:
        skipBecause("no delegated memory controller to cap with: " & reason)
      else:
        require gateBuilt()
        checkStopped(stopGate("memory-cap:controller", SIGINT, 2, atRoots),
          SIGINT, 2)

  suite "sweeping the roots of gates that no longer run":
    test "names: only gate roots carry an owner":
      check gateCgroupOwner("runquota-gate-123.slice") == 123
      check gateCgroupOwner("runquota-gate-123-on.slice") == 123
      check gateCgroupOwner("runquota-gate-123-engine-off.slice") == 123
      check gateCgroupOwner("runquota-gate-.slice") == 0
      check gateCgroupOwner("runquota-gate-12x.slice") == 0
      check gateCgroupOwner("runquota-gate-123-on") == 0
      check gateCgroupOwner("runquota-test-123.slice") == 0
      check gateCgroupOwner("runquota.slice") == 0

    test "empty roots of dead gates go; live, populated and foreign ones stay":
      var reason = ""
      let dir = delegatedTestRoot(reason, checkLimits = false)
      if dir.len == 0:
        skipBecause("no delegated cgroup v2 subtree: " & reason)
      else:
        createDir(dir)
        let sleepExe = findExe("sleep", followSymlinks = false)
        # `owner` stands for a gate that still runs; `tree` for a process
        # still running in a dead gate's root.
        var owner = startProcess(sleepExe, args = ["120"])
        var tree = startProcess(sleepExe, args = ["120"])
        defer:
          for p in [owner, tree]:
            if p.running:
              p.terminate()
              discard p.waitForExit()
            p.close()
          let left = removeTestRoot(dir)
          if left.len > 0:
            echo left
        let dead = deadPid()
        let deadRoot = dir / (GateCgroupPrefix & $dead & ".slice")
        let deadArm = dir / (GateCgroupPrefix & $dead & "-off.slice")
        let deadPopulated = dir / (GateCgroupPrefix & $dead &
          "-engine-on.slice")
        let liveRoot = dir / (GateCgroupPrefix & $owner.processID &
          "-on.slice")
        let foreign = dir / ("runquota-test-" & $dead & ".slice")
        for d in [deadRoot, deadArm, deadArm / "group" / "leaf",
                  deadPopulated, deadPopulated / "leaf", liveRoot, foreign]:
          createDir(d)
        joinCgroup(deadPopulated / "leaf", tree.processID)
        check "populated 1" in readFile(deadPopulated / "cgroup.events")
        let removed = sweepDeadGateCgroups(dir)
        check deadRoot in removed
        check deadArm in removed
        check removed.len == 2
        check not dirExists(deadRoot)
        check not dirExists(deadArm)
        check dirExists(liveRoot)
        check dirExists(foreign)
        check dirExists(deadPopulated / "leaf")
        # Its tree ends: the next sweep takes it.
        tree.terminate()
        discard tree.waitForExit()
        let emptyBy = epochTime() + 10
        while epochTime() < emptyBy and
            "populated 1" in readFile(deadPopulated / "cgroup.events"):
          sleep(20)
        check sweepDeadGateCgroups(dir) == @[deadPopulated]
        check not dirExists(deadPopulated)
        check dirExists(liveRoot)
        # Its owner ends: its root is a dead gate's now.
        owner.terminate()
        discard owner.waitForExit()
        check sweepDeadGateCgroups(dir) == @[liveRoot]
        check dirExists(foreign)

  # LAST, because it arms the stop handlers in THIS process and leaves a
  # stop recorded, which every later run through `runMeasured` would take.
  suite "the migration probe under a stop":
    test "a stop interrupting the probe's waits is a stop, not a failed join":
      var reason = ""
      let dir = delegatedTestRoot(reason, checkLimits = false)
      if dir.len == 0:
        skipBecause("no delegated cgroup v2 subtree: " & reason)
      else:
        # The test's own root stands for the gate's: a root directly below
        # the delegated subtree, which the probe's group and leaf go under.
        armStopSignals()
        # SIGTERM to this process every millisecond while the probe runs:
        # its parent side is blocked in `read`/`waitpid` for most of each
        # sample, so a signal lands in those waits.
        var pelter = startProcess(findExe("sh", followSymlinks = false),
          args = ["-c", "while kill -TERM " & $getpid() &
            "; do sleep 0.001; done"])
        defer:
          if pelter.running:
            pelter.kill()
            discard pelter.waitForExit()
          pelter.close()
          let left = removeTestRoot(dir)
          if left.len > 0:
            echo left
        let waitBy = epochTime() + 10
        while stopRequested() == 0 and epochTime() < waitBy:
          sleep(1)
        require stopRequested() == SIGTERM
        var raised = "nothing"
        try:
          discard migrationProbe(dir)
        except GateStopped:
          raised = "GateStopped"
        except CatchableError as err:
          raised = $err.name & ": " & err.msg
        check raised == "GateStopped"
else:
  platformUnavailable("t_overhead_gate_cleans_up_when_stopped", "Linux",
    "the gate's roots are cgroup v2 directories")
