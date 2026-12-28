## `admission.small-jobs-pass`: a small job known to be short may be granted
## past a starved request that does not fit, beyond the hold's backfill
## limits, and never keeps that request from its turn.
##
## THE SHAPE, from a shared build host: a request for 24 GiB was held for half
## an hour with 12.5 GiB and 17 CPUs free. All of it was collected for it, so
## requests of a few GiB behind it waited as well. Here the budget is 32 GiB
## and 16 CPUs, two holders have 14 GiB each, the held request wants 24 GiB,
## and one more lease ends DURING the hold: what it frees is collected.
##
## WHAT IS GUARDED, each with the mutation that turns it red:
## 1. A small, short job passes with the switch on and waits with it off.
##    Mutation: the switch ignored.
## 2. Too wide, too large, too long, seen too seldom, and a job with no
##    record at all wait. Mutations: each limit dropped.
## 3. OVERLAPPING SMALL JOBS END: once the held request would fit without
##    the ones already granted, a further one starts only if it leaves the
##    held request room, together with those started since. Mutations: no
##    guard; each new job judged alone; an ordinary backfilled lease, which
##    may run for hours, counted as ending; the turn noticed only when a
##    small job asks; a turn forgotten when the hold moves; an overrunning
##    small job still counted as ending.
## 4. A ranged request that passes gets its minimum. Mutation: the grant
##    widened from free capacity. One whose memory grows with its width
##    waits. Mutation: that condition dropped.
## 5. None passes while the disk's I/O pressure is at 30% or more, or is not
##    known. Mutations: no such condition; the gate's own state in its place.
## 6. Small jobs do not change which user's large request goes first, also
##    when a hold ends or moves; behind the hold they count towards their
##    user's share. Mutations: counted from the start; never counted.
##
## NO MOCKS: a real `RunQuotaDaemon` built by `initDaemon`, driven through its
## own procedures. Host memory is not read (no pressure source), so no case
## depends on the machine it runs on.

