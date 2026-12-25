## The learned width judges a run's free CPU at the BUSIEST ambient sample
## taken during it, not at the mean of them (`learned_width`,
## `finishFreeAboveGrant`).
##
## A run shows room left unused only if the CPU free to it stayed at least
## its grant plus one slot at every sample. A mean over the run hides a
## stretch in which other load took the CPU: the run may have peaked low
## exactly then.
##
## WHAT IS GUARDED, against the host's real ambient samples:
##
## * `peakHostCpuBusyPct` answers the largest busy share of the samples the
##   sampler took in the window, as written to the store, and how many there
##   were. Mutation: answering the mean.
## * `finishFreeAboveGrant` judges at that sample. The grant is chosen
##   between the CPU free at the busiest sample and the CPU free on the
##   mean, so the two rules disagree on it. Mutation: judging on
##   `meanHostCpuBusyPct` finds room.
##
## How it is driven: a daemon with capture on samples every 20 ms while a
## lease is live; the test keeps half the host's CPUs busy for part of the
## window, so the busiest sample stands above the mean (required, as the
## anti-vacuity guard: the host's own load could otherwise flatten them).
## Each stretch (quiet, burst, quiet) lasts its minimum AND until the
## sampler has written samples inside it. A tick writes a row only when the
## host's CPU counters moved (`rpStale` writes none), and macOS updates its
## mach counters on its own schedule: on a CI Mac a stretch of 400 ms can
## hold one row or none, where Linux holds twenty. A fixed window measured
## the kernel's update rate, not the rule.
## A host so loaded that less than a slot is free on the mean leaves no grant
## to choose, and the case is skipped with the figures, as is a 1-CPU host.
## The sampler is stopped before the judgement, so the samples in memory and
## in the store are the same set. The daemon is set up in the order `serve`
## uses (`t_lease_live_before_capture_is_sampled`). No mocks: the daemon's
## own procs, its real sampler and a real SQLite observation store.

