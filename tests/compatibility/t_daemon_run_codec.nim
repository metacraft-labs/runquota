## The daemon-run identifier on the wire (`DaemonRunMinor`, 18): what it
## adds, and to whom (the user book's "Running leases across a restart").
##
## THE COMPATIBILITY FACTS, each against bytes written field by field here
## rather than through the encoder, so no case passes by the encoder
## agreeing with itself:
##
## * a `HelloOk` for a client that did not announce minor 18 is exactly the
##   bytes minor 17 sent (no class: the minor-12 bytes; on a class socket:
##   those and the class), so an older client still decodes it;
## * for a client that announced it, the class string is always written --
##   empty on the shared socket -- and the run identifier follows it;
## * a `RequestSubLease` to a daemon below minor 18 is the minor-5 bytes; to
##   one at it, the parent's run identifier trails them, exactly 8 bytes.
##
## Pure codec: no daemon, no mocks.

import std/[strutils, unittest]

import runquota_codec
import runquota_core
import runquota_protocol

proc minor12HelloOk(msg: HelloOkMessage): string =
  var w = writer()
  w.writeU16(msg.selectedProtocolMajor)
  w.writeU16(msg.selectedProtocolMinor)
  w.writeU64(msg.daemonId)
  w.writeString(msg.daemonVersion)
  w.writeCapabilities(msg.capabilities)
  w.writeU32(msg.flow.maxInflightRequests)
  w.writeU32(msg.flow.maxFrameBytes)
  w.writeU32(msg.flow.maxCandidatesPerBatch)
  w.writeU32(msg.flow.maxLeaseDecisionsPerBatch)
  w.data

