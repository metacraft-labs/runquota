## A request's time limit on the wire (`TimeLimitMinor`): bit 4 of the
## requester flags word and a u64 after the expected peak's, in `RequestLease`;
## one more parallel list in `OfferCandidates`.
##
## A daemon takes a job for a short one on the strength of this figure, so a
## frame that contradicts itself is refused, never guessed at.
##
## No mocks: the shipped encoder and decoder, and bytes changed by hand.
## Mutations: the bit written without the figure; a figure of 0 accepted; a
## figure for a candidate that set no bit accepted.

import std/unittest

import runquota_core
import runquota_protocol

proc request(limit: uint64; expected = 0'u64): LeaseRequestMessage =
  LeaseRequestMessage(sessionId: sessionId(1), label: "l",
    commandStatsId: "k", resources: resourceVector(milliCpu(1000),
      bytes(4096)), timeLimitMillis: limit,
    expectedMemory: ExpectedMemory(present: expected > 0'u64, bytes: expected))

proc candidate(limit: uint64): LeaseCandidate =
  LeaseCandidate(label: "l", resources: resourceVector(milliCpu(1000),
    bytes(4096)), timeLimitMillis: limit)

suite "a request's time limit":
  test "it round-trips, alone and after an expected peak":
    for (limit, expected) in [(600_000'u64, 0'u64), (1'u64, 77'u64)]:
      var got: LeaseRequestMessage
      check decodeLeaseRequest(encodeLeaseRequest(request(limit, expected)),
        got)
      check got.timeLimitMillis == limit
      check got.expectedMemory.bytes == expected

  test "without one the frame is that of an older client":
    # The flag's word and figure, and the width block they follow, appear
    # only with a limit.
    let plain = encodeLeaseRequest(request(0))
    check encodeLeaseRequest(request(5)).len > plain.len
    var got: LeaseRequestMessage
    check decodeLeaseRequest(plain, got)
    check got.timeLimitMillis == 0'u64

  test "a request that sets the bit needs a figure above 0":
    let bytes = encodeLeaseRequest(request(5))
    var got: LeaseRequestMessage
    check not decodeLeaseRequest(bytes[0 ..< bytes.len - 8], got)
    var zero = bytes
    for i in zero.len - 8 ..< zero.len: zero[i] = '\0'
    check not decodeLeaseRequest(zero, got)

  test "an offer carries one figure per candidate":
    let offer = CandidateOfferMessage(sessionId: sessionId(1),
      candidates: @[candidate(600_000), candidate(0)])
    let bytes = encodeCandidateOffer(offer)
    var got: CandidateOfferMessage
    check decodeCandidateOffer(bytes, got)
    check got.candidates[0].timeLimitMillis == 600_000'u64
    check got.candidates[1].timeLimitMillis == 0'u64
    # A figure for the candidate that set no bit.
    var both = bytes
    both[both.len - 8] = '\1'
    check not decodeCandidateOffer(both, got)
    check not decodeCandidateOffer(bytes[0 ..< bytes.len - 8], got)
