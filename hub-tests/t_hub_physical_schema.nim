## The fleet store's physical schema (hub schema revision 4): the types,
## time aliases, partitions and indexes the hub derives from the spine, and
## the migration that brings a populated revision-3 store to them.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * The content-address ids (`hardware_id`, `repository_id`, `task_id`,
##   `project_id`) are `FixedString(71)` wherever a base table has them; the
##   opaque ids stay `String`; the rollups keep `String` keys. Mutations: the
##   id rule dropped; it applied to every `*_id`; it applied to the rollups.
## * A text column the spine restricts to a list is `LowCardinality(String)`;
##   one it does not restrict is not. Mutation: the CHECK reading dropped, or
##   applied to every text column.
## * Each non-NULL `<x>_unix_millis` column of a base table has an `<x>`
##   `DateTime64(3)` ALIAS that reads the same instant. Mutations: the alias
##   stored instead of computed; the wrong source column.
## * The event tables are partitioned by month of their start time and carry
##   the minmax and bloom-filter indexes; the identity tables are not
##   partitioned. Mutations: the partition or an index dropped.
## * A value of the wrong length for a `FixedString(71)` column is refused by
##   the hub's writer, never padded (ClickHouse pads a shorter one written
##   as SQL text, which the hub never does). Mutation: the length check
##   dropped.
## * MIGRATING A POPULATED REVISION-3 STORE. A store holding ingested rows is
##   put in the revision-3 form, then the hub starts: every table reaches the
##   new form, every row reads back exactly as before (the store's canonical
##   digest), the rollups are not fed twice, revision 4 is recorded, and a
##   second start changes nothing. Mutation: the swap
##   skipped. (Leaving the rollups' views running during the copy changes
##   nothing: the copy goes into a table no view reads.)
## * A revision-3 store holding an id that does not fit `FixedString(71)` is
##   refused by name: no table is swapped for that one, its rows stay, and
##   the store stays at revision 3. Mutation: the failed copy swapped anyway.
##
## NO MOCKS: the host library builds the artifacts, the hub ingests them,
## and a real ClickHouse server holds the store
## (hub-tests/support/clickhouse_fixture).

import std/[os, strutils, tempfiles, unittest]

import runquota_observation_store
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture, hub_fixture]

const
  Now = 20_000'i64 * 86_400_000 + 3_600_000
  Database = "fleet"

proc typeOf(db: ClickHouse; table, column: string): string =
  db.execute("SELECT type FROM system.columns WHERE database = currentDatabase() " &
    "AND table = {t:String} AND name = {c:String} FORMAT TSV",
    [("param_t", stringParam(table)), ("param_c", stringParam(column))]).strip()

proc kindOf(db: ClickHouse; table, column: string): string =
  db.execute("SELECT default_kind FROM system.columns WHERE database = " &
    "currentDatabase() AND table = {t:String} AND name = {c:String} FORMAT TSV",
    [("param_t", stringParam(table)), ("param_c", stringParam(column))]).strip()

proc partitionOf(db: ClickHouse; table: string): string =
  db.execute("SELECT partition_key FROM system.tables WHERE database = " &
    "currentDatabase() AND name = {t:String} FORMAT TSV",
    [("param_t", stringParam(table))]).strip()

proc indexesOf(db: ClickHouse; table: string): string =
  db.execute("SELECT arrayStringConcat(arraySort(groupArray(type || ':' || " &
    "expr)), ' ') FROM system.data_skipping_indices WHERE database = " &
    "currentDatabase() AND table = {t:String} FORMAT TSV",
    [("param_t", stringParam(table))]).strip()

proc q(db: ClickHouse; sql: string): string =
  db.execute(sql & " FORMAT TSV").strip()

