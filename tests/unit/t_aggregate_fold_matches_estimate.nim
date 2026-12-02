## The published aggregate's fold (``runquota_observation_store``
## ``aggregate_fold``) always holds what ``estimateFor`` answers for the same
## key and profile: its ``sampleCount`` and its ``peakRssBytesMax``.
##
## WHY THIS EXISTS. The publisher stopped re-reading a key's whole history at
## every publication and keeps those two figures as a fold
## instead: seeded from the store once, then updated by the observation
## writer from each row it commits. The table is specified to be a cache of
## the socket's answer, never a second source of truth, so the fold is only
## correct if it agrees with ``estimateFor`` in every state the store can be
## in. Each case below drives the store into one of them through the real
## writer and the real retention pass, and compares:
##
##   * rows appended through the writer (and rows for another key and
##     another profile, which must not count);
##   * a batch that ROLLS BACK (a duplicate execution id), whose rows must
##     not count;
##   * a retention pass that removes rows, after which the fold must be read
##     again rather than keep the removed rows;
##   * the bound: past ``MaxFolds`` keys the least recently used fold goes,
##     and a later publication of its key reads it again, correctly.
##
## NO MOCKS: a real SQLite store file, the real writer thread, the real
## retention pass.

import std/[options, os, tempfiles, unittest]

import runquota_observation_store

const
  HostId = "host-fold-fixture"
  RunId = "run-fold-fixture"
  Key = "fold-key"
  OtherKey = "fold-other-key"
  OtherProfileKey = "fold-key-on-the-other-profile"

proc hardware(cpuModel: string): HardwareProfile =
  HardwareProfile(
    cpuModel: cpuModel, physicalCores: 8, logicalCores: 8,
    ramBytes: 16'i64 shl 30, swapBytes: 0, diskClass: dcNvme, fsType: "ext4",
    arch: "x86_64", os: "linux", osVersion: "1", kernelVersion: "6",
    virtualization: "none", cpuShareGroup: "")

var nextExecution = 0

proc executionRow(statsKey, profileId: string; peak: int64;
                  runId = RunId): ExecutionRow =
  inc nextExecution
  ExecutionRow(
    executionId: "exec-" & $nextExecution,
    hostId: HostId,
    hostProfileId: some(profileId),
    runId: runId,
    commandStatsId: statsKey,
    startedAtUnixMillis: int64(1_000 + nextExecution),
    finishedAtUnixMillis: int64(2_000 + nextExecution),
    durationMillis: 1_000,
    exitStatus: 0,
    termination: tExited,
    attempt: 1,
    peakRssBytes: peak,
    maxProcesses: 1,
    majorPageFaults: 0,
    captureCompleteness: ccComplete)

proc socketFigures(store: ObservationStore; statsKey, profileId: string):
    tuple[count, peak: int64] =
  ## What the socket would answer: ``estimateFor`` for one profile.
  let answer = store.estimateFor(statsKey, spanSingleProfile, some(profileId))
  for entry in answer.distributions:
    if entry.knowledge == statsKnown:
      return (count: entry.sampleCount, peak: entry.peakRssBytesMax)
  (count: 0'i64, peak: 0'i64)

proc checkAgrees(store: ObservationStore; statsKey, profileId: string) =
  let fold = foldedAggregate(store.path, statsKey, profileId)
  let truth = socketFigures(store, statsKey, profileId)
  checkpoint statsKey & ": fold (" & $fold.count & ", " & $fold.maxPeak &
    ") socket (" & $truth.count & ", " & $truth.peak & ")"
  check fold.ok
  check fold.count == truth.count
  # `estimateFor` reports no distribution for a key with no rows; the
  # publisher then publishes "unknown" from a count of 0, whatever the peak.
  if truth.count > 0:
    check fold.maxPeak == truth.peak

