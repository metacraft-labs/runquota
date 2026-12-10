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
## artifacts, are created with them (`registry.registryTables`).
##
## VERSIONED, AND MIGRATED AT START (Fleet-Store § Deployment). The DDL is
## a function of two versions: the spine's schema version, from which the
## artifact tables are derived, and `hubSchemaRevision`, the revision of the
## hub's own DDL. `createFleetSchema` records both in `hub_schema` and, at
## every start:
##
## * refuses a fleet store recorded at a NEWER version than this hub knows
##   (a downgraded hub must not write into a schema it does not know);
## * creates a missing table;
## * adds a missing column (`ALTER TABLE … ADD COLUMN`): the store's
##   migrations add columns, and that is the one change inferred here;
## * replaces every view (`views`) and the rollups' materialized views
##   (`rollups`), which hold no data;
## * refuses any other difference (a column whose type changed, a table
##   whose key changed), naming it, for a migration written by hand. A
##   column the hub no longer derives is left in place: rows are inserted
##   and read by column name, so it is not in the way.
##
## The HUB'S OWN COLUMNS: `users` gains `host_id`, so the hub keys an owner
## by (`host_id`, `owner_uid`) on every platform and one host can only
## describe its own view of an owner (FS-9).

import std/[os, strutils, tempfiles]

import runquota_observation_store
import ./clickhouse
import ./hub_table
import ./readers
import ./registry
import ./rollups
import ./views

export hub_table

const
  hubSchemaRevision* = 3'i64
    ## The revision of the hub's own DDL (its tables and columns beside the
    ## artifact's): raised with every change to it. 2: `reader_registry`.
    ## 3: `hub_checkpoints`, and `ingest_batches.lost_until_unix_millis`.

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
    if table.engine.len > 0:
      table.engine
    elif table.key.len > 0:
      "ReplacingMergeTree ORDER BY (" & table.key.join(", ") & ")"
    else:
      "MergeTree ORDER BY tuple()"
  "CREATE TABLE IF NOT EXISTS " & database & "." & table.name & " (" &
    columns.join(", ") & ") ENGINE = " & engine

proc fleetTables*(detail: var string;
                  extensionTables: openArray[HubTable] = []): seq[HubTable] =
  ## Every table of the fleet store: the artifact's, the hub's own, and
  ## the approved extensions' (`approved`).
  result = artifactTables(detail)
  if result.len > 0:
    result.add(registryTables())
    result.add(readerTables())
    result.add(rollupTables())
    result.add(extensionTables)

proc databaseParam(database: string): (string, string) =
  ("param_d", stringParam(database))

proc unescapeTsv(field: string): string =
  ## A TSV field as ClickHouse escapes it (`\\`, `\t`, `\n`, `\'`, …;
  ## https://clickhouse.com/docs/en/interfaces/formats/TabSeparated).
  var i = 0
  while i < field.len:
    if field[i] == '\\' and i + 1 < field.len:
      inc i
      result.add(case field[i]
        of 't': '\t'
        of 'n': '\n'
        of 'r': '\r'
        of '0': '\0'
        else: field[i])
    else:
      result.add(field[i])
    inc i

proc existingColumns(ch: ClickHouse; database, table: string):
    seq[(string, string)] =
  let answer = ch.execute("SELECT name, type FROM system.columns WHERE " &
    "database = {d:String} AND table = {t:String} ORDER BY position " &
    "FORMAT TSV", [databaseParam(database), ("param_t", stringParam(table))])
  for line in answer.splitLines():
    let f = line.split('\t')
    if f.len == 2:
      result.add((unescapeTsv(f[0]), unescapeTsv(f[1])))

proc existingSortingKey(ch: ClickHouse; database, table: string): string =
  ch.execute("SELECT sorting_key FROM system.tables WHERE database = " &
    "{d:String} AND name = {t:String} FORMAT TSV",
    [databaseParam(database), ("param_t", stringParam(table))]).strip().
    unescapeTsv()

proc wantedSortingKey(table: HubTable): string =
  if table.engine.len > 0:
    let at = table.engine.find("ORDER BY ")
    result = table.engine[at + "ORDER BY ".len .. ^1].strip()
    if result.startsWith("(") and result.endsWith(")"):
      result = result[1 .. ^2]
  else:
    result = table.key.join(", ")

proc storedVersions(ch: ClickHouse; database: string): (int64, int64) =
  ## The newest versions recorded in `hub_schema`; (0, 0) when none is.
  let answer = ch.execute("SELECT max(spine_version), max(hub_revision) " &
    "FROM " & database & ".hub_schema FORMAT TSV").strip().split('\t')
  try:
    (parseBiggestInt(answer[0]), parseBiggestInt(answer[1]))
  except ValueError, IndexDefect:
    raise newException(ClickHouseError, "unreadable hub_schema")

proc migrateTable(ch: ClickHouse; database: string; table: HubTable): string =
  ## One table brought to its derived form: "" when it is, otherwise the
  ## difference that needs a migration written by hand.
  let existing = existingColumns(ch, database, table.name)
  if existing.len == 0:
    discard ch.execute(createTableStatement(table, database))
    return ""
  let key = existingSortingKey(ch, database, table.name)
  if key != table.wantedSortingKey:
    return database & "." & table.name & " is ordered by (" & key &
      "), not (" & table.wantedSortingKey & ")"
  for column in table.columns:
    var found = false
    for (name, kind) in existing:
      if name == column.name:
        found = true
        if kind != column.chType:
          return database & "." & table.name & "." & name & " is " & kind &
            ", not " & column.chType
    if not found:
      discard ch.execute("ALTER TABLE " & database & "." & table.name &
        " ADD COLUMN IF NOT EXISTS " & column.name & " " & column.chType)
  ""

proc createFleetSchema*(ch: ClickHouse; database: string;
                        extensionTables: openArray[HubTable] = []): string =
  ## The database and every fleet table in it, created or migrated (the
  ## module header): "" on success, otherwise why not. `ch` must name no
  ## default database, or the server's. `extensionTables` are the approved
  ## extensions' (`approved.approvedTables`). Idempotent.
  if not clickhouse.isPlainIdentifier(database):
    return "not a plain database name: " & database
  var detail = ""
  let tables = fleetTables(detail, extensionTables)
  if tables.len == 0:
    return "the artifact format could not be read: " & detail
  try:
    discard ch.execute("CREATE DATABASE IF NOT EXISTS " & database)
    discard ch.execute("CREATE TABLE IF NOT EXISTS " & database &
      ".hub_schema (spine_version Int64, hub_revision Int64, " &
      "applied_at DateTime64(3) DEFAULT now64(3)) " &
      "ENGINE = MergeTree ORDER BY applied_at")
    let (spine, revision) = storedVersions(ch, database)
    if spine > spineSchemaVersion or revision > hubSchemaRevision:
      return "the fleet store " & database & " is at schema " & $spine &
        "." & $revision & ", newer than this hub's " & $spineSchemaVersion &
        "." & $hubSchemaRevision
    for table in tables:
      let failure = migrateTable(ch, database, table)
      if failure.len > 0:
        return failure & ": a migration written by hand is needed"
    for statement in viewStatements(database, tables) &
        rollupViewStatements(database):
      discard ch.execute(statement)
    if spine != spineSchemaVersion or revision != hubSchemaRevision:
      discard ch.execute("INSERT INTO " & database & ".hub_schema " &
        "(spine_version, hub_revision) VALUES (" & $spineSchemaVersion &
        ", " & $hubSchemaRevision & ")")
  except ClickHouseError as error:
    return error.msg
  ""