proc sample(className = ""; runId = 0'u64; send = false): HelloOkMessage =
  HelloOkMessage(selectedProtocolMajor: RqspProtocolMajor,
    selectedProtocolMinor: DaemonRunMinor, daemonId: 7'u64,
    daemonVersion: "0.test",
    capabilities: defaultCapabilities("linux", "unix-socket", milliCpu(4000),
      bytes(1'u64 shl 30)),
    flow: defaultFlowControlLimits(), connectionClass: className,
    daemonRunId: runId, sendDaemonRunId: send)

suite "daemon run on the wire":
  test "the minor number":
    check DaemonRunMinor == 18'u16
    check RqspProtocolMinor >= DaemonRunMinor

  test "an older client is sent the minor-17 HelloOk":
    let run = 0x0102030405060708'u64
    check encodeHelloOk(sample(runId = run)) == minor12HelloOk(sample())
    var w = writer()
    w.writeString("ci")
    check encodeHelloOk(sample("ci", run)) == minor12HelloOk(sample()) & w.data

  test "a client at minor 18 finds the class string, then the run":
    let run = 0x0102030405060708'u64
    var w = writer()
    w.writeString("")
    w.writeU64(run)
    let shared = encodeHelloOk(sample(runId = run, send = true))
    check shared == minor12HelloOk(sample()) & w.data
    var decoded: HelloOkMessage
    check decodeHelloOk(shared, decoded)
    check decoded.daemonRunId == run
    check decoded.connectionClass == ""
    let classed = encodeHelloOk(sample("ci", run, send = true))
    check decodeHelloOk(classed, decoded)
    check decoded.daemonRunId == run
    check decoded.connectionClass == "ci"
    # A minor-17 HelloOk decodes with no run.
    check decodeHelloOk(minor12HelloOk(sample()), decoded)
    check decoded.daemonRunId == 0'u64
    # Truncated or extended: malformed.
    check not decodeHelloOk(shared[0 .. ^2], decoded)
    check not decodeHelloOk(shared & "\x00", decoded)
    # A class that breaks the class rule is malformed with a run too.
    var bad = writer()
    bad.writeString("not a class")
    bad.writeU64(run)
    check not decodeHelloOk(minor12HelloOk(sample()) & bad.data, decoded)

  test "RequestSubLease carries the parent's run to a daemon that reads it":
    let base = RequestSubLeaseMessage(sessionId: sessionId(3),
      parentLeaseId: leaseId(41), clientCandidateId: 9, label: "x",
      commandStatsId: "", cpuMinMilli: 1000, cpuPreferredMilli: 1000,
      memoryBytes: 0, parentRunId: 0xAABB'u64, sendParentRunId: false)
    var w = writer()
    w.writeU64(3)
    w.writeU64(41)
    w.writeU64(9)
    w.writeString("x")
    w.writeBytes("")
    w.writeU32(1000)
    w.writeU32(1000)
    w.writeU64(0)
    check encodeRequestSubLease(base) == w.data
    var withRun = base
    withRun.sendParentRunId = true
    var tail = writer()
    tail.writeU64(0xAABB'u64)
    check encodeRequestSubLease(withRun) == w.data & tail.data
    var decoded: RequestSubLeaseMessage
    check decodeRequestSubLease(w.data, decoded)
    check not decoded.sendParentRunId
    check decodeRequestSubLease(w.data & tail.data, decoded)
    check decoded.sendParentRunId and decoded.parentRunId == 0xAABB'u64

  test "RequestSubLease's flags word trails the run only when a bit is set":
    # `FreeMemoryClampMinor`: bit 0 marks the memory clampable to the
    # parent's free memory. Without it the request is byte-identical to the
    # minor-18 form, which every older daemon still reads.
    let base = RequestSubLeaseMessage(sessionId: sessionId(3),
      parentLeaseId: leaseId(41), clientCandidateId: 9, label: "x",
      commandStatsId: "", cpuMinMilli: 1000, cpuPreferredMilli: 1000,
      memoryBytes: 2'u64 shl 30, parentRunId: 0xAABB'u64,
      sendParentRunId: true)
    let plain = encodeRequestSubLease(base)
    var clampable = base
    clampable.memoryClampable = true
    let wire = encodeRequestSubLease(clampable)
    check wire.len == plain.len + 4
    check wire.startsWith(plain)
    var flags = writer()
    flags.writeU32(SubLeaseMemoryClampBit)
    check wire == plain & flags.data
    var decoded: RequestSubLeaseMessage
    check decodeRequestSubLease(plain, decoded)
    check not decoded.memoryClampable
    check decodeRequestSubLease(wire, decoded)
    check decoded.memoryClampable
    check decoded.memoryBytes == 2'u64 shl 30
    check decoded.parentRunId == 0xAABB'u64
    # A reserved bit is refused, as is a truncated word or a byte after it.
    var reserved = writer()
    reserved.writeU32(SubLeaseMemoryClampBit or 2'u32)
    check not decodeRequestSubLease(plain & reserved.data, decoded)
    check not decodeRequestSubLease(wire[0 ..< wire.len - 1], decoded)
    check not decodeRequestSubLease(wire & "\0", decoded)

  test "the requester flags word trails a request only when it is set":
    # `RequesterRecordBit`: after the width block, which is then always
    # written (a fixed request at both ends of its CPU value), so a request
    # without the bit is byte-identical to one from before it.
    let base = LeaseRequestMessage(sessionId: sessionId(2), label: "hold",
      resources: resourceVector(milliCpu(2000), bytes(1'u64 shl 30)),
      metadata: metadataNone())
    var flagged = base
    flagged.recordRequester = true
    let plain = encodeLeaseRequest(base)
    let wire = encodeLeaseRequest(flagged)
    # 12 bytes of width block, 4 of flags.
    check wire.len == plain.len + 16
    check wire.startsWith(plain)
    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(plain, decoded)
    check not decoded.recordRequester and not decoded.width.present
    check decodeLeaseRequest(wire, decoded)
    check decoded.recordRequester
    check decoded.width.minMilli == 2000'u32 and
      decoded.width.preferredMilli == 2000'u32
    # A reserved bit is refused, as is a truncated word.
    var reserved = wire
    reserved[^4] = char(9)  # bit 3: still reserved (bit 1 is
                            # ExpectedMemoryBit, bit 2 StateDependentPeakBit)
    check not decodeLeaseRequest(reserved, decoded)
    check not decodeLeaseRequest(wire[0 .. ^2], decoded)

  test "an offer carries one requester word per candidate, after the widths":
    let one = LeaseCandidate(clientCandidateId: 1, label: "a",
      resources: resourceVector(milliCpu(1000), bytes(0)),
      metadata: metadataNone())
    var two = one
    two.clientCandidateId = 2
    two.recordRequester = true
    let plain = encodeCandidateOffer(CandidateOfferMessage(
      sessionId: sessionId(4), candidates: @[one, one]))
    let wire = encodeCandidateOffer(CandidateOfferMessage(
      sessionId: sessionId(4), candidates: @[one, two]))
    var decoded: CandidateOfferMessage
    check decodeCandidateOffer(plain, decoded)
    check not decoded.candidates[0].recordRequester and
      not decoded.candidates[0].width.present
    check decodeCandidateOffer(wire, decoded)
    check not decoded.candidates[0].recordRequester
    check decoded.candidates[1].recordRequester
    check decoded.candidates[1].width.minMilli == 1000'u32
    # A block that does not name every candidate is malformed.
    var w = writer()
    w.writeU32(1)
    w.writeU32(RequesterRecordBit)
    let short = wire[0 ..< wire.len - 12] & w.data
    check not decodeCandidateOffer(short, decoded)
