## A tree whose leaf has no readable memory counters still has its CPU counted
## by the leaf's `cpu.stat`, and is still marked as partly counted.
##
## The root starts a busy process, does not wait for it and exits 0. The root's
## `rusage` lacks that process; the leaf has it.
##
## Falsifying mutation: reading the leaf's CPU only after its memory counters
## were read (the totals then hold the root's few milliseconds, no mark).
##
## THE ONE STAND-IN, and why: placement enables the memory controller wherever
## it can, so this binary is compiled (`t_tree_cpu_without_memory_counters.nims`)
## with the launcher looking for `memory.events.local` under a name that does
## not exist. Everything else is the real launcher, real processes and real
## cgroups of a test-owned root.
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

  suite "a leaf without memory counters":
    var reason = ""
    let root = delegatedMemoryTestRoot(reason)

    test "a busy process nobody waited for is in the CPU, and the finish says part is missing":
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let marker = getTempDir() / ("rq-treecpu-" & $getCurrentProcessId())
        removeFile(marker)
        var spec = commandSpec(["/bin/sh", "-c",
          "\"$0\" --burn \"$1\" >/dev/null 2>&1 & " &
          "i=0; while [ ! -e \"$1\" ] && [ $i -lt 400 ]; do " &
          "sleep 0.05; i=$((i+1)); done", getAppFilename(), marker])
        spec.cgroup = targetFor(CgroupRoot(state: crsExplicit, path: root),
          "no-counters", sessionPriorityNormal, reclaimed = false)
        var child = launchProcess(spec)
        check child.info.cgroupPath.extractFilename.startsWith(CapLeafPrefix)
        let done = child.waitForCompletion(60_000)
        child.close()
        checkpoint "user " & $done.totals.cpuUserMicros & " us, sys " &
          $done.totals.cpuSysMicros & " us; " & done.memoryCapProblem
        check fileExists(marker)
        check done.exited and done.exitCode == 0
        check not done.memoryCapMeasured
        check done.totals.cpuUserMicros + done.totals.cpuSysMicros >=
          uint64(BurnMillis) * 750'u64
        check done.leafCpuBeyondTotals
        check done.figuresCoverPartOfTree()
        removeFile(marker)
        check removeTestRoot(root) == ""

when not defined(linux):
  import ../../../tests/support/reasoned_skip
  platformUnavailable(
    "t_tree_cpu_without_memory_counters", "Linux",
    "cpu.stat is a Linux cgroup v2 file")
