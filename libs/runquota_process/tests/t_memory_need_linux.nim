## What a tree needs (`memory-need`): the largest reading of what its cgroup
## leaf holds that the kernel cannot take back at once, and whether the
## readings cover the run.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * The figure (`parseMemoryNeed`): clean page cache and reclaimable slab
##   are not in it; swapped-out memory, pages still to be written and locked
##   ones are; it is never more than the leaf holds; a missing or malformed
##   field gives no figure. Mutations: adding `file`; leaving swap or the
##   pages to be written out; no bound; a missing field read as 0.
## * What `memory.stat` may not have counted yet (`memoryStatLag`) is added,
##   and a figure without that bound, or of 0, is no figure. Mutations: not
##   adding it; half of it; an older kernel taken for a bounded one; a figure
##   of 0 accepted.
## * The schedule and its cover (`NeedSampler`): early readings, then one a
##   second; a gap above 2 s before the first, between two, or before the end
##   makes the figure a lower bound, and a failed reading covers nothing.
##   Mutations: each of the three gaps not looked at; a failed reading
##   counted.
## * REAL TREES: a small short command has the need of what it holds, not 0;
##   the sum of a tree of eight processes is seen, not its largest
##   one; a run that ends before the first reading has a leaf peak and no
##   need, also when the launcher looks only long after its end; a launcher that did not look for 2.5 s says its figure is a lower
##   bound; with the switch off, or the memory cap mode off, there is nothing.
##   Mutations: a reading counted although the root had exited; not looking
##   at the switch; a wait that is not woken for a
##   reading (`nextWaitMillis`).
##
## NO MOCKS: real processes in real cgroups of a test-owned root. That page
## cache is left out is checked on `memory.stat` text only: some file systems
## (ZFS) do not charge their cache to the leaf, so a real file would prove
## nothing there.
import std/[os, strutils, unittest]
import runquota_core
import runquota_process
when defined(linux):
  import cgroup_test_root

const MiB = 1'u64 shl 20

func stat(fields: openArray[(string, int)]): string =
  for (name, value) in fields:
    result.add(name & " " & $value & "\n")

const Full = {"anon": 1000, "file": 500_000, "kernel": 300, "shmem": 20,
  "sock": 3, "file_dirty": 70, "file_writeback": 7, "unevictable": 400,
  "slab_reclaimable": 100,
  "slab_unreclaimable": 9, "pgfault": 12345}