suite "the fleet store's physical schema":
  var ch: ClickHouseFixture
  var dir = ""
  var db: ClickHouse
  var hosts: seq[RegisteredHost]
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_physical_", "")
    doAssert createFleetSchema(ch.client, Database) == ""
    db = ch.client
    db.database = Database
    discard db.addHost("one", "host-one", Now)
    discard db.addHost("two", "host-two", Now)
    hosts = db.loadRegistry().hosts
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc ingestAll() =
    for host in hosts:
      let artifact = buildArtifacts(dir / host.hostId,
        defaultSpec(host.hostId))[0]
      let r = db.ingestArtifact(host, artifact,
        createTempDir("scratch_", "", dir), Now)
      doAssert r.refusal == "", r.refusal & " " & r.detail

  proc toRevision3() =
    ## The store as a revision-3 hub left it: every table in its logical
    ## form, the rollups' views running, revision 3 recorded.
    var detail = ""
    let logical = fleetTables(detail, physical = false)
    doAssert logical.len > 0, detail
    for table in logical:
      let failure = rebuildTable(db, Database, table)
      doAssert failure == "", failure
    for statement in rollupViewStatements(Database):
      discard db.execute(statement)
    discard db.execute("TRUNCATE TABLE hub_schema")
    discard db.execute("INSERT INTO hub_schema (spine_version, " &
      "hub_revision) VALUES (" & $spineSchemaVersion & ", 3)")

  test "content-address ids are FixedString(71); opaque ids and rollup keys are String":
    check db.typeOf("executions", "hardware_id") == "Nullable(FixedString(71))"
    check db.typeOf("executions", "task_id") == "Nullable(FixedString(71))"
    check db.typeOf("tasks", "task_id") == "FixedString(71)"
    check db.typeOf("tasks", "repository_id") == "FixedString(71)"
    check db.typeOf("repositories", "repository_id") == "FixedString(71)"
    check db.typeOf("hardware_identities", "hardware_id") == "FixedString(71)"
    check db.typeOf("host_hardware", "hardware_id") == "FixedString(71)"
    check db.typeOf("projects", "project_id") == "FixedString(71)"
    check db.typeOf("runs", "project_id") == "Nullable(FixedString(71))"
    check db.typeOf("executions", "host_id") == "String"
    check db.typeOf("executions", "execution_id") == "String"
    check db.typeOf("executions", "run_id") == "String"
    check db.typeOf("executions", "command_stats_id") == "String"
    check db.typeOf("runs", "workspace_id") == "Nullable(String)"
    check db.typeOf("key_daily", "task_id") == "String"
    check db.typeOf("key_daily", "hardware_id") == "String"

  test "closed vocabularies are LowCardinality, open text is not":
    check db.typeOf("executions", "termination") == "LowCardinality(String)"
    check db.typeOf("executions", "capture_completeness") ==
      "LowCardinality(String)"
    check db.typeOf("users", "principal_kind") == "LowCardinality(String)"
    check db.typeOf("hardware_identities", "disk_class") ==
      "LowCardinality(String)"
    check db.typeOf("execution_cpu_profiles", "source") ==
      "LowCardinality(String)"
    check db.typeOf("tasks", "kind") == "String"
    check db.typeOf("hardware_identities", "os") == "String"

  test "each time has a DateTime64(3) alias that reads the same instant":
    check db.typeOf("executions", "started_at") == "DateTime64(3)"
    check db.kindOf("executions", "started_at") == "ALIAS"
    check db.kindOf("executions", "finished_at") == "ALIAS"
    check db.kindOf("ambient_samples", "sampled_at") == "ALIAS"
    check db.kindOf("ingest_batches", "received_at") == "ALIAS"
    # A nullable time has no alias.
    check db.typeOf("executions", "requested_at") == ""
    ingestAll()
    check db.q("SELECT count() FROM executions WHERE started_at != " &
      "fromUnixTimestamp64Milli(started_at_unix_millis)") == "0"
    check db.q("SELECT count() > 0 FROM executions") == "1"

  test "event tables are partitioned by month and indexed":
    check db.partitionOf("executions") ==
      "toYYYYMM(fromUnixTimestamp64Milli(started_at_unix_millis))"
    check db.partitionOf("runs") ==
      "toYYYYMM(fromUnixTimestamp64Milli(started_at_unix_millis))"
    check db.partitionOf("ambient_samples") ==
      "toYYYYMM(fromUnixTimestamp64Milli(sampled_at_unix_millis))"
    check db.partitionOf("ingest_batches") ==
      "toYYYYMM(fromUnixTimestamp64Milli(received_at_unix_millis))"
    check db.partitionOf("tasks") == ""
    check db.partitionOf("hardware_identities") == ""
    check db.indexesOf("executions") == "bloom_filter:command_stats_id " &
      "bloom_filter:task_id minmax:started_at_unix_millis"
    check db.indexesOf("runs") ==
      "bloom_filter:git_commit minmax:started_at_unix_millis"
    check db.indexesOf("tasks") == ""

  test "an id of the wrong length is refused, never padded":
    # ClickHouse itself pads a shorter value written as SQL text (measured:
    # 26.2), so the guarantee is the hub's writer's: every row the hub
    # stores goes through `encodeRows`, which refuses it (below).
    discard db.execute("INSERT INTO projects (project_id, name) VALUES " &
      "('sha256:short', 'p')")
    check db.q("SELECT length(project_id) FROM projects WHERE name = 'p'") ==
      $contentAddressLength
    let long = "sha256:" & repeat('a', 65)
    expect ClickHouseError:
      discard db.execute("INSERT INTO projects (project_id, name) VALUES ('" &
        long & "', 'p')")
    var detail = ""
    var projects: HubTable
    for table in fleetTables(detail):
      if table.name == "projects":
        projects = table
    var rows = HubRows(table: projects)
    rows.rows.add(@[sqlText("sha256:short"), sqlText("p")])
    expect TransferError:
      discard encodeRows(rows)

  test "a populated revision-3 store migrates with every row unchanged":
    ingestAll()
    let before = db.dumpDigest(dir)
    let rollup = db.q("SELECT sum(sample_count), sum(duration_ms_sum) " &
      "FROM key_daily")
    check rollup != "0\t0"
    toRevision3()
    check db.typeOf("executions", "task_id") == "Nullable(String)"
    check db.partitionOf("executions") == ""
    check db.dumpDigest(dir) == before

    check createFleetSchema(ch.client, Database) == ""
    check db.typeOf("executions", "task_id") == "Nullable(FixedString(71))"
    check db.typeOf("executions", "termination") == "LowCardinality(String)"
    check db.kindOf("executions", "started_at") == "ALIAS"
    check db.partitionOf("executions") ==
      "toYYYYMM(fromUnixTimestamp64Milli(started_at_unix_millis))"
    check db.dumpDigest(dir) == before
    check db.q("SELECT sum(sample_count), sum(duration_ms_sum) " &
      "FROM key_daily") == rollup
    check db.q("SELECT max(hub_revision) FROM hub_schema") == $hubSchemaRevision
    check db.q("SELECT count() FROM system.tables WHERE database = " &
      "currentDatabase() AND name LIKE '%__rev4'") == "0"
    # The rollups are fed again after the migration.
    for host in hosts:
      let more = buildArtifacts(dir / ("more-" & host.hostId),
        ArtifactSpec(host: host.hostId, runs: 1, startedAt: 9_000_000,
          owner: 2001, firstRun: 50))[0]
      let r = db.ingestArtifact(host, more, createTempDir("scratch_", "", dir),
        Now)
      check r.refusal == ""
    check db.q("SELECT sum(sample_count) FROM key_daily") ==
      $(parseInt(rollup.split('\t')[0]) + 4)
    check rollupDrift(db, 3'i64 * 86_400_000) == 0

    let schema = db.q("SELECT name, create_table_query FROM system.tables " &
      "WHERE database = currentDatabase() ORDER BY name")
    check createFleetSchema(ch.client, Database) == ""
    check db.q("SELECT name, create_table_query FROM system.tables WHERE " &
      "database = currentDatabase() ORDER BY name") == schema

  test "an id that does not fit refuses the migration and keeps the store":
    ingestAll()
    toRevision3()
    let tasks = db.q("SELECT count() FROM tasks")
    discard db.execute("INSERT INTO tasks (task_id, repository_id, kind, " &
      "name) SELECT 'sha256:not-a-content-address', repository_id, kind, " &
      "'odd' FROM tasks LIMIT 1")
    let refused = createFleetSchema(ch.client, Database)
    checkpoint refused
    check "tasks" in refused
    check db.typeOf("tasks", "task_id") == "String"
    check db.q("SELECT count() FROM tasks") == $(parseInt(tasks) + 1)
    check db.q("SELECT max(hub_revision) FROM hub_schema") == "3"
    check db.q("SELECT count() FROM system.tables WHERE database = " &
      "currentDatabase() AND name LIKE '%__rev4'") == "0"
