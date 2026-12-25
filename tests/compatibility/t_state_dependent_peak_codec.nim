## The state-dependent-peak bit on the wire (`StateDependentPeakMinor`, 24):
## bit 2 of the requester flags word (`StateDependentPeakBit`).
##
## THE COMPATIBILITY FACTS, each against bytes written field by field here
## rather than through the encoder, so no case passes by the encoder agreeing
## with itself:
##
## * a request or offer without the bit is byte-identical to the minor-23
##   shape (the shapes `t_expected_memory_codec` and `t_daemon_run_codec`
##   pin), so every older daemon reads it as before;
## * `RequestLease` with the bit writes the width block (its CPU at both ends
##   when it had none) and the flags word with bit 2, and nothing after it;
##   with an expected peak too, the word carries bits 1 and 2 and the u64
##   follows as before;
## * `OfferCandidates` in which any candidate sets it writes the width block
##   and the requester flags block, and no expected-peak block unless some
##   candidate has a hint;
## * the decoders refuse bytes after the bit alone (it announces none), and
##   the bits above it are still reserved and refused -- which is also what
##   an older decoder does with bit 2 itself, and why a client sends it only
##   to a daemon at the minor (`supportsStateDependentPeak`; the client half
##   is `tests/integration/t_rqm_state_dependent_peak.nim`).
##
## Pure codec: no daemon, no mocks.

import std/unittest

import runquota_codec
import runquota_core
import runquota_protocol

const GiB = 1024'u64 * 1024'u64 * 1024'u64

