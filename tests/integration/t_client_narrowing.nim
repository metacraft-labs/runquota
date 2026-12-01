## Client-initiated narrowing and declared plans against a real private
## `runquotad` (protocol minor 16, `ClientNarrowMinor`), driven through the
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
##    it; a target at or above the one in force changes nothing; a lease that
##    did not declare itself resizable, and one named from a connection that
##    did not register its session, are refused with `invalid argument`.
## 5. THE RECORD IS NOT REWRITTEN: the inspected `granted_milli` stays 8
##    through every narrowing. Mutation: lowering `grantCpuMilli` itself
##    makes it 3.
## 6. A DECLARED PLAN is accepted, answered with the target in force, shown
##    by inspection with each phase clamped to the lease's range, and
##    replaced by the next declaration; more than `MaxLeasePlanPhases` is
##    refused by the client before anything is sent. Mutation: not storing
##    the plan shows `null`.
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
  import std/[json, os, osproc, strutils, unittest]

  import runquota_c
  import runquota_client
  import runquota_core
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
      # At or above the target in force: nothing changes.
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
      fixedLease.release()
      lease.release()
      strangerSession.closeSession()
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
      lease.release()
      session.closeSession()

  suite "the C ABI":
    # 7. `rq_lease_narrow` and `rq_lease_declare_plan` (ABI minor 1) reach the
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

  daemon.terminate()
  discard daemon.waitForExit(5000)
  daemon.close()
else:
  import std/unittest
  suite "client-initiated narrowing":
    test "the daemon announces client narrowing":
      # POSIX ONLY HERE, as `t_negotiated_widths` is: the fixture launches a
      # private daemon on a Unix socket. The Windows leg is
      # `t_negotiated_widths_windows`'s counterpart, written on Windows.
      skip()
