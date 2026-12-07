## Background observation writer.
##
## The rule that observation never perturbs forbids the recording path from
## blocking or fsyncing. Recording here is an in-memory append under an
## uncontended lock; a background thread drains the queue and writes
## batches, exactly the pattern ``runquota_persistence`` already uses for
## learned estimates.
##
## The queue is bounded. When it is full the new row is DROPPED and
## counted: losing an observation is always preferable to perturbing the
## work being observed. The count is the raw material for the
## ``capture_completeness`` verdict, which the socket write path wires up.
##
## Single-writer-per-process, like the learned-estimate writer next to it:
## the state below is module-level so no ``ref`` crosses a thread boundary.
##
## THE QUEUES HOLD BYTES, NOT ROWS, and under ORC they have to.
##
## ``enqueueRunRow``, ``enqueueExecutionRow`` and ``enqueueExtensionInsert``
## are called on a CONNECTION WORKER -- that is where an observation is
## recorded. The queues are drained by ``drainOnce``, which runs on the
## writer's own thread, on the aggregate publisher's thread through
## ``flushObservationWriter``, and on whichever thread has just asked a
## question. ``serve`` joins the connection workers first and stops this
## writer last, so a row still queued when the workers go away is freed by a
## thread that did not allocate it, after the thread that did has ceased to
## exist.
##
## Under ORC every thread has its own allocator region and every chunk
## records the region that owns it; freeing a foreign chunk dereferences
## ``chunk.owner``, which lives in the owning thread's TLS and dies with it.
## ``writerLock`` serialises ACCESS and cannot answer OWNERSHIP, and
## ``allocShared`` is ``allocImpl`` verbatim under ORC, with the same
## per-thread ownership. So the queues are ``OwnedStrings``: the C
## allocator, one arena for the whole process, no owning thread.
##
## THE ROW BECOMES ITS STATEMENT AT THE ENQUEUE, on the recording thread.
## That is what lets one storage shape serve all three queues, and it is
## work this path was going to do anyway -- pure string formatting, no IO, no
## lock held across it. ``drainOnce`` then concatenates the three in the
## order ``batchStatement`` always used: runs, executions, extension rows.
## That order is load-bearing, because an extension row carries a foreign key
## to its execution.
##
## OWNERS COME FIRST, BEFORE ALL THREE. An execution whose ``owner_uid``
## names no ``users`` row is refused by the schema (version 6), so the
## ``users`` upserts the daemon queues when a principal connects are drained
## ahead of the runs, executions and extension rows of the same batch. The
## daemon queues them at Hello, before any lease that connection can
## finish, so an execution's owner is always in the same batch or an
## earlier one.
##
## EVERY ROW KNOWS ITS RUN, AND A RUN'S LOSSES REACH THE RUN. A ``runs`` row
## is written when its run begins and is immutable after write, so a loss
## the writer suffers later -- a batch SQLite rolled back -- could reach
## only the daemon-wide counters, and the run read ``complete`` with 0 drops
## whatever it had lost. Each queued run, execution and extension row
## therefore carries the run it belongs to (a TAG, in a parallel list), a
## failed batch adds its rows to a per-run TALLY, and when the daemon says
## the run has ended (``enqueueRunEnd``) the run's END RECORD is written with
## the daemon's own count for the run plus the tally. The end is taken under
## the same lock as the rows, so every row of the run queued before it is in
## the same pass or an earlier one, and has settled when the end is
## composed: the count cannot miss a batch that fails after the run ended.
## Rows refused at the door are the caller's to count -- the enqueue returns
## false -- and are not tallied here, so nothing is counted twice.
##
## PREREQUISITES ARE NOT LOST WITH A BATCH. A ``users`` upsert or a ``runs``
## row is named by every later row of its owner or run, so one rolled back
## with its batch goes back to the FRONT of the next pass
## (``requeueOwnersLocked``, ``requeueRunsLocked``) for up to
## ``MaxRunEndAttempts`` passes, and is then handed back to the daemon
## (``takeAbandonedOwners``, ``takeAbandonedRuns``), which owes it and
## queues it again ahead of the next row that names it (``docs/database.md``,
## "users" and "Two writers").
##
## A FLUSH MEANS "EVERY ROW QUEUED BEFORE THIS CALL IS COMMITTED", and
## for a while it meant "the queue was empty when I looked". The two differ
## for exactly as long as a drain pass takes, because ``drainOnce`` swaps
## the queues under ``writerLock`` and then writes them to SQLite OUTSIDE it:
## in that window the queue is EMPTY and the rows are UNWRITTEN, and a
## second drainer arriving found nothing and returned. ``writerQueued`` and
## ``writerSettled`` close it -- see ``flushObservationWriter``.

import std/[locks, options, os, strutils]

import ./aggregate_fold, ./sqlite_cli, ./store, ./types
import runquota_core/process_owned

