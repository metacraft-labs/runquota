## The expected peak on the wire (`ExpectedMemoryMinor`, 20): bit 1 of the
## requester flags word (`ExpectedMemoryBit`) and the bytes it announces.
##
## THE COMPATIBILITY FACTS, each against bytes written field by field here
## rather than through the encoder, so no case passes by the encoder
## agreeing with itself:
##
## * a request or offer without a hint is byte-identical to one from before
##   the minor, so every older daemon reads it as before, and the old shapes
##   still decode;
## * `RequestLease` with a hint writes the width block (its CPU at both ends
##   when it had none), the flags word with bit 1, and then one u64;
## * `OfferCandidates` in which any candidate has a hint writes the width
##   block, the requester flags block, and then a parallel block of a u32
##   count equal to the candidates and one u64 each, 0 for a candidate
##   without the bit;
## * the decoders refuse a bit set without its bytes, a block whose count
##   is not the candidates', a figure for a candidate whose bit is clear,
##   any trailing byte, and every requester flag still reserved.
##
## Pure codec: no daemon, no mocks.

import std/[strutils, unittest]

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
  LeaseRequestMessage(sessionId: sessionId(2), label: "build",
    commandStatsId: "run/make@proj",
    resources: resourceVector(milliCpu(2000), bytes(128'u64 shl 20)),
    metadata: metadataNone())

proc candidate(id: uint64): LeaseCandidate =
  LeaseCandidate(clientCandidateId: id, label: "c" & $id,
    commandStatsId: "k" & $id,
    resources: resourceVector(milliCpu(1000), bytes(128'u64 shl 20)),
    metadata: metadataNone())

suite "expected peak on the wire":
  test "the minor number and the bit":
    check ExpectedMemoryMinor == 20'u16
    check RqspProtocolMinor >= ExpectedMemoryMinor
    check ExpectedMemoryBit == 2'u32
    check (ExpectedMemoryBit and RequesterRecordBit) == 0'u32

  test "a request without a hint is the bytes it always was":
    let plain = encodeLeaseRequest(baseRequest())
    var unhinted = baseRequest()
    unhinted.expectedMemory = ExpectedMemory(present: false, bytes: 0'u64)
    check encodeLeaseRequest(unhinted) == plain
    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(plain, decoded)
    check not decoded.expectedMemory.present
    check decoded.expectedMemory.bytes == 0'u64

  test "RequestLease with a hint: width block, bit 1, then the u64":
    let plain = encodeLeaseRequest(baseRequest())
    var hinted = baseRequest()
    hinted.expectedMemory = ExpectedMemory(present: true, bytes: 14'u64 * GiB)
    var tail = writer()
    tail.fixedWidth(2000'u32)
    tail.writeU32(ExpectedMemoryBit)
    tail.writeU64(14'u64 * GiB)
    let wire = encodeLeaseRequest(hinted)
    check wire == plain & tail.data
    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(wire, decoded)
    check decoded.expectedMemory.present
    check decoded.expectedMemory.bytes == 14'u64 * GiB
    check not decoded.recordRequester
    check decoded.commandStatsId == "run/make@proj"
    check decoded.resources.memory.value == 128'u64 shl 20

  test "the hint and the requester record share the word":
    var both = baseRequest()
    both.recordRequester = true
    both.expectedMemory = ExpectedMemory(present: true, bytes: 1'u64)
    var tail = writer()
    tail.fixedWidth(2000'u32)
    tail.writeU32(RequesterRecordBit or ExpectedMemoryBit)
    tail.writeU64(1'u64)
    let wire = encodeLeaseRequest(both)
    check wire == encodeLeaseRequest(baseRequest()) & tail.data
    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(wire, decoded)
    check decoded.recordRequester and decoded.expectedMemory.present
    check decoded.expectedMemory.bytes == 1'u64
    # The record bit alone still has no u64 after it (the minor-18 shape).
    var recordOnly = baseRequest()
    recordOnly.recordRequester = true
    check decodeLeaseRequest(encodeLeaseRequest(recordOnly), decoded)
    check decoded.recordRequester and not decoded.expectedMemory.present

  test "a ranged request keeps its range ahead of the hint":
    var ranged = baseRequest()
    ranged.width = WidthRange(present: true, minMilli: 1000,
      preferredMilli: 4000,
      resizable: true)
    ranged.expectedMemory = ExpectedMemory(present: true, bytes: 3'u64 * GiB)
    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(encodeLeaseRequest(ranged), decoded)
    check decoded.width.present and decoded.width.resizable
    check decoded.width.minMilli == 1000'u32
    check decoded.width.preferredMilli == 4000'u32
    check decoded.expectedMemory.bytes == 3'u64 * GiB

  test "RequestLease decoders refuse a malformed hint":
    let plain = encodeLeaseRequest(baseRequest())
    var decoded: LeaseRequestMessage
    # Bit 1 set, no u64 after it.
    var bitOnly = writer()
    bitOnly.fixedWidth(2000'u32)
    bitOnly.writeU32(ExpectedMemoryBit)
    check not decodeLeaseRequest(plain & bitOnly.data, decoded)
    # A truncated u64.
    var hinted = baseRequest()
    hinted.expectedMemory = ExpectedMemory(present: true, bytes: 5'u64)
    let wire = encodeLeaseRequest(hinted)
    check not decodeLeaseRequest(wire[0 .. ^2], decoded)
    # A trailing byte after it.
    check not decodeLeaseRequest(wire & "\x00", decoded)
    # A u64 with the bit clear is a trailing block nobody announced.
    var unannounced = writer()
    unannounced.fixedWidth(2000'u32)
    unannounced.writeU32(0'u32)
    unannounced.writeU64(5'u64)
    check not decodeLeaseRequest(plain & unannounced.data, decoded)
    # Every other bit is still reserved and refused.
    # (4 is `StateDependentPeakBit` since `StateDependentPeakMinor`, 8 is
    # `MemoryIsDefaultBit` since `SizedSubLeaseMinor`.)
    for reserved in [16'u32, 32'u32, 0x8000_0000'u32]:
      var bad = writer()
      bad.fixedWidth(2000'u32)
      bad.writeU32(reserved or ExpectedMemoryBit)
      bad.writeU64(5'u64)
      check not decodeLeaseRequest(plain & bad.data, decoded)

  test "an offer without a hint is the bytes it always was":
    let msg = CandidateOfferMessage(sessionId: sessionId(4),
      candidates: @[candidate(1), candidate(2)])
    var w = writer()
    w.writeU64(4)
    w.writeU32(2)
    let plain = encodeCandidateOffer(msg)
    # No trailing blocks at all: the candidates only.
    check plain.startsWith(w.data)
    var decoded: CandidateOfferMessage
    check decodeCandidateOffer(plain, decoded)
    check decoded.candidates.len == 2
    for entry in decoded.candidates:
      check not entry.expectedMemory.present
      check not entry.width.present

  test "an offer mixing hinted and plain candidates":
    let plainMsg = CandidateOfferMessage(sessionId: sessionId(4),
      candidates: @[candidate(1), candidate(2), candidate(3)])
    var mixed = plainMsg
    mixed.candidates[1].expectedMemory =
      ExpectedMemory(present: true, bytes: 14'u64 * GiB)
    var tail = writer()
    # The width block, each fixed candidate at its own CPU.
    tail.writeU32(3)
    for _ in 0 ..< 3:
      tail.fixedWidth(1000'u32)
    # The requester flags block.
    tail.writeU32(3)
    tail.writeU32(0'u32)
    tail.writeU32(ExpectedMemoryBit)
    tail.writeU32(0'u32)
    # The expected-peak block: 0 for the candidates without the bit.
    tail.writeU32(3)
    tail.writeU64(0'u64)
    tail.writeU64(14'u64 * GiB)
    tail.writeU64(0'u64)
    let wire = encodeCandidateOffer(mixed)
    check wire == encodeCandidateOffer(plainMsg) & tail.data
    var decoded: CandidateOfferMessage
    check decodeCandidateOffer(wire, decoded)
    check decoded.candidates.len == 3
    check not decoded.candidates[0].expectedMemory.present
    check decoded.candidates[1].expectedMemory.present
    check decoded.candidates[1].expectedMemory.bytes == 14'u64 * GiB
    check decoded.candidates[1].commandStatsId == "k2"
    check not decoded.candidates[2].expectedMemory.present
    check not decoded.candidates[1].recordRequester

  test "an offer with a requester record and no hint has no expected block":
    var msg = CandidateOfferMessage(sessionId: sessionId(4),
      candidates: @[candidate(1)])
    msg.candidates[0].recordRequester = true
    var tail = writer()
    tail.writeU32(1)
    tail.fixedWidth(1000'u32)
    tail.writeU32(1)
    tail.writeU32(RequesterRecordBit)
    let plain = CandidateOfferMessage(sessionId: sessionId(4),
      candidates: @[candidate(1)])
    check encodeCandidateOffer(msg) == encodeCandidateOffer(plain) & tail.data

  test "offer decoders refuse a malformed expected-peak block":
    let plainMsg = CandidateOfferMessage(sessionId: sessionId(4),
      candidates: @[candidate(1), candidate(2)])
    let plain = encodeCandidateOffer(plainMsg)
    proc blocks(flags: openArray[uint32]): string =
      var w = writer()
      w.writeU32(uint32(flags.len))
      for _ in flags:
        w.fixedWidth(1000'u32)
      w.writeU32(uint32(flags.len))
      for flag in flags:
        w.writeU32(flag)
      w.data
    proc expected(values: openArray[uint64]; count = -1): string =
      var w = writer()
      w.writeU32(uint32(if count < 0: values.len else: count))
      for value in values:
        w.writeU64(value)
      w.data
    var decoded: CandidateOfferMessage
    let flagged = blocks([0'u32, ExpectedMemoryBit])
    # The well-formed control.
    check decodeCandidateOffer(plain & flagged & expected([0'u64, 7'u64]),
      decoded)
    check decoded.candidates[1].expectedMemory.bytes == 7'u64
    # The bit set and no expected block.
    check not decodeCandidateOffer(plain & flagged, decoded)
    # A count that is not the candidates'.
    check not decodeCandidateOffer(plain & flagged & expected([7'u64]),
      decoded)
    check not decodeCandidateOffer(
      plain & flagged & expected([0'u64, 7'u64], count = 3), decoded)
    # A figure for a candidate whose bit is clear.
    check not decodeCandidateOffer(plain & flagged & expected([9'u64, 7'u64]),
      decoded)
    # Truncated, or a trailing byte.
    let whole = plain & flagged & expected([0'u64, 7'u64])
    check not decodeCandidateOffer(whole[0 .. ^2], decoded)
    check not decodeCandidateOffer(whole & "\x00", decoded)
    # An expected block nobody announced (no candidate sets the bit).
    check not decodeCandidateOffer(
      plain & blocks([0'u32, 0'u32]) & expected([0'u64, 0'u64]), decoded)
    # A reserved bit in a candidate's word.
    check not decodeCandidateOffer(
      plain & blocks([0'u32, ExpectedMemoryBit or 16'u32]) &
        expected([0'u64, 7'u64]), decoded)
