## The fleet store's ClickHouse tables are derived from the artifact a host
## ships: one table per artifact table, the same columns in the same order,
## each typed by SQLite's affinity rules, ordered by the store's primary key;
## `users` additionally keyed by the host that described the owner.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Every artifact table exists in ClickHouse with exactly the artifact's
##   columns, in order, and its sorting key is the store's primary key.
##   Mutation: a column dropped or reordered in the derivation, or the key
##   taken from somewhere else.
## * Types follow the affinity rules: integer columns are `Int64`, text
##   columns `String`, a column SQLite allows to be NULL is `Nullable`, and
##   a key column never is. Mutations: the INT rule dropped (an integer
##   column comes out `String`); nullability ignored.
## * `users` is keyed by (`host_id`, `owner_uid`). Mutation: the host column
##   not added.
## * Creating the schema twice changes nothing and fails nothing.
## * MIGRATED AT START. (The cases alter `retry_of`, a column no rollup
##   reads: ClickHouse refuses to drop one a materialized view reads.) A column the store gained is added; a column whose
##   type changed, or a table whose key changed, is refused by name; a fleet
##   store recorded at a newer version than the hub's is refused before
##   anything is changed; the versions are recorded once. Mutations: the
##   column not added; the type compared by name only; the version gate
##   removed.
##
## NO MOCKS: the host library builds the artifact; a real ClickHouse server
## holds the tables (hub-tests/support/clickhouse_fixture).

import std/[strutils, unittest]

import runquota_observation_store
import runquota_fleet_hub
import support/clickhouse_fixture

const Database = "runquota_fleet"

proc columnsOf(ch: ClickHouse; table: string): seq[(string, string)] =
  let answer = ch.execute("SELECT name, type FROM system.columns WHERE " &
    "database = {d:String} AND table = {t:String} ORDER BY position " &
    "FORMAT TSV", [("param_d", stringParam(Database)),
    ("param_t", stringParam(table))])
  for line in answer.strip().splitLines():
    let f = line.split('\t')
    if f.len == 2:
      result.add((f[0], f[1]))

proc sortingKeyOf(ch: ClickHouse; table: string): string =
  ch.execute("SELECT sorting_key FROM system.tables WHERE database = " &
    "{d:String} AND name = {t:String} FORMAT TSV",
    [("param_d", stringParam(Database)), ("param_t", stringParam(table))]).
    strip()

