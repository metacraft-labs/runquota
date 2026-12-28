## The untouched memory of held leases (`runquota_daemon/untouched_memory`)
## and its place in the memory-fit judgement (`judgeMemoryFit`,
## `judgeLightFit`), each against the real code:
##
## * which cgroups are RunQuota placement leaves;
## * a tree's `VmRSS`, through `task/<tid>/children` and, on a kernel
##   without those files, through every process's `PPid`;
## * reservations less use, per lease and per shared leaf, with the work a
##   tree does outside its leaf;
## * the judgement: untouched memory comes off what fits, not off the
##   level.
##
## THE ONE STAND-IN: the Linux reader reads a scratch directory laid out as
## `/proc` and another laid out as the cgroup v2 filesystem, instead of
## this host's. Justified because the cases need exact per-process figures
## and leaf contents that no test can make real processes and cgroups show.
## The files are in the kernel's own formats (proc_pid_status(5), proc(5)
## `children`, cgroups(7), cgroup-v2 `memory.current`), and the reader is
## the shipped one: only the roots are replaced. The end-to-end behaviour,
## through a real `runquotad`, is
## `tests/integration/t_host_memory_fit_admission.nim`.
##
## Each case names the change that makes it fail.

import std/[os, strutils, unittest]

import runquota_core
import runquota_daemon/memory_fit

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  MiB = 1024'u64 * 1024'u64
  KiB = 1024'u64

proc sample(total, available: uint64): HostAvailableMemorySample =
  HostAvailableMemorySample(ok: true, source: "linux-proc-meminfo",
    totalBytes: total, availableBytes: available,
    baseAvailableBytes: available)

suite "placement leaves":
  test "shared and cap- leaves directly below a group or reclaimed":
    # Fails when the launcher's own cgroup, or any other, is taken for a
    # leaf (its memory.current would hold work outside the lease).
    check isPlacementLeaf("/user.slice/u@1000.service/runquota.slice/group-a/shared")
    check isPlacementLeaf("/runquota.slice/group-a/cap-123-1")
    check isPlacementLeaf("/runquota.slice/reclaimed/shared")
    check isPlacementLeaf("/runquota.slice/reclaimed/cap-9-2")
    check not isPlacementLeaf("/user.slice/u@1000.service/app.slice/run-x.scope")
    check not isPlacementLeaf("/runquota.slice/group-a")
    check not isPlacementLeaf("/runquota.slice/other/shared")
    check not isPlacementLeaf("/runquota.slice/group-/shared")
    check not isPlacementLeaf("/runquota.slice/group-a/cap-")
    check not isPlacementLeaf("/shared")
    check not isPlacementLeaf("")

