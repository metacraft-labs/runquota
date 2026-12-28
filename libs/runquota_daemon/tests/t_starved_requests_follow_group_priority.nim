## Group priority counts among starved requests, within a bound, and never
## moves a request that is already held.
##
## THE DEFECT. Once two requests had both waited past `admission.max-wait`,
## only their arrival ordered them. On a busy host whose queue is hours long
## every waiting request is past a two-minute bound, so a group's priority
## had no effect at all.
##
## THE RULE. A starved request counts as having waited 30 minutes longer per
## level its group's priority is above another's. So a higher priority goes
## first, but never past a request that has waited more than that lead
## longer. `urgent` goes before every other level, and every fourth grant is
## then the oldest waiting request's. The request capacity is being
## collected for (the held request) keeps its place until it is granted or
## leaves the queue.
##
## WHY IN-PROCESS, against the daemon's own `tryPromoteQueued`, as
## `t_starvation_hold_backfills_within_its_room` does: the rule is about waits
## of many minutes, so the queue times are written into the lease rows
## instead of slept through. NO MOCKS otherwise: a real daemon state and its
## real pass. Host memory is read from a scratch `/proc`, and CPU pressure is
## pinned to zero, so nothing here depends on the machine running it.
##
## Mutations: ordering starved requests by arrival alone turns (i) red;
## ordering them by priority alone turns (ii) red; letting a newly starved
## request go before the held one turns (iii) red; forgetting between two
## passes how many urgent requests went ahead turns (v) red.

import std/[os, tables, unittest]

import runquota_admission
import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/host_config
import runquota_ipc
import runquota_protocol

import ../../../tests/support/pinned_cpu_pressure

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  MinuteMillis = 60_000'i64
  Owner = 1012'u64
  Budget = 100'u64 * GiB
  NormalSession = 1'u64
  HighSession = 2'u64
  UrgentSession = 3'u64

proc peer(): PeerIdentity =
  PeerIdentity(kind: peerIdentityUser, processId: 4242'u64, userId: Owner,
    groupId: Owner)

