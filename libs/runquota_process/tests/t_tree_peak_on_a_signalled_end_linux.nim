## A placed tree's peak covers the whole tree on every end, also when its
## root is killed by a signal while descendants hold the memory.
##
## WHY. Admission reserves memory for a command from its recorded peaks. A
## run whose root was stopped by a signal used to record only what its root
## had already waited for, so a step of several GB was recorded as a few MB
## and the next run of it was admitted on that figure.
##
## THE CASE. A placed tree
## with no memory cap runs a real `git commit` whose `pre-commit` hook execs
## this binary, which allocates and touches 64 MiB, writes a marker and
## sleeps. The test then sends SIGTERM to the tree's root (`git`), as a
## `timeout` or a `systemctl stop` does, while the hook still holds the
## memory. `wait4` cannot see the hook: `git` reaped nothing before it died.
## The completion must still carry the tree's peak, measured by the tree's
## own leaf (`memory.peak`), and the leaf must have been the tree's own.
##
## THE TIMEOUT ROOT (issue amended 2026-12-21: heavy-slot's root is
## `timeout`): the root is `timeout 5 git commit ...`, which kills `git`
## mid-hook, reaps it and EXITS 124 -- not signalled, yet the hook it never
## reaped is lost to its rusage in the same way. The completion must carry
## the leaf's peak, and the case shows that the root's `ru_maxrss` alone
## does not.
##
## THE TREE'S CPU: a hook that uses 2 s of CPU under a SIGTERMed root, and
## says how much it used; the completion's CPU totals must carry it, from the
## leaf's `cpu.stat`.
##
## CONTROL: the same hook allowed to finish, with the root exiting normally.
## The completion reports the leaf's peak there too, so the signalled case
## is not passing for a reason that would hold without the leaf.
##
## NO LEAF: the same signalled tree launched without placement. Nothing
## counted the tree, so the completion must say its figures cover only part
## of it (`figuresCoverPartOfTree`). With a leaf it must say so too: the
## leaf's peak is reported beside the completion's own, not in it. A root
## that exits by itself makes no such claim, unless its leaf counted clearly
## more CPU than its `rusage`: it left a busy process behind.
##
## Falsifying mutations (to be applied to the fix and observed to fail
## here): placing an uncapped tree in the group's `shared/` leaf (the peak is
## then not the tree's own, and the leaf check fails); reading the leaf only
## when a memory cap is wanted (the signalled case then reports no leaf
## peak); folding the leaf's peak into `peakResidentMemoryBytes` (the
## signalled case then reports the hook's memory there); not raising the
## totals from the leaf's `cpu.stat` (the CPU case then reads the killed root's few milliseconds);
## `figuresCoverPartOfTree` always false (the no-leaf case), or false for a
## tree with a leaf (the signalled case); judging the leaf's CPU after the
## totals were raised to it, or not at all (the busy process left behind);
## judging it in a leaf that is not the tree's own (the shared leaf).
##
## NO MOCKS: real git, a real hook, real processes and real cgroups of a
## test-owned root below the user's delegated subtree
## (`delegatedMemoryTestRoot`). Where the host gives the user no delegated
## memory controller, the host cases are reported SKIPPED with the reason.
import std/[monotimes, os, osproc, strutils, times, unittest]
import runquota_core
import runquota_process
when defined(linux):
  import std/posix
  import cgroup_test_root

const
  MiB = 1'u64 shl 20
  HookMiB = 64
  ## What a figure that includes the hook reaches at least. Half: memory that
  ## a host short of memory swaps out while the hook still allocates is in no
  ## peak. The root alone uses a few MiB.
  HookSeen = HookMiB.uint64 * MiB div 2
  BurnLimitMs = 90_000
    ## The longest a hook may take to use its CPU time on a full host.

