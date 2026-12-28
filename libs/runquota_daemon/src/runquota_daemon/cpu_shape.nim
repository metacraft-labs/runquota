## The learned CPU estimate of one command stats key: what its finishes'
## totals and CPU profiles say about how much CPU it uses, when, and for how
## long.
##
## WHAT IS KEPT, AND FROM WHICH FINISHES.
##
## * Totals (CPU time per run) from every finish that carries them, whether
##   or not it brought a profile, so a command whose launcher never samples
##   still has a CPU estimate.
## * The expected uncontended duration at each granted width, and the
##   SHAPE, a curve of CPUs used at ``ShapePoints`` points of the elapsed
##   fraction of the run, only from UNCONTENDED finishes: a run that shared
##   a saturated host took longer and drew a flatter curve than the command
##   needs, and folding it in would teach admission the contention rather
##   than the command.
## * And only from a REPRESENTATIVE finish: one that succeeded and did not
##   run on a reclaimed grant (``representative``). A command that hung
##   until something stopped it would stretch the expected duration, so
##   the next run's wide phase would be predicted far too late; one that
##   failed early ran only part of its curve; a reclaimed run was slowed by
##   its lower scheduling weight.
## * And the shape only when it ACCOUNTS FOR THE RUN'S CPU
##   (``accountsForTotals``). The launcher samples a tree by walking its
##   live descendants, so a process that left the tree is missing from the
##   profile, while the totals can cover it. Such a curve is too low, and
##   admission would lend CPU the command is using. The duration still
##   counts: it does not depend on who used the CPU. A shape that is
##   learned is SCALED UP to the totals (``scaledToTotals``), so the little
##   it missed is in the curve's area. Scaling restores the amount, not the
##   moment: CPU missing from one part of the run is spread over all of it,
##   which is why the accepted share is high.
##
## Each figure is a conservative quantile (``ConservativeQuantile``,
## nearest rank) over the most recent ``ShapeHistory`` observations, so the
## estimate follows a command that changes and costs a bounded amount per
## key.
##
## CONTENDED OR NOT. The daemon judges a finish from the in-memory ambient
## samples over its run: the host's mean CPU busy share, less the share
## this execution itself used (its totals over its duration), is what
## everything else on the host drew. At or under the configured share the
## run is uncontended. This subtracts the execution's own use rather than
## relying on the samples' ``foreign_*`` columns, which subtract only what
## clients self-report while they run -- and no production client does, so
## ``foreign`` would include the execution being judged. With no sample in
## the window (sampling off, or a run shorter than one cadence) the run
## cannot be judged and is not folded into the duration or the shape.
##
## Pure: no clock, no I/O, no daemon state. The daemon supplies the busy
## share and the host's CPU count.

import std/[algorithm, tables]

import runquota_core/cpu_profile
import runquota_core/types

const
  ShapePoints* = 20
  ShapeHistory* = 16
  ConservativeQuantile* = 0.9
  DefaultUncontendedOtherCpuPct* = 25.0
    ## The default ceiling on the share of the host's CPU that everything
    ## other than the execution may have used for its run to count as
    ## uncontended (`runquotad --profile-uncontended-pct`).
  ShapeCoveragePct* = 95'u64
    ## The least share of a run's total CPU its shape must account for to
    ## be learned.
  MaxAccountedPermille* = 10_000'u64
    ## The most ``accountedPermille`` reports: ten times the totals.
  ShapeShortfallMicros* = 100_000'u64
    ## A shortfall up to this much CPU is always allowed: on a run of a few
    ## hundred milliseconds the profile and the totals, read by different
    ## mechanisms, differ by more than a tenth without anything missing.