var
  writerLock: Lock
  drainLock: Lock
    ## HELD ACROSS A WHOLE DRAIN PASS -- take, write, settle -- so that
    ## batches COMMIT in the order they were TAKEN. Never taken by an
    ## enqueue, so the recording path does not wait on it; see ``drainOnce``.
  writerSettledCond: Cond
    ## Broadcast whenever a drain pass has recorded the outcome of the rows
    ## it took. Waited on only by ``flushObservationWriter``; see there.
  writerThread: Thread[void]
  writerPath = ""
  writerCapacity = 0
  writerUsers: OwnedStrings
    ## ``users`` upserts. Not bounded by ``writerCapacity``: there is one per
    ## distinct principal the daemon has seen plus one per rename, and a
    ## dropped one would make every later execution of that owner a
    ## rejected row rather than one lost observation.
  writerUserTags: OwnedStrings
    ## THE OWNER AND ATTEMPT COUNT of each queued ``users`` upsert, index for
    ## index with ``writerUsers``, as ``<owner id>\t<attempts>``. A batch
    ## that rolls back puts its upserts BACK at the front of the next pass
    ## (``requeueOwnersLocked``) instead of losing them: the daemon counted
    ## each owner recorded when its row was queued, so an upsert lost here
    ## would leave every later execution of that owner refused by
    ## ``executions_owner_is_a_user`` (``docs/database.md``, "users").
  writerOwnersAbandoned: OwnedStrings
    ## Owner ids whose upsert was given up (``MaxRunEndAttempts`` failed
    ## passes, or the writer stopping), for the daemon to mark unrecorded
    ## again (``takeAbandonedOwners``) so it queues a fresh row ahead of
    ## that owner's next row.
  writerRuns: OwnedStrings
  writerRunAttempts: OwnedStrings
    ## HOW MANY PASSES HAVE TRIED each queued ``runs`` row, index for index
    ## with ``writerRuns``. A batch that rolls back puts its ``runs`` rows
    ## BACK at the front of the next pass (``requeueRunsLocked``) instead of
    ## losing them: every later execution of the run names it, and
    ## ``executions``' foreign key to ``runs`` would refuse each one and
    ## take its whole batch down with it (``docs/database.md``, "Two
    ## writers").
  writerRunsAbandoned: OwnedStrings
    ## ``runs`` rows given up (``MaxRunEndAttempts`` failed passes, or the
    ## writer stopping), as ``<run id>\t<statement>``, for the daemon to
    ## queue again ahead of the run's next row (``takeAbandonedRuns``).
  writerExecutions: OwnedStrings
  writerExtensionInserts: OwnedStrings
  writerRunTags: OwnedStrings
  writerExecutionTags: OwnedStrings
  writerExtensionTags: OwnedStrings
    ## THE RUN EACH QUEUED ROW BELONGS TO, index for index with the queue
    ## beside it. Empty for a row that belongs to no run the daemon will
    ## end. Read only when a batch fails, to charge its rows to their runs.
  writerRunEnds: OwnedStrings
    ## End records waiting to be written, one per run, each an encoded
    ## ``RunEndEntry``. Not bounded by ``writerCapacity``: there is one per
    ## session, and refusing one would leave a run that lost observations
    ## reading ``complete`` -- the very thing it exists to prevent.
  writerRunLosses: OwnedStrings
    ## THE TALLY: rows of a run that are gone with a rolled-back batch, for
    ## runs whose end has not been written yet, as ``<run id>\t<count>``.
    ## Taken into the run's end record and removed when it is written. Only
    ## runs that lost something have an entry.
  writerRunEndsWritten = 0'i64
  writerRunEndsLost = 0'i64
    ## End records committed, and given up on (the store refused them
    ## ``MaxRunEndAttempts`` times, or the writer was stopping).
  writerExecutionFolds: OwnedStrings
    ## One ``aggregate_fold`` record per queued execution row that the
    ## published aggregate counts (a stats key and a hardware profile).
    ## Not index-aligned with ``writerExecutions``: a batch commits or
    ## rolls back whole, so only "these records belong to this batch"
    ## matters, and the records are taken out with the statements under
    ## the same lock.
  writerDropped = 0'i64
  writerOwnersWritten = 0'i64
  writerOwnersLost = 0'i64
    ## ``users`` upserts committed, and given up on (their batch failed
    ## ``MaxRunEndAttempts`` times, or the writer was stopping) or refused
    ## at the door. Kept apart from ``writerWritten``/``writerDropped``,
    ## which count OBSERVATIONS: an owner row is bookkeeping about who, and a
    ## count that mixed the two would report one more observation per user
    ## than any lease produced.
  writerFailures = 0'i64
  writerLastFailure: array[512, char]
  writerLastFailureLen = 0
    ## THE REASON THE LATEST FAILED BATCH GAVE, truncated to fit. A count
    ## says rows were lost; only this says why -- a constraint, a full disk,
    ## a store that would not open -- and before it existed the reason was
    ## discarded and surfaced only in a writer patched to print it. A fixed
    ## array, not a ``string``: it is written by the drain thread and read
    ## by whichever thread asks, and a module-level ``string`` would be
    ## freed by a thread that did not allocate it (see the head of this
    ## module).
  writerQueued = 0'i64
  writerWritten = 0'i64
  writerStop = false
  writerActive = false
  writerEpoch = 0'i64
    ## Incremented by every ``startObservationWriter``. A flush that is
    ## waiting when the writer is stopped and started again is waiting for
    ## a target belonging to a queue that no longer exists; the epoch is
    ## what lets it notice instead of waiting forever. Nothing in the
    ## daemon does that -- ``serve`` stops the writer only after every
    ## thread that could flush has been joined -- but "the shutdown order
    ## happens to save us" is not a property a waiting thread should
    ## depend on.
  writerSettled = 0'i64
    ## ROWS THAT HAVE LEFT THE QUEUE AND HAD AN OUTCOME RECORDED, written
    ## or failed. The partner of ``writerQueued``, which counts rows
    ## ACCEPTED into the queue: every accepted row settles exactly once, so
    ## ``writerSettled >= n`` means every one of the first ``n`` rows
    ## has reached the database or definitively has not. A row REFUSED at
    ## the door never enters either count, which is what keeps a flush's
    ## wait finite when the queue is overflowing.
  writerFlushes = 0'i64
    ## HOW MANY TIMES SOMEBODY DRAINED THIS QUEUE ON THEIR OWN THREAD.
    ## Counted because the rule below — read path only, never the write
    ## path — was broken once and nothing could see it: a synchronous drain
    ## on the completion path is invisible in every functional assertion
    ## the suite makes and shows up only as latency. A count turns "the
    ## completion path does not wait on the store" into something a test
    ## can assert instead of time.

# ARMED HERE, AT MODULE INITIALISATION, AND NEVER LAZILY.
#
# This was a lazy `ensure` proc called from the top of every proc below and
# guarded by a plain ``bool``. The guard could not do the job it was given:
# two threads reaching it before anybody had armed the writer would BOTH run
# ``initLock``, and the loser's lock would be the one every later caller
# failed to take. ``initLock`` on a mutex another thread may already hold is
# undefined, and the ``initCond`` beside it raised the consequence from an
# unsynchronised counter to a waiter parked on a condition variable nobody
# will ever signal.
#
# THE LIFECYCLE ARGUMENT THAT STOOD HERE WAS NOT TRUE OF EVERY REACHABLE
# CONFIGURATION. It said ``startObservationWriter`` runs on the main thread
# before a connection worker exists, so the first call is always
# single-threaded. ``initDaemon`` calls ``startObservationWriter`` only in
# the arm it takes when the store has a host identity AND ``ensureHostRow``
# succeeds; on every capture-disabled path -- no identity, an unwritable
# host row, ``--no-write-stats``, a store that would not open -- it is never
# called at all.
#
# THE ENQUEUES ARE NOT THE DOOR THAT LEAVES OPEN, and it is worth being
# exact about which is: ``openObservationRun`` and its siblings all return
# early on ``observationCaptureEnabled``. What is NOT gated is the READ
# side. A ``stats`` query calls ``flushObservationWriter`` unconditionally so
# that a query sees what the daemon has recorded, and the status JSON reads
# ``observationWriterFlushes``, ``observationsWritten``,
# ``observationsDropped`` and ``observationWriteFailures`` unconditionally.
# Both run on a CONNECTION WORKER, of which the daemon starts several, so on
# a capture-disabled daemon two concurrent ``stats`` or ``status`` requests
# were this module's first touch -- and both would have armed it.
#
# Module initialisation runs inside ``NimMain``, before ``main`` and
# therefore before this process has created any thread, so the invariant is
# structural rather than a lifecycle argument to be re-checked whenever the
# daemon's start-up order changes: EVERY ``acquire(writerLock)`` below runs
# against a lock that was initialised single-threaded.
# ``runquota_core/spawn_guard`` arms its process-wide lock the same way.
initLock(writerLock)
initLock(drainLock)
initCond(writerSettledCond)

