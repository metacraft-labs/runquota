## The memory-heavy grant rule's set-aside, decided by the daemon's own
## admission pass: before the grants of a pass, every queued memory-heavy request that is
## starved, that the ledger would grant, and whose shortfall RunQuota can
## cure (request + floor <= available + memory held by granted leases) has
## its request plus the floor set aside, and every grant in the pass, light
## requests included, is judged against what is left.
##
## WHY IN-PROCESS, AGAINST THE DAEMON'S OWN `tryPromoteQueued`: the case that
## matters needs two owners (dominant-resource fairness puts one owner's
## light jobs ahead of the other's starved heavy request in the pass), and
## an owner is a uid taken from peer credentials. A test process has one
## uid, and the user-namespace route the multi-user socket tests use is not
## available on every host. So the sessions here are given two peer
## identities directly, and everything after that -- the queue, the order,
## the ledger, the sample, the set-aside -- is the shipped daemon code. The
## end-to-end path through a real `runquotad` (one owner) is
## `tests/integration/t_host_memory_fit_admission.nim`.
##
## THE OTHER STAND-IN: host memory is read from a scratch directory laid
## out as `/proc` (`RUNQUOTA_PROC_ROOT` with `RUNQUOTA_ENDPOINT_SCOPE=private`,
## the daemon's own test hook), so the figures are exact and change on cue.
## The CPU pressure input is pinned to a zero-pressure file in the same
## scratch directory through the daemon's supported `cpuPressureFile`
## override (`--cpu-pressure-file`), so no hold here depends on the shared
## host's load.
##
## Each case names the change that makes it fail.

