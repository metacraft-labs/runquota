## THE MEMORY FIGURES IN THE STORE (schema 19): what a run's processes could
## not give back, whether that was read to the end of the run, the peak of its
## cgroup, and why a row is not complete.
##
## A figure that was not measured is NULL and stays apart from 0 everywhere,
## on rows from before the columns too. A store of the version before is
## carried over with its rows unchanged.
##
## No mocks: real SQLite files. The version-18 store is built by the ladder's
## own first 18 steps, as `openObservationStore` runs them.

import std/[options, os, strutils, times, unittest]

import runquota_observation_store

proc scratchDir(name: string): string =
  result = getTempDir() / ("runquota-obs-" & name & "-" &
    $getCurrentProcessId() & "-" & $epochTime())
  removeDir(result)
  createDir(result)

proc one(path, sql: string): string =
  let answer = runSqlite(path, sql)
  doAssert answer.ok, answer.error
  answer.output.strip()

proc storeAt(path: string; version: int) =
  for step in 0 ..< version:
    var prelude = ""
    doAssert migrationPrelude(path, int64(step) + 1, prelude)
    discard one(path, "begin immediate;\n" & prelude & migrations[step] &
      "\npragma user_version = " & $(step + 1) & ";\ncommit;")

const
  ParentRows = """
insert into hosts (host_id, created_at_unix_millis, last_boot_id)
  values ('h', 1, 'b');
insert into runs (run_id, host_id, tool, tool_version, invocation_kind,
    started_at_unix_millis, capture_completeness)
  values ('r', 'h', 't', '1', 'test', 1, 'complete');
"""
  OldColumns = "execution_id, host_id, run_id, command_stats_id, " &
    "started_at_unix_millis, finished_at_unix_millis, duration_millis, " &
    "exit_status, termination, attempt, peak_rss_bytes, max_processes, " &
    "major_page_faults, capture_completeness"

proc oldRow(id: string; extraColumns = ""; extraValues = ""): string =
  "insert into executions (" & OldColumns & extraColumns & ") values ('" & id &
    "', 'h', 'r', 'k', 10, 20, 10, 0, 'exited', 1, 4096, 3, 5, 'complete'" &
    extraValues & ");"

proc execution(id: string): ExecutionRow =
  ExecutionRow(executionId: id, hostId: "h", runId: "r", commandStatsId: "k",
    startedAtUnixMillis: 10, finishedAtUnixMillis: 20, durationMillis: 10,
    termination: tExited, attempt: 1, peakRssBytes: 4096, maxProcesses: 1,
    captureCompleteness: ccComplete)

suite "the memory figures of a run":
  test "a store at 18 with rows opens at 19, and its rows are unchanged":
    let dir = scratchDir("figures-migrate")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "observations.sqlite"
    storeAt(path, 18)
    discard one(path, ParentRows & oldRow("old"))
    check one(path, "pragma user_version;") == "18"
    let old = "select " & OldColumns.replace(", ", " || '|' || ") &
      " from executions where execution_id = 'old';"
    let before = one(path, old)
    check before.len > 0

    let store = openObservationStore(path)
    check store.status == ssOpen
    check one(path, "pragma user_version;") == "19"
    check one(path, old) == before
    check one(path, "select count(*) from executions where need_bytes is null " &
      "and need_covers_run is null and leaf_peak_bytes is null and " &
      "leaf_swap_peak_bytes is null and stated_memory_bytes is null and " &
      "capture_reason is null;") == "1"
    let rows = store.readExecutions()
    check rows.len == 1
    check rows[0].needBytes.isNone
    check rows[0].leafPeakBytes.isNone
    check rows[0].leafSwapPeakBytes.isNone
    check rows[0].statedMemoryBytes.isNone
    check rows[0].captureReason.isNone

  test "what was measured comes back, and what was not is no zero":
    let dir = scratchDir("figures-round-trip")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "observations.sqlite"
    let store = openObservationStore(path)
    discard one(path, ParentRows)
    var whole = execution("a-whole")
    whole.needBytes = some(3'i64 shl 30)
    whole.needCoversRun = true
    whole.leafPeakBytes = some(7'i64 shl 30)
    whole.leafSwapPeakBytes = some(0'i64)
    whole.statedMemoryBytes = some(8'i64 shl 30)
    whole.captureReason = some("moved|'out'")
    check store.insertExecution(whole)
    var bound = execution("b-bound")
    bound.needBytes = some(0'i64)
    check store.insertExecution(bound)
    # A cover without a need says nothing, and must not cost the row.
    var none = execution("c-none")
    none.needCoversRun = true
    check store.insertExecution(none)

    let rows = store.readExecutions()
    check rows.len == 3
    check rows[0].needBytes == some(3'i64 shl 30)
    check rows[0].needCoversRun
    check rows[0].leafPeakBytes == some(7'i64 shl 30)
    check rows[0].leafSwapPeakBytes == some(0'i64)
    check rows[0].statedMemoryBytes == some(8'i64 shl 30)
    check rows[0].captureReason == some("moved|'out'")
    check rows[1].needBytes == some(0'i64)
    check not rows[1].needCoversRun
    check rows[1].leafPeakBytes.isNone
    check rows[1].leafSwapPeakBytes.isNone
    check rows[1].statedMemoryBytes.isNone
    check rows[2].needBytes.isNone
    check not rows[2].needCoversRun
    check one(path, "select count(*) from executions where " &
      "need_covers_run is null;") == "1"

  test "the table refuses a cover without a need, and a need without one":
    let dir = scratchDir("figures-check")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "observations.sqlite"
    check openObservationStore(path).status == ssOpen
    discard one(path, ParentRows)
    for (columns, values) in [(", need_covers_run", ", 1"),
        (", need_bytes", ", 5"), (", need_bytes, need_covers_run", ", 5, 2"),
        (", need_bytes, need_covers_run", ", -1, 1"),
        (", leaf_peak_bytes", ", -1"), (", leaf_swap_peak_bytes", ", -1"),
        (", stated_memory_bytes", ", 0")]:
      checkpoint columns & values
      let refused = runSqlite(path, oldRow("bad", columns, values))
      check not refused.ok
      check "constraint" in refused.error.toLowerAscii
    # The control: the same row with both.
    check runSqlite(path,
      oldRow("good", ", need_bytes, need_covers_run", ", 5, 0")).ok