const MaxRunEndAttempts = 5
  ## How many passes may try one end record before it is given up and
  ## counted lost. A failure here is the store refusing a write (a lock held
  ## past the busy timeout, a full disk), which a later pass may not meet;
  ## five passes span at least five busy timeouts.

type RunEndEntry = object
  hostId: string
  runId: string
  endedAtUnixMillis: int64
  droppedObservations: int64
  attempts: int

proc encodeRunEnd(entry: RunEndEntry): string =
  ## Ids are opaque ``run-``/host tokens with no tab in them; the daemon
  ## makes both.
  entry.hostId & "\t" & entry.runId & "\t" & $entry.endedAtUnixMillis &
    "\t" & $entry.droppedObservations & "\t" & $entry.attempts

proc decodeRunEnd(text: string; entry: var RunEndEntry): bool =
  let parts = text.split('\t')
  if parts.len != 5:
    return false
  try:
    entry = RunEndEntry(hostId: parts[0], runId: parts[1],
      endedAtUnixMillis: parseBiggestInt(parts[2]),
      droppedObservations: parseBiggestInt(parts[3]),
      attempts: parseInt(parts[4]))
    true
  except ValueError:
    false

proc addTagged(queue, tags: var OwnedStrings;
               statement, tag: string): bool =
  ## Queue a statement and its run tag together, or neither: the two lists
  ## must stay index for index.
  if not queue.add(statement):
    return false
  if not tags.add(tag):
    queue.removeAt(queue.len - 1)
    return false
  true

proc ownerTag(ownerId: int64; attempts: int): string =
  $ownerId & "\t" & $attempts

proc parseOwnerTag(tag: string; ownerId: var int64; attempts: var int): bool =
  ## Never raises: called while a failed batch is being settled.
  let parts = tag.split('\t')
  if parts.len != 2:
    return false
  try:
    ownerId = parseBiggestInt(parts[0])
    attempts = parseInt(parts[1])
    true
  except ValueError:
    false

proc requeueOwnersLocked(statements, tags: openArray[string]): int =
  ## The ``users`` upserts of a batch that rolled back, put BACK AT THE
  ## FRONT of the queue for the next pass, in their original order. Called
  ## with ``writerLock`` held. Returns how many were put back.
  ##
  ## THE FRONT, NOT THE BACK. An upsert queued while the failed batch was in
  ## flight is newer than the ones it carried; a rename of the same owner is
  ## the case that matters, and replaying the older upsert after it would
  ## leave the stored name stale while the daemon believes the new one is
  ## recorded.
  ##
  ## NOT SETTLED, and NOT counted into ``writerQueued`` a second time: the
  ## row is still on its way, and a flush that was waiting for it waits for
  ## the retry, as it does for a run's end record (``writeRunEnds``). An
  ## upsert past its attempts, or one offered while the writer is stopping,
  ## is counted lost, settles, and its owner is handed back to the daemon
  ## (``takeAbandonedOwners``).
  for i in 0 ..< statements.len:
    var ownerId = 0'i64
    var attempts = 0
    let tagged = i < tags.len and parseOwnerTag(tags[i], ownerId, attempts)
    inc attempts
    if tagged and attempts < MaxRunEndAttempts and not writerStop:
      # Index for index with the tags, or neither; see ``addTagged``.
      if writerUsers.insertAt(result, statements[i]):
        if writerUserTags.insertAt(result, ownerTag(ownerId, attempts)):
          inc result
          continue
        writerUsers.removeAt(result)
    writerOwnersLost += 1
    if tagged:
      discard writerOwnersAbandoned.add($ownerId)

proc addRun(statement, runId: string; attempts: int; at = -1): bool =
  ## Queue a ``runs`` row with its run tag and attempt count, all three or
  ## none: the lists stay index for index. ``at`` inserts before that index
  ## (the front, for a requeue); -1 appends. With ``writerLock`` held.
  let index = if at < 0: writerRuns.len else: at
  if not writerRuns.insertAt(index, statement):
    return false
  if not writerRunTags.insertAt(index, runId):
    writerRuns.removeAt(index)
    return false
  if not writerRunAttempts.insertAt(index, $attempts):
    writerRunTags.removeAt(index)
    writerRuns.removeAt(index)
    return false
  true

proc runQueuedLocked(runId: string): bool =
  ## Whether ``runId``'s ``runs`` row is waiting in the queue -- put back
  ## by a batch that rolled back. With ``writerLock`` held.
  for i in 0 ..< writerRunTags.len:
    if writerRunTags.equalsAt(i, runId):
      return true
  false

type RunRowFate = enum
  rfRequeued    ## back at the front of the queue; neither settled nor lost
  rfHandedBack  ## given up, and owed by the daemon now; settled, not lost
  rfLost        ## gone: settled, counted dropped and charged to its run

