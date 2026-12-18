## Whether a measured span can be judged, and against which clock.
##
## The kernel CPU counters and a sampler's sleep advance only while the
## guest runs. That is the monotonic clock. The wall clock also advances
## while a VM is paused: the timing tests printed a span whose wall delta
## was 15499 ms (another run, 18373 ms) beside a monotonic delta of 3012 ms
## (3005 ms). The counter ratio was 0.998 against the monotonic delta and
## 0.19 against the wall delta. Dividing by the wall clock failed a host
## that had not been running.
##
## A split wider than the caller's band is a capability skip that names
## both deltas. A narrower split is the same interval on both clocks, and
## the counter is judged against the monotonic one, so a healthy host still
## fails a short counter.

type
  ClockSpanKind* = enum
    spanPass
    spanFail
    spanSkip

  ClockSpanVerdict* = object
    kind*: ClockSpanKind
    wallMillis*: int64
    monoMillis*: int64
    ## `counterMillis / (monoMillis * cores)` when the clocks agreed.
    ratio*: float
    ## Names both deltas when `kind` is `spanSkip`.
    reason*: string

proc clockDiscontinuityReason*(wallMillis, monoMillis: int64;
                               bandLow, bandHigh: float): string =
  ## Empty when `wallMillis / monoMillis` lies inside `(bandLow, bandHigh)`.
  ## Otherwise a reason naming both deltas.
  ##
  ## One clock positive and the other not is a disagreement. Both
  ## non-positive is not a span to skip: the caller fails it.
  if wallMillis > 0 and monoMillis > 0:
    let clockRatio = float(wallMillis) / float(monoMillis)
    if clockRatio > bandLow and clockRatio < bandHigh:
      return ""
  elif wallMillis <= 0 and monoMillis <= 0:
    return ""
  "wall delta " & $wallMillis & " ms, monotonic delta " & $monoMillis & " ms"

proc judgeClockSpan*(wallMillis, monoMillis, counterMillis: int64;
                     cores: int; bandLow, bandHigh: float): ClockSpanVerdict =
  ## Skip when the clocks disagree by more than the band. Otherwise judge
  ## `counterMillis / (monoMillis * cores)` against the same open band.
  result.wallMillis = wallMillis
  result.monoMillis = monoMillis
  let disagreement = clockDiscontinuityReason(wallMillis, monoMillis,
    bandLow, bandHigh)
  if disagreement.len > 0:
    result.kind = spanSkip
    result.reason = disagreement
    return
  if monoMillis <= 0 or cores <= 0:
    result.kind = spanFail
    return
  result.ratio =
    float(counterMillis) / (float(monoMillis) * float(cores))
  if result.ratio > bandLow and result.ratio < bandHigh:
    result.kind = spanPass
  else:
    result.kind = spanFail

proc clockDiscontinuityReport*(reasons: openArray[string]): string =
  ## The capability record printed before a case skips. Each entry of
  ## `reasons` is a `clockDiscontinuityReason` (both deltas).
  result = "clock-continuity = unavailable ("
  for i, reason in reasons:
    if i > 0:
      result.add("; ")
    result.add(reason)
  result.add(")")
