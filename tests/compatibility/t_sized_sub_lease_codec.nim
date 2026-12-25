## The two bits of sized sub-leases on the wire (`SizedSubLeaseMinor`, 38):
## `SubLeaseSizedBit` in the flags word of `RequestSubLease`, and
## `MemoryIsDefaultBit` in the requester flags word of `RequestLease` and
## `OfferCandidates`.
##
## Each expected frame is the frame without the bit plus words written here
## field by field, so no case passes by the encoder agreeing with itself.
## That a client sends neither bit to an older daemon is
## `t_default_parent_memory_gates_nothing`, against a real one.
##
## Mutations: accept both sub-lease bits together; drop either bit in the
## encoder or the decoder.
##
## Pure codec: no daemon, no mocks.

import std/[strutils, unittest]

import runquota_codec
import runquota_core
import runquota_protocol

const GiB = 1024'u64 * 1024'u64 * 1024'u64

proc word(flags: uint32): string =
  var w = writer()
  w.writeU32(flags)
  w.data

proc subLease(): RequestSubLeaseMessage =
  RequestSubLeaseMessage(sessionId: sessionId(3), parentLeaseId: leaseId(41),
    clientCandidateId: 9, label: "x", commandStatsId: "k",
    cpuMinMilli: 1000, cpuPreferredMilli: 1000, memoryBytes: 2 * GiB,
    parentRunId: 0xAABB'u64, sendParentRunId: true)

proc request(): LeaseRequestMessage =
  LeaseRequestMessage(sessionId: sessionId(3), label: "x",
    commandStatsId: "k", resources: resourceVector(milliCpu(2000),
      bytes(GiB)), deadline: noDeadline())

proc candidate(id: uint64): LeaseCandidate =
  LeaseCandidate(clientCandidateId: id, label: "c" & $id,
    commandStatsId: "k", resources: resourceVector(milliCpu(1000),
      bytes(GiB)), deadline: noDeadline())

suite "sized sub-leases on the wire":
  test "the minor number and the bits":
    check SizedSubLeaseMinor == 38'u16
    check RqspProtocolMinor >= SizedSubLeaseMinor
    check SubLeaseSizedBit == 2'u32
    check MemoryIsDefaultBit == 8'u32
    check (MemoryIsDefaultBit and (RequesterRecordBit or ExpectedMemoryBit or
      StateDependentPeakBit)) == 0'u32

  test "RequestSubLease: the sized bit, alone in its word":
    let plain = encodeRequestSubLease(subLease())
    var sized = subLease()
    sized.memorySized = true
    check encodeRequestSubLease(sized) == plain & word(2'u32)
    var decoded: RequestSubLeaseMessage
    check decodeRequestSubLease(plain & word(2'u32), decoded)
    check decoded.memorySized
    check not decoded.memoryClampable
    check decoded.memoryBytes == 2 * GiB
    check decodeRequestSubLease(plain & word(1'u32), decoded)
    check not decoded.memorySized
    check decodeRequestSubLease(plain, decoded)
    check not decoded.memorySized

  test "RequestSubLease: sized and clampable together are refused":
    let plain = encodeRequestSubLease(subLease())
    var decoded: RequestSubLeaseMessage
    check not decodeRequestSubLease(plain & word(3'u32), decoded)
    # The bit after them is still reserved.
    check not decodeRequestSubLease(plain & word(4'u32), decoded)
    check not decodeRequestSubLease(plain & word(6'u32), decoded)

  test "RequestLease: the default bit":
    let plain = encodeLeaseRequest(request())
    var marked = request()
    marked.memoryIsDefault = true
    let wire = encodeLeaseRequest(marked)
    # The width block first (a fixed request at both ends), then the word.
    check wire.startsWith(plain)
    check wire.endsWith(word(8'u32))
    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(wire, decoded)
    check decoded.memoryIsDefault
    check not decoded.stateDependentPeak
    check not decoded.recordRequester
    check not decoded.expectedMemory.present
    check decodeLeaseRequest(plain, decoded)
    check not decoded.memoryIsDefault
    # The bit after it is still reserved.
    check not decodeLeaseRequest(wire[0 ..< wire.len - 4] & word(16'u32),
      decoded)

  test "OfferCandidates: the bit in its own candidate's word":
    var offer = CandidateOfferMessage(sessionId: sessionId(4),
      candidates: @[candidate(1), candidate(2)])
    let plain = encodeCandidateOffer(offer)
    offer.candidates[1].memoryIsDefault = true
    let wire = encodeCandidateOffer(offer)
    check wire.startsWith(plain)
    check wire.endsWith(word(2'u32) & word(0'u32) & word(8'u32))
    var decoded: CandidateOfferMessage
    check decodeCandidateOffer(wire, decoded)
    check not decoded.candidates[0].memoryIsDefault
    check decoded.candidates[1].memoryIsDefault
    check decodeCandidateOffer(plain, decoded)
    check not decoded.candidates[1].memoryIsDefault
