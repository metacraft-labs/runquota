## A tree whose leaf's `cpu.stat` cannot be read: the finish keeps the root's
## own CPU, says why the leaf's is missing, and does not mark the figures as
## partly counted, for nothing shows that a part is missing.
##
## The root starts a busy process, does not wait for it and exits 0, so with a
## readable leaf this finish would be marked
## (`t_tree_cpu_without_memory_counters`).
##
## Falsifying mutations: dropping the problem; marking the finish because of
## it; reading the leaf also with the memory cap mode off.
##
## THE ONE STAND-IN, and why: every cgroup v2 leaf has a readable `cpu.stat`,
## so this binary is compiled (`t_tree_cpu_unreadable.nims`) with the launcher
## looking for it under a name that does not exist. Everything else is the real
## launcher, real processes and real cgroups of a test-owned root.
import std/[os, strutils, times, unittest]
import runquota_core
import runquota_process
when defined(linux):
  import cgroup_test_root

when defined(linux):
  const BurnMillis = 1000

  if paramCount() == 2 and paramStr(1) == "--burn":
    # Its own CPU time, not the clock's, so a busy host changes nothing.
    while cpuTime() < BurnMillis / 1000: discard
    writeFile(paramStr(2), "burnt")
    # Still running, so nobody can have waited for it when the root ends.
    sleep(3_000)
    quit(0)

  suite "a leaf whose CPU cannot be read":
    var reason = ""
    let root = delegatedMemoryTestRoot(reason)

    test "the reason is kept, the totals stay the root's, nothing is marked":
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let marker = getTempDir() / ("rq-cpuunread-" & $getCurrentProcessId())
        removeFile(marker)
        var spec = commandSpec(["/bin/sh", "-c",
          "\"$0\" --burn \"$1\" >/dev/null 2>&1 & " &
          "i=0; while [ ! -e \"$1\" ] && [ $i -lt 400 ]; do " &
          "sleep 0.05; i=$((i+1)); done", getAppFilename(), marker])
        spec.cgroup = targetFor(CgroupRoot(state: crsExplicit, path: root),
          "no-cpu-stat", sessionPriorityNormal, reclaimed = false)
        var child = launchProcess(spec)
        check child.info.cgroupPath.extractFilename.startsWith(CapLeafPrefix)
        let done = child.waitForCompletion(60_000)
        child.close()
        checkpoint "user " & $done.totals.cpuUserMicros & " us, sys " &
          $done.totals.cpuSysMicros & " us; " & done.leafCpuProblem
        check fileExists(marker)
        check done.exited and done.exitCode == 0
        check done.memoryCapMeasured # only the CPU could not be read
        check "cpu.stat" in done.leafCpuProblem
        check done.leafCpuProblem in done.leafCpuNote()
        check done.totals.known
        check done.totals.cpuUserMicros + done.totals.cpuSysMicros <
          uint64(BurnMillis) * 750'u64
        check not done.leafCpuBeyondTotals
        check not done.figuresCoverPartOfTree()
        check ProcessCompletion().leafCpuNote() == ""
        removeFile(marker)

    test "with the memory cap mode off nothing is measured, so nothing is said":
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let marker = getTempDir() / ("rq-cpuunread-" & $getCurrentProcessId())
        removeFile(marker)
        var spec = commandSpec(["/bin/sh", "-c",
          "\"$0\" --burn \"$1\" >/dev/null 2>&1 & " &
          "i=0; while [ ! -e \"$1\" ] && [ $i -lt 400 ]; do " &
          "sleep 0.05; i=$((i+1)); done", getAppFilename(), marker])
        spec.cgroup = targetFor(CgroupRoot(state: crsExplicit, path: root),
          "mode-off", sessionPriorityNormal, reclaimed = false,
          capMilli = 1000, launcherPid = getCurrentProcessId(),
          capSequence = 1) # a leaf of its own, for the CPU cap alone
        spec.memoryUnmeasured = true
        var child = launchProcess(spec)
        check child.info.cgroupPath.extractFilename.startsWith(CapLeafPrefix)
        let done = child.waitForCompletion(60_000)
        child.close()
        checkpoint "user " & $done.totals.cpuUserMicros & " us, sys " &
          $done.totals.cpuSysMicros & " us; " & done.leafCpuProblem
        check fileExists(marker)
        check done.exited and done.exitCode == 0
        check not done.memoryCapMeasured
        check done.leafCpuProblem == ""
        check done.totals.known
        check done.totals.cpuUserMicros + done.totals.cpuSysMicros <
          uint64(BurnMillis) * 750'u64
        check not done.leafCpuBeyondTotals
        check not done.figuresCoverPartOfTree()
        removeFile(marker)
        check removeTestRoot(root) == ""

when not defined(linux):
  import ../../../tests/support/reasoned_skip
  platformUnavailable(
    "t_tree_cpu_unreadable", "Linux",
    "cpu.stat is a Linux cgroup v2 file")
