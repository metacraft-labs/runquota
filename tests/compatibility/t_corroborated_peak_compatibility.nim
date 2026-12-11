## The corroborated peak P on the wire (protocol minor
## `CorroboratedPeakMinor`, 30), and what an older peer sees.
##
## Bit 4 of a decision's flags (`DecisionCorroboratedPeakBit`) says the cap
## block is followed by P as a u64, after the kill figure K when both are
## present. The daemon sets it only toward a client that announced minor 30
## or above, and only when the key has a P. The launcher compares P with a
## declared expected peak and says when they disagree.
##
## WHAT IS GUARDED, each with the mutation that turns it red:
##
## * The minor chain: 30 follows `FleetBackfillMinor` (29), and the daemon
##   announces it. Mutation: leaving `RqspProtocolMinor` at 29.
## * P round-trips in a grant and in a decision batch, with and without K
##   and the provenance. Mutation: writing P before K.
## * A reader that sees no bit has P = 0. Mutation: a decoder that reads a
##   P whatever the flags say (the decode then fails on the short payload).
## * A MINOR-29 CLIENT gets no P: `capForClientMinor` drops it, and the
##   bytes are exactly what a minor-29 decoder reads to the end. Mutation:
##   sending P to every client (that decoder refuses the trailing bytes).
## * Against a real runquotad: a current client gets P once three runs
##   corroborate it, and none before; a raw minor-29 client gets the same
##   cap and no P. Mutation: the daemon not carrying the row's P into the
##   grant.

import std/[options, os, unittest]

import runquota_codec
import runquota_core
import runquota_protocol
import runquota_daemon/memory_caps

const GiBytes = 1'u64 shl 30

proc capWith(provenance: bool; kill, peak: uint64): GrantMemoryCap =
  result = GrantMemoryCap(known: true, capBytes: 2'u64 * GiBytes,
    basis: mcbLearned, previousMaxBytes: 3'u64 * GiBytes,
    factorMilli: 2_000'u32, budgetBytes: 16'u64 * GiBytes, killBytes: kill,
    corroboratedPeakBytes: peak)
  if provenance:
    result.provenanceKnown = true
    result.previousMaxUnixMillis = 1_796_332_440_000'u64
    result.previousMaxSession = "build-once"