type
  ContentionVerdict* = enum
    cvUncontended = "uncontended"
    cvContended = "contended"
    cvUnknown = "unknown"

  CpuShape* = array[ShapePoints, uint32]
    ## Milli-CPUs at the midpoint of each twentieth of the run.

  IoShape* = array[ShapePoints, uint32]
    ## KiB per second of storage I/O (read + written) over each twentieth
    ## of the run: when in a run the I/O happens, not only how much.

  CpuShapeEstimate* = object
    totalsSeen*: uint32
    profilesFolded*: uint32
    contendedSkipped*: uint32
    unjudgedSkipped*: uint32
    unrepresentativeSkipped*: uint32
      ## Finishes that did not succeed, or ran on a reclaimed grant.
    partialProfilesSkipped*: uint32
      ## Profiles that did not account for their run's CPU.
    accounted: seq[uint64]
      ## Ring of the last ``ShapeHistory`` finishes' ``accountedPermille``,
      ## from every finish with totals and a profile, learned from or not:
      ## what the accepted share is judged by.
    cpuMillis: seq[uint64]
      ## Ring of the last ``ShapeHistory`` CPU totals.
    shapes: seq[CpuShape]
      ## Ring of the last ``ShapeHistory`` uncontended shapes.
    durations: Table[uint32, seq[uint64]]
      ## Granted width (milli-CPUs) -> ring of uncontended durations.
    runMillis: Table[uint32, seq[uint64]]
      ## Granted width -> ring of the durations of ALL representative runs,
      ## contended ones too: what `knownToEndWithin` reads. A busy host
      ## contends nearly every run, and a run that ended in time under
      ## contention says so all the better.
    recentMillis: seq[uint64]
      ## Ring of the durations of the command's last runs, at any width and
      ## with any end (failed, stopped and reclaimed ones too). A long one
      ## is evidence against `knownToEndWithin` until as many later runs
      ## have pushed it out.
    ioRates: seq[uint64]
      ## Ring of I/O rates, bytes per second over the run, from every
      ## finish whose totals and I/O totals are known.
    ioWaitPermille: seq[uint64]
      ## Ring of I/O-wait shares, in thousandths: the tree's block-I/O wait
      ## over its ACTIVE time (wait + CPU time), from every finish that
      ## measured the wait. Active time rather than the run's duration, so a
      ## wide tree that is busy on many CPUs is not read as waiting, and
      ## one that mostly waits is, whatever its width.
    ioShapes: seq[IoShape]
      ## Ring of I/O shapes, from every finish with an I/O series. Not
      ## filtered by contention: what a command reads and writes does not
      ## change with how loaded the host's CPUs were.

proc pushRing[T](ring: var seq[T]; value: T) =
  if ring.len >= ShapeHistory:
    ring.delete(0)
  ring.add(value)

proc conservative(values: openArray[uint64]): uint64 =
  ## Nearest-rank ``ConservativeQuantile`` of ``values`` (non-empty).
  var sorted = @values
  sorted.sort()
  let rank = max(1, int(float64(sorted.len) * ConservativeQuantile + 0.999999))
  sorted[min(rank, sorted.len) - 1]

proc contention*(hostBusyPct: float64; samples: int; ownCpuMicros: uint64;
                 durationMillis: uint64; hostCpus: int;
                 uncontendedOtherPct: float64): ContentionVerdict =
  ## Whether a run was contended: see the module header. ``hostBusyPct``
  ## is the mean of ``samples`` ambient samples over the run.
  if samples <= 0 or durationMillis == 0'u64 or hostCpus <= 0:
    return cvUnknown
  let ownPct = 100.0 * (float64(ownCpuMicros) / 1000.0) /
    (float64(durationMillis) * float64(hostCpus))
  let otherPct = max(0.0, hostBusyPct - ownPct)
  if otherPct <= uncontendedOtherPct: cvUncontended else: cvContended

