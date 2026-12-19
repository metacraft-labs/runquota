## A guest pause, as the timing tests measured it, is a skip that names
## both clocks. The cloud VM is Linux and does not pause, so the readings
## are the ones the macOS runs printed:
##
##   wall 15499 ms, monotonic 3012 ms, total counter delta 48090 ms on 16
##   logical cores: 0.998 of the monotonic delta, 0.194 of the wall delta.
##   Another run: wall 18373 ms, monotonic 3005 ms, counter 47970 ms
##   (0.998 and 0.163).
##
## The counters keep the monotonic clock. Dividing them by the wall clock
## is a failure verdict. Agreeing clocks are still judged: a short counter
## fails, and a counter that matches the monotonic elapsed time passes.

import std/[strutils, unittest]
import clock_span

const
  bandLow = 0.95
  bandHigh = 1.05

suite "clock discontinuity":
  test "a guest pause is a skip that names both deltas":
    # 48090 / (3012 * 16) = 0.998 of the monotonic delta, and
    # 48090 / (15499 * 16) = 0.194 against the wall clock. The band is
    # (0.95, 1.05).
    let verdict = judgeClockSpan(15_499, 3_012, 48_090, 16, bandLow, bandHigh)
    check verdict.kind == spanSkip
    check verdict.reason == clockDiscontinuityReason(15_499, 3_012,
      bandLow, bandHigh)
    check "wall" in verdict.reason
    check "monotonic" in verdict.reason
    check "15499" in verdict.reason
    check "3012" in verdict.reason
    let report = clockDiscontinuityReport(@[verdict.reason])
    check report.startsWith("clock-continuity = unavailable (")
    check "15499" in report
    check "3012" in report

    # The other observed pause. 47970 / (3005 * 16) = 0.998 of monotonic.
    let other = judgeClockSpan(18_373, 3_005, 47_970, 16, bandLow, bandHigh)
    check other.kind == spanSkip
    check "wall" in other.reason
    check "monotonic" in other.reason
    check "18373" in other.reason
    check "3005" in other.reason

  test "the recorded counters are a failure when judged on the wall clock":
    # The verdict the tests reached before the guard: the same counters over
    # the wall delta on both sides read 0.194 and 0.163, outside the band.
    # This is why the pause has to be recognised, not tolerated.
    let first = judgeClockSpan(15_499, 15_499, 48_090, 16, bandLow, bandHigh)
    check first.kind == spanFail
    check first.ratio < 0.2
    let second = judgeClockSpan(18_373, 18_373, 47_970, 16, bandLow, bandHigh)
    check second.kind == spanFail
    check second.ratio < 0.2
    # And on the monotonic delta both sides, both are a pass at 0.998.
    let firstMono = judgeClockSpan(3_012, 3_012, 48_090, 16, bandLow, bandHigh)
    check firstMono.kind == spanPass
    check firstMono.ratio > 0.997 and firstMono.ratio < 0.999

  test "agreeing clocks with short counters fail":
    # One millisecond apart, inside the band, the same agreement a healthy
    # span printed. The counter is a fifth of the monotonic elapsed time.
    let verdict = judgeClockSpan(3_012, 3_013, 600, 1, bandLow, bandHigh)
    check verdict.kind == spanFail
    # Four cores would have counted 12004 ms. Half of that is still short.
    check judgeClockSpan(3_000, 3_001, 6_000, 4, bandLow, bandHigh).kind ==
      spanFail

  test "agreeing clocks with matching counters pass":
    # 3006 / 3013 = 0.998, and the clocks differ by 1 ms.
    let verdict = judgeClockSpan(3_012, 3_013, 3_006, 1, bandLow, bandHigh)
    check verdict.kind == spanPass
    check clockDiscontinuityReason(3_012, 3_013, bandLow, bandHigh).len == 0
    # One millisecond per core, summed.
    check judgeClockSpan(3_000, 3_001, 12_004, 4, bandLow, bandHigh).kind ==
      spanPass
