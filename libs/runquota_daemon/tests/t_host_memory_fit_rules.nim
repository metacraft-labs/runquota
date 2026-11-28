## The memory-heavy grant rule's parts, each against the real code it is
## made of (reprobuild-pm `spec/Build-Engine-And-Scheduler.md` § "Memory
## pressure feedback" and `spec/RunQuota-Host-Configuration.md` § Shape, the
## 2026-11-28 RQE-M25 amendments):
##
## * the `[memory]` table of the host file: read by the daemon's reader,
##   refused where the spec refuses it, written by `runquota config set`'s
##   own editing procs;
## * `judgeMemoryFit`, the two rules over one sample;
## * `sampleLinuxAvailableMemory`, the Linux sample, over a procfs tree.
##
## THE ONE STAND-IN: the Linux sampler reads a scratch directory laid out as
## `/proc` (`meminfo`, `spl/kstat/zfs/arcstats`) instead of this host's.
## Justified because the cases need exact figures -- a ZFS ARC above
## `c_min`, a kernel without `MemAvailable` -- that no test can make the
## real `/proc` show, on a host with ZFS or without it. The files are in the
## kernel's own format (proc_meminfo(5); OpenZFS kstat) and the sampler is
## the shipped one, reading them with the same code path it reads `/proc`
## with: the root is the only thing replaced. The end-to-end behaviour,
## through a real `runquotad`, is
## `tests/integration/t_host_memory_fit_admission.nim`.
##
## Each case names the change that makes it fail.

import std/[options, os, strutils, unittest]

import runquota_core
import runquota_daemon/host_config
import runquota_daemon/memory_fit
when defined(linux):
  import runquota_host_linux

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  MiB = 1024'u64 * 1024'u64

proc refusal(text: string): string =
  try:
    discard parseHostConfig(text, "host.toml")
  except HostConfigError as err:
    return err.msg
  checkpoint "accepted: " & text
  fail()