proc resample*(profile: CpuProfile; durationMillis: uint64): CpuShape =
  ## The profile as ``ShapePoints`` means over equal fractions of the run.
  ##
  ## Sample ``i`` covers ``[i, i+1) * interval``; the run's end is the
  ## launcher's duration, so the last sample stretches or is cut to meet
  ## it (a profile's last sample may be partial, see
  ## ``runquota_core/cpu_profile``). Each point is the time-weighted mean of
  ## the samples overlapping its twentieth.
  let n = profile.samples.len
  if n == 0 or profile.intervalMillis == 0'u32:
    return
  let interval = float64(profile.intervalMillis)
  var total = float64(durationMillis)
  if total <= 0.0:
    total = interval * float64(n)
  let bin = total / float64(ShapePoints)
  for k in 0 ..< ShapePoints:
    let lo = bin * float64(k)
    let hi = bin * float64(k + 1)
    var area = 0.0
    for i in 0 ..< n:
      let sLo = interval * float64(i)
      let sHi = if i == n - 1: max(total, interval * float64(n))
                else: interval * float64(i + 1)
      let overlap = min(hi, sHi) - max(lo, sLo)
      if overlap > 0.0:
        area += overlap * float64(profile.samples[i])
    result[k] = uint32(area / bin + 0.5)

proc accountedCpuMicros(shape: CpuShape; totals: FinishTotals): float64 =
  ## The CPU ``shape``, the run's own resampled profile, holds over the
  ## run's real duration.
  var pointSum = 0'u64
  for value in shape:
    pointSum += uint64(value)
  # Milli-CPUs times milliseconds are microseconds of CPU.
  float64(pointSum) * float64(totals.durationMillis) / float64(ShapePoints)

proc accountedPermille*(shape: CpuShape; totals: FinishTotals): uint64 =
  ## The share of the run's total CPU that ``shape`` holds, in thousandths:
  ## 1000 when it holds all of it (or the run used none), more when late
  ## readings made it hold too much, at most ``MaxAccountedPermille``.
  let used = float64(totals.totalCpuMicros)
  if used <= 0.0:
    return 1000'u64
  uint64(min(shape.accountedCpuMicros(totals) * 1000.0 / used + 0.5,
    float64(MaxAccountedPermille)))

proc scaledToTotals*(shape: CpuShape; totals: FinishTotals): CpuShape =
  ## ``shape`` scaled up so that it holds the CPU its totals say the run
  ## used. A shape that already holds as much is returned as it is, never
  ## scaled down: too high a curve only lends less. So is an empty one,
  ## which has nothing to scale (at most ``ShapeShortfallMicros`` of CPU
  ## went unseen, or it would not have been accepted).
  let held = shape.accountedCpuMicros(totals)
  let used = float64(totals.totalCpuMicros)
  if held <= 0.0 or held >= used:
    return shape
  let factor = used / held
  for k in 0 ..< ShapePoints:
    result[k] = uint32(min(float64(shape[k]) * factor + 0.5,
      float64(high(uint32))))

proc accountsForTotals*(shape: CpuShape; totals: FinishTotals): bool =
  ## Whether ``shape``, the run's own resampled profile, holds the CPU its
  ## totals say the run used: at least ``ShapeCoveragePct`` of it, or all
  ## but ``ShapeShortfallMicros``. Judged on the resampled shape, whose
  ## area is over the run's real duration, not on
  ## ``cpu_profile.profileCpuMicros``, which counts a partial last sample
  ## as a full interval and so can hide what is missing.
  let held = shape.accountedCpuMicros(totals)
  let used = float64(totals.totalCpuMicros)
  held + float64(ShapeShortfallMicros) >= used or
    held * 100.0 >= used * float64(ShapeCoveragePct)

