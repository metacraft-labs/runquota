## Ambient-load attribution gate, the measured half: ``foreign_*`` tracked against a KNOWN
## synthetic load, running alongside real RunQuota-admitted executions.
##
## No mocks. The sampler is the real one the daemon starts, writing real
## rows into a real SQLite store; the leases are granted by a real
## ``runquotad`` over a real socket; the load is real CPU burnt and real
## pages touched. The deterministic half of the gate — the arithmetic and
## the clamp, asserted to the bit — is
## ``t_observation_store_ambient_attribution``. The one stand-in: each
## daemon's CPU pressure input is pinned to a zero-pressure file through its
## supported ``--cpu-pressure-file`` override, so the result does not depend
## on the shared host's load.
##
## HOW THE LOAD IS MADE KNOWN. The synthetic load runs as THREADS OF THIS
## PROCESS, and the figure it is compared against is this process's own
## CPU time from ``getrusage(RUSAGE_SELF)``, differenced across the
## measurement window and divided by (wall time x logical cores). Three
## things follow, and all three are the point:
##
## * It is a measurement rather than an assumption. "Four spinners must be
##   25%" is an assumption; 23.37% read out of the kernel is not.
## * CPU time and wall time are not interchangeable, and this is where the
##   distinction is load-bearing: the numerator is CPU time, the
##   denominator is wall time times cores. A P-core and an E-core deliver
##   different work per second on this machine and identical CPU time per
##   second, so the ratio is immune to which cluster the scheduler picked.
## * Threads of THIS process are the strongest available probe of the
##   no-process-tree-inspection boundary. A sampler that walked the process
##   tree it lives in would fold the whole load into ``self``. It stays at
##   exactly the declared figure instead.
##
## WHY THE LOAD IS SWITCHED ON AND OFF MANY TIMES INSTEAD OF ONCE. The
## absolute value of ``foreign_cpu_pct`` says as much about what else the
## machine is doing as about the load under test, and that background is
## not steady: on the machine this was developed on — a workstation with
## several VMs, ``fseventsd`` and Spotlight running — the host-wide figure
## wandered between 56% and 88% over twenty consecutive one-second
## readings, and a single before/after pair inverted outright more than
## once. Drift on that timescale is uncorrelated with a load toggled every
## few hundred milliseconds, so pooling all the ON samples against all the
## OFF samples cancels it; a sampler reporting a CONSTANT does not cancel,
## and reads as no effect at all. This is the observation ring's finding — many short
## measurement loops beat few long ones — applied to a different quantity.
##
## WHAT THIS FILE ASSERTS, AND WHAT IT DELIBERATELY DOES NOT. It asserts
## ONE thing per arm: that a REAL KERNEL COUNTER MOVED when a real load
## ran, as a ratio of measured to known inside a loose band. It does not
## assert how closely the column tracks the load, because it cannot: the
## background moves underneath every measurement it takes, and every band
## it could state honestly is wide enough to accept a column that
## under-reports by a fifth.
##
## The tracking claim is therefore made where it can be made EXACTLY —
## ``t_observation_store_ambient_attribution`` scripts ``HostLoadReading``
## pairs carrying a known load, runs the same ON/OFF estimator over them,
## and asserts the ratio is 1.000 rather than "inside a band". That file
## also holds the falsifications: a column that reports a constant reads
## 0.000, and one that under-reports by a fifth reads 0.800, a figure no
## band available here could ever reject.
##
## Splitting them that way is what removed two whole ways for this file to
## go red without the property under test being in any trouble. The paired
## estimator needs BOTH windows of a cycle to have caught a sample, and a
## host busy enough to stretch the sampler's tick past a 700 ms window
## takes cycles out for reasons that say nothing about attribution; the
## rank statistic over cycles starts breaking down around 60% busy, well
## before ``maxBusyForMeasurement`` refuses to evaluate the gate at all,
## so between those two figures the suite reported "the sampler does not
## track load" about a machine that was merely busy. Neither estimator is
## asserted here any more. Both are still COMPUTED and printed, because a
## figure this file reports is a figure somebody debugging a red run wants
## to see.
##
## Where the surviving band came from, since a tolerance quoted without
## its measurements is a guess. On a QUIET 16-core Apple M3 Max, ten
## before/after repetitions of a 50%-of-capacity load gave ratios in
## [0.900, 1.044], median 0.994, and a 2 GiB allocation was tracked to
## within 2.1%. On the same machine BUSY at 70-85%, single before/after
## repetitions ranged from **-1.52 to 1.69** — which is what motivated the
## interleaving. Over six runs the pooled estimator this file now asserts
## landed in **[0.599, 1.211]**, and the memory arm's in
## **[0.517, 1.077]**. The bands below are wider than that, because the
## residual is approximate by construction and the machine under it
## belongs to somebody who is also using it.
##
## AND IT REFUSES TO PRETEND. Near full scale the measurement is not
## possible at all: a load added to a saturated machine DISPLACES other
## work instead of adding to it, so the host-wide total barely moves and
## no sampler deriving ``foreign`` by difference could report it —
## measured at 86% busy, a known 12.2-point load moved the figure by 1.85
## points. The test waits a bounded while for headroom, re-runs a block
## whose own OFF baseline turned out to have been out of range, and never
## reports a ratio it cannot support.
##
## A SATURATED HOST IS A SKIP, NOT A FAILURE (changed 2026-12-10; this file
## used to FAIL here). When the host stays busier than
## `maxBusyForMeasurement` for the whole wait, the two cases that measure
## against the host-wide CPU total report SKIPPED with the reason "host has
## no CPU headroom (N% busy; ...)", which the runner counts as a reasoned
## skip. That is a missing measuring condition, not a fault in the sampler:
## a CI runner that starts a backlog of jobs at once sits at 100% busy (an
## 9 December macOS run failed both cases at "busy=100.0" and nothing else).
## On a host with headroom nothing is relaxed: a block whose own OFF
## baseline is still out of range after its re-runs FAILS (a sampler pinned
## at 100% is never in range), and so does every ratio, band and count.

import daemon_endpoint
import private_broker_owner
import std/[algorithm, atomics, cpuinfo, math, monotimes, os, osproc, streams,
            strutils, sysrand, times, unittest]

when defined(windows):
  import std/winlean
else:
  import std/posix

from runquota_ipc import endpointDirectoryPermissions
from runquota_protocol import observedCpuPct
import runquota_client
import runquota_core
import runquota_observation_store
import daemon_binary
import pinned_cpu_pressure
import scratch_root
import unwinding_require
import reasoned_skip

# ---------------------------------------------------------------------------
# The synthetic load
# ---------------------------------------------------------------------------
#
# TWO INDEPENDENT KILL SWITCHES, on purpose. The stop flag is an
# `Atomic[bool]` because a plain `var bool` read in a tight loop is hoisted
# out of it by the optimiser -- that is not hypothetical, it left a
# spinning process behind exactly once while this test was being written,
# and the process had to be killed by hand. The deadline is the second
# switch: even if the flag were never observed, every spinner exits on its
# own within `spinnerLifetimeSeconds` of being started.
#
# `spinnerBurn` is separate from `spinnerStop` so the load can be toggled
# without paying thread creation on every cycle: idle spinners sleep.

const
  maxSpinners = 64
  spinnerLifetimeSeconds = 120.0

var
  spinnerStop: Atomic[bool]
  spinnerBurn: Atomic[bool]
  spinnerDeadline: Atomic[float]
  spinnerSink: array[maxSpinners, uint64]

proc spinner(slot: int) {.thread.} =
  var x = 0'u64
  while not spinnerStop.load(moRelaxed) and
      epochTime() < spinnerDeadline.load(moRelaxed):
    if spinnerBurn.load(moRelaxed):
      for i in 0 ..< 20_000:
        x = (x * 6364136223846793005'u64 + 1442695040888963407'u64) xor uint64(i)
      spinnerSink[slot] = x
    else:
      sleep(2)

type LoadGenerator = object
  threads: seq[ptr Thread[int]]
  running: bool

proc startLoad(count: int): LoadGenerator =
  spinnerStop.store(false, moRelaxed)
  spinnerBurn.store(false, moRelaxed)
  spinnerDeadline.store(epochTime() + spinnerLifetimeSeconds, moRelaxed)
  for i in 0 ..< count:
    let handle = createShared(Thread[int])
    createThread(handle[], spinner, i)
    result.threads.add(handle)
  result.running = true

proc burn(load: LoadGenerator; on: bool) =
  spinnerBurn.store(on, moRelaxed)

proc stopLoad(load: var LoadGenerator) =
  ## Idempotent, and always joins. Nothing in this file may return while a
  ## spinner is still burning a core: a leaked load generator contaminates
  ## every measurement taken after it, in this suite and in any other.
  if not load.running:
    return
  spinnerBurn.store(false, moRelaxed)
  spinnerStop.store(true, moRelaxed)
  spinnerDeadline.store(0.0, moRelaxed)
  for handle in load.threads:
    joinThread(handle[])
    deallocShared(handle)
  load.threads = @[]
  load.running = false

# ---------------------------------------------------------------------------
# The synthetic memory load
# ---------------------------------------------------------------------------
#
# `mmap`/`munmap` rather than a Nim `seq`: a general-purpose allocator
# keeps freed pages on its own free list, so the second cycle of an
# allocate/free loop reuses pages that are ALREADY RESIDENT and the host
# sees no change at all. Measured that way, cycles after the first read as
# -0.23 and -0.09 of the known load. Anonymous mappings go back to the
# kernel on `munmap`, which is what makes a cycle repeatable.

type MemoryLoad = object
  base: pointer
  size: int

