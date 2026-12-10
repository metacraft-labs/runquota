## The expected peak on a lease request (`ExpectedMemoryMinor`) against a
## real private `runquotad`, through the real client library, on both
## request paths: `RequestLease` (`requestLease`) and `OfferCandidates`
## (`sendCandidateOffer`, which `requestLeaseWaiting` and so `runquota run`
## use).
##
## WHAT IS GUARDED, each with the mutation that breaks it:
##
## 1. A request with an expected peak and a fresh command stats id is
##    admitted at the hint, and the lease records it (`expected_memory_bytes`,
##    `expected_memory_applied`) on both paths. Mutation: the daemon not
##    copying the hint from the message into `effectiveResources` (either
##    path) leaves the lease at its 128 MiB reservation.
## 2. One offer mixing a candidate with a hint and one without keeps each
##    candidate's own figure. Mutation: the encoder or decoder misaligning
##    the parallel expected-peak block gives the wrong candidate the hint.
## 3. A supplied estimate wins over a hint (case 1 unchanged). Mutation:
##    consulting the hint before the estimate branch.
## 4. A hint no machine can hold is refused, naming the amounts, and is not
##    capped at the budget. Mutation: clamping the hint to the budget grants
##    it.
## 5. A client that believes its daemon predates the minor does not send the
##    hint (`supportsExpectedMemory` false; the lease records none and is
##    admitted at its reservation). Mutation: dropping the minor check in
##    `requestLease` or `sendCandidateOffer`, which against a real older
##    daemon would make it refuse the whole frame.
##
## ONE STAND-IN, JUSTIFIED. Case 5 lowers the CONNECTED client's own record
## of the daemon's minor (`client.capabilities.protocolMinor`) to
## `MemoryPerSlotMinor`, the minor before this one, as an older daemon's
## `HelloOk` would have set it. No test can start a daemon of an older
## minor, and what is under test is the client's decision, which reads only
## that field; the daemon it then talks to is the real one, and is what
## shows the hint did not arrive. Nothing else is mocked: the built
## `runquotad`, a real socket, the real client library.
##
## The rule's learned-row half (the hint sizes a key with history too) is
## covered end to end by `t_run_command` and unit by
## `libs/runquota_daemon/tests/t_expected_memory_hint.nim`.