proc requeueRunsLocked(statements, runIds, attempts: openArray[string]):
    seq[RunRowFate] =
  ## The ``runs`` rows of a batch that rolled back, put BACK AT THE FRONT of
  ## the queue for the next pass, in their original order, exactly as
  ## ``requeueOwnersLocked`` does for ``users`` upserts and for the same
  ## reasons: the front, so the row is drained ahead of every execution of
  ## its run queued while the batch was in flight; not settled and not
  ## counted queued again, so a flush waiting for it waits for the retry.
  ## Called with ``writerLock`` held. Answers, row for row, whether it was
  ## put back.
  ##
  ## A row past its attempts is given up and handed to the daemon
  ## (``takeAbandonedRuns``), which owes it and queues it again ahead of the
  ## run's next row; it is counted dropped only if the daemon forgets it
  ## unwritten, so a row that reaches the store in the end is never counted
  ## lost. One offered while the writer is stopping has no later pass and
  ## no daemon to take it: it is lost here.
  result = newSeq[RunRowFate](statements.len)
  var front = 0
  for i in 0 ..< statements.len:
    let runId = if i < runIds.len: runIds[i] else: ""
    var tries = 0
    try:
      tries = if i < attempts.len: parseInt(attempts[i]) else: 0
    except ValueError:
      tries = MaxRunEndAttempts
    inc tries
    if runId.len == 0 or writerStop:
      result[i] = rfLost
    elif tries < MaxRunEndAttempts and
        addRun(statements[i], runId, tries, front):
      result[i] = rfRequeued
      inc front
    elif writerRunsAbandoned.add(runId & "\t" & statements[i]):
      result[i] = rfHandedBack
    else:
      result[i] = rfLost

proc tallyCount(entry: string; prefixLen: int): int64 =
  ## The count of one tally entry. Never raises: a caller settles rows
  ## after it, and an entry this module wrote is always a number.
  try: parseBiggestInt(entry[prefixLen .. ^1]) except ValueError: 0

proc tallyLostLocked(tags: openArray[string]) =
  ## Charge the rows of a failed batch to their runs. Called with
  ## ``writerLock`` held. An allocator refusal loses the attribution of that
  ## row, never the daemon-wide count, which the caller has already made.
  for tag in tags:
    if tag.len == 0:
      continue
    let prefix = tag & "\t"
    var found = false
    for i in 0 ..< writerRunLosses.len:
      if writerRunLosses.startsWithAt(i, prefix):
        let count = tallyCount(writerRunLosses.at(i), prefix.len)
        discard writerRunLosses.setAt(i, prefix & $(count + 1))
        found = true
        break
    if not found:
      discard writerRunLosses.add(prefix & "1")

proc takeTallyLocked(runId: string): int64 =
  ## The run's rolled-back rows, and the entry removed. With ``writerLock``.
  let prefix = runId & "\t"
  for i in 0 ..< writerRunLosses.len:
    if writerRunLosses.startsWithAt(i, prefix):
      result = tallyCount(writerRunLosses.at(i), prefix.len)
      writerRunLosses.removeAt(i)
      return

proc drainOnceSerialized() {.gcsafe.}
proc writeBatch(path: string; statements, tags, folds, ownerTags,
                runAttempts: seq[string]; ownerStatements: int) {.gcsafe.}
proc writeRunEnds(path: string; ends: seq[string]) {.gcsafe.}

proc drainOnce() {.gcsafe.} =
  ## ONE DRAIN AT A TIME, and the ordering rule above depends on it.
  ##
  ## Owners are drained ahead of runs and executions so that an execution's
  ## ``owner_uid`` always names a ``users`` row "in the same batch or an
  ## earlier one". An earlier batch TAKEN is not an earlier batch COMMITTED:
  ## the writer's own thread and a flusher (the aggregate publisher, a
  ## ``stats`` query) could each take a batch and write it to SQLite
  ## concurrently, and whichever finished first committed first. A batch
  ## holding only an execution then reached the store before the batch
  ## holding its owner, the schema refused it (``executions.owner_uid names
  ## no users row``), and the whole execution was dropped and counted as a
  ## write failure -- intermittently, and more often the more loaded the
  ## host. ``drainLock`` makes take-to-settle one step. Enqueues never take
  ## it, so the recording path is unaffected; a flusher that arrives
  ## mid-pass waits for that pass, which its settle-wait already did.
  {.cast(gcsafe).}:
    acquire(drainLock)
    try:
      drainOnceSerialized()
    finally:
      release(drainLock)

proc drainOnceSerialized() {.gcsafe.} =
  {.cast(gcsafe).}:
    # THE STATEMENTS COME BACK AS THIS THREAD'S OWN STRINGS. ``takeAll``
    # copies them out of process-owned storage, so what this proc frees on
    # its way out is what this proc allocated; see the head of this module.
    var statements: seq[string] = @[]
    var tags: seq[string] = @[]
    var ownerTags: seq[string] = @[]
    var runAttempts: seq[string] = @[]
    var ends: seq[string] = @[]
    var folds: seq[string] = @[]
    var ownerStatements = 0
    var path = ""
    acquire(writerLock)
    try:
      path = writerPath
      # RUNS, THEN EXECUTIONS, THEN EXTENSION ROWS. The order is the one
      # `batchStatement` has always emitted and it is load-bearing: an
      # extension row's foreign key names its execution, and `foreign_keys`
      # is on, so a row placed before its parent aborts the transaction and
      # takes the parent with it.
      statements = writerUsers.takeAll()
      ownerTags = writerUserTags.takeAll()
      ownerStatements = statements.len
      runAttempts = writerRunAttempts.takeAll()
      for statement in writerRuns.takeAll():
        statements.add(statement)
      for statement in writerExecutions.takeAll():
        statements.add(statement)
      for statement in writerExtensionInserts.takeAll():
        statements.add(statement)
      # The run each of those rows belongs to, in the same order.
      tags = writerRunTags.takeAll()
      for tag in writerExecutionTags.takeAll():
        tags.add(tag)
      for tag in writerExtensionTags.takeAll():
        tags.add(tag)
      # TAKEN UNDER THE SAME LOCK AS THE ROWS. An end is enqueued after the
      # last row of its run, so every one of those rows is in this pass or
      # an earlier one -- and an earlier one has settled, because passes
      # are serialized (``drainLock``).
      ends = writerRunEnds.takeAll()
      folds = writerExecutionFolds.takeAll()
    finally:
      release(writerLock)
    if statements.len == 0 and ends.len == 0:
      return
    if path.len == 0:
      # TAKEN OUT OF THE QUEUE WITH NOWHERE TO PUT THEM. Unreachable while
      # the writer is running -- an enqueue needs ``writerActive`` and the
      # path is cleared only after the drain thread has been joined -- but
      # these rows are gone either way, and a flush waiting on an outcome
      # that has already happened must not wait for it forever.
      acquire(writerLock)
      try:
        writerDropped += int64(statements.len - ownerStatements)
        writerOwnersLost += int64(ownerStatements)
        for tag in ownerTags:
          var ownerId = 0'i64
          var attempts = 0
          if parseOwnerTag(tag, ownerId, attempts):
            discard writerOwnersAbandoned.add($ownerId)
        writerRunEndsLost += int64(ends.len)
        writerSettled += int64(statements.len + ends.len)
        broadcast(writerSettledCond)
      finally:
        release(writerLock)
      return
    if statements.len > 0:
      writeBatch(path, statements, tags, folds, ownerTags, runAttempts,
        ownerStatements)
    if ends.len > 0:
      writeRunEnds(path, ends)