when defined(linux):
  proc scratch(name: string): string =
    result = getTempDir() / ("rq-untouched-" & $getCurrentProcessId() & "-" &
      name)
    removeDir(result)
    createDir(result)

  proc writeProcess(procRoot: string; pid: int; rss: uint64; parent = 1;
                    children: seq[int] = @[]; withChildrenFile = true;
                    cgroup = "/user.slice/session-1.scope") =
    let dir = procRoot / $pid
    createDir(dir / "task" / $pid)
    writeFile(dir / "status", "Name:\tx\nPPid:\t" & $parent & "\nVmRSS:\t" &
      $(rss div KiB) & " kB\n")
    if withChildrenFile:
      var line = ""
      for child in children: line.add($child & " ")
      writeFile(dir / "task" / $pid / "children", line)
    writeFile(dir / "cgroup", "0::" & cgroup & "\n")

  suite "a tree's resident memory on Linux":
    test "the child and its descendants, through children files":
      # Fails when descendants are not walked, or a process outside the
      # tree is counted.
      let root = scratch("children")
      writeProcess(root, 100, 1'u64 * GiB, children = @[101, 102])
      writeProcess(root, 101, 512'u64 * MiB, parent = 100, children = @[103])
      writeProcess(root, 102, 256'u64 * MiB, parent = 100)
      writeProcess(root, 103, 256'u64 * MiB, parent = 101)
      writeProcess(root, 200, 8'u64 * GiB)
      check linuxTreeRss(root, 100) == 2'u64 * GiB
      check linuxTreeRss(root, 101) == 768'u64 * MiB
      removeDir(root)

    test "without children files, from every process's PPid":
      # Fails when a kernel without CONFIG_PROC_CHILDREN yields the root
      # alone.
      let root = scratch("ppid")
      writeProcess(root, 100, 1'u64 * GiB, withChildrenFile = false)
      writeProcess(root, 101, 512'u64 * MiB, parent = 100,
        withChildrenFile = false)
      writeProcess(root, 102, 512'u64 * MiB, parent = 101,
        withChildrenFile = false)
      writeProcess(root, 200, 8'u64 * GiB, withChildrenFile = false)
      check linuxTreeRss(root, 100) == 2'u64 * GiB
      removeDir(root)

    test "a process that has exited has used nothing; a cycle ends":
      # Fails when a missing root raises, or a malformed children file
      # naming an ancestor loops.
      let root = scratch("gone")
      check linuxTreeRss(root, 4242) == 0'u64
      check linuxTreeRss(root, 0) == 0'u64
      writeProcess(root, 100, 1'u64 * GiB, children = @[101])
      writeProcess(root, 101, 1'u64 * GiB, children = @[100])
      check linuxTreeRss(root, 100) == 2'u64 * GiB
      removeDir(root)

  suite "untouched memory of held leases":
    test "reserved less the tree's use, never below zero":
      # Fails when use above the reservation makes a negative (wrapped)
      # figure, or a lease not yet running is not counted whole.
      let root = scratch("leases")
      let fs = scratch("leases-fs")
      writeProcess(root, 100, 1'u64 * GiB)
      writeProcess(root, 200, 20'u64 * GiB)
      let held = [
        HeldLeaseMemory(leaseId: 1, reservedBytes: 12'u64 * GiB, childPid: 100),
        HeldLeaseMemory(leaseId: 2, reservedBytes: 12'u64 * GiB, childPid: 200),
        HeldLeaseMemory(leaseId: 3, reservedBytes: 4'u64 * GiB, childPid: 0)]
      let untouched = untouchedMemory(held, root, fs)
      check untouched.bytes == 15'u64 * GiB
      check untouched.leases == 2
      removeDir(root)
      removeDir(fs)

    test "a shared leaf's leases together; a cap leaf alone":
      # Fails when each lease of a shared leaf is charged the whole leaf
      # (nothing deducted), or a leaf's figure is ignored for VmRSS.
      let root = scratch("leaf")
      let fs = scratch("leaf-fs")
      let shared = "/runquota.slice/group-a/shared"
      let cap = "/runquota.slice/group-a/cap-7-1"
      writeProcess(root, 100, 12'u64 * GiB, cgroup = shared)
      writeProcess(root, 101, 12'u64 * GiB, cgroup = shared)
      writeProcess(root, 102, 12'u64 * GiB, cgroup = cap)
      for (path, current) in [(shared, 10'u64 * GiB), (cap, 1'u64 * GiB)]:
        createDir(fs / path)
        writeFile(fs / path / "memory.current", $current & "\n")
      let held = [
        HeldLeaseMemory(leaseId: 1, reservedBytes: 8'u64 * GiB, childPid: 100),
        HeldLeaseMemory(leaseId: 2, reservedBytes: 8'u64 * GiB, childPid: 101),
        HeldLeaseMemory(leaseId: 3, reservedBytes: 4'u64 * GiB, childPid: 102)]
      let untouched = untouchedMemory(held, root, fs)
      check untouched.bytes == 6'u64 * GiB + 3'u64 * GiB
      check untouched.leases == 3
      removeDir(root)
      removeDir(fs)

    test "work of the tree outside its leaf is added to the leaf's figure":
      # Fails when only the leaf is read (work in a `systemd-run --scope`
      # counts as unused), when the larger of leaf and tree is taken, when
      # processes inside the leaf are added as well, or a cgroup whose name
      # only begins like the leaf's is taken to be inside it.
      let root = scratch("left")
      let fs = scratch("left-fs")
      let cap = "/runquota.slice/group-a/cap-7-1"
      let shared = "/runquota.slice/group-a/shared"
      let scope = "/user.slice/u@1000.service/app.slice/run-x.scope"
      for (path, current) in [(cap, 1'u64 * GiB), (shared, 2'u64 * GiB)]:
        createDir(fs / path)
        writeFile(fs / path / "memory.current", $current & "\n")
      # Beside the leaf's 1 GiB: 3 in the scope, 2 in a neighbour. 100, 101
      # and 104 are in the leaf, whose figure has them.
      writeProcess(root, 100, 1'u64 * GiB, cgroup = cap,
        children = @[101, 102, 103, 104])
      writeProcess(root, 101, 1'u64 * GiB, parent = 100, cgroup = cap)
      writeProcess(root, 102, 3'u64 * GiB, parent = 100, cgroup = scope)
      writeProcess(root, 103, 2'u64 * GiB, parent = 100, cgroup = cap & "1")
      writeProcess(root, 104, 1'u64 * GiB, parent = 100, cgroup = cap & "/x")
      check linuxTreeRss(root, 100, outside = cap) == 5'u64 * GiB
      let own = HeldLeaseMemory(leaseId: 1, reservedBytes: 12'u64 * GiB,
        childPid: 100)
      check untouchedMemory([own], root, fs) ==
        UntouchedMemory(bytes: 6'u64 * GiB, leases: 1)
      # In a shared leaf: the work of every lease in it.
      writeProcess(root, 200, 0, cgroup = shared, children = @[201])
      writeProcess(root, 201, 3'u64 * GiB, parent = 200, cgroup = scope)
      writeProcess(root, 300, 0, cgroup = shared, children = @[301])
      writeProcess(root, 301, 4'u64 * GiB, parent = 300, cgroup = scope)
      var held = [
        HeldLeaseMemory(leaseId: 2, reservedBytes: 8'u64 * GiB, childPid: 200),
        HeldLeaseMemory(leaseId: 3, reservedBytes: 8'u64 * GiB, childPid: 300)]
      check untouchedMemory(held, root, fs) ==
        UntouchedMemory(bytes: 7'u64 * GiB, leases: 2)
      # More than was reserved: nothing is left, and nothing wraps.
      writeProcess(root, 102, 30'u64 * GiB, parent = 100, cgroup = scope)
      check untouchedMemory([own], root, fs) == UntouchedMemory()
      removeDir(root)
      removeDir(fs)

    test "an old lease has no untouched part; a young one beside it has":
      # Fails when age is ignored, alone or in a shared leaf.
      let root = scratch("old")
      let fs = scratch("old-fs")
      writeProcess(root, 100, 1'u64 * GiB)
      writeProcess(root, 200, 1'u64 * GiB)
      let old = HeldLeaseMemory(leaseId: 1, reservedBytes: 12'u64 * GiB,
        childPid: 100, old: true)
      let young = HeldLeaseMemory(leaseId: 2, reservedBytes: 4'u64 * GiB,
        childPid: 200)
      check untouchedMemory([old], root, fs) == UntouchedMemory()
      check untouchedMemory([old, young], root, fs) ==
        UntouchedMemory(bytes: 3'u64 * GiB, leases: 1)
      # Granted long ago and never reported running.
      check untouchedMemory([HeldLeaseMemory(leaseId: 3,
        reservedBytes: 4'u64 * GiB, old: true)], root, fs) == UntouchedMemory()
      # Together in a shared leaf: 16 GiB reserved and 2 used, but no more
      # than the 3 the young lease's own tree has not used count.
      let leaf = "/runquota.slice/group-a/shared"
      writeProcess(root, 100, 1'u64 * GiB, cgroup = leaf)
      writeProcess(root, 200, 1'u64 * GiB, cgroup = leaf)
      createDir(fs / leaf)
      writeFile(fs / leaf / "memory.current", $(2'u64 * GiB) & "\n")
      check untouchedMemory([old, young], root, fs) ==
        UntouchedMemory(bytes: 3'u64 * GiB, leases: 1)
      # The young lease has used all it reserved: nothing counts, however
      # little the old one uses.
      writeProcess(root, 200, 4'u64 * GiB, cgroup = leaf)
      check untouchedMemory([old, young], root, fs) == UntouchedMemory()
      writeProcess(root, 200, 1'u64 * GiB, cgroup = leaf)
      # The leaf is nearly full: what is left of it is all that counts.
      writeFile(fs / leaf / "memory.current", $(15'u64 * GiB) & "\n")
      check untouchedMemory([old, young], root, fs) ==
        UntouchedMemory(bytes: 1'u64 * GiB, leases: 1)
      removeDir(root)
      removeDir(fs)

    test "what a lease gives back: young its reservation, old its use":
      # Fails when an old lease is taken to give back all it reserved.
      let root = scratch("back")
      writeProcess(root, 100, 1'u64 * GiB, children = @[101])
      writeProcess(root, 101, 2'u64 * GiB, parent = 100)
      proc lease(old: bool; pid = 100'u64; reserved = 16'u64 *
          GiB): HeldLeaseMemory =
        HeldLeaseMemory(leaseId: 1, reservedBytes: reserved, childPid: pid,
          old: old)
      check lease(false).givesBack(root) == 16'u64 * GiB
      check lease(true).givesBack(root) == 3'u64 * GiB
      check lease(true, reserved = 2'u64 * GiB).givesBack(root) == 2'u64 * GiB
      check lease(true, pid = 0).givesBack(root) == 0'u64
      removeDir(root)

    test "a leaf without memory.current falls back to the tree":
      # Fails when an unreadable leaf counts as zero use (its lease would
      # be deducted whole although its tree is resident).
      let root = scratch("noleaf")
      let fs = scratch("noleaf-fs")
      writeProcess(root, 100, 3'u64 * GiB,
        cgroup = "/runquota.slice/group-a/shared")
      let untouched = untouchedMemory([HeldLeaseMemory(leaseId: 1,
        reservedBytes: 4'u64 * GiB, childPid: 100)], root, fs)
      check untouched.bytes == 1'u64 * GiB
      removeDir(root)
      removeDir(fs)

suite "the judgement":
  test "untouched memory comes off what fits, not off the level":
    # 20 GiB available of 64 (69% in use, level low). 11 GiB untouched:
    # 9 GiB left, so 12 + 2 floor does not fit; the level stays low.
    # Fails when the deduction is ignored, or when it raises the level.
    let untouched = UntouchedMemory(bytes: 11'u64 * GiB, leases: 1)
    let held = judgeMemoryFit(sample(64'u64 * GiB, 20'u64 * GiB),
      12'u64 * GiB, 0, 2'u64 * GiB, 90.0, 95.0, untouched = untouched)
    check not held.allowed
    check not held.fits
    check held.level == pressureLow
    check held.availableBytes == 9'u64 * GiB
    check "less 11.00 GiB reserved but not yet used by 1 lease" in held.detail
    # Control: nothing untouched, the same sample admits it.
    let admitted = judgeMemoryFit(sample(64'u64 * GiB, 20'u64 * GiB),
      12'u64 * GiB, 0, 2'u64 * GiB, 90.0, 95.0)
    check admitted.allowed
    check "not yet used" notin admitted.detail

  test "a deduction larger than what is left stops at zero":
    # Fails when the subtraction wraps.
    let verdict = judgeMemoryFit(sample(64'u64 * GiB, 4'u64 * GiB),
      1'u64 * GiB, 3'u64 * GiB, 0, 90.0, 99.0,
      untouched = UntouchedMemory(bytes: 40'u64 * GiB, leases: 3))
    check verdict.availableBytes == 0'u64
    check not verdict.fits

  test "a light request in a set-aside pass counts it too":
    # Fails when judgeLightFit ignores untouched memory.
    let untouched = UntouchedMemory(bytes: 5'u64 * GiB, leases: 2)
    let verdict = judgeLightFit(sample(64'u64 * GiB, 10'u64 * GiB),
      256'u64 * MiB, 0, 5'u64 * GiB, "x", untouched = untouched)
    check not verdict.fits
    check "by 2 leases" in verdict.detail
