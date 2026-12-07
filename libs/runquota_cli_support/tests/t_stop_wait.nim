## `runquota daemon stop --wait` must not keep the daemon it waits for busy
## with its own probes.
##
## THE DEFECT. A retiring `runquotad` exits once no client connection is
## open, and counts a connection from admission until a worker has read its
## EOF. `--wait` probed every 100 ms by connecting. When the workers took
## longer than 100 ms to count a probe out, the next probe was always open
## before the previous one was gone, so the daemon never became idle while
## `--wait` waited, and `--wait` reported "clients are still connected" with
## none connected.
##
## WHY A MODEL AND A VIRTUAL CLOCK, NOT A REAL DAEMON. The defect needs a
## daemon whose workers are slower than the polling interval. A real
## `runquotad` is that slow only on a badly overloaded host, and nothing in
## it can be made slow on purpose without a test-only product knob. So the
## daemon is modelled by exactly the rule that decides the outcome: it
## retires at the first moment no probe is still counted, that is, once
## `countOutMillis` has passed since the last probe closed with no new probe
## in between. The clock is virtual, so a 60-second wait runs in
## microseconds and the outcome does not depend on the host's load. The real
## daemon's rule is covered against a real daemon in
## `tests/integration/t_daemon_retirement.nim`; the CLI's use of this
## schedule is covered there by every `daemon stop --wait` case.

import std/unittest

import runquota_cli_support/stop_wait

type
  ModelDaemon = ref object
    countOutMillis: int64
      ## How long after a probe closes the daemon still counts it.
    heldByClient: bool
      ## A real client stays connected: the daemon never becomes idle.
    lastCloseAt: int64
      ## When the last connection closed: the `stop` request's own, at 0.
    exited: bool
    probes: int
    probeTimes: seq[int64]
    remainings: seq[int64]
      ## The budget each probe was told was left.

proc run(daemon: ModelDaemon; timeoutMillis: int64;
         elapsed: var int64): bool =
  var clock = 0'i64
  let stillAnswers = proc(remainingMillis: int64): bool =
    let now = clock
    daemon.remainings.add(remainingMillis)
    if not daemon.exited and not daemon.heldByClient and
        now - daemon.lastCloseAt >= daemon.countOutMillis:
      # Nothing has been counted since the last close was counted out: the
      # daemon went idle in that gap and retired.
      daemon.exited = true
    if daemon.exited:
      return false
    inc daemon.probes
    daemon.probeTimes.add(now)
    daemon.lastCloseAt = now   # the probe is a Hello and an immediate close
    true
  result = waitUntilUnreachable(stillAnswers, timeoutMillis,
    nowMillis = proc(): int64 = clock,
    pause = proc(millis: int64) =
      doAssert millis > 0, "a pause of " & $millis & " ms"
      clock += millis)
  elapsed = clock

suite "daemon stop --wait probing":
  test "a daemon slower to count a probe out than the first gap still stops":
    # THE REGRESSION. 300 ms is three times the old fixed 100 ms gap: with it
    # every probe arrived while the previous one was still counted, and the
    # wait ran to its deadline.
    let daemon = ModelDaemon(countOutMillis: 300)
    var elapsed = 0'i64
    check daemon.run(60_000, elapsed)
    check daemon.exited
    # Found at the first probe after the gap outgrew the latency: probes at
    # 0, 100, 300, then 700 finds it gone.
    check elapsed == 700
    check daemon.probeTimes == @[0'i64, 100, 300]

  test "however slow the daemon, it stops while the deadline allows":
    for countOut in [1'i64, 99, 100, 101, 1_000, 5_000, 20_000]:
      let daemon = ModelDaemon(countOutMillis: countOut)
      var elapsed = 0'i64
      check daemon.run(60_000, elapsed)
      check daemon.exited
      # Never noticed later than one doubling after it could have gone.
      check elapsed <= max(4 * countOut, 2 * firstStopWaitGapMillis)

  test "a daemon that has already gone is noticed at the first probe":
    let daemon = ModelDaemon(countOutMillis: 0)
    var elapsed = 0'i64
    check daemon.run(60_000, elapsed)
    check elapsed == 0
    check daemon.probes == 0

  test "a daemon a client holds open runs the wait to its deadline":
    # The other side: backing off must not end the wait early, and the last
    # probe is taken at the deadline itself.
    let daemon = ModelDaemon(countOutMillis: 1, heldByClient: true)
    var elapsed = 0'i64
    check not daemon.run(60_000, elapsed)
    check elapsed == 60_000
    check daemon.probeTimes[^1] == 60_000
    # Every probe is told what is left of the budget, so it can bound its
    # own wait by it, and the last one is told nothing is.
    for i, at in daemon.probeTimes:
      check daemon.remainings[i] == 60_000 - at
    check daemon.remainings[^1] == 0
    # Logarithmic, not one probe per 100 ms.
    check daemon.probes <= 12

  test "a zero timeout probes once":
    let daemon = ModelDaemon(countOutMillis: 1, heldByClient: true)
    var elapsed = 0'i64
    check not daemon.run(0, elapsed)
    check elapsed == 0
    check daemon.probes == 1

  test "a timeout too long for the clock saturates instead of overflowing":
    check secondsToMillis(0) == 0
    check secondsToMillis(-5) == 0
    check secondsToMillis(60) == 60_000
    check secondsToMillis(high(int64)) == high(int64)
    check secondsToMillis(high(int64) div 1000 + 1) == high(int64)
    # And the deadline it makes does not overflow on a clock already far
    # from zero: the daemon goes 700 ms in, and the wait reports it at the
    # probe that falls there.
    var clock = 1_000_000_000'i64
    let stillAnswers = proc(remainingMillis: int64): bool =
      if clock - 1_000_000_000 >= 700: return false
      true
    check waitUntilUnreachable(stillAnswers, high(int64),
      nowMillis = proc(): int64 = clock,
      pause = proc(millis: int64) = clock += millis)
    check clock - 1_000_000_000 == 700

  test "a pause longer than one sleep can take is slept in pieces":
    var pieces: seq[int] = @[]
    sleepInPieces(3 * longestSingleSleepMillis + 5,
      proc(piece: int) = pieces.add(piece))
    check pieces == @[int(high(int32)), int(high(int32)), int(high(int32)), 5]
    pieces.setLen(0)
    sleepInPieces(250, proc(piece: int) = pieces.add(piece))
    check pieces == @[250]
    pieces.setLen(0)
    sleepInPieces(0, proc(piece: int) = pieces.add(piece))
    check pieces.len == 0
