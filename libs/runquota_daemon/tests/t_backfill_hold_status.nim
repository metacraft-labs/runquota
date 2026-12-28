## Another owner's held request is shown by its number and figures only.
##
## `status --json`'s `backfill_hold` names the request the `starvation` rule
## holds for. Its stats key and session group are identifying details of its
## owner, so a viewer who is not that owner (nor a host administrator) sees
## `other_owner` instead (`host_administrator.sees`), as for another owner's
## session group; and the queue diagnostic of a request waiting behind it
## names the held request's number and nothing else of it.
##
## WHY IN-PROCESS, against the daemon's own `tryPromoteQueued` and
## `backfillHoldJson`: a real daemon would need a second account to show
## another owner. Host memory is read from a scratch `/proc`
## (`RUNQUOTA_PROC_ROOT`), and the CPU pressure input is pinned to zero, as in
## `t_starvation_hold_backfills_within_its_room`.
##
## THE FIGURES: 4096 MiB. Owner 2024 holds 1500 MiB; owner 1012, holding
## nothing, asks 3000 MiB (held: room 1096 MiB). The owner holding less is
## served first (the default share between users), so 1012's request is
## reached, and held, before 2024's next one: 1500 MiB, which fits the free
## 2596 MiB but not the room. Mutation: `backfillHoldJson` without the
## viewer's check shows the key to owner 2024 and turns the first check red.

import std/[options, os, strutils, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/host_administrator
import runquota_daemon/host_config
import runquota_ipc
import runquota_protocol

import ../../../tests/support/pinned_cpu_pressure

const
  MiB = 1024'u64 * 1024'u64
  Owner = 1012'u64
  Other = 2024'u64
  MaxWaitMillis = 50'i64
  HeldKey = "held-owner/large-step"

proc scratch(tag: string): string =
  result = getTempDir() / ("rq-holdstatus-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc writeMeminfo(procRoot: string; total, available: uint64) =
  let tmp = procRoot / "meminfo.tmp"
  writeFile(tmp, "MemTotal:       " & $(total div 1024) & " kB\n" &
    "MemFree:        " & $(available div 2048) & " kB\n" &
    "MemAvailable:   " & $(available div 1024) & " kB\n")
  moveFile(tmp, procRoot / "meminfo")

proc peer(uid: uint64): PeerIdentity =
  PeerIdentity(kind: peerIdentityUser, processId: 4242'u64, userId: uid,
    groupId: uid)

proc testDaemon(root: string): RunQuotaDaemon =
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_PROC_ROOT", root / "proc")
  writeFile(root / "runquotad.toml", "schema = \"runquota.host-config.v1\"\n" &
    "[memory]\nwarning = \"99\"\ncritical = \"99\"\n")
  var config = defaultDaemonConfig(unixEndpoint(root / "rq.sock"))
  config.cpuSlots = milliCpu(4000)
  config.memoryBytes = bytes(4096'u64 * MiB)
  config.builtinCpuSlots = milliCpu(4000)
  config.builtinMemoryBytes = bytes(4096'u64 * MiB)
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
  result.sessions[1] = SessionRow(id: sessionId(1), name: "s1",
    peer: peer(Owner))
  result.sessions[2] = SessionRow(id: sessionId(2), name: "s2",
    peer: peer(Owner))
  result.sessions[3] = SessionRow(id: sessionId(3), name: "s3",
    peer: peer(Other))

proc request(daemon: var RunQuotaDaemon; session: uint64; key: string;
             memory: uint64): uint64 =
  let lease = daemon.createQueuedLease(sessionId(session),
    daemon.nextLeaseId, "run sh", key,
    resourceVector(milliCpu(500), bytes(memory)), priorityNormal,
    leasePurposeWork)
  discard daemon.tryPromoteQueued()
  lease.id.value

when defined(linux):
  suite "another owner's held request":
    test "is shown by its number and figures only":
      let root = scratch("other")
      createDir(root / "proc")
      writeMeminfo(root / "proc", 16384'u64 * MiB, 12288'u64 * MiB)
      var daemon = testDaemon(root)
      let holder = daemon.request(3, "other-owner/holder", 1500'u64 * MiB)
      check daemon.leases[holder].state == leaseStateGranted
      let big = daemon.request(1, HeldKey, 3000'u64 * MiB)
      check daemon.leases[big].state == leaseStateQueued
      sleep(int(MaxWaitMillis) * 3)
      let behind = daemon.request(3, "other-owner/step", 1500'u64 * MiB)
      for _ in 0 ..< 3:
        sleep(int(MaxWaitMillis))
        discard daemon.tryPromoteQueued()
      check daemon.backfillHeldId == big
      check daemon.leases[behind].state == leaseStateQueued
      let forOther = daemon.backfillHoldJson(
        Viewer(owner: some(int64(Other)), administrator: false))
      checkpoint "other owner: " & forOther
      check HeldKey notin forOther
      check "\"other_owner\":true" in forOther
      check "\"stats_key\"" notin forOther
      check "\"session_group\"" notin forOther
      check "\"lease_id\":" & $big in forOther
      check "\"memory_bytes\":" & $(3000'u64 * MiB) in forOther
      let forOwner = daemon.backfillHoldJson(
        Viewer(owner: some(int64(Owner)), administrator: false))
      checkpoint "owner: " & forOwner
      check "\"stats_key\":\"" & HeldKey & "\"" in forOwner
      check "other_owner" notin forOwner
      let text = daemon.leases[behind].queueDiagnostic.detail
      checkpoint "behind: " & text
      check "fits, but room is being kept for request " & $big in text
      check HeldKey notin text
      check "held-owner" notin text
      removeDir(root)
