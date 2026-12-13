## Client-initiated narrowing and declared plans against a real private
## `runquotad` (protocol minor 21, `ClientNarrowMinor`), driven through the
## Nim client library.
##
## WHAT IS GUARDED, each with the mutation that breaks it:
##
## 1. THE HOLDER GIVES WIDTH BACK, BELOW ITS GRANT: a lease granted 8 of 8
##    slots narrows itself to 3; the charge follows the tokens it reports,
##    and a waiter for 5 is granted once it reports 3. Mutation: ignoring
##    `LeaseNarrow` (target unchanged) keeps the charge at 8 and the waiter
##    waits.
## 2. GIVING WIDTH BACK SETS THE FLOOR: once the waiter has gone, free slots
##    are not handed straight back by the end-of-pass widening (the width it
##    grows towards is the new target), and the inspected floor is 3.
##    Mutation: not lowering `growWantedMilli` widens the lease back to 8 as
##    soon as the waiter releases.
## 3. WIDTH GAINED AGAIN IS LENT: after `requestGrow(8)` the lease is widened
##    into free slots, and a new waiter makes the daemon narrow it back to
##    its floor of 3 -- below the original grant of 8 -- and the waiter is
##    granted. Mutation: narrowing for a waiter only down to the original
##    grant (`narrowFor` reading `grantCpuMilli`) leaves the waiter queued.
## 4. CLAMPS AND REFUSALS: a target below the range's minimum is raised to
##    it, and one below what the lease's own sub-leases hold is raised to
##    that (mutation: dropping `subHeldCpuMilli` from the clamp narrows to
##    the minimum), and the sub-lease itself is recorded at the width it was
##    granted (mutation: dropping the fallback in `grantQueuedLease` that
##    records a sub-lease's grant shows 0); a target above the one in force
##    leaves the target and the floor where they are; a lease that did not declare
##    itself resizable, and one named from a connection that did not
##    register its session, are refused with `invalid argument`, for a
##    narrowing and for a plan alike.
## 4a. A NARROWING AT OR ABOVE THE TARGET LOWERS THE WIDTH IT GROWS TOWARDS:
##    a lease granted 4 of a wanted 8 that narrows to 6 is widened to 6, not
##    8, once slots free up, and its floor stays 4. Mutation: ignoring a
##    narrowing at or above the target keeps the wanted width at 8.
## 5. THE RECORD IS NOT REWRITTEN: the inspected `granted_milli` stays 8
##    through every narrowing. Mutation: lowering `grantCpuMilli` itself
##    makes it 3. And the execution row a finished lease leaves in the
##    observation store records the width it was granted, 8, not the 3 it
##    narrowed itself to (a second private daemon, with capture on).
##    Mutation: recording the lease's charge at its finish
##    (`resources.cpu`) stores 3.
## 6. A DECLARED PLAN is accepted, answered with the target in force, shown
##    by inspection with each phase clamped to the lease's range, and
##    replaced by the next declaration, and cleared by an empty one; more
##    than `MaxLeasePlanPhases` is refused by the client before anything is
##    sent. Mutation: not storing the plan shows `null` (and keeping the old
##    plan for an empty declaration fails the clearing check).
##
## How a plan feeds predictive admission is pinned in
## `libs/runquota_daemon/tests/t_predictive_admission_rules.nim` (the
## arithmetic) and `libs/runquota_daemon/tests/t_declared_plan_forecast.nim`
## (that a lease's plan reaches its forecast).
##
## NO MOCKS: the built `runquotad`, a real socket, the real client library.
## As in `t_negotiated_widths`, the CPU pressure signal is read from a file
## this test holds low, so the shared host's real pressure cannot stop the
## widening case 3 relies on.