suite "aggregate fold matches estimateFor":
  let dir = createTempDir("runquota_aggregate_fold_", "")
  let path = dir / "observations.sqlite3"
  let store = openObservationStore(path)
  doAssert store.captureEnabled
  doAssert store.ensureHostRow(HostId, "boot-0")
  let profile = store.ensureHostProfile(HostId, hardware("cpu-a"))
  let otherProfile = store.ensureHostProfile(HostId, hardware("cpu-b"),
    atUnixMillis = 1)
  doAssert profile.len > 0 and otherProfile.len > 0 and profile != otherProfile
  startObservationWriter(path, capacity = 4096)
  doAssert enqueueRunRow(RunRow(runId: RunId, hostId: HostId, tool: "fold",
    toolVersion: "1", invocationKind: "test", startedAtUnixMillis: 1,
    captureCompleteness: ccComplete))
  flushObservationWriter()

  test "a key with no rows, then rows appended through the writer":
    let seedsBefore = aggregateFoldSeeds()
    checkAgrees(store, Key, profile)
    check aggregateFoldSeeds() == seedsBefore + 1
    for i in 0 ..< 50:
      let peak = if i == 23: 5_000_000'i64 else: int64(1_000 + i)
      check enqueueExecutionRow(executionRow(Key, profile, peak))
      # Rows the fold of `Key` must NOT count.
      check enqueueExecutionRow(executionRow(OtherKey, profile, 9_999_999))
      check enqueueExecutionRow(executionRow(Key, otherProfile, 8_888_888))
      if i mod 10 == 9:
        flushObservationWriter()
    flushObservationWriter()
    checkAgrees(store, Key, profile)
    # FROM THE FOLD: no further read of the store for this key.
    check aggregateFoldSeeds() == seedsBefore + 1
    check foldedAggregate(path, Key, profile).count == 50

  test "a batch that rolls back is not counted":
    let before = foldedAggregate(path, Key, profile)
    let failuresBefore = observationWriteFailures()
    flushObservationWriter()
    # A row whose run does not exist violates the foreign key
    # (`foreign_keys = on`), and its batch rolls back. One row, so it is
    # alone in its batch whenever the writer's own thread drains.
    check enqueueExecutionRow(executionRow(Key, profile, 7_000_000,
      runId = "run-that-was-never-written"))
    flushObservationWriter()
    check observationWriteFailures() == failuresBefore + 1
    let after = foldedAggregate(path, Key, profile)
    check after.count == before.count
    check after.maxPeak == before.maxPeak
    checkAgrees(store, Key, profile)

  test "a retention pass that removes rows makes the fold be read again":
    let seedsBefore = aggregateFoldSeeds()
    let discardsBefore = aggregateFoldDiscards()
    check foldedAggregate(path, Key, profile).count == 50
    # Keep the newest 30 executions of the host: the largest peak (row 23
    # of `Key`, started early) goes with the oldest rows.
    let report = store.applyRetention(HostId, 10_000_000,
      RetentionPolicy(maxExecutions: some(30'i64)))
    checkpoint report.detail
    check report.executionsRemoved > 0
    check aggregateFoldDiscards() > discardsBefore
    checkAgrees(store, Key, profile)
    check aggregateFoldSeeds() == seedsBefore + 1
    check foldedAggregate(path, Key, profile).count ==
      socketFigures(store, Key, profile).count

  test "a retention pass that removes nothing still discards the folds":
    # The pass reads its doomed count before its delete transaction, so a
    # count of 0 does not mean the delete removed nothing: rows the writer
    # commits in between are deleted too. The folds are therefore
    # discarded after every attempt.
    discard foldedAggregate(path, Key, profile)
    let discardsBefore = aggregateFoldDiscards()
    let report = store.applyRetention(HostId, 10_000_000,
      RetentionPolicy(maxExecutions: some(1_000_000'i64)))
    checkpoint report.detail
    check report.executionsRemoved == 0
    check aggregateFoldDiscards() > discardsBefore
    checkAgrees(store, Key, profile)

  test "the bound evicts the least recently used fold, and the shift keeps the others":
    # Rows for two keys that will sit AFTER the evicted fold, so a shift
    # that misaligned keys and figures would hand them the wrong figures.
    for i in 0 ..< 3:
      check enqueueExecutionRow(executionRow("fill-100", profile,
        int64(100 + i)))
      check enqueueExecutionRow(executionRow("fill-2000", profile,
        int64(2_000 + i)))
    check enqueueExecutionRow(executionRow("fill-2000", profile, 2_500))
    flushObservationWriter()
    discardAggregateFolds()
    # "fill-0" first, so it is at index 0 and every other fold shifts when
    # it is evicted; `Key` second.
    discard foldedAggregate(path, "fill-0", profile)
    checkAgrees(store, Key, profile)
    for i in 1 ..< MaxFolds:
      discard foldedAggregate(path, "fill-" & $i, profile)
      if i == MaxFolds div 2:
        # Keep `Key` recently used, so a fill key is the one evicted.
        discard foldedAggregate(path, Key, profile)
    check aggregateFoldCount() == MaxFolds
    let seedsBefore = aggregateFoldSeeds()
    # Every fold that survived the eviction still answers what the store
    # says, from the fold (no further seed).
    checkAgrees(store, Key, profile)
    checkAgrees(store, "fill-100", profile)
    checkAgrees(store, "fill-2000", profile)
    check foldedAggregate(path, "fill-100", profile).count == 3
    check foldedAggregate(path, "fill-2000", profile).maxPeak == 2_500
    check aggregateFoldSeeds() == seedsBefore
    # Folding a new row into a shifted fold still counts.
    check enqueueExecutionRow(executionRow(Key, profile, 1))
    flushObservationWriter()
    checkAgrees(store, Key, profile)
    check aggregateFoldSeeds() == seedsBefore
    # "fill-0" was the least recently used: evicted, so asking for it reads
    # the store again.
    discard foldedAggregate(path, "fill-0", profile)
    check aggregateFoldSeeds() == seedsBefore + 1
    check aggregateFoldCount() == MaxFolds

  test "a store replaced at the same path is read afresh, not added to":
    # A store restored over the live one (built beside it, then renamed
    # over its path) is a different file at the same path, and the daemon's
    # pooled connections reopen it, so the writer then commits to the NEW
    # file. The folds of the old one must not be carried over, even with
    # the same path and the same profile id: the profile row is written
    # into the new store with the old id on purpose, so that only the file
    # identity can tell the two stores apart. The new store is built while
    # the old one still exists, so the two cannot share an inode number.
    discardAggregateFolds()
    let oldCount = foldedAggregate(path, Key, profile).count
    check oldCount > 3
    let staged = dir / "restored.sqlite3"
    let fresh = openObservationStore(staged)
    require fresh.captureEnabled
    require fresh.ensureHostRow(HostId, "boot-1")
    let hw = hardware("cpu-a")
    require fresh.insertHostProfile(HostProfileRow(
      hostId: HostId, profileId: profile, profileHash: profileHash(hw),
      validFromUnixMillis: 0, validToUnixMillis: none(int64),
      cpuModel: hw.cpuModel, physicalCores: hw.physicalCores,
      logicalCores: hw.logicalCores, ramBytes: hw.ramBytes,
      swapBytes: hw.swapBytes, diskClass: hw.diskClass, fsType: hw.fsType,
      arch: hw.arch, os: hw.os, osVersion: hw.osVersion,
      kernelVersion: hw.kernelVersion, virtualization: hw.virtualization,
      cpuShareGroup: hw.cpuShareGroup))
    stopObservationWriter()
    closePooledConnections()
    for suffix in ["-wal", "-shm"]:
      removeFile(path & suffix)
    moveFile(staged, path)
    let restored = openObservationStore(path)
    require restored.captureEnabled
    startObservationWriter(path, capacity = 4096)
    check enqueueRunRow(RunRow(runId: RunId, hostId: HostId, tool: "fold",
      toolVersion: "1", invocationKind: "test", startedAtUnixMillis: 1,
      captureCompleteness: ccComplete))
    for i in 0 ..< 3:
      check enqueueExecutionRow(executionRow(Key, profile, int64(10 + i)))
    flushObservationWriter()
    check foldedAggregate(path, Key, profile).count == 3
    checkAgrees(restored, Key, profile)

  stopObservationWriter()
  closePooledConnections()
  removeDir(dir)
