## Completion totals and CPU profiles: what the client that launched a
## process tree reports about it when the tree's root exits.
##
## TWO KINDS OF FIGURE, WITH DIFFERENT COSTS.
##
## * ``FinishTotals`` are the tree's CPU time, largest resident set and
##   duration as the launcher receives them when it reaps the root
##   (``wait4`` rusage on POSIX, Job Object accounting on Windows). They
##   cost nothing beyond the wait the launcher performs anyway, so every
##   finish carries them.
## * A ``CpuProfile`` is the same CPU time spread over the run: CPU used per
##   interval, in milli-CPUs. Taking one means reading the tree while it
##   runs, so it is an optional measurement behind the ``profiles`` switch
##   (``runquota_core/measurement``).
##
## WHAT THE TOTALS CANNOT SEE. ``wait4`` reports the root's own usage plus
## that of every descendant that was WAITED FOR, directly or through an
## intermediate parent that was itself waited for. A descendant that
## outlives its parent is re-parented to init (or to a subreaper) and its
## CPU time is reaped there, never here: a daemonising grandchild, or a
## backgrounded job whose shell exited without ``wait``, is missing from
## the totals. Peak memory has the same limit, and ``ru_maxrss`` is the
## largest single process, not the sum of a tree running at once; the
## launcher's own tree samples (``tree-sampling``) supply the sum while the
## tree runs.
##
## THE SAMPLER IS PURE. ``CpuProfileSampler`` is driven with explicit
## timestamps and cumulative CPU readings and reads no clock itself, so the
## coarsening rule (at most ``MaxCpuProfileSamples`` samples, the interval
## doubling as the run lengthens) is testable over a simulated two-hour run
## in microseconds. The launcher supplies the clock and the readings.

const
  MaxCpuProfileSamples* = 256
    ## The most samples a profile ever holds, whatever the run's duration.
  BaseCpuProfileIntervalMillis* = 1000'u32
    ## The interval a profile starts at, before any coarsening.

type
  FinishTotals* = object
    ## The tree's totals from the launcher's wait for its root.
    known*: bool
      ## False when the launcher could not obtain them (it never reaped
      ## the root, or the platform offers no accounting). The figures below
      ## are then zero and MUST be reported as not measured, never as zero.
    cpuUserMicros*: uint64
    cpuSysMicros*: uint64
    maxRssBytes*: uint64
      ## The largest resident set of any single process among the root and
      ## its waited-for descendants (``ru_maxrss``). 0 when not reported.
    majorPageFaults*: uint64
    durationMillis*: uint64
      ## From the launch to the reap of the root, on the launcher's clock.

  CpuProfile* = object
    ## CPU used per interval, in milli-CPUs (1000 = one CPU busy for the
    ## whole interval), saturating at 65535. ``intervalMillis == 0`` means
    ## no profile was taken.
    ##
    ## The last sample may cover less than a full interval (the run ended
    ## inside it); its value is the mean over the time it does cover.
    intervalMillis*: uint32
    samples*: seq[uint16]

  IoReading* = object
    ## One cumulative I/O reading of a running tree, beside its CPU reading:
    ## the bytes it has read from and written to storage so
    ## far (Linux ``read_bytes`` + ``write_bytes`` of ``/proc/<pid>/io``,
    ## macOS ``ri_diskio_bytesread`` + ``ri_diskio_byteswritten``, summed
    ## over the live members), and, where the OS gives it cheaply, the time
    ## its tasks have waited on block I/O (Linux ``delayacct_blkio_ticks``,
    ## field 42 of ``/proc/<pid>/stat``, when task delay accounting is on).
    known*: bool
    bytes*: uint64
    waitKnown*: bool
    waitMicros*: uint64

  IoProfile* = object
    ## The tree's storage bytes (read + written) per interval, in KiB,
    ## saturating at ``high(uint32)``, on the CPU profile's intervals, and
    ## the block-I/O wait over the run. ``intervalMillis == 0`` means no
    ## series was taken; the wait stands on its own (``waitKnown``).
    ##
    ## A sample holds the bytes of its whole span: a late reading's sample
    ## covers a little more than the interval, exactly as the CPU sample's
    ## span does, and the bytes are not spread over instants nobody looked
    ## at.
    intervalMillis*: uint32
    samplesKiB*: seq[uint32]
    waitKnown*: bool
    waitMicros*: uint64
      ## The largest cumulative wait read over the live members: a lower
      ## bound, since a member that exits takes its wait with it (no reaped
      ## share exists for it, unlike CPU's ``cutime``).

  CpuProfileSampler* = object
    ## Folds cumulative CPU readings of a running tree into a bounded
    ## profile. See ``observe`` and ``finish``.
    started: bool
    intervalMillis: uint32
    startMillis: int64
    boundaryMillis: int64
      ## When the interval being accumulated began.
    boundaryCpuMicros: uint64
      ## The tree's cumulative CPU at ``boundaryMillis``.
    lastCpuMicros: uint64
      ## The highest cumulative reading seen. Readings are clamped to it,
      ## so a descendant leaving the tree (re-parented away, see the module
      ## header) can never make an interval negative.
    cpuMicros: seq[uint64]
      ## CPU used in each completed sample.
    spanMillis: seq[int64]
      ## The time each completed sample really covers. Kept beside the CPU
      ## so a merge sums both and the mean stays exact even though the
      ## readings arrive a little after each nominal boundary.
    peakRssBytes: seq[uint64]
      ## The largest tree resident set seen in each sample (memory profile
      ## for sizing; merged by maximum).
    pendingPeakRssBytes: uint64
    ioSeen: bool
      ## At least one I/O reading was supplied.
    ioBoundaryBytes: uint64
    lastIoBytes: uint64
      ## Clamped like ``lastCpuMicros``: a member leaving the tree never
      ## makes an interval's bytes negative.
    ioBytes: seq[uint64]
      ## Bytes in each completed sample (merged by sum).
    waitSeen: bool
    lastWaitMicros: uint64