import std/[atomics, cpuinfo, os, tables, tempfiles, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/learned_width
import runquota_observation_store
import runquota_persistence
import runquota_protocol

import ../../../tests/support/reasoned_skip

proc testConfig(root: string): DaemonConfig =
  DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(4000),
    memoryBytes: bytes(8_000_000_000'u64),
    ioSlots: 8'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.sqlite3",
    hostIdentityFilePath: root / "host-id",
    captureOn: true,
    ambientSampleIntervalMillis: 20)

var burstOn: Atomic[bool]
  ## Raised for the burst and lowered once it has been sampled; the
  ## spinners run while it is up.

proc spin() {.thread.} =
  var x = 0'u64
  while burstOn.load(moRelaxed):
    x = x * 6364136223846793005'u64 + 1'u64
  doAssert x != 42'u64

const StretchDeadlineMillis = 15_000
  ## How long one stretch may wait for the samples it needs. It bounds a
  ## wait, not the behaviour: the comparisons are made on whatever was
  ## sampled, and a sampler that writes nothing fails the stretch's
  ## `require` loudly once this passes.

proc holdStretch(name: string; openedAt: int64; minMillis, samples: int):
    int =
  ## Keep the current stretch going until it is at least ``minMillis`` long
  ## and the sampler has taken ``samples`` samples after ``openedAt``. The
  ## first sample after ``openedAt`` measures an interval that began before
  ## it, so a stretch that must be judged on its own (the burst, the quiet
  ## after it) asks for two: the second covers the stretch alone. Answers
  ## how many it took, which is fewer only once the deadline has passed.
  var taken = 0
  var pct = 0.0
  while true:
    let now = unixMillisNow()
    taken = meanHostCpuBusyPct(openedAt, now, pct)
    if (now - openedAt >= minMillis and taken >= samples) or
        now - openedAt >= StretchDeadlineMillis:
      break
    sleep(20)
  checkpoint name & ": " & $taken & " samples after " &
    $(unixMillisNow() - openedAt) & " ms"
  taken

suite "the learned width judges the busiest sample":
  test "a grant free on the mean but not at the busiest sample shows no room":
    let root = createTempDir("runquota-width-busiest", "")
    defer:
      try: removeDir(root) except CatchableError: discard
    var daemon = initDaemon(testConfig(root), deferCapture = true)
    let lease = LeaseRow(id: leaseId(1'u64),
      resources: resourceVector(milliCpu(1000), bytes(64'u64 shl 20)))
    daemon.applyLeaseResourceUsage(lease, add = true)
    var setup = openCapture(daemon.config, true, daemon.observationBootId)
    daemon.installCapture(move setup)
    var stopped = false
    defer:
      if not stopped:
        stopAmbientSampler()
        stopRetentionSweeper()
        stopObservationWriter()
      stopEstimateStore(daemon.estimateStore)
      closePooledConnections()
    require ambientSamplerActive()
    # THE WINDOW OPENS ONCE THE SAMPLER IS SAMPLING. Its first reading can
    # come late: on Windows the first performance-counter query takes most
    # of a second to open (`ambient`'s Windows reading), and on a loaded
    # host the first tick is up to the scheduler. A window opened before
    # then could miss the burst and leave the busiest sample equal to the
    # mean. Waiting for a first sample bounds a wait, not the behaviour:
    # the comparisons below are unchanged.
    const FirstSampleDeadlineMillis = 15_000
    let installedAt = unixMillisNow()
    var firstBusy = 0.0
    while meanHostCpuBusyPct(installedAt, unixMillisNow(), firstBusy) == 0 and
        unixMillisNow() - installedAt < FirstSampleDeadlineMillis:
      sleep(20)
    require meanHostCpuBusyPct(installedAt, unixMillisNow(), firstBusy) > 0

    let since = unixMillisNow()
    require holdStretch("quiet before", since, 400, 1) >= 1
    # Half the host's CPUs busy for at least 300 ms, between two quiet
    # stretches of at least 400 ms.
    let hostCpus = countProcessors()
    var spinners = newSeq[Thread[void]](max(1, hostCpus div 2))
    let burstAt = unixMillisNow()
    burstOn.store(true)
    for t in spinners.mitems:
      createThread(t, spin)
    var burstSamples = 0
    try:
      burstSamples = holdStretch("burst", burstAt, 300, 2)
    finally:
      burstOn.store(false)
      joinThreads(spinners)
    require burstSamples >= 2
    require holdStretch("quiet after", unixMillisNow(), 400, 2) >= 2
    let finishedAt = unixMillisNow()
    # Frozen: no sample is added to the window after this.
    stopAmbientSampler()
    stopRetentionSweeper()
    stopObservationWriter()
    stopped = true
    check ambientSamplesDropped() == 0

    var written: seq[float64]
    for row in daemon.observationStore.readAmbientSamples():
      if row.sampledAtUnixMillis > since and
          row.sampledAtUnixMillis <= finishedAt:
        written.add(row.cpuBusyPct)
    checkpoint "samples written in the window: " & $written.len
    require written.len >= 3
    var maxPct = 0.0
    var sum = 0.0
    for pct in written:
      maxPct = max(maxPct, pct)
      sum += pct
    let meanOfWritten = sum / float64(written.len)

    var peak = 0.0
    check peakHostCpuBusyPct(since, finishedAt, peak) == written.len
    check abs(peak - maxPct) < 1e-6
    var mean = 0.0
    check meanHostCpuBusyPct(since, finishedAt, mean) == written.len
    check abs(mean - meanOfWritten) < 1e-6
    checkpoint "busiest " & $maxPct & "%, mean " & $meanOfWritten & "%"

    # A finish whose own CPU is none, over exactly the window: the free
    # CPU is the host's idle share at the sample judged.
    let finish = LeaseFinishedMessage(finish: succeeded(),
      totals: FinishTotals(known: true,
        durationMillis: uint64(finishedAt - since)))
    let hostMilli = float64(hostCpus) * 1000.0
    let freeAtBusiest = hostMilli * (1.0 - maxPct / 100.0)
    let freeOnMean = hostMilli * (1.0 - meanOfWritten / 100.0)
    # ANTI-VACUITY: the two judgements must fall either side of a whole
    # milli-CPU grant above one slot, or no grant tells them apart. The
    # burst puts the busiest sample above the mean, so that fails only on
    # a host left with less than a slot free on the mean.
    if freeOnMean - float64(RoomMarginMilli) < 1.0:
      skipBecause("the host had less than one slot free on the mean (" &
        $freeOnMean & " milli-CPUs of " & $hostMilli & "), so no grant " &
        "can tell the busiest sample from the mean")
    else:
      let between = uint32(freeOnMean - float64(RoomMarginMilli))
      require float64(between) + float64(RoomMarginMilli) > freeAtBusiest
      check hadFreeAboveGrant(meanOfWritten, written.len, 0'u64,
        finish.totals.durationMillis, hostCpus, between)
      check not finishFreeAboveGrant(finish, between, finishedAt)
      # And at the busiest sample's own free CPU, the run had room.
      if freeAtBusiest - float64(RoomMarginMilli) >= 1.0:
        let fits = uint32(freeAtBusiest - float64(RoomMarginMilli))
        check finishFreeAboveGrant(finish, fits, finishedAt)