proc sample(total, available: uint64; arc = 0'u64): HostAvailableMemorySample =
  HostAvailableMemorySample(ok: true, source: "linux-proc-meminfo",
    totalBytes: total, availableBytes: available + arc,
    baseAvailableBytes: available, reclaimableCacheBytes: arc)

suite "the [memory] table of the host file":
  test "absent, every key is the spec's default":
    # Fails when a default moves away from the spec's 2 GiB / 70 / 85.
    let host = parseHostConfig("schema = \"runquota.host-config.v1\"\n",
      "host.toml")
    check host.memoryFloorBytes.isNone
    check host.memoryWarningPct.isNone
    check host.memoryCriticalPct.isNone
    check DefaultMemoryFloorBytes == 2'u64 * GiB
    check DefaultMemoryWarningPct == 70.0
    check DefaultMemoryCriticalPct == 85.0

  test "the three keys are read":
    # Fails when the reader does not know the table or one of its keys.
    let host = parseHostConfig("[memory]\nfloor_bytes = 4_294_967_296\n" &
      "warning = \"65\"\ncritical = \"90.5\"\n", "host.toml")
    check host.memoryFloorBytes == some(4'u64 * GiB)
    check host.memoryWarningPct == some(65.0)
    check host.memoryCriticalPct == some(90.5)

  test "a floor of 0 is allowed":
    # Fails when floor_bytes is held to be positive like memory_bytes.
    check parseHostConfig("[memory]\nfloor_bytes = 0\n",
      "host.toml").memoryFloorBytes == some(0'u64)

  test "bad values are refused with the file and line":
    # Fails when a value outside the spec's subset is accepted.
    for (text, expected) in [
        ("[memory]\nwarning = \"101\"\n", "warning must be a percentage"),
        ("[memory]\ncritical = \"-1\"\n", "critical must be a percentage"),
        ("[memory]\nwarning = \"high\"\n", "warning must be a percentage"),
        ("[memory]\nwarning = 70\n", "expected a double-quoted string"),
        ("[memory]\nfloor_bytes = -1\n", "host.toml:2"),
        ("[memory]\nfloor_bytes = \"2GiB\"\n", "host.toml:2"),
        ("[memory]\nceiling = \"90\"\n",
          "unknown key `ceiling` in [memory]")]:
      let msg = refusal(text)
      checkpoint text & " -> " & msg
      check expected in msg
      check "host.toml:2" in msg

  test "warning above critical is refused, after the defaults fill one":
    # Fails when the reader does not compare the two levels, or compares
    # them before an absent one takes its default.
    check "memory warning (80.0) is above critical (75.0)" in
      refusal("[memory]\nwarning = \"80\"\ncritical = \"75\"\n")
    check "memory warning (86.0) is above critical (85.0)" in
      refusal("[memory]\nwarning = \"86\"\n")
    check "memory warning (70.0) is above critical (69.0)" in
      refusal("[memory]\ncritical = \"69\"\n")
    let equal = parseHostConfig("[memory]\nwarning = \"80\"\n" &
      "critical = \"80\"\n", "host.toml")
    check equal.memoryWarningPct == some(80.0)

  test "config set writes each key as the reader reads it":
    # Fails when `runquota config set memory.*` is refused or writes a line
    # the reader reads differently.
    check $parseHostConfigKey("memory.floor_bytes") == "memory.floor_bytes"
    check hostConfigEntry(parseHostConfigKey("memory.floor_bytes"),
      "4GiB") == "floor_bytes = 4294967296   # 4 GiB"
    check hostConfigEntry(parseHostConfigKey("memory.floor_bytes"),
      "0") == "floor_bytes = 0"
    check hostConfigEntry(parseHostConfigKey("memory.warning"), "65") ==
      "warning = \"65\""
    check hostConfigEntry(parseHostConfigKey("memory.critical"), "90.5") ==
      "critical = \"90.5\""
    expect HostConfigError:
      discard parseHostConfigKey("memory.ceiling")

  test "config set refuses warning above critical before writing":
    # Fails when the edit is not checked by the reader as a whole.
    let dir = getTempDir() / ("rq-memory-keys-" & $getCurrentProcessId())
    removeDir(dir)
    createDir(dir)
    defer: removeDir(dir)
    let path = dir / "runquotad.toml"
    var changed = false
    let text = editHostConfig(path, "memory.warning", "80", false, changed)
    check "[memory]\nwarning = \"80\"" in text
    writeFile(path, text)
    expect HostConfigError:
      discard editHostConfig(path, "memory.critical", "75", false, changed)
    let raised = editHostConfig(path, "memory.critical", "95", false, changed)
    check parseHostConfig(raised, path).memoryCriticalPct == some(95.0)

suite "judgeMemoryFit: one sample, two rules":
  test "a request fits when available covers it and the floor":
    # Fails when the floor is not added to the request (rule 1).
    let ok = judgeMemoryFit(sample(64'u64 * GiB, 30'u64 * GiB), 4'u64 * GiB,
      0, 2'u64 * GiB, 70.0, 85.0)
    check ok.allowed and ok.fits
    let exact = judgeMemoryFit(sample(64'u64 * GiB, 30'u64 * GiB),
      28'u64 * GiB, 0, 2'u64 * GiB, 70.0, 85.0)
    check exact.fits
    let short = judgeMemoryFit(sample(64'u64 * GiB, 30'u64 * GiB),
      28'u64 * GiB + 1, 0, 2'u64 * GiB, 70.0, 85.0)
    check not short.fits and not short.allowed
    check "does not fit" in short.detail
    check "request 28.00 GiB, floor 2.00 GiB" in short.detail

  test "a floor of 0 lets the request alone fit":
    let noFloor = judgeMemoryFit(sample(64'u64 * GiB, 30'u64 * GiB),
      30'u64 * GiB, 0, 0, 100.0, 100.0)
    check noFloor.fits

  test "the level is warning at the warning share and critical above critical":
    # Fails when a boundary is off by one way or the other: the spec says
    # "at or above" warning, and "above" critical.
    var used = 0.0
    check memoryLevel(100, 31, 70.0, 85.0, used) == pressureLow
    check memoryLevel(100, 30, 70.0, 85.0, used) == pressureWarning
    check used == 70.0
    check memoryLevel(100, 15, 70.0, 85.0, used) == pressureWarning
    check memoryLevel(100, 14, 70.0, 85.0, used) == pressureCritical

  test "either level stops a request that fits":
    # Fails when rule 2 is not applied, or only at critical.
    let warning = judgeMemoryFit(sample(10'u64 * GiB, 2'u64 * GiB + 512'u64 * MiB),
      512'u64 * MiB, 0, 0, 70.0, 85.0)
    check warning.fits and not warning.allowed
    check warning.level == pressureWarning
    check "level warning" in warning.detail
    let critical = judgeMemoryFit(sample(10'u64 * GiB, 1'u64 * GiB),
      512'u64 * MiB, 0, 0, 70.0, 85.0)
    check critical.fits and not critical.allowed
    check critical.level == pressureCritical

  test "what the pass already granted is taken off the sample":
    # Fails when two heavy grants in one pass are judged against the same
    # free memory.
    let first = judgeMemoryFit(sample(64'u64 * GiB, 12'u64 * GiB),
      8'u64 * GiB, 0, 2'u64 * GiB, 90.0, 95.0)
    check first.allowed
    let second = judgeMemoryFit(sample(64'u64 * GiB, 12'u64 * GiB),
      8'u64 * GiB, 8'u64 * GiB, 2'u64 * GiB, 90.0, 95.0)
    check not second.allowed
    check second.availableBytes == 4'u64 * GiB
    check "less 8.00 GiB granted earlier in this admission pass" in
      second.detail

  test "the ZFS ARC's shrinkable part counts as available":
    # Fails when only MemAvailable is used.
    let arc = judgeMemoryFit(sample(64'u64 * GiB, 1'u64 * GiB, 3'u64 * GiB),
      2'u64 * GiB, 0, 2'u64 * GiB, 100.0, 100.0)
    check arc.allowed
    check "ZFS ARC above c_min 3.00 GiB" in arc.detail

when defined(linux):
  suite "sampleLinuxAvailableMemory over a procfs tree":
    proc procTree(name: string): string =
      result = getTempDir() / ("rq-proc-" & $getCurrentProcessId() & "-" & name)
      removeDir(result)
      createDir(result)

    proc meminfo(root: string; totalKib, availableKib: uint64) =
      writeFile(root / "meminfo", "MemTotal:       " & $totalKib & " kB\n" &
        "MemFree:          123456 kB\n" &
        "MemAvailable:   " & $availableKib & " kB\n" &
        "Buffers:           1234 kB\n")

    proc arcstats(root: string; size, cMin: uint64) =
      createDir(root / "spl" / "kstat" / "zfs")
      writeFile(root / "spl" / "kstat" / "zfs" / "arcstats",
        "13 1 0x01 123 33456 1234567890 9876543210\n" &
        "name                            type data\n" &
        "hits                            4    123456\n" &
        "c                               4    " & $(size + 1) & "\n" &
        "c_min                           4    " & $cMin & "\n" &
        "c_max                           4    " & $(size * 2) & "\n" &
        "size                            4    " & $size & "\n")

    test "MemTotal and MemAvailable, in bytes":
      # Fails when the kB figures are not scaled, or a field is misread.
      let root = procTree("plain")
      defer: removeDir(root)
      meminfo(root, 16'u64 * 1024 * 1024, 3'u64 * 1024 * 1024)
      let s = sampleLinuxAvailableMemory(root)
      check s.ok
      check s.source == "linux-proc-meminfo"
      check s.totalBytes == 16'u64 * GiB
      check s.baseAvailableBytes == 3'u64 * GiB
      check s.reclaimableCacheBytes == 0'u64
      check s.availableBytes == 3'u64 * GiB

    test "with arcstats, the ARC above c_min is added":
      # Fails when arcstats is not read, or c_min is not subtracted.
      let root = procTree("zfs")
      defer: removeDir(root)
      meminfo(root, 16'u64 * 1024 * 1024, 2'u64 * 1024 * 1024)
      arcstats(root, 4'u64 * GiB, 1'u64 * GiB)
      let s = sampleLinuxAvailableMemory(root)
      check s.ok
      check s.reclaimableCacheBytes == 3'u64 * GiB
      check s.availableBytes == 5'u64 * GiB

    test "an ARC below c_min adds nothing":
      let root = procTree("zfs-small")
      defer: removeDir(root)
      meminfo(root, 16'u64 * 1024 * 1024, 2'u64 * 1024 * 1024)
      arcstats(root, 1'u64 * GiB, 2'u64 * GiB)
      let s = sampleLinuxAvailableMemory(root)
      check s.ok
      check s.reclaimableCacheBytes == 0'u64
      check s.availableBytes == 2'u64 * GiB

    test "a meminfo without MemAvailable, or none at all, is not a sample":
      # Fails when a missing figure is read as 0 free (which would hold every
      # heavy request) instead of as an unavailable signal.
      let root = procTree("old-kernel")
      defer: removeDir(root)
      check not sampleLinuxAvailableMemory(root).ok
      writeFile(root / "meminfo", "MemTotal: 1000 kB\nMemFree: 10 kB\n")
      let s = sampleLinuxAvailableMemory(root)
      check not s.ok
      check "MemAvailable" in s.detail

    test "a malformed arcstats is not a sample":
      let root = procTree("bad-arc")
      defer: removeDir(root)
      meminfo(root, 16'u64 * 1024 * 1024, 2'u64 * 1024 * 1024)
      createDir(root / "spl" / "kstat" / "zfs")
      writeFile(root / "spl" / "kstat" / "zfs" / "arcstats",
        "name type data\nsize 4 lots\nc_min 4 1\n")
      let s = sampleLinuxAvailableMemory(root)
      check not s.ok
      check "arcstats" in s.detail

    test "this host's /proc gives a sample":
      # The real file, read once: the parser is the shipped one.
      let s = sampleLinuxAvailableMemory()
      check s.ok
      check s.totalBytes > 0'u64
      check s.availableBytes <= s.totalBytes + s.reclaimableCacheBytes
