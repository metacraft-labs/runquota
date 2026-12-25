## The memory figures of a finish on the wire (`MemoryFiguresMinor`, 41):
## presence bit 10 of the totals block, a flags byte and two u64.
##
## A figure that was not measured must stay apart from one of 0, and a block
## that contradicts itself is refused, so that no reader has to guess.
##
## No mocks: the shipped encoder and decoder, and bytes written by hand.
## Mutations: any one of the five refusals left out fails the second case.

import std/[strutils, unittest]

import runquota_codec
import runquota_core
import runquota_protocol

const MiB = 1024'u64 * 1024

proc finish(figures = FinishMemoryFigures()): LeaseFinishedMessage =
  LeaseFinishedMessage(sessionId: sessionId(1), leaseId: leaseId(2),
    finish: succeeded(), diagnostic: okDiagnostic(), memoryFigures: figures)

proc tail(flags: uint8; need, leafPeak: uint64; swapPeak = 0'u64): string =
  var w = writer()
  w.writeU32(1024'u32)
  w.writeU8(flags)
  w.writeU64(need)
  w.writeU64(leafPeak)
  w.writeU64(swapPeak)
  w.data

suite "the memory figures of a finish":
  let bare = encodeLeaseFinished(finish())

  test "each combination that says something round-trips, byte for byte":
    for (figures, flags) in [
        (FinishMemoryFigures(needKnown: true, needBytes: 5 * MiB), 1'u8),
        (FinishMemoryFigures(needKnown: true, needBytes: 5 * MiB,
          needCoversRun: true), 3'u8),
        (FinishMemoryFigures(leafPeakKnown: true, leafPeakBytes: 9 * MiB),
          4'u8),
        (FinishMemoryFigures(needKnown: true, needBytes: 5 * MiB,
          leafPeakKnown: true, leafPeakBytes: 9 * MiB), 5'u8),
        (FinishMemoryFigures(needKnown: true, needBytes: 5 * MiB,
          needCoversRun: true, leafPeakKnown: true,
          leafPeakBytes: 9 * MiB), 7'u8),
        (FinishMemoryFigures(leafSwapPeakKnown: true,
          leafSwapPeakBytes: 4 * MiB), 8'u8),
        (FinishMemoryFigures(needKnown: true, needBytes: 5 * MiB,
          needCoversRun: true, leafPeakKnown: true,
          leafPeakBytes: 9 * MiB, leafSwapPeakKnown: true,
          leafSwapPeakBytes: 4 * MiB), 15'u8),
        # Measured, and 0: not the same as unknown.
        (FinishMemoryFigures(needKnown: true, needCoversRun: true), 3'u8),
        (FinishMemoryFigures(leafSwapPeakKnown: true), 8'u8)]:
      checkpoint $figures
      let bytes = encodeLeaseFinished(finish(figures))
      check bytes == bare & tail(flags, figures.needBytes,
        figures.leafPeakBytes, figures.leafSwapPeakBytes)
      var got: LeaseFinishedMessage
      check decodeLeaseFinished(bytes, got) == lfdOk
      check got.memoryFigures == figures

  test "a block that contradicts itself is refused":
    for (why, payload) in [
        ("an unknown flag", tail(17, 1, 0)),
        ("a need that covers the run, and no need", tail(6, 0, 1)),
        ("a need without its flag", tail(4, 1, 1)),
        ("a peak without its flag", tail(1, 1, 1)),
        ("a swap peak without its flag", tail(1, 1, 0, 1)),
        ("no figure at all", tail(0, 0, 0)),
        ("cut short", tail(5, 1, 1)[0 .. ^2]),
        ("followed by a byte", tail(5, 1, 1) & "x")]:
      checkpoint why
      var got: LeaseFinishedMessage
      check decodeLeaseFinished(bare & payload, got) == lfdMalformedPayload

  test "without a figure the finish is the earlier one, byte for byte":
    # Neither a cover without its need nor a number without its flag makes
    # a block.
    check encodeLeaseFinished(finish(FinishMemoryFigures(needBytes: 7,
      needCoversRun: true, leafPeakBytes: 7,
      leafSwapPeakBytes: 7))) == bare
    var got: LeaseFinishedMessage
    check decodeLeaseFinished(bare, got) == lfdOk
    check got.memoryFigures == FinishMemoryFigures()

  test "the block stands after the fields of the lower bits":
    var sent = finish(FinishMemoryFigures(needKnown: true, needBytes: 3))
    sent.partialTree = true
    sent.taskId = "task"
    sent.totals = FinishTotals(known: true, maxRssBytes: 11)
    let bytes = encodeLeaseFinished(sent)
    check bytes[^25 .. ^1] == tail(1, 3, 0)[4 .. ^1]
    var got: LeaseFinishedMessage
    check decodeLeaseFinished(bytes, got) == lfdOk
    # Whole, as bytes: a message with a variant in it has no `==`.
    check encodeLeaseFinished(got) == bytes
    check got.memoryFigures == sent.memoryFigures
    check got.partialTree
    check got.taskId == "task"
    check got.totals.maxRssBytes == 11

  test "minor 41 is announced":
    check MemoryFiguresMinor == 41'u16
    check RqspProtocolMinor >= MemoryFiguresMinor

  test "an answer carries the largest need after everything else":
    var answer = StatsResponseMessage(subject: statsSubjectDistribution,
      statsKey: "k", diagnostic: okDiagnostic())
    answer.distributions = @[
      ResourceDistributionWire(sampleCount: 3, peakRssBytesMax: 9),
      ResourceDistributionWire(sampleCount: 2, peakRssBytesMax: 8)]
    let without = encodeStatsResponse(answer)
    answer.distributions[1].needRuns = 2
    answer.distributions[1].needBytesMax = 7
    let sent = encodeStatsResponse(answer)
    # Without a need: the bytes an older client reads. With one: those, and
    # two numbers for each distribution.
    check sent.startsWith(without)
    check sent.len == without.len + 32
    var got: StatsResponseMessage
    check decodeStatsResponse(without, got)
    check got.distributions[1].needRuns == 0
    check decodeStatsResponse(sent, got)
    check encodeStatsResponse(got) == sent
    check got.distributions == answer.distributions
    # A figure without a run behind it, a list of nothing, and a cut one.
    check not decodeStatsResponse(without & repeat('\0', 8) &
      sent[^8 .. ^1] & sent[^16 .. ^1], got)
    check not decodeStatsResponse(without & repeat('\0', 32), got)
    check not decodeStatsResponse(sent[0 .. ^2], got)
    check not decodeStatsResponse(sent & "\0", got)
