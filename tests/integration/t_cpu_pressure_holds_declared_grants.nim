## The CPU pressure gate holds declared-width grants too (reprobuild-pm
## Build-Engine-And-Scheduler.md, "CPU pressure gates declared-width
## admission too", approved 2026-12-01), against a real private `runquotad`.
##
## Before this change the gate stopped only reclaimed grants and widening: a
## request that fit the ledger was granted whatever the pressure, so a host
## whose processors were taken by work outside RunQuota kept adding leases.
##
## WHAT IS GUARDED, each with the mutation that breaks it:
##
## 1. BELOW THE FLOOR NOTHING IS HELD: under a closed gate, with nothing
##    charged, a request is granted at once. Mutation: dropping the floor
##    check in `cpuGateInForce` holds it.
## 2. ABOVE THE FLOOR A FITTING REQUEST IS HELD: with 3 of 8 slots charged
##    (floor 2) and pressure at 50%, a 1-slot request that fits waits, its
##    diagnostic says "waiting on CPU pressure", and the status counts it.
##    Mutation: not calling `cpuGateInForce` grants it at once.
## 3. NO STARVATION, ONE AT A TIME: each held request records when the gate
##    first held it; the first in order that has waited `pressure-max-hold`
##    (2 s here) is granted, not before, at its minimum width, and at most
##    `pressure-hold-grants` per interval (1 here; the default would let
##    two in on this budget), so the second (which has also waited 2 s by then) is
##    granted about one hold later, in that order; the lease row says each
##    was granted on the timer. A `RequestLease` arriving meanwhile cannot
##    wait: it is refused with the gate's reason. Mutations: never granting
##    on the timer (`gateTimerDue` always false) leaves both queued;
##    dropping the per-interval bound (`gateTimerWindowStartMillis`)
##    grants the second at once; not holding a request that cannot wait
##    grants the `RequestLease`; not marking the lease
##    (`noteGateTimerGrant`) fails `gate_timer_grant`.
## 4. UNDER A CLOSED GATE A RANGE IS GRANTED ITS MINIMUM; once the gate
##    opens, a fitting request is granted at once and a range gets the widest
##    width that is free again. Mutation: `grantFromFree` ignoring
##    `atMinimum` grants the closed-gate range its widest width.
## 5. NO SIGNAL HOLDS NOTHING: after the gate has CLOSED, the pressure
##    file goes missing; a held request is then granted. Mutation: dropping
##    `lastSample.available` from `gateClosedNow` keeps it held, since the
##    closed state outlives the reading -- and it is then let through
##    only on the timer, which `gate_timer_grants` shows.
##
## NO MOCKS: the built `runquotad`, a real socket, the real client library.
## The one substitution is the CPU pressure signal, which the daemon reads
## from a file this test writes (`--cpu-pressure-file`, in
## `/proc/pressure/cpu`'s format): a test of the gate cannot depend on the
## shared host's own pressure.

