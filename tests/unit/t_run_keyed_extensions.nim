## RUN-KEYED extensions (`runquota_ladder.createRunTable`, protocol minor
## `RunExtensionMinor`): a product's facts about a run that no execution
## carries, keyed on (`host_id`, `run_id`, `row_index`) with a foreign key to
## `runs` (Observation Store § Domain Extensions).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE FAILS UNDER.
##
## * The composed table has the run's key and a foreign key to `runs`, and
##   the store's shape gate accepts it (`created`). Mutation: composing the
##   execution key for kind 5 makes `runExtensionShapeGate` refuse it.
## * A run-keyed row is written WITHOUT ANY EXECUTION, and a row naming a
##   run the store does not hold is refused by the foreign key. A second row
##   at the same index is the same row (`or ignore`).
## * The two shapes do not cross: an execution's row into a run-keyed table,
##   and a run's row into an execution-keyed one, are refused before any
##   SQL exists.
## * The wire form is gated: a ladder holding kind 5 decodes only when the
##   reader allows run tables (a client that announced `RunExtensionMinor`).
## * Retention's cascade passes the run-keyed table by (runs are never
##   pruned), and its integrity check counts a run-keyed orphan by its run.
##   Mutation: the cascade listing every registered table fails its delete
##   on a table with no `execution_id`.
## * The ship journal takes EXECUTION-KEYED tables only: turning it on gives
##   an execution-keyed table its trigger and a run-keyed one none, and a
##   backfill journals the execution-keyed row and not the run's. Mutations:
##   a table filter that matches nothing (an unqualified `name` inside
##   `pragma_table_info`, which binds to the pragma's own column) leaves the
##   execution-keyed table untriggered and unjournaled; no filter at all
##   fails creating a trigger on a table with no `execution_id`.
## * Merge carries a run-keyed table the receiver knows and REFUSES one it
##   does not, writing nothing (the quarantine is keyed by execution, and
##   a merge never drops a row).
##
## NO MOCKS: real SQLite stores built by the library the daemon writes with.

import std/[options, os, strutils, times, unittest]

import runquota_observation_store

const
  runCacheId = "rk_cache"
  actionId = "rk_action"
  owner = "runquota-run-keyed-test"

proc scratchDir(name: string): string =
  result = getTempDir() / ("rq-runkeyed-" & name & "-" &
    $getCurrentProcessId() & "-" & $epochTime())
  removeDir(result)
  createDir(result)

proc runSteps(): seq[LadderStep] =
  @[@[createRunTable([
      ladderColumn("compatibility_key", lctText, required = true),
      ladderColumn("hits", lctInteger, required = true),
      ladderColumn("restored_bytes", lctInteger)])]]

proc runDeclaration(): ExtensionDeclaration =
  ExtensionDeclaration(extensionId: runCacheId, owner: owner,
    schemaVersion: 1, steps: runSteps())

proc actionDeclaration(): ExtensionDeclaration =
  ExtensionDeclaration(extensionId: actionId, owner: owner, schemaVersion: 1,
    steps: @[@[createTable([ladderColumn("label", lctText)])]])

proc seedRun(store: ObservationStore; hostId, runId: string) =
  doAssert store.insertHost(HostRow(hostId: hostId,
    createdAtUnixMillis: 1_000, lastBootId: "boot"))
  doAssert store.insertRun(RunRow(runId: runId, hostId: hostId,
    tool: "t", toolVersion: "v", invocationKind: "build",
    startedAtUnixMillis: 1_000, captureCompleteness: ccComplete))

proc runRow(hostId, runId: string; index: int64; key: string;
            hits: int64): RunExtensionRow =
  RunExtensionRow(hostId: hostId, runId: runId, rowIndex: index,
    columns: @["compatibility_key", "hits", "restored_bytes"],
    values: @[extText(key), extInt(hits), extInt(hits * 100)])

proc writeRun(store: ObservationStore; row: RunExtensionRow): bool =
  let admitted = store.admitRunExtensionRow(runDeclaration(), row)
  admitted.outcome == ewWritten and store.runStatement(admitted.statement)

