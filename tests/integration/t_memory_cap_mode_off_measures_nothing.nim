## With the memory-cap mode off, nothing about a placed tree's memory is
## measured; with the mode on, a placed tree is measured even when no cap is
## enforced on it.
##
## THE TWO MUST NOT BE CONFUSED. "No cap" has several causes. The mode can be
## off, by `RUNQUOTA_MEMORY_CAP=none` for one run or by the host file's
## `memoryCap = "off"`: then the mechanism is ruled out, and the overhead gate
## compares against exactly that. Or the mode is on and there is nothing to
## enforce (advisory, a cap lifted for the run, a daemon that granted none, a
## learned cap without a kill figure): then the tree still gets a leaf of its
## own, so that a run whose root dies first records its whole tree.
##
## Each row is resolved by the launching client's own rule (`resolveMemoryCap`,
## `applyMemoryCap`) and launched for real in a cgroup root of its own. The
## launch reports its leaf, the command reports the cgroup it ran in and
## whether that cgroup has memory files, and the completion says whether the
## tree was measured.
##
## Falsifying mutations: `launchProcess` measuring every placed tree whatever
## the mode (the off rows then have memory files); `applyMemoryCap` not
## passing `modeOff` on (the same); `modeOff` set whenever no cap applies (the
## "granted none" row is then unmeasured); `modeOff` left out for the host
## file's mode (the host-file rows are then measured); reading the CPU of
## every leaf of a tree's own (the finish with a CPU cap is then marked).
##
## No mocks: the real launcher, real commands and real cgroups of a test-owned
## root (`delegatedMemoryTestRoot`). Linux only: elsewhere a tree has no cgroup.

