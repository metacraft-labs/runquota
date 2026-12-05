## The background writer: the path the daemon's lease-finish handler
## actually takes.
##
## Two properties are load-bearing and were both broken at some point while
## this milestone was being written, which is why they are asserted rather
## than assumed:
##
## * A drained batch is written WHOLE, however large. Statements used to be
##   passed to `sqlite3` as an argument, so a batch above the operating
##   system's argument limit failed as a unit while a small one succeeded.
##   Every row was counted as dropped and nothing else noticed.
## * A store that is not open makes the writer inactive, and an enqueue
##   against an inactive writer is a counted no-op rather than an error
##   (degrade, never fail).
##
## The writer is a process-wide singleton, like the learned-estimate writer
## beside it, so these tests start and stop it in sequence within one file.

import std/[options, os, strutils, times, unittest]

import runquota_observation_store
import sqlite_lock_holder

proc scratchDir(name: string): string =
  result = getTempDir() / ("runquota-obs-w-" & name & "-" &
    $getCurrentProcessId() & "-" & $epochTime())
  removeDir(result)
  createDir(result)

proc seededStore(dir: string): ObservationStore =
  result = openObservationStore(dir / "observations.sqlite")
  doAssert result.captureEnabled, result.report
  doAssert result.insertHost(HostRow(hostId: "h1", createdAtUnixMillis: 1,
    lastBootId: "b1"))
  doAssert result.insertRun(RunRow(runId: "r1", hostId: "h1", tool: "tool",
    toolVersion: "1", invocationKind: "build", startedAtUnixMillis: 1,
    captureCompleteness: ccComplete))

proc execution(i: int): ExecutionRow =
  ExecutionRow(executionId: "e" & $i, hostId: "h1", runId: "r1",
    commandStatsId: "c" & $i, startedAtUnixMillis: 10,
    finishedAtUnixMillis: 20, durationMillis: 10, exitStatus: 0,
    termination: tExited, attempt: 1, peakRssBytes: 1, maxProcesses: 1,
    majorPageFaults: 0, captureCompleteness: ccComplete)

suite "observation_store_writer":
  test "a batch far larger than the argument limit is written whole":
    let dir = scratchDir("bigbatch")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    var rows: seq[ExecutionRow] = @[]
    for i in 0 ..< 6000:
      rows.add(execution(i))
    let statement = batchStatement([], rows)
    # Comfortably above a POSIX ARG_MAX of 1 MiB, which is what made the
    # argv-based implementation fail.
    check statement.len > 1_500_000
    let outcome = appendBatchAt(store.path, [], rows)
    check outcome.ok
    check outcome.error.strip() == ""
    check store.readExecutions().len == 6000

  test "enqueued rows reach the database and none are dropped":
    let dir = scratchDir("drain")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 8192)
    check observationWriterActive()
    for i in 0 ..< 2000:
      check enqueueExecutionRow(execution(i))
    stopObservationWriter()
    check observationsDropped() == 0
    check observationsWritten() == 2000
    check store.readExecutions().len == 2000

  test "a full queue drops and counts rather than blocking":
    let dir = scratchDir("bounded")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    # A capacity of one with the drain paused by sheer volume: some rows
    # must be refused, and every refusal must be counted.
    startObservationWriter(store.path, 4)
    var accepted = 0
    for i in 0 ..< 500:
      if enqueueExecutionRow(execution(i)):
        inc accepted
    let dropped = observationsDropped()
    stopObservationWriter()
    check accepted < 500
    check dropped > 0
    check accepted + int(dropped) == 500

  test "a degraded store leaves the writer inactive and enqueues counted":
    let dir = scratchDir("degraded")
    defer:
      closePooledConnections()
      removeDir(dir)
    # The daemon starts the writer only for a store that opened; this is
    # that case expressed directly.
    startObservationWriter("", 1024)
    check not observationWriterActive()
    check not enqueueExecutionRow(execution(1))
    check not enqueueRunRow(RunRow(runId: "r", hostId: "h", tool: "t",
      toolVersion: "1", invocationKind: "build", startedAtUnixMillis: 1,
      captureCompleteness: ccComplete))
    check observationsDropped() == 2
    stopObservationWriter()

  test "a run's end record outlasts a locked store and carries its lost rows":
    # THE END RECORD IS RETRIED, AND IT IS COMPOSED AFTER THE RUN'S ROWS
    # SETTLE. Three executions of run r1 are queued while another connection
    # holds the write lock, so their batch rolls back after the busy timeout
    # and the writer charges them to r1. The end record taken in the same
    # pass fails the same way and must be tried again rather than given up,
    # and when it lands it must carry the daemon's own count (2) plus the
    # three rolled-back rows. Mutations: settling a failed end record as
    # lost (no row); not folding in the rolled-back rows (2, not 5).
    let dir = scratchDir("runend")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 1024)
    let ready = dir / "lock-ready"
    let lock = startSqliteLockHolder(store.path, ready)
    require awaitSqliteLock(ready)
    for i in 0 ..< 3:
      check enqueueExecutionRow(execution(i))
    check enqueueRunEnd("h1", "r1", 50, 2)
    # The batch has failed once its three rows are counted lost; the end
    # record's first attempt runs right after it and waits out the same
    # five-second busy timeout, so holding on past that makes it fail too.
    var waited = 0
    while observationsDropped() < 3 and waited < 60_000:
      sleep(100)
      waited += 100
    check observationsDropped() == 3
    sleep(7_000)
    check observationRunEndsWritten() == 0
    releaseSqliteLock(lock)
    flushObservationWriter()
    stopObservationWriter()
    check observationRunEndsWritten() == 1
    check observationRunEndsLost() == 0
    check store.runQuery("select capture_completeness, dropped_observations" &
      " from " & runEndsTable & " where run_id = 'r1';") ==
      @[@["degraded", "5"]]

  test "a failed batch is counted with the reason SQLite gave for it":
    # THE REASON IS KEPT, NOT ONLY THE COUNT. An execution naming an owner
    # with no `users` row is refused by `executions_owner_is_a_user`, which
    # rolls the whole batch back. Until the writer kept `outcome.error`, the
    # only trace was `write_failures: 1` and the reason surfaced only in a
    # writer patched to print it. Mutation: dropping `outcome.error` again
    # (`last write error` empty) fails the second check.
    let dir = scratchDir("reason")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 1024)
    check observationLastWriteError() == ""
    var orphan = execution(1)
    orphan.ownerUid = some(4242'i64)
    check enqueueExecutionRow(orphan)
    flushObservationWriter()
    check observationWriteFailures() == 1
    check "names no users row" in observationLastWriteError()
    stopObservationWriter()
    check store.readExecutions().len == 0
    # A new writer starts with no failure and no reason.
    startObservationWriter(store.path, 1024)
    check observationWriteFailures() == 0
    check observationLastWriteError() == ""
    stopObservationWriter()
