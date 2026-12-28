## The memory-heavy grant rule on full build hosts: what a lease reserved and
## has not used counts as taken for its first 20 minutes, and not after.
##
## Two sides, both decided by the daemon's own admission pass
## (`tryPromoteQueued`):
##
## * leases that have run for long, far below their reservations, do not keep
##   a host with free memory from granting anything;
## * several builds granted within minutes do not all fit the same memory.
##
## STAND-INS: host memory and the leases' process trees are read from a
## scratch directory laid out as `/proc` (`RUNQUOTA_PROC_ROOT` in the private
## endpoint scope, the daemon's own test hook), and a lease's age is set in
## the ledger. No test can make a host of 125 GiB with leases that are hours
## old. The figures of the first case were read on three build hosts at the
## same minute.

import std/[os, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/untouched_memory
import runquota_ipc

import ../../../tests/support/pinned_cpu_pressure

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  Tenth = GiB div 10
  Minute = 60_000'i64
  FirstPid = 4_100_000'u64
    ## Above the largest pid a kernel gives: no real process is meant.

type Held = tuple[reserved, used: uint64; minutes: int64]
  ## A running lease, in tenths of a GiB.

when defined(linux):
  var roots: seq[string]
    ## The scratch directories, removed at the end.

  proc writeMeminfo(root: string; total, available: uint64) =
    writeFile(root / "proc" / "meminfo", "MemTotal: " &
      $(total * Tenth div 1024) & " kB\nMemFree: 1 kB\nMemAvailable: " &
      $(available * Tenth div 1024) & " kB\n")

  proc writeTree(root: string; pid, used: uint64) =
    let dir = root / "proc" / $pid
    createDir(dir / "task" / $pid)
    writeFile(dir / "status", "Name:\tx\nPPid:\t1\nVmRSS:\t" &
      $(used * Tenth div 1024) & " kB\n")
    writeFile(dir / "task" / $pid / "children", "")

  proc testDaemon(tag: string; total: uint64): RunQuotaDaemon =
    ## A budget far above every request: each hold is the memory rule's.
    let root = getTempDir() / ("rq-old-leases-" & tag & "-" &
      $getCurrentProcessId())
    removeDir(root)
    createDir(root / "proc")
    roots.add(root)
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_PROC_ROOT", root / "proc")
    writeMeminfo(root, total, total)
    var config = defaultDaemonConfig(unixEndpoint(root / "rq.sock"))
    config.cpuSlots = milliCpu(64_000)
    config.memoryBytes = bytes(1024'u64 * GiB)
    config.pressureSource = pressureSourceHost
    config.estimateDbPath = root / "estimates.db"
    config.observationDbPath = root / "observations.db"
    config.writeStatsDisabled = true
    config.cpuPressureFile = writeZeroCpuPressure(root)
    config.loadFile = writeZeroLoad(root)
    result = initDaemon(config)
    result.sessions[1] = SessionRow(id: sessionId(1), name: "s")

  proc root(daemon: RunQuotaDaemon): string =
    daemon.config.estimateDbPath.parentDir

  proc ask(daemon: var RunQuotaDaemon; tenths: uint64): uint64 =
    let lease = daemon.createQueuedLease(sessionId(1), daemon.nextLeaseId,
      "t", "", resourceVector(milliCpu(1000), bytes(tenths * Tenth)),
      priorityNormal, leasePurposeWork)
    daemon.leases[lease.id.value].expectedMemoryBytes = tenths * Tenth
    discard daemon.tryPromoteQueued()
    lease.id.value

  proc granted(daemon: RunQuotaDaemon; id: uint64): bool =
    daemon.leases[id].state == leaseStateGranted

  proc running(daemon: var RunQuotaDaemon; held: Held): uint64 =
    ## A lease granted `held.minutes` ago whose tree uses `held.used`.
    result = daemon.ask(held.reserved)
    doAssert daemon.granted(result)
    let pid = FirstPid + result
    writeTree(daemon.root, pid, held.used)
    daemon.leases[result].childProcessId = pid
    daemon.leases[result].grantedAtMillis -= held.minutes * Minute

  proc fits(daemon: var RunQuotaDaemon; tenths: uint64): bool =
    ## Whether a request of this size is granted now. It is gone again after.
    let id = daemon.ask(tenths)
    result = daemon.granted(id)
    daemon.releaseLease(leaseId(id))

  suite "unused reservations on a full host":
    test "three full build hosts grant what their free memory allows":
      # `fits` is the largest whole GiB that leaves the 2 GiB floor. Fails
      # when an old lease's unused reservation is deducted, all of it or
      # the largest: then neither the first nor the third grants 512 MiB.
      # Host b has two young leases, one of them 24 GiB with nothing used
      # yet: they count, and 45 GiB fit once they are 20 minutes old.
      let hosts: seq[tuple[name: string; total, available, fits: uint64;
          held: seq[Held]]] = @[
        ("a", 1256'u64, 198'u64, 17'u64, @[(252'u64, 49'u64, 79'i64),
          (231'u64, 82'u64, 150'i64), (200'u64, 80'u64, 33'i64),
          (200'u64, 106'u64, 287'i64)]),
        ("b", 1255'u64, 476'u64, 5'u64, @[(240'u64, 0'u64, 32'i64),
          (240'u64, 0'u64, 2'i64), (200'u64, 24'u64, 112'i64),
          (200'u64, 41'u64, 7'i64), (120'u64, 82'u64, 358'i64)]),
        ("c", 1255'u64, 243'u64, 22'u64, @[(240'u64, 7'u64, 66'i64),
          (140'u64, 41'u64, 184'i64), (160'u64, 66'u64, 321'i64),
          (160'u64, 79'u64, 346'i64), (200'u64, 120'u64, 143'i64)])]
      for host in hosts:
        checkpoint("host " & host.name)
        var daemon = testDaemon("host-" & host.name, 5000)
        var ids: seq[uint64]
        for lease in host.held:
          ids.add(daemon.running(lease))
        writeMeminfo(daemon.root, host.total, host.available)
        check daemon.fits(5)
        check daemon.fits(host.fits * 10)
        check not daemon.fits((host.fits + 1) * 10)
        if host.name == "b":
          for id in ids: daemon.leases[id].grantedAtMillis -= 18 * Minute
          check daemon.fits(450)

    test "four builds within 15 minutes do not fit the same memory":
      # The case the rule exists for: 62.5 GiB, 40 available, four requests
      # of 12 GiB five minutes apart, and no tree has grown when the last one
      # comes. Fails without the deduction, and with a window of 10 minutes.
      var daemon = testDaemon("four", 5000)
      discard daemon.running((120'u64, 2'u64, 15'i64))
      discard daemon.running((120'u64, 2'u64, 10'i64))
      writeMeminfo(daemon.root, 625, 400)
      let third = daemon.ask(120)
      check daemon.granted(third)
      writeTree(daemon.root, FirstPid + third, 2)
      daemon.leases[third].childProcessId = FirstPid + third
      daemon.leases[third].grantedAtMillis -= 5 * Minute
      let fourth = daemon.ask(120)
      check not daemon.granted(fourth)
      check daemon.leases[fourth].queueDiagnostic.message ==
        "waiting on host memory"

    test "a lease counts for exactly its first 20 minutes":
      for (minutes, fits) in [(19'i64, false), (20'i64, true)]:
        checkpoint($minutes & " minutes")
        var daemon = testDaemon("age", 5000)
        discard daemon.running((200'u64, 10'u64, minutes))
        writeMeminfo(daemon.root, 625, 200)
        check daemon.fits(100) == fits

    test "a build that grows late finds its memory lent: known, not prevented":
      # By decision: after an hour at 4 of 20 GiB its unused part no longer
      # counts, so another request gets 12 of the 24 GiB available. When the
      # build then grows, the sample shows it and nothing more is granted,
      # but the host is that much fuller.
      var daemon = testDaemon("late", 5000)
      let build = daemon.running((200'u64, 40'u64, 60'i64))
      writeMeminfo(daemon.root, 625, 240)
      let other = daemon.running((120'u64, 120'u64, 0'i64))
      check daemon.granted(other)
      writeTree(daemon.root, FirstPid + build, 120)
      writeMeminfo(daemon.root, 625, 40)
      check not daemon.fits(30)

  for root in roots: removeDir(root)
  delEnv("RUNQUOTA_ENDPOINT_SCOPE")
  delEnv("RUNQUOTA_PROC_ROOT")
else:
  import ../../../tests/support/reasoned_skip
  platformUnavailable("t_old_leases_do_not_block_a_full_host", "Linux",
    "host memory is read from a scratch directory laid out as /proc " &
    "(RUNQUOTA_PROC_ROOT), the Linux reader's test hook")