when defined(posix):
  import std/[json, os, osproc, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import daemon_binary
  import private_daemon_fixture

  const
    MiB = 1024'u64 * 1024'u64
    GiB = 1024'u64 * MiB
    Reservation = 128'u64 * MiB
    BudgetMemory = 8'u64 * GiB

  var
    root: string
    socket: string
    daemon: Process

  root = scratchDir("rqexp")
  socket = root / "d.sock"
  daemon = launchOwned(root, socket, privateEnv(socket),
    daemonArgs(root, socket,
      ["--cpu-milli", "4000", "--memory-bytes", $BudgetMemory]))
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_SOCKET", socket)
  for key in ["RUNQUOTA_SESSION", "RUNQUOTA_SESSION_PRIORITY",
      "RUNQUOTA_PARENT_LEASE", "RUNQUOTA_CLASS"]:
    delEnv(key)

  proc rowOf(client: var RunQuotaClient; id: LeaseId): JsonNode =
    for row in parseJson(client.inspectionJson("leases"))["leases"]:
      if row["id"].getBiggestInt() == BiggestInt(id.value):
        return row
    raise newException(KeyError, "lease " & $id.value & " not listed")

  proc request(key: string): ResourceRequest =
    result = resourceRequest("hint " & key, milliCpu(1000), bytes(Reservation))
    result.commandStatsId = key

  suite "expected peak on a lease request":
    test "the daemon announces expected-peak hints":
      var client = connectDefault()
      defer: client.close()
      check client.supportsExpectedMemory()
      check client.capabilities.protocolMinor >= ExpectedMemoryMinor

    test "RequestLease: a fresh key is admitted at the hint":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("hint test", "0")
      var lease = session.requestLease(
        request("hint/request-fresh").withExpectedMemory(3'u64 * GiB))
      let row = client.rowOf(lease.id)
      check row["resources"]["memory_bytes"].getBiggestInt() ==
        BiggestInt(3'u64 * GiB)
      check row["expected_memory_bytes"].getBiggestInt() ==
        BiggestInt(3'u64 * GiB)
      check row["expected_memory_applied"].getBool()
      lease.release()
      session.closeSession()

    test "a hint below the reservation leaves the reservation, unapplied":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("hint test", "0")
      var lease = session.requestLease(
        request("hint/request-small").withExpectedMemory(16'u64 * MiB))
      let row = client.rowOf(lease.id)
      check row["resources"]["memory_bytes"].getBiggestInt() ==
        BiggestInt(Reservation)
      check row["expected_memory_bytes"].getBiggestInt() ==
        BiggestInt(16'u64 * MiB)
      check not row["expected_memory_applied"].getBool()
      lease.release()
      session.closeSession()

    test "OfferCandidates: one offer, a candidate with a hint and one without":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("hint test", "0")
      let hinted = toCandidate(101'u64,
        request("hint/offer-a").withExpectedMemory(2'u64 * GiB))
      let plain = toCandidate(102'u64, request("hint/offer-b"))
      let requestId = session.sendCandidateOffer([plain, hinted])
      let decisions = session.receiveCandidateDecisions(requestId)
      check decisions.len == 2
      var seen = 0
      for decision in decisions:
        check decision.lease.active and not decision.queued
        let row = client.rowOf(decision.lease.id)
        if decision.clientCandidateId == 101'u64:
          inc seen
          check row["resources"]["memory_bytes"].getBiggestInt() ==
            BiggestInt(2'u64 * GiB)
          check row["expected_memory_bytes"].getBiggestInt() ==
            BiggestInt(2'u64 * GiB)
          check row["expected_memory_applied"].getBool()
        elif decision.clientCandidateId == 102'u64:
          inc seen
          check row["resources"]["memory_bytes"].getBiggestInt() ==
            BiggestInt(Reservation)
          check row["expected_memory_bytes"].getBiggestInt() == 0
          check not row["expected_memory_applied"].getBool()
      check seen == 2
      for decision in decisions:
        var lease = decision.lease
        lease.release()
      session.closeSession()

    test "a supplied estimate wins over a hint":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("hint test", "0")
      var lease = session.requestLeaseWaiting(request("hint/estimate")
        .withEstimate(512'u64 * MiB).withExpectedMemory(3'u64 * GiB))
      let row = client.rowOf(lease.id)
      check row["resources"]["memory_bytes"].getBiggestInt() ==
        BiggestInt(512'u64 * MiB)
      check row["expected_memory_bytes"].getBiggestInt() ==
        BiggestInt(3'u64 * GiB)
      check not row["expected_memory_applied"].getBool()
      lease.release()
      session.closeSession()

    test "a hint no machine can hold is refused with the amounts, " &
        "not capped":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("hint test", "0")
      var refused = ""
      try:
        discard session.requestLease(
          request("hint/too-large").withExpectedMemory(64'u64 * GiB))
      except RunQuotaClientError as error:
        refused = error.msg
      checkpoint refused
      check "exceeds machine memory budget" in refused
      check "64 GiB" in refused
      session.closeSession()

    test "to a daemon below the minor the hint is not sent":
      var client = connectDefault()
      defer: client.close()
      # The client's own record of the daemon's minor, as an older daemon's
      # `HelloOk` would have left it (see the header).
      client.capabilities.protocolMinor = MemoryPerSlotMinor
      check not client.supportsExpectedMemory()
      var session = client.registerSession("hint test", "0")
      var direct = session.requestLease(
        request("hint/old-request").withExpectedMemory(3'u64 * GiB))
      var offered = session.requestLeaseWaiting(
        request("hint/old-offer").withExpectedMemory(3'u64 * GiB))
      for id in [direct.id, offered.id]:
        let row = client.rowOf(id)
        check row["resources"]["memory_bytes"].getBiggestInt() ==
          BiggestInt(Reservation)
        check row["expected_memory_bytes"].getBiggestInt() == 0
        check not row["expected_memory_applied"].getBool()
      direct.release()
      offered.release()
      session.closeSession()

  stopOwned(daemon)
  removeDir(root)
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_expected_memory_requests", "POSIX",
    "its fixture drives a private runquotad over a Unix-domain socket; the hint's codec and daemon rule are platform-neutral and covered by tests/compatibility/t_expected_memory_codec.nim and libs/runquota_daemon/tests/t_expected_memory_hint.nim")