proc noteWriteFailureLocked(error: string): bool =
  ## Records ``error`` as the latest failure's reason. Caller holds
  ## ``writerLock``. Returns true for the FIRST failure since the writer
  ## started, which the caller prints -- once, because a store that is
  ## failing fails on every batch and an unbounded log is an outage of its
  ## own (the learned-estimate writer's rule, ``noteEstimateWriteFailure``).
  let reason = if error.len > 0: error else: "no reason given"
  writerLastFailureLen = min(reason.len, writerLastFailure.len)
  for i in 0 ..< writerLastFailureLen:
    writerLastFailure[i] = reason[i]
  writerFailures == 1

proc reportFirstWriteFailure(what: string; error: string) =
  echo "runquota observation store: a batch of " & what & " was not " &
    "written: " & (if error.len > 0: error else: "no reason given") &
    " (counted as write_failures, its reason kept as last_write_error in " &
    "`runquota inspect observations`, and not printed again)"
  flushFile(stdout)

proc writeBatch(path: string; statements, tags, folds, ownerTags,
                runAttempts: seq[string]; ownerStatements: int) {.gcsafe.} =
  ## One pass's rows, as one transaction, and their outcome recorded.
  ## ``statements`` is the owner upserts, then the ``runs`` rows (one per
  ## entry of ``runAttempts``), then everything else; ``tags`` covers all
  ## but the owner upserts. ``folds`` are the pass's execution fold
  ## records, applied to the published aggregate only if the batch commits.
  {.cast(gcsafe).}:
    # THE SETTLE BELOW IS NOT IN A ``try``/``finally``, AND THAT IS A
    # COUPLING RATHER THAN AN OVERSIGHT. These rows have already left the
    # queue; if this call could raise, they would never settle and every
    # flush waiting on them would park until the epoch changed. It cannot:
    # ``appendStatementsAt`` reaches SQLite through ``sqlite_inproc``, which
    # documents "never raises" and honours it -- a library that was never
    # loaded or a store that will not open comes back as ``ok == false``
    # with the reason in ``error``. If
    # that ever stops being true, ``writerSettled`` and its broadcast have
    # to move into a ``finally`` before the raise is allowed.
    # COMMIT, THEN FOLD, UNDER ONE LOCK. The published aggregate's fold
    # (``aggregate_fold``) must count each committed row once: a seed that
    # ran between this commit and the fold updates below would read these
    # rows and then see them counted again. ``foldedAggregate`` takes the
    # same lock around its seed.
    acquireFoldLock()
    var outcome: SqliteOutcome
    try:
      outcome = appendStatementsAt(path, statements)
      if outcome.ok and folds.len > 0:
        var records = newSeqOfCap[FoldRecord](folds.len)
        for bytes in folds:
          var record: FoldRecord
          if decodeFoldRecord(bytes, record):
            records.add(record)
        noteCommittedLocked(path, records)
    finally:
      releaseFoldLock()
    var first = false
    var requeued = 0
    acquire(writerLock)
    try:
      if outcome.ok:
        writerWritten += int64(statements.len - ownerStatements)
        writerOwnersWritten += int64(ownerStatements)
      else:
        writerFailures += 1
        first = noteWriteFailureLocked(outcome.error)
        # THE OWNER UPSERTS ARE NOT LOST WITH THE BATCH: they go back to the
        # front of the queue (``writerUserTags``). Only one past its
        # attempts is counted in ``writerOwnersLost``.
        requeued = requeueOwnersLocked(statements[0 ..< ownerStatements],
          ownerTags)
        # NOR ARE THE ``runs`` ROWS: every later row of the run names one,
        # so they go back to the front of the queue too. Only one past its
        # attempts is dropped, and handed back to the daemon.
        let runCount = min(runAttempts.len, tags.len)
        let runsBack = requeueRunsLocked(
          statements[ownerStatements ..< ownerStatements + runCount],
          tags[0 ..< runCount], runAttempts)
        # AND EACH LOST ROW IS CHARGED TO ITS RUN, so the run's end record
        # carries it. The owner upserts at the front have no run, and a
        # ``runs`` row put back is not lost.
        var lost: seq[string] = @[]
        var runsKept = 0
        for i in 0 ..< tags.len:
          if i >= runCount or runsBack[i] == rfLost:
            lost.add(tags[i])
          else:
            inc runsKept
            if runsBack[i] == rfRequeued:
              inc requeued
        writerDropped += int64(statements.len - ownerStatements - runsKept)
        tallyLostLocked(lost)
      # EVERY ROW TAKEN ABOVE NOW HAS AN OUTCOME, except the owner upserts
      # and ``runs`` rows put back for the next pass, which settle when that pass (or the last
      # one allowed) records theirs. Counted and announced under the same
      # lock that holds the counters, so a waiter cannot see the wake
      # without the count that justifies it.
      writerSettled += int64(statements.len - requeued)
      broadcast(writerSettledCond)
    finally:
      release(writerLock)
    if first:
      reportFirstWriteFailure($statements.len & " rows", outcome.error)