when defined(posix):
  import std/[json, monotimes, os, osproc, sequtils, strutils, times, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import daemon_binary
  import private_daemon_fixture

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    BudgetMilli = 8000
    MaxHoldMillis = 2000

  var
    root: string
    socket: string
    daemon: Process

  proc writePressure(pct: float64) =
    let path = root / "cpu-pressure"
    writeFile(path & ".tmp", "some avg10=" & formatFloat(pct, ffDecimal, 2) &
      " avg60=0.00 avg300=0.00 total=0\n" &
      "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
    moveFile(path & ".tmp", path)

  root = scratchDir("rqgate")
  socket = root / "d.sock"
  writeFile(root / "host.toml", "schema = \"runquota.host-config.v1\"\n" &
    "[admission]\n" &
    "pressure-floor = \"2000\"\n" &
    "pressure-max-hold = \"" & $MaxHoldMillis & "ms\"\n" &
    "pressure-hold-grants = \"1\"\n")
  writePressure(0.0)
  daemon = launchOwned(root, socket, privateEnv(socket),
    daemonArgs(root, socket,
      ["--cpu-milli", $BudgetMilli, "--memory-bytes", $(64'u64 * GiB)]))
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_SOCKET", socket)
  delEnv("RUNQUOTA_SESSION")
  delEnv("RUNQUOTA_SESSION_PRIORITY")

  proc fixed(cpuMilli: uint32): ResourceRequest =
    resourceRequest("fixed", milliCpu(cpuMilli), bytes(GiB))

  proc ranged(minMilli, prefMilli: uint32): ResourceRequest =
    resourceRequest("ranged", milliCpu(prefMilli), bytes(GiB)).withWidthRange(
      milliCpu(minMilli), milliCpu(prefMilli), false)

  proc offerOne(session: var RunQuotaSession;
                request: ResourceRequest): OfferedLease =
    let offered = session.offerCandidates([toCandidate(1'u64, request)])
    doAssert offered.len == 1
    offered[0]

  proc nextGrant(session: var RunQuotaSession; millis: int): RunQuotaLease =
    ## Poll for a grant for at most ``millis``; an inactive lease if none.
    let deadline = getMonoTime() + initDuration(milliseconds = millis)
    while getMonoTime() < deadline:
      for grant in session.pollNextGrant():
        if not grant.queued and grant.lease.active:
          return grant.lease
      sleep(20)

  proc prediction(client: var RunQuotaClient): JsonNode =
    parseJson(client.inspectionJson("status"))["admission_prediction"]

  proc rowOf(client: var RunQuotaClient; id: LeaseId): JsonNode =
    for row in parseJson(client.inspectionJson("leases"))["leases"]:
      if row["id"].getBiggestInt() == BiggestInt(id.value):
        return row
    newJNull()

  proc diagnosticOf(client: var RunQuotaClient; id: LeaseId): string =
    client.rowOf(id)["diagnostic"]["message"].getStr()

  proc settle() =
    ## Past the daemon's read interval (500 ms), so the next pass that needs
    ## the signal reads the file as written.
    sleep(600)

  suite "the CPU pressure gate holds declared grants":
    test "below the floor nothing is held; above it a fitting request is held, then timed":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("gate", "1")
      writePressure(50.0)
      settle()
      # 1: nothing charged, under the floor: granted at once.
      var first = session.requestLease(fixed(3000))
      check first.active
      # 2: 3 of 8 charged, above the floor of 2; 1 slot fits but is held.
      let start = getMonoTime()
      let held = session.offerOne(fixed(1000))
      check held.queued
      check client.diagnosticOf(held.lease.id) == "waiting on CPU pressure"
      check client.prediction()["gate_held"].getInt() >= 1
      check BiggestInt(held.lease.id.value) in
        client.prediction()["gate_held_leases"].getElems().mapIt(it.getBiggestInt())
      check client.prediction()["cpu_pressure"]["gate_closed"].getBool()
      # A second request, also held, behind it.
      let second = session.offerOne(ranged(1000, 4000))
      check second.queued
      # A request that cannot wait is refused, with the gate's reason, and
      # (below) does not delay the waiter.
      var refused = false
      try:
        var nowait = session.requestLease(fixed(1000))
        nowait.release()
      except RunQuotaClientError:
        refused = true
        check client.lastDiagnostic.message == "waiting on CPU pressure"
      check refused
      # 3: the first is granted only after the maximum hold, at its minimum.
      var firstHeld = session.nextGrant(MaxHoldMillis + 3000)
      let waited = (getMonoTime() - start).inMilliseconds
      check firstHeld.active
      # In admission order: the first held, not the second.
      check firstHeld.id.value == held.lease.id.value
      check firstHeld.resources.cpu.value == 1000'u32
      check client.rowOf(firstHeld.id)["gate_timer_grant"].getBool()
      check waited >= MaxHoldMillis - 100
      check client.prediction()["gate_timer_grants"].getInt() == 1
      # The grants per interval in force, as configured.
      check client.prediction()["pressure_hold_grants"].getInt() == 1
      # ...and the second only about one hold later, not at once, and at the
      # minimum of its 1..4 range, since the gate is still closed.
      var early = session.nextGrant(MaxHoldMillis div 2)
      check not early.active
      var secondHeld = session.nextGrant(MaxHoldMillis + 3000)
      check secondHeld.active
      check secondHeld.id.value == second.lease.id.value
      check secondHeld.resources.cpu.value == 1000'u32
      check client.prediction()["gate_timer_grants"].getInt() == 2

      # 4: the gate opens; a fitting request is granted at once, a range at
      # the widest width free (8 - 3 - 1 - 1 = 3).
      writePressure(0.0)
      settle()
      var opened = session.requestLease(ranged(1000, 6000))
      check opened.active
      check opened.resources.cpu.value == 3000'u32
      check not client.rowOf(opened.id)["gate_timer_grant"].getBool()
      check not client.prediction()["cpu_pressure"]["gate_closed"].getBool()
      opened.release()
      secondHeld.release()
      firstHeld.release()
      first.release()
      session.closeSession()

    test "with no pressure signal nothing is held":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("no-signal", "1")
      writePressure(50.0)
      settle()
      var big = session.requestLease(fixed(4000))
      check big.active
      # Above the floor, the gate closed: held.
      let held = session.offerOne(fixed(1000))
      check held.queued
      check client.prediction()["cpu_pressure"]["gate_closed"].getBool()
      # The reading goes away; the closed state is left, but nothing is held.
      removeFile(root / "cpu-pressure")
      settle()
      let timerGrantsBefore = client.prediction()["gate_timer_grants"].getInt()
      var released = session.nextGrant(MaxHoldMillis div 2)
      check released.active
      # Released because the signal went, not by the timer: a pass that
      # had kept holding it would have let it through only on the timer.
      check client.prediction()["gate_timer_grants"].getInt() ==
        timerGrantsBefore
      if released.active:
        check not client.rowOf(released.id)["gate_timer_grant"].getBool()
      if released.active: released.release()
      big.release()
      session.closeSession()
      writePressure(0.0)

  daemon.terminate()
  discard daemon.waitForExit(5000)
  daemon.close()
else:
  import std/unittest
  suite "the CPU pressure gate holds declared grants":
    test "below the floor nothing is held; above it a fitting request is held, then timed":
      # POSIX ONLY HERE: the fixture launches a private daemon on a Unix
      # socket. The gate's code is shared by every OS; the Windows leg is
      # written on Windows.
      skip()
    test "with no pressure signal nothing is held":
      skip()
