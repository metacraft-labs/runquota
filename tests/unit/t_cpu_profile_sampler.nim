## CPU profiles: the launcher-side sampler, the `LeaseFinished` totals block
## that carries a profile, and the daemon's fold of profiles into a
## command's learned CPU shape.
##
## WHAT IS GUARDED, AND HOW IT WOULD FAIL.
##
## * A profile is bounded at 256 samples whatever the run's length: when a
##   run outgrows them, adjacent samples merge and the interval doubles, and
##   the launcher reads the tree once per (current) interval. The two-hour
##   case drives the sampler with SIMULATED TIME: the sampler takes its
##   clock as an argument (it reads none itself), so 7200 s of polling at
##   the launcher's 10 ms cadence runs in milliseconds, and a real two-hour
##   process would test nothing more -- the bound is arithmetic over the
##   timestamps it is given. Falsifying mutation: drop the `coarsen` call
##   in `observe` and the run stores 7200 samples at a 1 s interval and
##   fails; make `nextDueMillis` ignore the interval and the reading count
##   grows to 7200 and fails.
## * Merging keeps a steady load's rate exact, a descendant leaving the
##   tree never produces a negative interval, and the tail of a run lands
##   in the profile.
## * The totals block decodes from a current client, an older client's
##   finish (no block) still decodes with the totals NOT known (so the
##   store writes NULL, not zero), and an oversized profile is refused.
## * The fold keeps totals from every finish, and duration and shape only
##   from uncontended ones; a run's own CPU is not counted as contention.
##
## NO MOCKS: the real sampler, codec and fold, which are pure.

import std/[unittest]

import runquota_core
import runquota_core/cpu_profile
import runquota_protocol
import runquota_daemon/cpu_shape

