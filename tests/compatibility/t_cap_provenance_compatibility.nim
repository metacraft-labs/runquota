## Where a learned cap came from (protocol minor `CapProvenanceMinor`, 17),
## and what an older peer sees.
##
## A grant's cap block may be followed by the time the command's largest
## successful peak was recorded and the name of the session that ran it,
## flagged by `DecisionCapProvenanceBit`. The change is additive in both
## directions:
##
## * an OLDER CLIENT (minor 14-16) decodes a cap block and nothing after it,
##   so the daemon sends it the block without the provenance: the bytes a
##   minor-14 daemon sent, which it decodes, and the same cap;
## * a CLIENT AT THIS MINOR against an older daemon reads a block without the
##   bit, has no provenance, and its kill report says "(not recorded)".
##
## The daemon case runs a real runquotad: three measured successes arm a
## learned cap (`MinLearnedCapFinishes`), then a client announcing minor 14
## and the ordinary client each take a grant of that command.

import std/[options, os, strutils, unittest]

import runquota_codec
import runquota_core
import runquota_protocol
import runquota_exec/memory_cap_launch

proc capWith(provenance: bool): GrantMemoryCap =
  result = GrantMemoryCap(known: true, capBytes: 2'u64 shl 30,
    basis: mcbLearned, previousMaxBytes: 1'u64 shl 30, factorMilli: 2_000'u32,
    budgetBytes: 16'u64 shl 30)
  if provenance:
    result.provenanceKnown = true
    result.previousMaxUnixMillis = 1_796_332_440_000'u64
    result.previousMaxSession = "build-once"

proc granted(cap: GrantMemoryCap): LeaseGrantedMessage =
  LeaseGrantedMessage(sessionId: sessionId(7), leaseId: leaseId(10),
    resources: resourceVector(milliCpu(3000), bytes(1024'u64)), memoryCap: cap)

proc minor14DecodesGranted(payload: string): bool =
  ## A minor-14 client's `decodeLeaseGranted`, as it shipped: the flags word,
  ## the cap block when bit 1 says so, and nothing after it.
  var r = reader(payload)
  var sessionRaw, leaseRaw, u64v: uint64
  var resources: ResourceVector
  var flags, u32v: uint32
  var u8v: uint8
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
  r.remaining == 0

suite "the provenance of a learned cap, on the wire":
  test "minor 17 announces it":
    check CapProvenanceMinor == 17'u16
    check RqspProtocolMinor >= CapProvenanceMinor

  test "the provenance round-trips in a grant and in a decision batch":
    var back: LeaseGrantedMessage
    check decodeLeaseGranted(encodeLeaseGranted(granted(capWith(true))), back)
    check back.memoryCap.provenanceKnown
    check back.memoryCap.previousMaxUnixMillis == 1_796_332_440_000'u64
    check back.memoryCap.previousMaxSession == "build-once"
    check back.memoryCap.capBytes == 2'u64 shl 30
    let batch = LeaseDecisionBatchMessage(sessionId: sessionId(7), decisions: @[
      LeaseDecision(clientCandidateId: 1, leaseId: leaseId(10),
        kind: leaseDecisionGranted,
        resources: resourceVector(milliCpu(1000), bytes(1024'u64)),
        memoryCap: capWith(true)),
      LeaseDecision(clientCandidateId: 2, leaseId: leaseId(11),
        kind: leaseDecisionGranted,
        resources: resourceVector(milliCpu(1000), bytes(1024'u64)),
        memoryCap: capWith(false))])
    var batchBack: LeaseDecisionBatchMessage
    check decodeLeaseDecisionBatch(encodeLeaseDecisionBatch(batch), batchBack)
    check batchBack.decisions[0].memoryCap.provenanceKnown
    check batchBack.decisions[0].memoryCap.previousMaxSession == "build-once"
    check not batchBack.decisions[1].memoryCap.provenanceKnown
    check batchBack.decisions[1].memoryCap.capBytes == 2'u64 shl 30

  test "an older client decodes the block the daemon sends it, not the new one":
    # what the daemon sends below CapProvenanceMinor: the cap, no provenance
    check minor14DecodesGranted(encodeLeaseGranted(granted(capWith(false))))
    # the provenance bytes are why the daemon strips them for such a client
    check not minor14DecodesGranted(encodeLeaseGranted(granted(capWith(true))))

  test "a newer client against an older daemon has no provenance and says so":
    var back: LeaseGrantedMessage
    check decodeLeaseGranted(encodeLeaseGranted(granted(capWith(false))), back)
    check back.memoryCap.known
    check not back.memoryCap.provenanceKnown
    check provenanceText(back.memoryCap) == " (not recorded)"
    check provenanceText(capWith(true)) ==
      " (recorded 2026-12-03 21:14 UTC by session `build-once`)"

when defined(posix):
  import std/osproc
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

  suite "the provenance of a learned cap, against a daemon":
    test "minor 14 gets the cap without it; the current client gets it":
      let daemon = startRqmDaemon("rqmprov")
      defer: daemon.stop()
      var client = runquota_client.connectDefault()
      defer: client.close()
      var session = client.registerSession(SessionName, "0")
      for i in 1 .. int(MinLearnedCapFinishes):
        var lease = session.requestLease(request("prov", 1'u64 * GiB))
        lease.finishWith(succeeded(), peakBytes = 1'u64 * GiB,
          capBlock = measured(lease.memoryCap.capBytes, 1'u64 * GiB,
            lease.memoryCap.basis))

      # the current client: a learned cap that names its run
      var lease = session.requestLease(request("prov", 1'u64 * GiB))
      checkpoint $lease.memoryCap
      check lease.memoryCap.basis == mcbLearned
      check lease.memoryCap.provenanceKnown
      check lease.memoryCap.previousMaxSession == SessionName
      check lease.memoryCap.previousMaxUnixMillis > 0'u64
      lease.release()

      # a minor-14 client in the same session scope: the same cap, no
      # provenance, bytes it decodes
      var connection = connectEndpoint(endpointForPath(daemon.socket))
      defer: connection.close()
      let hello = rawRequest(connection, rqHello, 1, encodeHello(HelloMessage(
        clientName: "minor-14", clientVersion: "0",
        minProtocolMajor: RqspProtocolMajor,
        maxProtocolMajor: RqspProtocolMajor,
        processId: uint64(getCurrentProcessId()),
        userId: uint64(currentProcessOwnerId().get(0)),
        desiredCapabilities: "m1-lease rqsp-minor=14")))
      check hello.header.messageKind == rqHelloOk
      let registered = rawRequest(connection, rqRegisterSession, 2,
        encodeRegisterSession(RegisterSessionMessage(name: SessionName,
          version: "0", metadata: metadataNone())))
      var old: SessionRegisteredMessage
      prerequisite(decodeSessionRegistered(registered.payload, old), "no session")
      let grant = rawRequest(connection, rqRequestLease, 3,
        encodeLeaseRequest(LeaseRequestMessage(sessionId: old.sessionId,
          label: "prov", commandStatsId: "prov",
          resources: resourceVector(milliCpu(1000), bytes(1'u64 * GiB)),
          deadline: noDeadline(), priority: priorityNormal,
          purpose: leasePurposeWork, metadata: metadataNone())))
      check grant.header.messageKind == rqLeaseGranted
      check minor14DecodesGranted(grant.payload)
      var oldView: LeaseGrantedMessage
      check decodeLeaseGranted(grant.payload, oldView)
      check oldView.memoryCap.known
      # Below `WarnFirstMinor` the learned cap goes as its kill figure, a
      # `budget` cap (t_warn_first_compatibility), and still without the
      # provenance this client cannot decode.
      check oldView.memoryCap.basis == mcbBudget
      check not oldView.memoryCap.provenanceKnown
      session.closeSession()
