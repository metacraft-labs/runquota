## A declaration that waits out SQLite's busy timeout leaves the store open.
##
## REGRESSION TEST FOR reprobuild-pm
## ``issues/2026-11-20-runquota-declaration-busy-timeout-behind-a-prune-degrades-the-store.md``.
##
## THE PROPERTY. OS-4 degrades a store that cannot be WRITTEN. A
## ``begin immediate`` that is refused because another connection held the
## write lock for longer than the 5 s busy timeout -- a retention delete over
## a large store -- is a statement that could not run NOW, not a store that
## cannot be written. It used to publish ``ssUnwritable``, which turns capture
## off for the whole host on the strength of one declaration. It must answer
## ``unavailable`` (retryable) and leave the store ``ssOpen``, and the same
## declaration must succeed once the lock is free.
##
## HOW THE LOCK IS HELD. A real second connection, on a thread of its own,
## runs ``begin immediate`` followed by a recursive-CTE count long enough to
## outlast the busy timeout, then commits. No mock: real SQLite, real file,
## real lock. The test checks the holder really held the lock beyond the
## timeout (the declaration took at least the busy timeout to fail), so it
## cannot pass vacuously on a fast machine.
##
## THE HOLD IS SIZED BY TIME, MEASURED ON THIS MACHINE. The holder's row
## count used to be a constant (30 M rows, about 14 s on the machine it was
## sized on), and on faster CPUs -- GitHub's arm64 and macOS runners, the
## Windows runner -- the holder finished inside the 5 s busy timeout, so the
## declaration got the lock and the vacuity check failed. The count is now
## calibrated before the hold: the same recursive count is timed over
## ``CalibrationRows`` rows, and the holder counts enough rows for
## ``HoldMultiple`` busy timeouts at that rate. Every check is unchanged; a
## machine whose speed changes mid-test still fails the vacuity check rather
## than passing it.

import std/[atomics, os, strutils, tempfiles, times, unittest]

import runquota_observation_store

const
  BusyTimeoutSeconds = 5.0
    ## SQLite's busy timeout on the store's connections
    ## (`runquota_core/sqlite_inproc`, `busyTimeoutMillis`).
  HoldMultiple = 3.0
    ## How many busy timeouts the holder's work lasts at the measured rate:
    ## the margin for a rate that varies with load during the hold.
  CalibrationRows = 2_000_000
    ## Rows counted to measure the rate: about 1 s on the machine the old
    ## constant was sized on (~2.2 M rows/s in a debug build).
  MinimumHoldRows = 30_000_000
    ## Never fewer than the old constant: calibration only ever lengthens
    ## the hold on a machine faster than the one it was sized on.
  declaredExtension = "busytimeout_new"
  declaredOwner = "runquota-busy-timeout"

var
  holderLocked: Atomic[bool]
  holderDone: Atomic[bool]
  holdRows: int
    ## Set by `calibratedHoldRows` before the holder starts; read by it.

proc extensionDdl(extensionId: string): string =
  "create table " & extensionTableName(extensionId) & " (\n" &
  "  host_id text not null,\n" &
  "  execution_id text not null,\n" &
  "  note text not null,\n" &
  "  primary key (host_id, execution_id),\n" &
  "  foreign key (host_id, execution_id)\n" &
  "    references executions(host_id, execution_id)\n);"

proc countSql(rows: int): string =
  "with recursive c(x) as (select 1 union all select x + 1 from c " &
    "where x < " & $rows & ") select count(*) from c;\n"

proc calibratedHoldRows(path: string): int =
  ## Rows the holder counts to hold the write lock for `HoldMultiple` busy
  ## timeouts on THIS machine: the same statement is timed over
  ## `CalibrationRows` rows first, on the same file, outside any
  ## transaction.
  let began = epochTime()
  let outcome = runSqlite(path, countSql(CalibrationRows))
  let took = max(epochTime() - began, 0.001)
  doAssert outcome.ok, "calibration count failed: " & outcome.error
  let perSecond = float(CalibrationRows) / took
  result = max(MinimumHoldRows,
    int(perSecond * BusyTimeoutSeconds * HoldMultiple))
  echo "calibration: ", CalibrationRows, " rows in ",
    formatFloat(took, ffDecimal, 3), " s (", int(perSecond),
    " rows/s); the holder counts ", result, " rows"

proc hold(path: string) {.thread.} =
  {.cast(gcsafe).}:
    holderLocked.store(true)
    discard runSqlite(path, "begin immediate;\n" & countSql(holdRows) &
      "commit;\n")
    holderDone.store(true)

suite "declare_extension_busy_timeout":
  test "a declaration that outwaits the write lock is unavailable, not a degrade":
    let dir = createTempDir("rq-busy-", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "observations.sqlite3"
    let store = openObservationStore(path)
    doAssert store.captureEnabled, store.report
    holdRows = calibratedHoldRows(path)
    holderLocked.store(false)
    holderDone.store(false)
    var holder: Thread[string]
    createThread(holder, hold, path)
    while not holderLocked.load(): sleep(1)
    sleep(300)   # let `begin immediate` take the lock

    let began = epochTime()
    let outcome = store.declareExtension(ExtensionDeclaration(
      extensionId: declaredExtension, owner: declaredOwner,
      schemaVersion: 1, migrations: @[extensionDdl(declaredExtension)]))
    let waited = epochTime() - began
    let doneWhenAnswered = holderDone.load()
    let statusAfter = store.status
    let errorAfter = store.lastError
    # The holder is joined: its CTE is sized to end in bounded time.
    joinThread(holder)

    check waited >= 4.5
    check not doneWhenAnswered   # the lock really outlasted the declaration
    check "locked" in errorAfter
    check outcome == eoUnavailable
    check statusAfter == ssOpen
    check store.captureEnabled
    # The store is still usable, and the declaration succeeds when retried.
    check store.declareExtension(ExtensionDeclaration(
      extensionId: declaredExtension, owner: declaredOwner,
      schemaVersion: 1, migrations: @[extensionDdl(declaredExtension)])) ==
      eoCreated
