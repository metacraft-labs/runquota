## A request that a learned estimate raised to (nearly) the whole host budget
## must not hold every other request behind it.
##
## Observed on a shared build host, 2026-12-09 (daemon runquota 138a08060):
## the key `heavy/echo@checkout` had a conservative figure of
## 110 974 853 120 bytes (103.35 GiB), exactly 2 x the 55 487 426 560-byte
## tree peak of one advisory breach of a `budget` cap (memory_caps.nim,
## rule 2). The machine budget is 114 542 084 505 bytes (106.68 GiB). A
## 128 MiB request under that key was raised to 103.35 GiB
## (`effectiveResources`), passed `possible` (it is below the budget), was
## queued and became starved after `admission.max-wait`. The pass then
## stopped at it whenever it did not fit the ledger, and granted nothing
## behind it: a 2.2 GiB push gate behind it waited 42+ minutes.
##
## WHY IN-PROCESS, against the daemon's own `tryPromoteQueued`, as
## `t_host_memory_set_aside` does: the figures are that host's and a real
## daemon would need that much host memory to show them. Host memory is read
## from a scratch `/proc` (`RUNQUOTA_PROC_ROOT`), and the CPU pressure input
## is pinned to zero, so no hold here depends on the machine running it.
##
## THE RULE (the `starvation` admission rule since 2026-12-09): the first starved request a pass cannot
## grant is HELD, and a request behind it is granted only within its
## BACKFILL ROOM -- per dimension it asks for, the budget minus its minimum
## minus what leases granted past the hold still hold. That host's room is
## 106.68 - 103.35 = 3.33 GiB: the 2.2 GiB gate fits it, a second one or a
## 4 GiB request does not, and once the holder ends the held request fits.
## Mutation: the old `break` (nothing behind a held request is granted)
## turns (ii) red; a room that ignores what was granted past the hold
## admits the second gate and turns (iii) red.

