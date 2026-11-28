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

proc testDaemon(root: string): RunQuotaDaemon =
  ## The host memory source, a 64 GiB / 64-CPU ledger far above every
  ## request (so every hold here is the memory rule's), a 50 ms starvation
  ## bound, and two owners: session 1 is alice's, session 2 bob's.
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_PROC_ROOT", root / "proc")
  writeFile(root / "runquotad.toml", "schema = \"runquota.host-config.v1\"\n" &
    "[memory]\nwarning = \"99\"\ncritical = \"99\"\n")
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
           memory: uint64): uint64 =
  let lease = daemon.createQueuedLease(sessionId(session),
    daemon.nextLeaseId, "job", "", resourceVector(milliCpu(1000),
    bytes(memory)), priorityNormal, leasePurposeWork)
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
