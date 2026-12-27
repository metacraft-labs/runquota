## The I/O pressure gate (I/O pressure as an admission input), against a
## real private `runquotad`.
##
## Before this change nothing gated I/O: a host whose disk was saturated
## (a CI host, 2026-12-01: load 880, 132 processes in I/O wait) kept
## admitting disk-bound work, and every new lease lengthened every queue on
## the disk.
##
## WHAT IS GUARDED, each with the mutation that breaks it:
##
## 1. A CLOSED I/O GATE HOLDS I/O-HEAVY WORK, AND ONLY IT: with the I/O
##    signal above `io-pressure-high` and the CPU signal at zero, an
##    `io-heavy` request waits ("waiting on I/O pressure"), an
##    `exclusive-io` one too, and a `normal` request offered after them is
##    granted at once (backfill: the held work reserves no CPU). Mutations:
##    not consulting the I/O gate grants the io-heavy request; holding every
##    class holds the normal one.
## 2. THE TIMER IS SHARED WITH THE CPU GATE: the first held request in order
##    that has waited `pressure-max-hold` is granted, and at most one per
##    interval host-wide, whichever gate held it. Mutation: a second,
##    I/O-only timer (or an I/O gate that ignores the shared sliding
##    window, `gateTimerGrantTimes`)
##    grants the second held request at once.
## 3. THE HYSTERESIS: between low and high the closed gate stays closed;
##    below low a held io-heavy request is granted at once. Mutation:
##    judging the I/O signal by the CPU thresholds (10 / 5) or with no
##    hysteresis.
## 4. THE GATE IS A MEASUREMENT (`io-pressure`, off by default until the
##    overhead gate passes with it on): with it off the signal is never
##    read and nothing is held. Mutation: reading the signal regardless.
## 5. INSPECTION: `status --json` carries `io_pressure` (source, reading,
##    thresholds, gate state, held requests), and `leases --json` each
##    lease's effective `io_class` and `io_class_learned`.
## 6. THE OVERRIDE FILE IS READ FOR ITS `some` LINE: case 1 writes 80 on
##    `some` and 10 on `full`. Mutation: reading the override's `full` line
##    leaves the gate open.
##
## NO MOCKS: the built `runquotad`, a real socket, the real client library.
## The one substitution is the pressure signals, which the daemon reads
## from files this test writes (`--io-pressure-file`, `--cpu-pressure-file`,
## in `/proc/pressure/*`'s format): a test of the gate cannot depend on the
## shared host's own disk.

