## `runquota run --time-limit`: what the launcher says and reports when it
## ended the command at its limit (`CommandSpec.timeLimitMillis`). Shared by
## the leased run, the run without a daemon and the run inside a jobserver
## bridge, so that all three end alike.

import runquota_core/standard_streams
import runquota_process
import runquota_protocol

const TimeLimitExitCode* = 124
  ## The launcher's exit status when the command was ended at its limit: the
  ## one `timeout(1)` uses.
  ## https://www.gnu.org/software/coreutils/manual/html_node/timeout-invocation.html

const MaxTimeLimitMillis* = 7'u64 * 86_400_000'u64
  ## The longest limit taken: a week.

const ShortGraceMillis = 60_000
  ## The longest stop grace a stated limit leaves out.

proc durationText*(millis: int): string =
  ## `10m`, `90s`, `1500ms`: the largest unit that divides it.
  for (suffix, unit) in [("d", 86_400_000), ("h", 3_600_000), ("m", 60_000),
                         ("s", 1000)]:
    if millis mod unit == 0:
      return $(millis div unit) & suffix
  $millis & "ms"

proc statedLimitMillis*(limitMillis, graceMillis: int): uint64 =
  ## What a request states: the limit, and the stop grace on top when that is
  ## more than a minute, since the command may run through it. A daemon takes
  ## the job for a short one on the strength of this figure; a short grace is
  ## left out, or a limit of exactly 10 minutes would never count as short.
  uint64(limitMillis) +
    (if graceMillis > ShortGraceMillis: uint64(graceMillis) else: 0'u64)

proc sayTimeLimit*(child: LaunchedProcess; who: string): int =
  ## Says that the command was ended at its time limit; the exit status.
  sayNotice(who & ": the command was still running at its --time-limit of " &
    durationText(child.timeLimitMillis) & " and was ended")
  TimeLimitExitCode

proc timeLimitOutcome*(outcome: LeaseFinish): LeaseFinish =
  ## The finish of a command that was ended at its limit, from the finish its
  ## exit alone would give. Whatever it exited with after being told to end,
  ## it is no success, and nothing is learned from it as from one. A time-out
  ## needs evidence that the command was killed or failed; one that ended
  ## with status 0 was cancelled. A memory kill stays what it is.
  if outcome.kind in {lfCapExceeded, lfOomKilled}:
    return outcome
  var kill: KillEvidence
  if killEvidence(outcome.wireExitCode, outcome.wireSignal, kill):
    timedOut(kill)
  else:
    cancelled()