suite "the fleet store's tables":
  var ch: ClickHouseFixture
  setup:
    ch = startClickHouse()
  teardown:
    ch.stop()

  test "one table per artifact table, its columns and key":
    var detail = ""
    let tables = artifactTables(detail)
    checkpoint detail
    check tables.len > 10
    check createFleetSchema(ch.client, Database) == ""
    for table in tables:
      let got = ch.client.columnsOf(table.name)
      var want: seq[(string, string)] = @[]
      for c in table.columns:
        want.add((c.name, c.chType))
      checkpoint table.name
      check got == want
      check ch.client.sortingKeyOf(table.name) == table.key.join(", ")

  test "the types follow SQLite's affinity, and keys are never Nullable":
    check createFleetSchema(ch.client, Database) == ""
    let executions = ch.client.columnsOf("executions")
    var types: seq[string] = @[]
    for (name, kind) in executions:
      types.add(name & ":" & kind)
    checkpoint types.join(" ")
    check ("execution_id", "String") in executions
    check ("host_id", "String") in executions
    check ("started_at_unix_millis", "Int64") in executions
    # A column the store allows to be NULL.
    check ("exit_status", "Int64") in executions           # NOT NULL in the store
    check ("cpu_user_millis", "Nullable(Int64)") in executions
    check ch.client.sortingKeyOf("executions") == "host_id, execution_id"
    # Nothing in any sorting key is Nullable.
    var detail = ""
    for table in artifactTables(detail):
      let columns = ch.client.columnsOf(table.name)
      for key in table.key:
        for (name, kind) in columns:
          if name == key:
            checkpoint table.name & "." & name
            check not kind.startsWith("Nullable")

  test "users is keyed by the host that described the owner":
    check createFleetSchema(ch.client, Database) == ""
    let users = ch.client.columnsOf("users")
    check users.len > 0
    if users.len > 0:
      check users[0] == ("host_id", "String")
    check ch.client.sortingKeyOf("users") == "host_id, owner_uid"

  test "creating the schema twice changes nothing":
    check createFleetSchema(ch.client, Database) == ""
    let before = ch.client.execute("SELECT name, create_table_query FROM " &
      "system.tables WHERE database = {d:String} ORDER BY name FORMAT TSV",
      [("param_d", stringParam(Database))])
    check createFleetSchema(ch.client, Database) == ""
    let after = ch.client.execute("SELECT name, create_table_query FROM " &
      "system.tables WHERE database = {d:String} ORDER BY name FORMAT TSV",
      [("param_d", stringParam(Database))])
    check before == after
    check createFleetSchema(ch.client, "not-plain; DROP") != ""

  proc versionRows(ch: ClickHouse): string =
    ch.execute("SELECT spine_version, hub_revision FROM " & Database &
      ".hub_schema FORMAT TSV").strip()

  test "a column the store gained is added, once recorded":
    check createFleetSchema(ch.client, Database) == ""
    check ch.client.versionRows() == $spineSchemaVersion & "\t" &
      $hubSchemaRevision
    discard ch.client.execute("ALTER TABLE " & Database & ".executions " &
      "DROP COLUMN retry_of")
    discard ch.client.execute("ALTER TABLE " & Database & ".ingest_batches " &
      "DROP COLUMN unshipped_pruned")
    check ("retry_of", "Nullable(String)") notin
      ch.client.columnsOf("executions")
    check createFleetSchema(ch.client, Database) == ""
    check ("retry_of", "Nullable(String)") in
      ch.client.columnsOf("executions")
    check ("unshipped_pruned", "Map(String, Int64)") in
      ch.client.columnsOf("ingest_batches")
    check ch.client.versionRows() == $spineSchemaVersion & "\t" &
      $hubSchemaRevision

  test "a changed type or key is refused by name":
    check createFleetSchema(ch.client, Database) == ""
    discard ch.client.execute("ALTER TABLE " & Database & ".executions " &
      "MODIFY COLUMN retry_of Nullable(Int64)")
    let typed = createFleetSchema(ch.client, Database)
    checkpoint typed
    check "executions.retry_of is Nullable(Int64)" in typed
    discard ch.client.execute("DROP TABLE " & Database & ".executions")
    discard ch.client.execute("CREATE TABLE " & Database & ".executions " &
      "(host_id String) ENGINE = MergeTree ORDER BY tuple()")
    let keyed = createFleetSchema(ch.client, Database)
    checkpoint keyed
    check "executions is ordered by ()" in keyed

  test "a newer fleet store is refused before anything changes":
    check createFleetSchema(ch.client, Database) == ""
    discard ch.client.execute("INSERT INTO " & Database & ".hub_schema " &
      "(spine_version, hub_revision) VALUES (" & $(spineSchemaVersion + 1) &
      ", " & $hubSchemaRevision & ")")
    discard ch.client.execute("ALTER TABLE " & Database & ".executions " &
      "DROP COLUMN retry_of")
    let refused = createFleetSchema(ch.client, Database)
    checkpoint refused
    check "newer than this hub's" in refused
    check ("retry_of", "Nullable(String)") notin
      ch.client.columnsOf("executions")
    discard ch.client.execute("INSERT INTO " & Database & ".hub_schema " &
      "(spine_version, hub_revision) VALUES (" & $spineSchemaVersion &
      ", " & $(hubSchemaRevision + 1) & ")")
    discard ch.client.execute("DELETE FROM " & Database & ".hub_schema " &
      "WHERE spine_version > " & $spineSchemaVersion)
    check "newer than this hub's" in createFleetSchema(ch.client, Database)
