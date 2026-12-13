## A command whose peak depends on state outside the command gets no learned
## memory cap (`StateDependentPeakMinor`), end to end over the real protocol.
##
## THE CASE. Measured on a Linux workstation with cargo 1.95, codetracer's plugin host engine
## (`cargo build --locked --release --no-default-features --features wasmi`):
## a cold compile peaks at 1.3 GiB, an up-to-date rerun at 25.4 MiB. After
## `MinLearnedCapFinishes` up-to-date runs the learned cap is the 1 GiB floor,
## and the next run that compiles is killed. Only the client knows its command
## keeps state (cargo's target directory), so the request says so.
##
## WHAT IS GUARDED, each with the mutation that turns it red:
##
## 1. After three no-op successes (25.4 MiB) a request marked
##    `withStateDependentPeak` is granted the budget-basis cap, which holds the
##    1.3 GiB real peak, on both request paths (`RequestLease` and
##    `OfferCandidates`); the lease records the mark (`state_dependent_peak`).
##    Mutation: the daemon not copying the bit onto the lease, or
##    `grantMemoryCap` ignoring it, grants the 1 GiB learned cap.
## 2. An unmarked request of the same command still gets the learned cap: the
##    arming and floor rules stand for every other command. Mutation: dropping
##    the learned basis altogether.
## 3. A marked lease's successful finish still raises the row's maximum.
##    Mutation: skipping `learnFromFinish` for marked leases.
## 4. A client that believes its daemon predates the minor does not send the
##    bit (`supportsStateDependentPeak` false): the lease records none and is
##    capped from its history. Mutation: dropping the minor check in
##    `requestLease` or `sendCandidateOffer`, which against a real older
##    daemon would make it refuse the whole frame.
##
## ONE STAND-IN, JUSTIFIED. Case 4 lowers the CONNECTED client's own record of
## the daemon's minor (`client.capabilities.protocolMinor`) to `IdentityMinor`,
## the minor before this one, as an older daemon's `HelloOk` would have set
## it. No test can start a daemon of an older minor, and what is under test is
## the client's decision, which reads only that field; the daemon it then
## talks to is the real one, and is what shows the bit did not arrive. The
## finishes are sent by the ordinary client library with chosen figures
## (`tests/support/rqm_daemon.nim` says why that is a real client). No mocks.

