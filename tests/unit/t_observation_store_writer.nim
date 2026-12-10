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

import std/[atomics, options, os, strutils, times, unittest]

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

var flushReturned: Atomic[bool]

proc flushOnAnotherThread() {.thread.} =
  ## A reader's flush, started while the store is locked: what it must wait
  ## for is the test's question.
  flushObservationWriter()
  flushReturned.store(true)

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

  test "an owner row rolled back with its batch is written ahead of the owner's next execution":
    # A `users` row rolled back with its batch must be queued again ahead of
    # the next row that references it (`docs/database.md`, "users"). The
    # daemon counts an owner recorded once its upsert is
    # QUEUED, so a writer that lost the upsert with a failed batch left every
    # later execution of that owner refused by `executions_owner_is_a_user`.
    # Here the first batch (owner row + execution) rolls back under a held
    # write lock; the next execution of the same owner must land, with the
    # owner row ahead of it. Mutation: counting the owner upserts lost in
    # `writeBatch` instead of requeueing them (the second execution is then
    # refused: 0 executions, owner_records_lost 1).
    let dir = scratchDir("ownerretry")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 1024)
    let ready = dir / "lock-ready"
    let lock = startSqliteLockHolder(store.path, ready)
    require awaitSqliteLock(ready)
    check enqueueUserRecord(userUpsertStatement(77, pkUid, "77",
      some("retry-user"), 1_000), 77)
    var first = execution(1)
    first.ownerUid = some(77'i64)
    check enqueueExecutionRow(first)
    var waited = 0
    while observationWriteFailures() < 1 and waited < 60_000:
      sleep(100)
      waited += 100
    check observationWriteFailures() >= 1
    check observationsDropped() == 1
    releaseSqliteLock(lock)
    var second = execution(2)
    second.ownerUid = some(77'i64)
    check enqueueExecutionRow(second)
    flushObservationWriter()
    stopObservationWriter()
    check ownerRecordsLost() == 0
    check takeAbandonedOwners().len == 0
    check store.userRow(77).isSome
    let written = store.readExecutions()
    check written.len == 1
    if written.len == 1:
      check written[0].executionId == "e2"

  test "an owner row the writer gives up on is handed back to the daemon":
    # A writer that stops while the store still refuses the batch cannot try
    # the upsert again; it counts it lost and hands the owner id back
    # (`takeAbandonedOwners`), so the daemon owes that owner a row again.
    # Mutation: not recording the abandoned owner (empty list).
    let dir = scratchDir("ownergiveup")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 1024)
    let ready = dir / "lock-ready"
    let lock = startSqliteLockHolder(store.path, ready)
    require awaitSqliteLock(ready)
    check enqueueUserRecord(userUpsertStatement(88, pkUid, "88",
      none(string), 1_000), 88)
    # The writer stops with the lock still held: every remaining pass fails.
    stopObservationWriter()
    releaseSqliteLock(lock)
    check ownerRecordsLost() == 1
    check takeAbandonedOwners() == @[88'i64]
    check takeAbandonedOwners().len == 0
    check store.userRow(88).isNone

  test "a flush waits for an owner row its batch rolled back":
    # A FLUSH MEANS EVERY ROW QUEUED BEFORE IT IS COMMITTED OR DEFINITIVELY
    # LOST, and an upsert put back for the next pass is neither. Here a
    # flush starts while the store is locked, with an owner row queued; the
    # batch rolls back, and the flush must still be waiting while the lock
    # is held, because the owner row cannot have committed. Mutation:
    # settling the requeued upsert with its batch (and counting it queued
    # again) -- the flush then returns while the row is unwritten.
    let dir = scratchDir("ownerflush")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 1024)
    let ready = dir / "lock-ready"
    let lock = startSqliteLockHolder(store.path, ready)
    require awaitSqliteLock(ready)
    check enqueueUserRecord(userUpsertStatement(66, pkUid, "66",
      some("flush-user"), 1_000), 66)
    flushReturned.store(false)
    var flusher: Thread[void]
    createThread(flusher, flushOnAnotherThread)
    var waited = 0
    while observationWriteFailures() < 1 and waited < 60_000:
      sleep(100)
      waited += 100
    check observationWriteFailures() >= 1
    # The lock is still held: nothing can have committed since.
    sleep(500)
    check not flushReturned.load()
    check store.userRow(66).isNone
    releaseSqliteLock(lock)
    joinThread(flusher)
    check flushReturned.load()
    check store.userRow(66).isSome
    stopObservationWriter()
    check ownerRecordsLost() == 0
    check ownerRecordsWritten() == 1

  test "a rolled-back owner row does not overwrite a rename queued after it":
    # The upsert a failed batch carried is OLDER than one queued while that
    # batch was in flight, so it goes back in front of it. Here an owner's
    # first row is rolled back while a rename of the same owner is queued
    # behind it; the stored name must be the rename. Mutation: appending
    # the requeued upsert after the rename (the stored name is then the old
    # one, while the daemon believes the rename is recorded).
    let dir = scratchDir("ownerorder")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 1024)
    let ready = dir / "lock-ready"
    let lock = startSqliteLockHolder(store.path, ready)
    require awaitSqliteLock(ready)
    check enqueueUserRecord(userUpsertStatement(55, pkUid, "55",
      some("old-name"), 1_000), 55)
    # The writer has taken the first row (it drains every 25 ms) and is
    # waiting out the busy timeout (5 s) on the held lock.
    sleep(1_000)
    check observationWriteFailures() == 0
    check enqueueUserRecord(userUpsertStatement(55, pkUid, "55",
      some("new-name"), 2_000), 55)
    var waited = 0
    while observationWriteFailures() < 1 and waited < 60_000:
      sleep(100)
      waited += 100
    check observationWriteFailures() >= 1
    releaseSqliteLock(lock)
    flushObservationWriter()
    stopObservationWriter()
    check ownerRecordsLost() == 0
    check store.userRow(55).isSome
    if store.userRow(55).isSome:
      check store.userRow(55).get.name == some("new-name")

  test "a runs row rolled back with its batch is written ahead of the run's next execution":
    # A `runs` row rolled back with its batch must be queued again ahead of
    # the next row that references it (`docs/database.md`, "Two writers").
    # The daemon writes a session's `runs` row once, at registration, so a
    # writer that lost it with a failed batch left every later execution of
    # the run refused by `executions`' foreign key to `runs`, each taking
    # its whole batch down. Here the run's row and its first execution roll
    # back under a held write lock; the run's next execution must land with
    # the run row ahead of it, and only the first execution counts as
    # dropped. Mutation: counting the `runs` rows lost in `writeBatch`
    # instead of requeueing them (no `r2` row, 0 executions, 2 dropped).
    let dir = scratchDir("runretry")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 1024)
    let ready = dir / "lock-ready"
    let lock = startSqliteLockHolder(store.path, ready)
    require awaitSqliteLock(ready)
    check enqueueRunRow(RunRow(runId: "r2", hostId: "h1", tool: "tool",
      toolVersion: "1", invocationKind: "build", startedAtUnixMillis: 2,
      captureCompleteness: ccComplete))
    var first = execution(1)
    first.runId = "r2"
    check enqueueExecutionRow(first)
    var waited = 0
    while observationWriteFailures() < 1 and waited < 60_000:
      sleep(100)
      waited += 100
    check observationWriteFailures() >= 1
    check observationsDropped() == 1
    releaseSqliteLock(lock)
    var second = execution(2)
    second.runId = "r2"
    check enqueueExecutionRow(second)
    flushObservationWriter()
    stopObservationWriter()
    check observationsDropped() == 1
    check takeAbandonedRuns().len == 0
    check store.runQuery("select run_id from runs where run_id = 'r2';") ==
      @[@["r2"]]
    let written = store.readExecutions()
    check written.len == 1
    if written.len == 1:
      check written[0].executionId == "e2"
      check written[0].runId == "r2"

  test "a run's end record waits for its runs row put back by a failed batch":
    # The end record is a no-op beside a run with no `runs` row
    # (`runEndInsertStatement`), so one written in the pass whose batch
    # rolled the run's row back would count as written and be gone. Here
    # the batch fails on a constraint (an execution naming an owner with no
    # `users` row), not on a lock, so the end record's own transaction would
    # succeed. The end must wait for the pass that writes the run's row
    # again, and carry the rolled-back execution. Mutation: dropping the
    # `runQueuedLocked` wait in `writeRunEnds` (no end record for `r3`).
    let dir = scratchDir("runendwait")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 1024)
    # All three in one pass: the writer drains every 25 ms, and these are
    # queued within microseconds of each other.
    check enqueueRunRow(RunRow(runId: "r3", hostId: "h1", tool: "tool",
      toolVersion: "1", invocationKind: "build", startedAtUnixMillis: 3,
      captureCompleteness: ccComplete))
    var orphan = execution(3)
    orphan.runId = "r3"
    orphan.ownerUid = some(424242'i64)
    check enqueueExecutionRow(orphan)
    check enqueueRunEnd("h1", "r3", 60, 0)
    flushObservationWriter()
    stopObservationWriter()
    check observationWriteFailures() == 1
    check observationsDropped() == 1
    check observationRunEndsWritten() == 1
    check store.runQuery("select run_id from runs where run_id = 'r3';") ==
      @[@["r3"]]
    check store.runQuery("select capture_completeness, dropped_observations" &
      " from " & runEndsTable & " where run_id = 'r3';") ==
      @[@["degraded", "1"]]

  test "a runs row the writer gives up on is handed back to the daemon":
    # After `MaxRunEndAttempts` (5) failed passes the writer stops retrying
    # a `runs` row and hands it back (`takeAbandonedRuns`) with the
    # statement that writes it, so the daemon owes it and can queue it again
    # ahead of the run's next row. It is not counted dropped: whoever gives
    # it up for good counts it. Mutation: not recording the abandoned row
    # (empty list, and the run never written).
    let dir = scratchDir("rungiveup")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 1024)
    let ready = dir / "lock-ready"
    let lock = startSqliteLockHolder(store.path, ready)
    require awaitSqliteLock(ready)
    check enqueueRunRow(RunRow(runId: "r4", hostId: "h1", tool: "tool",
      toolVersion: "1", invocationKind: "build", startedAtUnixMillis: 4,
      captureCompleteness: ccComplete))
    # Five passes, each waiting out the five-second busy timeout.
    var abandoned: seq[tuple[runId, statement: string]] = @[]
    var waited = 0
    while abandoned.len == 0 and waited < 120_000:
      sleep(200)
      waited += 200
      abandoned = takeAbandonedRuns()
    releaseSqliteLock(lock)
    check observationWriteFailures() >= 5
    check observationsDropped() == 0
    check abandoned.len == 1
    if abandoned.len == 1:
      check abandoned[0].runId == "r4"
      check enqueueRunStatement(abandoned[0].statement, abandoned[0].runId)
    flushObservationWriter()
    stopObservationWriter()
    check takeAbandonedRuns().len == 0
    check store.runQuery("select run_id from runs where run_id = 'r4';") ==
      @[@["r4"]]

  test "a runs row offered while the writer stops is lost and counted":
    # A stopping writer has no later pass and the daemon is going away, so
    # a `runs` row whose batch fails then is dropped and counted here, not
    # handed back. Mutation: handing it back while stopping (dropped 0).
    let dir = scratchDir("runstop")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = seededStore(dir)
    startObservationWriter(store.path, 1024)
    let ready = dir / "lock-ready"
    let lock = startSqliteLockHolder(store.path, ready)
    require awaitSqliteLock(ready)
    check enqueueRunRow(RunRow(runId: "r5", hostId: "h1", tool: "tool",
      toolVersion: "1", invocationKind: "build", startedAtUnixMillis: 5,
      captureCompleteness: ccComplete))
    stopObservationWriter()
    releaseSqliteLock(lock)
    check observationsDropped() == 1
    check takeAbandonedRuns().len == 0
    check store.runQuery("select run_id from runs where run_id = 'r5';").len == 0
