## The store-file narrower's finding reaches the store only through the
## daemon.
##
## On Windows the narrower runs on a thread of its own and, when it finds a
## store file it cannot narrow, turns capture off. It used to do that by
## writing the store itself, which was wrong twice over: the report string
## was allocated on the narrower's thread and freed after that thread had
## exited (under ORC that frees into a heap that no longer exists), and the
## write was made under a lock no other writer of the report held. Now the
## narrower only RECORDS what it found, in process-owned memory, and a daemon
## thread applies it under the daemon-wide lock.
##
## The narrower thread is Windows-only, so these cases drive the hand-off it
## uses, which is the same on every platform:
##   1. A finding recorded on another thread, which then exits, leaves the
##      store exactly as it was (capture on, no report).
##   2. Applying it on this thread turns capture off with a report naming the
##      files, and consumes it.
##   3. A store whose capture is already off keeps its report.
##   4. Only the first finding is kept until it is applied.
##   5. Reading the store's report applies a waiting finding first.
## The daemon's own hooks (its capture gate, and a store still being
## verified) are libs/runquota_daemon/tests/t_daemon_applies_the_narrower_finding.nim.
##
## Test-double policy: none; a real observation store in a temporary
## directory and a real thread.

import std/[os, strutils, tempfiles, unittest]

import runquota_observation_store
import runquota_daemon/store_files

proc recordingThread(text: string) {.thread.} =
  {.cast(gcsafe).}:
    recordStoreFileFinding(text)

proc recordFromAnotherThread(exposed: string) =
  ## Records ``exposed`` on a thread that exits before this returns, as the
  ## narrower's pass does.
  var thread: Thread[string]
  createThread(thread, recordingThread, exposed)
  joinThread(thread)

suite "the narrower's finding is applied by the daemon, not by the narrower":
  var dir = ""
  var store: ObservationStore = nil
  setup:
    dir = createTempDir("rq_finding_", "")
    store = openObservationStore(dir / "observations.sqlite3")
    # Nothing waiting from a prior case: any open store takes a leftover.
    applyStoreFileFinding(openObservationStore(dir / "drain.sqlite3"))
  teardown:
    store = nil
    removeDir(dir)

  test "a finding recorded on another thread leaves the store untouched":
    check store.captureEnabled
    let reportBefore = store.report
    recordFromAnotherThread("observations.sqlite3-wal: readable by others")
    check storeFileFindingPending()
    check store.captureEnabled
    check store.report == reportBefore

  test "the daemon applies it: capture off, the report names the files":
    recordFromAnotherThread("observations.sqlite3-shm: readable by others")
    applyStoreFileFinding(store)
    check not store.captureEnabled
    checkpoint(store.report)
    check "observations.sqlite3-shm: readable by others" in store.report
    check "capture disabled" in store.report
    check not storeFileFindingPending()

  test "a store whose capture is already off keeps its report":
    store.degradeCapture("the earlier reason")
    recordFromAnotherThread("x: readable by others")
    applyStoreFileFinding(store)
    check store.report == "the earlier reason"
    check not storeFileFindingPending()

  test "only the first finding is kept until it is applied":
    recordFromAnotherThread("first: readable by others")
    recordFromAnotherThread("second: readable by others")
    applyStoreFileFinding(store)
    check "first: readable by others" in store.report
    check "second" notin store.report

  test "reading the store's report applies a waiting finding first":
    recordFromAnotherThread("y: readable by others")
    let report = observationStoreReport(store)
    check "y: readable by others" in report
    check not store.captureEnabled