when defined(posix):
  import std/[json, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import rqm_daemon

  const
    NoOpPeak = 25'u64 * MiB + 410'u64 * 1024'u64 # 25.4 MiB
    RealPeak = 1331'u64 * MiB                    # 1.3 GiB

  proc rowOf(client: var RunQuotaClient; id: LeaseId): JsonNode =
    for row in parseJson(client.inspectionJson("leases"))["leases"]:
      if row["id"].getBiggestInt() == BiggestInt(id.value):
        return row
    raise newException(KeyError, "lease " & $id.value & " not listed")

  proc noOpRuns(session: var RunQuotaSession; key: string) =
    ## As many up-to-date successes of `key` as arm a learned cap.
    for _ in 1 .. int(MinLearnedCapFinishes):
      var lease = session.requestLease(request(key, 1'u64 * GiB))
      lease.finishWith(succeeded(), peakBytes = NoOpPeak,
        capBlock = measured(lease.memoryCap.capBytes, NoOpPeak,
          lease.memoryCap.basis))

  suite "a state-dependent peak gets no learned cap":
    test "the daemon announces the minor":
      let daemon = startRqmDaemon("rqmsdp0")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      check client.supportsStateDependentPeak()
      check client.capabilities.protocolMinor >= StateDependentPeakMinor

    test "after three no-op runs: marked gets the budget, unmarked the floor":
      let daemon = startRqmDaemon("rqmsdp1")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession(SessionName, "0")
      session.noOpRuns("cargo")
      check client.learnedRow("cargo").figure("max_observed_peak_bytes") ==
        NoOpPeak

      # Unmarked: the learned cap, at its floor, below the real peak -- the
      # kill the issue reports.
      var plain = session.requestLease(request("cargo", 1'u64 * GiB))
      check plain.memoryCap.basis == mcbLearned
      check plain.memoryCap.capBytes == MinLearnedMemoryCapBytes
      check plain.memoryCap.capBytes < RealPeak
      check not client.rowOf(plain.id)["state_dependent_peak"].getBool()
      plain.release()

      # Marked, through `RequestLease`: the free budget, which holds it.
      var direct = session.requestLease(
        request("cargo", 1'u64 * GiB).withStateDependentPeak())
      checkpoint "cap " & $direct.memoryCap.capBytes & " basis " &
        $direct.memoryCap.basis
      check direct.memoryCap.basis == mcbBudget
      check direct.memoryCap.capBytes == BudgetBytes
      check direct.memoryCap.capBytes >= RealPeak
      # The largest successful peak is still reported beside the cap.
      check direct.memoryCap.previousMaxBytes == NoOpPeak
      check client.rowOf(direct.id)["state_dependent_peak"].getBool()

      # Marked, through `OfferCandidates` beside an unmarked candidate of
      # the same command, while `direct` holds 1 GiB of the budget.
      let marked = toCandidate(201'u64,
        request("cargo", 1'u64 * GiB).withStateDependentPeak())
      let unmarked = toCandidate(202'u64, request("cargo", 1'u64 * GiB))
      let requestId = session.sendCandidateOffer([unmarked, marked])
      let decisions = session.receiveCandidateDecisions(requestId)
      check decisions.len == 2
      var seen = 0
      for decision in decisions:
        check decision.lease.active and not decision.queued
        let cap = decision.lease.memoryCap
        if decision.clientCandidateId == 201'u64:
          inc seen
          check cap.basis == mcbBudget
          check cap.capBytes >= RealPeak
          check client.rowOf(decision.lease.id)["state_dependent_peak"].getBool()
        elif decision.clientCandidateId == 202'u64:
          inc seen
          check cap.basis == mcbLearned
          check cap.capBytes == MinLearnedMemoryCapBytes
          check not client.rowOf(decision.lease.id)[
              "state_dependent_peak"].getBool()
      check seen == 2
      for decision in decisions:
        var lease = decision.lease
        lease.release()

      # The marked run compiles, at its real peak, and succeeds: it is
      # learned as any other finish, so M follows it.
      direct.finishWith(succeeded(), peakBytes = RealPeak,
        capBlock = measured(direct.memoryCap.capBytes, RealPeak,
          direct.memoryCap.basis))
      check client.learnedRow("cargo").figure("max_observed_peak_bytes") ==
        RealPeak
      session.closeSession()

    test "a declaration larger than the free budget still governs":
      let daemon = startRqmDaemon("rqmsdp2")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession(SessionName, "0")
      session.noOpRuns("declared")
      # 12 GiB of the 16 held elsewhere leaves 4 GiB free; a declared 6 GiB
      # is the larger, so the marked lease's cap is the declaration, as for a
      # command with no recorded maximum.
      var other = session.requestLease(request("other", 12'u64 * GiB))
      let declare = daemon.rqmCli(["expect-growth", "declared", "--to", "6G"])
      checkpoint declare.output
      check declare.code == 0
      var marked = session.requestLease(
        request("declared", 1'u64 * GiB).withStateDependentPeak())
      check marked.memoryCap.basis == mcbDeclared
      check marked.memoryCap.capBytes == 6'u64 * GiB
      marked.release()
      other.release()
      session.closeSession()

    test "to a daemon below the minor the bit is not sent":
      let daemon = startRqmDaemon("rqmsdp3")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession(SessionName, "0")
      session.noOpRuns("old")
      # The client's own record of the daemon's minor, as an older daemon's
      # `HelloOk` would have left it (see the header).
      client.capabilities.protocolMinor = IdentityMinor
      check not client.supportsStateDependentPeak()
      var direct = session.requestLease(
        request("old", 1'u64 * GiB).withStateDependentPeak())
      var offered = session.requestLeaseWaiting(
        request("old", 1'u64 * GiB).withStateDependentPeak())
      for lease in [direct, offered]:
        check not client.rowOf(lease.id)["state_dependent_peak"].getBool()
        check lease.memoryCap.basis == mcbLearned
      direct.release()
      offered.release()
      session.closeSession()

when not defined(posix):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_rqm_state_dependent_peak", "POSIX",
    "its fixtures drive a private runquotad over a Unix-domain socket; the bit's codec and the daemon's rule are platform-neutral and covered by tests/compatibility/t_state_dependent_peak_codec.nim and libs/runquota_daemon/tests/t_learned_cap_from_a_run_that_did_no_work.nim")