import std/[os, sequtils, strutils, tables, times, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/host_config
import runquota_daemon/host_administrator
import runquota_daemon/capacity_metrics
import runquota_daemon/untouched_memory
import runquota_ipc

import ../../../tests/support/pinned_cpu_pressure

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  MiB = 1024'u64 * 1024'u64
  alice = 1001'u64
  bob = 1002'u64
  MaxWaitMillis = 50'i64

proc scratch(tag: string): string =
  result = getTempDir() / ("rq-set-aside-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc writeMeminfo(procRoot: string; total, available: uint64) =
  let tmp = procRoot / "meminfo.tmp"
  writeFile(tmp, "MemTotal:       " & $(total div 1024) & " kB\n" &
    "MemFree:        " & $(available div 2048) & " kB\n" &
    "MemAvailable:   " & $(available div 1024) & " kB\n")
  moveFile(tmp, procRoot / "meminfo")

proc userPeer(uid: uint64): PeerIdentity =
  PeerIdentity(kind: peerIdentityUser, processId: 4242'u64, userId: uid,
    groupId: uid)

type SavedEnv = seq[tuple[name: string; present: bool; value: string]]

proc saveEnv(): SavedEnv =
  for name in ["RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_PROC_ROOT"]:
    result.add((name, existsEnv(name), getEnv(name)))

proc restoreEnv(saved: SavedEnv) =
  ## Puts back the two variables `testDaemon` sets, so nothing after this
  ## file's cases (in this process) inherits a private scope or a fake root.
  for entry in saved:
    if entry.present: putEnv(entry.name, entry.value)
    else: delEnv(entry.name)

proc testDaemon(root: string; extraHostConfig = ""): RunQuotaDaemon =
  ## The host memory source, a 64 GiB / 64-CPU ledger far above every
  ## request (so every hold here is the memory rule's, unless a case adds
  ## a pool or a class), a 50 ms starvation bound, and two owners: session
  ## 1 is alice's, session 2 bob's. The caller restores the environment
  ## (`saveEnv` / `restoreEnv`).
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_PROC_ROOT", root / "proc")
  # This process stands for every lease's child (`treesHaveGrown`): 1 TiB
  # resident, more than any reservation here, so no lease has an untouched
  # part.
  let own = root / "proc" / $getCurrentProcessId()
  createDir(own / "task" / $getCurrentProcessId())
  writeFile(own / "status", "Name:\ttest\nPPid:\t1\nVmRSS:\t" &
    $(1024'u64 * 1024'u64 * 1024'u64) & " kB\n")
  writeFile(own / "task" / $getCurrentProcessId() / "children", "")
  writeFile(root / "runquotad.toml", "schema = \"runquota.host-config.v1\"\n" &
    "[memory]\nwarning = \"99\"\ncritical = \"99\"\n" & extraHostConfig)
  var config = defaultDaemonConfig(unixEndpoint(root / "rq.sock"))
  config.cpuSlots = milliCpu(64000)
  config.memoryBytes = bytes(64'u64 * GiB)
  config.builtinCpuSlots = milliCpu(64000)
  config.builtinMemoryBytes = bytes(64'u64 * GiB)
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
  result.sessions[1'u64] = SessionRow(id: sessionId(1'u64), name: "alice",
    peer: userPeer(alice))
  result.sessions[2'u64] = SessionRow(id: sessionId(2'u64), name: "bob",
    peer: userPeer(bob))

proc treesHaveGrown(daemon: var RunQuotaDaemon) =
  ## EVERY GRANTED LEASE'S TREE HAS GROWN TO ITS WHOLE RESERVATION. The
  ## cases here model a lease's use by lowering the sample ("its tree has
  ## grown: 5 GiB stays available"), so a granted lease must not also count
  ## as reserved but not yet used (`untouched_memory`), which a lease that
  ## never reported a child does. Each granted lease is given this test
  ## process as its child (alive for the whole case, so the lost-lease
  ## reaper leaves it alone), whose status under the scratch /proc
  ## (`testDaemon`) shows more resident memory than any reservation here.
  ## The state stays `granted`, which the cases check.
  for id in toSeq(daemon.leases.keys):
    var row = daemon.leases[id]
    if row.state == leaseStateGranted and row.childProcessId == 0'u64:
      row.childProcessId = uint64(getCurrentProcessId())
      daemon.leases[id] = row

proc promote(daemon: var RunQuotaDaemon): seq[uint64] {.discardable.} =
  ## One admission pass, after the trees of the leases granted so far have
  ## grown (`treesHaveGrown`).
  daemon.treesHaveGrown()
  daemon.tryPromoteQueued()

proc offer(daemon: var RunQuotaDaemon; session: uint64;
           memory: uint64; pool = ""; className = "";
           cpuMilli = 1000): uint64 =
  var resources = resourceVector(milliCpu(cpuMilli), bytes(memory))
  if pool.len > 0:
    resources.namedPools.add(namedPoolDemand(pool, 1'u32))
  let lease = daemon.createQueuedLease(sessionId(session),
    daemon.nextLeaseId, "job", "", resources, priorityNormal,
    leasePurposeWork)
  if className.len > 0:
    var row = daemon.leases[lease.id.value]
    row.className = className
    daemon.leases[lease.id.value] = row
  discard daemon.promote()
  lease.id.value

proc state(daemon: RunQuotaDaemon; id: uint64): LeaseLifecycleState =
  daemon.leases[id].state

proc reason(daemon: RunQuotaDaemon; id: uint64): Diagnostic =
  daemon.leases[id].queueDiagnostic

when defined(linux):
  suite "the set-aside of a starved memory-heavy request":
    test "two owners: a starved heavy request keeps leases' memory from the other owner's light stream":
      # Alice holds a 6 GiB lease whose tree has grown (5 GiB stays
      # available); her 8 GiB request needs 10 GiB with the floor, which her
      # lease will give back: curable. Alice holds more than bob, so bob's
      # light jobs come BEFORE her request in every pass. Fails when the
      # set-aside is decided as the pass reaches the starved request (bob's
      # jobs, earlier in the pass, would take the memory first), or not at
      # all.
      let root = scratch("drf")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      # A wide starvation bound here: the five light offers below must all
      # fall inside the lease's one max-wait of cure, also on a loaded host.
      daemon.config.admissionMaxWaitMillis = 500
      let holder = daemon.offer(1, 6'u64 * GiB)
      check daemon.state(holder) == leaseStateGranted
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      let heavy = daemon.offer(1, 8'u64 * GiB)
      check daemon.state(heavy) == leaseStateQueued
      sleep(600)
      var lights: seq[uint64] = @[]
      for _ in 0 ..< 5:
        let light = daemon.offer(2, 256'u64 * MiB)
        lights.add(light)
        check daemon.state(light) == leaseStateQueued
        check daemon.reason(light).message == "waiting on host memory"
        # The reason names what it waits behind: the lease and its size.
        check ("set aside for lease " & $heavy) in daemon.reason(light).detail
        check "10.00 GiB" in daemon.reason(light).detail
      check daemon.state(heavy) == leaseStateQueued
      # Alice's lease ends and its memory comes back.
      daemon.releaseLease(leaseId(holder))
      writeMeminfo(root / "proc", 64'u64 * GiB, 11'u64 * GiB)
      discard daemon.promote()
      check daemon.state(heavy) == leaseStateGranted
      for light in lights:
        check daemon.state(light) == leaseStateGranted
      removeDir(root)

    test "memory used outside RunQuota: nothing set aside, light jobs flow":
      # 9 GiB available and no lease holds memory: the 8 GiB request's
      # shortfall (it needs 10) is outside RunQuota. Fails when it sets
      # memory aside anyway (every light job on the host would stall behind
      # memory no lease will give back).
      let root = scratch("outside")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 9'u64 * GiB)
      var daemon = testDaemon(root)
      let heavy = daemon.offer(1, 8'u64 * GiB)
      check daemon.state(heavy) == leaseStateQueued
      sleep(int(MaxWaitMillis) * 2)
      for _ in 0 ..< 3:
        let light = daemon.offer(2, 256'u64 * MiB)
        check daemon.state(light) == leaseStateGranted
      check daemon.state(heavy) == leaseStateQueued
      removeDir(root)

    proc cured(daemon: var RunQuotaDaemon; root: string; reserved, used,
               available, wanted: uint64; old: bool): bool =
      ## Whether memory is set aside for a starved request of `wanted` GiB
      ## beside one lease of `reserved` that uses `used`: seen in a light
      ## request of the other owner, which then waits.
      let holder = daemon.offer(1, reserved * GiB)
      check daemon.state(holder) == leaseStateGranted
      const pid = 4_100_001'u64 # above the largest pid a kernel gives
      createDir(root / "proc" / $pid / "task" / $pid)
      writeFile(root / "proc" / $pid / "task" / $pid / "children", "")
      writeFile(root / "proc" / $pid / "status",
        "Name:\tx\nPPid:\t1\nVmRSS:\t" & $(used * GiB div 1024) & " kB\n")
      daemon.leases[holder].childProcessId = pid
      if old: daemon.leases[holder].grantedAtMillis -= UntouchedYoungMillis
      writeMeminfo(root / "proc", 64'u64 * GiB, available * GiB)
      let heavy = daemon.offer(1, wanted * GiB)
      check daemon.state(heavy) == leaseStateQueued
      sleep(int(MaxWaitMillis) * 2)
      let light = daemon.offer(2, 256'u64 * MiB)
      daemon.state(light) == leaseStateQueued

    test "a lease cures with what its end really gives back":
      # The first two: 30 GiB available, 34 and the floor wanted. A lease of
      # 16 GiB, held for long, gives back what it uses: at 1 GiB that does not
      # cure the request, so light work goes on; at 12 GiB it does. Fails when
      # it is taken to give back its reservation.
      # The last two: 5 GiB available and 8 and the floor wanted. A young
      # lease of 24 GiB that uses 1 leaves 6 when it ends; one that uses 10
      # leaves 15. Fails when its unused part, larger than what is available,
      # is cut to that before its reservation is added.
      for (reserved, used, available, wanted, old, sets) in [
          (16'u64, 1'u64, 30'u64, 34'u64, true, false),
          (16'u64, 12'u64, 30'u64, 34'u64, true, true),
          (24'u64, 1'u64, 5'u64, 8'u64, false, false),
          (24'u64, 10'u64, 5'u64, 8'u64, false, true)]:
        checkpoint($reserved & " GiB reserved, " & $used & " used")
        let root = scratch("cures")
        let saved = saveEnv()
        defer: restoreEnv(saved)
        createDir(root / "proc")
        writeMeminfo(root / "proc", 64'u64 * GiB, 60'u64 * GiB)
        var daemon = testDaemon(root)
        check daemon.cured(root, reserved, used, available, wanted, old) == sets
        removeDir(root)

    test "not starved: nothing set aside":
      # The same curable shortfall as the first case, before the request has
      # waited max-wait: light jobs are granted, even alice's own, which
      # come after her held request in the order (it is the head). Fails
      # when a held request sets memory aside on arrival or for being the
      # head of the order (the rule this replaced).
      let root = scratch("fresh")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      daemon.config.admissionMaxWaitMillis = 60_000
      let holder = daemon.offer(1, 6'u64 * GiB)
      check daemon.state(holder) == leaseStateGranted
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      let heavy = daemon.offer(1, 8'u64 * GiB)
      check daemon.state(heavy) == leaseStateQueued
      for _ in 0 ..< 3:
        let light = daemon.offer(1, 256'u64 * MiB)
        check daemon.state(light) == leaseStateGranted
      removeDir(root)

    test "two starved requests curable from one lease: only the first is set aside":
      # Alice holds a 6 GiB lease; 5 GiB is available. Two 8 GiB requests
      # (10 GiB each with the floor) are starved. Taken in admission order
      # with a running total, the first fits 5 + 6 = 11, the second does not
      # (20 > 11) and sets nothing aside. Fails when each request is judged
      # alone (both set aside 20 GiB, and block each other).
      let root = scratch("two-starved")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      let holder = daemon.offer(1, 6'u64 * GiB)
      check daemon.state(holder) == leaseStateGranted
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      let first = daemon.offer(1, 8'u64 * GiB)
      let second = daemon.offer(1, 8'u64 * GiB)
      sleep(int(MaxWaitMillis) * 2)
      let light = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(light) == leaseStateQueued
      checkpoint daemon.reason(light).detail
      check ("lease " & $first & " (8.00 GiB)") in daemon.reason(light).detail
      check ("lease " & $second & " ") notin daemon.reason(light).detail
      # The lease ends: 11 GiB available. The first is granted (its own
      # share is not held against it, and nothing else is set aside).
      daemon.releaseLease(leaseId(holder))
      writeMeminfo(root / "proc", 64'u64 * GiB, 11'u64 * GiB)
      discard daemon.promote()
      check daemon.state(first) == leaseStateGranted
      removeDir(root)

    test "light leases granted after the request starved do not make its shortfall curable":
      # 9 GiB available, no lease: the 8 GiB request (10 with the floor) is
      # held by outside memory and sets nothing aside, so light leases are
      # granted beside it. They then hold memory, but were granted after it
      # became starved: 10 <= 9 + 1.25 must not make it curable. Fails when
      # every held lease counts (the fifth light request would wait).
      let root = scratch("probe-a")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 9'u64 * GiB)
      var daemon = testDaemon(root)
      let heavy = daemon.offer(1, 8'u64 * GiB)
      sleep(int(MaxWaitMillis) * 2)
      for i in 0 ..< 6:
        let light = daemon.offer(2, 256'u64 * MiB)
        checkpoint "light " & $i & ": " & daemon.reason(light).detail
        check daemon.state(light) == leaseStateGranted
      check daemon.state(heavy) == leaseStateQueued
      removeDir(root)

    test "a lease cures for one max-wait, then light work flows again":
      # The curing lease may itself wait on light work (make under a lease,
      # whose jobs take top-level leases). It cures for one max-wait from
      # the first pass that counts it; then the light request is granted.
      # Fails when the bound never ends (the curing lease's own jobs would
      # wait forever).
      let root = scratch("lapse")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      let holder = daemon.offer(1, 6'u64 * GiB)
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      let heavy = daemon.offer(1, 8'u64 * GiB)
      sleep(int(MaxWaitMillis) * 2)
      let held = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(held) == leaseStateQueued
      sleep(int(MaxWaitMillis) * 2)
      # The holder's job (a light request) after the lapse: granted, and the
      # queued one with it.
      let job = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(job) == leaseStateGranted
      check daemon.state(held) == leaseStateGranted
      let after = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(after) == leaseStateGranted
      # The holder finishes once its job ran; memory comes back.
      daemon.releaseLease(leaseId(holder))
      writeMeminfo(root / "proc", 64'u64 * GiB, 11'u64 * GiB)
      discard daemon.promote()
      check daemon.state(heavy) == leaseStateGranted
      removeDir(root)

    test "the set-aside does not give a heavy request the oldest's turn":
      # Three urgent grants are counted, so the turn is the oldest's: a light
      # request that waits for a pool. Of the two heavy ones the urgent one
      # is set aside for. Counting the turn among the heavy ones alone sets
      # memory aside for the older, normal one.
      let root = scratch("turn")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 30'u64 * GiB)
      var daemon = testDaemon(root, "\n[pools]\ntoken = 1\n")
      daemon.config.admissionMaxWaitMillis = 60_000
      let key = sessionGroupKey(userPeer(alice), "urgent")
      daemon.sessionGroups[key] = SessionGroupRow(key: key, name: "urgent",
        ownerKnown: true, ownerUid: int64(alice),
        priority: sessionPriorityUrgent, sessions: 1, busySince: 1)
      daemon.sessions[3'u64] = SessionRow(id: sessionId(3'u64),
        name: "alice-urgent", peer: userPeer(alice), groupKey: key)
      let holder = daemon.offer(1, 6'u64 * GiB, pool = "token")
      check daemon.state(holder) == leaseStateGranted
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      let oldest = daemon.offer(1, 256'u64 * MiB, pool = "token")
      let normal = daemon.offer(1, 8'u64 * GiB)
      let urgent = daemon.offer(3, 8'u64 * GiB)
      for id in [oldest, normal, urgent]:
        check daemon.state(id) == leaseStateQueued
        daemon.leases[id].queuedAtMillis -= 70_000
      daemon.urgentRun[ownerKeyOf(userPeer(alice))] = 3'u32
      discard daemon.promote()
      check toSeq(daemon.memoryPass.setAsideFor.keys) == @[urgent]
      removeDir(root)

    test "a request the ledger cannot grant now sets nothing aside":
      # The request waits on a pool held by alice's lease, so the ledger
      # would not grant it (nor could predictive reclaim, which admits CPU
      # alone against a prediction: memory and pools must fit exactly).
      # Its memory shortfall is curable, but it sets nothing aside. Fails
      # when the ledger condition is dropped.
      let root = scratch("ledger")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root, "[pools]\nbig = 1\n")
      let holder = daemon.offer(1, 6'u64 * GiB, pool = "big")
      check daemon.state(holder) == leaseStateGranted
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      let heavy = daemon.offer(1, 8'u64 * GiB, pool = "big")
      sleep(int(MaxWaitMillis) * 2)
      let light = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(light) == leaseStateGranted
      check daemon.state(heavy) == leaseStateQueued
      removeDir(root)

    test "grants within a class reservation are not held by a set-aside":
      # A starved, curable request has memory set aside, so bob's ordinary
      # light request waits; a light request of a class within its own
      # reservation is granted. Fails when the reserved pass judges against
      # the set-aside.
      let root = scratch("class")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root,
        "[reservation.ci]\ncpu-milli = 8000\nmemory-bytes = 8589934592\n")
      let holder = daemon.offer(1, 6'u64 * GiB)
      check daemon.state(holder) == leaseStateGranted
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      discard daemon.offer(1, 8'u64 * GiB)
      sleep(int(MaxWaitMillis) * 2)
      let ordinary = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(ordinary) == leaseStateQueued
      let reserved = daemon.offer(2, 256'u64 * MiB, className = "ci")
      check daemon.state(reserved) == leaseStateGranted
      removeDir(root)

    test "a queued request is refused when a sample shows the total shrank below it":
      # 50 GiB with its floor fits a 64 GiB host and waits for memory; the
      # VM is then shrunk to 32 GiB. The next sample refuses it, as a fresh
      # request of its size would be. Fails when only offers are checked.
      let root = scratch("shrink")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      let big = daemon.offer(1, 50'u64 * GiB)
      check daemon.state(big) == leaseStateQueued
      writeMeminfo(root / "proc", 32'u64 * GiB, 20'u64 * GiB)
      discard daemon.offer(1, 1'u64 * GiB)
      discard daemon.promote()
      check not daemon.leases.hasKey(big)
      var denied = false
      for decision in daemon.pendingDenials.getOrDefault(1'u64):
        if decision.leaseId.value == big:
          denied = true
          check decision.diagnostic.message.startsWith(
            "lease request exceeds host memory")
      check denied
      # Counted as `budget`, one of the four reasons that add up to
      # `total_rejected` (spec, admission counters). Fails when it is counted
      # under any other reason.
      check daemon.admission.rejected[rejectBudget] == 1'u64
      check daemon.admission.totalRejected == 1'u64
      removeDir(root)

    test "a pass started inside another is scheduled, not lost":
      # Nothing re-enters an admission pass today; if something ever does,
      # the inner call must leave a pass to run, so no grant is stranded.
      # Fails when the inner call only logs.
      let root = scratch("reentry")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      daemon.memoryPass.active = true
      let light = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(light) == leaseStateQueued
      check daemon.passRequested
      daemon.memoryPass.active = false
      # The next ordinary pass runs, and then the one that was asked for:
      # two passes. The ordinary one alone would grant the light request
      # too, so the grant is not the evidence; the count is (the requested
      # pass ran, and cleared the request).
      let before = daemon.passesRun
      discard daemon.promote()
      check daemon.state(light) == leaseStateGranted
      check not daemon.passRequested
      check daemon.passesRun == before + 2
      removeDir(root)

    test "set-asides do not chain: a lease cures for one max-wait, whoever waits on it":
      # Three 8 GiB requests wait on one 6 GiB lease (5 GiB available).
      # The first starves and is set aside; bob's light request waits. One
      # max-wait after the lease first cured, the other two are starved too,
      # each with a fresh clock of its own -- but the lease no longer cures,
      # so nothing is set aside and bob's light request is granted. Fails
      # when the bound is per request (B and then C would each hold light
      # work for another max-wait, and so on).
      let root = scratch("chain")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      discard daemon.offer(1, 6'u64 * GiB)
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      discard daemon.offer(1, 8'u64 * GiB)
      sleep(int(MaxWaitMillis) * 2)
      let held = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(held) == leaseStateQueued
      # B and C arrive now and starve one max-wait later, when the lease's
      # own cure has run out.
      discard daemon.offer(1, 8'u64 * GiB)
      discard daemon.offer(1, 8'u64 * GiB)
      sleep(int(MaxWaitMillis) + 20)
      let light = daemon.offer(2, 256'u64 * MiB)
      checkpoint daemon.reason(light).detail
      check daemon.state(light) == leaseStateGranted
      check daemon.state(held) == leaseStateGranted
      removeDir(root)

    test "a stream of heavy arrivals does not hold light work beyond one max-wait":
      # One new 8 GiB request per max-wait, all waiting on the same 6 GiB
      # lease. Bob offers a light request each round. From the first round
      # that is a max-wait past the lease's first cure, every light request
      # is granted. Fails when each arrival restarts the bound (the
      # reviewer's probe: 6 of 6 rounds blocked).
      let root = scratch("stream")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      discard daemon.offer(1, 6'u64 * GiB)
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      var blocked = 0
      var grantedAfterBound = 0
      for round in 0 ..< 6:
        discard daemon.offer(1, 8'u64 * GiB)
        sleep(int(MaxWaitMillis) + 20)
        let light = daemon.offer(2, 256'u64 * MiB)
        if daemon.state(light) == leaseStateGranted:
          if round >= 2: inc grantedAfterBound
        else:
          inc blocked
      checkpoint "blocked " & $blocked & " of 6 rounds"
      check blocked <= 2
      check grantedAfterBound == 4
      removeDir(root)

    test "a request held only by the level sets nothing aside when no release would lower it":
      # 64 GiB, 5 GiB available: 92% in use, above warning (90). A 3 GiB
      # request fits rule 1 exactly (3 + 2 = 5) and is held by the level
      # alone. A 1 GiB lease is all that could be released: 6 GiB available
      # would still be 90.6% in use, warning. So nothing is set aside and
      # light work flows. With a 2 GiB lease (89.1%, below warning) the
      # release would lower the level, and the request is set aside. Fails
      # when the level after release is not checked.
      block small:
        let root = scratch("level-small")
        let saved = saveEnv()
        defer: restoreEnv(saved)
        createDir(root / "proc")
        writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
        var daemon = testDaemon(root,
          "") # warning 99 in testDaemon; the case needs the defaults
        daemon.config.memoryWarningPct = 90.0
        daemon.config.memoryCriticalPct = 95.0
        discard daemon.offer(1, 1'u64 * GiB)
        writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
        let heavy = daemon.offer(1, 3'u64 * GiB)
        check daemon.state(heavy) == leaseStateQueued
        check "level warning" in daemon.reason(heavy).detail
        sleep(int(MaxWaitMillis) * 2)
        let light = daemon.offer(2, 256'u64 * MiB)
        checkpoint daemon.reason(light).detail
        check daemon.state(light) == leaseStateGranted
        removeDir(root)
      block enough:
        let root = scratch("level-enough")
        let saved = saveEnv()
        defer: restoreEnv(saved)
        createDir(root / "proc")
        writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
        var daemon = testDaemon(root, "")
        daemon.config.memoryWarningPct = 90.0
        daemon.config.memoryCriticalPct = 95.0
        discard daemon.offer(1, 2'u64 * GiB)
        writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
        let heavy = daemon.offer(1, 3'u64 * GiB)
        check daemon.state(heavy) == leaseStateQueued
        sleep(int(MaxWaitMillis) * 2)
        let light = daemon.offer(2, 256'u64 * MiB)
        check daemon.state(light) == leaseStateQueued
        removeDir(root)

    test "one floor for the whole set-aside":
      # A 6 GiB lease, 3 GiB available, 9 GiB curable. Two starved 3 GiB
      # requests: with one floor for both, 3 + 3 + 2 = 8 <= 9, so both are
      # set aside; with a floor each, 5 + 5 = 10 > 9 would leave the second
      # out. Fails when the floor is counted per request.
      let root = scratch("one-floor")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      discard daemon.offer(1, 6'u64 * GiB)
      writeMeminfo(root / "proc", 64'u64 * GiB, 3'u64 * GiB)
      let a = daemon.offer(1, 3'u64 * GiB)
      let b = daemon.offer(1, 3'u64 * GiB)
      sleep(int(MaxWaitMillis) * 2)
      let light = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(light) == leaseStateQueued
      checkpoint daemon.reason(light).detail
      check ("lease " & $a & " ") in daemon.reason(light).detail
      check ("lease " & $b & " ") in daemon.reason(light).detail
      removeDir(root)

    test "the budget and the samples read the one root fixed at start":
      # The memory budget (75% of physical memory) is computed in
      # `defaultDaemonConfig`; the samples by the daemon. The environment
      # changes between the two: both must still read the root chosen once.
      # Fails when the daemon reads the environment again at start.
      let root = scratch("one-root")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "a")
      createDir(root / "b")
      writeMeminfo(root / "a", 64'u64 * GiB, 60'u64 * GiB)
      writeMeminfo(root / "b", 128'u64 * GiB, 120'u64 * GiB)
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
      putEnv("RUNQUOTA_PROC_ROOT", root / "a")
      var config = defaultDaemonConfig(unixEndpoint(root / "rq.sock"))
      putEnv("RUNQUOTA_PROC_ROOT", root / "b")
      config.pressureSource = pressureSourceHost
      config.estimateDbPath = root / "estimates.db"
      config.observationDbPath = root / "observations.db"
      config.hostConfigPath = root / "absent.toml"
      config.writeStatsDisabled = true
      config.cpuPressureFile = writeZeroCpuPressure(root)
      config.loadFile = writeZeroLoad(root)
      var daemon = initDaemon(config)
      daemon.sessions[1'u64] = SessionRow(id: sessionId(1'u64),
        name: "alice", peer: userPeer(alice))
      check config.memoryBytes.value == 48'u64 * GiB
      discard daemon.offer(1, 1'u64 * GiB)
      check daemon.lastMemorySample.totalBytes == 64'u64 * GiB
      check daemon.hostMemoryTotalBytes == 64'u64 * GiB
      removeDir(root)

    test "a pass that keeps being requested is given up on, and says so":
      # Bounded so a defect that kept asking cannot spin the daemon; the
      # give-up is counted (and logged). Fails when it is silent.
      let root = scratch("give-up")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      daemon.passRequested = true
      discard daemon.runRequestedPasses(rounds = 0)
      check daemon.passesAbandoned == 1'u64
      # And reported: in `status --json` and the metrics file. Fails when
      # the count stays inside the daemon.
      check "\"admission_passes_abandoned\":1" in
        daemon.statusJson(Viewer(administrator: true))
      check "runquota_host_admission_passes_abandoned_total 1\n" in
        expositionText(capacitySnapshot(daemon.capacityCopy()))
      removeDir(root)

    test "a light request is held by set-asides for one max-wait in all, whatever new leases cure":
      # The reviewer's probe: alice's 6 GiB lease cures (5 GiB available);
      # each round 12 more class `ci` leases of 500 MiB are granted within their
      # reservation (no set-aside holds them) and a new 8 GiB request
      # arrives, starving a round later with the `ci` leases as fresh
      # curing memory. Bob's light request X is held by the first
      # set-aside; one max-wait after that first hold it is judged against
      # the sample alone and granted. Fails when the hold is bounded only
      # per lease (X waits behind lease after lease).
      let root = scratch("chain-new-leases")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root,
        "[reservation.ci]\ncpu-milli = 48000\nmemory-bytes = 25769803776\n")
      discard daemon.offer(1, 6'u64 * GiB)
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      discard daemon.offer(1, 8'u64 * GiB)
      sleep(int(MaxWaitMillis) + 20)
      let x = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(x) == leaseStateQueued
      let firstHeld = epochTime()
      var grantedAfter = -1.0
      # The `ci` leases stay held (released, they would stop curing and end
      # the hold by themselves): each round's dozen are fresh curing memory
      # for the request that starves next.
      for round in 0 ..< 4:
        for _ in 0 ..< 12:
          discard daemon.offer(2, 500'u64 * MiB, className = "ci")
        discard daemon.offer(1, 8'u64 * GiB)
        sleep(int(MaxWaitMillis) + 20)
        discard daemon.promote()
        if grantedAfter < 0.0 and daemon.state(x) == leaseStateGranted:
          grantedAfter = epochTime() - firstHeld
      checkpoint "X granted after " & $grantedAfter & " s"
      # Granted at all (-1 means never), and within about one max-wait: the
      # hold ends after one max-wait, and the first pass after that is the
      # end of the round in which it ends (one round's sleep of slack).
      check grantedAfter > 0.0
      check grantedAfter <= 2.0 * float(MaxWaitMillis + 20) / 1000.0 + 0.25
      removeDir(root)

    test "rule 2 counts the requests already set aside":
      # 64 GiB, 5 GiB available (92% in use, above warning 90); a 2 GiB
      # lease is the curing memory (7 GiB if released: 89%, below). A (2 GiB)
      # and B (1 GiB) both fit rule 1 and are held by the level. A is set
      # aside: the release would bring the level below warning. With A's
      # 2 GiB counted, B's test sees 5 GiB, 92%: B is not set aside. Fails
      # when each request's level test ignores those already set aside.
      let root = scratch("level-count")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      daemon.config.memoryWarningPct = 90.0
      daemon.config.memoryCriticalPct = 95.0
      discard daemon.offer(1, 2'u64 * GiB)
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      let a = daemon.offer(1, 2'u64 * GiB)
      let b = daemon.offer(1, 1'u64 * GiB)
      check daemon.state(a) == leaseStateQueued
      check daemon.state(b) == leaseStateQueued
      sleep(int(MaxWaitMillis) * 2)
      # A pass (a light offer): what it set aside stays readable after it.
      discard daemon.offer(2, 256'u64 * MiB)
      check daemon.memoryPass.setAsideFor.hasKey(a)
      check not daemon.memoryPass.setAsideFor.hasKey(b)
      removeDir(root)

    test "a lease's cure does not start for a request that needs no lease":
      # The 8 GiB request waits on a pool, not on memory, and starves there.
      # When the pool frees, 20 GiB is available: it fits both rules on its
      # own, is set aside and granted in the same pass, and draws on no
      # lease, so alice's 6 GiB lease must not start its max-wait of cure.
      # Fails when every lease a set-aside could count is stamped.
      let root = scratch("no-cure-needed")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root, "[pools]\nbig = 1\n")
      let holder = daemon.offer(1, 6'u64 * GiB)
      let pool = daemon.offer(1, 256'u64 * MiB, pool = "big")
      let heavy = daemon.offer(1, 8'u64 * GiB, pool = "big")
      check daemon.state(heavy) == leaseStateQueued
      sleep(int(MaxWaitMillis) * 2)
      daemon.releaseLease(leaseId(pool))
      discard daemon.promote()
      check daemon.state(heavy) == leaseStateGranted
      # It was a set-aside candidate (starved, and the ledger grants it):
      # the pass recorded it starved and set it aside before granting it.
      check daemon.leases[heavy].starvedRecorded
      check daemon.leases[holder].curedSinceMillis == 0'i64
      removeDir(root)

    test "a set-aside held by the level is on its lease's strength, and ends with its cure":
      # The reviewer's reproduction. 64 GiB, warning 80; alice's 6 GiB
      # lease, then 10.1 GiB available: an 8 GiB request fits rule 1 (10 GiB
      # with the floor) but is held by the level (84% in use). Released, the
      # lease would give 16.1 GiB (75%), so the request is set aside -- on
      # the lease's strength, which starts its one max-wait of cure. A light
      # request finds 0.1 GiB left and waits; one offered several max-waits
      # later is granted at once. Fails when only rule 1 starts a cure (the
      # lease would cure, and hold light work, forever).
      let root = scratch("level-stamp")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      daemon.config.memoryWarningPct = 80.0
      daemon.config.memoryCriticalPct = 95.0
      let holder = daemon.offer(1, 6'u64 * GiB)
      check daemon.state(holder) == leaseStateGranted
      writeMeminfo(root / "proc", 64'u64 * GiB, 10'u64 * GiB + 100'u64 * MiB)
      let heavy = daemon.offer(1, 8'u64 * GiB)
      check daemon.state(heavy) == leaseStateQueued
      sleep(int(MaxWaitMillis) * 2)
      let first = daemon.offer(2, 256'u64 * MiB)
      check daemon.memoryPass.setAsideFor.hasKey(heavy)
      check daemon.state(first) == leaseStateQueued
      check daemon.leases[holder].curedSinceMillis != 0'i64
      sleep(int(MaxWaitMillis) * 4)
      let late = daemon.offer(2, 256'u64 * MiB)
      check daemon.state(late) == leaseStateGranted
      removeDir(root)

    test "a request that fits alone but not after the running total starts its lease's cure":
      # 9 GiB available, alice's 6 GiB lease. A (3 GiB) and B (5 GiB) wait
      # on a pool of two units, held by two light leases, and starve. One
      # unit frees: both are candidates. A fits the sample with the floor
      # (5 <= 9); B fits alone too (7 <= 9) but not after A (3 + 5 + 2 = 10 >
      # 9), so it is set aside on the lease's strength, and the lease's cure
      # starts. Fails when only a request's own need is compared with the
      # sample.
      let root = scratch("running-total-stamp")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root, "[pools]\nbig = 2\n")
      let holder = daemon.offer(1, 6'u64 * GiB)
      let p1 = daemon.offer(1, 256'u64 * MiB, pool = "big")
      discard daemon.offer(1, 256'u64 * MiB, pool = "big")
      writeMeminfo(root / "proc", 64'u64 * GiB, 9'u64 * GiB)
      let a = daemon.offer(1, 3'u64 * GiB, pool = "big")
      let b = daemon.offer(1, 5'u64 * GiB, pool = "big")
      check daemon.state(a) == leaseStateQueued
      check daemon.state(b) == leaseStateQueued
      sleep(int(MaxWaitMillis) * 2)
      # The release runs the pass: B is set aside on the lease's strength
      # (the stamp says so), and A is granted in that same pass.
      daemon.releaseLease(leaseId(p1))
      check daemon.memoryPass.setAsideFor.hasKey(b)
      check daemon.leases[holder].curedSinceMillis != 0'i64
      # A, set aside first, is judged against the shares set aside BEFORE it
      # (none), not against B's later 5 GiB: 3 + 2 <= 9, so it is granted.
      # Fails when a set-aside request is judged against every other share.
      check daemon.state(a) == leaseStateGranted
      removeDir(root)

    test "a light request past its hold says it is judged against the sample alone":
      # The heavy threshold is raised to 8 GiB here, so a 6 GiB request is
      # light. A 9 GiB request is set aside on alice's 6 GiB lease (5 GiB
      # available); the 6 GiB light request X is held. Class `ci` leases
      # granted meanwhile cure a second 9 GiB request that starves a
      # max-wait later, so a set-aside still stands -- but X has been held
      # a full max-wait and is judged against the sample alone, where 5 GiB
      # does not fit it either. Its reason must say so, not name a set-aside
      # of nothing. Fails when the capped reason reads "0.00 GiB set aside".
      let root = scratch("capped-reason")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root,
        "[reservation.ci]\ncpu-milli = 16000\nmemory-bytes = 12884901888\n")
      daemon.config.memoryPressureHeavyBytes = bytes(8'u64 * GiB)
      discard daemon.offer(1, 6'u64 * GiB)
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      discard daemon.offer(1, 9'u64 * GiB)
      sleep(int(MaxWaitMillis) + 20)
      let light = daemon.offer(2, 6'u64 * GiB)
      check daemon.state(light) == leaseStateQueued
      check "set aside for lease" in daemon.reason(light).detail
      # 12 GiB of `ci` leases (1 GiB each, light under the raised threshold).
      for _ in 0 ..< 12:
        discard daemon.offer(2, 1'u64 * GiB, className = "ci")
      discard daemon.offer(1, 9'u64 * GiB)
      sleep(int(MaxWaitMillis) + 20)
      discard daemon.promote()
      check daemon.memoryPass.setAsideBytes > 0'u64
      check daemon.state(light) == leaseStateQueued
      checkpoint daemon.reason(light).detail
      check "judged against the sample alone" in daemon.reason(light).detail
      check "0.00 GiB set aside" notin daemon.reason(light).detail
      removeDir(root)

    proc ruleTwoControl(withB: bool): tuple[stamped: bool; aGranted: bool] =
      ## The reviewer's E3 / E4: warning 80, 14 of 64 GiB available (78% in
      ## use, low), alice's 6 GiB lease; A (and in E3 B), 2 GiB each, wait
      ## on a pool of two units and starve; both units free at once.
      let root = scratch(if withB: "e3" else: "e4")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root, "[pools]\nbig = 2\n")
      daemon.config.memoryWarningPct = 80.0
      daemon.config.memoryCriticalPct = 95.0
      let holder = daemon.offer(1, 6'u64 * GiB)
      let p1 = daemon.offer(1, 256'u64 * MiB, pool = "big")
      let p2 = daemon.offer(1, 256'u64 * MiB, pool = "big")
      writeMeminfo(root / "proc", 64'u64 * GiB, 14'u64 * GiB)
      let a = daemon.offer(1, 2'u64 * GiB, pool = "big")
      if withB:
        discard daemon.offer(1, 2'u64 * GiB, pool = "big")
      sleep(int(MaxWaitMillis) * 2)
      daemon.releaseLease(leaseId(p1))
      daemon.releaseLease(leaseId(p2))
      discard daemon.promote()
      result = (daemon.leases[holder].curedSinceMillis != 0'i64,
        daemon.state(a) == leaseStateGranted)
      removeDir(root)

    test "E3: rule 2 with the earlier shares off the sample needs the lease":
      # A fits both rules alone (4 <= 14; 78% in use). B fits rule 1 after A
      # (6 <= 14), but with A's 2 GiB taken off the sample the level is 81%,
      # warning: B is set aside on the lease's strength, and the lease's
      # cure starts. Fails when the earlier shares are not taken off
      # (under-stamping).
      check ruleTwoControl(withB = true).stamped

    test "E4: a request that fits both rules alone stamps nothing and is granted":
      # A alone: 4 <= 14 and 78% in use. It is set aside without drawing on
      # the lease, and granted; the lease's cure does not start. Fails when
      # the request's own share is taken off as well (over-stamping).
      let control = ruleTwoControl(withB = false)
      check control.aGranted
      check not control.stamped

    test "every lease a set-aside counts starts its cure together":
      # Two 6 GiB leases, 3 GiB available, an 8 GiB request (10 with the
      # floor): neither lease alone covers the shortfall (3 + 6 = 9), both
      # are counted,
      # and both start their one max-wait of cure in the same pass.
      let root = scratch("two-leases")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root)
      let first = daemon.offer(1, 6'u64 * GiB)
      let second = daemon.offer(1, 6'u64 * GiB)
      writeMeminfo(root / "proc", 64'u64 * GiB, 3'u64 * GiB)
      let heavy = daemon.offer(1, 8'u64 * GiB)
      sleep(int(MaxWaitMillis) * 2)
      discard daemon.offer(2, 256'u64 * MiB)
      check daemon.memoryPass.setAsideFor.hasKey(heavy)
      check daemon.leases[first].curedSinceMillis != 0'i64
      check daemon.leases[second].curedSinceMillis ==
        daemon.leases[first].curedSinceMillis
      removeDir(root)

    test "a set-aside request is judged against the set-asides the pass already reached":
      # After the reviewer's reproduction, two owners under fair shares.
      # 64 GiB, 10.1 GiB available, floor 2. Alice holds a 6 GiB lease and a
      # 63-CPU lease (the whole CPU budget with the first); queued: bob's L1
      # (32 CPU, class `ci`, granted within its reservation in the reserved
      # pass), alice's A (3 GiB) and bob's B (5.5 GiB). They starve; the
      # 63-CPU lease ends. Set aside in admission order before the grants,
      # the table is [B, A] (bob holds less). The reserved pass grants L1,
      # which makes bob's share the larger: the ordinary pass reaches A
      # BEFORE B. A fits (3 + 2 <= 10.1) and B has not been reached, so A is
      # granted and B then waits. Fails when A is judged against B's share
      # because B comes first in the table (A waits and B is granted).
      let root = scratch("drf-reached")
      let saved = saveEnv()
      defer: restoreEnv(saved)
      createDir(root / "proc")
      writeMeminfo(root / "proc", 64'u64 * GiB, 20'u64 * GiB)
      var daemon = testDaemon(root,
        "[reservation.ci]\ncpu-milli = 32000\nmemory-bytes = 67108864\n")
      discard daemon.offer(1, 6'u64 * GiB)
      let cpuHog = daemon.offer(1, 256'u64 * MiB, cpuMilli = 63000)
      check daemon.state(cpuHog) == leaseStateGranted
      writeMeminfo(root / "proc", 64'u64 * GiB, 10'u64 * GiB + 100'u64 * MiB)
      let l1 = daemon.offer(2, 1'u64 * MiB, className = "ci",
        cpuMilli = 32000)
      let a = daemon.offer(1, 3'u64 * GiB)
      let b = daemon.offer(2, 5'u64 * GiB + 512'u64 * MiB)
      check daemon.state(l1) == leaseStateQueued
      check daemon.state(a) == leaseStateQueued
      check daemon.state(b) == leaseStateQueued
      sleep(int(MaxWaitMillis) * 2)
      daemon.releaseLease(leaseId(cpuHog))
      check daemon.state(l1) == leaseStateGranted
      check daemon.state(a) == leaseStateGranted
      check daemon.state(b) == leaseStateQueued
      removeDir(root)

when not defined(linux):
  import ../../../tests/support/reasoned_skip
  platformUnavailable(
    "t_host_memory_set_aside", "Linux",
    "host memory is read from a scratch directory laid out as /proc (RUNQUOTA_PROC_ROOT), the Linux reader's test hook")