import std/[os, sets, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/host_config
import runquota_ipc
import runquota_persistence
import runquota_protocol

import ../../../tests/support/pinned_cpu_pressure

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  MiB = 1024'u64 * 1024'u64
  Owner = 1012'u64
  MaxWaitMillis = 50'i64
  # The host's figures, to the byte.
  HostBudget = 114_542_084_505'u64
  HostTotal = 134_755_389_440'u64
  HostLearned = 110_974_853_120'u64
  EchoKey = "heavy/echo@checkout"

proc scratch(tag: string): string =
  result = getTempDir() / ("rq-oversize-" & tag & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc writeMeminfo(procRoot: string; total, available: uint64) =
  let tmp = procRoot / "meminfo.tmp"
  writeFile(tmp, "MemTotal:       " & $(total div 1024) & " kB\n" &
    "MemFree:        " & $(available div 2048) & " kB\n" &
    "MemAvailable:   " & $(available div 1024) & " kB\n")
  moveFile(tmp, procRoot / "meminfo")

proc peer(): PeerIdentity =
  PeerIdentity(kind: peerIdentityUser, processId: 4242'u64, userId: Owner,
    groupId: Owner)

proc testDaemon(root: string): RunQuotaDaemon =
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_PROC_ROOT", root / "proc")
  writeFile(root / "runquotad.toml", "schema = \"runquota.host-config.v1\"\n" &
    "[memory]\nwarning = \"99\"\ncritical = \"99\"\n")
  var config = defaultDaemonConfig(unixEndpoint(root / "rq.sock"))
  config.cpuSlots = milliCpu(35200)
  config.memoryBytes = bytes(HostBudget)
  config.builtinCpuSlots = milliCpu(35200)
  config.builtinMemoryBytes = bytes(HostBudget)
  config.pressureSource = pressureSourceHost
  config.estimateDbPath = root / "estimates.db"
  config.observationDbPath = root / "observations.db"
  config.hostConfigPath = root / "runquotad.toml"
  config.writeStatsDisabled = true
  config.cpuPressureFile = writeZeroCpuPressure(root)
  config.loadFile = writeZeroLoad(root)
  let host = readHostConfig(config.hostConfigPath)
  config.resolveBudget(host)
  config.admissionMaxWaitMillis = MaxWaitMillis
  result = initDaemon(config)
  # Three sessions of one owner, as on that host (every lease was one uid).
  for id in 1'u64 .. 3'u64:
    result.sessions[id] = SessionRow(id: sessionId(id), name: "s" & $id,
      peer: peer())

proc seedLearned(daemon: var RunQuotaDaemon; session: uint64;
                 key: string; memory: uint64) =
  let row = daemon.sessions[session]
  daemon.estimates[estimateTableKey(sessionScope(row), key)] =
    LearnedEstimateRow(scope: sessionScope(row), commandStatsId: key,
      conservativeMemoryBytes: memory, recentPeakMemoryBytes: memory,
      sampleCount: 138'u32)

proc request(daemon: var RunQuotaDaemon; session: uint64; key: string;
             memory: uint64; denied: var bool): uint64 =
  ## What the `rqRequestLease` handler does: the effective vector, the
  ## never-fits check (`possible`) on it, then the queue and a pass.
  let requested = resourceVector(milliCpu(1000), bytes(memory))
  let effective = daemon.effectiveResources(sessionId(session), key,
    requested, ClientEstimate())
  var reason = ""
  if not daemon.possible(effective, ownerKeyOf(peer()), reason):
    denied = true
    return 0
  denied = false
  let lease = daemon.createQueuedLease(sessionId(session),
    daemon.nextLeaseId, "run sh", key, effective, priorityNormal,
    leasePurposeWork)
  discard daemon.tryPromoteQueued()
  lease.id.value

when defined(linux):
  suite "a learned request near the whole budget":
    test "a learned figure above the budget is clamped, not refused (i)":
      let root = scratch("clamp")
      createDir(root / "proc")
      writeMeminfo(root / "proc", HostTotal, 120'u64 * GiB)
      var daemon = testDaemon(root)
      daemon.seedLearned(2, EchoKey, 2'u64 * HostBudget)
      var denied = false
      let big = daemon.request(2, EchoKey, 128'u64 * MiB, denied)
      check not denied
      check daemon.leases[big].resources.memory.value == HostBudget
      removeDir(root)

    test "a starved learned-raised request does not hold a light one (ii)":
      let root = scratch("hol")
      createDir(root / "proc")
      writeMeminfo(root / "proc", HostTotal, 120'u64 * GiB)
      var daemon = testDaemon(root)
      var denied = false
      # Other work holds 16 GiB of the ledger (the host held ~96 GiB).
      let holder = daemon.request(1, "heavy/pc1-build-b2@other",
        16'u64 * GiB, denied)
      check daemon.leases[holder].state == leaseStateGranted
      daemon.seedLearned(2, EchoKey, HostLearned)
      let big = daemon.request(2, EchoKey, 128'u64 * MiB, denied)
      check not denied
      check daemon.leases[big].resources.memory.value == HostLearned
      check daemon.leases[big].state == leaseStateQueued
      # Let it starve (admission.max-wait), as lease 1099 did.
      sleep(int(MaxWaitMillis) * 3)
      # The 2.2 GiB push gate. 16 + 2.2 GiB of a 106.68 GiB budget fits
      # the ledger, and host memory (120 GiB available) is no obstacle.
      let light = daemon.request(3, "heavy/systemd-run@reprobuild",
        2252'u64 * MiB, denied)
      check not denied
      # Several passes, standing in for the 42 minutes.
      for _ in 0 ..< 5:
        sleep(int(MaxWaitMillis))
        discard daemon.tryPromoteQueued()
      check daemon.leases[big].state == leaseStateQueued
      check daemon.leases[light].state == leaseStateGranted
      removeDir(root)

    test "backfill never takes what the held request needs (iii)":
      let root = scratch("room")
      createDir(root / "proc")
      writeMeminfo(root / "proc", HostTotal, 120'u64 * GiB)
      var daemon = testDaemon(root)
      var denied = false
      let holder = daemon.request(1, "heavy/pc1-build-b2@other",
        16'u64 * GiB, denied)
      daemon.seedLearned(2, EchoKey, HostLearned)
      let big = daemon.request(2, EchoKey, 128'u64 * MiB, denied)
      sleep(int(MaxWaitMillis) * 3)
      let first = daemon.request(3, "heavy/systemd-run@reprobuild",
        2252'u64 * MiB, denied)
      # Fits the free ledger (88 GiB) but not what is left of the room.
      let second = daemon.request(3, "heavy/systemd-run@reprobuild",
        2252'u64 * MiB, denied)
      let wide = daemon.request(1, "heavy/cargo-test@other",
        4'u64 * GiB, denied)
      discard daemon.tryPromoteQueued()
      check daemon.leases[first].state == leaseStateGranted
      check daemon.leases[second].state == leaseStateQueued
      check daemon.leases[wide].state == leaseStateQueued
      check daemon.leases[big].state == leaseStateQueued
      # The holder ends: what it held goes to the held request, which now
      # fits beside the one lease granted past it, ahead of the others.
      daemon.releaseLease(daemon.leases[holder].id)
      discard daemon.tryPromoteQueued()
      check daemon.leases[big].state == leaseStateGranted
      check daemon.leases[second].state == leaseStateQueued
      removeDir(root)

    test "capacity freed during the hold is collected, not backfilled (iv)":
      # Only 1 GiB is free when the hold begins. A 3 GiB lease then ends:
      # that freed memory goes to the held request. A 2.2 GiB request fits
      # the room (3.33 GiB) and the free ledger (4 GiB) but not what was
      # free when the hold began, so it waits.
      # Mutation: a room without the allowance grants it.
      let root = scratch("collect")
      createDir(root / "proc")
      writeMeminfo(root / "proc", HostTotal, 120'u64 * GiB)
      var daemon = testDaemon(root)
      var denied = false
      # The filler and the 3 GiB lease leave exactly 1 GiB of the budget.
      let filler = daemon.request(1, "heavy/pc1-build-b2@other",
        HostBudget - 4'u64 * GiB, denied)
      let ending = daemon.request(1, "heavy/pc1-build-b3@other",
        3'u64 * GiB, denied)
      check daemon.leases[filler].state == leaseStateGranted
      check daemon.leases[ending].state == leaseStateGranted
      daemon.seedLearned(2, EchoKey, HostLearned)
      let big = daemon.request(2, EchoKey, 128'u64 * MiB, denied)
      sleep(int(MaxWaitMillis) * 3)
      discard daemon.tryPromoteQueued()
      check daemon.backfillHeldId == daemon.leases[big].id.value
      check daemon.backfillAllowanceMemory == GiB
      daemon.releaseLease(daemon.leases[ending].id)
      let light = daemon.request(3, "heavy/systemd-run@reprobuild",
        2252'u64 * MiB, denied)
      discard daemon.tryPromoteQueued()
      check daemon.leases[light].state == leaseStateQueued
      check daemon.leases[big].state == leaseStateQueued
      removeDir(root)

    test "a release that starts the hold is collected, not backfilled (v)":
      # Passes run on events, so the first pass to see a request starved is
      # usually the one a release triggered. A 60 GiB request is starved
      # with 16.68 GiB free; then a 40 GiB lease ends, and that release's
      # pass is the first to hold it. The 40 GiB is collected for it: a
      # 20 GiB request fits the free ledger (56.68 GiB) and the room
      # (46.68 GiB), but not what was free before the release, so it waits.
      # Mutation: measuring the allowance after the release grants it.
      let root = scratch("release")
      createDir(root / "proc")
      writeMeminfo(root / "proc", HostTotal, 120'u64 * GiB)
      var daemon = testDaemon(root)
      var denied = false
      discard daemon.request(1, "heavy/build-a@other", 50'u64 * GiB, denied)
      let ending = daemon.request(1, "heavy/build-b@other", 40'u64 * GiB,
        denied)
      let held = daemon.request(2, "heavy/link@checkout", 60'u64 * GiB,
        denied)
      check daemon.leases[held].state == leaseStateQueued
      sleep(int(MaxWaitMillis) * 3)
      daemon.releaseLease(daemon.leases[ending].id)
      discard daemon.tryPromoteQueued()
      check daemon.backfillHeldId == daemon.leases[held].id.value
      check daemon.backfillAllowanceMemory <= HostBudget - 90'u64 * GiB
      let light = daemon.request(3, "heavy/test@reprobuild", 20'u64 * GiB,
        denied)
      check daemon.leases[light].state == leaseStateQueued
      check daemon.leases[held].state == leaseStateQueued
      removeDir(root)

    test "a pass that passes the held request over keeps its hold (vi)":
      # Once enough is collected the held request fits the ledger, but host
      # memory can still pass it over for a pass. Its hold, and what was
      # granted past it, must survive that pass; a new hold would measure
      # the collected capacity as allowance and forget the past grants.
      let root = scratch("keep")
      createDir(root / "proc")
      writeMeminfo(root / "proc", HostTotal, 120'u64 * GiB)
      var daemon = testDaemon(root)
      var denied = false
      let holder = daemon.request(1, "heavy/build@other", 16'u64 * GiB,
        denied)
      daemon.seedLearned(2, EchoKey, HostLearned)
      let big = daemon.request(2, EchoKey, 128'u64 * MiB, denied)
      sleep(int(MaxWaitMillis) * 3)
      let first = daemon.request(3, "heavy/systemd-run@reprobuild",
        2252'u64 * MiB, denied)
      check daemon.leases[first].state == leaseStateGranted
      check daemon.leases[first].id.value in daemon.backfillGrantedPast
      # Host memory now refuses it (available far below its 103 GiB), so
      # the pass after the holder ends passes it over.
      writeMeminfo(root / "proc", HostTotal, 20'u64 * GiB)
      daemon.releaseLease(daemon.leases[holder].id)
      discard daemon.tryPromoteQueued()
      check daemon.leases[big].state == leaseStateQueued
      check daemon.backfillHeldId == daemon.leases[big].id.value
      check daemon.leases[first].id.value in daemon.backfillGrantedPast
      removeDir(root)

    test "control: the same request, not yet starved, is backfilled past":
      # Before it is starved, nothing is held: the light request is
      # backfilled past it by the ordinary order, not by the hold's room.
      let root = scratch("control")
      createDir(root / "proc")
      writeMeminfo(root / "proc", HostTotal, 120'u64 * GiB)
      var daemon = testDaemon(root)
      daemon.config.admissionMaxWaitMillis = 600_000
      var denied = false
      discard daemon.request(1, "heavy/pc1-build-b2@other",
        16'u64 * GiB, denied)
      daemon.seedLearned(2, EchoKey, HostLearned)
      let big = daemon.request(2, EchoKey, 128'u64 * MiB, denied)
      let light = daemon.request(3, "heavy/systemd-run@reprobuild",
        2252'u64 * MiB, denied)
      check daemon.leases[big].state == leaseStateQueued
      check daemon.leases[light].state == leaseStateGranted
      removeDir(root)

when not defined(linux):
  # A file with no case here would print nothing and exit 0, which the
  # runner refuses (scripts/test_case_verdict.sh): it reports one skipped
  # case carrying its capability record instead.
  #
  # THE RULE IS NOT LINUX-ONLY; THIS FIXTURE IS. The hold and its backfill
  # room (`tryPromoteQueued`) are the same code on every platform, but the
  # cases above steer host memory through a scratch `/proc/meminfo`
  # (`RUNQUOTA_PROC_ROOT`), which only the Linux reader honours: elsewhere
  # the daemon samples the real host (`sampleHostMemory`), and a runner
  # without ~106 GiB available would pass the requests over for host
  # memory, not for the rule under test.
  import ../../../tests/support/reasoned_skip
  platformUnavailable(
    "t_starvation_hold_backfills_within_its_room", "Linux",
    "the admission rule is platform-neutral, but these cases set host memory through a scratch directory laid out as /proc (RUNQUOTA_PROC_ROOT), the Linux reader's test hook; elsewhere the real host's memory would decide the grants")