when defined(windows):
  # Windows: the same property from `VirtualAlloc` / `VirtualFree`. Pages
  # committed with `VirtualAlloc` and released with `MEM_RELEASE` go back to
  # the kernel just as an unmapped anonymous mapping does.
  const
    MemCommit = 0x00001000'i32
    MemReserve = 0x00002000'i32
    MemRelease = 0x00008000'i32
    PageReadWrite = 0x04'i32

  proc virtualAlloc(address: pointer; size: int; allocationType,
                    protect: int32): pointer
    {.stdcall, dynlib: "kernel32.dll", importc: "VirtualAlloc".}
  proc virtualFree(address: pointer; size: int; freeType: int32): WINBOOL
    {.stdcall, dynlib: "kernel32.dll", importc: "VirtualFree".}

proc release(load: var MemoryLoad) =
  if load.base != nil:
    when defined(windows):
      discard virtualFree(load.base, 0, MemRelease)
    else:
      discard munmap(load.base, load.size)
    load.base = nil

proc takeMemory(size: int): MemoryLoad =
  when defined(windows):
    let base = virtualAlloc(nil, size, MemCommit or MemReserve, PageReadWrite)
    doAssert base != nil, "VirtualAlloc of " & $size & " bytes failed"
  else:
    let base = mmap(nil, size, PROT_READ or PROT_WRITE,
      MAP_PRIVATE or MAP_ANONYMOUS, -1, 0)
    doAssert base != MAP_FAILED, "mmap of " & $size & " bytes failed"
  # Populate every byte with unpredictable data. One random byte per page
  # leaves almost the entire allocation zero and compressible, so mapped
  # bytes no longer describe the resident load this control claims to add.
  # Bulk system-random calls also avoid hundreds of millions of checked
  # per-word PRNG calls in debug builds. Keep chunks below Windows' ULONG
  # length limit: passing the whole 4-GiB allocation would wrap to zero.
  result = MemoryLoad(base: base, size: size)
  try:
    let bytes = cast[ptr UncheckedArray[byte]](base)
    var offset = 0
    while offset < size:
      let count = min(4 * 1024 * 1024, size - offset)
      doAssert urandom(bytes.toOpenArray(offset, offset + count - 1)),
        "could not populate the real memory load"
      offset += count
  except:
    result.release()
    raise

# ---------------------------------------------------------------------------
# Measurement helpers
# ---------------------------------------------------------------------------

proc selfCpuSeconds(): float =
  ## This process's own CPU time, every thread of it. The figure the
  ## synthetic load is "known" by.
  ## `getrusage(RUSAGE_SELF)` on POSIX; on Windows its counterpart
  ## `GetProcessTimes`, in 100 ns units.
  when defined(windows):
    var creation, exited, kernel, user: FILETIME
    if getProcessTimes(getCurrentProcess(), creation, exited, kernel,
        user) == 0:
      return 0.0
    proc ticks(value: FILETIME): float =
      float((int64(value.dwHighDateTime) shl 32) or
        int64(uint32(value.dwLowDateTime)))
    (ticks(kernel) + ticks(user)) / 10_000_000.0
  else:
    var usage: RUsage
    if getrusage(RUSAGE_SELF, addr usage) != 0:
      return 0.0
    float(usage.ru_utime.tv_sec) + float(usage.ru_utime.tv_usec) / 1e6 +
    float(usage.ru_stime.tv_sec) + float(usage.ru_stime.tv_usec) / 1e6

type Window = object
  fromMillis, toMillis: int64
  cpuSeconds: float
    ## This process's own CPU time inside the window.
  wallSeconds: float

proc observe(millis: int): Window =
  let cpuBefore = selfCpuSeconds()
  let wallBefore = epochTime()
  sleep(millis)
  let cpuAfter = selfCpuSeconds()
  let wallAfter = epochTime()
  Window(
    fromMillis: int64(wallBefore * 1000.0),
    toMillis: int64(wallAfter * 1000.0),
    cpuSeconds: cpuAfter - cpuBefore,
    wallSeconds: wallAfter - wallBefore)

proc ownCpuPct(windows: openArray[Window]): float =
  ## The pooled CPU this process consumed across ``windows``, as a
  ## percentage of the whole machine's capacity -- the same unit as
  ## ``cpu_busy_pct``.
  let cores = float(max(1, cpuinfo.countProcessors()))
  var cpu = 0.0
  var wall = 0.0
  for window in windows:
    cpu += window.cpuSeconds
    wall += window.wallSeconds
  if wall <= 0.0: 0.0 else: 100.0 * cpu / (wall * cores)

proc median(values: seq[float]): float =
  var sorted = values
  sorted.sort()
  if sorted.len == 0: 0.0
  elif sorted.len mod 2 == 1: sorted[sorted.len div 2]
  else: (sorted[sorted.len div 2 - 1] + sorted[sorted.len div 2]) / 2.0

proc inWindows(rows: seq[AmbientSampleRow]; windows: openArray[Window]):
    seq[AmbientSampleRow] =
  for row in rows:
    for window in windows:
      # Timestamps are truncated to milliseconds. The two boundary bins can
      # include a sample from before entry or after exit (and its immediate
      # state change). Only strict interior bins belong wholly to this window.
      if row.sampledAtUnixMillis > window.fromMillis and
          row.sampledAtUnixMillis < window.toMillis:
        result.add(row)
        break

proc foreignCpu(rows: seq[AmbientSampleRow]): seq[float] =
  for row in rows:
    result.add(row.foreignCpuPct)

proc foreignRss(rows: seq[AmbientSampleRow]): seq[float] =
  for row in rows:
    result.add(float(row.foreignRssBytes))

proc hostBusyPct(overMillis = 600): float =
  ## What fraction of the whole machine is busy right now, read through the
  ## same host-wide interface the sampler uses. A stale kernel snapshot is
  ## retried rather than reported as 0.0.
  var previous = readHostLoad()
  for _ in 0 ..< 10:
    sleep(overMillis)
    let current = readHostLoad()
    case classifyReadings(previous, current)
    of rpAdvanced:
      return attributeAmbientSample("probe", previous, current, []).cpuBusyPct
    of rpDiscontinuous:
      previous = current
    of rpStale:
      discard
  -1.0

const maxBusyForMeasurement = 70.0
  ## Above this the gate CANNOT BE EVALUATED, and says so instead of
  ## reporting a number.
  ##
  ## This is not conservatism. Measured on a host already at 86% busy, a
  ## known 12.2-point load moved the host-wide figure by 1.85 points and
  ## only 20 of 37 ON samples exceeded the OFF median — chance. The load
  ## was real and was consumed; it DISPLACED other work rather than adding
  ## to it, because the machine had nothing left to give. No sampler
  ## deriving ``foreign`` by difference from a host-wide total can report
  ## a load a saturated host absorbed, and a gate that asserted otherwise
  ## would be asserting that the machine was quiet.

type
  NoCpuHeadroom = object of CatchableError
    ## The host stayed busier than `maxBusyForMeasurement` for the whole
    ## wait. Raised by `requireHeadroom`, so every `finally` and `defer`
    ## between it and the case stops what the case started, and turned
    ## into a reasoned skip by `headroomTest`. Nothing else raises it.

proc requireHeadroom(busyPct: float) =
  ## The case cannot be evaluated on a host this busy: end it as a skip
  ## that names the reading (see "A SATURATED HOST IS A SKIP" in the
  ## header). A negative reading is not "no headroom"; the caller's own
  ## `check busy >= 0.0` fails that.
  if busyPct > maxBusyForMeasurement:
    raise newException(NoCpuHeadroom, "host has no CPU headroom (" &
      busyPct.formatFloat(ffDecimal, 1) & "% busy; this case needs at most " &
      $int(maxBusyForMeasurement) &
      "% to measure a load by its effect on a host-wide total)")

template headroomTest(name: string; body: untyped) {.dirty.} =
  ## `test`, for a case that measures against the host-wide CPU total: a
  ## `NoCpuHeadroom` raised in it is reported as a skip with its reason, and
  ## any other failure stays a failure.
  test name:
    try:
      body
    except NoCpuHeadroom as noHeadroom:
      skipBecause(noHeadroom.msg)

proc waitForHeadroom(maxSeconds: int): float =
  ## The host's busy fraction, waiting a bounded while for it to come down
  ## far enough to measure against. Returns the last reading either way;
  ## the caller passes it to `requireHeadroom`, so a machine that never
  ## settles is reported as a skip that names its reading.
  let deadline = epochTime() + float(maxSeconds)
  result = hostBusyPct()
  while result > maxBusyForMeasurement and epochTime() < deadline:
    sleep(2000)
    let reading = hostBusyPct()
    if reading >= 0.0:
      result = reading

proc spinnersForHeadroom(busyPct: float; cores: int): int =
  ## Size the synthetic load to the CPU the machine actually has spare.
  ##
  ## A fixed half-the-cores is the right load on an idle machine and no
  ## load at all on one already at 85%: the host-wide figure saturates at
  ## 100%, the increase gets clipped, and no sampler could report it. The
  ## figure stays KNOWN either way, because it is read out of ``getrusage``
  ## afterwards rather than inferred from the thread count.
  let headroom = max(0.0, 100.0 - busyPct)
  # Two spinners already consume two thirds of a three-core runner, exceeding
  # this gate's 60% load ceiling. One remains a real measured workload.
  clamp(int(headroom * 0.45 / 100.0 * float(cores)), 1, max(1, cores div 2))

