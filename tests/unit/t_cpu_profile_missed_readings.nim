## Missed readings of a stored CPU profile: how many of the run's intervals
## got no sample of their own, derived from the duration, the interval and
## the sample count the store already holds (`missedReadings`), and how the
## sizing export gives it.
##
## WHAT IS GUARDED, AND HOW IT WOULD FAIL.
##
## * On time, nothing is missed, whatever the tail: a tail under half an
##   interval is folded into the last sample and one of half or more stands
##   alone, and the rounding matches. Falsifying mutation: round the
##   intervals up instead of to the nearest and the 10.3 s run reads 1.
## * A gap in the readings is counted: three skipped readings read three,
##   with a tail of half an interval or more too. Falsifying mutation:
##   round the intervals down and that run reads 2.
## * The edges: a run shorter than one interval misses nothing; a run with
##   no profile, or a record with no duration, has NO figure (-1 here, the
##   key absent or null in the export), never 0. Falsifying mutation:
##   return 0 when it cannot be derived and the "no figure" checks fail.
## * After the interval doubles, the count is in units of the FINAL
##   interval: a reading missed before k doublings counts as about 1/2^k.
##   Readings missed after the last doubling count one each. Shown over
##   three doublings. Missed readings also DELAY the doublings (the 256th
##   sample comes later), so the final interval itself depends on them: the
##   case with both gaps ends one doubling short, at 4 s.
## * The CPU sum: a late reading's sample holds the mean over its whole gap
##   but stands for one interval, so the samples times the PROFILE'S OWN
##   interval fall short of the run's CPU by about the missed intervals'
##   share, and no sample overstates the rate. The CPU total stays the
##   execution's totals; the profile plus its missed intervals accounts for
##   the run's CPU within one interval.
## * The export: `missed_readings` inside `cpu_profile`; null when the
##   record's duration is not the launcher's (no CPU totals); no key at all
##   without a profile. Falsifying mutation: drop the totals condition and
##   the null check fails.
##
## NO MOCKS: the real sampler and the real export, which are pure. The
## sampler is driven with SIMULATED TIME, as in `t_cpu_profile_sampler`.

import std/[options, strutils, unittest]

import runquota_core/cpu_profile
import runquota_observation_store/redaction
import runquota_observation_store/sizing

const Load = 2000'u64
  ## A steady two-CPU load, in milli-CPUs.

proc drive(sampler: var CpuProfileSampler; untilMillis: int64;
           blackouts: seq[(int64, int64)]) =
  ## Polls like the launcher does (every 10 ms) and reads the tree when a
  ## reading is due, except inside a blackout [a, b): a starved or busy
  ## launcher, which look the same.
  var now = 0'i64
  while now < untilMillis:
    now += 10
    var dark = false
    for (a, b) in blackouts:
      if now >= a and now < b:
        dark = true
    if not dark and sampler.due(now):
      sampler.observe(now, uint64(now) * Load)

proc profileOf(durationMillis: int64;
               blackouts: seq[(int64, int64)] = @[]): CpuProfile =
  var sampler = initCpuProfileSampler()
  sampler.start(0)
  sampler.drive(durationMillis, blackouts)
  sampler.finish(durationMillis, uint64(durationMillis) * Load)
  sampler.profile()

proc missed(profile: CpuProfile; durationMillis: int64): int64 =
  missedReadings(durationMillis, int64(profile.intervalMillis),
    profile.samples.len)

proc describe(profile: CpuProfile): string =
  ## What decides a doubling case, printed on failure.
  "interval " & $profile.intervalMillis & " ms, " & $profile.samples.len &
    " samples"