proc writeRunEnds(path: string; ends: seq[string]) {.gcsafe.} =
  ## The end records taken in this pass, after the pass's rows have
  ## settled, as one transaction of their own: a batch of rows that failed
  ## must not take the record of that failure down with it.
  {.cast(gcsafe).}:
    var entries: seq[RunEndEntry] = @[]
    var malformed = 0
    acquire(writerLock)
    try:
      for text in ends:
        var entry: RunEndEntry
        if not decodeRunEnd(text, entry):
          inc malformed
          continue
        # NOT YET, WHILE THE RUN'S OWN ROW IS WAITING TO BE WRITTEN AGAIN.
        # A ``runs`` row a batch rolled back is back in the queue
        # (``requeueRunsLocked``), and the end record is a no-op beside a
        # run with no row (``runEndInsertStatement``): written now, it would
        # count as written and be gone. It waits for the pass that writes
        # the row, without spending an attempt and without settling.
        if runQueuedLocked(entry.runId) and not writerStop and
            writerRunEnds.add(text):
          continue
        # FOLDED IN NOW AND REMOVED, so a retry below carries the sum and
        # the tally cannot be added a second time.
        entry.droppedObservations += takeTallyLocked(entry.runId)
        entries.add(entry)
      if malformed > 0:
        writerRunEndsLost += int64(malformed)
        writerSettled += int64(malformed)
        broadcast(writerSettledCond)
    finally:
      release(writerLock)
    if entries.len == 0:
      return
    var statements: seq[string] = @[]
    for entry in entries:
      statements.add(runEndInsertStatement(entry.hostId, entry.runId,
        entry.endedAtUnixMillis, entry.droppedObservations))
    # Never raises; see the settle note in ``writeBatch``.
    let outcome = appendStatementsAt(path, statements)
    acquire(writerLock)
    try:
      for entry in entries:
        if outcome.ok:
          writerRunEndsWritten += 1
        else:
          # TRIED AGAIN BY A LATER PASS, NOT SETTLED: a flush waiting for
          # this record waits for the retry, which is what it asked for.
          # A writer that is stopping has no later pass, so it gives up.
          var retry = entry
          retry.attempts += 1
          if retry.attempts < MaxRunEndAttempts and not writerStop and
              writerRunEnds.add(encodeRunEnd(retry)):
            continue
          writerRunEndsLost += 1
        writerSettled += 1
      broadcast(writerSettledCond)
    finally:
      release(writerLock)

proc writerMain() {.thread.} =
  while true:
    sleep(25)
    drainOnce()
    var shouldStop = false
    {.cast(gcsafe).}:
      acquire(writerLock)
      try:
        shouldStop = writerStop
      finally:
        release(writerLock)
    if shouldStop:
      drainOnce()
      break

proc startObservationWriter*(path: string; capacity = 1024) =
  ## Starts the drain thread for ``path``. Passing an empty path leaves the
  ## writer inactive, which is how a degraded or disabled store is
  ## represented: every enqueue then becomes a counted no-op.
  acquire(writerLock)
  try:
    if writerActive:
      return
    writerPath = path
    writerCapacity = max(1, capacity)
    writerUsers.clear()
    writerUserTags.clear()
    writerOwnersAbandoned.clear()
    writerRuns.clear()
    writerRunAttempts.clear()
    writerRunsAbandoned.clear()
    writerExecutions.clear()
    writerExtensionInserts.clear()
    writerRunTags.clear()
    writerExecutionTags.clear()
    writerExtensionTags.clear()
    writerRunEnds.clear()
    writerRunLosses.clear()
    writerRunEndsWritten = 0
    writerRunEndsLost = 0
    writerExecutionFolds.clear()
    writerStop = false
    writerDropped = 0
    writerOwnersWritten = 0
    writerOwnersLost = 0
    writerFailures = 0
    writerLastFailureLen = 0
    writerQueued = 0
    writerWritten = 0
    writerSettled = 0
    # A NEW QUEUE, AND ANY WAITER IS WAITING FOR THE OLD ONE. Bumped and
    # announced under the lock that holds the counters it invalidates.
    writerEpoch += 1
    broadcast(writerSettledCond)
    if path.len == 0:
      return
    writerActive = true
  finally:
    release(writerLock)
  createThread(writerThread, writerMain)

proc observationWriterActive*(): bool =
  acquire(writerLock)
  try:
    writerActive
  finally:
    release(writerLock)

