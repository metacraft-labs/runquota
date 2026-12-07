## The wire form of client-initiated narrowing and declared plans
## (protocol minor 21, `ClientNarrowMinor`): `LeaseNarrow` (kind 58) and
## `DeclareLeasePlan` (kind 59), both answered by `LeaseResize`.
##
## What is asserted, each with the mutation it fails under:
##
## * THE NUMBERS ARE FIXED: the minor is 21, the one after
##   `ExpectedMemoryMinor`, the daemon announces it, and the kinds are 58 and
##   59. Mutation: renumbering either kind, or announcing 20, fails the pins -- an older
##   client would then send a frame a newer daemon reads as something else.
## * BOTH ROUND-TRIP, including a plan of zero phases (which clears a plan)
##   and one of exactly `MaxLeasePlanPhases`. Mutation: dropping a field from
##   either encoder fails the comparison.
## * A DECODER REFUSES WHAT IT MUST NOT GUESS: a trailing byte, a short
##   payload, a phase count above `MaxLeasePlanPhases` (read before any phase,
##   so a count from the wire never sizes an allocation), and a count that
##   disagrees with the payload's length. Mutation: dropping the
##   `remaining != 0` check or the count bound accepts them.
##
## No mocks: the protocol module's own encoders and decoders.

import std/unittest

import runquota_core
import runquota_protocol

proc plan(count: int): seq[LeasePlanPhase] =
  for i in 0 ..< count:
    result.add(LeasePlanPhase(cpuMilli: uint32(1000 * (i + 1)),
      expectedMillis: uint32(500 * i)))

suite "client narrowing and declared plans on the wire":
  test "the minor and the kinds are fixed":
    check ClientNarrowMinor == 21'u16
    check ClientNarrowMinor == ExpectedMemoryMinor + 1'u16
    check RqspProtocolMinor >= ClientNarrowMinor
    check ord(rqLeaseNarrow) == 58
    check ord(rqDeclareLeasePlan) == 59
    check MaxLeasePlanPhases == 32

  test "LeaseNarrow round-trips":
    let sent = LeaseNarrowMessage(sessionId: sessionId(7'u64),
      leaseId: leaseId(42'u64), cpuTargetMilli: 3000'u32)
    var got: LeaseNarrowMessage
    check decodeLeaseNarrow(encodeLeaseNarrow(sent), got)
    check got.sessionId.value == 7'u64
    check got.leaseId.value == 42'u64
    check got.cpuTargetMilli == 3000'u32

  test "DeclareLeasePlan round-trips, empty and full":
    for count in [0, 1, 3, MaxLeasePlanPhases]:
      let sent = DeclareLeasePlanMessage(sessionId: sessionId(7'u64),
        leaseId: leaseId(42'u64), phases: plan(count))
      var got: DeclareLeasePlanMessage
      check decodeDeclareLeasePlan(encodeDeclareLeasePlan(sent), got)
      check got.sessionId.value == 7'u64
      check got.leaseId.value == 42'u64
      check got.phases == sent.phases

  test "a decoder refuses what it must not guess":
    let narrow = encodeLeaseNarrow(LeaseNarrowMessage(
      sessionId: sessionId(1'u64), leaseId: leaseId(2'u64),
      cpuTargetMilli: 1000'u32))
    var n: LeaseNarrowMessage
    check not decodeLeaseNarrow(narrow & "\0", n)
    check not decodeLeaseNarrow(narrow[0 ..< narrow.len - 1], n)

    let full = encodeDeclareLeasePlan(DeclareLeasePlanMessage(
      sessionId: sessionId(1'u64), leaseId: leaseId(2'u64), phases: plan(2)))
    var p: DeclareLeasePlanMessage
    check not decodeDeclareLeasePlan(full & "\0", p)
    check not decodeDeclareLeasePlan(full[0 ..< full.len - 1], p)
    # One phase too many, encoded by hand: refused on the count.
    let tooMany = encodeDeclareLeasePlan(DeclareLeasePlanMessage(
      sessionId: sessionId(1'u64), leaseId: leaseId(2'u64),
      phases: plan(MaxLeasePlanPhases + 1)))
    check not decodeDeclareLeasePlan(tooMany, p)
    # A count of 2^32 - 1 with no phases after it: refused before reading.
    var huge = full[0 ..< 16]
    huge.add("\xff\xff\xff\xff")
    check not decodeDeclareLeasePlan(huge, p)