suite "missed readings of a stored CPU profile":

  test "on time, none is missed, whatever the tail":
    for d in [10_000'i64, 10_300, 10_490, 10_500, 10_600, 10_990]:
      let profile = profileOf(d)
      checkpoint "duration " & $d & ", samples " & $profile.samples.len
      check profile.present
      check profile.missed(d) == 0

  test "three skipped readings read three, with or without a long tail":
    # Readings due at 3, 4 and 5 s are not taken; the one at 6 s is on time
    # and closes one sample over 2-6 s.
    for d in [10_000'i64, 10_600]:
      let profile = profileOf(d, @[(2_500'i64, 6_000'i64)])
      checkpoint "duration " & $d & ", samples " & $profile.samples
      check profile.missed(d) == 3
    # A gap that ends between two grid points is off by at most one.
    let ragged = profileOf(10_000, @[(2_500'i64, 5_500'i64)])
    check ragged.missed(10_000) in 2'i64 .. 4'i64

  test "a run shorter than one interval misses nothing":
    for d in [1'i64, 400, 499, 500, 999]:
      let profile = profileOf(d)
      checkpoint "duration " & $d & ", samples " & $profile.samples
      check profile.present
      check profile.missed(d) == 0

  test "no profile, or no duration, gives no figure, never 0":
    check missedReadings(10_000, 0, 0) == -1 # profiles off
    check missedReadings(10_000, 1_000, 0) == -1 # an empty profile
    check missedReadings(0, 1_000, 10) == -1 # no duration
    check missedReadings(-5, 1_000, 10) == -1
    # A run that ended at its launch takes no profile at all.
    check not profileOf(0).present

  test "after one doubling, the count is in units of the final interval":
    let d = 300_000'i64
    let onTime = profileOf(d)
    check onTime.intervalMillis == 2_000'u32
    check onTime.missed(d) == 0
    # Ten 1 s readings skipped before the doubling count as about five.
    let early = profileOf(d, @[(100_500'i64, 111_000'i64)])
    check early.intervalMillis == 2_000'u32
    check early.missed(d) in 4'i64 .. 6'i64
    # Five 2 s readings skipped after it count five.
    let late = profileOf(d, @[(280_500'i64, 292_000'i64)])
    check late.missed(d) in 4'i64 .. 6'i64

  test "over three doublings: early misses count 1/8 each, late ones 1 each":
    let d = 1_100_000'i64
    check profileOf(d).intervalMillis == 8_000'u32
    check profileOf(d).missed(d) == 0
    # 64 readings at 1 s, before any doubling: about 64 / 8 = 8. They delay
    # the doublings (the third comes at 1088 s, not 1024 s), still in time.
    let early = profileOf(d, @[(100_500'i64, 165_000'i64)])
    checkpoint "early: " & early.describe
    check early.intervalMillis == 8_000'u32
    check early.missed(d) in 7'i64 .. 9'i64
    # Two readings at 8 s, after the last doubling: 2.
    let late = profileOf(d, @[(1_040_500'i64, 1_064_000'i64)])
    checkpoint "late: " & late.describe
    check late.intervalMillis == 8_000'u32
    check late.missed(d) in 1'i64 .. 3'i64
    # Both: the early gap delays the third doubling to 1088 s, the late gap
    # then falls at 4 s and costs five more samples, so the 256th never
    # comes and the run ENDS AT 4 s. Counted there: 64 / 4 = 16 early, plus
    # 5 late, is 21.
    let both = profileOf(d, @[(100_500'i64, 165_000'i64),
                              (1_040_500'i64, 1_064_000'i64)])
    checkpoint "both: " & both.describe
    check both.intervalMillis == 4_000'u32
    check both.missed(d) in 20'i64 .. 22'i64

  test "the CPU sum: samples times the interval fall short by the missed " &
      "intervals, and the totals stay the run's CPU":
    let d = 1_100_000'i64
    let both = profileOf(d, @[(100_500'i64, 165_000'i64),
                              (1_040_500'i64, 1_064_000'i64)])
    # The profile's OWN interval: missed readings decide how often it doubled.
    let interval = int64(both.intervalMillis)
    let m = both.missed(d)
    # No sample overstates the rate: a steady load reads as itself in
    # every sample, a late one's included.
    for sample in both.samples:
      check sample == uint16(Load)
    var profileCpuMicros = 0'i64
    for sample in both.samples:
      # milli-CPUs over one interval in ms is CPU microseconds.
      profileCpuMicros += int64(sample) * interval
    let totalCpuMicros = d * int64(Load)
    checkpoint both.describe & "; profile " & $profileCpuMicros &
        " us, total " &
      $totalCpuMicros & " us, missed " & $m
    # Short of the total...
    check profileCpuMicros < totalCpuMicros
    # ...by the missed intervals' CPU, within one interval's worth.
    let accounted = profileCpuMicros + m * interval * int64(Load)
    check abs(accounted - totalCpuMicros) <= interval * int64(Load)

suite "missed readings in the sizing export":

  proc exportLine(e: SizingExecution): string =
    let run = SizingRun(runId: "run-1", hostId: "host-1",
      project: some("p"), startedAt: 0, complete: true, executions: @[e])
    for line in sizingExportLines(@[run], @[], SizingQuery(project: "p"),
        rpNone, 0):
      if line.startsWith("{\"type\":\"execution\""):
        return line
    ""

  proc execution(durationMillis: int64; profile: CpuProfile;
                 cpuKnown: bool): SizingExecution =
    SizingExecution(executionId: "e-1", leaseId: 1, hardwareId: "hw",
      commandStatsId: "k", startedAt: 0, finishedAt: durationMillis,
      durationMillis: durationMillis,
      cpuUserMillis: (if cpuKnown: some(1'i64) else: none(int64)),
      cpuSysMillis: (if cpuKnown: some(1'i64) else: none(int64)),
      cpuProfileIntervalMillis: int64(profile.intervalMillis),
      cpuProfile: profile.samples, complete: true)

  test "a profile carries missed_readings":
    let line = exportLine(execution(10_000,
      profileOf(10_000, @[(2_500'i64, 6_000'i64)]), cpuKnown = true))
    checkpoint line
    check "\"missed_readings\":3}" in line

  test "a duration that is not the launcher's gives null, not a figure":
    let line = exportLine(execution(10_000,
      profileOf(10_000, @[(2_500'i64, 6_000'i64)]), cpuKnown = false))
    checkpoint line
    check "\"missed_readings\":null}" in line

  test "no profile: cpu_profile is null and there is no missed_readings":
    let line = exportLine(execution(10_000, noCpuProfile(), cpuKnown = true))
    checkpoint line
    check "\"cpu_profile\":null" in line
    check "missed_readings" notin line