proc scratchDir(name: string): string =
  # Short on purpose. Nim's `Sockaddr_un_path_length` is 92 on macOS, and
  # `toSockAddr` refuses `path.len >= 92`, so 91 characters is the whole
  # budget -- NOT the ~104 this used to say, which is the raw BSD
  # `sun_path` size and 12 bytes more than Nim will actually accept.
  # A plain macOS `TMPDIR` is 49 characters on its own; inside `nix
  # develop` it is 21, which is why an over-long fixture passes in the
  # sanctioned shell and in CI and fails nowhere anyone looks.
  result = getTempDir() / ("rq-m11-" & $getCurrentProcessId() & "-" & name)
  removeDir(result)
  createDir(result)
  # Generic scratch storage starts owner-private. Broker cases inspect this
  # actual endpoint GID and select the declared rendezvous mode afterward.
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc openSampledStore(dir: string; cadenceMillis: int):
    tuple[store: ObservationStore; hostId: string] =
  let path = dir / "observations.sqlite"
  let store = openObservationStore(path)
  doAssert store.captureEnabled, store.report
  let hostId = resolveHostIdentity(dir / "host-id").hostId
  doAssert store.ensureHostRow(hostId, "boot-m11")
  # Every sample names the hardware it was taken on (schema 12).
  let hardwareId = store.ensureHostHardware(hostId, detectHardwareProfile(dir))
  doAssert hardwareId.len > 0
  startAmbientSampler(path, hostId, hardwareId, cadenceMillis,
    flushSamples = 4)
  # SAMPLING IS GATED ON A LIVE LEASE, so the blocks below have to declare
  # one before they can measure anything -- exactly as the daemon does from
  # its own lease table. It is declared once and held for the whole block:
  # what these tests are about is what the sampler WRITES while work is
  # live, and the gate itself is asserted in both directions by the
  # idle-daemon test at the end of this file.
  setAmbientLiveLeaseCount(1)
  (store, hostId)

const
  cadenceMillis = 200
    ## The sampler's FIXED cadence for these tests. Short and repeated
    ## rather than long and singular: a single long measurement loop
    ## straddles frequency transitions and P/E-core migrations and averages
    ## them into one number nobody can decompose.
  cpuCycles = 14
  blockAttempts = 3
    ## Bounded: a machine that never offers a measurable window FAILS
    ## rather than looping.
  fullScaleCeiling = 92.0
    ## The OFF baseline plus the known load must stay under this, or the
    ## host-wide figure runs out of scale and clips the very increase the
    ## gate is measuring.
  settleMillis = 250
    ## Discarded after each toggle: thread wake-up and the scheduler's
    ## response are not part of the steady state being compared.
  halfCycleMillis = 700
  pooledBandLow = 0.40
  pooledBandHigh = 1.80
    ## THE ONE HOST-MEASURED ASSERTION IN THE CPU ARM, on the POOLED
    ## estimator: every ON sample against every OFF sample.
    ##
    ## Pooled rather than paired, even though pairing is the better
    ## statistic — over six runs paired landed in [0.875, 1.160] against
    ## pooled's [0.599, 1.211] — because pairing has a CLIFF that pooling
    ## does not. A paired median needs both windows of a cycle to have
    ## caught a sample, and on a host busy enough to stretch the sampler's
    ## tick past a 700 ms window whole cycles drop out; with few enough
    ## pairs left the median is noise, and with none it is zero. Pooling
    ## needs only that some ON rows and some OFF rows exist, which is
    ## asserted separately and directly.
    ##
    ## What this band can catch is a column that does not move with the
    ## machine. What it cannot catch — a column that moves by four fifths
    ## of the load — is caught exactly, and only, by the scripted estimator
    ## in ``t_observation_store_ambient_attribution``.

  memoryLivenessFloor = 0.25
    ## THE MEMORY ARM'S FLOOR, and — since the tracking claim moved — a
    ## LIVENESS floor rather than a tracking tolerance. What it asserts is
    ## that a REAL KERNEL COUNTER MOVED when four real gibibytes were
    ## touched, in the same sense the CPU arm's pooled band does.
    ##
    ## It used to read ``0.5``, and that was a tracking claim wearing a
    ## band: over nine observed runs the paired ratio came back 0.517,
    ## 0.574, 0.655, 0.662, 0.672, 0.769, 0.834, 0.907 and 0.988, so the
    ## worst of them cleared the floor by 3.4% — an assertion that cannot
    ## afford its own noise, and the tightest thing left in the file after
    ## the CPU arm stopped making tracking claims it could not support.
    ## The spread is not a defect: the host-wide "available memory" figure
    ## counts the page cache and every other process's pages, and this
    ## module's own header records a Time Machine pass releasing 3.4 GB
    ## inside one measurement.
    ##
    ## BY HOW MUCH the column moves is asserted BYTE FOR BYTE, over
    ## scripted readings and under a gibibyte-a-cycle drift, in
    ## ``t_observation_store_ambient_attribution``. That is where a column
    ## under-reporting an allocation by a fifth is caught — at 0.800, a
    ## figure no band a real machine can support could ever reject — so
    ## this floor is not the thing standing between that defect and a
    ## green run, and does not need to be tight enough to pretend it is.
    ##
    ## A quarter clears the worst observed run by a factor of two, against
    ## the 1.5 the CPU arm's pooled floor leaves, and still rejects every
    ## way the column can stop being a measurement: a constant reads
    ## 0.000, a unit confusion between pages and bytes reads 0.0002, an
    ## order-of-magnitude slip reads 0.100, and an inverted difference is
    ## negative.
  memoryCeilingFactor = 1.8
    ## Deliberately NOT moved. The observed maximum over the same nine runs
    ## was 1.077, so this end already carries 67% of headroom and nothing
    ## about the restatement above put it at risk. Widening a bound that
    ## was never close is how a band stops meaning anything.

  cadenceWindowTicks = 5 * defaultAmbientFlushSamples
    ## The daemon-cadence window, SIZED IN FLUSH BATCHES rather than in
    ## seconds, because it is the flush and not the wall clock that decides
    ## how many rows a reader can see while the daemon is still running.
    ##
    ## The sampler batches: ``sinceFlush`` counts TICKS and a batch reaches
    ## SQLite every ``defaultAmbientFlushSamples`` of them. A window quoted
    ## in seconds therefore says nothing about how many rows are on disk
    ## halfway through it. The window this replaced was 3.2 s, reasoned
    ## about as "twelve to sixteen ticks", and was in fact ONE closed batch
    ## -- a real ceiling of nine rows, since the first tick of all is a
    ## baseline that writes nothing -- against a floor of five, while this
    ## very module documents roughly one reading in eight going stale. The
    ## floor was a fraction of a number nobody had computed.
    ##
    ## Five batches wide leaves four of them CLOSED for certain by the time
    ## the window ends, whatever the fifth is doing when the store is read.
    ## Three was tried first and is not enough: the budget it leaves is two
    ## batches, the fixed cost of getting a lease granted eats several ticks
    ## of it, and a floor stated as "more than one batch" then sits within
    ## one row of what the machine actually delivers. Measured during a full
    ## suite run it landed on exactly the floor.
  cadenceWindowMillis = cadenceWindowTicks * cadenceMillis
    ## The window is timed FROM THE LEASE GRANT, and so is the budget the
    ## test derives from it: see ``eligibleTicks`` there.
  cadenceLossAllowance = 2
    ## One in ``cadenceLossAllowance`` of the eligible ticks may write no
    ## row. Ticks are lost to a stale kernel snapshot, to a counter going
    ## backwards, and to the interval that straddles the lease grant; the
    ## measured loss on this platform is between one in eight on a quiet
    ## host and a little over one in four while the rest of this suite is
    ## running. The allowance is roughly twice the worse of those.
  clockBandLow = 0.95
  clockBandHigh = 1.05
    ## The capacity band's tolerance. A wall delta outside this fraction of
    ## the monotonic delta is already more than that band can absorb, so a
    ## floor counted from the wall clock is not one a sampler that kept its
    ## cadence in running time can be held to. The edges are strict, the
    ## same `>` and `<` as the band.

proc clockDisagreement(wallMillis, monoMillis: float): string =
  ## Why the wall-clock cadence floor is not the floor to judge, or ""
  ## when the two clocks agree within `clockBandLow`..`clockBandHigh`.
  ##
  ## The sampler writes one row per wakeup and does not catch up a period
  ## it missed. Those wakeups advance with the guest. A wall clock that
  ## jumps while the guest is stopped counts ticks the sampler was never
  ## running to write. Recorded (job 153504389926): eligible=100, which is
  ## 22200 ms of wall for this window's formula, and 43 rows. 43 rows is a
  ## monotonic window of 10000 ms (eligible 39). No measurement (a
  ## non-positive delta) does not skip. The floor that is judged is the
  ## monotonic one, so a sampler that slept through running time still
  ## fails it.
  if wallMillis <= 0.0 or monoMillis <= 0.0:
    return ""
  let ratio = wallMillis / monoMillis
  if ratio > clockBandLow and ratio < clockBandHigh:
    return ""
  "wall clock advanced " & formatFloat(wallMillis, ffDecimal, 0) &
    " ms while monotonic time advanced " &
    formatFloat(monoMillis, ffDecimal, 0) &
    " ms (" & formatFloat(ratio, ffDecimal, 4) &
    " of monotonic time), outside " &
    formatFloat(clockBandLow, ffDecimal, 2) & ".." &
    formatFloat(clockBandHigh, ffDecimal, 2)

proc eligibleTicksOf(elapsedMillis: float): int =
  ## Ticks whose batch had certainly closed and which a live lease could
  ## have let write, over `elapsedMillis`. The same formula the cadence
  ## case used to apply to the wall clock.
  int(elapsedMillis / float(cadenceMillis)) - defaultAmbientFlushSamples - 1

