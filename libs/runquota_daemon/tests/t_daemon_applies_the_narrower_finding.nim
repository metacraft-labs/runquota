## The daemon applies the store-file narrower's finding at its capture gate,
## and not to the placeholder store it serves while the real one is verified.
##
## On Windows the narrower records the store files it could not narrow;
## the daemon applies that under its own lock, first of all when it asks
## whether capture is enabled -- the question every capture write asks
## first -- so no capture write follows a finding. The narrower starts while
## the daemon still serves the "verifying" placeholder store; a finding
## applied to that placeholder would be lost, so it waits for the real store.
##
## Cases (the order ``serve`` uses: ``initDaemon(deferCapture = true)``,
## then ``openCapture``/``installCapture``):
##   1. A finding recorded while the store is verifying is still waiting after
##      the daemon asks whether capture is enabled.
##   2. Once the real store is installed, the next capture check applies it:
##      capture is off, and the store's report names the files.
##
## Test-double policy: none; the daemon's own initialisation and capture
## install, and a real store in a temporary directory. The finding is
## recorded through the narrower's own entry point (``recordStoreFileFinding``)
## from this thread, because the narrower thread itself is Windows-only.

import std/[os, strutils, tables, tempfiles, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/store_files
import runquota_observation_store
import runquota_persistence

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
    observationQueueCapacity: 64,
    observationDbPath: root / "observations.sqlite3",
    hostIdentityFilePath: root / "host-id",
    captureOn: true,
    ambientSampleIntervalMillis: 0)

suite "the daemon applies the narrower's finding":
  test "a finding waits through verification and is applied at the capture gate":
    let root = createTempDir("runquota-narrower-finding", "")
    defer:
      try: removeDir(root) except CatchableError: discard
    var daemon = initDaemon(testConfig(root), deferCapture = true)
    check daemon.observationStore.status == ssVerifying
    recordStoreFileFinding("observations.sqlite3-wal: readable by others")
    # 1. While verifying: asking does not consume it.
    check not daemon.observationCaptureEnabled
    check storeFileFindingPending()
    # 2. The real store installed: the next capture check applies it.
    var setup = openCapture(daemon.config, true, daemon.observationBootId)
    daemon.installCapture(move setup)
    defer:
      stopAmbientSampler()
      stopRetentionSweeper()
      stopObservationWriter()
      stopEstimateStore(daemon.estimateStore)
      closePooledConnections()
    check not daemon.observationCaptureEnabled
    check not storeFileFindingPending()
    checkpoint(daemon.observationStore.report)
    check "observations.sqlite3-wal: readable by others" in
      daemon.observationStore.report