import std/[json, os, sets, strutils, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/[child_identity, cpu_shape]
import runquota_ipc
import runquota_protocol

import ../../../tests/support/pinned_cpu_pressure

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  MaxWaitMillis = 60_000'i64
  Minute = 60_000'u64
  Short = "short-job"

proc writeIoPressure(root: string; some: int) =
  ## The kernel's own PSI format
  ## (https://docs.kernel.org/accounting/psi.html).
  writeFile(root / "io-pressure", "some avg10=" & $some &
    ".00 avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")

proc testDaemon(tag: string; smallJobs = true; memory = 32'u64 * GiB;
                cpu = 16_000'u32): RunQuotaDaemon =
  let root = getTempDir() / ("rq-small-" & tag & "-" & $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  var config = defaultDaemonConfig(unixEndpoint(root / "rq.sock"))
  config.cpuSlots = milliCpu(cpu)
  config.memoryBytes = bytes(memory)
  config.pressureSource = pressureSourceUnavailable
  config.estimateDbPath = root / "estimates.db"
  config.observationDbPath = root / "observations.db"
  config.writeStatsDisabled = true
  config.cpuPressureFile = writeZeroCpuPressure(root)
  config.loadFile = writeZeroLoad(root)
  config.admissionMaxWaitMillis = MaxWaitMillis
  config.smallJobsPass = smallJobs
  config.ioPressureFile = root / "io-pressure"
  config.ioPressureOn = true
  writeIoPressure(root, 0)
  result = initDaemon(config)
  result.sessions[1] = SessionRow(id: sessionId(1), name: "s")

proc remember(daemon: var RunQuotaDaemon; key: string; millis: uint64;
              runs = SmallJobKnownRuns; width = 2000'u32;
              succeeded = true) =
  ## `runs` runs of `key` that took `millis`, successful unless said
  ## otherwise and each contended, as most runs on a busy host are.
  let scoped = estimateTableKey(daemon.sessions[1].sessionScope(), key)
  var estimate = daemon.cpuEstimates.getOrDefault(scoped)
  for _ in 1 .. runs:
    estimate.fold(FinishTotals(known: true, cpuUserMicros: 1_000_000,
      durationMillis: millis), CpuProfile(), width, cvContended,
      representative = succeeded)
  daemon.cpuEstimates[scoped] = estimate

proc asUser(user = 1000'u64): PeerIdentity =
  PeerIdentity(kind: peerIdentityUser, userId: user, groupId: user)

proc ask(daemon: var RunQuotaDaemon; key: string; cpu: uint32;
         memory: uint64; user = 1000'u64; limit = 0'u64): uint64 =
  let lease = daemon.createQueuedLease(sessionId(1), daemon.nextLeaseId, "t",
    key, resourceVector(milliCpu(cpu), bytes(memory)), priorityNormal,
    leasePurposeWork)
  # A stated peak: no request here waits for room for a first run's cap.
  daemon.leases[lease.id.value].expectedMemoryBytes = memory
  daemon.leases[lease.id.value].peer = asUser(user)
  daemon.leases[lease.id.value].timeLimitMillis = limit
  discard daemon.tryPromoteQueued()
  lease.id.value

proc granted(daemon: RunQuotaDaemon; id: uint64): bool =
  daemon.leases[id].state == leaseStateGranted

proc finish(daemon: var RunQuotaDaemon; id: uint64) =
  daemon.releaseLease(leaseId(id))
  discard daemon.tryPromoteQueued()

type Held = tuple[first, second, big: uint64]

proc hold(daemon: var RunQuotaDaemon): Held =
  ## Two holders of 14 GiB, a lease of 4 GiB beside them, and a held request
  ## for 24 GiB; the 4 GiB end during the hold, so they are collected.
  result.first = daemon.ask("holder", 1000, 14'u64 * GiB)
  result.second = daemon.ask("holder", 1000, 14'u64 * GiB)
  let filler = daemon.ask("filler", 1000, 4'u64 * GiB)
  result.big = daemon.ask("big", 2000, 24'u64 * GiB)
  daemon.leases[result.big].queuedAtMillis -= 2 * MaxWaitMillis
  discard daemon.tryPromoteQueued()
  doAssert daemon.backfillHeldId == result.big
  daemon.finish(filler)
  doAssert not daemon.granted(result.big)

proc readAgain(daemon: var RunQuotaDaemon) =
  ## The next look at the I/O pressure reads the file, and not only once the
  ## last reading is 500 ms old.
  daemon.ioPressure.lastReadMillis -= 60_000

suite "small jobs past a held request":
  test "a small, short job passes with the switch on, and waits with it off":
    for on in [true, false]:
      checkpoint("switch " & $on)
      var daemon = testDaemon("switch", smallJobs = on)
      daemon.remember(Short, 9 * Minute)
      let held = daemon.hold()
      let small = daemon.ask(Short, 2000, 2'u64 * GiB)
      check daemon.granted(small) == on
      check not daemon.granted(held.big)

  test "a job over any one limit, or not known to be short, waits":
    var daemon = testDaemon("limits")
    daemon.remember(Short, 9 * Minute)
    daemon.remember("long", 11 * Minute)
    daemon.remember("once-long", 1 * Minute, runs = 5)
    daemon.remember("once-long", 11 * Minute, runs = 1)
    daemon.remember("seldom", 1 * Minute, runs = SmallJobKnownRuns - 1)
    daemon.remember("wider-runs", 1 * Minute, width = 4000)
    daemon.remember("long-when-wide", 1 * Minute)
    daemon.remember("long-when-wide", 11 * Minute, runs = 1, width = 4000)
    daemon.remember("stopped-late", 1 * Minute)
    daemon.remember("stopped-late", 11 * Minute, runs = 1, succeeded = false)
    daemon.remember("only-failed", 1 * Minute, runs = 5, succeeded = false)
    let held = daemon.hold()
    for (key, cpu) in {"long": 2000'u32, "once-long": 2000'u32,
        "long-when-wide": 2000'u32, "stopped-late": 2000'u32,
        "only-failed": 2000'u32,
        "seldom": 2000'u32, "wider-runs": 2000'u32, "never-seen": 2000'u32,
        "": 2000'u32, Short: SmallJobCpuMilli + 1000'u32}:
      checkpoint(key & " " & $cpu)
      check not daemon.granted(daemon.ask(key, cpu, 1'u64 * GiB))
    # Control: the same host still lets the job that meets them all pass.
    check daemon.granted(daemon.ask(Short, 2000, 1'u64 * GiB))
    check not daemon.granted(held.big)

  test "a job over 8 GiB waits where one of 8 GiB passes":
    for (memory, passes) in [(SmallJobMemoryBytes, true),
        (SmallJobMemoryBytes + 1'u64, false)]:
      checkpoint($memory)
      var daemon = testDaemon("memory")
      daemon.remember(Short, 1 * Minute)
      # 20 GiB held and 12 free, 4 of them freed during the hold.
      let holder = daemon.ask("holder", 1000, 20'u64 * GiB)
      let filler = daemon.ask("filler", 1000, 12'u64 * GiB)
      let big = daemon.ask("big", 2000, 24'u64 * GiB)
      daemon.leases[big].queuedAtMillis -= 2 * MaxWaitMillis
      discard daemon.tryPromoteQueued()
      daemon.finish(filler)
      check daemon.granted(daemon.ask(Short, 2000, memory)) == passes
      check daemon.granted(holder)
      check not daemon.granted(big)

  test "overlapping small jobs do not keep the held request from its turn":
    var daemon = testDaemon("overlap")
    daemon.remember(Short, 5 * Minute)
    let held = daemon.hold()
    let first = daemon.ask(Short, 2000, 2'u64 * GiB)
    let second = daemon.ask(Short, 2000, 2'u64 * GiB)
    check daemon.granted(first)
    check daemon.granted(second)
    # Both holders end: 28 GiB are free and it needs 24, so it starts.
    daemon.finish(held.first)
    check not daemon.granted(held.big)
    # 18 GiB held, 14 free: the holder is still what it waits for.
    let third = daemon.ask(Short, 2000, 8'u64 * GiB)
    check daemon.granted(third)
    daemon.finish(held.second)
    # 12 GiB held, all by small jobs: its turn has come, and it needs all but
    # 8 GiB. One more of 6 GiB leaves it that; a second would not, although
    # it alone would.
    check not daemon.granted(held.big)
    let fourth = daemon.ask(Short, 2000, 6'u64 * GiB)
    check daemon.granted(fourth)
    let fifth = daemon.ask(Short, 2000, 6'u64 * GiB)
    check not daemon.granted(fifth)
    # Small jobs that end do not open the way for the next one either.
    daemon.finish(first)
    check not daemon.granted(fifth)
    daemon.finish(third)
    # 2 and 6 GiB are left beside it.
    check daemon.granted(held.big)
    check not daemon.granted(fifth)

  test "a ranged small job gets its minimum":
    var daemon = testDaemon("range")
    daemon.remember(Short, 1 * Minute)
    let held = daemon.hold()
    let lease = daemon.createQueuedLease(sessionId(1), daemon.nextLeaseId, "t",
      Short, resourceVector(milliCpu(2000), bytes(1'u64 * GiB)),
      priorityNormal, leasePurposeWork)
    daemon.leases[lease.id.value].expectedMemoryBytes = 1'u64 * GiB
    daemon.leases[lease.id.value].peer = asUser()
    daemon.leases[lease.id.value].cpuMinMilli = 2000
    daemon.leases[lease.id.value].cpuPreferredMilli = 8000
    discard daemon.tryPromoteQueued()
    check daemon.granted(lease.id.value)
    check daemon.leases[lease.id.value].resources.cpu.value == 2000'u32
    check not daemon.granted(held.big)

  test "a ranged job whose memory grows with its width waits":
    var daemon = testDaemon("per-slot")
    daemon.remember(Short, 1 * Minute, width = 1000)
    let held = daemon.hold()
    let lease = daemon.createQueuedLease(sessionId(1), daemon.nextLeaseId, "t",
      Short, resourceVector(milliCpu(1000), bytes(1'u64 * GiB)),
      priorityNormal, leasePurposeWork)
    daemon.leases[lease.id.value].peer = asUser()
    daemon.leases[lease.id.value].cpuMinMilli = 1000
    daemon.leases[lease.id.value].cpuPreferredMilli = 8000
    daemon.leases[lease.id.value].memoryPerSlotBytes = 1'u64 * GiB
    daemon.leases[lease.id.value].memoryMinimumBytes = 1'u64 * GiB
    discard daemon.tryPromoteQueued()
    check not daemon.granted(lease.id.value)
    check not daemon.granted(held.big)

  test "a lease granted within the ordinary limits counts as staying":
    # 8 and 18 GiB run, 6 are free when the hold for 24 GiB begins, and a
    # lease of 6 GiB that runs for hours takes them within the limits.
    var daemon = testDaemon("staying")
    daemon.remember(Short, 5 * Minute)
    let first = daemon.ask("holder", 1000, 8'u64 * GiB)
    let second = daemon.ask("holder", 1000, 18'u64 * GiB)
    let big = daemon.ask("big", 2000, 24'u64 * GiB)
    daemon.leases[big].queuedAtMillis -= 2 * MaxWaitMillis
    discard daemon.tryPromoteQueued()
    let hours = daemon.ask("hours", 1000, 6'u64 * GiB)
    check daemon.granted(hours)
    daemon.finish(first)
    let a = daemon.ask(Short, 2000, 4'u64 * GiB)
    let b = daemon.ask(Short, 2000, 4'u64 * GiB)
    check daemon.granted(a)
    check daemon.granted(b)
    # 14 GiB held: beside the 6 that stay there is room for it and 2 more.
    daemon.finish(second)
    check not daemon.granted(big)
    let c = daemon.ask(Short, 2000, 4'u64 * GiB)
    check not daemon.granted(c)
    let small = daemon.ask(Short, 2000, 2'u64 * GiB)
    check daemon.granted(small)
    daemon.finish(a)
    daemon.finish(b)
    check daemon.granted(big)
    check not daemon.granted(c)

  test "a turn is noticed without a small job, and outlives a moved hold":
    var daemon = testDaemon("remembered")
    daemon.remember(Short, 5 * Minute)
    let held = daemon.hold()
    let small = daemon.ask(Short, 2000, 4'u64 * GiB)
    check daemon.granted(small)
    # 6 GiB more run as another small job once the first holder is gone.
    daemon.finish(held.first)
    let other = daemon.ask(Short, 2000, 6'u64 * GiB)
    check daemon.granted(other)
    check held.big notin daemon.heldTurns
    daemon.finish(held.second)
    check held.big in daemon.heldTurns
    check daemon.heldTurns[held.big] == toHashSet([small, other])
    # The hold moves away and comes back: it is the same turn.
    daemon.startBackfillHold(small)
    daemon.startBackfillHold(held.big)
    let more = daemon.ask(Short, 2000, 8'u64 * GiB)
    check daemon.granted(more)
    check not daemon.granted(daemon.ask(Short, 2000, 1'u64 * GiB))
    check daemon.heldTurns[held.big] == toHashSet([small, other])
    # It leaves the queue: nothing of it is remembered.
    daemon.finish(held.big)
    check daemon.heldTurns.len == 0

  test "a nearly full build host: 16.7 GiB free, the oldest wants 17":
    # Seen on a build host: 90 of 106.7 GiB reserved, the oldest request
    # 0.3 GiB short, and nothing granted for 45 minutes while 31 requests
    # for 12 GiB or less waited.
    const Tenth = GiB div 10
    for on in [true, false]:
      checkpoint("switch " & $on)
      var daemon = testDaemon("build-host", smallJobs = on,
        memory = 1067'u64 * Tenth, cpu = 35_200)
      daemon.remember(Short, 9 * Minute)
      let long = daemon.ask("holder", 4000, 450'u64 * Tenth)
      discard daemon.ask("holder", 4000, 445'u64 * Tenth)
      let little = daemon.ask("holder", 1000, 5'u64 * Tenth)
      let filler = daemon.ask("filler", 1000, 167'u64 * Tenth)
      let big = daemon.ask("big", 4000, 17'u64 * GiB)
      daemon.leases[big].queuedAtMillis -= 2 * MaxWaitMillis
      discard daemon.tryPromoteQueued()
      daemon.finish(filler)
      let twelve = daemon.ask(Short, 2000, 12'u64 * GiB)
      let first = daemon.ask(Short, 2000, 8'u64 * GiB)
      let second = daemon.ask(Short, 2000, 8'u64 * GiB)
      check not daemon.granted(big)
      check not daemon.granted(twelve)
      check daemon.granted(first) == on
      check daemon.granted(second) == on
      # 0.5 GiB end: without the small jobs it would fit, so its turn has
      # come, and what still runs of them is all it waits for.
      daemon.finish(little)
      if not on:
        check daemon.granted(big)
        continue
      check not daemon.granted(big)
      daemon.finish(first)
      let third = daemon.ask(Short, 2000, 8'u64 * GiB)
      check not daemon.granted(third)
      check not daemon.granted(big)
      daemon.finish(second)
      check daemon.granted(big)
      check not daemon.granted(third)
      check daemon.granted(long)

  test "a small job that overruns or lost its supervisor counts as staying":
    for lost in [false, true]:
      checkpoint("supervisor lost " & $lost)
      var daemon = testDaemon("overrun")
      daemon.remember(Short, 5 * Minute)
      daemon.remember("other", 5 * Minute)
      let held = daemon.hold()
      daemon.finish(held.first)
      let hangs = daemon.ask(Short, 2000, 5'u64 * GiB)
      let other = daemon.ask(Short, 2000, 4'u64 * GiB)
      check daemon.granted(hangs)
      check daemon.granted(other)
      # 9 GiB held and 24 asked of 32: it waits for the smaller one only,
      # which must not be replaced by a third.
      daemon.finish(held.second)
      if lost:
        # Its child still runs: without one the daemon releases the lease.
        let own = uint64(getCurrentProcessId())
        daemon.leases[hangs].childProcessId = own
        daemon.leases[hangs].childStartStamp = processStartStamp(own)
        daemon.leases[hangs].state = leaseStateSupervisorLost
      else:
        daemon.leases[hangs].grantedAtMillis -= 11 * int64(Minute)
      # Of another key: a long run of its own would hold it on its own.
      check not daemon.granted(daemon.ask("other", 2000, 4'u64 * GiB))
      check not daemon.granted(held.big)
      daemon.finish(other)
      check daemon.granted(held.big)

  test "a user's small jobs do not put their large request behind others":
    # Two users, shares compared before anything else. 28 GiB are the other
    # user's; the held request's user has nothing running but small jobs.
    const Other = 2000'u64
    var daemon = testDaemon("two-users")
    daemon.remember(Short, 5 * Minute)
    let first = daemon.ask("holder", 1000, 8'u64 * GiB, Other)
    let stays = daemon.ask("holder", 1000, 8'u64 * GiB, Other)
    let second = daemon.ask("holder", 1000, 12'u64 * GiB, Other)
    let big = daemon.ask("big", 2000, 24'u64 * GiB)
    daemon.leases[big].queuedAtMillis -= 2 * MaxWaitMillis
    discard daemon.tryPromoteQueued()
    check daemon.backfillHeldId == big
    let hours = daemon.ask("hours", 1000, 10'u64 * GiB, Other)
    daemon.finish(first)
    let a = daemon.ask(Short, 2000, 6'u64 * GiB)
    let b = daemon.ask(Short, 2000, 6'u64 * GiB)
    check daemon.granted(a)
    check daemon.granted(b)
    # The other user holds 8 GiB and this one 12: by those figures the
    # other's request would go first and take the room for hours.
    daemon.finish(second)
    check not daemon.granted(hours)
    daemon.finish(a)
    daemon.finish(b)
    check daemon.granted(big)
    check daemon.granted(stays)
    check not daemon.granted(hours)

  test "nor when the held request leaves the queue":
    const Other = 2000'u64
    var daemon = testDaemon("cancelled")
    daemon.remember(Short, 5 * Minute)
    let stays = daemon.ask("holder", 1000, 8'u64 * GiB, Other)
    let first = daemon.ask("holder", 1000, 12'u64 * GiB, Other)
    let second = daemon.ask("holder", 1000, 12'u64 * GiB, Other)
    let big = daemon.ask("big", 2000, 24'u64 * GiB)
    let next = daemon.ask("big", 2000, 24'u64 * GiB)
    for id in [big, next]:
      daemon.leases[id].queuedAtMillis -= 2 * MaxWaitMillis
    discard daemon.tryPromoteQueued()
    check daemon.backfillHeldId == big
    let hours = daemon.ask("hours", 1000, 10'u64 * GiB, Other)
    daemon.finish(first)
    let a = daemon.ask(Short, 2000, 6'u64 * GiB)
    let b = daemon.ask(Short, 2000, 6'u64 * GiB)
    check daemon.granted(a)
    check daemon.granted(b)
    daemon.finish(second)
    # 12 GiB are free, and the held request is cancelled.
    daemon.finish(big)
    check daemon.backfillHeldId == next
    check not daemon.granted(hours)
    daemon.finish(a)
    daemon.finish(b)
    check daemon.granted(next)
    check daemon.granted(stays)

  test "nor when another user's held request is granted":
    const
      HeldUser = 2000'u64
      Third = 3000'u64
      Holder = 4000'u64
    var daemon = testDaemon("three-users")
    daemon.remember(Short, 5 * Minute)
    let third = daemon.ask("holder", 1000, 4'u64 * GiB, Third)
    let first = daemon.ask("holder", 1000, 8'u64 * GiB, Holder)
    let second = daemon.ask("holder", 1000, 20'u64 * GiB, Holder)
    let held = daemon.ask("big", 2000, 10'u64 * GiB, HeldUser)
    daemon.leases[held].queuedAtMillis -= 3 * MaxWaitMillis
    discard daemon.tryPromoteQueued()
    check daemon.backfillHeldId == held
    let large = daemon.ask("big", 2000, 28'u64 * GiB)
    daemon.leases[large].queuedAtMillis -= 2 * MaxWaitMillis
    let hours = daemon.ask("hours", 1000, 5'u64 * GiB, Third)
    daemon.finish(first)
    let a = daemon.ask(Short, 2000, 4'u64 * GiB)
    let b = daemon.ask(Short, 2000, 4'u64 * GiB)
    check daemon.granted(a)
    check daemon.granted(b)
    # The held request starts, and 10 GiB stay free. The third user holds 4
    # GiB and this one 8, all of it small jobs: the large request is next.
    daemon.finish(second)
    check daemon.granted(held)
    check daemon.backfillHeldId == large
    check not daemon.granted(hours)
    daemon.finish(a)
    daemon.finish(b)
    daemon.finish(held)
    check daemon.granted(large)
    check daemon.granted(third)

  test "behind the hold, small jobs are shared between users by use":
    const
      Other = 2000'u64
      Holder = 3000'u64
    var daemon = testDaemon("shared")
    daemon.remember(Short, 5 * Minute)
    discard daemon.ask("holder", 1000, 20'u64 * GiB, Holder)
    let filler = daemon.ask("filler", 1000, 12'u64 * GiB, Holder)
    let big = daemon.ask("big", 2000, 24'u64 * GiB)
    daemon.leases[big].queuedAtMillis -= 2 * MaxWaitMillis
    discard daemon.tryPromoteQueued()
    daemon.finish(filler)
    let a = daemon.ask(Short, 2000, 4'u64 * GiB)
    let b = daemon.ask(Short, 2000, 4'u64 * GiB)
    let other = daemon.ask(Short, 2000, 4'u64 * GiB, Other)
    for id in [a, b, other]:
      check daemon.granted(id)
    let mine = daemon.ask(Short, 2000, 4'u64 * GiB)
    let theirs = daemon.ask(Short, 2000, 4'u64 * GiB, Other)
    check not daemon.granted(mine)
    check not daemon.granted(theirs)
    # 4 GiB free: this user holds 8 and the other none, so it is theirs,
    # though the other request came first.
    daemon.finish(other)
    check daemon.granted(theirs)
    check not daemon.granted(mine)

  test "none passes while the disk is busy, or cannot be judged":
    # Any I/O class: these jobs declare none. Fails without the condition,
    # and with the gate's closing threshold (60) in place of 30.
    for (name, pressure, on, passes, why) in [
        ("quiet", 29, true, true, ""),
        ("busy", 30, true, false, "the disk is busy: I/O pressure 30.0%"),
        ("saturated", 57, true, false, "the disk is busy"),
        ("off", 0, false, false, "the io-pressure measurement is off"),
        ("unreadable", -1, true, false, "cannot be read")]:
      checkpoint(name)
      var daemon = testDaemon("disk-" & name)
      let root = daemon.config.estimateDbPath.parentDir
      daemon.config.ioPressureOn = on
      if pressure < 0: removeFile(root / "io-pressure")
      else: writeIoPressure(root, pressure)
      daemon.remember(Short, 5 * Minute)
      let held = daemon.hold()
      let small = daemon.ask(Short, 2000, 2'u64 * GiB)
      check daemon.granted(small) == passes
      let status = parseJson(daemon.smallJobsJson())
      check status["on"].getBool
      check status["running"].getInt == ord(passes)
      if passes: check status["disk_hold"].kind == JNull
      else: check why in status["disk_hold"].getStr
      # The held request's own grant does not look at the disk.
      daemon.finish(held.first)
      daemon.finish(held.second)
      check daemon.granted(held.big)

  test "a job that waited for the disk passes once it is quiet":
    var daemon = testDaemon("disk-later")
    let root = daemon.config.estimateDbPath.parentDir
    writeIoPressure(root, 57)
    daemon.remember(Short, 5 * Minute)
    discard daemon.hold()
    let small = daemon.ask(Short, 2000, 2'u64 * GiB)
    check not daemon.granted(small)
    writeIoPressure(root, 5)
    daemon.readAgain()
    discard daemon.tryPromoteQueued()
    check daemon.granted(small)

  test "status says what holds now, without a small job asking":
    # Fails when the pressure is read only for a small job, when an old
    # reading outlives the hold, and when ended jobs are counted once the
    # switch is off.
    var daemon = testDaemon("disk-status")
    let root = daemon.config.estimateDbPath.parentDir
    daemon.remember(Short, 5 * Minute)
    let held = daemon.hold()
    let small = daemon.ask(Short, 2000, 2'u64 * GiB)
    check daemon.granted(small)
    writeIoPressure(root, 57)
    daemon.readAgain()
    discard daemon.tryPromoteQueued()
    check "57.0%" in parseJson(daemon.smallJobsJson())["disk_hold"].getStr
    daemon.config.smallJobsPass = false
    check parseJson(daemon.smallJobsJson())["running"].getInt == 1
    daemon.finish(small)
    check parseJson(daemon.smallJobsJson())["running"].getInt == 0
    daemon.config.smallJobsPass = true
    daemon.finish(held.first)
    daemon.finish(held.second)
    check daemon.granted(held.big)
    check parseJson(daemon.smallJobsJson())["disk_hold"].kind == JNull

  test "one key for quick and slow work: one long run shuts it out for a while":
    # Seen on a build host: one key for every tool an environment needs,
    # where most runs find it in place in seconds and some build it. 51.7 of
    # 53.1 GiB reserved, a request for 7.1 GiB held, and eight for 1.3 GiB
    # behind it, of which one at a time fits.
    # Fails when a long failed run, or one at another width, is remembered
    # until as many of ITS kind follow; when it is not remembered; and when a
    # run that is long at this moment is overlooked.
    const
      Tenth = GiB div 10
      Tool = "provision"
    for (succeeded, width) in [(true, 1000'u32), (false, 1000'u32),
                               (true, 8000'u32)]:
      checkpoint("long run: succeeded " & $succeeded & ", width " & $width)
      var daemon = testDaemon("tools", memory = 531'u64 * Tenth, cpu = 32_000)
      daemon.remember(Tool, Minute div 6, runs = 5, width = 1000)
      daemon.remember(Tool, 25 * Minute, runs = 1, width = width,
        succeeded = succeeded)
      discard daemon.ask("holder", 4000, 260'u64 * Tenth)
      discard daemon.ask("holder", 4000, 257'u64 * Tenth)
      # The room behind the held request comes free while it is held.
      let last = daemon.ask("last", 1000, 14'u64 * Tenth)
      let head = daemon.ask("head", 1000, 71'u64 * Tenth)
      daemon.leases[head].queuedAtMillis -= 2 * MaxWaitMillis
      discard daemon.tryPromoteQueued()
      daemon.finish(last)
      var tools: seq[uint64]
      for _ in 1 .. 8: tools.add(daemon.ask(Tool, 1000, 13'u64 * Tenth))
      proc running(): int =
        for id in tools:
          if id in daemon.leases and daemon.granted(id): inc result
      check running() == 0
      # Fifteen later runs do not clear it, the sixteenth does.
      daemon.remember(Tool, Minute div 6, runs = 15, width = 1000)
      discard daemon.tryPromoteQueued()
      check running() == 0
      daemon.remember(Tool, Minute div 6, runs = 1, width = 1000)
      discard daemon.tryPromoteQueued()
      check running() == 1
      check not daemon.granted(head)
      # They follow one another, one at a time.
      for id in tools:
        if daemon.granted(id):
          daemon.finish(id)
          tools.delete(tools.find(id))
          break
      check running() == 1

  test "a run that is long right now stops the next of its key":
    # One of them really builds: it passed like the others, and after 10
    # minutes no further one does, while other short jobs still do.
    for minutes in [9'u64, 11'u64]:
      checkpoint($minutes & " minutes")
      var daemon = testDaemon("long-now-" & $minutes, memory = 33'u64 * GiB)
      daemon.remember(Short, Minute, width = 1000)
      daemon.remember("other", Minute, width = 1000)
      let long = daemon.ask(Short, 1000, GiB)
      daemon.leases[long].grantedAtMillis -= int64(minutes * Minute)
      discard daemon.hold()
      check daemon.granted(daemon.ask(Short, 1000, GiB)) == (minutes == 9)
      check daemon.granted(daemon.ask("other", 1000, GiB))

  test "a run that lost its supervisor is long too":
    # Its session is gone, the program runs on. The first round shows that
    # the job would pass otherwise.
    for minutes in [5'u64, 40'u64]:
      checkpoint($minutes & " minutes")
      var daemon = testDaemon("long-lost-" & $minutes, memory = 33'u64 * GiB)
      daemon.remember(Short, Minute, width = 1000)
      let long = daemon.ask(Short, 1000, GiB)
      daemon.leases[long].grantedAtMillis -= int64(minutes * Minute)
      daemon.leases[long].state = leaseStateSupervisorLost
      daemon.leases[long].sessionId = sessionId(77)
      daemon.leases[long].childProcessId = uint64(getCurrentProcessId())
      daemon.leases[long].childStartStamp =
        processStartStamp(uint64(getCurrentProcessId()))
      discard daemon.hold()
      check daemon.granted(daemon.ask(Short, 1000, GiB)) == (minutes == 5)

  test "quick failures and quick runs at another width do not hide a long run":
    # The last 16 runs are quick, but the newest success at the job's own
    # width was long: three quick ones after it are needed. Fails when quick
    # runs from before the long one count.
    for (succeeded, width) in [(false, 1000'u32), (true, 8000'u32)]:
      checkpoint("then 16 quick runs: succeeded " & $succeeded & ", width " &
        $width)
      var daemon = testDaemon("hidden")
      daemon.remember(Short, Minute, runs = 5, width = 1000)
      daemon.remember(Short, 25 * Minute, runs = 1, width = 1000)
      daemon.remember(Short, 1000, runs = 16, width = width,
        succeeded = succeeded)
      discard daemon.hold()
      let small = daemon.ask(Short, 1000, GiB)
      check not daemon.granted(small)
      daemon.remember(Short, Minute, runs = 3, width = 1000)
      discard daemon.tryPromoteQueued()
      check daemon.granted(small)

  test "a job with a time limit of 10 minutes passes the first time":
    # No run of it is known. Fails when the limit is not read, and when any
    # limit is taken for a short one.
    for (limit, passes) in [(10 * Minute, true), (10 * Minute + 1, false),
                            (0'u64, false)]:
      checkpoint($limit)
      var daemon = testDaemon("limit-" & $limit)
      discard daemon.hold()
      let small = daemon.ask("never-seen", 2000, 2'u64 * GiB, limit = limit)
      check daemon.granted(small) == passes
