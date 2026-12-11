## `BackfillJournal` and its answer on the wire (`FleetBackfillMinor`):
## the request `runquota fleet ship --backfill-since` sends the daemon.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Kinds 65 and 66 are known and name the request and its answer, and the
##   minor is the next after `WarnFirstMinor`. Mutation: a kind left out of
##   the enum (an older decoder refuses the frame and closes the
##   connection).
## * Both messages round-trip, a zero `oldest` included (a store holding no
##   row of the host).
## * An instant past `int64` is refused, never wrapped into a negative time;
##   a payload too short or with bytes left over is refused. Mutations: the
##   range check dropped; the trailing-bytes check dropped.
##
## NO MOCKS: the protocol's own codecs and the shared binary writer.

import std/unittest

import runquota_codec
import runquota_protocol

suite "fleet backfill codec":
  test "the kinds and the minor":
    var kind: RqspMessageKind
    check messageKindFromWire(65'u16, kind)
    check kind == rqBackfillJournal
    check messageKindFromWire(66'u16, kind)
    check kind == rqBackfillAnswer
    check FleetBackfillMinor == WarnFirstMinor + 1'u16
    check RqspProtocolMinor >= FleetBackfillMinor

  test "both messages round-trip":
    var request: BackfillJournalMessage
    check decodeBackfillJournal(encodeBackfillJournal(
      BackfillJournalMessage(sinceUnixMillis: 1_765_324_800_000'i64)),
      request)
    check request.sinceUnixMillis == 1_765_324_800_000'i64
    var answer: BackfillAnswerMessage
    check decodeBackfillAnswer(encodeBackfillAnswer(BackfillAnswerMessage(
      entries: 12_345'u64, oldestStartedAtUnixMillis: 500'i64)), answer)
    check answer.entries == 12_345'u64
    check answer.oldestStartedAtUnixMillis == 500'i64
    check decodeBackfillAnswer(encodeBackfillAnswer(
      BackfillAnswerMessage(entries: 0'u64)), answer)
    check answer.oldestStartedAtUnixMillis == 0'i64

  test "out of range, short and overlong payloads are refused":
    var past = writer()
    past.writeU64(uint64(high(int64)) + 1'u64)
    var request: BackfillJournalMessage
    check not decodeBackfillJournal(past.data, request)
    var answerPast = writer()
    answerPast.writeU64(1'u64)
    answerPast.writeU64(uint64(high(int64)) + 1'u64)
    var answer: BackfillAnswerMessage
    check not decodeBackfillAnswer(answerPast.data, answer)
    let good = encodeBackfillJournal(BackfillJournalMessage(
      sinceUnixMillis: 1'i64))
    check not decodeBackfillJournal(good[0 ..< good.len - 1], request)
    check not decodeBackfillJournal(good & "x", request)
    let goodAnswer = encodeBackfillAnswer(BackfillAnswerMessage(entries: 1))
    check not decodeBackfillAnswer(goodAnswer & "x", answer)
