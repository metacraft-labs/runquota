## A session registered before capture came on gets its run, and a finish
## with no run to name is counted.
##
## `serve` opens the observation store on a thread of its own and serves
## clients throughout, so a session can be registered while the store is
## still being verified. `openObservationRun` returns while capture is off,
## so such a session had no run. Before the fix nothing opened one when
## the store was handed over, and every later finish in the session ended
## at `captureObservation`'s run check with no row and no count.
##
## WHAT IS GUARDED, one test per half of the fix:
##
## 1. `installCapture` opens a run for every session already registered,
##    dated from the session's registration. Mutations: drop that loop, and
##    the sessions have no run; date the run from the hand-over instead, and
##    two sessions registered 3 s apart get runs that start together.
## 2. A finish whose session has no run, while capture is on, is counted in
##    `dropped`. Mutation: return without the count, and `dropped` does not
##    move. With half 1 in place no session reaches this path through the
##    protocol, so the test builds the state directly: a session added
##    after the hand-over without going through registration.
##
## The order `serve` uses is reproduced: `initDaemon(deferCapture = true)`,
## then `openCapture` and `installCapture`. All of them are production
## procs, and no mocks are used. `t_session_registered_before_capture_is_recorded`
## checks the same defect end to end, against the real daemon and store.

import std/[os, tables, tempfiles, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_observation_store
import runquota_persistence
import runquota_protocol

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
    # Room for both sessions' run rows: left at 0 the writer takes 1, and
      # the second row would wait, owed, for a later row of its run.
    observationQueueCapacity: 64,
    observationDbPath: root / "observations.sqlite3",
    hostIdentityFilePath: root / "host-id",
    captureOn: true,
    ambientSampleIntervalMillis: 0)

proc addSession(daemon: var RunQuotaDaemon; id: uint64; name: string;
                registeredAtMillis: int64) =
  ## The session row registration stores, without registration's call to
  ## `openObservationRun`: what a registration during verification leaves.
  daemon.sessions[id] = SessionRow(id: sessionId(id), name: name,
    version: "1", registeredAtMillis: registeredAtMillis)

suite "a session registered before capture came on":
  test "installCapture opens a run for every session already registered":
    let root = createTempDir("runquota-session-before-capture", "")
    defer:
      try: removeDir(root) except CatchableError: discard
    var daemon = initDaemon(testConfig(root), deferCapture = true)
    # Two registrations while the store is still being verified: the
    # registration path opens no run, because capture is off.
    daemon.addSession(1'u64, "first", monoMillis() - 3000)
    daemon.openObservationRun(daemon.sessions[1'u64])
    daemon.addSession(2'u64, "second", monoMillis())
    daemon.openObservationRun(daemon.sessions[2'u64])
    require daemon.observationRunIds.len == 0
    var setup = openCapture(daemon.config, true, daemon.observationBootId)
    daemon.installCapture(move setup)
    defer:
      stopAmbientSampler()
      stopRetentionSweeper()
      stopObservationWriter()
      stopEstimateStore(daemon.estimateStore)
      closePooledConnections()
    require daemon.observationCaptureEnabled
    check daemon.observationRunIds.hasKey(1'u64)
    check daemon.observationRunIds.hasKey(2'u64)
    if daemon.observationRunIds.len == 2:
      check daemon.observationRunIds[1'u64] != daemon.observationRunIds[2'u64]
      # EACH RUN IS DATED FROM ITS REGISTRATION: the first session
      # registered 3 s before the second, so its run starts 3 s earlier,
      # though both runs were opened at the same hand-over.
      flushObservationWriter()
      var started = initTable[string, int64]()
      for run in daemon.observationStore.readRuns():
        started[run.runId] = run.startedAtUnixMillis
      let first = started.getOrDefault(daemon.observationRunIds[1'u64], -1)
      let second = started.getOrDefault(daemon.observationRunIds[2'u64], -1)
      checkpoint "first run started at " & $first & ", second at " & $second
      check first > 0 and second > 0
      check second - first in 2900'i64 .. 3200'i64
      check second <= unixMillisNow()

  test "a finish with no run while capture is on is counted as dropped":
    let root = createTempDir("runquota-finish-without-run", "")
    defer:
      try: removeDir(root) except CatchableError: discard
    var daemon = initDaemon(testConfig(root), deferCapture = true)
    var setup = openCapture(daemon.config, true, daemon.observationBootId)
    daemon.installCapture(move setup)
    defer:
      stopAmbientSampler()
      stopRetentionSweeper()
      stopObservationWriter()
      stopEstimateStore(daemon.estimateStore)
      closePooledConnections()
    require daemon.observationCaptureEnabled
    # A session with no run, after the hand-over.
    daemon.addSession(7'u64, "no-run", monoMillis())
    require not daemon.observationRunIds.hasKey(7'u64)
    let lease = LeaseRow(id: leaseId(70'u64), sessionId: sessionId(7'u64),
      commandStatsId: "no-run",
      resources: resourceVector(milliCpu(1000), bytes(64'u64 shl 20)))
    let before = observationsDropped()
    daemon.captureObservation(lease, LeaseFinishedMessage(
      sessionId: sessionId(7'u64), leaseId: leaseId(70'u64)))
    checkpoint "dropped before " & $before & ", after " &
      $observationsDropped()
    check observationsDropped() == before + 1