proc ioReading*(bytes: uint64; waitMicros = -1'i64): IoReading =
  ## A known byte reading, and a known wait when ``waitMicros >= 0``.
  IoReading(known: true, bytes: bytes, waitKnown: waitMicros >= 0'i64,
    waitMicros: uint64(max(0'i64, waitMicros)))

proc noIoProfile*(): IoProfile =
  IoProfile(intervalMillis: 0'u32, samplesKiB: @[])

proc present*(profile: IoProfile): bool =
  profile.intervalMillis > 0'u32 and profile.samplesKiB.len > 0

proc noCpuProfile*(): CpuProfile =
  CpuProfile(intervalMillis: 0'u32, samples: @[])

proc present*(profile: CpuProfile): bool =
  profile.intervalMillis > 0'u32 and profile.samples.len > 0

proc totalCpuMicros*(totals: FinishTotals): uint64 =
  totals.cpuUserMicros + totals.cpuSysMicros

proc initCpuProfileSampler*(): CpuProfileSampler =
  CpuProfileSampler(started: false, intervalMillis: BaseCpuProfileIntervalMillis)

proc started*(sampler: CpuProfileSampler): bool = sampler.started

proc intervalMillis*(sampler: CpuProfileSampler): uint32 =
  sampler.intervalMillis

proc sampleCount*(sampler: CpuProfileSampler): int =
  sampler.cpuMicros.len

proc start*(sampler: var CpuProfileSampler; nowMillis: int64;
            cpuMicros = 0'u64) =
  ## Begin at ``nowMillis`` with the tree's cumulative CPU at that moment
  ## (0 for a tree launched just now).
  sampler = CpuProfileSampler(started: true,
    intervalMillis: BaseCpuProfileIntervalMillis, startMillis: nowMillis,
    boundaryMillis: nowMillis, boundaryCpuMicros: cpuMicros,
    lastCpuMicros: cpuMicros)

proc nextDueMillis*(sampler: CpuProfileSampler): int64 =
  ## When the launcher should next read the tree. One reading per interval:
  ## as the interval doubles, so does the gap between readings, which is
  ## what keeps the cost of a long run from growing with its length.
  ##
  ## ON THE LAUNCH-RELATIVE GRID: the first grid point after the reading
  ## that closed the last sample, ``start + k * interval``. NOT that
  ## reading's time plus an interval. A reading always lands a little after
  ## it was due -- the launcher polls every 10 ms or so -- and adding the
  ## interval to the late time carried each lateness into every later
  ## boundary: measured at about 7 ms per interval, so ten seconds into a
  ## run sample 10 covered [10.07 s, 11.07 s), and the CPU of processes that
  ## exited at 10.03 s was reported in sample 9. That read as the profile
  ## losing the CPU of descendants that exited between two readings. It did
  ## not lose it -- the cumulative reading includes what every live process
  ## has reaped (proc(5) ``cutime``/``cstime``) -- it put it in the wrong
  ## second. Anchored to the grid, every boundary is within one poll of
  ## where it belongs, however long the run.
  let interval = int64(max(1'u32, sampler.intervalMillis))
  let elapsed = max(0'i64, sampler.boundaryMillis - sampler.startMillis)
  sampler.startMillis + (elapsed div interval + 1) * interval

proc due*(sampler: CpuProfileSampler; nowMillis: int64): bool =
  sampler.started and nowMillis >= sampler.nextDueMillis()

proc coarsen(sampler: var CpuProfileSampler) =
  ## Merge adjacent pairs and double the interval. Called with an even
  ## count (exactly ``MaxCpuProfileSamples``).
  var cpu: seq[uint64] = @[]
  var span: seq[int64] = @[]
  var rss: seq[uint64] = @[]
  var io: seq[uint64] = @[]
  var i = 0
  while i < sampler.cpuMicros.len:
    if i + 1 < sampler.cpuMicros.len:
      cpu.add(sampler.cpuMicros[i] + sampler.cpuMicros[i + 1])
      span.add(sampler.spanMillis[i] + sampler.spanMillis[i + 1])
      rss.add(max(sampler.peakRssBytes[i], sampler.peakRssBytes[i + 1]))
      io.add(sampler.ioBytes[i] + sampler.ioBytes[i + 1])
    else:
      cpu.add(sampler.cpuMicros[i])
      span.add(sampler.spanMillis[i])
      rss.add(sampler.peakRssBytes[i])
      io.add(sampler.ioBytes[i])
    i += 2
  sampler.cpuMicros = cpu
  sampler.spanMillis = span
  sampler.peakRssBytes = rss
  sampler.ioBytes = io
  sampler.intervalMillis = sampler.intervalMillis * 2'u32

proc clampedReading(sampler: var CpuProfileSampler; cpuMicros: uint64): uint64 =
  if cpuMicros > sampler.lastCpuMicros:
    sampler.lastCpuMicros = cpuMicros
  sampler.lastCpuMicros

proc noteIo(sampler: var CpuProfileSampler; io: IoReading) =
  ## Fold an I/O reading in, clamped: the cumulative figures never fall.
  if io.known:
    sampler.ioSeen = true
    if io.bytes > sampler.lastIoBytes:
      sampler.lastIoBytes = io.bytes
  if io.waitKnown:
    sampler.waitSeen = true
    if io.waitMicros > sampler.lastWaitMicros:
      sampler.lastWaitMicros = io.waitMicros

proc closeSample(sampler: var CpuProfileSampler; nowMillis: int64;
                 cpuMicros: uint64) =
  sampler.ioBytes.add(sampler.lastIoBytes - sampler.ioBoundaryBytes)
  sampler.ioBoundaryBytes = sampler.lastIoBytes
  sampler.cpuMicros.add(cpuMicros - sampler.boundaryCpuMicros)
  sampler.spanMillis.add(max(1'i64, nowMillis - sampler.boundaryMillis))
  sampler.peakRssBytes.add(sampler.pendingPeakRssBytes)
  sampler.pendingPeakRssBytes = 0
  sampler.boundaryMillis = nowMillis
  sampler.boundaryCpuMicros = cpuMicros

proc observe*(sampler: var CpuProfileSampler; nowMillis: int64;
              cpuMicros: uint64; residentBytes = 0'u64;
              io = IoReading()) =
  ## One reading of the tree: its cumulative CPU time (own plus reaped
  ## descendants, of every live process in it) and, optionally, its summed
  ## resident set. A reading taken before the current interval is due only
  ## raises the interval's memory peak; one taken at or after it closes the
  ## interval.
  ##
  ## A reading arriving late (the launcher was busy) closes ONE sample
  ## covering the whole gap rather than inventing several: the CPU between
  ## two readings cannot be apportioned to instants nobody looked at, and
  ## the sample's true span is kept, so its mean stays right.
  if not sampler.started:
    return
  if residentBytes > sampler.pendingPeakRssBytes:
    sampler.pendingPeakRssBytes = residentBytes
  sampler.noteIo(io)
  let cpu = sampler.clampedReading(cpuMicros)
  if nowMillis < sampler.nextDueMillis():
    return
  sampler.closeSample(nowMillis, cpu)
  if sampler.cpuMicros.len >= MaxCpuProfileSamples:
    sampler.coarsen()

proc finish*(sampler: var CpuProfileSampler; nowMillis: int64;
             cpuMicros: uint64; finalIo = IoReading()) =
  ## The root has exited and ``cpuMicros`` is the tree's final total (the
  ## launcher's ``wait4`` figure, which also covers CPU used since the last
  ## reading). Closes the last, partial sample.
  ##
  ## A tail shorter than half an interval is folded into the previous
  ## sample rather than standing alone: a 30 ms tail's mean is mostly
  ## noise, and the sums keep the folded sample's mean exact.
  ## ``finalIo`` is the tree's I/O total at the reap where the launcher has
  ## one (the same rusage that gives the CPU total); like the CPU, it
  ## closes the I/O of the tail. It only counts when a series is being
  ## taken: a total alone makes no series.
  if not sampler.started:
    return
  if sampler.ioSeen:
    sampler.noteIo(IoReading(known: finalIo.known, bytes: finalIo.bytes))
  let cpu = sampler.clampedReading(cpuMicros)
  let tail = nowMillis - sampler.boundaryMillis
  if tail <= 0 and cpu == sampler.boundaryCpuMicros and
      sampler.lastIoBytes == sampler.ioBoundaryBytes:
    return
  if sampler.cpuMicros.len > 0 and tail * 2 < int64(sampler.intervalMillis):
    sampler.cpuMicros[^1] += cpu - sampler.boundaryCpuMicros
    sampler.ioBytes[^1] += sampler.lastIoBytes - sampler.ioBoundaryBytes
    sampler.ioBoundaryBytes = sampler.lastIoBytes
    sampler.spanMillis[^1] += max(0'i64, tail)
    sampler.peakRssBytes[^1] = max(sampler.peakRssBytes[^1],
      sampler.pendingPeakRssBytes)
    sampler.boundaryMillis = nowMillis
    sampler.boundaryCpuMicros = cpu
    return
  if sampler.cpuMicros.len >= MaxCpuProfileSamples:
    sampler.coarsen()
  sampler.closeSample(nowMillis, cpu)

proc missedReadings*(durationMillis, intervalMillis: int64;
                     sampleCount: int): int64 =
  ## MISSED READINGS of a stored profile: how many of its readings were not
  ## taken on time, derived from what the store already holds. -1 when it
  ## cannot be derived: no profile (no interval or no samples) or no
  ## duration. ``durationMillis`` must be the launcher's own launch-to-reap
  ## figure (``FinishTotals.durationMillis``), the span the profile covers.
  ##
  ## A reading on time closes one interval's sample; one late by a whole
  ## interval or more closes ONE sample over the whole gap (``observe``), so
  ## the profile has fewer samples than the run has intervals. Nothing here
  ## says WHY a reading was missed: a starved host and a busy launcher look
  ## the same.
  ##
  ## OFF BY AT MOST ONE: the run's intervals are rounded to the nearest
  ## whole one, as ``finish`` folds a tail shorter than half an interval
  ## into the previous sample, and a reading late by about half an interval
  ## at the end can land either side of that. COUNTED AT THE FINAL
  ## INTERVAL: when the interval doubles, pairs of samples merge, so a
  ## reading missed before ``k`` doublings counts as about 1/2^k of one. The
  ## final interval itself depends on the misses: they delay the 256th
  ## sample, so a run with many may end one doubling short.
  if intervalMillis <= 0 or sampleCount <= 0 or durationMillis <= 0:
    return -1
  let intervals = (durationMillis + intervalMillis div 2) div intervalMillis
  max(0'i64, intervals - int64(sampleCount))

proc saturatingU16(value: uint64): uint16 =
  if value > 65535'u64: 65535'u16 else: uint16(value)

proc profile*(sampler: CpuProfileSampler): CpuProfile =
  ## The profile so far: per sample, CPU micros over the sample's real
  ## span in milliseconds, which is milli-CPUs.
  if sampler.cpuMicros.len == 0:
    return noCpuProfile()
  result = CpuProfile(intervalMillis: sampler.intervalMillis, samples: @[])
  for i in 0 ..< sampler.cpuMicros.len:
    let span = uint64(max(1'i64, sampler.spanMillis[i]))
    result.samples.add(saturatingU16(
      (sampler.cpuMicros[i] + span div 2'u64) div span))

proc ioProfile*(sampler: CpuProfileSampler): IoProfile =
  ## The I/O series so far, on the CPU profile's intervals, and the wait.
  ## No series when no I/O reading was supplied: a series of zeros would
  ## claim a tree that did no I/O.
  result = noIoProfile()
  result.waitKnown = sampler.waitSeen
  result.waitMicros = sampler.lastWaitMicros
  if not sampler.ioSeen or sampler.ioBytes.len == 0:
    return
  result.intervalMillis = sampler.intervalMillis
  for value in sampler.ioBytes:
    let kib = (value + 512'u64) div 1024'u64
    result.samplesKiB.add(
      if kib > uint64(high(uint32)): high(uint32) else: uint32(kib))

proc memoryProfileMiB*(sampler: CpuProfileSampler): seq[uint16] =
  ## The largest summed resident set seen in each sample, in MiB
  ## (saturating), on the same intervals as ``profile``. Zero where no
  ## memory reading was supplied.
  for value in sampler.peakRssBytes:
    result.add(saturatingU16(value div (1024'u64 * 1024'u64)))

proc profileCpuMicros*(profile: CpuProfile): uint64 =
  ## The CPU time a profile accounts for, taking every sample as a full
  ## interval. An approximation (the last sample may be partial), used to
  ## compare a profile with the totals beside it.
  for value in profile.samples:
    result += uint64(value) * uint64(profile.intervalMillis)

# ---------------------------------------------------------------------------
# SIZING FIGURES. What a finish carries for sizing replay, besides the totals
# and the CPU profile: the tree's memory over time, its IO bytes, and the
# leases it waited on. All three are optional and every one of them is
# reported as absent, never as zero, when it was not measured or declared.
# ---------------------------------------------------------------------------

const
  MaxAfterLeases* = 1024
    ## The most lease ids one finish declares it waited on. A client with
    ## more sends none: the replay then falls back to the recorded offset,
    ## which is a weaker statement, whereas a truncated list would be a
    ## wrong one (the dropped predecessors would read as "not waited on").

type
  MemoryProfile* = object
    ## The tree's summed resident set per interval, in MiB, saturating at
    ## 65535, on the CPU profile's intervals. ``intervalMillis == 0`` means
    ## no profile was taken.
    intervalMillis*: uint32
    samplesMiB*: seq[uint16]

  IoTotals* = object
    ## Bytes the tree caused to be read from and written to storage. Every
    ## finish carries them (they come from the wait the launcher performs
    ## anyway), whatever ``sizing-data`` says. Linux: ``ru_inblock`` /
    ## ``ru_oublock`` of the ``wait4`` that reaped the root, times 512,
    ## which include its waited-for descendants; for a tree in a cgroup
    ## leaf of its own that the io controller reaches, the larger of each
    ## figure and the leaf's ``io.stat`` ``rbytes`` / ``wbytes`` (which
    ## also count descendants re-parented away, but a write only once it
    ## is written back). macOS: ``ri_diskio_bytesread`` /
    ## ``ri_diskio_byteswritten`` of the root, which do NOT include its
    ## reaped descendants. Windows: the Job Object's ``ReadTransferCount``
    ## / ``WriteTransferCount``, the whole tree's read and write calls.
    known*: bool
    readBytes*: uint64
    writeBytes*: uint64

  FinishSizing* = object
    ## Everything a finish carries for sizing: the memory profile and
    ## ``after`` under `sizing-data`, and the I/O totals on every finish
    ## (they travel in this block on the wire, `finishBlockIo`).
    memoryProfile*: MemoryProfile
    io*: IoTotals
    afterKnown*: bool
      ## Whether the client declared what this execution waited on. A
      ## declared empty list (a root of the graph) is different from no
      ## declaration.
    afterLeases*: seq[uint64]
      ## Lease ids of the same session, at most ``MaxAfterLeases``.
    ioProfile*: IoProfile
      ## The tree's I/O series and block-I/O wait (`io-series`), sent to a
      ## daemon that announced `IoMinor`.

proc noMemoryProfile*(): MemoryProfile =
  MemoryProfile(intervalMillis: 0'u32, samplesMiB: @[])

proc present*(profile: MemoryProfile): bool =
  profile.intervalMillis > 0'u32 and profile.samplesMiB.len > 0

proc peakBytes*(profile: MemoryProfile): uint64 =
  ## The largest sample, in bytes.
  for value in profile.samplesMiB:
    result = max(result, uint64(value) * 1024'u64 * 1024'u64)

proc noFinishSizing*(): FinishSizing =
  FinishSizing(memoryProfile: noMemoryProfile(), io: IoTotals(known: false),
    afterKnown: false, afterLeases: @[], ioProfile: noIoProfile())

proc any*(sizing: FinishSizing): bool =
  ## Whether a finish has any sizing figure to carry.
  sizing.memoryProfile.present or sizing.io.known or sizing.afterKnown or
    sizing.ioProfile.present or sizing.ioProfile.waitKnown

proc memoryProfile*(sampler: CpuProfileSampler): MemoryProfile =
  ## The sampler's memory readings as a profile, on its intervals. No
  ## profile when no memory reading was supplied at all: a profile of zeros
  ## would claim a tree that used no memory.
  let samples = sampler.memoryProfileMiB()
  var anyReading = false
  for value in sampler.peakRssBytes:
    if value > 0'u64:
      anyReading = true
  if samples.len == 0 or not anyReading:
    return noMemoryProfile()
  MemoryProfile(intervalMillis: sampler.intervalMillis, samplesMiB: samples)