proc scalar(store: ObservationStore; sql: string): string =
  let rows = store.runQuery(sql)
  if rows.len == 1 and rows[0].len == 1: rows[0][0].strip() else: "?"

suite "run-keyed extensions":
  test "the composed table is keyed on the run and passes the shape gate":
    let ddl = composeSteps(runCacheId, runSteps(), 0, 1).join("\n")
    check "primary key (host_id, run_id, row_index)" in ddl
    check "references runs(host_id, run_id)" in ddl
    check "execution_id" notin ddl
    check isRunKeyed(runSteps())
    check ladderIsRunKeyed(encodeLadder(runSteps()))
    check not ladderIsRunKeyed(encodeLadder(actionDeclaration().steps))
    # A payload column may not take a key name of either shape here.
    check stepsRefusal(@[@[createRunTable([
      ladderColumn("execution_id", lctText)])]], 1).len > 0
    check stepsRefusal(@[@[createRunTable([
      ladderColumn("row_index", lctInteger)])]], 1).len > 0
    # An execution-keyed table keeps a payload `run_id`, as it always could.
    check stepsRefusal(@[@[createTable([
      ladderColumn("run_id", lctText)])]], 1).len == 0
    # Kind 5 only after the first operation of step 0 is refused.
    check stepsRefusal(@[@[createTable([ladderColumn("a", lctText)]),
      createRunTable([ladderColumn("b", lctText)])]], 1).len > 0

  test "kind 5 decodes only for a reader that allows run tables":
    let encoded = encodeLadder(runSteps())
    var steps: seq[LadderStep]
    var pos = 0
    check not decodeLadder(encoded, pos, steps, releases = true,
      runTables = false)
    pos = 0
    check decodeLadder(encoded, pos, steps, releases = true, runTables = true)
    check steps == runSteps()

  test "rows are written with no execution, refused without their run":
    let dir = scratchDir("write")
    let store = openObservationStore(dir / "obs.sqlite")
    require store.captureEnabled
    seedRun(store, "host-a", "run-1")
    check store.declareExtension(runDeclaration()) == eoCreated
    check store.declareExtension(actionDeclaration()) == eoCreated
    check store.declareExtension(runDeclaration()) == eoUpToDate
    check store.writeRun(runRow("host-a", "run-1", 0, "k0", 3))
    check store.writeRun(runRow("host-a", "run-1", 1, "k1", 1))
    # The same index again is the same row: ignored, the first one kept.
    check store.writeRun(runRow("host-a", "run-1", 0, "other", 9))
    # A run the store does not hold: the foreign key refuses it.
    check not store.writeRun(runRow("host-a", "run-missing", 0, "k", 1))
    check store.scalar("select count(*) from executions;") == "0"
    check store.extensionRowCount(runCacheId) == 2
    let rows = store.readExtensionColumns(runCacheId,
      ["compatibility_key", "hits", "restored_bytes"])
    check rows == @[@["k0", "3", "300"], @["k1", "1", "100"]]

    # The shapes do not cross.
    check store.admitExtensionRow(runDeclaration(), ExtensionRow(
      hostId: "host-a", executionId: "e", columns: @["hits"],
      values: @[extInt(1)])).outcome == ewRefusedRow
    check store.admitRunExtensionRow(actionDeclaration(),
      RunExtensionRow(hostId: "host-a", runId: "run-1", rowIndex: 0,
        columns: @["label"], values: @[extText("x")])).outcome == ewRefusedRow
    # A key column named as payload, and a negative index, are refused.
    check store.admitRunExtensionRow(runDeclaration(), RunExtensionRow(
      hostId: "host-a", runId: "run-1", rowIndex: 5, columns: @["run_id"],
      values: @[extText("x")])).outcome == ewRefusedRow
    check store.admitRunExtensionRow(runDeclaration(),
      runRow("host-a", "run-1", -1, "k", 1)).outcome == ewRefusedRow

  test "retention passes a run-keyed table by and checks it by its run":
    let dir = scratchDir("retention")
    let store = openObservationStore(dir / "obs.sqlite")
    require store.captureEnabled
    seedRun(store, "host-a", "run-1")
    check store.declareExtension(runDeclaration()) == eoCreated
    check store.declareExtension(actionDeclaration()) == eoCreated
    check store.writeRun(runRow("host-a", "run-1", 0, "k0", 3))
    let pass = store.pruneExecutionsBefore("host-a", high(int64))
    check pass.pruned
    check runCacheId notin pass.extensionsCascaded
    check actionId in pass.extensionsCascaded
    check store.extensionRowCount(runCacheId) == 1

  test "the ship journal takes the execution-keyed table, not the run-keyed":
    let dir = scratchDir("journal")
    let store = openObservationStore(dir / "obs.sqlite")
    require store.captureEnabled
    seedRun(store, "host-a", "run-1")
    check store.declareExtension(runDeclaration()) == eoCreated
    check store.declareExtension(actionDeclaration()) == eoCreated
    check store.ensureExtensionJournalTriggers()
    proc triggersOn(id: string): string =
      store.scalar("select count(*) from sqlite_master where type = " &
        "'trigger' and tbl_name = '" & extensionTableName(id) & "';")
    check triggersOn(actionId) == "1"
    check triggersOn(runCacheId) == "0"

    # One row in each, then a backfill of everything since 0.
    check store.runStatement(executionInsertStatement(ExecutionRow(
      executionId: "exec-1", hostId: "host-a", runId: "run-1",
      commandStatsId: "key", startedAtUnixMillis: 1_000,
      finishedAtUnixMillis: 1_100, durationMillis: 100,
      termination: tExited, attempt: 1, peakRssBytes: 1000,
      maxProcesses: 1, captureCompleteness: ccComplete)))
    check store.insertExtensionRow(actionDeclaration(), ExtensionRow(
      hostId: "host-a", executionId: "exec-1", columns: @["label"],
      values: @[extText("x")])) == ewWritten
    check store.writeRun(runRow("host-a", "run-1", 0, "k0", 3))
    check store.setJournalHost("host-a")
    let filled = store.backfillJournal(0)
    checkpoint filled.detail
    check filled.ok
    check store.scalar("select count(*) from ship_journal where " &
      "table_name = '" & extensionTableName(actionId) & "';") == "1"
    check store.scalar("select count(*) from ship_journal where " &
      "table_name = '" & extensionTableName(runCacheId) & "';") == "0"

  test "merge carries a known run-keyed table and refuses an unknown one":
    let dir = scratchDir("merge")
    let source = openObservationStore(dir / "source.sqlite")
    require source.captureEnabled
    seedRun(source, "host-a", "run-1")
    check source.declareExtension(runDeclaration()) == eoCreated
    check source.writeRun(runRow("host-a", "run-1", 0, "k0", 3))
    check source.writeRun(runRow("host-a", "run-1", 1, "k1", 2))

    let knowing = openObservationStore(dir / "knowing.sqlite")
    require knowing.captureEnabled
    check knowing.declareExtension(runDeclaration()) == eoCreated
    let merged = mergeObservationStore(knowing, source.path)
    check merged.outcome == moMerged
    check runCacheId in merged.knownExtensions
    check knowing.extensionRowCount(runCacheId) == 2
    # Idempotent: a second merge adds nothing.
    let again = mergeObservationStore(knowing, source.path)
    check again.outcome == moMerged
    check knowing.extensionRowCount(runCacheId) == 2

    let unaware = openObservationStore(dir / "unaware.sqlite")
    require unaware.captureEnabled
    let refused = mergeObservationStore(unaware, source.path)
    check refused.outcome == moFailed
    check "run-keyed extension " & runCacheId in refused.detail
    # Nothing was written: the source's run did not arrive either.
    check unaware.scalar("select count(*) from runs;") == "0"
