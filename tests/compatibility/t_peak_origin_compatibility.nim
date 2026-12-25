## Where a corroborated peak came from, on the wire (protocol minor
## `PeakOriginMinor`, 39), and what an older peer sees.
##
## Bit 5 of a decision's flags (`DecisionPeakOriginBit`) says the
## corroborated peak P is followed by its `PeakOrigin`. The daemon sets it
## only beside P, only toward a client that announced minor 39 or above, and
## only when the origin is recorded.
##
## WHAT IS GUARDED, each with the mutation that turns it red:
##
## * The minor is 39, past `InspectionPartsMinor` (37 and 38 are assigned to
##   changes that land before it), and the daemon announces it. Mutation:
##   leaving `RqspProtocolMinor` at 36.
## * The origin round-trips in a grant and in a decision batch whose other
##   decisions carry none. Mutation: the batch not reading it.
## * A CLIENT OF ANY MINOR FROM 36 TO 38 is sent P without it, and reads the
##   grant to the end.
##   Mutation: `capForClientMinor` leaving the origin in.
## * No origin goes out without a P or when it is not recorded, and a grant
##   with an unknown ending or no peaks is refused. Mutation: the decoder
##   taking any number for an ending.
##
## NO MOCKS: the real encoders and decoders over values.

import std/unittest

import runquota_codec
import runquota_core
import runquota_protocol
import runquota_daemon/memory_caps

const
  GiBytes = 1'u64 shl 30
  Failed = PeakOrigin(ending: reFailed, endingCode: 137'u32,
    unixMillis: 1_798_143_063_000'u64, windowPeaks: 5'u32)
  Crashed = PeakOrigin(ending: reCrashed, endingCode: 11'u32,
    unixMillis: 1_798_143_064_000'u64, windowPeaks: 3'u32)
  Succeeded = PeakOrigin(ending: reSucceeded,
    unixMillis: 1_798_143_065_000'u64, windowPeaks: 8'u32)

proc capWith(peak: uint64; origin: PeakOrigin; kill = 0'u64): GrantMemoryCap =
  GrantMemoryCap(known: true, capBytes: 2'u64 * GiBytes, basis: mcbLearned,
    factorMilli: 2_000'u32, budgetBytes: 16'u64 * GiBytes, killBytes: kill,
    corroboratedPeakBytes: peak, corroboratedPeakOrigin: origin)

proc granted(cap: GrantMemoryCap): LeaseGrantedMessage =
  LeaseGrantedMessage(sessionId: sessionId(7), leaseId: leaseId(10),
    resources: resourceVector(milliCpu(3000), bytes(1024'u64)), memoryCap: cap)

proc minor36DecodesGranted(payload: string): bool =
  ## A minor-36 client's `decodeLeaseGranted`, for a grant without a
  ## provenance: everything up to P, and nothing after it.
  var r = reader(payload)
  var u64v: uint64
  var flags, u32v: uint32
  var u8v: uint8
  var resources: ResourceVector
  if not r.readU64(u64v) or not r.readU64(u64v): return false
  if not r.readResourceVector(resources): return false
  if not r.readU32(flags): return false
  if (flags and 2'u32) != 0'u32:
    if not (r.readU64(u64v) and r.readU8(u8v) and r.readU64(u64v) and
        r.readU32(u32v) and r.readU64(u64v)): return false
    if (flags and 8'u32) != 0'u32 and not r.readU64(u64v): return false
    if (flags and 16'u32) != 0'u32 and not r.readU64(u64v): return false
  r.remaining == 0

suite "the origin of the corroborated peak on the wire":
  test "minor 39 is past the inspection-parts minor and is announced":
    check PeakOriginMinor == 39'u16
    check PeakOriginMinor > InspectionPartsMinor
    check RqspProtocolMinor >= PeakOriginMinor

  test "it round-trips in a grant, with and without a kill figure":
    for origin in [Failed, Crashed, Succeeded]:
      for kill in [0'u64, 12'u64 * GiBytes]:
        let cap = capWith(4'u64 * GiBytes, origin, kill)
        var back: LeaseGrantedMessage
        check decodeLeaseGranted(encodeLeaseGranted(granted(cap)), back)
        check back.memoryCap == cap

  test "it round-trips in a decision batch beside decisions without one":
    var batch = LeaseDecisionBatchMessage(sessionId: sessionId(7))
    for i, cap in [capWith(4'u64 * GiBytes, Failed, 9'u64 * GiBytes),
                   capWith(3'u64 * GiBytes, PeakOrigin()),
                   capWith(0'u64, PeakOrigin()),
                   capWith(5'u64 * GiBytes, Crashed)]:
      batch.decisions.add(LeaseDecision(clientCandidateId: uint64(i),
        leaseId: leaseId(uint64(i) + 10'u64), kind: leaseDecisionGranted,
        resources: resourceVector(milliCpu(1000), bytes(1024'u64)),
        memoryCap: cap))
    var back: LeaseDecisionBatchMessage
    check decodeLeaseDecisionBatch(encodeLeaseDecisionBatch(batch), back)
    check back.decisions.len == batch.decisions.len
    for i in 0 ..< back.decisions.len:
      check back.decisions[i].memoryCap == batch.decisions[i].memoryCap

  test "a client of minor 36, 37 or 38 is sent P without it, and reads it":
    let cap = capWith(4'u64 * GiBytes, Failed, 12'u64 * GiBytes)
    for minor in InspectionPartsMinor ..< PeakOriginMinor:
      let older = capForClientMinor(cap, minor)
      check older.corroboratedPeakBytes == 4'u64 * GiBytes
      check older.corroboratedPeakOrigin == PeakOrigin()
      check minor36DecodesGranted(encodeLeaseGranted(granted(older)))
    # The control: that decoder does refuse the origin's bytes.
    check not minor36DecodesGranted(encodeLeaseGranted(granted(cap)))
    check capForClientMinor(cap, PeakOriginMinor) == cap

  test "none goes out without a P, and a malformed one is refused":
    var back: LeaseGrantedMessage
    check decodeLeaseGranted(encodeLeaseGranted(granted(
      capWith(0'u64, Failed))), back)
    check back.memoryCap.corroboratedPeakOrigin == PeakOrigin()
    # The origin ends the message: peaks (4), time (8), ending (1), code (4).
    let good = encodeLeaseGranted(granted(capWith(4'u64 * GiBytes, Failed)))
    check decodeLeaseGranted(good, back)
    var ending = good
    ending[^5] = '\x04'
    check not decodeLeaseGranted(ending, back)
    ending[^5] = '\x00'
    check not decodeLeaseGranted(ending, back)
    var peaks = good
    for i in 14 .. 17:
      peaks[^i] = '\x00'
    check not decodeLeaseGranted(peaks, back)
    check not decodeLeaseGranted(good[0 ..< good.len - 1], back)
