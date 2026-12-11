## A declaration that waits out SQLite's busy timeout leaves the store open.
##
## REGRESSION TEST: a declaration that timed out behind a prune used to
## degrade the whole store.
##
## THE PROPERTY. Degrade-never-fail degrades a store that cannot be WRITTEN. A
## ``begin immediate`` that is refused because another connection held the
## write lock for longer than the 5 s busy timeout -- a retention delete over
## a large store -- is a statement that could not run NOW, not a store that
## cannot be written. It used to publish ``ssUnwritable``, which turns capture
## off for the whole host on the strength of one declaration. It must answer
## ``unavailable`` (retryable) and leave the store ``ssOpen``, and the same
## declaration must succeed once the lock is free.
##
## HOW THE LOCK IS HELD. A real second connection -- the ``sqlite3`` tool in a
## child process, ``tests/support/sqlite_lock_holder`` -- takes
## ``begin immediate`` and keeps it until this test releases it. No mock: real
## SQLite, real file, real lock. The test releases it only once the
## declaration has answered, so the hold outlasts the busy timeout on every
## machine. It used to be held by a recursive CTE counting a fixed number of
## rows, and a fast enough machine (a Linux ARM64 CI runner in release mode,
## an Apple M4 in debug mode) finished the count inside the timeout: the
## declaration then took the lock and succeeded, and the test failed.
##
## THE DEADLINE. The declaration runs on a thread of its own so that a
## declaration that does not give up -- one whose busy wait is far longer
## than 5 s, or never ends -- ends in a failure rather than a hang: at
## ``releaseDeadline`` the test releases the lock anyway, the declaration
## then answers, and the checks below report how long it waited and that the
## lock was gone when it did. The deadline is far past the busy timeout, so
## it is never what ends a passing run. (A declaration that does not wait at
## all fails ``waited >= 4.5`` instead.)
##
## The checks stay anti-vacuous: the declaration must have waited at least
## the busy timeout (the lock really was contended) and the lock must still
## have been held when it answered.
##
## THE DECLARING THREAD OUTLIVES WHAT IT ALLOCATED. The declaration writes
## the store's ``lastError`` on that thread, so the string belongs to that
## thread's ORC region, and the store frees it on this one when it goes.
## Freeing a block after the thread that allocated it has exited
## dereferences a region that died with the thread
## (``runquota_core/process_owned`` explains the mechanism; the daemon's
## capture opener parks for the same reason). Joined straight after it
## answered, the thread was gone before the store was destroyed, and the
## Windows CI leg crashed with SIGSEGV twice where that free happens: once
## inside ``addToSharedFreeList``, called from the store's destructor, and
## once in ``closePooledConnections``, the call that follows it (a write
## into freed memory fails wherever that memory is used next). So the
## thread parks once it has answered, and is released and joined only after
## the store and everything holding it have been destroyed.

import std/[atomics, monotimes, os, osproc, strutils, tempfiles, times, unittest]

import runquota_observation_store
import ../../../tests/support/sqlite_lock_holder

const
  releaseDeadline = initDuration(seconds = 60)
    ## How long the holder keeps the lock if the declaration never answers:
    ## twelve times the 5 s busy timeout.
  declaredExtension = "busytimeout_new"
  declaredOwner = "runquota-busy-timeout"

type
  DeclarationRun = object
    ## What the declaring thread was given and what it observed. The main
    ## thread does not touch it -- nor the store it names -- between
    ## ``createThread`` and ``joinThread``, so the store's reference is used
    ## by one thread at a time.
    store: ObservationStore
    outcome: ExtensionOutcome
    waited: Duration

var
  declarationAnswered: Atomic[bool]
  declarerMayExit: Atomic[bool]
    ## Set once everything the declaring thread allocated has been freed.

proc extensionSteps(): seq[LadderStep] =
  @[@[createTable([ladderColumn("note", lctText, required = true)])]]

proc declaration(): ExtensionDeclaration =
  ExtensionDeclaration(extensionId: declaredExtension, owner: declaredOwner,
    schemaVersion: 1, steps: extensionSteps())

proc declare(run: ptr DeclarationRun) {.thread.} =
  {.cast(gcsafe).}:
    let began = getMonoTime()
    run.outcome = run.store.declareExtension(declaration())
    run.waited = getMonoTime() - began
    declarationAnswered.store(true)
    # Parked, touching nothing, until this thread's allocations are freed.
    while not declarerMayExit.load():
      sleep(10)

suite "declare_extension_busy_timeout":
  test "a declaration that outwaits the write lock is unavailable, not a degrade":
    let dir = createTempDir("rq-busy-", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    declarationAnswered.store(false)
    declarerMayExit.store(false)
    var declarer: Thread[ptr DeclarationRun]
    var declarerStarted = false
    try:
      # Everything the declaring thread allocated into -- the store and
      # `run`, which holds it -- is destroyed at the end of this block, while
      # the thread is still parked.
      block:
        let path = dir / "observations.sqlite3"
        let store = openObservationStore(path)
        doAssert store.captureEnabled, store.report

        let ready = dir / "locked"
        let holder = startSqliteLockHolder(path, ready)
        var released = false
        defer:
          if not released:
            holder.abandonSqliteLock()
          holder.close()
        require awaitSqliteLock(ready)

        var run = DeclarationRun(store: store)
        createThread(declarer, declare, addr run)
        declarerStarted = true
        var doneWhenAnswered = true
        try:
          let deadline = getMonoTime() + releaseDeadline
          while not declarationAnswered.load() and getMonoTime() < deadline:
            sleep(10)
          # Whether the lock was given up before the declaration answered:
          # only the deadline does that.
          doneWhenAnswered = not declarationAnswered.load()
          releaseSqliteLock(holder)
          released = true
        finally:
          # The declaring thread writes into `run`, which lives in this
          # block, and uses the store and the connection pool the defers
          # close: it must have answered -- and so stopped using all of them
          # -- before any of them goes, on a failure path too. Ending the
          # hold is what lets a waiting declaration end.
          if not released:
            holder.abandonSqliteLock()
            released = true
          while not declarationAnswered.load():
            sleep(10)
        let waited = run.waited.inMilliseconds.float / 1000.0
        let statusAfter = store.status
        let errorAfter = store.lastError

        check waited >= 4.5
        check not doneWhenAnswered   # the lock really outlasted the declaration
        check "locked" in errorAfter
        check run.outcome == eoUnavailable
        check statusAfter == ssOpen
        check store.captureEnabled
        # The store is still usable, and the declaration succeeds when retried.
        check store.declareExtension(declaration()) == eoCreated
    finally:
      if declarerStarted:
        declarerMayExit.store(true)
        joinThread(declarer)
