## How `runquota daemon stop --wait` waits for the daemon to go.
##
## THE WAIT MUST NOT KEEP ALIVE WHAT IT WAITS FOR. `--wait` waits until the
## endpoint stops answering, and the only way to learn that a daemon answers
## is to connect and complete a Hello (`daemonReachable`, which deliberately
## does not trust a socket file that can outlive its daemon). But each probe
## is a client connection. A retiring daemon admits it, counts it as open
## from admission until a worker has read its EOF, and exits only once that
## count reaches zero. Probing at a fixed 100 ms meant that a daemon whose
## workers took longer than 100 ms to count a probe out always had the next
## probe open before the previous one was gone: it never became idle while
## `--wait` waited, and retired only after `--wait` gave up and reported
## "clients are still connected" with no client connected.
##
## THE GAP BACKS OFF, with no cap but the deadline. Whatever that latency
## is, the gap grows past it, after which the daemon has a moment between
## probes with nothing open and retires. The cost is detection: a daemon that
## exits after a long drain is noticed up to one gap later, at most about as
## long again as `--wait` had already waited, and never after the deadline.
## A daemon that exits at once, the common case, is still noticed at the
## first probe or 100 ms later.

const
  firstStopWaitGapMillis* = 100
    ## The gap before the second probe; each later gap doubles.

proc waitUntilUnreachable*(stillAnswers: proc(): bool;
                           timeoutMillis: int64;
                           nowMillis: proc(): int64;
                           pause: proc(millis: int64)): bool =
  ## Probe with `stillAnswers` until it reports false (returns true: the
  ## daemon has stopped) or `timeoutMillis` has passed (returns false). The
  ## first probe is immediate, the last one falls on the deadline, and the
  ## gap in between doubles from `firstStopWaitGapMillis`. `nowMillis` is a
  ## monotonic clock and `pause` sleeps; both are parameters so the schedule
  ## can be tested on a virtual clock.
  let deadline = nowMillis() + max(timeoutMillis, 0)
  var gap = int64(firstStopWaitGapMillis)
  while true:
    if not stillAnswers():
      return true
    let remaining = deadline - nowMillis()
    if remaining <= 0:
      return false
    pause(min(gap, remaining))
    # Saturate rather than overflow; the deadline caps every pause anyway.
    gap = if gap > high(int64) div 2: high(int64) else: gap * 2