when defined(linux):
  import std/[os, strutils, times, unittest]

  import cgroup_test_root
  import runquota_core
  import runquota_core/memory_cap
  import runquota_exec/memory_cap_launch
  import runquota_process
  import runquota_protocol/types as protocolTypes

  const Report = "cg=$(sed -n 's/^0:://p' /proc/self/cgroup); " &
    "[ -e \"/sys/fs/cgroup$cg/memory.max\" ] && m=1 || m=0; echo \"$cg $m\""

  const BurnSeconds = 0.5

  if paramCount() == 2 and paramStr(1) == "--burn":
    # Its own CPU time, not the clock's, so a busy host changes nothing.
    while cpuTime() < BurnSeconds: discard
    writeFile(paramStr(2), "burnt")
    # Still running, so nobody can have waited for it when the root ends.
    sleep(3_000)
    quit(0)

  type Row = object
    name: string
    grant: GrantMemoryCap
    hostMode: MemoryCapMode
    value: string
    measured: bool

  let
    budget = GrantMemoryCap(known: true, capBytes: 8'u64 shl 30,
      basis: mcbBudget)
    learned = GrantMemoryCap(known: true, capBytes: 8'u64 shl 30,
      basis: mcbLearned)
    none = GrantMemoryCap(known: false)
    rows = [
      Row(name: "none for the run, the host file says kill", grant: budget,
        hostMode: mcmKill, value: "none", measured: false),
      Row(name: "none for the run, the host file says advisory",
        grant: budget, hostMode: mcmAdvisory, value: "none", measured: false),
      Row(name: "the host file says off", grant: budget, hostMode: mcmOff,
        value: "", measured: false),
      Row(name: "the host file says off, and the run lifts the cap",
        grant: budget, hostMode: mcmOff, value: "off", measured: false),
      Row(name: "a cap in kill mode", grant: budget, hostMode: mcmKill,
        value: "", measured: true),
      Row(name: "advisory: nothing is enforced", grant: budget,
        hostMode: mcmAdvisory, value: "", measured: true),
      Row(name: "a learned cap without a kill figure is not enforced",
        grant: learned, hostMode: mcmKill, value: "", measured: true),
      Row(name: "the cap is lifted for the run", grant: budget,
        hostMode: mcmKill, value: "off", measured: true),
      Row(name: "the daemon granted no cap", grant: none, hostMode: mcmKill,
        value: "", measured: true),
      Row(name: "the host file says off, the run names a size", grant: budget,
        hostMode: mcmOff, value: "4G", measured: true)]

  proc launched(row: Row; root: string; capMilli = 0'u64;
                command = @["/bin/sh", "-c", Report]):
      tuple[info: LaunchResult; done: ProcessCompletion] =
    var spec = commandSpec(command)
    spec.cgroup = targetFor(CgroupRoot(state: crsExplicit, path: root),
      "mode", sessionPriorityNormal, reclaimed = false, capMilli = capMilli,
      launcherPid = getCurrentProcessId(), capSequence = 1)
    let resolution = resolveMemoryCap(row.grant, row.hostMode, row.value,
      nested = false)
    doAssert resolution.error.len == 0, resolution.error
    spec.applyMemoryCap(resolution)
    var child = launchProcess(spec)
    result.info = child.info
    result.done = child.waitForCompletion(30_000)
    child.close()

  suite "what is measured when no memory cap is enforced (Linux)":
    test "nothing with the mode off, the whole tree with the mode on":
      for row in rows:
        checkpoint row.name
        var reason = ""
        # A root of its own: the memory controller a measured launch turns on
        # stays on in the root and the group directory.
        let root = delegatedMemoryTestRoot(reason)
        if root.len == 0:
          echo "SKIPPED: " & reason
          skip()
          break
        let (info, done) = row.launched(root)
        check done.exited and done.exitCode == 0
        let said = done.stdout.splitWhitespace()
        check said.len == 2
        check info.cgroupPath.parentDir.parentDir == root
        checkpoint "leaf " & info.cgroupPath.extractFilename & ", command: " &
          done.stdout.strip()
        if said.len == 2:
          check CgroupMountPoint & said[0] == info.cgroupPath
          check said[1] == (if row.measured: "1" else: "0")
        check done.memoryCapMeasured == row.measured
        if row.measured:
          check info.cgroupPath.isTreeLeafOf(info.cgroupPath.parentDir)
          check info.witnessPath == info.cgroupPath
          check done.memoryPeakBytes > 0'u64
        else:
          # Unmeasured, and still in a leaf of its own when its root lies
          # outside this process's unit: so that a stop can end it alone.
          check info.cgroupPath.isUnmeasuredLeafOf(info.cgroupPath.parentDir,
            root)
          check info.witnessPath ==
            (if sharesLeaves(root): "" else: info.cgroupPath)
          check done.memoryPeakBytes == 0'u64
          check done.memoryPeakSource == mpsNone
        # Its CPU and its largest process's peak are known either way: the
        # kernel gives both when the command is reaped, without a sample.
        check done.totals.known
        check done.totals.maxRssBytes > 0'u64
        check removeTestRoot(root) == ""

    test "a CPU cap keeps its own leaf with the mode off, unmeasured":
      var reason = ""
      let root = delegatedMemoryTestRoot(reason)
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let (info, done) = rows[0].launched(root, capMilli = 1000)
        check done.exited and done.exitCode == 0
        check info.cgroupPath.isTreeLeafOf(info.cgroupPath.parentDir)
        # The lost-lease witness needs a leaf of the tree's own, not a cap.
        check info.witnessPath == info.cgroupPath
        check done.stdout.strip().endsWith(" 0")
        check not done.memoryCapMeasured
        check removeTestRoot(root) == ""

    for (row, marked) in [(rows[0], false), (rows[5], true)]:
      test "a CPU cap, " & row.name & ": a finish that lacks CPU is " &
          (if marked: "marked" else: "not judged"):
        var reason = ""
        let root = delegatedMemoryTestRoot(reason)
        if root.len == 0:
          echo "SKIPPED: " & reason
          skip()
        else:
          # The root starts a busy process, does not wait for it and exits 0.
          let marker = getTempDir() / ("rq-modeoff-" & $getCurrentProcessId())
          removeFile(marker)
          let (info, done) = row.launched(root, capMilli = 1000,
            command = @["/bin/sh", "-c",
              "\"$0\" --burn \"$1\" >/dev/null 2>&1 & " &
              "i=0; while [ ! -e \"$1\" ] && [ $i -lt 400 ]; do " &
              "sleep 0.05; i=$((i+1)); done", getAppFilename(), marker])
          checkpoint "user " & $done.totals.cpuUserMicros & " us, sys " &
            $done.totals.cpuSysMicros & " us; " & done.leafCpuProblem
          check fileExists(marker)
          check done.exited and done.exitCode == 0
          check info.cgroupPath.isTreeLeafOf(info.cgroupPath.parentDir)
          check done.leafCpuBeyondTotals == marked
          check done.figuresCoverPartOfTree() == marked
          check done.leafCpuProblem == ""
          removeFile(marker)
          check removeTestRoot(root) == ""
else:
  import std/unittest

  suite "what is measured when no memory cap is enforced (Linux)":
    test "nothing with the mode off, the whole tree with the mode on":
      echo "SKIPPED: a tree has a cgroup on Linux only"
      skip()
