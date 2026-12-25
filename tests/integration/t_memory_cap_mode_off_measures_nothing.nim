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
## the mode (the off rows then have a leaf of their own); `applyMemoryCap` not
## passing `modeOff` on (the same); `modeOff` set whenever no cap applies (the
## "granted none" row is then unmeasured); `modeOff` left out for the host
## file's mode (the host-file rows are then measured).
##
## No mocks: the real launcher, real commands and real cgroups of a test-owned
## root (`delegatedMemoryTestRoot`). Linux only: elsewhere a tree has no cgroup.

when defined(linux):
  import std/[os, strutils, unittest]

  import cgroup_test_root
  import runquota_core
  import runquota_core/memory_cap
  import runquota_exec/memory_cap_launch
  import runquota_process
  import runquota_protocol/types as protocolTypes

  const Report = "cg=$(sed -n 's/^0:://p' /proc/self/cgroup); " &
    "[ -e \"/sys/fs/cgroup$cg/memory.max\" ] && m=1 || m=0; echo \"$cg $m\""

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

  proc launched(row: Row; root: string; capMilli = 0'u64):
      tuple[info: LaunchResult; done: ProcessCompletion] =
    var spec = commandSpec(["/bin/sh", "-c", Report])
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
          check info.cgroupPath.extractFilename == SharedLeafName
          check info.witnessPath == ""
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
else:
  import std/unittest

  suite "what is measured when no memory cap is enforced (Linux)":
    test "nothing with the mode off, the whole tree with the mode on":
      echo "SKIPPED: a tree has a cgroup on Linux only"
      skip()