suite "ambient_load_attribution":

  headroomTest "foreign_cpu_pct tracks a known synthetic foreign load":
    let dir = scratchDir("cpu")
    defer: removeScratchRoot(dir)
    stopAmbientSampler()
    clearSelfReportedExecutions()
    let (store, _) = openSampledStore(dir, cadenceMillis)
    # Runs before the scratch removal above, so a fatal precondition below
    # never leaves the sampler writing into a directory being deleted.
    # `closePooledConnections` runs AFTER the sampler is stopped (not in
    # the `finally` below, which can fire while the sampler thread still
    # holds its connection busy): only then is the pool's one connection
    # to `dir` truly idle and visible to this close.
    defer:
      stopAmbientSampler()
      closePooledConnections()
    check ambientSamplerActive()
    # Sampling is gated on a live lease, and this block declared one. Every
    # row asserted below therefore describes an interval in which work was
    # live -- which is the only kind of interval this table is allowed to
    # hold a row for.
    check ambientLiveLeaseCount() == 1

    let cores = max(1, cpuinfo.countProcessors())
    var busyBefore = -1.0
    var spinners = 0
    var onWindows: seq[Window] = @[]
    var offWindows: seq[Window] = @[]
    var inRange = false
    var load = LoadGenerator()
    try:
      # INSTRUMENT RANGE, CHECKED AGAINST THE MEASUREMENT'S OWN BASELINE
      # AND NOT ONLY AGAINST A PROBE TAKEN BEFORE IT. The probe said 64.9%
      # once and the OFF windows then ran at 89.65%, where a known
      # 12-point load moved the host-wide figure by 6: the machine got
      # busy while the block was running. A block whose OFF baseline plus
      # the known load exceeds full scale was taken out of range and is
      # re-run rather than reported.
      #
      # The criterion looks at the OFF windows and the load, never at the
      # ON windows and never at the ratio. A sampler pinned at 100% is
      # never in range and fails through this; a sampler reporting 0 is
      # always in range and fails on the ratio.
      for attempt in 0 ..< blockAttempts:
        busyBefore = waitForHeadroom(45)
        check busyBefore >= 0.0
        if busyBefore > maxBusyForMeasurement:
          echo "  m11 cpu: HOST HAS NO CPU HEADROOM (",
            busyBefore.formatFloat(ffDecimal, 1), "% busy); this gate needs ",
            (100.0 - maxBusyForMeasurement).formatFloat(ffDecimal, 0),
            " points free to measure a load by its effect on a host-wide total"
          break
        spinners = spinnersForHeadroom(busyBefore, cores)
        onWindows = @[]
        offWindows = @[]
        load = startLoad(spinners)
        for _ in 0 ..< cpuCycles:
          load.burn(false)
          sleep(settleMillis)
          offWindows.add(observe(halfCycleMillis))
          load.burn(true)
          sleep(settleMillis)
          onWindows.add(observe(halfCycleMillis))
        load.burn(false)
        load.stopLoad()

        sleep(cadenceMillis * 2)
        let soFar = store.readAmbientSamples()
        let offSoFar = median(foreignCpu(inWindows(soFar, offWindows)))
        let knownSoFar = ownCpuPct(onWindows) - ownCpuPct(offWindows)
        inRange = offSoFar + knownSoFar <= fullScaleCeiling

        # THE ONLY REASON A BLOCK IS RE-RUN. There used to be a second one:
        # a cycle that caught no sample in one of its two windows
        # contributed no PAIR, and a shortfall of pairs re-ran the block and
        # then failed it. That was a property of where the sampler's ticks
        # happened to fall -- a host busy enough to stretch a tick past a
        # 700 ms window drops whole cycles -- and it said nothing whatever
        # about whether `foreign_cpu_pct` tracks the load. Verification
        # watched it go red at a paired ratio of 0.997 on a host at 67-73%
        # busy, with the property under test in perfect health.
        #
        # Nothing asserted below is paired any more, so there is nothing
        # left for a pair count to guard: the pooled estimator needs only
        # that ON rows and OFF rows exist, which is asserted directly and
        # in its own units.
        if inRange:
          break
        echo "  m11 cpu: block ", attempt, " OUT OF RANGE (off=",
          offSoFar.formatFloat(ffDecimal, 1), "% + known=",
          knownSoFar.formatFloat(ffDecimal, 1), "pp exceeds ",
          fullScaleCeiling.formatFloat(ffDecimal, 0), "%); re-running"
    finally:
      load.stopLoad()
      closePooledConnections()
    # Nothing below this line may run while a spinner is alive.
    check not load.running
    requireHeadroom(busyBefore)
    check inRange
    check onWindows.len == cpuCycles
    check offWindows.len == cpuCycles

    sleep(cadenceMillis * 3)
    stopAmbientSampler()
    check not ambientSamplerActive()
    let rows = store.readAmbientSamples()

    # The sampler ran on its cadence at all, and every tick that did not
    # turn into a row is accounted for rather than silently missing.
    check rows.len >= 40
    check ambientSamplesWritten() == int64(rows.len)
    check ambientSampleFailures() == 0
    check ambientSamplesDropped() == 0
    check ambientReadingsUnavailable() == 0
    # Every tick of the fixed cadence is accounted for: it produced a row,
    # or it saw a snapshot the kernel had not updated, or it saw a counter
    # go backwards, or its millisecond was already taken by a written
    # sample. The `+ 1` is the very first reading, which establishes the
    # baseline a rate is measured against and can be nothing else.
    #
    # The collision term is normally zero -- a 200 ms cadence does not put
    # two samples in one millisecond -- but it is a BUCKET and not an
    # exception: a colliding sample is dropped and counted rather than
    # re-timed, so it has to appear here or the identity would call an
    # honest drop a missing tick.
    check ambientSamplerTicks() ==
      ambientSamplesTaken() + ambientReadingsStale() +
      ambientReadingsDiscontinuous() + ambientReadingsUnavailable() +
      ambientSamplesCollided() + ambientTicksWithoutLease() + 1
    # And the lease was live for the whole block, so the gate's own bucket
    # is empty here rather than absorbing ticks the identity above would
    # otherwise have to account for.
    check ambientTicksWithoutLease() == 0

    # THE ONLY COVERAGE PRECONDITION THE POOLED ESTIMATOR HAS, and it is
    # stated in the units the estimator consumes: samples, not cycles. It
    # does not care which cycle a sample came from, so it has no way to
    # fail because the ticks fell awkwardly inside one.
    let onRows = inWindows(rows, onWindows)
    let offRows = inWindows(rows, offWindows)
    check onRows.len >= 14
    check offRows.len >= 14

    let onMedian = median(foreignCpu(onRows))
    let offMedian = median(foreignCpu(offRows))
    let known = ownCpuPct(onWindows) - ownCpuPct(offWindows)
    let measured = onMedian - offMedian
    let ratio = measured / known

    # The synthetic load really was synthetic, really ran, and really was
    # large enough to see past the machine's own noise.
    check known >= 8.0
    check known <= 60.0
    # And the machine had room for it, so the host-wide figure was not
    # pinned at full scale while it ran.
    check onMedian < 99.0

    # COMPUTED AND PRINTED, NOT ASSERTED. The paired estimator and the
    # per-cycle count are the two figures somebody debugging a red run
    # wants first, and both are better statistics than the pooled one they
    # sit beside. Neither is a gate here, because each can be destroyed by
    # where a tick happened to fall rather than by anything about
    # attribution: a paired median over three surviving pairs is noise, and
    # a rank over cycles starts breaking down around 60% busy while
    # `maxBusyForMeasurement` does not refuse until 70%. Both are asserted
    # EXACTLY, over scripted readings, in
    # `t_observation_store_ambient_attribution`.
    var paired: seq[float] = @[]
    for i in 0 ..< cpuCycles:
      let on = inWindows(rows, [onWindows[i]])
      let off = inWindows(rows, [offWindows[i]])
      if on.len > 0 and off.len > 0:
        paired.add(median(foreignCpu(on)) - median(foreignCpu(off)))
    let pairedRatio =
      if paired.len > 0: median(paired) / known else: 0.0
    var carrying = 0
    for delta in paired:
      if delta > known * 0.3:
        carrying += 1

    echo "  m11 cpu paired: median=", median(paired).formatFloat(ffDecimal, 2),
      "pp ratio=", pairedRatio.formatFloat(ffDecimal, 3),
      " pairs=", paired.len, " carrying=", carrying, " (reported, not gated)"
    echo "  m11 cpu pooled: spinners=", spinners, " busyBefore=",
      busyBefore.formatFloat(ffDecimal, 1),
      "% off=", offMedian.formatFloat(ffDecimal, 2),
      "% on=", onMedian.formatFloat(ffDecimal, 2),
      "% measured=", measured.formatFloat(ffDecimal, 2),
      "pp known=", known.formatFloat(ffDecimal, 2),
      "pp ratio=", ratio.formatFloat(ffDecimal, 3),
      " samples=", offRows.len, "/", onRows.len

    # THE ONE HOST-MEASURED ASSERTION IN THIS ARM, and the only claim a
    # real machine can support: a real kernel counter MOVED when a real
    # load ran. It is a DIFFERENCE, so it fails on a quiet host exactly as
    # loudly as on a busy one -- a column reporting zero, or the host
    # total, or any other value that does not move with the load, yields a
    # ratio of zero and fails here. How CLOSELY it moved is not asserted
    # here and cannot be: see the band's own note above.
    check ratio > pooledBandLow
    check ratio < pooledBandHigh

    # NO WRITTEN SAMPLE MAY CLAIM AN IDLE MACHINE WHILE THE LOAD IS
    # BURNING. macOS updates the mach tick counters on its own schedule,
    # and a byte-identical snapshot divided by itself is 0.0 -- which lands
    # in the column as "idle" rather than as "not measured". Before
    # `classifyReadings` existed, 12% of samples read exactly 0.0 under
    # this very load.
    for row in onRows:
      check row.cpuBusyPct > 0.0
      check row.foreignCpuPct > 0.0

    # Sanity on the rest of the row: the sampler fills in the whole table,
    # not one column of it.
    var previousAt = 0'i64
    for row in rows:
      check row.sampledAtUnixMillis > previousAt
      previousAt = row.sampledAtUnixMillis
      check row.cpuBusyPct >= 0.0
      check row.cpuBusyPct <= 100.0
      check row.memAvailableBytes > 0
      check row.loadAvg1m > 0.0
      check row.swapInRate >= 0.0
      check row.foreignCpuPct >= 0.0
      check row.foreignRssBytes >= 0
      check row.ioQueueDepth == ioQueueDepthUnmeasured or
        row.ioQueueDepth >= 0.0

  test "foreign_rss_bytes tracks a known synthetic memory load":
    let dir = scratchDir("mem")
    defer: removeScratchRoot(dir)
    stopAmbientSampler()
    clearSelfReportedExecutions()
    let (store, _) = openSampledStore(dir, cadenceMillis)

    const knownBytes = 4'i64 * 1024 * 1024 * 1024
    const memoryCycles = 9
      ## Enough that a MEDIAN over cycles survives two bad ones. Resident
      ## memory on this machine moves by gigabytes on its own -- a Time
      ## Machine pass released 3.4 GB inside one measurement while this was
      ## being written, inverting it outright -- and the only defence
      ## against drift that large is the same one the CPU arm uses: many
      ## short cycles and a statistic that ignores outliers.
    const unmapSettleMillis = 900
      ## Longer than the toggle settle used for CPU, and measured rather
      ## than guessed: with 250 ms the empty windows after the first cycle
      ## still counted pages the kernel had not finished reclaiming, and
      ## the arm read a systematic two thirds of the known load.

    var emptyWindows: seq[Window] = @[]
    var fullWindows: seq[Window] = @[]
    var memory = MemoryLoad()
    try:
      for _ in 0 ..< memoryCycles:
        emptyWindows.add(observe(800))
        memory = takeMemory(int(knownBytes))
        sleep(settleMillis)
        fullWindows.add(observe(800))
        # Asserted while the allocation is STILL MAPPED: releasing it
        # before the window closed would make the measurement about
        # nothing.
        check memory.base != nil
        memory.release()
        sleep(unmapSettleMillis)
    finally:
      memory.release()
      closePooledConnections()

    sleep(cadenceMillis * 3)
    stopAmbientSampler()
    let rows = store.readAmbientSamples()

    let emptyRows = inWindows(rows, emptyWindows)
    let fullRows = inWindows(rows, fullWindows)
    # Keep the evidence even on a successful run. Counts alone cannot tell
    # whether a missed window came from host-counter reads, store publication
    # or timestamp selection. This observes the real sampler and changes no
    # allocation, duration, cadence, estimator or acceptance threshold.
    let timing = ambientSamplerTiming()
    echo "  m11 mem sampler: cadenceMs=", cadenceMillis,
      " ticks=", ambientSamplerTicks(), " taken=", ambientSamplesTaken(),
      " written=", ambientSamplesWritten(), " stale=", ambientReadingsStale(),
      " discontinuous=", ambientReadingsDiscontinuous(),
      " unavailable=", ambientReadingsUnavailable(),
      " collided=", ambientSamplesCollided(), " dropped=",
          ambientSamplesDropped(),
      " failures=", ambientSampleFailures(), " withoutLease=",
          ambientTicksWithoutLease()
    echo "  m11 mem timing: hostReads=", timing.hostReads,
      " hostReadTotalNs=", timing.hostReadNanos,
      " hostReadMaxNs=", timing.maxHostReadNanos,
      " flushes=", timing.flushes, " flushTotalNs=", timing.flushNanos,
      " flushMaxNs=", timing.maxFlushNanos
    check timing.hostReads == ambientSamplerTicks()
    check timing.hostReadNanos >= timing.maxHostReadNanos
    check timing.maxHostReadNanos > 0
    check timing.flushes > 0
    check timing.flushNanos >= timing.maxFlushNanos
    check timing.maxFlushNanos > 0
    for i in 0 ..< memoryCycles:
      echo "  m11 mem window: cycle=", i,
        " emptyMs=", emptyWindows[i].fromMillis, "..", emptyWindows[i].toMillis,
        " fullMs=", fullWindows[i].fromMillis, "..", fullWindows[i].toMillis,
        " rows=", inWindows(rows, [emptyWindows[i]]).len, "/",
        inWindows(rows, [fullWindows[i]]).len
    for row in rows:
      echo "  m11 mem sample: atMs=", row.sampledAtUnixMillis,
        " foreignRssBytes=", row.foreignRssBytes
    check emptyRows.len >= 9
    check fullRows.len >= 9

    # PAIRED, cycle by cycle, unlike the CPU arm, and the reason is a
    # measurement rather than a preference. Resident memory on this machine
    # moves by GIGABYTES on its own -- a Time Machine pass released 3.4 GB
    # inside one measurement while this was being written -- so a pooled
    # comparison across a run that lasts half a minute carries that drift
    # into the answer, where the CPU arm's background merely wanders a few
    # points. The pooled figure is computed and printed below beside the
    # paired one so the two can be compared on any host this runs on.
    #
    # The pair count below is therefore a genuine PRECONDITION of the
    # estimator that follows, and not a second opinion about coverage: a
    # median over three surviving pairs is noise. It is much harder to trip
    # than the CPU arm's was -- the windows here are 800 ms against 700,
    # there are nine cycles against fourteen, and a cycle is only lost if
    # an entire window caught no sample at all.
    #
    # STATED AS WHAT THE MEDIAN NEEDS, WHICH IS A MAJORITY. It used to read
    # `>= memoryCycles - 2`: seven of nine, against an observed minimum of
    # eight, so it sat one cycle above what the machine delivers. Seven is
    # not a property of a median -- nothing about the statistic changes
    # between six pairs and seven -- it was a coverage assertion in a
    # precondition's clothing, and it would have gone red for the same
    # reason the CPU arm's pair count did: where a tick happened to fall.
    # A MAJORITY of the cycles is the real requirement, because it is what
    # stops the median being taken over a handful of survivors, and it
    # leaves three cycles of room instead of one.
    var paired: seq[float] = @[]
    var positive = 0
    for i in 0 ..< memoryCycles:
      let empty = inWindows(rows, [emptyWindows[i]])
      let full = inWindows(rows, [fullWindows[i]])
      if empty.len == 0 or full.len == 0:
        continue
      let delta = median(foreignRss(full)) - median(foreignRss(empty))
      paired.add(delta)
      if delta > float(knownBytes) * 0.3:
        positive += 1
    check paired.len * 2 > memoryCycles

    let measured = median(paired)
    let pooled = median(foreignRss(fullRows)) - median(foreignRss(emptyRows))
    echo "  m11 mem: measured=", (measured / 1e9).formatFloat(ffDecimal, 3),
      "GB known=", (float(knownBytes) / 1e9).formatFloat(ffDecimal, 3),
      "GB ratio=", (measured / float(knownBytes)).formatFloat(ffDecimal, 3),
      " pooledRatio=", (pooled / float(knownBytes)).formatFloat(ffDecimal, 3),
      " cycles=", positive, "/", paired.len,
          " above 0.3x (reported, not gated)",
      " samples=", emptyRows.len, "/", fullRows.len
    # THE ONE HOST-MEASURED ASSERTION IN THIS ARM, and -- like the CPU
    # arm's -- a claim about LIVENESS and not about tracking: a real kernel
    # counter MOVED when four real gibibytes were touched. Wider than the
    # CPU arm on purpose, because the host-wide figure counts the page
    # cache and every other process's pages in the same number, so it is
    # not a measurement of the allocation and must not be read as one.
    #
    # By how much it moved is asserted BYTE FOR BYTE over scripted
    # readings in `t_observation_store_ambient_attribution`, which is also
    # where the per-cycle count went. That count is still computed and
    # printed above; it is no longer a gate, for the same reason the CPU
    # arm's is not -- it can be destroyed by where a tick fell rather than
    # by anything about attribution.
    #
    # The floor moved from a half to a quarter when the tracking claim did.
    # Both ends carry their measurements in their own declarations above;
    # the short version is that the half was clearing the worst observed
    # run by 3.4%, and a column that under-reports by a fifth reads 0.800
    # and was never going to be caught here in any case.
    check measured > float(knownBytes) * memoryLivenessFloor
    check measured < float(knownBytes) * memoryCeilingFactor

    # Nothing was attributed to RunQuota: no client reported anything, so
    # the whole of the machine's resident memory is foreign.
    for row in fullRows:
      check row.selfRssBytes == 0
      check row.foreignRssBytes > 0
    closePooledConnections()

  headroomTest "self is what admitted executions reported, foreign is the rest":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # The gate's "alongside a known set of RunQuota-admitted executions".
    # The leases are real, granted by a real daemon over a real socket;
    # the figures attached to them are DECLARED, which is exactly how a
    # client reports its own execution and exactly what makes the
    # assertion falsifiable: no measurement produces 7.5 and 2.25.
    let dir = scratchDir("self")
    let endpointPolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(dir))
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    setFilePermissions(dir, endpointDirectoryPermissions())
    defer: removeScratchRoot(dir)
    let socketPath = dir / "d.sock"
    let daemonBinary = daemonPath()
    check fileExists(daemonBinary)
    putEnv("RUNQUOTA_SOCKET", socketPath)

    stopAmbientSampler()
    clearSelfReportedExecutions()

    # The daemon here is a lease authority only: its own observation store
    # is deliberately not enabled, so the sampler in this process is the
    # only writer and the rows are unambiguous.
    let daemon = startProcess(daemonBinary,
      # `--no-write-stats` says "not enabled" explicitly, whatever the
        # default: a capturing daemon here would open the HOST-WIDE store.
      args = @["--socket", socketPath, "--cpu-milli", "64000",
               "--memory-bytes", "68719476736", "--no-write-stats"] &
             pinnedCpuPressureArgs(dir),
      options = {poStdErrToStdOut})
    var load = LoadGenerator()
    try:
      # Readiness is a successful CONNECT, not the presence of the socket
      # file: `fileExists` tests for a REGULAR file and a Unix-domain
      # socket is not one, so a check written that way is false forever
      # and waits out its whole timeout while the daemon is already
      # serving.
      var ready = false
      for _ in 0 ..< 200:
        try:
          var probe = connectDefault()
          probe.close()
          ready = true
          break
        except CatchableError:
          sleep(25)
      check ready

      let (store, _) = openSampledStore(dir, cadenceMillis)

      var client = connectDefault()
      var session = client.registerSession("m11-ambient", "0.1.0")
      const declared = [
        (cpu: 7.5, rss: 3_000_000_000'i64),
        (cpu: 2.25, rss: 1_000_000_000'i64),
        (cpu: 0.25, rss: 500_000_000'i64)]
      const declaredCpu = 7.5 + 2.25 + 0.25
      const declaredRss = 4_500_000_000'i64
      let hostMemoryBytes = readHostLoad().memTotalBytes
      # Never `unittest.require` inside this `try`: its `quit(1)` skips the
      # `finally` below and leaves the private daemon running.
      requireUnwinding hostMemoryBytes > 0,
        "host memory total unreadable: " & $hostMemoryBytes

      var leases: seq[RunQuotaLease] = @[]
      for i, figures in declared:
        var lease = session.requestLease(resourceRequest(
          "m11-exec-" & $i, milliCpu(1000),
          bytes(256'u64 * 1024'u64 * 1024'u64)))
        check lease.active
        # Admitted by RunQuota, and now reporting its own figures -- the
        # same intake the socket write path feeds.
        reportSelfExecution("lease-" & $lease.id.value, figures.cpu,
          figures.rss)
        leases.add(lease)
      check leases.len == declared.len
      check liveSelfReports().len == declared.len

      # Under a real load, in this very process. A sampler that inspected
      # the process tree it runs in would fold the spinners' CPU into
      # `self`; the assertions below pin `self` to the declared sum to the
      # bit, so it cannot.
      let cores = max(1, cpuinfo.countProcessors())
      let busyNow = waitForHeadroom(30)
      check busyNow >= 0.0
      # A skip, and unwinding: the `finally` below still stops the daemon.
      requireHeadroom(busyNow)
      # THE LOAD IS SIZED FOR WHAT THIS CASE NEEDS, which is to be larger
      # than everything the admitted executions declared -- so that `self`
      # staying at the declared figure is a statement about attribution
      # rather than about there being nothing to attribute. It used to be
      # sized by `spinnersForHeadroom` alone, which serves the tracking
      # case (keep the host off full scale) and knows nothing of
      # `declaredCpu`: on a 32-core host already 63% busy it started five
      # spinners, the other work on the machine held each to 0.59 of a
      # core, and the load reached 9.23% of the machine against a declared
      # 10.0 -- a precondition that failed and was reported as an
      # attribution assertion.
      #
      # So the floor is twice the declared share, in whole cores. The
      # ceiling stays `spinnersForHeadroom`'s half of the machine, and not
      # for the tracking case's reason: the sampler under test is a thread
      # of THIS process, competing with the spinners, and a load sized to
      # saturate the host starves it -- tried, at 28 spinners on 32 CPUs,
      # it wrote two rows in a 2.5 s window. What the host's other work
      # takes is not constant either, so a window whose load did not clear
      # the declared figure is observed again, with the same load, a
      # bounded number of times, the way the tracking case re-runs a block
      # whose baseline was out of range.
      let spinners = min(max(2, cores div 2), max(
        spinnersForHeadroom(busyNow, cores),
        int(ceil(2.0 * declaredCpu / 100.0 * float(cores)))))
      load = startLoad(spinners)
      load.burn(true)
      sleep(settleMillis)
      var reporting: Window
      var ownCpu = 0.0
      var attempts = 0
      while true:
        inc attempts
        reporting = observe(2500)
        ownCpu = ownCpuPct([reporting])
        if ownCpu > declaredCpu or attempts >= blockAttempts:
          break
      echo "  m11 self: spinners=", spinners, " busyBefore=",
        formatFloat(busyNow, ffDecimal, 1), "% own=",
        formatFloat(ownCpu, ffDecimal, 2), "% declared=", declaredCpu,
        "% attempts=", attempts
      if not (ownCpu > declaredCpu):
        # A PRECONDITION, AND IT SAYS SO. The machine would not give this
        # process more than the executions declared, so nothing below can
        # tell attribution from an absence of load. That is a failure --
        # the case was not evaluated -- but not the failure of the
        # assertion it would otherwise have been mistaken for. Fatal: the
        # rows below describe an invalid measurement and are not evaluated.
        requireUnwinding false,
          "PRECONDITION NOT MET: the synthetic load reached " &
          formatFloat(ownCpu, ffDecimal, 2) & "% of the machine with " &
          $spinners & " spinners on " & $cores & " logical CPUs (host " &
          formatFloat(busyNow, ffDecimal, 1) & "% busy before), after " &
          $attempts & " attempts; it must exceed the " & $declaredCpu &
          "% the admitted executions declared"

      # Now the clamp, under real conditions rather than constructed ones:
      # one admitted execution reports more CPU and more memory than the
      # whole machine has, which is what a lagging report looks like.
      reportSelfExecution("lease-runaway", 400.0, 512_000_000_000'i64)
      sleep(settleMillis)
      let clamped = observe(2500)
      endSelfReportedExecution("lease-runaway")

      load.stopLoad()
      check not load.running

      for lease in leases.mitems:
        lease.release()
        endSelfReportedExecution("lease-" & $lease.id.value)
      check liveSelfReports().len == 0
      sleep(settleMillis)
      let released = observe(2500)

      session.closeSession()
      client.close()

      sleep(cadenceMillis * 3)
      stopAmbientSampler()
      let rows = store.readAmbientSamples()

      let reportingRows = inWindows(rows, [reporting])
      let clampedRows = inWindows(rows, [clamped])
      let releasedRows = inWindows(rows, [released])
      check reportingRows.len >= 3
      check clampedRows.len >= 3
      check releasedRows.len >= 3

      for row in reportingRows:
        # EXACTLY the declared sum. Not "about", not "at least".
        check row.selfCpuPct == declaredCpu
        check row.selfRssBytes == declaredRss
        # And foreign is the residual of a REAL host total against it, so
        # the subtraction is not vacuous: the machine was busy.
        check row.cpuBusyPct > declaredCpu
        check row.foreignCpuPct == row.cpuBusyPct - declaredCpu
        check row.foreignCpuPct > 0.0
        # A quiet host can use less than the declared 4.5 GB. That is a valid
        # zero residual, covered by the same clamp as the runaway arm. Assert
        # the exact subtraction instead of assuming a host baseline. The
        # preceding memory-load test supplies the real positive control.
        check row.foreignRssBytes == max(0'i64,
          hostMemoryBytes - row.memAvailableBytes - declaredRss)

      for row in clampedRows:
        checkpoint("clamp sample=" & $row.sampledAtUnixMillis &
          " window=" & $clamped.fromMillis & ".." & $clamped.toMillis &
          " selfCpu=" & $row.selfCpuPct & " selfRss=" & $row.selfRssBytes)
        check row.selfCpuPct == declaredCpu + 400.0
        check row.selfRssBytes == declaredRss + 512_000_000_000'i64
        # Clamped at zero rather than allowed to go negative.
        check row.foreignCpuPct == 0.0
        check row.foreignRssBytes == 0'i64

      for row in releasedRows:
        # The live set emptied with the leases, so the host's whole load is
        # foreign again. Without this, a `self` that never decreased would
        # satisfy the clamp arm forever.
        check row.selfCpuPct == 0.0
        check row.selfRssBytes == 0'i64
        check row.foreignCpuPct == row.cpuBusyPct
        check row.foreignRssBytes > 0
    finally:
      load.stopLoad()
      stopAmbientSampler()
      clearSelfReportedExecutions()
      closePooledConnections()
      if daemon.running:
        daemon.terminate()
        discard daemon.waitForExit(5000)
      daemon.close()
    check not load.running

  test "the wall-clock cadence floor is skipped when the clocks disagree":
    # Job 153504389926 printed eligible=100 and 43 rows for this 10000 ms
    # window. eligible = elapsed/cadence - flush - 1, so 100 is 22200 ms of
    # wall and 39 (a quiet run of the same window) is 10000 ms of monotonic
    # time. 43 rows clear the monotonic floor (19) and miss the wall floor
    # (50). A window whose clocks agree is judged on that one figure. Ten
    # rows in the monotonic window still miss its floor.
    let wall = 22200.0
    let mono = 10000.0
    let reason = clockDisagreement(wall, mono)
    check reason.len > 0
    check "22200" in reason
    check "10000" in reason
    check "0.95..1.05" in reason
    check eligibleTicksOf(wall) == 100
    check eligibleTicksOf(mono) == 39
    check 43 >= eligibleTicksOf(mono) div cadenceLossAllowance
    check 43 < eligibleTicksOf(wall) div cadenceLossAllowance
    check 10 < eligibleTicksOf(mono) div cadenceLossAllowance
    check clockDisagreement(mono, mono) == ""
    check clockDisagreement(mono * clockBandLow, mono).len > 0
    check clockDisagreement(mono * clockBandHigh, mono).len > 0
    check clockDisagreement(0.0, mono) == ""

  test "a real daemon samples on a fixed cadence, independent of executions":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let dir = scratchDir("dmn")
    let endpointPolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(dir))
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    setFilePermissions(dir, endpointDirectoryPermissions())
    defer: removeScratchRoot(dir)
    let socketPath = dir / "d.sock"
    let dbPath = dir / "observations.sqlite"
    let daemonBinary = daemonPath()
    check fileExists(daemonBinary)
    stopAmbientSampler()

    putEnv("RUNQUOTA_SOCKET", socketPath)

    # Taken BEFORE the process exists, so the sampler inside it cannot have
    # ticked before this instant. The row ceiling below is this monotonic
    # interval: a sampler cannot have ticked more often than its cadence
    # allows in the time the guest was running.
    let daemonStartedMono = getMonoTime()
    let daemon = startProcess(daemonBinary,
      args = @["--socket", socketPath, "--observation-db", dbPath,
               "--host-identity-file", dir / "host-id",
               # Capture is named explicitly (on by default; this
                 # test does not lean on the default); this test reads what it records.
      "--measurement", "capture=on",
      "--ambient-sample-interval-millis", $cadenceMillis] &
             pinnedCpuPressureArgs(dir),
      options = {poStdErrToStdOut})
    var startupLines: seq[string] = @[]
    var rowsWhileRunning: seq[AmbientSampleRow] = @[]
    var ticksPossible = 0
    var eligibleTicks = 0
    var wallEligible = 0
    var clocks = ""
    # The in-flight figures this test's client declares about its own lease
    # (over the socket write path). Held as constants so the daemon's
    # `self_*` can be asserted to
    # the bit rather than inside a band.
    const
      reportedCpuMilliPct = 7_250'u32 # 7.25% of the whole host
      reportedRssBytes = 3_500_000_000'u64
    let reportedCpuPct = observedCpuPct(reportedCpuMilliPct)
    var reportedAt = 0'i64
    try:
      # Exactly the three lines the daemon prints when a store path was
      # given, and then it goes quiet.
      for _ in 0 ..< 3:
        startupLines.add(daemon.outputStream.readLine())
      check startupLines[1].contains("capture enabled")
      check startupLines[2].contains(
        "ambient sampling every " & $cadenceMillis & "ms")

      # ONE LEASE IS HELD FOR THE WHOLE WINDOW, AND NOTHING ELSE HAPPENS.
      # Sampling is gated on a live lease, so a lease has to exist; the
      # property under test is that the cadence is independent of execution
      # BOUNDARIES, and it is asserted below against a window in which not
      # one execution begins or ends -- `executions` stays empty because
      # the lease is never released, and the daemon is asked for nothing
      # else for the whole of `cadenceWindowMillis`. The gate itself, in
      # both directions, is the test after this one.
      var client = connectDefault()
      var session = client.registerSession("m11-cadence", "0.1.0")
      var lease = session.requestLease(resourceRequest(
        "m11-cadence-exec", milliCpu(1000),
        bytes(256'u64 * 1024'u64 * 1024'u64)))
      check lease.active
      # Taken AFTER the grant returned, so the daemon granted it no later
      # than this: a budget measured from here can only be an undercount.
      # Both clocks, so a wall jump during the window is visible beside
      # the monotonic time the sampler was actually running.
      let leaseGrantedAt = epochTime()
      let leaseGrantedMono = getMonoTime()

      # THE SOCKET WRITE PATH CLOSES THE ATTRIBUTION DEFERRAL, AND THIS IS
      # WHERE IT SHOWS.
      #
      # The attribution work recorded that nothing fed `self_*` in production, because RQSP
      # carried no in-flight client figures: a live daemon therefore wrote
      # `self_* = 0` and attributed every execution it had itself admitted
      # to `foreign`. This test asserted that zero, on purpose, so the gap
      # stayed visible in the suite. The protocol carries the figures now,
      # so the assertion below is its opposite.
      #
      # The figures are DECLARED CONSTANTS rather than a measurement of
      # anything, and that is what makes the assertion exact: the daemon
      # must write back the sum of what it was told, to the bit, and any
      # implementation that derives `self` from a measurement of its own
      # (a process-tree walk, the lease reservation) writes something else.
      reportedAt = unixMillisNow()
      lease.reportObservation(reportedCpuMilliPct, reportedRssBytes,
        uint64(reportedAt))

      sleep(cadenceWindowMillis)
      # THE BUDGET, MEASURED, over the interval rows could come from. A tick
      # writes a row only if a lease was live across the interval it
      # measures, so nothing before `leaseGrantedAt` counts; a row is
      # visible only once its batch has flushed, so nothing after this
      # instant counts either. Between the two the cadence fired at least
      # `floor(D / cadenceMillis)` times. Of those, up to
      # `defaultAmbientFlushSamples` may not be on disk yet: the ones in the
      # batch that has not closed -- batches are counted from the sampler's
      # own start, not from the grant, so it is anywhere in its fill -- or,
      # at the instant one does close, the whole batch whose write is still
      # in flight. One more is the baseline, if the grant came before the
      # sampler's first tick. What is left is what the window really
      # offered: 39 for a window of exactly `cadenceWindowMillis`.
      #
      # IT USED TO BE MEASURED FROM THE PROCESS'S CREATION, and that mixed
      # two origins: `4 * defaultAmbientFlushSamples` was the closed ticks
      # of the window that starts at the GRANT, and the time from
      # `daemonStartedAt` to the grant was then subtracted from it as if the
      # window had started at the process. The longer the daemon took to
      # start and grant, the smaller the budget, and past 7.8 seconds it
      # went negative -- `eligible=-22` after a twelve-second start on a
      # loaded host, a figure no sampler could be held to or measured by.
      #
      # THE FIGURE USED IS MONOTONIC. The sampler's waits advance with the
      # guest. A wall clock that jumps while the guest is stopped counts
      # ticks the sampler was never running to write, and a floor taken
      # from it fails a sampler that kept its cadence (recorded: wall
      # eligible 100, 43 rows, monotonic eligible 39).
      let storeReadAt = epochTime()
      let storeReadMono = getMonoTime()
      let wallMillis = (storeReadAt - leaseGrantedAt) * 1000.0
      let monoMillis = float((storeReadMono - leaseGrantedMono).inMilliseconds)
      eligibleTicks = eligibleTicksOf(monoMillis)
      wallEligible = eligibleTicksOf(wallMillis)
      clocks = clockDisagreement(wallMillis, monoMillis)
      let store = openObservationStore(dbPath)
      check store.captureEnabled
      rowsWhileRunning = store.readAmbientSamples()
      # How many times the fixed cadence COULD have fired since the process
      # was created, in monotonic time. Each iteration of the sampler loop
      # sleeps a whole cadence before it reads anything, so this is an
      # upper bound and not an estimate; it is read after the rows so that
      # it can only be generous.
      ticksPossible = int(float(
        (storeReadMono - daemonStartedMono).inMilliseconds) /
        float(cadenceMillis))
      check store.readExecutions().len == 0
      # One `runs` row, written at session registration. It is the only
      # thing the spine learned in this window.
      check store.readRuns().len == 1

      lease.release()
      session.closeSession()
      client.close()
    finally:
      if daemon.running:
        daemon.terminate()
        discard daemon.waitForExit(5000)
      closePooledConnections()
      daemon.close()

    # EVERY BOUND HERE IS DERIVED, none is a guess about the wall clock.
    #
    # The floor is a fraction of `eligibleTicks` -- the ticks whose batch
    # had certainly closed and which a live lease could have let write --
    # and that budget is MEASURED on this run rather than assumed. Half of
    # it may go missing.
    #
    # Beside it, and not the same statement: more rows than one batch
    # holds. That is what makes the count say "the cadence is a cadence",
    # because a single flush is exactly what a shutdown does and any floor
    # at or below `defaultAmbientFlushSamples` is satisfied by one.
    #
    # The ceiling is the number of times the configured cadence could have
    # fired at all, in monotonic time. A sampler that ignored its interval
    # and spun exceeds it; the previous ceiling of twenty was a wall-clock
    # guess that would simply have been wrong at this window length.
    #
    # `eligibleTicks` is that monotonic budget. The floor and the
    # more-than-one-batch check are judged against it, including when the
    # wall clock disagrees: a sampler that did not keep its cadence in
    # running time still fails. The skip names the wall floor that was
    # not judged.
    echo "  m11 cadence: rows=", rowsWhileRunning.len,
      " eligible=", eligibleTicks,
      " wallEligible=", wallEligible,
      " floor=", max(eligibleTicks div cadenceLossAllowance,
        defaultAmbientFlushSamples + 1),
      " ticksPossible=", ticksPossible,
      " window=", cadenceWindowMillis, "ms"
    check eligibleTicks > defaultAmbientFlushSamples
    check rowsWhileRunning.len >= eligibleTicks div cadenceLossAllowance
    check rowsWhileRunning.len > defaultAmbientFlushSamples
    if clocks.len > 0:
      echo "SKIPPED the wall-clock cadence floor: ", clocks,
        " (wall eligible ", wallEligible,
        ", monotonic eligible ", eligibleTicks, ")"
    check rowsWhileRunning.len <= ticksPossible
    let hostIds = block:
      var ids: seq[string] = @[]
      for row in rowsWhileRunning:
        if row.hostId notin ids:
          ids.add(row.hostId)
      ids
    check hostIds.len == 1
    check isOpaqueId(hostIds[0], "host-")
    check readFile(dir / "host-id").strip() == hostIds[0]

    var previousAt = 0'i64
    var gaps: seq[float] = @[]
    # Rows are split at the instant the client's report was SENT, and the
    # two halves carry opposite assertions.
    #
    # THE SPLIT IS NOT A HEDGE, it is the only honest way to state this: a
    # sampler tick can fall between the lease being granted and the report
    # arriving, and such a row has genuinely never been told anything. The
    # ORIGINAL attribution assertion is what governs it, unchanged. Everything from
    # a full cadence after the report onwards has been told, and must show
    # it. `reportedAt + cadenceMillis` skips the one tick that may have
    # been in flight across the send.
    #
    # AND THE "BEFORE" HALF IS A TOLERANCE, NOT AN ASSERTED HALF. The
    # report is sent before the first eligible tick, so in practice it is
    # EMPTY -- every observed run reports `before=0`. It is kept because
    # a slower host could land a tick there and that row would be
    # legitimately untold, not because it proves anything. Nothing here
    # relies on it, and the attribution property it used to carry -- that a lease
    # RESERVATION never becomes a measurement -- is carried instead by the
    # exact equality in the "after" half below: `self` must be the sum of
    # what was DECLARED to the bit, so a daemon that added the lease's
    # requested 1000 milli-CPU / 256 MiB to it fails there. That is the
    # mutation this split was checked against, and where it fails.
    var rowsBeforeReport = 0
    var rowsAfterReport = 0
    for row in rowsWhileRunning:
      check row.sampledAtUnixMillis > previousAt
      if previousAt > 0:
        gaps.add(float(row.sampledAtUnixMillis - previousAt))
      previousAt = row.sampledAtUnixMillis
      check row.memAvailableBytes > 0
      if row.sampledAtUnixMillis <= reportedAt:
        # Nothing had reached the self columns yet, so everything the
        # machine did is foreign. A lease RESERVATION is not a measurement
        # and must not become one: the lease was granted before this row
        # and its requested 1000 milli-CPU / 256 MiB appear nowhere.
        inc rowsBeforeReport
        check row.selfCpuPct == 0.0
        check row.selfRssBytes == 0
        check row.foreignCpuPct == row.cpuBusyPct
      elif row.sampledAtUnixMillis > reportedAt + cadenceMillis:
        # The protocol carries in-flight client figures, so `self_*`
        # is the sum of what clients declared -- exactly, and nothing else.
        inc rowsAfterReport
        check row.selfCpuPct == reportedCpuPct
        check row.selfRssBytes == int64(reportedRssBytes)
        check row.foreignCpuPct == max(0.0, row.cpuBusyPct - reportedCpuPct)
    # NON-VACUITY, and it is the whole reason the split is safe to make.
    # "Every row after the report shows the declared figures" is trivially
    # true of an empty set, and an empty set is exactly what a daemon that
    # silently dropped the report would produce. The "after" half is
    # therefore REQUIRED non-empty; the "before" half is not, for the
    # reason given above, and claiming both were would be a claim this
    # test does not make.
    echo "  m13 self columns: before=", rowsBeforeReport,
      " after=", rowsAfterReport, " of ", rowsWhileRunning.len
    check rowsAfterReport > 0
    # And the split loses AT MOST ONE ROW -- the single tick that may have
    # been in flight while the report crossed the socket. A wider hole
    # would mean rows escaping both assertions, which is how a split like
    # this quietly becomes a way of not asserting anything.
    check rowsWhileRunning.len - rowsBeforeReport - rowsAfterReport <= 1
    # A FIXED cadence: the median gap is the configured interval, not a
    # burst at shutdown and not a function of anything the daemon was asked
    # to do.
    #
    # The gap count is an INVARIANT of the walk above -- one gap between
    # each adjacent pair -- and not a second opinion about how many rows
    # there were. It used to read `>= 4`, which restates
    # `rowsWhileRunning.len >= 5` in different units and made one shortfall
    # report itself as two independent failures. Stated as the invariant it
    # instead catches a row whose instant is not a real one: `previousAt`
    # only starts a gap once it has seen a positive timestamp, so a zero or
    # negative `sampled_at` anywhere in the run drops a gap and shows up
    # here.
    check gaps.len == rowsWhileRunning.len - 1
    # The median gap is the sampler's own spacing. One wall jump between
    # two rows does not move the median of a window of them.
    let medianGap = median(gaps)
    check medianGap >= float(cadenceMillis) * 0.8
    check medianGap <= float(cadenceMillis) * 2.5

    # And the sampler stopped with the daemon.
    let settled = openObservationStore(dbPath).readAmbientSamples()
    sleep(cadenceMillis * 4)
    check openObservationStore(dbPath).readAmbientSamples().len == settled.len
    closePooledConnections(dbPath)

  test "an idle daemon writes NO ambient rows, a leased one writes rows":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # THE GATE, BOTH DIRECTIONS, AS AN A/B WITH ONE DIFFERENCE BETWEEN THE
    # ARMS. Two real daemons, same binary, same cadence, same wall-clock
    # window, same store shape. One is never asked for anything; the other
    # holds a single lease. If the idle arm writes nothing because of some
    # accident of flushing or timing rather than because of the gate, the
    # leased arm writes nothing either and the pair fails together --
    # which is what stops "no rows" from being satisfied by a sampler that
    # was simply never running.
    #
    # WHY THE GATE EXISTS: this is the only writer in the store unbounded
    # in TIME. A sample taken while no lease is live cannot be joined to
    # an execution, because there is no execution to join it to, so it is
    # a row no query can reach -- and at the default cadence there are
    # about 86,000 of them per host per day whether the machine is
    # building or asleep.
    let dir = scratchDir("gate")
    let endpointPolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(dir))
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    setFilePermissions(dir, endpointDirectoryPermissions())
    defer: removeScratchRoot(dir)
    stopAmbientSampler()

    let daemonBinary = daemonPath()
    check fileExists(daemonBinary)

    proc startGateDaemon(binary, root, tag: string):
        tuple[process: Process; db: string] =
      let socketPath = root / (tag & ".sock")
      let dbPath = root / (tag & ".sqlite")
      putEnv("RUNQUOTA_SOCKET", socketPath)
      let process = startProcess(binary,
        args = @["--socket", socketPath, "--observation-db", dbPath,
                 "--host-identity-file", root / "host-id",
                 # Capture is named explicitly (on by default; this
                   # test does not lean on the default); this test reads what it records.
        "--measurement", "capture=on",
        "--ambient-sample-interval-millis", $cadenceMillis] &
               pinnedCpuPressureArgs(root),
        options = {poStdErrToStdOut})
      # The three startup lines, so the daemon is past initialisation and
      # the sampler has been started before the window opens.
      discard readRequiredStartupLines(process, 3, "t_ambient_load_attribution")
      (process, dbPath)

    # -- ARM ONE: nothing is ever leased. -----------------------------------
    #
    # Long enough that an UNGATED sampler would have flushed at least once:
    # 4.5 s at a 200 ms cadence is 22 ticks and the sampler flushes every
    # ten, so a sampler writing unconditionally puts twenty rows on disk
    # inside this window. Measured against the ungated implementation it
    # put 20 there, and this assertion read "20 rows were written while no
    # lease was live".
    let (idleDaemon, idleDb) = startGateDaemon(daemonBinary, dir, "idle")
    var idleRows: seq[AmbientSampleRow] = @[]
    var idleRuns = 0
    try:
      sleep(4500)
      let store = openObservationStore(idleDb)
      check store.captureEnabled
      idleRows = store.readAmbientSamples()
      idleRuns = store.readRuns().len
    finally:
      if idleDaemon.running:
        idleDaemon.terminate()
        discard idleDaemon.waitForExit(5000)
      closePooledConnections()
      idleDaemon.close()

    # THE ASSERTION THAT MATTERS. Not "few rows", not "fewer rows": none.
    check idleRows.len == 0
    check idleRuns == 0
    # And nothing arrives after the daemon is gone either, so the zero is
    # not a queue that had yet to be flushed.
    sleep(cadenceMillis * 4)
    check openObservationStore(idleDb).readAmbientSamples().len == 0

    # -- ARM TWO: one live lease, and only that. ----------------------------
    let (leasedDaemon, leasedDb) = startGateDaemon(daemonBinary, dir, "leased")
    var leasedRows: seq[AmbientSampleRow] = @[]
    var afterRelease = 0
    var settledAfterRelease = 0
    try:
      var ready = false
      for _ in 0 ..< 200:
        try:
          var probe = connectDefault()
          probe.close()
          ready = true
          break
        except CatchableError:
          sleep(25)
      check ready

      var client = connectDefault()
      var session = client.registerSession("m11-gate", "0.1.0")
      var lease = session.requestLease(resourceRequest(
        "m11-gate-exec", milliCpu(1000),
        bytes(256'u64 * 1024'u64 * 1024'u64)))
      check lease.active

      sleep(4500)

      # THE OTHER EDGE. The lease goes away; sampling must stop again
      # rather than merely have started once. At most ONE further row may
      # appear -- the tick whose interval straddles the release, which did
      # contain live work -- and then nothing.
      #
      # THE BASELINE IS READ AT THE RELEASE, NOT BEFORE IT. Reading the
      # store opens it, which is several `sqlite3` spawns; on Windows that
      # can take long enough for further LIVE ticks to land between the read
      # and the release, and those would be counted as rows that appeared
      # "after release" although the lease was held for them. (Seen once: 11
      # against a bound of 10.)
      lease.release()
      leasedRows = openObservationStore(leasedDb).readAmbientSamples()
      session.closeSession()
      client.close()
      sleep(4000)
      afterRelease = openObservationStore(leasedDb).readAmbientSamples().len
      sleep(4000)
      settledAfterRelease =
        openObservationStore(leasedDb).readAmbientSamples().len
    finally:
      if leasedDaemon.running:
        leasedDaemon.terminate()
        discard leasedDaemon.waitForExit(5000)
      closePooledConnections()
      leasedDaemon.close()

    # THE CONTROL FOR ARM ONE. Same daemon, same cadence, same window; the
    # only difference is that a lease was live, and rows appear.
    check leasedRows.len >= 5

    # AND IT STOPPED AGAIN WITH THE LEASE. Eight further seconds is forty
    # more ticks; what may still appear is only what had already been
    # taken while the lease was live and not yet batched to disk (the
    # sampler writes every ten samples), plus at most the one tick whose
    # interval straddled the release. An ungated sampler adds a row for
    # nearly every one of those forty.
    check settledAfterRelease - leasedRows.len <= defaultAmbientFlushSamples
    check settledAfterRelease == afterRelease

    # The rows really are ambient rows about this machine, so "rows
    # appeared" is not satisfied by anything else landing in the table.
    for row in leasedRows:
      check isOpaqueId(row.hostId, "host-")
      check row.memAvailableBytes > 0
      check row.foreignCpuPct == row.cpuBusyPct