proc enqueueUserRecord*(statement: string;
                        ownerId = 0'i64): bool {.discardable.} =
  ## Queue one ``users`` upsert (``userUpsertStatement``), composed by the
  ## caller from the connection's PEER CREDENTIALS.
  ##
  ## Drained before every other row -- see the head of this module -- and
  ## not subject to the shared capacity, for the reason given at
  ## ``writerUsers``. Returns false when the writer is inactive or the
  ## allocator refused; the caller then leaves the owner unrecorded and
  ## tries again ahead of that owner's next row. ``ownerId`` is the owner
  ## the upsert records: a batch that rolls back requeues the upsert, and
  ## one given up on hands ``ownerId`` back (``takeAbandonedOwners``).
  ## Counted in ``ownerRecordsLost``, never in ``observationsDropped``: it
  ## is not an observation.
  acquire(writerLock)
  try:
    if not writerActive or statement.len == 0:
      writerOwnersLost += 1
      return false
    if not addTagged(writerUsers, writerUserTags, statement,
        ownerTag(ownerId, 0)):
      writerOwnersLost += 1
      return false
    writerQueued += 1
    true
  finally:
    release(writerLock)

proc enqueueRunStatement*(statement, runId: string;
                          countRefusal = true): bool {.discardable.} =
  ## Queue one ``runs`` row already composed (``runInsertStatement``) for
  ## run ``runId``. Returns false when the row was refused (writer
  ## inactive, queue full, or the allocator refused). Never blocks on IO.
  ## A refusal is counted in ``observationsDropped`` unless
  ## ``countRefusal`` is false: a caller that OWES the row and offers it
  ## again counts it once itself, when it gives it up
  ## (``noteObservationsDropped``).
  ##
  ## A REFUSED ROW IS THE CALLER'S TO OWE. Every later row of the run names
  ## it, and ``executions``' foreign key to ``runs`` refuses each one and
  ## its whole batch with it, so the daemon keeps the statement and offers
  ## it again ahead of the run's next row. A row that was queued and then
  ## rolled back with its batch is this writer's to retry
  ## (``requeueRunsLocked``) until it gives up and hands it back
  ## (``takeAbandonedRuns``).
  acquire(writerLock)
  try:
    if not writerActive or statement.len == 0 or
        writerRuns.len + writerExecutions.len >= writerCapacity:
      # Counted either way: an observation offered while capture is off is
      # as lost as one offered to a full queue, and every drop is counted.
      if countRefusal:
        writerDropped += 1
      return false
    if not addRun(statement, runId, 0):
      # The allocator refused. A row nobody can store is as lost as one
      # offered to a full queue, and is counted the same way.
      if countRefusal:
        writerDropped += 1
      return false
    writerQueued += 1
    true
  finally:
    release(writerLock)

proc enqueueRunRow*(row: RunRow): bool {.discardable.} =
  ## ``enqueueRunStatement`` for ``row``.
  # COMPOSED OUTSIDE THE LOCK, on the thread that will free the intermediate
  # string. The recording path must never perturb the work being
  # observed, and a lock held across a formatting call is a lock every other
  # connection worker waits behind.
  enqueueRunStatement(runInsertStatement(row), row.runId)

proc noteObservationsDropped*(count = 1'i64) =
  ## Rows the CALLER declined to queue, counted daemon-wide exactly as a
  ## refusal at the door is: an execution whose run's own row is still
  ## owed would be refused by the store's foreign key and take its batch
  ## down with it, so it is not offered at all.
  if count <= 0:
    return
  acquire(writerLock)
  try:
    writerDropped += count
  finally:
    release(writerLock)

proc enqueueExecutionRow*(row: ExecutionRow): bool {.discardable.} =
  # Composed outside the lock; see `enqueueRunRow`.
  let statement = executionInsertStatement(row)
  # THE PUBLISHED AGGREGATE'S SIDE RECORD, for a row it counts: one with a
  # stats key and a hardware identity (the publisher reads one host and
  # hardware, and `estimateFor` ignores a row with none).
  let fold =
    if row.commandStatsId.len > 0 and row.hardwareId.isSome:
      encodeFoldRecord(FoldRecord(statsKey: row.commandStatsId,
        profile: foldProfileKey(row.hostId, row.hardwareId.get),
        peakRssBytes: row.peakRssBytes))
    else: ""
  acquire(writerLock)
  try:
    if not writerActive or
        writerRuns.len + writerExecutions.len >= writerCapacity:
      # Counted either way: an observation offered while capture is off is
      # as lost as one offered to a full queue, and every drop is counted.
      writerDropped += 1
      return false
    if not addTagged(writerExecutions, writerExecutionTags, statement,
        row.runId):
      writerDropped += 1
      return false
    if fold.len > 0 and not writerExecutionFolds.add(fold):
      # A row the fold would miss would make the published count wrong
      # for as long as the fold lives, so the row goes too, counted as
      # any other refused allocation is.
      writerExecutions.removeAt(writerExecutions.len - 1)
      writerExecutionTags.removeAt(writerExecutionTags.len - 1)
      writerDropped += 1
      return false
    writerQueued += 1
    true
  finally:
    release(writerLock)

proc enqueueExtensionInsert*(statement: string;
                             runId = ""): bool {.discardable.} =
  ## Queue one already-admitted extension insert.
  ##
  ## THE STATEMENT ARRIVES COMPOSED, and that is the boundary working
  ## rather than a shortcut around it. Composing it needs the registry,
  ## which lives behind the ``ObservationStore`` ref the daemon thread
  ## owns and this writer must never touch; ``admitExtensionRow`` does the
  ## composing on that thread, having made every check
  ## ``insertExtensionRow`` makes. What reaches here is opaque to the
  ## writer, which is exactly what an extension is supposed to be.
  ##
  ## The queue is shared with runs and executions and bounded by the same
  ## capacity, so an extension row can be dropped like any other
  ## observation, and is counted like one.
  ##
  ## ``runId`` is the run of the execution the row joins, so a batch that
  ## loses the row charges the loss to that run.
  acquire(writerLock)
  try:
    if not writerActive or statement.len == 0 or
        writerRuns.len + writerExecutions.len + writerExtensionInserts.len >=
          writerCapacity:
      writerDropped += 1
      return false
    if not addTagged(writerExtensionInserts, writerExtensionTags, statement,
        runId):
      writerDropped += 1
      return false
    writerQueued += 1
    true
  finally:
    release(writerLock)

proc enqueueRunEnd*(hostId, runId: string; endedAtUnixMillis: int64;
                    droppedObservations: int64): bool {.discardable.} =
  ## The daemon saw run ``runId`` end, having counted
  ## ``droppedObservations`` of its observations lost at the door (refused
  ## by a full or inactive queue) or refused as frames. Queues the run's
  ## END RECORD, which the writer composes once every row the run queued
  ## before this call has settled, adding the rows a rolled-back batch took
  ## (see the head of this module). Call it once per run, after the run's
  ## last row.
  ##
  ## Not subject to the queue's capacity, for the reason at
  ## ``writerRunEnds``. False when the writer is inactive or the allocator
  ## refused; the end is then counted in ``observationRunEndsLost``, and the
  ## run reads from its ``runs`` row alone.
  let entry = encodeRunEnd(RunEndEntry(hostId: hostId, runId: runId,
    endedAtUnixMillis: endedAtUnixMillis,
    droppedObservations: max(0'i64, droppedObservations), attempts: 0))
  acquire(writerLock)
  try:
    if not writerActive or runId.len == 0:
      writerRunEndsLost += 1
      return false
    if not writerRunEnds.add(entry):
      writerRunEndsLost += 1
      return false
    writerQueued += 1
    true
  finally:
    release(writerLock)

proc observationRunEndsWritten*(): int64 =
  ## Run end records committed by this writer.
  acquire(writerLock)
  try:
    writerRunEndsWritten
  finally:
    release(writerLock)

proc observationRunEndsLost*(): int64 =
  ## Run end records never written: refused at the door, or refused by the
  ## store on every attempt.
  acquire(writerLock)
  try:
    writerRunEndsLost
  finally:
    release(writerLock)

proc flushObservationWriter*() =
  ## Drains whatever is queued, synchronously, on the CALLER's thread.
  ##
  ## FOR THE READ PATH, NEVER FOR THE WRITE PATH. A query that could not
  ## see an execution the daemon has already recorded would make the store
  ## a system of record only after an unspecified delay, and a caller
  ## cannot tell "not yet flushed" from "never happened". Observation still
  ## does not perturb: this is not on the observation-recording path, it is on the
  ## path of somebody who has just asked a question and is waiting for the
  ## answer anyway.
  ##
  ## "NOBODY IS WAITING" IS THE REAL TEST, and it is what admits the
  ## aggregate publisher's background thread as well as a query: that
  ## thread flushes so the aggregate it is about to compute includes the
  ## run that dirtied the key, and no client's reply is behind it. What the
  ## rule excludes is a caller who is holding up work that has already
  ## finished — a completion report did exactly that until the
  ## shared-memory stats table removed it, at a cost of tens of milliseconds per finished action, and the
  ## count below exists so a test can say so.
  ##
  ## THE CONTRACT IS "EVERY ROW QUEUED BEFORE THIS CALL IS COMMITTED", and
  ## it used to be "the queue was empty when I looked". ``drainOnce`` swaps
  ## the queues under ``writerLock`` and then writes them to SQLite OUTSIDE
  ## it, so for the length of that write the queue is EMPTY and the rows are
  ## UNWRITTEN. A second drainer arriving in that window found nothing and
  ## returned, and the writer's own thread is always a second drainer.
  ##
  ## WHAT THAT COST. ``publishDirtyAggregates`` flushes and then computes an
  ## aggregate, so it computed one over a row that had not committed -- and
  ## the wrong figure was PERMANENT, not late: the key was consumed by the
  ## drain that published it and nothing re-dirties it. A ``stats`` query has
  ## the same exposure on the read path, where a client would be told its
  ## own execution never happened.
  ##
  ## HOW IT IS ANSWERED. Every accepted enqueue increments ``writerQueued``;
  ## every row a pass takes settles exactly once into ``writerSettled``.
  ## A flush reads ``writerQueued``, drains whatever is still queued itself,
  ## and then waits for ``writerSettled`` to catch up with what it read.
  ## Rows queued AFTER the call are none of its business, which is what
  ## bounds the wait.
  ##
  ## WHY NOT HOLD ``writerLock`` ACROSS THE WRITE. That is the other way to
  ## make the queue and the database agree, and it puts every connection
  ## worker's ``enqueueRunRow`` behind a 25-40 ms batch -- the hot-path
  ## perturbation observation must never cause, and the one the
  ## shared-memory stats table work was spent removing.
  ##
  ## WHAT THE WAIT COSTS. In the ordinary case one batch write, which is what
  ## this caller would have paid had it been the thread that took those rows:
  ## the two cases are "I write the batch" and "I wait for the batch
  ## somebody else began a moment ago", and with nothing in flight there is
  ## no wait at all.
  ##
  ## ONE BATCH IS NOT A CEILING, and this comment used to say it was. Several
  ## drainers can be in flight against ONE SQLite file -- the writer's own
  ## thread, the aggregate publisher, and every thread that has just asked a
  ## question -- and SQLite serialises writers, so under the ``.timeout 5000``
  ## in ``sqlite_cli``'s preamble each of those batches waits for the one
  ## ahead of it. A flush's target can therefore settle only after several
  ## batches have run IN SEQUENCE. That is a latency nuance and not a defect:
  ## the wait is still finite, because ``writerQueued`` is read ONCE and rows
  ## queued after that reading are none of this call's business, and every
  ## caller on this path is a reader who is already waiting for an answer.
  ##
  ## THAT LAST CLAUSE HOLDS ONLY IF THE CALLER HOLDS NOTHING ELSE. The wait
  ## includes waiting for a retention pass's delete to commit, so a caller
  ## that flushed while holding ``runquotad``'s daemon-wide request lock
  ## made every other client wait on the prune as well -- which is what the
  ## ``stats`` and sizing handlers did until 2026-11-18. The daemon now
  ## drains for them before the lock is taken (``drainBeforeAnswering``).
  ## NEVER CALL THIS UNDER A LOCK SOMEBODY ELSE IS WAITING FOR.
  var running = false
  var target = 0'i64
  var epoch = 0'i64
  acquire(writerLock)
  try:
    writerFlushes += 1
    running = writerActive
    target = writerQueued
    epoch = writerEpoch
  finally:
    release(writerLock)
  if not running:
    return
  drainOnce()
  acquire(writerLock)
  try:
    while writerSettled < target and writerEpoch == epoch:
      wait(writerSettledCond, writerLock)
  finally:
    release(writerLock)

proc observationWriterFlushes*(): int64 =
  ## Synchronous drains taken so far, by anybody, on any thread.
  ##
  ## THE POINT IS THAT IT MUST NOT SCALE WITH COMPLETED WORK. One drain per
  ## query and one per publication batch are expected; one per finished
  ## lease is the defect this counter was added to make visible.
  acquire(writerLock)
  try:
    writerFlushes
  finally:
    release(writerLock)

proc observationsDropped*(): int64 =
  acquire(writerLock)
  try:
    writerDropped
  finally:
    release(writerLock)

proc observationsWritten*(): int64 =
  acquire(writerLock)
  try:
    writerWritten
  finally:
    release(writerLock)

proc ownerRecordsWritten*(): int64 =
  ## ``users`` upserts committed by this writer.
  acquire(writerLock)
  try:
    writerOwnersWritten
  finally:
    release(writerLock)

proc takeAbandonedOwners*(): seq[int64] =
  ## The owners whose ``users`` upsert this writer gave up on since the last
  ## call, each once. The daemon marks them unrecorded so a fresh upsert is
  ## queued ahead of their next row.
  acquire(writerLock)
  try:
    for text in writerOwnersAbandoned.takeAll():
      try:
        result.add(parseBiggestInt(text))
      except ValueError:
        discard
  finally:
    release(writerLock)

proc takeAbandonedRuns*(): seq[tuple[runId, statement: string]] =
  ## The ``runs`` rows this writer gave up on since the last call, each
  ## once, with the statement that writes them. The daemon owes each one
  ## that belongs to a run still open and queues it again ahead of that
  ## run's next row.
  acquire(writerLock)
  try:
    for text in writerRunsAbandoned.takeAll():
      let tab = text.find('\t')
      if tab > 0:
        result.add((runId: text[0 ..< tab], statement: text[tab + 1 .. ^1]))
  finally:
    release(writerLock)

proc ownerRecordsLost*(): int64 =
  ## ``users`` upserts refused at the door, or given up on after their
  ## batches failed ``MaxRunEndAttempts`` times or the writer stopped.
  acquire(writerLock)
  try:
    writerOwnersLost
  finally:
    release(writerLock)

proc observationWriteFailures*(): int64 =
  acquire(writerLock)
  try:
    writerFailures
  finally:
    release(writerLock)

proc observationLastWriteError*(): string =
  ## Why the latest failed batch failed, as SQLite said it (truncated to 512
  ## bytes); empty while ``observationWriteFailures`` is zero.
  acquire(writerLock)
  try:
    result = newString(writerLastFailureLen)
    for i in 0 ..< writerLastFailureLen:
      result[i] = writerLastFailure[i]
  finally:
    release(writerLock)

proc stopObservationWriter*() =
  ## Flushes what is queued and joins the drain thread.
  var running = false
  acquire(writerLock)
  try:
    running = writerActive
    writerStop = true
  finally:
    release(writerLock)
  if not running:
    return
  joinThread(writerThread)
  acquire(writerLock)
  try:
    writerActive = false
    writerPath = ""
  finally:
    release(writerLock)
