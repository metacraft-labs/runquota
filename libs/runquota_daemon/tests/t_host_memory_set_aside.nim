## The memory-heavy grant rule's set-aside, decided by the daemon's own
## admission pass (reprobuild-pm `spec/Build-Engine-And-Scheduler.md`
## § "Memory pressure feedback", *Starvation and requests that cannot fit*):
## before the grants of a pass, every queued memory-heavy request that is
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
##
## Each case names the change that makes it fail.

import std/[os, strutils, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/host_config
import runquota_ipc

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

type SavedEnv = seq[tuple[name: string, present: bool, value: string]]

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
  let host = readHostConfig(config.hostConfigPath)
  config.resolveBudget(host)
  config.admissionMaxWaitMillis = MaxWaitMillis
  result = initDaemon(config)
  result.sessions[1'u64] = SessionRow(id: sessionId(1'u64), name: "alice",
    peer: userPeer(alice))
  result.sessions[2'u64] = SessionRow(id: sessionId(2'u64), name: "bob",
    peer: userPeer(bob))

proc offer(daemon: var RunQuotaDaemon; session: uint64;
           memory: uint64; pool = ""; className = ""): uint64 =
  var resources = resourceVector(milliCpu(1000), bytes(memory))
  if pool.len > 0:
    resources.namedPools.add(namedPoolDemand(pool, 1'u32))
  let lease = daemon.createQueuedLease(sessionId(session),
    daemon.nextLeaseId, "job", "", resources, priorityNormal,
    leasePurposeWork)
  if className.len > 0:
    var row = daemon.leases[lease.id.value]
    row.className = className
    daemon.leases[lease.id.value] = row
  discard daemon.tryPromoteQueued()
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
      let holder = daemon.offer(1, 6'u64 * GiB)
      check daemon.state(holder) == leaseStateGranted
      writeMeminfo(root / "proc", 64'u64 * GiB, 5'u64 * GiB)
      let heavy = daemon.offer(1, 8'u64 * GiB)
      check daemon.state(heavy) == leaseStateQueued
      sleep(int(MaxWaitMillis) * 2)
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
      discard daemon.tryPromoteQueued()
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
      check ("lease " & $first & " (10.00 GiB)") in daemon.reason(light).detail
      check ("lease " & $second & " ") notin daemon.reason(light).detail
      # The lease ends: 11 GiB available. The first is granted (its own
      # share is not held against it, and nothing else is set aside).
      daemon.releaseLease(leaseId(holder))
      writeMeminfo(root / "proc", 64'u64 * GiB, 11'u64 * GiB)
      discard daemon.tryPromoteQueued()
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

    test "a set-aside lapses after another max-wait, and light work flows again":
      # The curing lease may itself wait on light work (make under a lease,
      # whose jobs take top-level leases). The set-aside stands for one more
      # max-wait; then it lapses, the light request is granted, and the
      # request sets nothing aside again. Fails when a set-aside never
      # lapses (the curing lease's own jobs would wait forever).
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
      discard daemon.tryPromoteQueued()
      check daemon.state(heavy) == leaseStateGranted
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
      discard daemon.tryPromoteQueued()
      check not daemon.leases.hasKey(big)
      var denied = false
      for decision in daemon.pendingDenials.getOrDefault(1'u64):
        if decision.leaseId.value == big:
          denied = true
          check decision.diagnostic.message.startsWith(
            "lease request exceeds host memory")
      check denied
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
      discard daemon.runRequestedPasses()
      check daemon.state(light) == leaseStateGranted
      check not daemon.passRequested
      removeDir(root)
