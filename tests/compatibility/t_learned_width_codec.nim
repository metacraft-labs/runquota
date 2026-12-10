## The learned width's mark on the wire (`LearnedWidthMinor`): bit 5 of a
## width block's flags says the preferred width is the client's default.
##
## THE COMPATIBILITY FACTS, against a flags word written here rather than
## through the encoder, so no case passes by the encoder agreeing with
## itself:
##
## * a request with the mark differs from one without it only in its width
##   block's flags word, by exactly bit 5, so a daemon below the minor
##   (which ignores unknown width flags) reads the range as sent;
## * the mark decodes on a request and on each candidate of an offer, and
##   sets no other flag. Mutation: writing it at bit 4 decodes as
##   `memoryPerSlot`.
##
## Pure codec: no daemon, no mocks.

import std/[strutils, unittest]

import runquota_codec
import runquota_core
import runquota_protocol

proc flagsWord(value: uint32): string =
  var w = writer()
  w.writeU32(value)
  w.data

suite "learned_width_codec":
  test "the mark is bit 5 of the request's width flags and nothing else":
    var base = LeaseRequestMessage(sessionId: sessionId(2), label: "run",
      resources: resourceVector(milliCpu(8000), bytes(1'u64 shl 27)),
      metadata: metadataNone())
    base.width = WidthRange(present: true, minMilli: 1000'u32,
      preferredMilli: 8000'u32)
    var marked = base
    marked.width.preferredDefault = true
    let plain = encodeLeaseRequest(base)
    let wire = encodeLeaseRequest(marked)
    check plain.len == wire.len
    let at = plain.find(flagsWord(1000'u32) & flagsWord(8000'u32))
    check at >= 0
    let flagsAt = at + 8
    check plain[flagsAt ..< flagsAt + 4] == flagsWord(0'u32)
    check wire[flagsAt ..< flagsAt + 4] == flagsWord(32'u32)
    check plain[0 ..< flagsAt] == wire[0 ..< flagsAt]
    check plain[flagsAt + 4 .. ^1] == wire[flagsAt + 4 .. ^1]

    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(wire, decoded)
    check decoded.width.preferredDefault
    check not decoded.width.memoryPerSlot
    check not decoded.width.resizable
    check not decoded.width.acceptsReclaimed
    check decoded.width.ioChoice == icNone
    check decodeLeaseRequest(plain, decoded)
    check not decoded.width.preferredDefault

  test "a candidate of an offer carries the mark too":
    let marked = LeaseCandidate(clientCandidateId: 1, label: "a",
      resources: resourceVector(milliCpu(8000), bytes(0)),
      metadata: metadataNone(),
      width: WidthRange(present: true, minMilli: 1000'u32,
        preferredMilli: 8000'u32, preferredDefault: true))
    var unmarked = marked
    unmarked.clientCandidateId = 2
    unmarked.width.preferredDefault = false
    let offer = CandidateOfferMessage(sessionId: sessionId(2),
      candidates: @[marked, unmarked])
    var decoded: CandidateOfferMessage
    check decodeCandidateOffer(encodeCandidateOffer(offer), decoded)
    check decoded.candidates.len == 2
    check decoded.candidates[0].width.preferredDefault
    check not decoded.candidates[1].width.preferredDefault