when defined(posix):
  import std/[json, options, os, osproc, strutils, unittest]

  import runquota_c
  import runquota_client
  import runquota_core
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import private_daemon_fixture

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    BudgetMilli = 8000

  var
    root: string
    socket: string
    daemon: Process

  proc writePressure(pct: float64) =
    let path = root / "psi"
    writeFile(path & ".tmp", "some avg10=" & formatFloat(pct, ffDecimal, 2) &
      " avg60=0.00 avg300=0.00 total=0\n" &
      "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
    moveFile(path & ".tmp", path)

  root = scratchDir("rqnarrow")
  socket = root / "d.sock"
  writePressure(0.0)
  daemon = launchOwned(root, socket, privateEnv(socket),
    daemonArgs(root, socket,
      ["--cpu-milli", $BudgetMilli, "--memory-bytes", $(64'u64 * GiB),
       "--cpu-pressure-file", root / "psi"]))
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_SOCKET", socket)
  delEnv("RUNQUOTA_SESSION")
  delEnv("RUNQUOTA_SESSION_PRIORITY")

  proc ranged(minMilli, prefMilli: uint32;
              resizable = false): ResourceRequest =
    resourceRequest("ranged", milliCpu(prefMilli), bytes(GiB)).withWidthRange(
      milliCpu(minMilli), milliCpu(prefMilli), resizable)

  proc offerOne(session: var RunQuotaSession;
                request: ResourceRequest): OfferedLease =
    let offered = session.offerCandidates([toCandidate(1'u64, request)])
    doAssert offered.len == 1
    offered[0]

  proc awaitGrant(session: var RunQuotaSession; polls = 200): RunQuotaLease =
    for _ in 0 ..< polls:
      for grant in session.pollNextGrant():
        if not grant.queued and grant.lease.active:
          return grant.lease
      sleep(10)
    raise newException(RunQuotaClientError, "no grant arrived")

  proc widthOf(client: var RunQuotaClient; lease: RunQuotaLease): JsonNode =
    for row in parseJson(client.inspectionJson("leases"))["leases"]:
      if row["id"].getBiggestInt() == BiggestInt(lease.id.value):
        return row["width"]
    raise newException(KeyError, "lease " & $lease.id.value & " not listed")

  proc chargeOf(client: var RunQuotaClient; lease: RunQuotaLease): int =
    for row in parseJson(client.inspectionJson("leases"))["leases"]:
      if row["id"].getBiggestInt() == BiggestInt(lease.id.value):
        return row["resources"]["cpu_milli"].getInt()
    -1

  proc refusalOf(client: var RunQuotaClient; body: proc ()): DiagnosticCode =
    try:
      body()
      diagOk
    except RunQuotaClientError:
      client.lastDiagnostic.code

  suite "client-initiated narrowing":
    test "the daemon announces client narrowing":
      var client = connectDefault()
      defer: client.close()
      check client.supportsClientNarrowing()
      check client.capabilities.protocolMinor >= ClientNarrowMinor

    test "the holder gives width back below its grant, and that is its floor":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("engine", "1")
      var otherSession = client.registerSession("waiters", "1")
      var lease = session.requestLease(ranged(2000, 8000, resizable = true))
      check lease.resources.cpu.value == 8000'u32
      discard lease.reportResized(milliCpu(8000))
      check client.chargeOf(lease) == 8000

      # 1: give width back to 3; charged at 8 until the tokens come back.
      var answer = lease.narrowTo(milliCpu(3000))
      check answer.cpuTargetMilli == 3000'u32
      check answer.cpuChargedMilli == 8000'u32
      let waiter = otherSession.offerOne(resourceRequest("waiter",
        milliCpu(5000), bytes(GiB)))
      check waiter.queued
      answer = lease.reportResized(milliCpu(3000))
      check answer.cpuChargedMilli == 3000'u32
      var granted = otherSession.awaitGrant(polls = 5)
      check granted.resources.cpu.value == 5000'u32
      # 5: the record keeps the grant; the floor is the new target.
      check client.widthOf(lease)["granted_milli"].getInt() == 8000
      check client.widthOf(lease)["floor_milli"].getInt() == 3000

      # 2: the waiter leaves; the free slots are not handed back unasked.
      granted.release()
      answer = lease.reportResized(milliCpu(3000))
      check answer.cpuTargetMilli == 3000'u32
      check client.widthOf(lease)["target_milli"].getInt() == 3000

      # 3: asked for again, it is widened -- and that width is lent: a new
      # waiter narrows it back to the floor of 3, below the grant of 8.
      discard lease.requestGrow(milliCpu(8000))
      answer = lease.reportResized(milliCpu(3000))
      check answer.cpuTargetMilli == 8000'u32
      discard lease.reportResized(milliCpu(8000))
      let second = otherSession.offerOne(resourceRequest("second",
        milliCpu(5000), bytes(GiB)))
      check second.queued
      check client.widthOf(lease)["target_milli"].getInt() == 3000
      discard lease.reportResized(milliCpu(3000))
      var secondLease = otherSession.awaitGrant(polls = 5)
      check secondLease.resources.cpu.value == 5000'u32
      secondLease.release()
      lease.release()
      otherSession.closeSession()
      session.closeSession()

    test "clamps and refusals":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("clamps", "1")
      var lease = session.requestLease(ranged(2000, 6000, resizable = true))
      check lease.resources.cpu.value == 6000'u32
      # Below the minimum: raised to it.
      check lease.narrowTo(milliCpu(500)).cpuTargetMilli == 2000'u32
      # Above the target in force: the target stays.
      check lease.narrowTo(milliCpu(6000)).cpuTargetMilli == 2000'u32
      check client.widthOf(lease)["floor_milli"].getInt() == 2000
      # Not resizable: refused.
      var fixedLease = session.requestLease(resourceRequest("fixed",
        milliCpu(1000), bytes(GiB)))
      check client.refusalOf(proc () =
        discard fixedLease.narrowTo(milliCpu(500))) == diagInvalidArgument
      # Another connection naming this session's lease, with the owner's
      # session id: refused, and the target is unchanged.
      var stranger = connectDefault()
      defer: stranger.close()
      var strangerSession = stranger.registerSession("stranger", "1")
      var forged = RunQuotaSession(client: addr stranger, id: session.id,
        active: true)
      var stolen = lease
      stolen.session = addr forged
      var refusedForged = false
      try:
        discard stolen.narrowTo(milliCpu(2000))
      except RunQuotaClientError:
        refusedForged = true
        check stranger.lastDiagnostic.code == diagInvalidArgument
      check refusedForged
      check client.widthOf(lease)["target_milli"].getInt() == 2000
      # A plan from that connection is refused the same way, and none is
      # stored.
      var refusedPlan = false
      try:
        discard stolen.declarePlan([LeasePlanPhase(cpuMilli: 2000,
          expectedMillis: 0)])
      except RunQuotaClientError:
        refusedPlan = true
        check stranger.lastDiagnostic.code == diagInvalidArgument
      check refusedPlan
      check client.widthOf(lease)["plan"].kind == JNull
      fixedLease.release()
      lease.release()
      # A released lease is refused with its own diagnostic, not one an
      # earlier call left (the C ABI maps a failure by it). Mutation: raising
      # without setting `lastDiagnostic` leaves the stale `denied`.
      client.lastDiagnostic = diagnostic(diagDenied, "left by an earlier call")
      check client.refusalOf(proc () =
        discard lease.narrowTo(milliCpu(2000))) == diagInvalidArgument
      strangerSession.closeSession()
      session.closeSession()

    test "a narrowing is clamped to what the lease's sub-leases hold":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("parent", "1")
      var lease = session.requestLease(ranged(2000, 6000, resizable = true))
      check lease.resources.cpu.value == 6000'u32
      var child = session.requestSubLeaseWaiting(
        lease.parentLeaseReference(), "child", "",
        milliCpu(3000), milliCpu(3000), bytes(GiB div 2), maxPolls = 50)
      check child.resources.cpu.value == 3000'u32
      check client.widthOf(child)["granted_milli"].getInt() == 3000
      # Below the sub-lease's 3: raised to it, not to the minimum of 2.
      check lease.narrowTo(milliCpu(1000)).cpuTargetMilli == 3000'u32
      check client.widthOf(lease)["floor_milli"].getInt() == 3000
      child.release()
      lease.release()
      session.closeSession()

    test "a narrowing at or above the target lowers the width it grows to":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("engine-tail", "1")
      var blocker = session.requestLease(resourceRequest("blocker",
        milliCpu(4000), bytes(GiB)))
      var lease = session.requestLease(ranged(2000, 8000, resizable = true))
      check lease.resources.cpu.value == 4000'u32
      check client.widthOf(lease)["wanted_milli"].getInt() == 8000
      # Six is above the target of four: the target stays, the wanted width
      # comes down to six, and nothing was given back.
      check lease.narrowTo(milliCpu(6000)).cpuTargetMilli == 4000'u32
      check client.widthOf(lease)["wanted_milli"].getInt() == 6000
      check client.widthOf(lease)["floor_milli"].getInt() == 4000
      # With the blocker gone, it is widened to six, not to eight.
      blocker.release()
      check lease.reportResized(milliCpu(4000)).cpuTargetMilli == 6000'u32
      lease.release()
      session.closeSession()

  suite "declared plans":
    test "a plan is stored clamped, replaced by the next, bounded":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("planner", "1")
      var lease = session.requestLease(ranged(2000, 6000, resizable = true))
      let answer = lease.declarePlan([
        LeasePlanPhase(cpuMilli: 9000, expectedMillis: 4000),
        LeasePlanPhase(cpuMilli: 500, expectedMillis: 0)])
      check answer.cpuTargetMilli == 6000'u32
      var plan = client.widthOf(lease)["plan"]
      check plan.kind == JArray
      check plan.len == 2
      check plan[0]["cpu_milli"].getInt() == 6000
      check plan[0]["expected_millis"].getInt() == 4000
      check plan[1]["cpu_milli"].getInt() == 2000
      check plan[1]["expected_millis"].getInt() == 0
      # Replaced, not appended.
      discard lease.declarePlan([LeasePlanPhase(cpuMilli: 3000,
        expectedMillis: 0)])
      plan = client.widthOf(lease)["plan"]
      check plan.len == 1
      check plan[0]["cpu_milli"].getInt() == 3000
      # More than the bound: refused before anything is sent.
      var tooMany: seq[LeasePlanPhase] = @[]
      for _ in 0 .. MaxLeasePlanPhases:
        tooMany.add(LeasePlanPhase(cpuMilli: 2000, expectedMillis: 100))
      check client.refusalOf(proc () =
        discard lease.declarePlan(tooMany)) == diagInvalidArgument
      check client.widthOf(lease)["plan"].len == 1
      # An empty declaration clears the plan.
      discard lease.declarePlan(newSeq[LeasePlanPhase]())
      check client.widthOf(lease)["plan"].kind == JNull
      lease.release()
      session.closeSession()

  suite "the C ABI":
    # 7. `rq_lease_narrow` and `rq_lease_declare_plan` (ABI minor 2) reach the
    #    daemon and map its answer to a status by code. A v1 request cannot
    #    ask for a resizable lease, so through the C ABI today the calls are
    #    refused for the lease they can get (`RQ_ERR_INVALID_ARGUMENT` from
    #    the daemon, not a word match on its message), a phase count above
    #    the bound is refused before anything is sent, and NULL arguments are
    #    refused. Mutation: the old message-matching status map turns the
    #    daemon's "lease is not a running resizable host lease" into
    #    `RQ_ERR_INVALID_ARGUMENT` only by luck of wording; mapping every
    #    failure to `RQ_ERR_PROTOCOL` fails the first check.
    test "the C calls refuse a fixed lease, too many phases and NULL":
      var client: ptr RqClient
      check rq_client_connect_default(addr client) == rqOk
      var session: ptr RqSession
      let name = "c-abi"
      check rq_session_register(client, name.cstring, csize_t(name.len),
        addr session) == rqOk
      let label = "c-fixed"
      var request = RqResourceRequestV1(size: rq_resource_request_v1_size(),
        labelPtr: label.cstring, labelLen: csize_t(label.len),
        cpuMilliSlots: 1000, memoryBytes: GiB)
      var lease: ptr RqLease
      check rq_lease_request(session, addr request, addr lease) == rqOk
      var target = 0'u32
      check rq_lease_narrow(lease, 500, addr target) == rqErrInvalidArgument
      var phases: array[MaxLeasePlanPhases + 1, RqLeasePlanPhase]
      check rq_lease_declare_plan(lease, addr phases[0],
        csize_t(phases.len), addr target) == rqErrInvalidArgument
      check rq_lease_declare_plan(lease, addr phases[0], 1,
        addr target) == rqErrInvalidArgument
      check rq_lease_narrow(nil, 500, addr target) == rqErrInvalidArgument
      check rq_lease_declare_plan(lease, nil, 2,
        addr target) == rqErrInvalidArgument
      check rq_lease_release(lease) == rqOk
      check rq_session_close(session) == rqOk
      check rq_client_close(client) == rqOk

  suite "the execution row":
    test "a narrowed lease's row records the width it was granted":
      # A SECOND PRIVATE DAEMON, WITH CAPTURE ON: the one above runs with
      # capture off (`daemonArgs`), so it writes no execution rows.
      let storeRoot = scratchDir("rqnarrowrow")
      let storeSocket = storeRoot / "d.sock"
      let store = storeRoot / "observations.sqlite3"
      # The fixture's arguments without `--no-write-stats`, which capture
      # refuses ("contradicts"): this daemon is here to write.
      var recorderArgs: seq[string] = @[]
      for arg in daemonArgs(storeRoot, storeSocket,
          ["--cpu-milli", $BudgetMilli, "--memory-bytes", $(64'u64 * GiB),
           "--observation-db", store, "--measurement", "capture=on"]):
        if arg != "--no-write-stats":
          recorderArgs.add(arg)
      var recorder = launchOwned(storeRoot, storeSocket, privateEnv(
          storeSocket),
        recorderArgs)
      # STOPPED ONCE: the test stops it to flush the store before reading
      # it, and `defer` stops it only when the test failed before that.
      var recorderStopped = false
      defer:
        if not recorderStopped:
          stopOwned(recorder)
        removeDir(storeRoot)
      putEnv("RUNQUOTA_SOCKET", storeSocket)
      defer: putEnv("RUNQUOTA_SOCKET", socket)
      # CAPTURE IS AWAITED ON A CONNECTION OF ITS OWN: the daemon records an
      # owner's `users` row when that owner connects, and an owner first seen
      # before capture came on gets none until it connects again, so the
      # executions of a connection opened earlier are refused.
      var captureOn = false
      for _ in 0 ..< 600:
        var probe = connectDefault()
        let text = probe.inspectionJson("observations")
        probe.close()
        if "\"capture_enabled\":true" in text:
          captureOn = true
          break
        sleep(50)
      check captureOn
      var client = connectDefault()
      var clientClosed = false
      defer:
        if not clientClosed:
          client.close()
      var session = client.registerSession("recorded", "1")
      var lease = session.requestLease(ranged(2000, 8000, resizable = true))
      check lease.resources.cpu.value == 8000'u32
      check lease.narrowTo(milliCpu(3000)).cpuTargetMilli == 3000'u32
      check lease.reportResized(milliCpu(3000)).cpuChargedMilli == 3000'u32
      # A finish is accepted only for a running lease.
      lease.markStarting()
      lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
      lease.finish()
      lease.release()
      session.closeSession()
      # WRITTEN BEFORE IT IS STOPPED: the run row and the execution row are
      # queued and written by the store's writer thread; the inspection's
      # `queued` counts the rows it has written.
      var written = 0'i64
      var observations = ""
      for _ in 0 ..< 200:
        observations = client.inspectionJson("observations")
        written = parseJson(observations)["observations"][
            "queued"].getBiggestInt()
        if written >= 2:
          break
        sleep(50)
      checkpoint "observations before the stop: " & observations
      check written >= 2
      # THE CONNECTION IS CLOSED BEFORE THE DAEMON IS STOPPED: its orderly
      # shutdown joins the connection workers before it drains the writer,
      # so a client still connected holds it until it is killed, and the row
      # is lost with it (measured: exit 137, no row).
      client.close()
      clientClosed = true
      # Stopped here, and its exit code kept: the store is complete only
      # after an orderly shutdown has drained the writer (exit 0).
      recorder.terminate()
      let exitCode = recorder.waitForExit(30_000)
      checkpoint "the capture daemon exited " & $exitCode & ", saying: " &
        recorder.output()
      check exitCode == 0
      stopOwned(recorder)
      recorderStopped = true
      var rows: seq[ExecutionRow] = @[]
      let readBack = openObservationStore(store)
      for row in readBack.readExecutions():
        rows.add(row)
      checkpoint "runs in the store: " & $readBack.readRuns().len
      check rows.len == 1
      if rows.len == 1:
        check rows[0].cpuGrantedMilli == some(8000'i64)

  daemon.terminate()
  discard daemon.waitForExit(5000)
  daemon.close()
else:
  # POSIX ONLY HERE, as `t_negotiated_widths` is: the fixture launches a
  # private daemon on a Unix socket. The Windows leg is
  # `t_negotiated_widths_windows`'s counterpart, written on Windows. The one
  # skipped case carries its capability record, which the runner requires of
  # every skip (scripts/test_case_verdict.sh).
  import ../support/reasoned_skip
  platformUnavailable(
    "t_client_narrowing", "POSIX",
    "its fixture launches a private runquotad on a Unix-domain socket; the Windows named-pipe daemon's widths are tested by t_negotiated_widths_windows")