when defined(linux):
  var MAP_ANONYMOUS_FLAG {.importc: "MAP_ANONYMOUS",
      header: "<sys/mman.h>".}: cint

  # Helper modes: this binary is the hook's program.
  #   --alloc-hold <MiB> <hold-ms> <marker>
  #   --burn-hold <burn-ms> <hold-ms> <marker>: use that much CPU, then hold;
  #   the marker begins with how much was used, in microseconds
  if paramCount() == 4 and paramStr(1) == "--burn-hold":
    # Its own CPU time, not the clock's, so a busy host only makes it longer.
    let until = parseInt(paramStr(2)) / 1000
    let limit = getMonoTime() + initDuration(milliseconds = BurnLimitMs)
    var x = 0'u64
    while cpuTime() < until:
      if getMonoTime() > limit: quit(3)
      for k in 0 ..< 100_000:
        x = x * 6364136223846793005'u64 + 1442695040888963407'u64
    let used = int(cpuTime() * 1e6)
    writeFile(paramStr(4) & ".new", $used & " " & $(x and 1))
    moveFile(paramStr(4) & ".new", paramStr(4))
    sleep(parseInt(paramStr(3)))
    quit(0)
  if paramCount() == 4 and paramStr(1) == "--alloc-hold":
    let size = parseInt(paramStr(2)) * 1024 * 1024
    let base = mmap(nil, size, PROT_READ or PROT_WRITE,
      MAP_PRIVATE or MAP_ANONYMOUS_FLAG, -1, 0)
    if base == MAP_FAILED:
      quit(3)
    let bytes = cast[ptr UncheckedArray[byte]](base)
    var i = 0
    while i < size:
      bytes[i] = 1 # every page written, so the kernel charges it
      i += 4096
    writeFile(paramStr(4), "held")
    sleep(parseInt(paramStr(3)))
    quit(0)

  proc scratchRepo(holdMs: int; marker: string; mode = "--alloc-hold";
                   first = $HookMiB): string =
    ## A git repository with one staged file and a `pre-commit` hook that
    ## execs this binary's helper ``mode`` (`--alloc-hold <MiB>` or
    ## `--burn-hold <burn-ms>`, then the hold and the marker), installed in
    ## the repository's own hooks directory (`.git/hooks`), where git looks
    ## by default.
    result = getTempDir() / ("rq-treepeak-" & $getCurrentProcessId() & "-" &
      $holdMs & mode)
    removeDir(result)
    createDir(result)
    doAssert execCmd("git -C " & quoteShell(result) & " init -q") == 0
    let hook = result / ".git" / "hooks" / "pre-commit"
    createDir(hook.parentDir)
    writeFile(hook, "#!/bin/sh\nexec " &
      quoteShell(getAppFilename()) & " " & mode & " " & first & " " &
      $holdMs & " " & quoteShell(marker) & "\n")
    setFilePermissions(hook, {fpUserRead, fpUserWrite, fpUserExec})
    writeFile(result / "f", "x\n")
    doAssert execCmd("git -C " & quoteShell(result) & " add f") == 0

  proc commitSpec(repo, root, group: string; prefix: seq[string] = @[]):
      CommandSpec =
    ## `git commit` in `repo` (after ``prefix``, e.g. a `timeout` root),
    ## placed in `group` of the test root, with no memory cap: an ordinary
    ## uncapped tree.
    result = commandSpec(prefix & @["git", "-C", repo,
      "-c", "commit.gpgsign=false", "-c", "user.name=t", "-c",
      "user.email=t@example.invalid", "commit", "-q", "-m", "x"])
    result.cgroup = targetFor(CgroupRoot(state: crsExplicit, path: root),
      group, sessionPriorityNormal, reclaimed = false)

  proc waitForFile(path: string; timeoutMs: int): bool =
    var waited = 0
    while waited < timeoutMs:
      if fileExists(path):
        return true
      sleep(50)
      waited += 50
    false

  proc leaveBusyChild(root, group: string; problem: var string;
                      leaf = ""): ProcessCompletion =
    ## A root that starts a process which uses 1 s of CPU, does not wait for
    ## it and exits 0 while it still runs. Not a `timeout` root: it signals
    ## its whole group, and who then reaps the hook, `git` or another
    ## process, is a race.
    ##
    ## `problem` says what went wrong with the set-up, else "", and the case
    ## checks it: a failed `check` in a proc would leave the case at [OK].
    let marker = getTempDir() / ("rq-treepeak-" & group & "-" &
      $getCurrentProcessId())
    removeFile(marker)
    var spec = commandSpec(["/bin/sh", "-c",
      "\"$0\" --burn-hold 1000 3000 \"$1\" >/dev/null 2>&1 & " &
      "i=0; while [ ! -e \"$1\" ] && [ $i -lt 400 ]; do sleep 0.05; " &
      "i=$((i+1)); done", getAppFilename(), marker])
    spec.cgroup = targetFor(CgroupRoot(state: crsExplicit, path: root),
      group, sessionPriorityNormal, reclaimed = false)
    var child = launchProcess(spec)
    let name = child.info.cgroupPath.extractFilename
    let placed =
      if leaf.len > 0: name == leaf
      else: name.startsWith(CapLeafPrefix)
    result = child.waitForCompletion(60_000)
    child.close()
    problem =
      if not placed: "the tree is in the leaf '" & name & "'"
      elif not fileExists(marker): "the child did not use its CPU"
      elif not result.exited or result.exitCode != 0:
        "the root ended with exit code " & $result.exitCode & ", signal " &
          $result.signal
      else: ""
    removeFile(marker)

  suite "a placed tree's peak on every end (Linux)":
    var reason = ""
    let testRoot = delegatedMemoryTestRoot(reason)

    test "a SIGTERMed root: the hook's memory is the tree's peak":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let marker = getTempDir() / ("rq-treepeak-held-" &
          $getCurrentProcessId())
        removeFile(marker)
        let repo = scratchRepo(30_000, marker)
        var child = launchProcess(commitSpec(repo, testRoot, "signalled"))
        let info = child.info
        check waitForFile(marker, 20_000)
        # The root is `git`; the hook (this binary) holds the memory.
        check posix.kill(Pid(child.pid), SIGTERM) == 0
        let done = child.waitForCompletion(30_000)
        echo "    leaf ", info.cgroupPath, "; peak ", done.memoryPeakBytes,
          " measured ", done.memoryCapMeasured, "; ru_maxrss ",
          done.totals.maxRssBytes
        child.close()
        check done.signaled
        # The recorded peak is only the root's part, and the finish says so.
        check done.figuresCoverPartOfTree()
        # The tree had a leaf of its own, not the group's shared one.
        check info.cgroupPath.len > 0
        check not info.cgroupPath.endsWith("/shared")
        # The leaf measured the whole tree, the unreaped hook included.
        check done.memoryCapMeasured
        check done.memoryPeakBytes >= HookSeen
        # ...in a field of its own: it counts page cache, so it is not
        # folded into the peak a later run of the command is sized by.
        check done.peakResidentMemoryBytes < HookMiB.uint64 * MiB
        removeDir(repo)
        removeFile(marker)

    test "a timeout root that exits after killing its child: the hook's memory is the tree's peak":
      # The 2026-12-21 observation (heavy-slot's root is `timeout`): the
      # root is not signalled; it kills `git` mid-hook, reaps it and exits
      # 124. `git` reaped nothing, so the root's rusage holds only `git`'s
      # few MB.
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let marker = getTempDir() / ("rq-treepeak-timeout-" &
          $getCurrentProcessId())
        removeFile(marker)
        let repo = scratchRepo(30_000, marker)
        # `followSymlinks = false`: where coreutils is one multicall binary
        # (nixpkgs links `timeout` to `coreutils`), the resolved target
        # would run as `coreutils 5 git ...`, which exits 1 at once.
        let timeoutExe = findExe("timeout", followSymlinks = false)
        check timeoutExe.len > 0
        var child = launchProcess(commitSpec(repo, testRoot, "timeout-root",
          @[timeoutExe, "5"]))
        let done = child.waitForCompletion(30_000)
        echo "    peak ", done.memoryPeakBytes, " measured ",
          done.memoryCapMeasured, "; completion peak ",
          done.peakResidentMemoryBytes, "; ru_maxrss ", done.totals.maxRssBytes,
          "; exit ", done.exitCode, " signal ", done.signal
        if not (done.exited and done.exitCode == 124):
          echo "    root ", timeoutExe, " stderr: ", done.stderr
        child.close()
        check fileExists(marker) # the hook did hold the memory
        check done.exited and done.exitCode == 124
        check done.memoryCapMeasured
        check done.memoryPeakBytes >= HookSeen
        # ...which the root's rusage alone does not see (the defect).
        check done.totals.maxRssBytes < HookMiB.uint64 * MiB
        removeDir(repo)
        removeFile(marker)

    test "a SIGTERMed root: the hook's CPU is the tree's CPU":
      # The finish's CPU covers the whole tree too: the hook uses 2 s and is
      # never reaped by the killed root.
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let marker = getTempDir() / ("rq-treepeak-burnt-" &
          $getCurrentProcessId())
        removeFile(marker)
        let repo = scratchRepo(30_000, marker, mode = "--burn-hold",
          first = "2000")
        var child = launchProcess(commitSpec(repo, testRoot, "burn"))
        let burnt = waitForFile(marker, BurnLimitMs)
        check burnt
        let used =
          if burnt: parseBiggestUInt(readFile(marker).splitWhitespace()[0])
          else: 0'u64
        check posix.kill(Pid(child.pid), SIGTERM) == 0
        let done = child.waitForCompletion(30_000)
        echo "    user ", done.totals.cpuUserMicros, " us, sys ",
          done.totals.cpuSysMicros, " us; the hook used ", used, " us"
        child.close()
        check done.signaled
        check done.totals.known
        check used >= 2_000_000'u64
        # Two clocks of the kernel, so not to the microsecond.
        check done.totals.cpuUserMicros + done.totals.cpuSysMicros >=
          used div 10 * 9
        removeDir(repo)
        removeFile(marker)

    test "a root that exits 0 and leaves a busy process behind: the figures cover part of the tree":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        var problem = ""
        let done = leaveBusyChild(testRoot, "left-busy", problem)
        check problem == ""
        check done.totals.cpuUserMicros >= 750_000'u64
        check done.leafCpuBeyondTotals
        check done.figuresCoverPartOfTree()

    test "the same in a shared leaf: that leaf's CPU is not the tree's, nothing is marked":
      # The tree is left in its group's shared leaf, which can hold other
      # trees: inside its caller's unit, at a stage without a leaf of its own.
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        withSharedLeaves(trees):
          putEnv(MemoryCapStageEnvVar, "controller")
          defer: delEnv(MemoryCapStageEnvVar)
          var problem = ""
          let done = leaveBusyChild(trees, "left-busy-shared", problem,
            leaf = SharedLeafName)
          check problem == ""
          check done.totals.cpuUserMicros < 750_000'u64
          check not done.leafCpuBeyondTotals
          check not done.figuresCoverPartOfTree()

    test "how much more CPU in the leaf counts":
      const Second = 1_000_000'u64
      # Up to 2 s of `rusage` the 100 ms rule, above it the 5% rule.
      check not cpuBeyondRusage(100_000, 0)
      check cpuBeyondRusage(100_001, 0)
      check not cpuBeyondRusage(Second + 100_000, Second)
      check cpuBeyondRusage(Second + 100_001, Second)
      check not cpuBeyondRusage(105 * Second, 100 * Second)
      check cpuBeyondRusage(105 * Second + 1, 100 * Second)
      # A leaf that counted less (the tree left it) says nothing.
      check not cpuBeyondRusage(0, 100 * Second)

    test "without an rusage nothing is raised and nothing is marked":
      # Falsifying mutation: raising or judging whatever `totals.known` says.
      const Second = 1_000_000'u64
      var done = ProcessCompletion(exited: true)
      done.raiseTotalsToLeaf(5 * Second, Second)
      check done.totals == FinishTotals()
      check not done.leafCpuBeyondTotals
      check not done.figuresCoverPartOfTree()
      # The same leaf beside a known `rusage` does both.
      done.totals.known = true
      done.raiseTotalsToLeaf(5 * Second, Second)
      check done.totals.cpuUserMicros == 5 * Second
      check done.totals.cpuSysMicros == Second
      check done.leafCpuBeyondTotals

    test "no leaf: a signalled root says its figures cover part of the tree":
      # Needs no delegated controller: the tree is not placed at all.
      let marker = getTempDir() / ("rq-treepeak-noleaf-" &
        $getCurrentProcessId())
      removeFile(marker)
      let repo = scratchRepo(3_000, marker)
      var spec = commitSpec(repo, "/nonexistent", "none")
      spec.cgroup = CgroupTarget()
      var child = launchProcess(spec)
      check waitForFile(marker, 20_000)
      check posix.kill(Pid(child.pid), SIGTERM) == 0
      let done = child.waitForCompletion(30_000)
      child.close()
      check done.signaled
      # The defect itself: the hook's memory is not in the figures...
      check max(done.peakResidentMemoryBytes, done.totals.maxRssBytes) <
        HookMiB.uint64 * MiB
      # ...and the completion says so.
      check done.figuresCoverPartOfTree()
      # A leafless root that ends by itself makes no such claim.
      var plain = launchProcess(commandSpec(@["true"]))
      let ended = plain.waitForCompletion(30_000)
      plain.close()
      check ended.exited
      check not ended.figuresCoverPartOfTree()
      removeDir(repo)
      removeFile(marker)

    test "control: the same hook run to its end":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let marker = getTempDir() / ("rq-treepeak-done-" &
          $getCurrentProcessId())
        removeFile(marker)
        let repo = scratchRepo(200, marker)
        var child = launchProcess(commitSpec(repo, testRoot, "completed"))
        let done = child.waitForCompletion(60_000)
        child.close()
        check done.exited and done.exitCode == 0
        check done.memoryCapMeasured
        check done.memoryPeakBytes >= HookSeen
        # wait4 sees a hook that was reaped: the old figure agrees here.
        check done.totals.maxRssBytes >= HookSeen
        # Every process was waited for: nothing says a part is missing.
        check not done.leafCpuBeyondTotals
        check not done.figuresCoverPartOfTree()
        removeDir(repo)
        removeFile(marker)

when not defined(linux):
  import ../../../tests/support/reasoned_skip
  platformUnavailable("t_tree_peak_on_a_signalled_end_linux", "Linux",
    "the tree's peak and CPU are read from its own cgroup v2 leaf")