proc testDaemon(tag: string): tuple[daemon: RunQuotaDaemon; root: string] =
  let root = getTempDir() / ("rq-starvedprio-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(root)
  createDir(root / "proc")
  writeFile(root / "proc" / "meminfo", "MemTotal:       134217728 kB\n" &
    "MemFree:        62914560 kB\nMemAvailable:   125829120 kB\n")
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_PROC_ROOT", root / "proc")
  writeFile(root / "runquotad.toml", "schema = \"runquota.host-config.v1\"\n" &
    "[memory]\nwarning = \"99\"\ncritical = \"99\"\n")
  var config = defaultDaemonConfig(unixEndpoint(root / "rq.sock"))
  config.cpuSlots = milliCpu(32000)
  config.memoryBytes = bytes(Budget)
  config.builtinCpuSlots = milliCpu(32000)
  config.builtinMemoryBytes = bytes(Budget)
  config.pressureSource = pressureSourceHost
  config.estimateDbPath = root / "estimates.db"
  config.observationDbPath = root / "observations.db"
  config.hostConfigPath = root / "runquotad.toml"
  config.writeStatsDisabled = true
  config.cpuPressureFile = writeZeroCpuPressure(root)
  config.loadFile = writeZeroLoad(root)
  config.resolveBudget(readHostConfig(config.hostConfigPath))
  config.admissionMaxWaitMillis = 2 * MinuteMillis
  result = (initDaemon(config), root)
  # One owner, three session groups that differ in priority alone.
  for (id, name, priority) in [
      (NormalSession, "normal", sessionPriorityNormal),
      (HighSession, "high", sessionPriorityHigh),
      (UrgentSession, "urgent", sessionPriorityUrgent)]:
    let key = sessionGroupKey(peer(), name)
    result.daemon.sessionGroups[key] = SessionGroupRow(key: key, name: name,
      ownerKnown: true, ownerUid: int64(Owner), priority: priority,
      sessions: 1, busySince: id)
    result.daemon.sessions[id] = SessionRow(id: sessionId(id), name: name,
      peer: peer(), groupKey: key)

proc request(daemon: var RunQuotaDaemon; session, memory: uint64;
             waitedMinutes = 0'i64): uint64 =
  ## A queued request that has already waited `waitedMinutes`. It runs no
  ## pass; the test does.
  let lease = daemon.createQueuedLease(sessionId(session), daemon.nextLeaseId,
    "run sh", "key-" & $daemon.nextLeaseId.uint64,
    resourceVector(milliCpu(1000), bytes(memory)), priorityNormal,
    leasePurposeWork)
  result = lease.id.value
  daemon.leases[result].queuedAtMillis =
    monoMillis() - waitedMinutes * MinuteMillis

proc state(daemon: RunQuotaDaemon; id: uint64): LeaseLifecycleState =
  daemon.leases[id].state

when defined(linux):
  suite "starved requests and group priority":
    test "the higher priority goes first among starved requests (i)":
      var (daemon, root) = testDaemon("first")
      let holder = daemon.request(NormalSession, 90'u64 * GiB)
      discard daemon.tryPromoteQueued()
      check daemon.state(holder) == leaseStateGranted
      let normal = daemon.request(NormalSession, 60'u64 * GiB, 20)
      let high = daemon.request(HighSession, 60'u64 * GiB, 5)
      daemon.releaseLease(daemon.leases[holder].id)
      discard daemon.tryPromoteQueued()
      check daemon.state(high) == leaseStateGranted
      check daemon.state(normal) == leaseStateQueued
      removeDir(root)

    test "a request that waited more than the lead longer goes first (ii)":
      var (daemon, root) = testDaemon("bound")
      let holder = daemon.request(NormalSession, 90'u64 * GiB)
      discard daemon.tryPromoteQueued()
      let normal = daemon.request(NormalSession, 60'u64 * GiB, 40)
      let high = daemon.request(HighSession, 60'u64 * GiB, 5)
      daemon.releaseLease(daemon.leases[holder].id)
      discard daemon.tryPromoteQueued()
      check daemon.state(normal) == leaseStateGranted
      check daemon.state(high) == leaseStateQueued
      removeDir(root)

    test "the held request keeps its hold and what it collected (iii)":
      # 10 GiB is free when the hold begins; a 40 GiB lease then ends. The
      # 50 GiB now free would fit the high-priority request, but it is being
      # collected for the held one.
      var (daemon, root) = testDaemon("hold")
      let holder = daemon.request(NormalSession, 50'u64 * GiB)
      let ending = daemon.request(NormalSession, 40'u64 * GiB)
      discard daemon.tryPromoteQueued()
      check daemon.state(ending) == leaseStateGranted
      let held = daemon.request(NormalSession, 60'u64 * GiB, 20)
      discard daemon.tryPromoteQueued()
      check daemon.backfillHeldId == held
      let allowance = daemon.backfillAllowanceMemory
      check allowance == 10'u64 * GiB
      let high = daemon.request(HighSession, 45'u64 * GiB, 5)
      daemon.releaseLease(daemon.leases[ending].id)
      discard daemon.tryPromoteQueued()
      check daemon.state(high) == leaseStateQueued
      check daemon.backfillHeldId == held
      check daemon.backfillAllowanceMemory == allowance
      daemon.releaseLease(daemon.leases[holder].id)
      discard daemon.tryPromoteQueued()
      check daemon.state(held) == leaseStateGranted
      check daemon.state(high) == leaseStateQueued
      # The hold is over; the high-priority request is next.
      check daemon.backfillHeldId == high
      removeDir(root)

    test "the end of a hold hands over to the higher priority waiting (iv)":
      # A NORMAL request is held and has collected 40 GiB; a HIGH and an
      # older NORMAL request wait behind it. However the hold ends, the HIGH
      # one is next: at once when what was collected fits it, otherwise as
      # the held request with a hold of its own.
      for cancelled in [false, true]:
        checkpoint(if cancelled: "held request cancelled" else: "granted")
        var (daemon, root) = testDaemon("end-" & $cancelled)
        let holder = daemon.request(NormalSession, 50'u64 * GiB)
        let ending = daemon.request(NormalSession, 40'u64 * GiB)
        discard daemon.tryPromoteQueued()
        let held = daemon.request(NormalSession, 60'u64 * GiB, 20)
        discard daemon.tryPromoteQueued()
        check daemon.backfillHeldId == held
        let high = daemon.request(HighSession, 45'u64 * GiB, 5)
        let older = daemon.request(NormalSession, 45'u64 * GiB, 19)
        daemon.releaseLease(daemon.leases[ending].id)
        discard daemon.tryPromoteQueued()
        check daemon.state(high) == leaseStateQueued
        check daemon.state(older) == leaseStateQueued
        if cancelled:
          # 50 GiB is free and nobody is held for: the HIGH request fits.
          daemon.releaseLease(daemon.leases[held].id)
          discard daemon.tryPromoteQueued()
          check daemon.state(high) == leaseStateGranted
          check daemon.backfillHeldId == older
          # The new hold's allowance is its own: what is free now, 5 GiB.
          check daemon.backfillAllowanceMemory <= 5'u64 * GiB
        else:
          daemon.releaseLease(daemon.leases[holder].id)
          discard daemon.tryPromoteQueued()
          check daemon.state(held) == leaseStateGranted
          check daemon.state(high) == leaseStateQueued
          check daemon.backfillHeldId == high
          check daemon.backfillAllowanceMemory <= 40'u64 * GiB
          daemon.releaseLease(daemon.leases[held].id)
          discard daemon.tryPromoteQueued()
          check daemon.state(high) == leaseStateGranted
        check daemon.state(older) == (if cancelled: leaseStateQueued
          else: leaseStateGranted)
        removeDir(root)

    test "urgent goes first, and every fourth grant is the oldest's (v)":
      # Room for one request at a time, so each grant is a pass of its own
      # and the count has to outlive it. Two normal requests, waiting for
      # hours, and seven urgent ones.
      var (daemon, root) = testDaemon("fourth")
      let holder = daemon.request(NormalSession, 90'u64 * GiB)
      discard daemon.tryPromoteQueued()
      var names = initTable[uint64, string]()
      for (name, waited) in [("old1", 600'i64), ("old2", 500'i64)]:
        names[daemon.request(NormalSession, 60'u64 * GiB, waited)] = name
      for i in 1 .. 7:
        names[daemon.request(UrgentSession, 60'u64 * GiB, 5)] = "u" & $i
      var running = holder
      var granted: seq[string]
      for _ in 1 .. names.len:
        daemon.releaseLease(daemon.leases[running].id)
        discard daemon.tryPromoteQueued()
        # A release may grant by itself, so the lease table is asked.
        var active: seq[uint64]
        for id, lease in daemon.leases.pairs:
          if lease.state == leaseStateGranted:
            active.add(id)
        check active.len == 1
        if active.len != 1 or active[0] notin names: break
        running = active[0]
        granted.add(names[running])
      check granted == @["u1", "u2", "u3", "old1", "u4", "u5", "u6", "old2",
        "u7"]
      removeDir(root)

    test "a class reservation's pass counts urgent grants on its own (vi)":
      # The ordinary pass owes the oldest a turn; the reserved pass, which has
      # an oldest of its own, does not. Handing it the ordinary count grants
      # the normal request first. When nothing reserved waits, its count ends.
      var (daemon, root) = testDaemon("reserved")
      var ci = newClassReservation()
      ci.memoryBytes = 60'u64 * GiB
      ci.cpuMilli = 8000
      daemon.config.reservations["ci"] = ci
      let owner = ownerKeyOf(peer())
      daemon.urgentRun[owner] = UrgentStartsInARow
      proc ciRequest(daemon: var RunQuotaDaemon; session: uint64;
                     waited: int64): uint64 =
        result = daemon.request(session, 60'u64 * GiB, waited)
        daemon.leases[result].className = "ci"
      let normal = daemon.ciRequest(NormalSession, 20)
      let urgent = daemon.ciRequest(UrgentSession, 5)
      discard daemon.tryPromoteQueued()
      check daemon.state(urgent) == leaseStateGranted
      check daemon.state(normal) == leaseStateQueued
      check daemon.urgentRunReserved.getOrDefault(owner) == 1'u32
      daemon.releaseLease(daemon.leases[normal].id)
      discard daemon.tryPromoteQueued()
      check daemon.urgentRunReserved.len == 0
      removeDir(root)