proc fixedWidth(w: var BinaryWriter; cpuMilli: uint32) =
  ## A fixed request's width block: its CPU at both ends, no flags.
  w.writeU32(cpuMilli)
  w.writeU32(cpuMilli)
  w.writeU32(0'u32)

proc baseRequest(): LeaseRequestMessage =
  LeaseRequestMessage(sessionId: sessionId(2), label: "cargo",
    commandStatsId: "plugin-host-engine-cargo",
    resources: resourceVector(milliCpu(2000), bytes(128'u64 shl 20)),
    metadata: metadataNone())

proc candidate(id: uint64): LeaseCandidate =
  LeaseCandidate(clientCandidateId: id, label: "c" & $id,
    commandStatsId: "k" & $id,
    resources: resourceVector(milliCpu(1000), bytes(128'u64 shl 20)),
    metadata: metadataNone())

proc minor23Request(msg: LeaseRequestMessage): string =
  ## The bytes of a request with no width, no estimate and no flag, written
  ## field by field as every minor up to 23 wrote them.
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeString(msg.label)
  w.writeBytes(msg.commandStatsId)
  w.writeResourceVector(msg.resources)
  w.writeDeadline(msg.deadline)
  w.writeU32(uint32(ord(msg.priority)))
  w.writeU32(uint32(ord(msg.purpose)))
  w.writeMetadata(msg.metadata)
  # The client estimate: its presence byte, then the figure.
  w.writeBool(msg.estimate.supplied)
  w.writeU64(msg.estimate.memoryBytes)
  w.data

suite "state-dependent peak on the wire":
  test "the minor number and the bit":
    check StateDependentPeakMinor == 24'u16
    check StateDependentPeakMinor == IdentityMinor + 1'u16
    check RqspProtocolMinor >= StateDependentPeakMinor
    check StateDependentPeakBit == 4'u32
    check (StateDependentPeakBit and
      (RequesterRecordBit or ExpectedMemoryBit)) == 0'u32

  test "a request without the bit is the minor-23 bytes":
    let plain = baseRequest()
    check encodeLeaseRequest(plain) == minor23Request(plain)
    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(minor23Request(plain), decoded)
    check not decoded.stateDependentPeak

  test "RequestLease with the bit: width block, bit 2, nothing after":
    var marked = baseRequest()
    marked.stateDependentPeak = true
    var tail = writer()
    tail.fixedWidth(2000'u32)
    tail.writeU32(StateDependentPeakBit)
    let wire = encodeLeaseRequest(marked)
    check wire == minor23Request(baseRequest()) & tail.data
    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(wire, decoded)
    check decoded.stateDependentPeak
    check not decoded.recordRequester
    check not decoded.expectedMemory.present
    check decoded.commandStatsId == "plugin-host-engine-cargo"

  test "the bit shares the word with an expected peak":
    var both = baseRequest()
    both.stateDependentPeak = true
    both.expectedMemory = ExpectedMemory(present: true, bytes: 2'u64 * GiB)
    var tail = writer()
    tail.fixedWidth(2000'u32)
    tail.writeU32(ExpectedMemoryBit or StateDependentPeakBit)
    tail.writeU64(2'u64 * GiB)
    let wire = encodeLeaseRequest(both)
    check wire == minor23Request(baseRequest()) & tail.data
    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(wire, decoded)
    check decoded.stateDependentPeak
    check decoded.expectedMemory.present
    check decoded.expectedMemory.bytes == 2'u64 * GiB

  test "a ranged request keeps its range ahead of the bit":
    var ranged = baseRequest()
    ranged.width = WidthRange(present: true, minMilli: 1000,
      preferredMilli: 64000)
    ranged.stateDependentPeak = true
    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(encodeLeaseRequest(ranged), decoded)
    check decoded.width.present
    check decoded.width.minMilli == 1000'u32
    check decoded.width.preferredMilli == 64000'u32
    check decoded.stateDependentPeak

  test "RequestLease decoders refuse bytes the bit did not announce":
    let plain = minor23Request(baseRequest())
    var decoded: LeaseRequestMessage
    var marked = writer()
    marked.fixedWidth(2000'u32)
    marked.writeU32(StateDependentPeakBit)
    check decodeLeaseRequest(plain & marked.data, decoded)
    # A u64 after the bit alone is a block nobody announced.
    var trailing = marked
    trailing.writeU64(5'u64)
    check not decodeLeaseRequest(plain & trailing.data, decoded)
    check not decodeLeaseRequest(plain & marked.data & "\x00", decoded)
    # The bits above it are still reserved.
    # (8 is `MemoryIsDefaultBit` since `SizedSubLeaseMinor`.)
    for reserved in [16'u32, 32'u32, 0x8000_0000'u32]:
      var bad = writer()
      bad.fixedWidth(2000'u32)
      bad.writeU32(reserved or StateDependentPeakBit)
      check not decodeLeaseRequest(plain & bad.data, decoded)

  test "an offer: the bit in its candidate's word, no expected block":
    let plainMsg = CandidateOfferMessage(sessionId: sessionId(4),
      candidates: @[candidate(1), candidate(2)])
    var mixed = plainMsg
    mixed.candidates[1].stateDependentPeak = true
    var tail = writer()
    tail.writeU32(2)
    for _ in 0 ..< 2:
      tail.fixedWidth(1000'u32)
    tail.writeU32(2)
    tail.writeU32(0'u32)
    tail.writeU32(StateDependentPeakBit)
    let wire = encodeCandidateOffer(mixed)
    check wire == encodeCandidateOffer(plainMsg) & tail.data
    var decoded: CandidateOfferMessage
    check decodeCandidateOffer(wire, decoded)
    check decoded.candidates.len == 2
    check not decoded.candidates[0].stateDependentPeak
    check decoded.candidates[1].stateDependentPeak
    check not decoded.candidates[1].expectedMemory.present
    # An expected-peak block after a word that announces none is refused.
    var extra = tail
    extra.writeU32(2)
    extra.writeU64(0'u64)
    extra.writeU64(0'u64)
    check not decodeCandidateOffer(encodeCandidateOffer(plainMsg) & extra.data,
      decoded)

  test "an offer with a hint on one candidate and the bit on another":
    var msg = CandidateOfferMessage(sessionId: sessionId(4),
      candidates: @[candidate(1), candidate(2)])
    msg.candidates[0].expectedMemory =
      ExpectedMemory(present: true, bytes: 3'u64 * GiB)
    msg.candidates[1].stateDependentPeak = true
    var decoded: CandidateOfferMessage
    check decodeCandidateOffer(encodeCandidateOffer(msg), decoded)
    check decoded.candidates[0].expectedMemory.bytes == 3'u64 * GiB
    check not decoded.candidates[0].stateDependentPeak
    check decoded.candidates[1].stateDependentPeak
    check not decoded.candidates[1].expectedMemory.present