proc fold*(estimate: var CpuShapeEstimate; totals: FinishTotals;
           profile: CpuProfile; grantedMilli: uint32;
           verdict: ContentionVerdict; representative = true) =
  ## Fold one finish in. Totals always; duration and shape only when the
  ## run was uncontended and ``representative`` (it succeeded, on a grant
  ## that was not reclaimed); the shape only when it accounts for the
  ## totals, and scaled up to them. What share a profile accounted for is
  ## kept for every finish that brought one.
  if not totals.known:
    return
  inc estimate.totalsSeen
  estimate.cpuMillis.pushRing(totals.totalCpuMicros div 1000'u64)
  var shape: CpuShape
  if profile.present:
    shape = resample(profile, totals.durationMillis)
    estimate.accounted.pushRing(shape.accountedPermille(totals))
  estimate.recentMillis.pushRing(totals.durationMillis)
  if not representative:
    inc estimate.unrepresentativeSkipped
    return
  var runs = estimate.runMillis.getOrDefault(grantedMilli)
  runs.pushRing(totals.durationMillis)
  estimate.runMillis[grantedMilli] = runs
  case verdict
  of cvContended:
    inc estimate.contendedSkipped
    return
  of cvUnknown:
    inc estimate.unjudgedSkipped
    return
  of cvUncontended:
    discard
  var ring = estimate.durations.getOrDefault(grantedMilli)
  ring.pushRing(totals.durationMillis)
  estimate.durations[grantedMilli] = ring
  if profile.present:
    if not shape.accountsForTotals(totals):
      inc estimate.partialProfilesSkipped
      return
    estimate.shapes.pushRing(shape.scaledToTotals(totals))
    inc estimate.profilesFolded

proc resampleIo*(series: IoProfile; durationMillis: uint64): IoShape =
  ## The series as ``ShapePoints`` rates (KiB/s) over equal fractions of
  ## the run: the CPU profile's resampling, on the per-interval byte counts
  ## turned into rates over the nominal interval.
  if not series.present:
    return
  var asRate = CpuProfile(intervalMillis: series.intervalMillis, samples: @[])
  var rates: seq[uint64] = @[]
  for kib in series.samplesKiB:
    rates.add(uint64(kib) * 1000'u64 div uint64(series.intervalMillis))
  # `resample` works on u16; scale into range and back, so a series of any
  # magnitude keeps its shape (the largest rate maps to 65535 at most).
  var peak = 1'u64
  for r in rates: peak = max(peak, r)
  let scale = (peak + 65534'u64) div 65535'u64
  for r in rates:
    asRate.samples.add(uint16(r div scale))
  let shape = resample(asRate, durationMillis)
  for k in 0 ..< ShapePoints:
    result[k] = uint32(min(uint64(high(uint32)), uint64(shape[k]) * scale))

proc foldIo*(estimate: var CpuShapeEstimate; totals: FinishTotals;
             io: IoTotals; series: IoProfile) =
  ## Fold one finish's I/O in: its rate from the totals (every finish that
  ## has them), its wait share where measured, and its shape where a series
  ## came. Incremental and bounded, like the CPU figures: rings of the last
  ## ``ShapeHistory``, the conservative quantile read on demand.
  if not totals.known or totals.durationMillis == 0'u64:
    return
  if io.known:
    let bytes = io.readBytes + io.writeBytes
    estimate.ioRates.pushRing(
      (if bytes > high(uint64) div 1000'u64: high(uint64)
        else: bytes * 1000'u64 div totals.durationMillis))
  if series.waitKnown:
    let active = series.waitMicros + totals.totalCpuMicros
    if active > 0'u64:
      estimate.ioWaitPermille.pushRing(series.waitMicros * 1000'u64 div active)
  if series.present:
    estimate.ioShapes.pushRing(resampleIo(series, totals.durationMillis))

proc ioLearned*(estimate: CpuShapeEstimate): bool =
  ## Whether any finish taught this key anything about its I/O.
  estimate.ioRates.len > 0 or estimate.ioWaitPermille.len > 0

proc conservativeIoRateBytes*(estimate: CpuShapeEstimate): uint64 =
  ## Conservative I/O rate, bytes per second; 0 when none was seen.
  if estimate.ioRates.len == 0: 0'u64 else: conservative(estimate.ioRates)

proc ioWaitMeasured*(estimate: CpuShapeEstimate): bool =
  ## Whether any folded finish measured the block-I/O wait.
  estimate.ioWaitPermille.len > 0

proc conservativeIoWaitPermille*(estimate: CpuShapeEstimate): uint32 =
  ## Conservative I/O-wait share of the active time, in thousandths; 0 when
  ## never measured.
  if estimate.ioWaitPermille.len == 0: 0'u32
  else: uint32(conservative(estimate.ioWaitPermille))

proc learnedIoClass*(estimate: CpuShapeEstimate;
                     heavyRateBytes: uint64): IoClass =
  ## The learned I/O class: io-heavy when the conservative rate is above
  ## ``heavyRateBytes`` (`admission.io-heavy-rate`) or the conservative
  ## wait share above one half; normal otherwise, and normal when nothing
  ## was learned. Never exclusive-io: exclusivity is a declaration.
  if estimate.ioRates.len > 0 and
      estimate.conservativeIoRateBytes() > heavyRateBytes:
    return ioHeavy
  if estimate.ioWaitPermille.len > 0 and
      estimate.conservativeIoWaitPermille() > 500'u32:
    return ioHeavy
  ioNormal

proc hasIoShape*(estimate: CpuShapeEstimate): bool =
  estimate.ioShapes.len > 0

proc ioShape*(estimate: CpuShapeEstimate): IoShape =
  ## Per point, the conservative quantile over the folded I/O shapes.
  for k in 0 ..< ShapePoints:
    var column: seq[uint64] = @[]
    for s in estimate.ioShapes:
      column.add(uint64(s[k]))
    if column.len > 0:
      result[k] = uint32(conservative(column))

proc hasShape*(estimate: CpuShapeEstimate): bool =
  estimate.shapes.len > 0

proc shape*(estimate: CpuShapeEstimate): CpuShape =
  ## Per point, the conservative quantile over the folded shapes. All
  ## zero when none has been folded (check ``hasShape``).
  for k in 0 ..< ShapePoints:
    var column: seq[uint64] = @[]
    for s in estimate.shapes:
      column.add(uint64(s[k]))
    if column.len > 0:
      result[k] = uint32(conservative(column))

proc accountedShares*(estimate: CpuShapeEstimate): seq[uint64] =
  ## ``accountedPermille`` of the last ``ShapeHistory`` finishes that
  ## brought a profile, oldest first.
  estimate.accounted

proc conservativeCpuMillis*(estimate: CpuShapeEstimate): uint64 =
  ## Conservative CPU time per run, from totals. 0 when none were seen.
  if estimate.cpuMillis.len == 0: 0'u64 else: conservative(estimate.cpuMillis)

proc widths*(estimate: CpuShapeEstimate): seq[uint32] =
  for width in estimate.durations.keys:
    result.add(width)
  result.sort()

proc expectedDurationMillis*(estimate: CpuShapeEstimate;
                             grantedMilli: uint32): uint64 =
  ## Conservative uncontended duration at this granted width; 0 when no
  ## uncontended run at that width has been seen.
  let ring = estimate.durations.getOrDefault(grantedMilli)
  if ring.len == 0: 0'u64 else: conservative(ring)

proc knownToEndWithin*(estimate: CpuShapeEstimate; grantedMilli: uint32;
                       millis: uint64; minRuns: int): bool =
  ## Whether a run granted `grantedMilli` is known to end within `millis`:
  ## at least `minRuns` successful runs that did are remembered at that width
  ## or a narrower one, each AFTER THE LAST LONG ONE OF ITS WIDTH, and NONE OF THE COMMAND'S LAST `ShapeHistory` RUNS
  ## took longer, at any width and whether it succeeded or not. A shorter
  ## run at a wider width is no evidence: the same command may take longer
  ## at this one. Nor is a run that failed quickly: it may push a long one
  ## out of the last runs, so the successes must be newer than it. A single
  ## long run is forgotten after as many later ones,
  ## whatever their width or end: kept per width, or among the failed ones
  ## alone, it would shut the command out for good.
  for run in estimate.recentMillis:
    if run > millis:
      return false
  var seen = 0
  for width, runs in estimate.runMillis:
    if width <= grantedMilli:
      # The ring holds the oldest first.
      for i in countdown(runs.high, 0):
        if runs[i] > millis:
          break
        inc seen
  seen >= minRuns