proc driveSteady(sampler: var CpuProfileSampler; milliCpu: uint64;
                 untilMillis: int64; pollMillis = 10'i64): int =
  ## Polls like the launcher does (every `pollMillis`), reading the tree
  ## only when the sampler says a reading is due, under a constant load of
  ## `milliCpu`. Returns how many readings were taken.
  var now = 0'i64
  while now < untilMillis:
    now += pollMillis
    if sampler.due(now):
      sampler.observe(now, uint64(now) * milliCpu)
      inc result

suite "CPU profile sampler":
  test "a two-hour run holds at most 256 samples, the interval doubled accordingly":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    const twoHours = 2'i64 * 3600'i64 * 1000'i64
    let readings = sampler.driveSteady(3000, twoHours)
    sampler.finish(twoHours, uint64(twoHours) * 3000'u64)
    let profile = sampler.profile()
    check profile.samples.len <= MaxCpuProfileSamples
    # 256 s at 1 s, then doubling at 512, 1024, 2048 and 4096 s: 32 s.
    check profile.intervalMillis == 32_000'u32
    # The profile still spans the run: 128 samples to 4096 s, then one per
    # 32 s to 7200 s.
    check profile.samples.len == 128 + (7200 - 4096) div 32
    # The launcher's readings thin out with the interval: far fewer than
    # one a second (7200), bounded by 256 + 128 per doubling.
    check readings < 256 + 128 * 5 + 1
    for value in profile.samples:
      check value == 3000'u16

  test "late readings do not move the sample boundaries off the grid":
    # THE LAUNCHER READS LATE, ALWAYS: it polls every 10 ms or so, so the
    # reading that closes a sample comes a few milliseconds after the
    # boundary it was due at. Polling every 9 ms here makes every reading
    # 8 ms late. A sampler that set the next boundary from the late reading
    # drifted 8 ms per sample, so by the tenth second its sample 10 began
    # after a step in the load that really happened inside second 10 --
    # and reported that second without it. Falsifying mutation:
    # `nextDueMillis` = the last reading's time + the interval; sample 10
    # then reads as the second phase alone (2000) and the boundary check
    # fails.
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    proc cumulative(now: int64): uint64 =
      # 8 CPUs until 10.030 s, then 2.
      if now <= 10_030: uint64(now) * 8000'u64
      else: 10_030'u64 * 8000'u64 + uint64(now - 10_030) * 2000'u64
    var now = 0'i64
    while now < 14_000:
      now += 9
      if sampler.due(now):
        sampler.observe(now, cumulative(now))
        # Every boundary stays on the launch-relative grid.
        check sampler.nextDueMillis() mod 1000 == 0
        check sampler.nextDueMillis() > now
    sampler.finish(now, cumulative(now))
    let samples = sampler.profile().samples
    checkpoint $samples
    check samples.len >= 14
    for i in 1 .. 9:
      check samples[i] >= 7900'u16 and samples[i] <= 8100'u16
    # Second 10 holds the first phase's last 22-30 ms at 8 CPUs.
    check samples[10] >= 2080'u16 and samples[10] <= 2300'u16
    for i in 11 .. 13:
      check samples[i] >= 1950'u16 and samples[i] <= 2050'u16

  test "a steady load reads back as its rate across a merge":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    discard sampler.driveSteady(2500, 300_000)
    sampler.finish(300_000, 300_000'u64 * 2500'u64)
    let profile = sampler.profile()
    check profile.intervalMillis == 2000'u32
    for value in profile.samples:
      check value == 2500'u16

  test "a descendant leaving the tree never makes an interval negative":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    sampler.observe(1000, 4_000_000)
    # The reading falls (a process re-parented away took its time with
    # it); the interval reads as idle, not as a wrapped huge value.
    sampler.observe(2000, 1_000_000)
    sampler.observe(3000, 5_000_000)
    let profile = sampler.profile()
    check profile.samples == @[4000'u16, 0'u16, 1000'u16]

  test "the run's tail and the final total land in the profile":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    sampler.observe(1000, 1_000_000)
    sampler.observe(2000, 2_000_000)
    # 1.8 s in, the root is reaped with a total of 2.8 CPU-s: a tail of
    # 0.8 s at 1 CPU is its own sample.
    sampler.finish(2800, 2_800_000)
    check sampler.profile().samples == @[1000'u16, 1000'u16, 1000'u16]
    # A tail under half an interval folds into the previous sample.
    var short = initCpuProfileSampler()
    short.start(0)
    short.observe(1000, 1_000_000)
    short.finish(1200, 1_600_000)
    check short.profile().samples == @[1333'u16]

  test "a run shorter than one interval is one sample, from the totals":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    sampler.finish(400, 800_000)
    let profile = sampler.profile()
    check profile.intervalMillis == 1000'u32
    check profile.samples == @[2000'u16]

  test "the memory profile keeps the peak per interval and merges by maximum":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    sampler.observe(500, 0, 300'u64 shl 20)
    sampler.observe(1000, 0, 100'u64 shl 20)
    sampler.observe(2000, 0, 200'u64 shl 20)
    check sampler.memoryProfileMiB() == @[300'u16, 200'u16]

suite "I/O series":
  # The profile gains a parallel I/O series at the same cadence, from the same
  # per-process reads. Mutations: not closing the I/O with the sample
  # (`closeSample`) leaves the series empty; summing instead of merging on
  # `coarsen` doubles a steady rate; an unclamped reading wraps.
  const KiB = 1024'u64

  test "bytes per interval, on the CPU profile's intervals":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    sampler.observe(1000, 0, io = ioReading(512 * KiB))
    sampler.observe(2000, 0, io = ioReading(512 * KiB))
    sampler.observe(3000, 0, io = ioReading(2560 * KiB))
    sampler.finish(4000, 0, finalIo = ioReading(3072 * KiB))
    let io = sampler.ioProfile()
    check io.intervalMillis == sampler.profile().intervalMillis
    check io.samplesKiB == @[512'u32, 0'u32, 2048'u32, 512'u32]

  test "a steady rate stays a rate per interval across a merge":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    var now = 0'i64
    while now < 300_000:
      now += 10
      if sampler.due(now):
        # 1 MiB per second, cumulative.
        sampler.observe(now, 0, io = ioReading(uint64(now) * KiB))
    sampler.finish(300_000, 0, finalIo = ioReading(300_000'u64 * KiB))
    let io = sampler.ioProfile()
    check io.intervalMillis == 2000'u32
    # Two seconds per sample at 1 MiB/s: 2 MiB per interval, within the
    # launcher's polling slack.
    for value in io.samplesKiB:
      check value >= 2000'u32 and value <= 2060'u32

  test "a reading that falls never makes an interval negative":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    sampler.observe(1000, 0, io = ioReading(4096 * KiB))
    sampler.observe(2000, 0, io = ioReading(1024 * KiB))
    sampler.observe(3000, 0, io = ioReading(5120 * KiB))
    check sampler.ioProfile().samplesKiB == @[4096'u32, 0'u32, 1024'u32]

  test "no I/O reading, no series; the wait is known only where measured":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    sampler.observe(1000, 1_000_000)
    sampler.finish(2000, 2_000_000)
    check not sampler.ioProfile().present
    check not sampler.ioProfile().waitKnown
    var waited = initCpuProfileSampler()
    waited.start(0)
    waited.observe(1000, 0, io = ioReading(0, waitMicros = 250_000))
    waited.observe(2000, 0, io = ioReading(0, waitMicros = 900_000))
    waited.finish(2500, 0)
    let io = waited.ioProfile()
    check io.waitKnown
    check io.waitMicros == 900_000'u64

  test "a short tail's I/O folds into the last sample":
    # A tail under half an interval joins the sample before it, its bytes
    # included. Mutation: folding only the CPU loses the tail's bytes.
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    sampler.observe(1000, 1_000_000, io = ioReading(1024 * KiB))
    sampler.finish(1200, 1_200_000, finalIo = ioReading(1536 * KiB))
    check sampler.ioProfile().samplesKiB == @[1536'u32]

  test "the final I/O total closes the tail":
    var sampler = initCpuProfileSampler()
    sampler.start(0)
    sampler.observe(1000, 0, io = ioReading(1024 * KiB))
    # No reading after the first second: the rusage total at the reap says
    # what the last 0.9 s wrote.
    sampler.finish(1900, 0, finalIo = ioReading(3072 * KiB))
    check sampler.ioProfile().samplesKiB == @[1024'u32, 2048'u32]

suite "finish totals on the wire":
  proc sampleFinish(): LeaseFinishedMessage =
    LeaseFinishedMessage(sessionId: sessionId(3), leaseId: leaseId(9),
      finish: succeeded(), peakMemoryBytes: 1024, processCount: 4,
      diagnostic: okDiagnostic(),
      totals: FinishTotals(known: true, cpuUserMicros: 3_100_000,
        cpuSysMicros: 200_000, maxRssBytes: 8 shl 20, majorPageFaults: 2,
        durationMillis: 1500),
      cpuProfile: CpuProfile(intervalMillis: 1000, samples: @[2000'u16, 1300]))

  test "totals and a profile round-trip":
    var decoded: LeaseFinishedMessage
    check decodeLeaseFinished(encodeLeaseFinished(sampleFinish()), decoded) ==
      lfdOk
    check decoded.totals == sampleFinish().totals
    check decoded.cpuProfile == sampleFinish().cpuProfile

  test "the I/O series and wait round-trip (IoMinor)":
    var msg = sampleFinish()
    msg.sizing.ioProfile = IoProfile(intervalMillis: 1000,
      samplesKiB: @[4096'u32, 0, high(uint32)], waitKnown: true,
      waitMicros: 750_000)
    var decoded: LeaseFinishedMessage
    check decodeLeaseFinished(encodeLeaseFinished(msg), decoded) == lfdOk
    check decoded.sizing.ioProfile == msg.sizing.ioProfile
    # A wait with no series (a tree whose bytes nobody sampled).
    var waitOnly = sampleFinish()
    waitOnly.sizing.ioProfile = IoProfile(waitKnown: true, waitMicros: 5)
    check decodeLeaseFinished(encodeLeaseFinished(waitOnly), decoded) == lfdOk
    check not decoded.sizing.ioProfile.present
    check decoded.sizing.ioProfile.waitKnown
    check decoded.sizing.ioProfile.waitMicros == 5'u64
    # Nothing to say writes nothing: the finish is the bytes minor 14 sent.
    var none = sampleFinish()
    none.sizing.ioProfile = noIoProfile()
    check encodeLeaseFinished(none) == encodeLeaseFinished(sampleFinish())

  test "an I/O series over the bound, or a count without an interval, is refused":
    var msg = sampleFinish()
    msg.cpuProfile = noCpuProfile()
    msg.sizing.ioProfile = IoProfile(intervalMillis: 1000, samplesKiB: @[7'u32])
    var payload = encodeLeaseFinished(msg)
    # The section is: interval u32, count u16, one u32 sample, flags u8,
    # wait u64. Rewrite the count to 257.
    let countAt = payload.len - 8 - 1 - 4 - 2
    payload[countAt] = char(1)
    payload[countAt + 1] = char(1)
    var decoded: LeaseFinishedMessage
    check decodeLeaseFinished(payload, decoded) == lfdMalformedPayload
    var noInterval = encodeLeaseFinished(msg)
    for i in 0 ..< 4:
      noInterval[countAt - 4 + i] = char(0)
    check decodeLeaseFinished(noInterval, decoded) == lfdMalformedPayload

  test "an older client's finish decodes with the totals not known":
    var old = sampleFinish()
    old.totals = FinishTotals(known: false)
    old.cpuProfile = noCpuProfile()
    let payload = encodeLeaseFinished(old)
    var decoded: LeaseFinishedMessage
    check decodeLeaseFinished(payload, decoded) == lfdOk
    check not decoded.totals.known
    check not decoded.cpuProfile.present
    # And that payload is exactly the pre-block layout: no trailing bytes.
    var withTotals = old
    withTotals.totals = sampleFinish().totals
    check encodeLeaseFinished(withTotals).len == payload.len + 4 + 5 * 8

  test "a profile over the bound, a zero interval and unknown bits are refused":
    var big = sampleFinish()
    var payload = encodeLeaseFinished(big)
    # Rewrite the sample count (the u16 before the two samples) to 257.
    payload[payload.len - 6] = char(1)
    payload[payload.len - 5] = char(1)
    var decoded: LeaseFinishedMessage
    check decodeLeaseFinished(payload, decoded) == lfdMalformedPayload
    var zero = sampleFinish()
    zero.cpuProfile.intervalMillis = 0
    zero.totals = FinishTotals(known: false)
    # A zero interval means "no profile", so nothing is written at all.
    check encodeLeaseFinished(zero).len ==
      encodeLeaseFinished(LeaseFinishedMessage(sessionId: sessionId(3),
        leaseId: leaseId(9), finish: succeeded(), peakMemoryBytes: 1024,
        processCount: 4, diagnostic: okDiagnostic())).len
    var bits = encodeLeaseFinished(sampleFinish())
    let blockStart = encodeLeaseFinished(zero).len
    # Bit 3 is not a presence bit any version knows (bit 2 asks for the
    # expected duration).
    bits[blockStart] = char(8 or 3)
    check decodeLeaseFinished(bits, decoded) == lfdMalformedPayload

suite "learned CPU shape":
  proc steppedProfile(): CpuProfile =
    ## 8 CPUs for 10 s, then 2 CPUs for 20 s.
    result = CpuProfile(intervalMillis: 1000, samples: @[])
    for i in 0 ..< 10: result.samples.add(8000'u16)
    for i in 0 ..< 20: result.samples.add(2000'u16)

  proc steppedTotals(): FinishTotals =
    FinishTotals(known: true, cpuUserMicros: 120_000_000,
      durationMillis: 30_000)

  test "a profile resamples onto twenty points of the run":
    let shape = resample(steppedProfile(), 30_000)
    # Each point covers 1.5 s: points 0-5 lie in the first phase, point 6
    # straddles 9-10.5 s (1 s at 8, 0.5 s at 2), the rest in the second.
    for k in 0 .. 5: check shape[k] == 8000'u32
    check shape[6] == 6000'u32
    for k in 7 ..< ShapePoints: check shape[k] == 2000'u32

  test "the run's own CPU is not contention":
    # A 30 s run averaging 4 CPUs on a 32-CPU host is 12.5% of it. The
    # host was 30% busy: everything else drew 17.5%.
    check contention(30.0, 10, 120_000_000, 30_000, 32, 25.0) == cvUncontended
    check contention(45.0, 10, 120_000_000, 30_000, 32, 25.0) == cvContended
    check contention(30.0, 0, 120_000_000, 30_000, 32, 25.0) == cvUnknown

  test "totals from every finish; duration and shape only when uncontended":
    var estimate: CpuShapeEstimate
    estimate.fold(steppedTotals(), steppedProfile(), 8000, cvContended)
    estimate.fold(steppedTotals(), noCpuProfile(), 8000, cvUncontended)
    estimate.fold(steppedTotals(), steppedProfile(), 8000, cvUnknown)
    check estimate.totalsSeen == 3
    check estimate.conservativeCpuMillis() == 120_000'u64
    check estimate.contendedSkipped == 1
    check estimate.unjudgedSkipped == 1
    # The uncontended totals-only finish gives a duration but no shape.
    check estimate.expectedDurationMillis(8000) == 30_000'u64
    check not estimate.hasShape
    estimate.fold(steppedTotals(), steppedProfile(), 8000, cvUncontended)
    check estimate.hasShape
    check estimate.profilesFolded == 1
    check estimate.shape()[0] == 8000'u32
    check estimate.shape()[19] == 2000'u32

  test "the shape and the duration are conservative quantiles":
    var estimate: CpuShapeEstimate
    for i in 0 ..< 9:
      var totals = steppedTotals()
      totals.durationMillis = 30_000
      estimate.fold(totals, steppedProfile(), 8000, cvUncontended)
    var slow = steppedTotals()
    slow.durationMillis = 40_000
    var wide = steppedProfile()
    for i in 0 ..< wide.samples.len: wide.samples[i] = 9000
    estimate.fold(slow, wide, 8000, cvUncontended)
    # Ten values, nearest-rank p90 is the 9th smallest: the common one.
    check estimate.expectedDurationMillis(8000) == 30_000'u64
    check estimate.shape()[0] == 8000'u32
    estimate.fold(slow, wide, 8000, cvUncontended)
    # Eleven values, p90 is the 10th smallest: now the slow/wide one.
    check estimate.expectedDurationMillis(8000) == 40_000'u64
    check estimate.shape()[19] == 9000'u32
    check estimate.expectedDurationMillis(2000) == 0'u64

  test "a partial profile teaches no shape":
    # The totals hold 120 s of CPU; the profile saw the tree without a
    # process that left it, 2 of the 8 CPUs of the first phase. Learning it
    # would predict 2 CPUs where the command uses 8. Mutation: folding every
    # present profile.
    var partial = steppedProfile()
    for value in partial.samples.mitems: value = 2000'u16
    var estimate: CpuShapeEstimate
    estimate.fold(steppedTotals(), partial, 8000, cvUncontended)
    check not estimate.hasShape
    check estimate.profilesFolded == 0
    check estimate.partialProfilesSkipped == 1
    # The run's duration does not depend on the profile, so it counts.
    check estimate.expectedDurationMillis(8000) == 30_000'u64

  test "a partial profile is not hidden by its last sample":
    # A 1.1 s run recorded at a 1 s interval: a second sample of 0.1 s.
    # 4.4 s of CPU, of which the profile saw 3.1 s (70%). Counting the
    # last sample as a full second would read 5.8 s and hide it. Mutation:
    # comparing `profileCpuMicros` with the totals.
    let profile = CpuProfile(intervalMillis: 1000,
      samples: @[2800'u16, 3000'u16])
    let totals = FinishTotals(known: true, cpuUserMicros: 4_400_000,
      durationMillis: 1_100)
    check profileCpuMicros(profile) > totals.totalCpuMicros
    var estimate: CpuShapeEstimate
    estimate.fold(totals, profile, 8000, cvUncontended)
    check not estimate.hasShape
    check estimate.partialProfilesSkipped == 1

  test "a whole profile still teaches":
    # THE CONTROL: a whole profile, one short of its totals by less than a
    # twentieth, and a short run off by under 100 ms all teach. Mutation:
    # dropping every profile, or the 100 ms allowance.
    var estimate: CpuShapeEstimate
    estimate.fold(steppedTotals(), steppedProfile(), 8000, cvUncontended)
    check estimate.profilesFolded == 1
    var slightly = steppedTotals()
    slightly.cpuUserMicros = 125_000_000 # 96% accounted for
    estimate.fold(slightly, steppedProfile(), 8000, cvUncontended)
    check estimate.profilesFolded == 2
    let short = CpuProfile(intervalMillis: 1000, samples: @[1000'u16])
    estimate.fold(FinishTotals(known: true, cpuUserMicros: 280_000,
      durationMillis: 200), short, 8000, cvUncontended)
    check estimate.profilesFolded == 3
    check estimate.partialProfilesSkipped == 0

  test "a profile that misses a tenth of the CPU teaches no shape":
    # Mutation: an accepted share of 90%.
    var totals = steppedTotals()
    totals.cpuUserMicros = 130_000_000 # 92% accounted for
    var estimate: CpuShapeEstimate
    estimate.fold(totals, steppedProfile(), 8000, cvUncontended)
    check not estimate.hasShape
    check estimate.partialProfilesSkipped == 1

  test "an accepted shape is scaled up to the totals, never down":
    # 120 s of CPU in the profile, 125 s in the totals: every point rises
    # by 125/120, so the learned curve holds the CPU the run used.
    # Mutations: folding the shape unscaled; scaling down as well.
    let whole = resample(steppedProfile(), 30_000)
    var totals = steppedTotals()
    totals.cpuUserMicros = 125_000_000
    totals.cpuSysMicros = 0
    var estimate: CpuShapeEstimate
    estimate.fold(totals, steppedProfile(), 8000, cvUncontended)
    check estimate.hasShape
    let learned = estimate.shape()
    for k in 0 ..< ShapePoints:
      check learned[k] == uint32(float64(whole[k]) * 125.0 / 120.0 + 0.5)
    check learned.accountedPermille(totals) == 1000'u64
    # A profile that holds more than the totals stays as it is.
    totals.cpuUserMicros = 100_000_000
    var over: CpuShapeEstimate
    over.fold(totals, steppedProfile(), 8000, cvUncontended)
    check over.shape() == whole
    # Nothing seen, nothing to scale: no division by zero.
    let unseen = FinishTotals(known: true, cpuUserMicros: 50_000,
      durationMillis: 200)
    var empty: CpuShape
    check empty.scaledToTotals(unseen) == empty

  test "every finish with a profile leaves the share it accounted for":
    # Also the finishes nothing is learned from. Mutation: recording the
    # share only of a shape that is learned.
    var estimate: CpuShapeEstimate
    var totals = steppedTotals()
    totals.cpuUserMicros = 240_000_000
    totals.cpuSysMicros = 0
    estimate.fold(totals, steppedProfile(), 8000, cvUncontended) # partial
    totals.cpuUserMicros = 120_000_000
    estimate.fold(totals, steppedProfile(), 8000, cvContended)
    estimate.fold(totals, steppedProfile(), 8000, cvUncontended,
      representative = false)
    estimate.fold(totals, noCpuProfile(), 8000, cvUncontended) # no profile
    check estimate.accountedShares() == @[500'u64, 1000'u64, 1000'u64]
    for i in 1 .. 2 * ShapeHistory:
      estimate.fold(totals, steppedProfile(), 8000, cvUncontended)
    check estimate.accountedShares().len == ShapeHistory

suite "learned I/O class":
  # The learned I/O class, per command stats key: the conservative I/O
  # rate over the run and the I/O-wait share; above `io-heavy-rate`, or a wait share above one half, the
  # command is learned io-heavy. Mutations: folding the rate from the
  # series only (not every finish's totals) leaves a command with no series
  # unclassed; comparing the mean instead of the conservative quantile
  # misses a command that is heavy two runs in ten; taking the wait share
  # over the run's duration instead of its active time classes a wide
  # CPU-bound tree as waiting.
  const MiB = 1024'u64 * 1024'u64
  const Rate = 64'u64 * MiB

  proc totals(cpuMillis, durationMillis: uint64): FinishTotals =
    FinishTotals(known: true, cpuUserMicros: cpuMillis * 1000'u64,
      durationMillis: durationMillis)

  proc io(bytes: uint64): IoTotals =
    IoTotals(known: true, readBytes: bytes div 2, writeBytes: bytes - bytes div 2)

  test "no I/O seen: no class learned":
    var e: CpuShapeEstimate
    check e.learnedIoClass(Rate) == ioNormal
    check not e.ioLearned
    e.foldIo(totals(1000, 1000), IoTotals(known: false), noIoProfile())
    check not e.ioLearned

  test "a rate above io-heavy-rate is learned io-heavy, below it normal":
    var heavy, light: CpuShapeEstimate
    # 1 GiB in 10 s: ~102 MiB/s.
    heavy.foldIo(totals(2000, 10_000), io(1024 * MiB), noIoProfile())
    check heavy.ioLearned
    check heavy.conservativeIoRateBytes() >= 100'u64 * MiB
    check heavy.learnedIoClass(Rate) == ioHeavy
    # 100 MiB in 10 s: 10 MiB/s.
    light.foldIo(totals(2000, 10_000), io(100 * MiB), noIoProfile())
    check light.learnedIoClass(Rate) == ioNormal
    # The threshold is the host's: a slower disk's 8 MiB/s makes it heavy.
    check light.learnedIoClass(8'u64 * MiB) == ioHeavy

  test "the rate is a conservative quantile, not a mean":
    var e: CpuShapeEstimate
    # Eight light runs (1 MiB/s) and two heavy ones (~205 MiB/s): the mean,
    # ~42 MiB/s, is under the threshold; the nearest-rank 90th percentile
    # (the 9th of 10) is a heavy run.
    for i in 0 ..< 8:
      e.foldIo(totals(1000, 10_000), io(10 * MiB), noIoProfile())
    for i in 0 ..< 2:
      e.foldIo(totals(1000, 10_000), io(2048 * MiB), noIoProfile())
    check e.learnedIoClass(Rate) == ioHeavy

  test "a wait share above one half of the active time is io-heavy":
    var waiting, wide: CpuShapeEstimate
    # 1 s of CPU, 3 s waiting on the disk, little data: io-heavy by wait.
    waiting.foldIo(totals(1000, 5000), io(1 * MiB),
      IoProfile(waitKnown: true, waitMicros: 3_000_000))
    check waiting.conservativeIoWaitPermille() == 750'u32
    check waiting.learnedIoClass(Rate) == ioHeavy
    # A wide CPU-bound tree: 40 s of CPU in 5 s, 2 s of wait in total.
    wide.foldIo(totals(40_000, 5000), io(1 * MiB),
      IoProfile(waitKnown: true, waitMicros: 2_000_000))
    check wide.learnedIoClass(Rate) == ioNormal

  test "the series folds into an I/O shape over the run":
    var e: CpuShapeEstimate
    # 4 s at 1 MiB per second, then nothing for 4 s.
    let series = IoProfile(intervalMillis: 1000,
      samplesKiB: @[1024'u32, 1024, 1024, 1024, 0, 0, 0, 0])
    e.foldIo(totals(1000, 8000), io(4 * MiB), series)
    check e.hasIoShape
    let shape = e.ioShape()
    check shape[0] == 1024'u32 # KiB/s in the first twentieth
    check shape[ShapePoints - 1] == 0'u32
