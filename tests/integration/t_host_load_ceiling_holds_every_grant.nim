## The host-load ceiling holds every new host lease, against a real private
## `runquotad`.
##
## The CPU pressure gate delays grants and never bounds them: below its
## pressure floor it grants without reading its signal, and its timer lets a
## held request through after `pressure-max-hold` at any reading. So on a
## host whose load is many times its processors, both escapes kept adding
## leases. The ceiling bounds them: while the one-minute load is above
## `admission.load-limit` (default 1.5) x the logical processors, nothing is
## granted.
##
## WHAT IS GUARDED, each with the mutation that breaks it (making the
## daemon's `hostLoadCeilingHolds` return false breaks 1 to 3):
##
## 1. A REQUEST THAT CANNOT WAIT IS REFUSED with `waiting on host load
##    (<load1> > <limit_load>)`, although nothing is charged (it is below
##    the pressure floor) and the CPU gate alone would grant it.
## 2. A WAITING REQUEST IS HELD PAST ITS HOLD: with the CPU gate closed and
##    `pressure-max-hold` 1 s, a request is not granted for several holds
##    while the load stays above the limit, no timer grant is counted, and
##    `admission_prediction.load_limit` reports the reading, the limit and
##    the request it holds.
## 3. AT OR BELOW THE LIMIT IT IS GRANTED AT ONCE, within the floor.
## 4. NEGATIVE CONTROL: below the limit the CPU gate, its floor and its timer
##    behave as before: a request above the floor waits on CPU pressure and
##    is granted on the timer after `pressure-max-hold`.
##
## NO MOCKS: the built `runquotad`, a real socket, the real client library.
## The substitutions are the daemon's two host signals, read from files this
## test writes through its supported overrides (`--load-file` in
## `/proc/loadavg`'s format, `--cpu-pressure-file` in PSI's): a test of the
## ceiling must not read the shared host's own load, and on a host running
## at 1.7x it would otherwise hold every grant.

