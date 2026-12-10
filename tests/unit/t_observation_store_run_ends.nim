## The run end record (``run_ends``, schema version 10) at the store.
##
## A ``runs`` row is written when its run begins and is immutable after
## write, so what the daemon loses later in the run is written once, when
## the run ends, in the run's end record; a run's verdict is the two rows
## read together. ``t_daemon_run_losses_reach_the_run`` proves the daemon
## writes the record with the right count. This file pins the store's half,
## against a real SQLite file and no daemon:
##
## * the verdict every reader uses (the export's ``run_*`` columns): the
##   drops summed and the worse completeness. Mutation: reading
##   ``r.capture_completeness`` alone leaves a degraded run ``complete``.
## * the record is immutable: an update is refused by trigger.
## * a record for a run whose ``runs`` row never reached the store is a
##   no-op, not a foreign-key failure that would take every other run's
##   end record down in the same transaction.
## * merge carries it, idempotently: merging twice adds it once.

import std/[options, os, strutils, times, unittest]

import runquota_observation_store
import runquota_core/sqlite_inproc

proc scratchDir(name: string): string =
  result = getTempDir() / ("rq-runends-" & name & "-" &
    $getCurrentProcessId() & "-" & $epochTime())
  removeDir(result)
  createDir(result)

proc removeScratch(dir: string) =
  ## Every statement on a store takes a connection from the in-process pool
  ## and returns it open (`sqlite_inproc`), so the stores' files are still
  ## open when a case ends. POSIX unlinks an open file; Windows refuses
  ## ("being used by another process"). The pool is closed first, as the
  ## daemon does on its own shutdown.
  closePooledConnections()
  removeDir(dir)

const hostId = "host-e"

let
  fixtureHardware = HardwareProfile(
    cpuModel: "cpu", physicalCores: 4, logicalCores: 8, ramBytes: 1 shl 34,
    swapBytes: 0, diskClass: dcSsd, fsType: "ext4", arch: "x86_64",
    os: "linux", osVersion: "6", kernelVersion: "6.1",
    virtualization: "none", cpuShareGroup: "default")
  prof = profileHash(fixtureHardware)

proc seed(store: ObservationStore; runs: openArray[string]) =
  doAssert store.insertHost(HostRow(hostId: hostId,
    createdAtUnixMillis: 1_000, lastBootId: "boot"))
  # The hardware is written under its content address (schema 12): merge
  # recomputes every identity id and refuses one that does not match.
  doAssert store.ensureHostHardware(hostId, fixtureHardware, 1_000) == prof
  for i, runId in runs:
    doAssert store.insertRun(RunRow(runId: runId, hostId: hostId, tool: "t",
      toolVersion: "v", invocationKind: "lease-session",
      startedAtUnixMillis: 1_000, captureCompleteness: ccComplete))
    doAssert store.insertExecution(ExecutionRow(executionId: "exec-" & runId,
      hostId: hostId, hardwareId: some(prof), runId: runId,
      commandStatsId: "key-" & runId, startedAtUnixMillis: 2_000 + i,
      finishedAtUnixMillis: 3_000 + i, durationMillis: 1_000,
      exitStatus: 0, termination: tExited, attempt: 1, peakRssBytes: 1,
      maxProcesses: 1, captureCompleteness: ccComplete))

proc writeEnds(store: ObservationStore;
               ends: openArray[(string, int64)]): bool =
  var statements: seq[string] = @[]
  for (runId, dropped) in ends:
    statements.add(runEndInsertStatement(hostId, runId, 5_000, dropped))
  appendStatementsAt(store.path, statements).ok

proc verdicts(store: ObservationStore): seq[(string, string, int64)] =
  ## (stats key, run completeness, run drops) as the export reports them.
  let columns = exportColumns()
  var keyAt, completenessAt, droppedAt = -1
  for i, column in columns:
    case column.name
    of "command_stats_id": keyAt = i
    of "run_capture_completeness": completenessAt = i
    of "run_dropped_observations": droppedAt = i
    else: discard
  for cells in store.queryExport(RowQuery(scope: statsScopeHost,
      span: spanAllProfiles)):
    result.add((cells[keyAt].text, cells[completenessAt].text,
      parseBiggestInt(cells[droppedAt].text)))

proc verdictOf(store: ObservationStore; key: string): (string, int64) =
  for (k, c, d) in store.verdicts:
    if k == key:
      return (c, d)
  ("missing", -1'i64)

suite "run end records":
  test "a run's verdict is its runs row and its end record together":
    let dir = scratchDir("verdict")
    defer: removeScratch(dir)
    let store = openObservationStore(dir / "o.sqlite3")
    require store.captureEnabled
    store.seed(["run-lost", "run-whole", "run-open"])
    check store.writeEnds([("run-lost", 7'i64), ("run-whole", 0'i64)])
    check store.verdictOf("key-run-lost") == ($ccDegraded, 7'i64)
    check store.verdictOf("key-run-whole") == ($ccComplete, 0'i64)
    # No end record: the runs row alone, as before.
    check store.verdictOf("key-run-open") == ($ccComplete, 0'i64)
    # The runs rows themselves are untouched.
    for run in store.readRuns():
      check run.captureCompleteness == ccComplete
      check run.droppedObservations == 0

  test "an end record is immutable":
    let dir = scratchDir("immutable")
    defer: removeScratch(dir)
    let store = openObservationStore(dir / "o.sqlite3")
    require store.captureEnabled
    store.seed(["run-a"])
    check store.writeEnds([("run-a", 3'i64)])
    check not store.runStatement("update " & runEndsTable &
      " set dropped_observations = 0, capture_completeness = 'complete';")
    check "immutable" in store.lastError
    # A refused write degrades the handle that made it, so the rest is read
    # through a fresh one. A second record for the same run changes nothing.
    let reopened = openObservationStore(store.path)
    require reopened.captureEnabled
    check reopened.writeEnds([("run-a", 0'i64)])
    check reopened.verdictOf("key-run-a") == ($ccDegraded, 3'i64)

  test "an end record for a run that never reached the store is a no-op":
    let dir = scratchDir("orphan")
    defer: removeScratch(dir)
    let store = openObservationStore(dir / "o.sqlite3")
    require store.captureEnabled
    store.seed(["run-a"])
    # In ONE transaction with a real run's record: a foreign-key failure
    # would roll back both.
    check store.writeEnds([("run-never-written", 2'i64), ("run-a", 1'i64)])
    check store.verdictOf("key-run-a") == ($ccDegraded, 1'i64)
    check store.runQuery("select count(*) from " & runEndsTable & ";") ==
      @[@["1"]]

  test "merge carries end records, once":
    let dir = scratchDir("merge")
    defer: removeScratch(dir)
    let source = openObservationStore(dir / "src.sqlite3")
    require source.captureEnabled
    source.seed(["run-a"])
    check source.writeEnds([("run-a", 4'i64)])
    let destination = openObservationStore(dir / "dst.sqlite3")
    require destination.captureEnabled
    let first = destination.mergeObservationStore(source.path)
    check first.outcome == moMerged
    check first.runEndsAdded == 1
    let second = destination.mergeObservationStore(source.path)
    check second.outcome == moMerged
    check second.runEndsAdded == 0
    check destination.verdictOf("key-run-a") == ($ccDegraded, 4'i64)
