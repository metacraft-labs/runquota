## A cgroup root that belongs to one test run, below the user's own
## systemd-delegated subtree (inside the limited, delegated cgroup the test
## runs under, where there is one), and its removal.
##
## WHY A ROOT OF ITS OWN. RunQuota's launchers place trees below
## `runquota.slice` in the user's `user@<uid>.service` subtree by default. A
## test must never write there: that is the user's real root, shared with
## every RunQuota launcher the user runs while the suite runs. Each test run
## therefore gets `runquota-test-<pid>-<n>-<ms>.slice` beside it, or
## `L/runquota-test-<pid>-<n>-<ms>` inside the delegated, limited cgroup L
## that runs it (`delegatedTestRoot`), names it in
## `RUNQUOTA_CGROUP_ROOT` for the clients it starts, and removes it at the
## end. The suite runner sets `RUNQUOTA_CGROUP_ROOT=off` for every other
## test (`scripts/run_tests.sh`).
##
## REMOVAL KILLS NOTHING. The processes in a test root are the test's own
## burners, which end by their own deadlines; removal waits for each cgroup
## to empty (`cgroup.events` `populated 0`) and only then removes it, deepest
## first. A cgroup still populated at the end of the wait is reported, with
## its path, rather than killed.

when defined(linux):
  import std/[algorithm, os, posix, strutils, times]

  import runquota_core
  import runquota_process

  proc isTreeLeafOf*(cgroup, dir: string): bool =
    ## Whether `cgroup` is a leaf a launcher made for one tree directly in
    ## `dir`: `<dir>/cap-<launcher pid>-<n>`. Both as the test has them,
    ## below the cgroup mount or relative to it.
    let prefix = dir & "/" & CapLeafPrefix
    if not cgroup.startsWith(prefix):
      return false
    let parts = cgroup[prefix.len .. ^1].split('-')
    parts.len == 2 and parts[0].len > 0 and parts[1].len > 0 and
      parts[0].allCharsInSet(Digits) and parts[1].allCharsInSet(Digits)

  proc sharesLeaves*(root: string): bool =
    ## Whether a tree that THIS process (or a launcher it starts) places
    ## below `root` with the memory-cap mode off and no CPU cap joins its
    ## directory's `shared` leaf: only when `root` lies inside this process's
    ## own unit, as in a delegated unit with a limit. Anywhere else each tree
    ## has a leaf of its own (`ownLeafTarget`). The launcher's own rule, which
    ## `t_own_leaf` checks against real cgroups.
    leafWithinCaller(root, callerUnitDir(readFile("/proc/self/cgroup")))

  proc isUnmeasuredLeafOf*(cgroup, dir, root: string): bool =
    ## Whether `cgroup` is the leaf in `dir` (both below the cgroup mount, or
    ## both relative to it) that such a tree gets under the test root `root`.
    if sharesLeaves(root): cgroup == dir & "/" & SharedLeafName
    else: cgroup.isTreeLeafOf(dir)

  var rootSequence = 0

  proc noCgroupLimits(path: string): string {.nimcall, gcsafe, raises: [].} =
    ## A reader that finds no limit: resolves the default root's PATH, which
    ## `delegatedTestRoot` then checks against this process's limits itself.
    ""

  proc forTest(launcherReason: string): string =
    ## A launcher's refusal, reworded for a skipped test: the launcher's
    ## refusals end by saying what happens to its tree ("the tree runs in
    ## the launcher's cgroup, under the limit"), which is not what happens
    ## to a test that has no root -- it is skipped. That clause is replaced.
    const consequence = "the tree runs in the launcher's cgroup"
    var text = launcherReason
    let at = text.find(consequence)
    if at >= 0:
      text = text[0 ..< at].strip(leading = false, chars = {' ', ';', ','})
    text & "; so this test has no cgroup root and is skipped"

  proc delegatedTestRoot*(reason: var string; checkLimits = true): string =
    ## A fresh, test-owned root, or "" with `reason` when this host gives
    ## the user no delegated cgroup v2 subtree with the cpu controller (a CI
    ## container, a system service) or the test runs under a limit it cannot
    ## stay under. The root is not created here: the first launch creates
    ## it, as in production, and `removeTestRoot` takes it away.
    ##
    ## WHERE IT GOES follows the rule RunQuota's launchers follow for their
    ## own root (`resolveCgroupRoot`, the caller's limits): a tree placed
    ## beside the user's `runquota.slice` leaves every cgroup between this
    ## process and `user@<uid>.service`, so with `checkLimits` (the default)
    ## the deepest limited one of those, L, other than the agent session's
    ## scope that `RUNQUOTA_AGENT_SESSION_SCOPE` names, decides:
    ##
    ## * no such L: `runquota-test-<pid>-<n>-<ms>.slice` beside
    ##   `runquota.slice`, as before;
    ## * L delegated by systemd (a `systemd-run --user -p MemoryMax=... -p
    ##   Delegate=yes` around the suite, the way shared build hosts cap a
    ##   step): `L/runquota-test-<pid>-<n>-<ms>`, inside L, so the test's
    ##   trees stay under L's limit. L is prepared as a launcher prepares a
    ##   holder (`prepareHolder`): L's processes, this one included, move
    ##   into `L/caller` and the controllers are enabled below L;
    ## * L not delegated: "", and the reason is the launcher's own refusal,
    ##   which names L, its limit and `-p Delegate=yes`.
    ##
    ## `checkLimits = false` is for the test that starts its launchers in
    ## scopes of their own: always the slice beside `runquota.slice`.
    let own = readFile("/proc/self/cgroup")
    let uid = int(getuid())
    let default = resolveCgroupRoot("", own, uid,
      hostSwitchOn = true, read = noCgroupLimits)
    if not default.usable:
      reason = default.reason
      return ""
    var parent = default.path.parentDir
    var suffix = ".slice"
    if checkLimits:
      # The production resolution with the real limits and the real
      # delegation answer: a root of its own only where a launcher here
      # would place its trees too.
      let held = resolveCgroupRoot("", own, uid, hostSwitchOn = true,
        agentScope = getEnv(AgentSessionScopeEnvVar).strip())
      if not held.usable:
        reason = forTest(held.reason)
        return ""
      if held.holder.len > 0:
        var problem = ""
        let holderTarget = CgroupTarget(root: held.path, holder: held.holder,
          holderLimit: held.holderLimit, cpuWeight: cpuWeightFor(
            sessionPriorityNormal))
        if not prepareHolder(holderTarget, problem):
          reason = forTest(problem)
          return ""
        parent = held.holder
        # Inside a delegated unit the payload's cgroups carry no unit
        # suffix: they are not systemd's units (systemd.io/CGROUP_DELEGATION).
        suffix = ""
    inc rootSequence
    let root = parent / ("runquota-test-" & $getCurrentProcessId() &
      "-" & $rootSequence & "-" & $int64(epochTime() * 1000) & suffix)
    let problem = probeRoot(CgroupRoot(state: crsExplicit, path: root))
    if problem.len > 0:
      reason = problem
      return ""
    root

  proc delegatedMemoryTestRoot*(reason: var string): string =
    ## `delegatedTestRoot`, for tests of the memory cap: also "" with
    ## `reason` when the memory controller is not delegated to the user's
    ## subtree (`probeMemory`), so a memory test is reported skipped rather
    ## than failed on a host that cannot cap.
    let root = delegatedTestRoot(reason)
    if root.len == 0:
      return ""
    let probe = probeMemory(CgroupRoot(state: crsExplicit, path: root))
    if not probe.available:
      reason = probe.problem
      return ""
    root

  proc populated(dir: string): bool =
    try:
      for line in readFile(dir / "cgroup.events").splitLines():
        if line.startsWith("populated "):
          return line.endsWith(" 1")
    except IOError, OSError:
      discard
    false

  proc cgroupDirsBelow*(root: string): seq[string] =
    ## Every cgroup directory below `root` (not `root` itself).
    if not dirExists(root):
      return
    for path in walkDirRec(root, yieldFilter = {pcDir}, followFilter = {pcDir}):
      result.add(path)

  proc removeTestRoot*(root: string; waitMillis = 30_000): string =
    ## Remove `root` and everything below it once empty, deepest first.
    ## Returns "" when it is gone, else what is left and why.
    if root.len == 0 or not dirExists(root):
      return ""
    if not root.contains("/runquota-test-"):
      return "refusing to remove " & root & ": not a test root"
    var dirs = cgroupDirsBelow(root)
    dirs.sort(proc (a, b: string): int = cmp(b.len, a.len))
    dirs.add(root)
    let deadline = epochTime() + float(waitMillis) / 1000.0
    for dir in dirs:
      while populated(dir) and epochTime() < deadline:
        sleep(50)
      if populated(dir):
        return "cgroup " & dir & " still holds processes after " &
          $waitMillis & " ms"
      if not removeEmptyCgroup(dir):
        return "cannot remove cgroup " & dir
    ""

  proc moveSelfTo(cgroup: string) =
    ## Moves this process into `cgroup`, or raises. Read back, because
    ## `writeFile` does not report a write that the kernel refuses: the text
    ## is written when the file is closed, and that error is ignored.
    writeFile(cgroup / "cgroup.procs", $getCurrentProcessId())
    let now = CgroupMountPoint & cgroupOfPid(getCurrentProcessId())
    doAssert now == cgroup, "this process is in " & now & ", not in " & cgroup

  proc enableBelow(dir, controller: string) =
    ## Enables `controller` for the directories below `dir`, or raises; read
    ## back for the same reason.
    writeFile(dir / "cgroup.subtree_control", "+" & controller)
    let enabled = readFile(dir / "cgroup.subtree_control").splitWhitespace()
    doAssert controller in enabled, controller & " is not enabled below " & dir

  template withSharedLeaves*(trees, body: untyped) =
    ## Runs `body` with `trees`, a fresh root whose trees join the `shared`
    ## leaf of their directory (`sharesLeaves`), wherever the suite runs: for
    ## a case about that leaf. Where a test root lies outside this process's
    ## unit, this process moves into a cgroup named like a unit that contains
    ## `trees`, and back afterwards. A failure to set this up is raised, and
    ## fails the case; use it only where `delegatedMemoryTestRoot` found a
    ## root. The way back needs the cgroup this process came from: a scope
    ## that held nothing else is gone by then, and the case fails.
    block:
      var why = ""
      let outer = delegatedMemoryTestRoot(why)
      doAssert outer.len > 0, why
      let inside = sharesLeaves(outer)
      let home = CgroupMountPoint & cgroupOfPid(getCurrentProcessId())
      let unit = outer / "caller-" & $getCurrentProcessId() & ".scope"
      let trees = if inside: outer else: unit / "trees"
      try:
        if not inside:
          createDir(unit / "caller")
          createDir(trees)
          # The trees' root needs the controllers from both directories above.
          for dir in [outer, unit]:
            for controller in ["cpu", "memory"]:
              enableBelow(dir, controller)
          moveSelfTo(unit / "caller")
          doAssert sharesLeaves(trees)
        body
      finally:
        if not inside:
          moveSelfTo(home)
        let left = removeTestRoot(outer)
        doAssert left.len == 0, left