when defined(posix):
  import std/[json, monotimes, os, osproc, strutils, times, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import runquota_daemon/io_pressure
  import daemon_binary
  import private_daemon_fixture

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    BudgetMilli = 8000
    MaxHoldMillis = 4000

  proc writePsi(path: string; some, full: float64) =
    writeFile(path & ".tmp", "some avg10=" & formatFloat(some, ffDecimal, 2) &
      " avg60=0.00 avg300=0.00 total=0\n" &
      "full avg10=" & formatFloat(full, ffDecimal, 2) &
      " avg60=0.00 avg300=0.00 total=0\n")
    moveFile(path & ".tmp", path)

  proc startDaemon(root, socket: string; ioMeasured: bool): Process =
    writeFile(root / "host.toml", "schema = \"runquota.host-config.v1\"\n" &
      "[admission]\n" &
      "pressure-floor = \"2000\"\n" &
      "pressure-max-hold = \"" & $MaxHoldMillis & "ms\"\n" &
      # ONE timer grant per interval, so the cases below can tell the bound
        # (the default lets one per 8 CPU slots, at least 2).
      "pressure-hold-grants = \"1\"\n")
    writePsi(root / "cpu-pressure", 0.0, 0.0)
    writePsi(root / "io-pressure", 0.0, 0.0)
    launchOwned(root, socket, privateEnv(socket),
      daemonArgs(root, socket,
        ["--cpu-milli", $BudgetMilli, "--memory-bytes", $(64'u64 * GiB),
         # Enough IO slots that the ledger never decides these cases: the
           # gate is what is under test.
          "--io-slots", "8",
          "--measurement", "io-pressure=" & (if ioMeasured: "on" else: "off")]))

  proc useDaemon(socket: string) =
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)
    delEnv("RUNQUOTA_SESSION")
    delEnv("RUNQUOTA_SESSION_PRIORITY")

  proc request(cpuMilli: uint32; io: IoClass): ResourceRequest =
    result = resourceRequest("io", milliCpu(cpuMilli), bytes(GiB))
    result.resources.ioClass = io

  proc offerOne(session: var RunQuotaSession;
                request: ResourceRequest): OfferedLease =
    let offered = session.offerCandidates([toCandidate(1'u64, request)])
    doAssert offered.len == 1
    offered[0]

  proc nextGrant(session: var RunQuotaSession; millis: int): RunQuotaLease =
    let deadline = getMonoTime() + initDuration(milliseconds = millis)
    while getMonoTime() < deadline:
      for grant in session.pollNextGrant():
        if not grant.queued and grant.lease.active:
          return grant.lease
      sleep(20)

  proc status(client: var RunQuotaClient): JsonNode =
    parseJson(client.inspectionJson("status"))

  proc leaseRow(client: var RunQuotaClient; id: LeaseId): JsonNode =
    for row in parseJson(client.inspectionJson("leases"))["leases"]:
      if row["id"].getBiggestInt() == BiggestInt(id.value):
        return row
    newJNull()

  proc settle() =
    ## Past the read interval (500 ms), so the next pass reads the files.
    sleep(600)

  suite "the I/O pressure gate":
    test "holds io-heavy and exclusive-io work, backfills normal work, times the hold, reopens below low":
      let root = scratchDir("rqiogate")
      let socket = root / "d.sock"
      var daemon = startDaemon(root, socket, ioMeasured = true)
      defer:
        daemon.terminate()
        discard daemon.waitForExit(5000)
        daemon.close()
      useDaemon(socket)
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("io-gate", "1")
      # The override is read for its `some` line: above high there, below
      # low on `full`. Mutation: a daemon reading the override's `full`
      # line keeps the gate open and grants the io-heavy request at once.
      writePsi(root / "io-pressure", 80.0, 10.0)
      settle()

      # 1: io-heavy and exclusive-io wait; a normal request is granted.
      let start = getMonoTime()
      let heavy = session.offerOne(request(1000, ioHeavy))
      check heavy.queued
      let exclusive = session.offerOne(request(1000, ioExclusive))
      check exclusive.queued
      var normal = session.requestLease(request(1000, ioNormal))
      check normal.active
      check client.leaseRow(heavy.lease.id)["diagnostic"]["message"].getStr() ==
        "waiting on I/O pressure"
      let io = client.status()["io_pressure"]
      check io["gate_closed"].getBool()
      check io["available"].getBool()
      check io["reading_pct"].getFloat() == 80.0
      check io["high_pct"].getFloat() == 60.0
      check io["low_pct"].getFloat() == 30.0
      check io["source"].getStr() == root / "io-pressure"
      check io["psi_line"].getStr() == LinuxIoPressureLine
      check io["held"].getInt() == 2
      # 5: the lease rows say which class each is judged by, and that it was
      # declared, not learned.
      check client.leaseRow(heavy.lease.id)["io_class"].getStr() == "io-heavy"
      check not client.leaseRow(heavy.lease.id)["io_class_learned"].getBool()
      check client.leaseRow(exclusive.lease.id)["io_class"].getStr() ==
        "exclusive-io"
      # After the status checks (its own pass would count it as held too):
      # a request that cannot wait is refused with the gate's reason, and
      # is never timed (it does not delay the waiters' timer).
      var refused = false
      try:
        var nowait = session.requestLease(request(1000, ioHeavy))
        nowait.release()
      except RunQuotaClientError:
        refused = true
        check client.lastDiagnostic.message == "waiting on I/O pressure"
      check refused

      # 2: one is let through after the hold, and the other not within half
      # a hold of it: one timer grant per interval host-wide.
      var first = session.nextGrant(MaxHoldMillis + 3000)
      check first.active
      check (getMonoTime() - start).inMilliseconds >= MaxHoldMillis - 100
      check client.status()["admission_prediction"]["gate_timer_grants"].getInt() == 1
      # The exclusive request needs every IO slot: the io-heavy lease gives
      # its slot back first, so from here only the gate and its timer hold
      # it. It has waited longer than the hold, so what keeps it queued now
      # is the one-grant-per-interval bound alone.
      if first.active: first.release()
      var early = session.nextGrant(MaxHoldMillis div 4)
      check not early.active

      # 3: between low and high the gate stays closed. Only a pass reads the
      # signal, so a probe request makes one before the status is read.
      writePsi(root / "io-pressure", 45.0, 45.0)
      settle()
      var probe = session.requestLease(request(1000, ioNormal))
      probe.release()
      check client.status()["io_pressure"]["reading_pct"].getFloat() == 45.0
      check client.status()["io_pressure"]["gate_closed"].getBool()
      # Below low the held request is granted at once, well inside the next
      # timer interval.
      writePsi(root / "io-pressure", 20.0, 20.0)
      settle()
      var second = session.nextGrant(MaxHoldMillis div 2)
      check second.active
      check not client.status()["io_pressure"]["gate_closed"].getBool()
      check client.status()["admission_prediction"]["gate_timer_grants"].getInt() == 1
      if second.active: second.release()
      normal.release()
      session.closeSession()

    test "one request held by both gates is timed once":
      let root = scratchDir("rqiogate2")
      let socket = root / "d.sock"
      var daemon = startDaemon(root, socket, ioMeasured = true)
      defer:
        daemon.terminate()
        discard daemon.waitForExit(5000)
        daemon.close()
      useDaemon(socket)
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("both-gates", "1")
      writePsi(root / "cpu-pressure", 50.0, 0.0)
      writePsi(root / "io-pressure", 80.0, 80.0)
      settle()
      # Below the CPU floor: granted. Then above it, both gates closed.
      var base = session.requestLease(request(3000, ioNormal))
      check base.active
      let start = getMonoTime()
      let a = session.offerOne(request(1000, ioHeavy))
      check a.queued
      check client.leaseRow(a.lease.id)["diagnostic"]["message"].getStr() ==
        "waiting on CPU and I/O pressure"
      let b = session.offerOne(request(1000, ioHeavy))
      check b.queued
      # The first is let through on the shared timer, past both gates...
      var first = session.nextGrant(MaxHoldMillis + 3000)
      check first.active
      check (getMonoTime() - start).inMilliseconds >= MaxHoldMillis - 100
      # ...and the second only one interval later, not at once.
      var early = session.nextGrant(MaxHoldMillis div 2)
      check not early.active
      var second = session.nextGrant(MaxHoldMillis + 3000)
      check second.active
      check client.status()["admission_prediction"]["gate_timer_grants"].getInt() == 2
      if second.active: second.release()
      if first.active: first.release()
      base.release()
      session.closeSession()

    test "the other gate closing does not restart a held request's wait":
      # A request the I/O gate holds from the start, under a disk that
      # stays saturated; halfway through, the CPU gate closes too. Its wait
      # is NOT restarted (the I/O gate held it all along), so it goes
      # through one hold after it was first held. Mutation: restarting on
      # the latest closure of the holding gates (`max`) pushes it a whole
      # hold past the CPU gate's closure, and a CPU gate that flaps every
      # hold would starve it.
      let root = scratchDir("rqiogate4")
      let socket = root / "d.sock"
      var daemon = startDaemon(root, socket, ioMeasured = true)
      defer:
        daemon.terminate()
        discard daemon.waitForExit(5000)
        daemon.close()
      useDaemon(socket)
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("flap", "1")
      writePsi(root / "cpu-pressure", 0.0, 0.0)
      writePsi(root / "io-pressure", 80.0, 80.0)
      settle()
      # Above the CPU floor (2000 of 8000), so the CPU gate applies once it
      # closes.
      var base = session.requestLease(request(3000, ioNormal))
      check base.active
      let start = getMonoTime()
      let held = session.offerOne(request(1000, ioHeavy))
      check held.queued
      check client.leaseRow(held.lease.id)["diagnostic"]["message"].getStr() ==
        "waiting on I/O pressure"
      sleep(MaxHoldMillis div 3)
      # The CPU gate closes now; a probe request makes the pass that reads
      # it (it cannot wait, and the closed CPU gate refuses it).
      writePsi(root / "cpu-pressure", 50.0, 0.0)
      settle()
      try:
        var probe = session.requestLease(request(1000, ioNormal))
        probe.release()
      except RunQuotaClientError:
        discard
      check client.status()["admission_prediction"]["cpu_pressure"][
        "gate_closed"].getBool()
      check client.leaseRow(held.lease.id)["diagnostic"]["message"].getStr() ==
        "waiting on CPU and I/O pressure"
      var granted = session.nextGrant(MaxHoldMillis + 3000)
      let waited = (getMonoTime() - start).inMilliseconds
      check granted.active
      checkpoint "granted after " & $waited & " ms"
      check waited >= MaxHoldMillis - 100
      check waited < MaxHoldMillis + 1000
      if granted.active: granted.release()
      base.release()
      session.closeSession()

    test "with the io-pressure measurement off nothing is read or held":
      let root = scratchDir("rqiogate3")
      let socket = root / "d.sock"
      var daemon = startDaemon(root, socket, ioMeasured = false)
      defer:
        daemon.terminate()
        discard daemon.waitForExit(5000)
        daemon.close()
      useDaemon(socket)
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("io-off", "1")
      writePsi(root / "io-pressure", 95.0, 95.0)
      settle()
      var heavy = session.requestLease(request(1000, ioHeavy))
      check heavy.active
      let io = client.status()["io_pressure"]
      check not io["measured"].getBool()
      check not io["read"].getBool()
      check not io["gate_closed"].getBool()
      heavy.release()
      session.closeSession()
else:
  import ../support/reasoned_skip
  const PosixOnlyReason = "the fixture launches a private daemon on a " &
    "Unix socket; the gate's code is shared by every OS, and the Windows " &
    "signal is covered by `t_io_pressure` on Windows"
  suite "the I/O pressure gate":
    test "holds io-heavy and exclusive-io work, backfills normal work, times the hold, reopens below low":
      skipBecause(PosixOnlyReason)
    test "one request held by both gates is timed once":
      skipBecause(PosixOnlyReason)
    test "the other gate closing does not restart a held request's wait":
      skipBecause(PosixOnlyReason)
    test "with the io-pressure measurement off nothing is read or held":
      skipBecause(PosixOnlyReason)
