## `ShareConsent` and its answer on the wire (`FleetConsentMinor`): the
## request `runquota fleet share on|off` sends the daemon.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Kinds 67 and 68 are known and name the request and its answer, and the
##   minor is the next after `CorroboratedPeakMinor`. Mutation: a kind left
##   out of the enum (an older decoder refuses the frame and closes the
##   connection).
## * Both messages round-trip, `on` and `off`, a zero `since` included (no
##   open interval).
## * The request carries no owner: the daemon takes it from the peer
##   credentials, so the payload is the one flag byte and nothing else.
##   Mutation: a request that grew an owner field.
## * A flag byte other than 0 or 1, an instant past `int64`, and a payload
##   too short or with bytes left over are refused. Mutations: the range
##   check dropped; the trailing-bytes check dropped.
##
## NO MOCKS: the protocol's own codecs and the shared binary writer.

import std/unittest

import runquota_codec
import runquota_protocol

suite "fleet consent codec":
  test "the kinds and the minor":
    var kind: RqspMessageKind
    check messageKindFromWire(67'u16, kind)
    check kind == rqShareConsent
    check messageKindFromWire(68'u16, kind)
    check kind == rqShareAnswer
    check FleetConsentMinor == CorroboratedPeakMinor + 1'u16
    check RqspProtocolMinor >= FleetConsentMinor

  test "both messages round-trip, and the request names no owner":
    for on in [true, false]:
      let payload = encodeShareConsent(ShareConsentMessage(on: on))
      check payload.len == 1
      var request: ShareConsentMessage
      check decodeShareConsent(payload, request)
      check request.on == on
    var answer: ShareAnswerMessage
    check decodeShareAnswer(encodeShareAnswer(ShareAnswerMessage(
      sharing: true, sinceUnixMillis: 1_765_324_800_000'i64,
      erasurePending: false)), answer)
    check answer.sharing
    check answer.sinceUnixMillis == 1_765_324_800_000'i64
    check not answer.erasurePending
    check decodeShareAnswer(encodeShareAnswer(ShareAnswerMessage(
      sharing: false, sinceUnixMillis: 0, erasurePending: true)), answer)
    check not answer.sharing
    check answer.sinceUnixMillis == 0
    check answer.erasurePending

  test "a bad flag, out of range, short and overlong payloads are refused":
    var request: ShareConsentMessage
    var bad = writer()
    bad.writeU8(2'u8)
    check not decodeShareConsent(bad.data, request)
    check not decodeShareConsent("", request)
    check not decodeShareConsent(
      encodeShareConsent(ShareConsentMessage(on: true)) & "x", request)
    var past = writer()
    past.writeBool(true)
    past.writeU64(uint64(high(int64)) + 1'u64)
    past.writeBool(false)
    var answer: ShareAnswerMessage
    check not decodeShareAnswer(past.data, answer)
    let good = encodeShareAnswer(ShareAnswerMessage(sharing: true,
      sinceUnixMillis: 1))
    check not decodeShareAnswer(good[0 ..< good.len - 1], answer)
    check not decodeShareAnswer(good & "x", answer)