when defined(posix):
  import std/[json, monotimes, os, osproc, sequtils, strutils,
    times, unittest]

  import runquota_client
  import runquota_core
  import private_daemon_fixture

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    BudgetMilli = 8000
    MaxHoldMillis = 1000

  let limitLoad = 1.5 * float64(max(1, countProcessors()))
  let above = limitLoad + 100.0

  var
    root: string
    socket: string
    daemon: Process

  proc writeAtomic(path, text: string) =
    writeFile(path & ".tmp", text)
    moveFile(path & ".tmp", path)

  proc writePressure(pct: float64) =
    writeAtomic(root / "cpu-pressure", "some avg10=" &
      formatFloat(pct, ffDecimal, 2) & " avg60=0.00 avg300=0.00 total=0\n" &
      "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")

  proc writeLoad(load: float64) =
    writeAtomic(root / "load", formatFloat(load, ffDecimal, 2) &
      " 0.00 0.00 1/100 4242\n")

  root = scratchDir("rqload")
  socket = root / "d.sock"
  # The limit is the default (1.5): the file sets only the CPU gate's keys.
  writeFile(root / "host.toml", "schema = \"runquota.host-config.v1\"\n" &
    "[admission]\n" &
    "pressure-floor = \"2000\"\n" &
    "pressure-max-hold = \"" & $MaxHoldMillis & "ms\"\n" &
    "pressure-hold-grants = \"4\"\n")
  writePressure(50.0)
  writeLoad(above)
  daemon = launchOwned(root, socket, privateEnv(socket),
    daemonArgs(root, socket,
      ["--cpu-milli", $BudgetMilli, "--memory-bytes", $(64'u64 * GiB),
       "--load-file", root / "load"]))
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_SOCKET", socket)
  delEnv("RUNQUOTA_SESSION")
  delEnv("RUNQUOTA_SESSION_PRIORITY")

  proc fixed(cpuMilli: uint32): ResourceRequest =
    resourceRequest("fixed", milliCpu(cpuMilli), bytes(GiB))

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

  proc diagnosticOf(client: var RunQuotaClient; id: LeaseId): string =
    for row in parseJson(client.inspectionJson("leases"))["leases"]:
      if row["id"].getBiggestInt() == BiggestInt(id.value):
        return row["diagnostic"]["message"].getStr()
    ""

  proc settle() =
    ## Past the daemon's read interval (500 ms), so the next pass that needs
    ## a signal reads the file as written.
    sleep(600)

  let heldMessage = "waiting on host load (" &
    formatFloat(above, ffDecimal, 2) & " > " &
    formatFloat(limitLoad, ffDecimal, 2) & ")"

  suite "the host-load ceiling holds every grant":
    test "above the limit neither the floor nor the timer grants":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("ceiling", "1")
      settle()
      # 1: nothing is charged (below the floor), yet a request that cannot
      # wait is refused, with the host load as its reason.
      var refused = false
      try:
        var nowait = session.requestLease(fixed(1000))
        nowait.release()
      except RunQuotaClientError:
        refused = true
        check client.lastDiagnostic.message == heldMessage
      check refused
      # 2: a request that waits is held through several holds.
      let held = session.offerOne(fixed(1000))
      check held.queued
      check client.diagnosticOf(held.lease.id) == heldMessage
      var early = session.nextGrant(4 * MaxHoldMillis)
      check not early.active
      if early.active: early.release()
      let status = client.prediction()
      check status["gate_timer_grants"].getInt() == 0
      let ceiling = status["load_limit"]
      check ceiling["source"].getStr() == root / "load"
      check ceiling["available"].getBool()
      check abs(ceiling["load1"].getFloat() - above) < 0.01
      check ceiling["logical_processors"].getInt() == max(1, countProcessors())
      check ceiling["limit_x"].getFloat() == 1.5
      check abs(ceiling["limit_load"].getFloat() - limitLoad) < 1e-9
      check ceiling["holding"].getBool()
      check ceiling["held"].getInt() == 1
      check ceiling["held_leases"].getElems().mapIt(it.getBiggestInt()) ==
        @[BiggestInt(held.lease.id.value)]
      check ceiling["passes_held"].getInt() >= 2
      # 3: at the limit it is granted at once (within the floor).
      writeLoad(limitLoad)
      settle()
      var granted = session.nextGrant(MaxHoldMillis div 2)
      check granted.active
      if granted.active:
        check granted.id.value == held.lease.id.value
        check not client.prediction()["load_limit"]["holding"].getBool()
        granted.release()
      session.closeSession()

    test "below the limit the floor and the timer grant as before":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("control", "1")
      writeLoad(0.5)
      writePressure(50.0)
      settle()
      # Within the floor: granted at once although the CPU gate is closed.
      var first = session.requestLease(fixed(3000))
      check first.active
      # Above the floor: held on CPU pressure, then granted on the timer.
      let start = getMonoTime()
      let gated = session.offerOne(fixed(1000))
      check gated.queued
      check client.diagnosticOf(gated.lease.id) == "waiting on CPU pressure"
      let timersBefore = client.prediction()["gate_timer_grants"].getInt()
      var timed = session.nextGrant(MaxHoldMillis + 3000)
      check timed.active
      check (getMonoTime() - start).inMilliseconds >= MaxHoldMillis - 100
      check client.prediction()["gate_timer_grants"].getInt() ==
        timersBefore + 1
      check not client.prediction()["load_limit"]["holding"].getBool()
      if timed.active: timed.release()
      first.release()
      session.closeSession()

  daemon.terminate()
  discard daemon.waitForExit(5000)
  daemon.close()
else:
  import ../support/reasoned_skip
  const PosixOnlyReason = "the fixture launches a private daemon on a " &
    "Unix socket; the ceiling's code is shared by every OS, and its " &
    "in-process cases are `t_host_load_ceiling`"
  suite "the host-load ceiling holds every grant":
    test "above the limit neither the floor nor the timer grants":
      skipBecause(PosixOnlyReason)
    test "below the limit the floor and the timer grant as before":
      skipBecause(PosixOnlyReason)
