## The fleet store's tables in ClickHouse, DERIVED from the artifact a host
## ships, never written by hand.
##
## WHY DERIVED. Every fleet table mirrors the observation store's spine table
## for table and column for column: a figure named like a local one means
## exactly what the local one means (Fleet-Store FS-6, in docs/database.md
## "Shipping to the fleet store"). A hand-written copy of the spine's schema
## would drift from it at the next migration. So the hub builds an empty
## artifact with the very code a host uses (`createArtifactSchema`), reads
## each table's columns and primary key back from SQLite, and maps them:
##
## | SQLite declared type | ClickHouse |
## |---|---|
## | contains `INT` | `Int64` |
## | contains `REAL`, `FLOA` or `DOUB` | `Float64` |
## | anything else (`TEXT`, `BLOB`, none) | `String` |
##
## A column SQLite allows to be NULL is `Nullable(...)`, except a primary-key
## column, which is the table's merge key and therefore never NULL.
##
## Every table is a `ReplacingMergeTree` ordered by its merge key, the
## primary key in the store: two inserts of one immutable row collapse at the
## next merge, the second line behind the hub's anti-join (Fleet-Store
## § Inserting by the lattice). A table without a primary key is a plain
## `MergeTree`, ordered by nothing in particular.
##
## The HUB'S OWN TABLES, the host registry and the record of received
## artifacts, are created with them (`registry.registryTableStatements`).
##
## The HUB'S OWN COLUMNS: `users` gains `host_id`, so the hub keys an owner
## by (`host_id`, `owner_uid`) on every platform and one host can only
## describe its own view of an owner (FS-9).

import std/[os, strutils, tempfiles]

import runquota_observation_store
import ./clickhouse
import ./registry

type
  HubColumn* = object
    name*: string
    chType*: string
      ## The ClickHouse type, `Nullable(...)` included.
    sqliteType*: string
      ## The type SQLite declares, which decides how a value is written back
      ## to SQLite (a `blob` column takes bytes, a text column text).
    hubOnly*: bool
      ## A column the hub adds (`users.host_id`), absent from SQLite.

  HubTable* = object
    name*: string
    columns*: seq[HubColumn]
    key*: seq[string]
      ## The merge key, in primary-key order; empty when the table has none.

proc outputLines(outcome: SqliteOutcome): seq[string] =
  for line in outcome.output.splitLines():
    if line.len > 0:
      result.add(line)

proc clickhouseTypeOf*(declared: string): string =
  ## A SQLite declared type, mapped as the module header states. The rules
  ## are SQLite's own affinity rules for INTEGER and REAL
  ## (https://www.sqlite.org/datatype3.html#determination_of_column_affinity),
  ## in their order.
  let t = declared.toUpperAscii
  if "INT" in t:
    "Int64"
  elif "CHAR" in t or "CLOB" in t or "TEXT" in t:
    "String"
  elif "BLOB" in t or t.len == 0:
    "String"
  elif "REAL" in t or "FLOA" in t or "DOUB" in t:
    "Float64"
  else:
    # NUMERIC affinity: the spine declares none, and a value that is not an
    # integer would not round-trip through Int64, so keep it as text.
    "String"

proc describeTable*(path, name: string; detail: var string): HubTable =
  ## `name`'s columns and primary key in the SQLite file `path`, mapped as
  ## the module header states. `result.name` is empty, with `detail` set,
  ## when the table cannot be read or uses a name the hub cannot.
  if not clickhouse.isPlainIdentifier(name):
    detail = "a table has a name the hub cannot use: " & name
    return
  let info = runSqlite(path, "select name || '|' || type || '|' || " &
    "\"notnull\" || '|' || pk from pragma_table_info(" & encodeText(name) &
    ") order by cid;")
  if not info.ok:
    detail = info.error.strip()
    return
  var table = HubTable(name: name)
  var keyed: seq[(int, string)] = @[]
  for line in info.outputLines:
    let f = line.split('|')
    if f.len != 4 or not clickhouse.isPlainIdentifier(f[0]):
      detail = "unreadable column of " & name & ": " & line
      return
    let pk = parseInt(f[3])
    let base = clickhouseTypeOf(f[1])
    let nullable = f[2] == "0" and pk == 0
    table.columns.add(HubColumn(name: f[0], sqliteType: f[1],
      chType: if nullable: "Nullable(" & base & ")" else: base))
    if pk > 0:
      keyed.add((pk, f[0]))
  if table.columns.len == 0:
    detail = "no table " & name
    return
  for i in 1 .. keyed.len:
    for (n, column) in keyed:
      if n == i:
        table.key.add(column)
  table

proc artifactTables*(detail: var string): seq[HubTable] =
  ## The artifact format's tables, as a host builds them now, in name order.
  ## Empty, with `detail` set, when the empty artifact cannot be built or
  ## read.
  let dir = createTempDir("rq-hub-ddl-", "")
  defer:
    try: removeDir(dir)
    except OSError: discard
  let path = dir / "artifact.sqlite"
  if not createArtifactSchema(path, detail):
    return @[]
  let names = runSqlite(path, "select name from sqlite_master where type = " &
    "'table' and name not like 'sqlite_%' order by name;")
  if not names.ok:
    detail = names.error.strip()
    return @[]
  for name in names.outputLines:
    var table = describeTable(path, name, detail)
    if table.name.len == 0:
      return @[]
    if name == "users":
      # FS-9: the hub keys an owner by the host that described it.
      table.columns.insert(HubColumn(name: "host_id", chType: "String",
        hubOnly: true), 0)
      table.key.insert("host_id", 0)
    result.add(table)

proc createTableStatement*(table: HubTable; database: string): string =
  ## `CREATE TABLE IF NOT EXISTS`, so a hub that restarts finds its tables.
  ## Every name in it is a plain identifier (`artifactTables` refused any
  ## other), so nothing a host shipped is in this text.
  var columns: seq[string] = @[]
  for c in table.columns:
    columns.add(c.name & " " & c.chType)
  let engine =
    if table.key.len > 0:
      "ReplacingMergeTree ORDER BY (" & table.key.join(", ") & ")"
    else:
      "MergeTree ORDER BY tuple()"
  "CREATE TABLE IF NOT EXISTS " & database & "." & table.name & " (" &
    columns.join(", ") & ") ENGINE = " & engine

proc createFleetSchema*(ch: ClickHouse; database: string): string =
  ## The database and every artifact table in it. "" on success, otherwise
  ## why not. Idempotent.
  if not clickhouse.isPlainIdentifier(database):
    return "not a plain database name: " & database
  var detail = ""
  let tables = artifactTables(detail)
  if tables.len == 0:
    return "the artifact format could not be read: " & detail
  try:
    discard ch.execute("CREATE DATABASE IF NOT EXISTS " & database)
    for table in tables:
      discard ch.execute(createTableStatement(table, database))
    for statement in registryTableStatements(database):
      discard ch.execute(statement)
  except ClickHouseError as error:
    return error.msg
  ""
