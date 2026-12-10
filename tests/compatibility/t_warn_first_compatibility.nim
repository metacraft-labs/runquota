## Warn first, kill at the budget (protocol minor `WarnFirstMinor`, 28),
## and what an older peer sees.
##
## A learned or declared cap is a warning threshold. The grant also carries
## the KILL FIGURE K = min(B, max(cap, B − H)): the memory admission had not
## promised to anyone else when the lease was granted. K follows the cap
## block (after the provenance when both are present), flagged by
## `DecisionCapKillBit`.
##
## WHAT IS GUARDED:
##
## * `grantMemoryCap` computes K for a `learned` and a `declared` cap, never
##   below the cap and never above B, and none for a `budget` cap, whose cap
##   already is B − H. Mutations: K = the cap (no headroom: today's kill),
##   K = B (H ignored), K for a budget cap.
## * K round-trips in a grant and in a decision batch, with and without the
##   provenance. Mutation: writing K before the provenance.
## * AN OLDER CLIENT (minor 17-27) would kill at the cap it is sent, so the
##   daemon sends it K as a `budget` cap: bytes such a client decodes, and
##   no kill below K. Mutation: sending the learned cap unchanged (the
##   client kills at 2 × M, the defect this minor fixes).
## * A real runquotad, a learned cap armed by three measured successes (its
##   corroborated peak): the
##   current client gets the learned cap and K = B − H; with another lease
##   holding memory, K drops by what it holds (anti-vacuity for H); a
##   minor-27 client gets K as a budget cap.

import std/[options, os, unittest]

import runquota_codec
import runquota_core
import runquota_protocol
import runquota_daemon/memory_caps
import runquota_persistence/types

const GiBytes = 1'u64 shl 30