suite "the need of a leaf, from its files' text":
  test "clean cache and reclaimable slab are left out, the rest is not":
    var need = 0'u64
    check parseMemoryNeed(stat(Full), "501700\n", "4000\n", 0, need)
    check need == 5700'u64
    check parseMemoryNeed(stat(Full), "501700", "", 0, need)
    check need == 1700'u64

  test "never more than the leaf holds, swapped-out memory included":
    # The 400 locked bytes are anonymous ones, counted twice.
    var need = 0'u64
    check parseMemoryNeed(stat(Full), "1500", "4000", 0, need)
    check need == 5500'u64

  test "what memory.stat has not counted yet is added":
    var need = 0'u64
    # A small command: nothing counted yet, and the leaf holds 508 KiB.
    const Nothing = {"anon": 0, "file": 0, "kernel": 0, "shmem": 0, "sock": 0,
      "file_dirty": 0, "file_writeback": 0, "unevictable": 0,
      "slab_reclaimable": 0}
    check parseMemoryNeed(stat(Nothing), "520192", "0", 16 * MiB, need)
    check need == 520192'u64
    # A large one: that much more, and not all it holds.
    check parseMemoryNeed(stat(Full), "501700", "4000", 600, need)
    check need == 6300'u64
    # A running tree that is said to hold nothing: no figure, never 0.
    need = 7'u64
    check not parseMemoryNeed(stat(Nothing), "0", "0", 16 * MiB, need)
    check need == 0'u64

  test "how much that is: 128 pages for each CPU, from Linux 6.8 on":
    var lag = 7'u64
    for (release, cpus, pageBytes, expected) in [
        ("6.18.55", "0-31\n", 4096'u64, 16 * MiB),
        ("6.8.0-45-generic", "0", 4096'u64, MiB div 2),
        ("7.2-rc1", "0,2-3,8-11\n", 65536'u64, 56 * MiB)]:
      checkpoint release & " " & cpus
      check memoryStatLag(release, cpus, pageBytes, lag)
      check lag == expected
    for (release, cpus) in [("6.7.12", "0-31"), ("5.15.0", "0-31"),
        ("", "0-31"), ("6", "0-31"), ("6.x", "0-31"), ("6.18.55", ""),
        ("6.18.55", "3-1"), ("6.18.55", "0-3-5"), ("6.18.55", "0,,2"),
        ("6.18.55", "all")]:
      checkpoint release & " '" & cpus & "'"
      check not memoryStatLag(release, cpus, 4096, lag)
      check lag == 0'u64

  test "a missing or malformed field gives no figure":
    var need = 7'u64
    for left in ["anon", "shmem", "sock", "kernel", "slab_reclaimable",
        "file_dirty", "file_writeback", "unevictable"]:
      var fields: seq[(string, int)]
      for field in Full:
        if field[0] != left: fields.add(field)
      checkpoint left
      check not parseMemoryNeed(stat(fields), "501700", "0", 0, need)
      check need == 0'u64
    check not parseMemoryNeed("", "501700", "0", 0, need)
    check not parseMemoryNeed(stat(Full), "", "0", 0, need)
    check not parseMemoryNeed(stat(Full), "501700", "max", 0, need)
    check not parseMemoryNeed(stat(Full) & "anon -5\n", "501700", "0", 0, need)

suite "the schedule of the readings and what they cover":
  test "0.1, 0.2, 0.4, 0.8 s, then a second after each reading":
    var sampler = initNeedSampler()
    var at: seq[int64]
    for i in 0 ..< 7:
      let now = sampler.nextDueMillis()
      check sampler.due(now) and not sampler.due(now - 1)
      at.add(now)
      sampler.observe(now, true, 1)
    check at == @[100'i64, 200, 400, 800, 1800, 2800, 3800]
    # A late reading does not make up for the ones it missed.
    var late = initNeedSampler()
    late.observe(500, true, 1)
    check late.nextDueMillis() == 800

  test "the largest reading counts":
    var sampler = initNeedSampler()
    for (at, bytes) in [(100'i64, 5'u64), (200'i64, 9'u64), (400'i64, 2'u64)]:
      sampler.observe(at, true, bytes)
    let need = sampler.finish(500)
    check need.known and need.coversRun
    check need.bytes == 9 and need.readings == 3

  test "no reading, no need":
    let need = initNeedSampler().finish(50)
    check not need.known and not need.coversRun
    var failed = initNeedSampler()
    failed.observe(100, false, 0)
    check not failed.finish(150).known

  test "a gap above 2 s anywhere makes it a lower bound":
    proc covers(at: openArray[int64]; ended: int64): bool =
      var sampler = initNeedSampler()
      for t in at: sampler.observe(t, true, 1)
      let need = sampler.finish(ended)
      check need.known
      need.coversRun
    check covers([2000'i64], 4000)
    check not covers([2001'i64], 2100) # before the first
    check not covers([100'i64, 2101, 2200], 2300) # between two
    check not covers([100'i64], 2101) # before the end
    # A reading that failed in between covers nothing.
    var sampler = initNeedSampler()
    sampler.observe(100, true, 1)
    sampler.observe(1500, false, 0)
    sampler.observe(2500, true, 1)
    check not sampler.finish(2600).coversRun

when defined(linux):
  if paramCount() == 3 and paramStr(1) == "--hold-mib":
    # Every page written, then held.
    var block0 = newString(parseInt(paramStr(2)) * int(MiB))
    for i in countup(0, block0.high, 4096): block0[i] = 'x'
    sleep(parseInt(paramStr(3)))
    quit(if block0[0] == 'x': 0 else: 1)

  suite "the need of a real tree":
    var reason = ""
    var root = delegatedMemoryTestRoot(reason)
    var lag = 0'u64
    var unbounded = ""
    if root.len > 0 and not hostMemoryStatLag(lag, unbounded):
      discard removeTestRoot(root)
      (root, reason) = ("", unbounded)

    template onRoot(body: untyped) =
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        body

    proc launch(argv: openArray[string]; switches: string;
                modeOff = false): LaunchedProcess =
      putEnv("RUNQUOTA_MEASUREMENT", switches)
      defer: delEnv("RUNQUOTA_MEASUREMENT")
      var spec = commandSpec(argv)
      spec.cgroup = targetFor(CgroupRoot(state: crsExplicit, path: root),
        "need", sessionPriorityNormal, reclaimed = false,
        # With the mode off a tree has a leaf of its own only for a CPU cap.
        capMilli = (if modeOff: 1000 else: 0),
        launcherPid = getCurrentProcessId(), capSequence = 1)
      spec.memoryUnmeasured = modeOff
      result = launchProcess(spec)
      check result.info.cgroupPath.extractFilename.startsWith(CapLeafPrefix)

    proc run(argv: openArray[string]; switches = "all=off,memory-need=on";
             modeOff = false; blindMillis = 0): ProcessCompletion =
      var child = launch(argv, switches, modeOff)
      if blindMillis > 0: sleep(blindMillis)
      result = child.waitForCompletion(60_000)
      child.close()
      checkpoint $result.memoryNeed
      check result.exited and result.exitCode == 0

    let self = getAppFilename()

    test "a small short command does not need nothing":
      onRoot:
        # Two processes that hold some hundred KiB between them for 0.5 s.
        # `memory.stat` alone says 0 in most such runs, so one run could be
        # right by luck.
        for i in 1 .. 10:
          let need = run(["/bin/sh", "-c", "sleep 0.5; :"]).memoryNeed
          checkpoint $i
          check need.known and need.coversRun
          check need.bytes >= 64'u64 * 1024
          check need.bytes < 32 * MiB

    test "eight processes of 16 MiB need 128 MiB together":
      onRoot:
        let need = run(["/bin/sh", "-c",
          "for i in 1 2 3 4 5 6 7 8; do \"$0\" --hold-mib 16 1500 & done; " &
          "wait", self]).memoryNeed
        check need.known and need.coversRun
        check need.readings >= 1
        check need.bytes >= 128 * MiB
        check need.bytes < 512 * MiB
        check need.leafPeakKnown == fileExists(
          "/sys/fs/cgroup/user.slice/memory.peak")
        if need.leafPeakKnown:
          # The kernel counts in batches per CPU, so allow a little. The
          # peak has no swapped-out memory in it.
          check need.leafPeakBytes + need.leafSwapPeakBytes + 16 * MiB >=
            need.bytes
        check need.leafSwapPeakKnown == fileExists(
          "/sys/fs/cgroup/user.slice/memory.swap.peak")

    test "a run that ends before the first reading has a peak and no need":
      onRoot:
        # The second launcher looks when a reading is long due and the tree
        # is gone: what is left in the leaf is not its need.
        for blindMillis in [0, 1000]:
          checkpoint $blindMillis
          let need = run(["/bin/sh", "-c", ":"],
            blindMillis = blindMillis).memoryNeed
          check not need.known and not need.coversRun
          check need.bytes == 0 and need.readings == 0
          check need.leafPeakKnown == fileExists(
            "/sys/fs/cgroup/user.slice/memory.peak")

    test "a launcher that did not look for 2.5 s has a lower bound":
      onRoot:
        let need = run([self, "--hold-mib", "32", "3200"],
          blindMillis = 2500).memoryNeed
        check need.known and not need.coversRun
        check need.bytes >= 32 * MiB

    test "the switch off, or the memory cap mode off: nothing":
      onRoot:
        check run([self, "--hold-mib", "32", "300"], "all=off").memoryNeed ==
          MemoryNeed()
        # A measured neighbour gives the group's leaves their memory files;
        # without one there would be nothing to read in either case.
        var neighbour = launch([self, "--hold-mib", "1", "2000"], "all=off")
        var off = launch([self, "--hold-mib", "32", "300"],
          "all=off,memory-need=on", modeOff = true)
        check fileExists(off.info.cgroupPath / "memory.stat")
        let done = off.waitForCompletion(60_000)
        off.close()
        check done.exited and done.exitCode == 0
        check done.memoryNeed == MemoryNeed()
        discard neighbour.waitForCompletion(60_000)
        neighbour.close()

    test "the test root is left empty":
      onRoot:
        check removeTestRoot(root) == ""

when not defined(linux):
  import ../../../tests/support/reasoned_skip
  platformUnavailable("t_memory_need_linux", "Linux",
    "the need is read from a cgroup v2 leaf")
