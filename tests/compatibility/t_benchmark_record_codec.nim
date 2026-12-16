## `RecordBenchmark` and its answer on the wire (`RecordBenchmarkMinor`):
## the request `runquota bench record` sends the daemon.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Kinds 69 and 70 are known and name the request and its answer, and the
##   minor is the next after `FleetConsentMinor`. Mutation: a kind left out
##   of the enum (an older decoder refuses the frame and closes the
##   connection).
## * Both messages round-trip, every field and every result, a value's
##   bits exactly (a negative, a fraction, zero).
## * The request names no host, hardware or owner: the daemon stamps them.
## * Refused: more results than the bound, a string past its bound (the
##   token, `extra`, a metric), a value that is not finite, a flag byte
##   other than 0 or 1, a payload short or with bytes left over. Mutations:
##   the result-count bound dropped; the finite check dropped; the
##   trailing-bytes check dropped.
##
## NO MOCKS: the protocol's own codecs and the shared binary writer.

import std/[strutils, unittest]

import runquota_codec
import runquota_protocol

proc entry(metric: string; value: float64): BenchmarkResultWire =
  BenchmarkResultWire(metric: metric, unit: "ms", value: value,
    bigger: false, samples: 10, shape: "unimodal")

proc request(): RecordBenchmarkMessage =
  RecordBenchmarkMessage(taskId: "task-1", runId: "run-1",
    gitCommit: "abc123", gitRef: "refs/heads/dev", correctness: false,
    oidcJwt: "h.p.s", results: @[entry("wall", 1.25),
      BenchmarkResultWire(metric: "ops", unit: "1/s", value: -0.5,
        bigger: true, samples: 3, shape: "bimodal", verdict: "MET",
        conditionGap: "none", extra: "alert-threshold=110%"),
      entry("zero", 0.0)])

suite "benchmark record codec":
  test "the kinds and the minor":
    var kind: RqspMessageKind
    check messageKindFromWire(69'u16, kind)
    check kind == rqRecordBenchmark
    check messageKindFromWire(70'u16, kind)
    check kind == rqBenchmarkRecorded
    check RecordBenchmarkMinor == LadderReleaseMinor + 1'u16
    check RqspProtocolMinor >= RecordBenchmarkMinor

  test "both messages round-trip":
    var decoded: RecordBenchmarkMessage
    check decodeRecordBenchmark(encodeRecordBenchmark(request()), decoded)
    check decoded == request()
    var answer: BenchmarkRecordedMessage
    let sent = BenchmarkRecordedMessage(recordId: "rec-1", hostId: "host-1",
      hardwareId: "hw-1", attestable: true)
    check decodeBenchmarkRecorded(encodeBenchmarkRecorded(sent), answer)
    check answer == sent

  test "bounds, non-finite values, flags and lengths are refused":
    var decoded: RecordBenchmarkMessage
    var many = request()
    many.results = @[]
    for i in 0 .. benchmarkResultsMax:
      many.results.add(entry("m" & $i, 1.0))
    check not decodeRecordBenchmark(encodeRecordBenchmark(many), decoded)
    var token = request()
    token.oidcJwt = 'x'.repeat(benchmarkTokenMax + 1)
    check not decodeRecordBenchmark(encodeRecordBenchmark(token), decoded)
    var extra = request()
    extra.results[1].extra = 'x'.repeat(benchmarkExtraMax + 1)
    check not decodeRecordBenchmark(encodeRecordBenchmark(extra), decoded)
    var metric = request()
    metric.results[0].metric = 'x'.repeat(benchmarkTextMax + 1)
    check not decodeRecordBenchmark(encodeRecordBenchmark(metric), decoded)
    for bad in [NaN, Inf, NegInf]:
      var odd = request()
      odd.results[0].value = bad
      check not decodeRecordBenchmark(encodeRecordBenchmark(odd), decoded)
    let good = encodeRecordBenchmark(request())
    check not decodeRecordBenchmark(good & "x", decoded)
    check not decodeRecordBenchmark(good[0 ..< good.len - 1], decoded)
    check not decodeRecordBenchmark("", decoded)
    # The mode flag sits after four strings: set it to 2.
    var w = writer()
    for s in ["task-1", "", "", ""]:
      w.writeString(s)
    w.writeU8(2'u8)
    w.writeString("")
    w.writeU32(0'u32)
    check not decodeRecordBenchmark(w.data, decoded)
    var answer: BenchmarkRecordedMessage
    let recorded = encodeBenchmarkRecorded(BenchmarkRecordedMessage(
      recordId: "r", hostId: "h", hardwareId: "w"))
    check not decodeBenchmarkRecorded(recorded & "x", answer)
    check not decodeBenchmarkRecorded(recorded[0 ..< recorded.len - 1],
      answer)