proc capWith(provenance: bool; kill: uint64): GrantMemoryCap =
  result = GrantMemoryCap(known: true, capBytes: 2'u64 * GiBytes,
    basis: mcbLearned, previousMaxBytes: GiBytes, factorMilli: 2_000'u32,
    budgetBytes: 16'u64 * GiBytes, killBytes: kill)
  if provenance:
    result.provenanceKnown = true
    result.previousMaxUnixMillis = 1_796_332_440_000'u64
    result.previousMaxSession = "build-once"

proc granted(cap: GrantMemoryCap): LeaseGrantedMessage =
  LeaseGrantedMessage(sessionId: sessionId(7), leaseId: leaseId(10),
    resources: resourceVector(milliCpu(3000), bytes(1024'u64)), memoryCap: cap)

proc minor27DecodesGranted(payload: string): bool =
  ## A minor 17-27 client's `decodeLeaseGranted`: the flags word, the cap
  ## block when bit 1 says so, the provenance when bit 2 says so, and
  ## nothing after them.
  var r = reader(payload)
  var sessionRaw, leaseRaw, u64v: uint64
  var resources: ResourceVector
  var flags, u32v: uint32
  var u8v: uint8
  var text: string
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if not r.readResourceVector(resources): return false
  if r.remaining != 0:
    if not r.readU32(flags): return false
    if (flags and 2'u32) != 0'u32:
      if not r.readU64(u64v): return false
      if not r.readU8(u8v): return false
      if not r.readU64(u64v): return false
      if not r.readU32(u32v): return false
      if not r.readU64(u64v): return false
      if (flags and 4'u32) != 0'u32:
        if not r.readU64(u64v): return false
        if not r.readString(text): return false
  r.remaining == 0

suite "the kill figure at the grant":
  test "a learned cap: K is the memory not promised to others, at least the cap":
    # B 16 GiB, 4 GiB held by others: K = 12 GiB above a 2 GiB cap.
    let learned = grantMemoryCap(GiBytes, 0'u64, 16'u64 * GiBytes,
      4'u64 * GiBytes, 2_000'u32)
    check learned.basis == mcbLearned
    check learned.capBytes == 2'u64 * GiBytes
    check learned.killBytes == 12'u64 * GiBytes
    # Others hold 15 GiB: B − H is 1 GiB, below the cap, so K is the cap.
    let short = grantMemoryCap(GiBytes, 0'u64, 16'u64 * GiBytes,
      15'u64 * GiBytes, 2_000'u32)
    check short.killBytes == short.capBytes
    # Others hold more than B: K is still the cap, never 0.
    let over = grantMemoryCap(GiBytes, 0'u64, 16'u64 * GiBytes,
      20'u64 * GiBytes, 2_000'u32)
    check over.killBytes == over.capBytes

  test "a declared cap: K too; a budget cap: none, its cap is the kill":
    let declaredOverLearned = grantMemoryCap(GiBytes, 8'u64 * GiBytes,
      16'u64 * GiBytes, 2'u64 * GiBytes, 2_000'u32)
    check declaredOverLearned.basis == mcbDeclared
    check declaredOverLearned.killBytes == 14'u64 * GiBytes
    let budget = grantMemoryCap(0'u64, 0'u64, 16'u64 * GiBytes,
      4'u64 * GiBytes, 2_000'u32)
    check budget.basis == mcbBudget
    check budget.killBytes == 0'u64
    # A declaration with no learned maximum, larger than B − H: the cap is
    # the declaration and K is that same figure (it is already past what
    # admission had free).
    let declaredOnly = grantMemoryCap(0'u64, 14'u64 * GiBytes,
      16'u64 * GiBytes, 4'u64 * GiBytes, 2_000'u32)
    check declaredOnly.basis == mcbDeclared
    check declaredOnly.killBytes == 14'u64 * GiBytes

  test "toward a client below the minor, K is sent as a budget cap":
    let cap = grantMemoryCap(GiBytes, 0'u64, 16'u64 * GiBytes,
      4'u64 * GiBytes, 2_000'u32)
    let older = capForClientMinor(cap, WarnFirstMinor - 1)
    check older.basis == mcbBudget
    check older.capBytes == 12'u64 * GiBytes
    check older.killBytes == 0'u64
    let current = capForClientMinor(cap, WarnFirstMinor)
    check current.basis == mcbLearned
    check current.capBytes == 2'u64 * GiBytes
    check current.killBytes == 12'u64 * GiBytes
    # A budget cap goes to every client as it is.
    let budget = grantMemoryCap(0'u64, 0'u64, 16'u64 * GiBytes,
      4'u64 * GiBytes, 2_000'u32)
    check capForClientMinor(budget, WarnFirstMinor - 1) == budget

suite "what a warned run teaches":
  # A tree that passed its cap and ran on is a run of the command: its peak
  # enters the peak window, so one warned run raises nothing and a second
  # at that level corroborates it (since 2026-12-10; before, the first
  # warned run raised the admission figure to 1.25 × its peak). M is never
  # changed by a breach; a kill at the cap is not a peak of the command.
  # Mutation: the breach path returning before the window.
  proc finishOf(kind: LeaseFinish; blk: FinishMemoryCap): LeaseFinishedMessage =
    LeaseFinishedMessage(finish: kind, memoryCap: blk)

  proc settledRow(): LearnedEstimateRow =
    # Three measured successes at 64 MiB: P = 64 MiB, admission 80 MiB.
    for i in 1 .. 3:
      doAssert learnFromFinish(result, finishOf(succeeded(),
        FinishMemoryCap(present: true, capBytes: GiBytes, basis: mcbBudget,
          treePeakBytes: 64'u64 shl 20, peakSource: mpsCgroup)),
        64'u64 shl 20, 80'u64 shl 20, uint64(i))
    doAssert result.conservativeMemoryBytes == 80'u64 shl 20

  test "a second warning at a level raises the admission figure, not M":
    var row = settledRow()
    let warned = FinishMemoryCap(present: true, capBytes: GiBytes,
      basis: mcbLearned, treePeakBytes: 1200'u64 shl 20,
      peakSource: mpsCgroup, exceededAdvisory: true)
    check learnFromFinish(row, finishOf(succeeded(), warned),
      1200'u64 shl 20, 80'u64 shl 20, 1_000'u64)
    check row.maxObservedPeakBytes == 64'u64 shl 20
    check row.conservativeMemoryBytes == 80'u64 shl 20
    check row.lastBreachCapBytes == GiBytes
    check row.lastBreachPeakBytes == 1200'u64 shl 20
    check learnFromFinish(row, finishOf(succeeded(), warned),
      1200'u64 shl 20, 80'u64 shl 20, 2_000'u64)
    check row.maxObservedPeakBytes == 64'u64 shl 20
    check row.conservativeMemoryBytes == 1500'u64 shl 20

  test "a budget breach that ran on is a run, never doubled":
    # Seen on a shared build host, 2026-12-09: a step ran with an advisory
    # cap of basis `budget` (27.2 GiB); its tree's peak reached 51.68 GiB
    # and it ran on to exit 100. Doubling that run, which nothing stopped,
    # made the key's admission figure 103.35 GiB of a 106.68 GiB budget.
    # Nothing stopped it, so it is a run of the command: its peak enters
    # the window. One such run raises nothing; a second at that level is
    # corroborated and charged 1.25 × its peak, never 2 ×. Mutations: the
    # budget breach doubled; the ran-on breach kept out of the window.
    const breachPeak = 55_487_426_560'u64
    const usual = 13_273_796_608'u64
    var row: LearnedEstimateRow
    for i in 1 .. 3:
      doAssert learnFromFinish(row, finishOf(succeeded(),
        FinishMemoryCap(present: true, capBytes: 29_227_005_337'u64,
          basis: mcbBudget, treePeakBytes: usual, peakSource: mpsCgroup)),
        usual, 4'u64 * GiBytes, uint64(i))
    let settled = row.conservativeMemoryBytes
    check settled == usual * 125'u64 div 100'u64
    let ranOn = FinishMemoryCap(present: true, capBytes: 29_227_005_337'u64,
      basis: mcbBudget, treePeakBytes: breachPeak, peakSource: mpsCgroup,
      exceededAdvisory: true)
    check learnFromFinish(row, finishOf(failed(100'u32), ranOn),
      breachPeak, 4'u64 * GiBytes, 1_000'u64)
    check row.conservativeMemoryBytes == settled
    check row.maxObservedPeakBytes == usual
    check row.lastBreachPeakBytes == breachPeak
    check learnFromFinish(row, finishOf(failed(100'u32), ranOn),
      breachPeak, 4'u64 * GiBytes, 2_000'u64)
    check row.conservativeMemoryBytes == breachPeak * 125'u64 div 100'u64
    check row.maxObservedPeakBytes == usual

  test "kills at K, budget breaches, double the admission figure from the second":
    # One kill at K is recorded only; a second among the last 8 finishes
    # doubles: 2 × max(the larger kill's peak, the lease's memory).
    var row = settledRow()
    let killed = FinishMemoryCap(present: true, capBytes: 12'u64 * GiBytes,
      basis: mcbBudget, treePeakBytes: 12'u64 * GiBytes,
      peakSource: mpsCgroup, capReached: true)
    check learnFromFinish(row, finishOf(capExceeded(killedBySignal(9'u32)),
      killed), 12'u64 * GiBytes, 2'u64 * GiBytes, 1_000'u64)
    check row.conservativeMemoryBytes == 80'u64 shl 20
    check learnFromFinish(row, finishOf(capExceeded(killedBySignal(9'u32)),
      killed), 12'u64 * GiBytes, 2'u64 * GiBytes, 2_000'u64)
    check row.conservativeMemoryBytes == 24'u64 * GiBytes
    check row.maxObservedPeakBytes == 64'u64 shl 20

  test "a learned block that refused an allocation at its cap is stopped":
    # `capReached` with `exceededAdvisory` on a learned basis: the tree was
    # not killed, but an allocation was refused at the cap, so it did not
    # run to its own end, and its peak is not a peak of the command. It is
    # recorded (the breach), and neither admission nor M moves.
    var row = settledRow()
    let blk = FinishMemoryCap(present: true, capBytes: GiBytes,
      basis: mcbLearned, treePeakBytes: 1200'u64 shl 20,
      peakSource: mpsCgroup, capReached: true, exceededAdvisory: true)
    check learnFromFinish(row, finishOf(failed(1'u32), blk),
      1200'u64 shl 20, 80'u64 shl 20, 1_000'u64)
    check row.conservativeMemoryBytes == 80'u64 shl 20
    check row.maxObservedPeakBytes == 64'u64 shl 20
    check row.peakWindow.len == 3
    check row.lastBreachPeakBytes == 1200'u64 shl 20

  test "a kill at a learned cap still changes neither":
    var row = settledRow()
    let killed = FinishMemoryCap(present: true, capBytes: GiBytes,
      basis: mcbLearned, treePeakBytes: GiBytes, peakSource: mpsCgroup)
    check learnFromFinish(row, finishOf(capExceeded(killedBySignal(9'u32)),
      killed), GiBytes, 80'u64 shl 20, 1_000'u64)
    check row.maxObservedPeakBytes == 64'u64 shl 20
    check row.conservativeMemoryBytes == 80'u64 shl 20
    check row.peakWindow.len == 3

suite "the kill figure on the wire":
  test "minor 28 announces it":
    check WarnFirstMinor == 28'u16
    check RqspProtocolMinor >= WarnFirstMinor

  test "K round-trips in a grant and a decision batch, with or without provenance":
    for provenance in [false, true]:
      var back: LeaseGrantedMessage
      check decodeLeaseGranted(encodeLeaseGranted(granted(
        capWith(provenance, 12'u64 * GiBytes))), back)
      check back.memoryCap.killBytes == 12'u64 * GiBytes
      check back.memoryCap.capBytes == 2'u64 * GiBytes
      check back.memoryCap.provenanceKnown == provenance
      if provenance:
        check back.memoryCap.previousMaxSession == "build-once"
    let batch = LeaseDecisionBatchMessage(sessionId: sessionId(7), decisions: @[
      LeaseDecision(clientCandidateId: 1, leaseId: leaseId(10),
        kind: leaseDecisionGranted,
        resources: resourceVector(milliCpu(1000), bytes(1024'u64)),
        memoryCap: capWith(true, 12'u64 * GiBytes)),
      LeaseDecision(clientCandidateId: 2, leaseId: leaseId(11),
        kind: leaseDecisionGranted,
        resources: resourceVector(milliCpu(1000), bytes(1024'u64)),
        memoryCap: capWith(false, 0'u64)),
      LeaseDecision(clientCandidateId: 3, leaseId: leaseId(12),
        kind: leaseDecisionGranted,
        resources: resourceVector(milliCpu(1000), bytes(1024'u64)),
        memoryCap: capWith(false, 9'u64 * GiBytes))])
    var batchBack: LeaseDecisionBatchMessage
    check decodeLeaseDecisionBatch(encodeLeaseDecisionBatch(batch), batchBack)
    check batchBack.decisions[0].memoryCap.killBytes == 12'u64 * GiBytes
    check batchBack.decisions[0].memoryCap.previousMaxSession == "build-once"
    check batchBack.decisions[1].memoryCap.killBytes == 0'u64
    check batchBack.decisions[2].memoryCap.killBytes == 9'u64 * GiBytes
    check not batchBack.decisions[2].memoryCap.provenanceKnown

  test "an older client decodes what the daemon sends it, not the new block":
    let cap = capWith(true, 12'u64 * GiBytes)
    check minor27DecodesGranted(encodeLeaseGranted(granted(
      capForClientMinor(cap, WarnFirstMinor - 1))))
    check not minor27DecodesGranted(encodeLeaseGranted(granted(cap)))

when defined(posix):
  import runquota_client
  import runquota_ipc
  import rqm_daemon

  proc rawRequest(connection: var LocalConnection; kind: RqspMessageKind;
                  requestId: uint64; payload: string): RqspFrame =
    connection.sendFrame(encodeFrame(kind, FrameFlagRequest, requestId,
      payload))
    var diagnosticSeen: Diagnostic
    prerequisite(connection.receiveFrame(result, diagnosticSeen,
      timeoutMs = 10_000), "no answer to " & $kind & ": " &
      diagnosticSeen.message)

  suite "the kill figure, against a daemon":
    test "the current client gets the learned cap and K; minor 27 gets K as a budget cap":
      let daemon = startRqmDaemon("rqmwarn")
      defer: daemon.stop()
      var client = runquota_client.connectDefault()
      defer: client.close()
      var session = client.registerSession(SessionName, "0")
      for i in 1 .. int(MinLearnedCapFinishes):
        var lease = session.requestLease(request("warn", 1'u64 * GiB))
        lease.finishWith(succeeded(), peakBytes = 1'u64 * GiB,
          capBlock = measured(lease.memoryCap.capBytes, 1'u64 * GiB,
            lease.memoryCap.basis))

      var alone = session.requestLease(request("warn", 1'u64 * GiB))
      checkpoint $alone.memoryCap
      check alone.memoryCap.basis == mcbLearned
      check alone.memoryCap.capBytes == 2'u64 * GiB
      check alone.memoryCap.killBytes == BudgetBytes
      alone.release()

      # ANTI-VACUITY for H: with another lease holding memory, K is less.
      var other = session.requestLease(request("other", 3'u64 * GiB))
      var beside = session.requestLease(request("warn", 1'u64 * GiB))
      checkpoint $beside.memoryCap
      check beside.memoryCap.basis == mcbLearned
      check beside.memoryCap.killBytes < BudgetBytes
      check beside.memoryCap.killBytes >= beside.memoryCap.capBytes
      beside.release()
      other.release()

      var connection = connectEndpoint(endpointForPath(daemon.socket))
      defer: connection.close()
      let hello = rawRequest(connection, rqHello, 1, encodeHello(HelloMessage(
        clientName: "minor-27", clientVersion: "0",
        minProtocolMajor: RqspProtocolMajor,
        maxProtocolMajor: RqspProtocolMajor,
        processId: uint64(getCurrentProcessId()),
        userId: uint64(currentProcessOwnerId().get(0)),
        desiredCapabilities: "m1-lease rqsp-minor=27")))
      check hello.header.messageKind == rqHelloOk
      let registered = rawRequest(connection, rqRegisterSession, 2,
        encodeRegisterSession(RegisterSessionMessage(name: SessionName,
          version: "0", metadata: metadataNone())))
      var old: SessionRegisteredMessage
      prerequisite(decodeSessionRegistered(registered.payload, old), "no session")
      let grant = rawRequest(connection, rqRequestLease, 3,
        encodeLeaseRequest(LeaseRequestMessage(sessionId: old.sessionId,
          label: "warn", commandStatsId: "warn",
          resources: resourceVector(milliCpu(1000), bytes(1'u64 * GiB)),
          deadline: noDeadline(), priority: priorityNormal,
          purpose: leasePurposeWork, metadata: metadataNone())))
      check grant.header.messageKind == rqLeaseGranted
      check minor27DecodesGranted(grant.payload)
      var oldView: LeaseGrantedMessage
      check decodeLeaseGranted(grant.payload, oldView)
      checkpoint $oldView.memoryCap
      check oldView.memoryCap.known
      check oldView.memoryCap.basis == mcbBudget
      check oldView.memoryCap.capBytes == BudgetBytes
      check oldView.memoryCap.killBytes == 0'u64
      session.closeSession()
