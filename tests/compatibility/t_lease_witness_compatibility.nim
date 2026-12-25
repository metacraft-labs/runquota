## THE WITNESS IN `LeaseRunning` ACROSS PROTOCOL MINORS.
##
## An earlier daemon refuses a `LeaseRunning` with bytes behind the fields it
## knows. So the witness is left out of the message, not sent empty, and a
## client sends one only to a daemon at `LeaseWitnessMinor` or above.
##
## NO MOCKS: the real codec, and the earlier decoder written out here as it
## was before the field.

import std/unittest

import runquota_core
import runquota_protocol

proc running(witness: string): LeaseRunningMessage =
  LeaseRunningMessage(sessionId: sessionId(7), leaseId: leaseId(9),
    childProcessId: 1234, processGroupId: 1234, cleanupRegistered: true,
    witnessPath: witness)

const EarlierSize = 8 + 8 + 8 + 8 + 1
  ## Two ids, two pids and a flag: all an earlier daemon reads.

suite "the witness on the wire":
  test "minor 40 follows the peak-origin minor and is announced":
    check LeaseWitnessMinor == 40'u16
    check LeaseWitnessMinor == PeakOriginMinor + 1'u16
    check RqspProtocolMinor >= LeaseWitnessMinor

  test "it round-trips":
    var back: LeaseRunningMessage
    check decodeLeaseRunning(encodeLeaseRunning(
      running("/sys/fs/cgroup/a/cap-1-1")), back)
    check $back == $running("/sys/fs/cgroup/a/cap-1-1")

  test "without one the message is the earlier one, byte for byte":
    let plain = encodeLeaseRunning(running(""))
    check plain.len == EarlierSize
    let full = encodeLeaseRunning(running("/x"))
    check full.len > EarlierSize
    check full[0 ..< EarlierSize] == plain
    var back: LeaseRunningMessage
    check decodeLeaseRunning(plain, back)
    check $back == $running("")

  test "an empty, cut, oversized or followed witness is refused":
    let plain = encodeLeaseRunning(running(""))
    let full = encodeLeaseRunning(running("/x"))
    var back: LeaseRunningMessage
    for size in EarlierSize + 1 ..< full.len:
      checkpoint $size
      check not decodeLeaseRunning(full[0 ..< size], back)
    var followed = full
    followed.add(full[^1])
    check not decodeLeaseRunning(followed, back)
    # The empty string's encoding: the full one's length field with zeroes.
    var empty = full[0 ..< full.len - 2]
    for i in plain.len ..< empty.len:
      empty[i] = default(typeof(empty[i]))
    check not decodeLeaseRunning(empty, back)
    var long = newString(MaxWitnessPathLen)
    for c in long.mitems: c = 'a'
    check decodeLeaseRunning(encodeLeaseRunning(running(long)), back)
    check not decodeLeaseRunning(encodeLeaseRunning(running(long & "a")), back)