proc granted(cap: GrantMemoryCap): LeaseGrantedMessage =
  LeaseGrantedMessage(sessionId: sessionId(7), leaseId: leaseId(10),
    resources: resourceVector(milliCpu(3000), bytes(1024'u64)), memoryCap: cap)

proc olderDecodesGranted(payload: string): bool =
  ## A minor-28 or minor-29 client's `decodeLeaseGranted` (minor 29 added
  ## nothing to a grant): the flags word, the cap block
  ## when bit 1 says so, the provenance when bit 2 says so, K when bit 3
  ## says so, and nothing after them.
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
      if (flags and 8'u32) != 0'u32:
        if not r.readU64(u64v): return false
  r.remaining == 0

suite "the corroborated peak on the wire":
  test "minor 30 follows the fleet backfill minor and is announced":
    check CorroboratedPeakMinor == 30'u16
    check CorroboratedPeakMinor == FleetBackfillMinor + 1'u16
    check RqspProtocolMinor >= CorroboratedPeakMinor

  test "P round-trips in a grant, with and without K and provenance":
    for provenance in [false, true]:
      for kill in [0'u64, 12'u64 * GiBytes]:
        var back: LeaseGrantedMessage
        check decodeLeaseGranted(encodeLeaseGranted(granted(
          capWith(provenance, kill, 19'u64 * GiBytes))), back)
        check back.memoryCap.corroboratedPeakBytes == 19'u64 * GiBytes
        check back.memoryCap.killBytes == kill
        check back.memoryCap.provenanceKnown == provenance
        check back.memoryCap.capBytes == 2'u64 * GiBytes

  test "P round-trips in a decision batch":
    proc decision(id: uint64; cap: GrantMemoryCap): LeaseDecision =
      LeaseDecision(clientCandidateId: id, leaseId: leaseId(id + 10),
        kind: leaseDecisionGranted,
        resources: resourceVector(milliCpu(1000), bytes(1024'u64)),
        memoryCap: cap)
    let batch = LeaseDecisionBatchMessage(sessionId: sessionId(7), decisions: @[
      decision(1, capWith(true, 12'u64 * GiBytes, 5'u64 * GiBytes)),
      decision(2, capWith(false, 0'u64, 0'u64)),
      decision(3, capWith(false, 9'u64 * GiBytes, 7'u64 * GiBytes)),
      decision(4, capWith(true, 0'u64, 3'u64 * GiBytes))])
    var back: LeaseDecisionBatchMessage
    check decodeLeaseDecisionBatch(encodeLeaseDecisionBatch(batch), back)
    check back.decisions[0].memoryCap.corroboratedPeakBytes == 5'u64 * GiBytes
    check back.decisions[0].memoryCap.killBytes == 12'u64 * GiBytes
    check back.decisions[0].memoryCap.previousMaxSession == "build-once"
    check back.decisions[1].memoryCap.corroboratedPeakBytes == 0'u64
    check back.decisions[2].memoryCap.corroboratedPeakBytes == 7'u64 * GiBytes
    check back.decisions[2].memoryCap.killBytes == 9'u64 * GiBytes
    check back.decisions[3].memoryCap.corroboratedPeakBytes == 3'u64 * GiBytes
    check back.decisions[3].memoryCap.killBytes == 0'u64

  test "a reader that sees no bit has P = 0":
    var back: LeaseGrantedMessage
    check decodeLeaseGranted(encodeLeaseGranted(granted(
      capWith(true, 12'u64 * GiBytes, 0'u64))), back)
    check back.memoryCap.corroboratedPeakBytes == 0'u64
    check back.memoryCap.killBytes == 12'u64 * GiBytes

  test "a minor-29 client is sent no P, and decodes what it is sent":
    let cap = capWith(true, 12'u64 * GiBytes, 19'u64 * GiBytes)
    let older = capForClientMinor(cap, CorroboratedPeakMinor - 1)
    check older.corroboratedPeakBytes == 0'u64
    # Everything else as before: the minor-29 client still warns first.
    check older.basis == mcbLearned
    check older.killBytes == 12'u64 * GiBytes
    check olderDecodesGranted(encodeLeaseGranted(granted(older)))
    check not olderDecodesGranted(encodeLeaseGranted(granted(cap)))
    check capForClientMinor(cap, CorroboratedPeakMinor) == cap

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

  suite "the corroborated peak, against a daemon":
    test "P once three runs corroborate it; none toward minor 29":
      let daemon = startRqmDaemon("rqmcorr")
      defer: daemon.stop()
      var client = runquota_client.connectDefault()
      defer: client.close()
      var session = client.registerSession(SessionName, "0")
      for i in 1 .. 3:
        var lease = session.requestLease(request("corr", 1'u64 * GiB))
        # Before the third finish the key has no P.
        check lease.memoryCap.corroboratedPeakBytes == 0'u64
        lease.finishWith(succeeded(), peakBytes = 3'u64 * GiB,
          capBlock = measured(lease.memoryCap.capBytes, 3'u64 * GiB,
            lease.memoryCap.basis))
      var current = session.requestLease(request("corr", 1'u64 * GiB))
      checkpoint $current.memoryCap
      check current.memoryCap.corroboratedPeakBytes == 3'u64 * GiB
      check current.memoryCap.basis == mcbLearned
      check current.memoryCap.capBytes == 6'u64 * GiB
      current.release()

      var connection = connectEndpoint(endpointForPath(daemon.socket))
      defer: connection.close()
      let hello = rawRequest(connection, rqHello, 1, encodeHello(HelloMessage(
        clientName: "minor-29", clientVersion: "0",
        minProtocolMajor: RqspProtocolMajor,
        maxProtocolMajor: RqspProtocolMajor,
        processId: uint64(getCurrentProcessId()),
        userId: uint64(currentProcessOwnerId().get(0)),
        desiredCapabilities: "m1-lease rqsp-minor=29")))
      check hello.header.messageKind == rqHelloOk
      let registered = rawRequest(connection, rqRegisterSession, 2,
        encodeRegisterSession(RegisterSessionMessage(name: SessionName,
          version: "0", metadata: metadataNone())))
      var old: SessionRegisteredMessage
      prerequisite(decodeSessionRegistered(registered.payload, old), "no session")
      let grant = rawRequest(connection, rqRequestLease, 3,
        encodeLeaseRequest(LeaseRequestMessage(sessionId: old.sessionId,
          label: "corr", commandStatsId: "corr",
          resources: resourceVector(milliCpu(1000), bytes(1'u64 * GiB)),
          deadline: noDeadline(), priority: priorityNormal,
          purpose: leasePurposeWork, metadata: metadataNone())))
      check grant.header.messageKind == rqLeaseGranted
      check olderDecodesGranted(grant.payload)
      var oldView: LeaseGrantedMessage
      check decodeLeaseGranted(grant.payload, oldView)
      checkpoint $oldView.memoryCap
      check oldView.memoryCap.basis == mcbLearned
      check oldView.memoryCap.capBytes == 6'u64 * GiB
      check oldView.memoryCap.corroboratedPeakBytes == 0'u64
      session.closeSession()
