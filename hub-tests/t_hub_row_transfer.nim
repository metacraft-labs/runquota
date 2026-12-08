## Rows move between SQLite and ClickHouse without changing: every value of
## every storage class, as SQLite would compare it (`IS`, and `typeof`).
## The hub's ingest is a merge of SQLite files whose rows it keeps in
## ClickHouse (Fleet-Store § Inserting by the lattice), so a value that
## changed on the way would be a different fact.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Hostile values round-trip SQLite -> ClickHouse -> SQLite exactly: text
##   with separators, quotes, backslashes, newlines and non-ASCII; the empty
##   string and a long one; int64's extremes; floats that need 17 digits, a
##   subnormal and extremes; every byte value in a blob, the empty blob;
##   NULL. Mutations: floats rendered at 15 digits; a blob column written
##   back as text; NULL read as an empty string.
## * Only the rows whose keys are asked for come back, keys of hostile bytes
##   included, and the keys travel outside the query text. Mutation: the
##   key filter dropped.
## * A real artifact's every table round-trips, row for row (the shape the
##   conformance gate needs). Mutation: the table list or a column dropped.
## * The hub's own columns (`users.host_id`) are filled on the way in and
##   filter on the way out. Mutation: the filter dropped.
##
## NO MOCKS: the host library writes the artifact; a real ClickHouse server.

import std/[os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_observation_store
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture]

const
  Database = "runquota_fleet"
  ProbeSchema = "create table probe (k text not null, n integer not " &
    "null, t text, i integer, r real, b blob, primary key (k, n));"

proc sqlite(path, sql: string): string =
  let r = runSqlScript(path, sql)
  doAssert r.ok, sql & ": " & r.error
  r.output.strip()

proc hexText(s: string): string =
  "cast(x'" & s.toHex & "' as text)"

proc probeRows(): seq[string] =
  ## `values` tuples for the probe table: the module header's hostile set.
  var long = ""
  for i in 0 ..< 10_000:
    long.add(char(ord('a') + i mod 26))
  var allBytes = ""
  for b in 0 .. 255:
    allBytes.add(char(b))
  @[
    "(" & hexText("a|b\tc\nd'e\\f\"g") & ", 1, " & hexText("x|y\n'z\\") &
      ", -9223372036854775808, 0.1, x'" & allBytes.toHex & "')",
    "(" & hexText("ключ ✓") & ", 9223372036854775807, " & hexText("") &
      ", 9223372036854775807, 0.30000000000000004, x'')",
    "('long', -1, " & hexText(long) & ", 0, 1.7976931348623157e308, " &
      "x'00')",
    "('nulls', 0, null, null, null, null)",
    "('small', 2, 'plain', -1, 5e-324, x'ff00')",
    "('third', 3, '1', 1, -0.3333333333333333, x'31')",
    "('big', 4, 'NULL', 42, -2.2250738585072014e-308, x'4e554c4c')"]

suite "rows between SQLite and ClickHouse":
  var ch: ClickHouseFixture
  var db: ClickHouse
  var dir = ""
  setup:
    ch = startClickHouse()
    doAssert createFleetSchema(ch.client, Database) == ""
    db = ch.client
    db.database = Database
    dir = createTempDir("rq_hub_transfer_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc probeTable(path: string): HubTable =
    var detail = ""
    result = describeTable(path, "probe", detail)
    doAssert result.name == "probe", detail
    discard db.execute(createTableStatement(result, Database))

  test "hostile values round-trip exactly":
    let a = dir / "a.sqlite"
    discard sqlite(a, ProbeSchema & "insert into probe values " &
      probeRows().join(", ") & ";")
    let table = probeTable(a)
    check db.insertFromSqlite(table, a) == probeRows().len
    let b = dir / "b.sqlite"
    discard sqlite(b, ProbeSchema)
    check db.fetchAllIntoSqlite(table, b) == probeRows().len
    let same = sqlite(b, "attach database '" & a & "' as a; " &
      "select count(*) from a.probe x join main.probe y on x.k is y.k and " &
      "x.n is y.n and x.t is y.t and x.i is y.i and x.r is y.r and " &
      "x.b is y.b and typeof(x.t) = typeof(y.t) and typeof(x.i) = " &
      "typeof(y.i) and typeof(x.r) = typeof(y.r) and typeof(x.b) = " &
      "typeof(y.b);")
    check same == $probeRows().len
    check sqlite(b, "select count(*) from probe;") == $probeRows().len

  test "only the rows whose keys are asked for come back":
    let a = dir / "a.sqlite"
    discard sqlite(a, ProbeSchema & "insert into probe values " &
      probeRows().join(", ") & ";")
    let table = probeTable(a)
    check db.insertFromSqlite(table, a) == probeRows().len
    let wanted = dir / "wanted.sqlite"
    discard sqlite(wanted, "create table w (k text, n integer); insert " &
      "into w values (" & hexText("a|b\tc\nd'e\\f\"g") & ", 1), ('nulls', " &
      "0), ('absent', 7), ('nulls', 99);")
    let keys = keysOf(wanted, "w", ["k", "n"], table.key, table)
    check keys.count == 4
    let b = dir / "b.sqlite"
    discard sqlite(b, ProbeSchema)
    check db.fetchIntoSqlite(table, b, keys) == 2
    check sqlite(b, "select n from probe order by n;") == "0\n1"

  test "a real artifact's every table round-trips":
    let artifacts = buildArtifacts(dir / "host", defaultSpec("host-transfer"))
    check artifacts.len == 1
    let artifact = artifacts[0]
    var detail = ""
    let tables = artifactTables(detail)
    check tables.len > 10
    let dump = dir / "dump.sqlite"
    check createArtifactSchema(dump, detail)
    var nonEmpty = 0
    var fetched: seq[HubRows] = @[]
    for table in tables:
      let inserted = db.insertFromSqlite(table, artifact,
        hubValues = [("host_id", "host-transfer")])
      fetched.add(db.fetchAllRows(table))
      check fetched[^1].rows.len == inserted
      if inserted > 0:
        inc nonEmpty
    # One transaction, so a child table may come before its parent.
    writeIntoSqlite(dump, fetched)
    for table in tables:
      var columns: seq[string] = @[]
      for c in table.columns:
        if not c.hubOnly:
          columns.add(c.name)
      let query = "select " & canonicalRowExpression(columns) & " from " &
        table.name & " order by 1;"
      checkpoint table.name
      check sqlite(artifact, query) == sqlite(dump, query)
    # The artifact is not trivially empty: hosts, users, hardware, the
    # identity rows, runs, executions and a CPU profile.
    check nonEmpty >= 9
    # One profiled execution per run (support/artifacts).
    check sqlite(dump, "select count(*) from execution_cpu_profiles;") ==
      $defaultSpec("host-transfer").runs

  test "the hub's own columns are filled on the way in and filter out":
    let artifact = buildArtifacts(dir / "host", defaultSpec("h-a"))[0]
    var detail = ""
    var users: HubTable
    for table in artifactTables(detail):
      if table.name == "users":
        users = table
    check users.columns[0].hubOnly
    let n = db.insertFromSqlite(users, artifact, hubValues = [("host_id", "h-a")])
    check n > 0
    check db.insertFromSqlite(users, artifact,
      hubValues = [("host_id", "h-b")]) == n
    check db.execute("SELECT count() FROM users WHERE host_id = 'h-b'").
      strip() == $n
    let dump = dir / "dump.sqlite"
    check createArtifactSchema(dump, detail)
    check db.fetchAllIntoSqlite(users, dump,
      hubFilter = [("host_id", "h-a")]) == n
