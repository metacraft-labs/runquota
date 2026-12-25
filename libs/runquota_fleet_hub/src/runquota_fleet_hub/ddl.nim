## The fleet store's tables in ClickHouse, DERIVED from the artifact a host
## ships, never written by hand.
##
## WHY DERIVED. Every fleet table mirrors the observation store's spine table
## for table and column for column: a figure named like a local one means
## exactly what the local one means (docs/database.md "Shipping to the
## fleet store"). A hand-written copy of the spine's schema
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
## next merge, the second line behind the hub's anti-join. A table without a
## primary key is a plain `MergeTree`, ordered by nothing in particular.
##
## The HUB'S OWN TABLES, the host registry and the record of received
## artifacts, are created with them (`registry.registryTables`).
##
## VERSIONED, AND MIGRATED AT START. The DDL is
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
## describe its own view of an owner.
##
## THE PHYSICAL FORM (`physicalForm`, revision 4). Every rule is derived
## from the spine, never listed against it:
##
## * the content-address ids (`contentAddressIds`) are `FixedString(71)`:
##   the hub verifies each at ingest, so each is exactly 71 characters, and
##   one of another length is refused at the insert (`transfer`);
## * a text column the spine restricts to a list (a CHECK ... IN, read from
##   the empty artifact's own DDL) is `LowCardinality(String)`;
## * each non-NULL `<x>_unix_millis` column gets an `<x>` `DateTime64(3)`
##   ALIAS, computed when read;
## * a table with a start time (`startTimeColumns`) is partitioned by its
##   month and gets a minmax index on it, and a bloom filter on each of
##   `bloomFilterColumns` it has.
##
## The rollups and the extension tables keep their own form.
##
## REVISION 4'S MIGRATION, written by hand because the start-up migration
## above refuses a type change. It runs once, for a store recorded below
## revision 4 (`migrateToRevision4`): each table whose form differs is
## rebuilt (`rebuildTable`: a new table beside the old, every row copied,
## `EXCHANGE TABLES`, the old one dropped). The copy goes into a table no
## materialized view reads, so the rollups are not fed twice; the views,
## created again at every start, then read the swapped-in table. A value that does not fit its new type
## stops the migration before that table is swapped, naming it.

import std/[os, sets, strutils, tempfiles]

import runquota_observation_store
import ./clickhouse
import ./hub_table
import ./readers
import ./registry
import ./rollups
import ./views

export hub_table

const
  hubSchemaRevision* = 7'i64
    ## 7: `key_daily` keeps the largest need (`rollups`).
    ## 6: the benchmark tables and registries (`benchmarks`).
    ## 5: `key_daily` keyed by owner too, `owner_consent`, `owner_erasure`
    ## and the erased-row counts (`consent`).
    ## The revision of the hub's own DDL (its tables and columns beside the
    ## artifact's): raised with every change to it. 2: `reader_registry`.
    ## 3: `hub_checkpoints`, and `ingest_batches.lost_until_unix_millis`.
    ## 4: the physical form (`physicalForm`) and its migration.
  contentAddressIds* = ["hardware_id", "repository_id", "task_id",
    "project_id"]
    ## The ids that are content addresses: `sha256:` and the 64 hex digits
    ## of the SHA-256 of the identity's canonical encoding, 71 characters.
  contentAddressLength* = 71
  startTimeColumns = ["started_at_unix_millis", "sampled_at_unix_millis",
    "received_at_unix_millis"]
    ## A table's start time, the first of these it has, non-NULL.
  bloomFilterColumns = ["command_stats_id", "task_id", "git_commit"]
  millisSuffix = "_unix_millis"
  rebuildSuffix = "__rev4"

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

proc closedVocabularies*(ddl: string): HashSet[string] =
  ## The columns a table's SQLite DDL restricts to a list:
  ## `check (<column> in (`, spaced and cased any way SQLite accepts.
  let text = ddl.toLowerAscii
  proc skipSpaces(i: var int) =
    while i < text.len and text[i] in Whitespace:
      inc i
  var at = text.find("check")
  while at >= 0:
    var i = at + "check".len
    skipSpaces(i)
    if i < text.len and text[i] == '(':
      inc i
      skipSpaces(i)
      let start = i
      while i < text.len and text[i] in {'a'..'z', '0'..'9', '_'}:
        inc i
      let column = text[start ..< i]
      skipSpaces(i)
      if column.len > 0 and text.continuesWith("in", i):
        i += 2
        skipSpaces(i)
        if i < text.len and text[i] == '(':
          result.incl(column)
    at = text.find("check", at + 1)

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
  # The spine's closed vocabularies: `check (<column> in (...))` in the
  # table's own DDL, which SQLite keeps verbatim in `sqlite_master`.
  let ddl = runSqlite(path, "select sql from sqlite_master where type = " &
    "'table' and name = " & encodeText(name) & ";")
  if not ddl.ok:
    detail = ddl.error.strip()
    return
  let closed = closedVocabularies(ddl.output)
  for c in table.columns.mitems:
    c.closedVocabulary = c.name in closed
  for i in 1 .. keyed.len:
    for (n, column) in keyed:
      if n == i:
        table.key.add(column)
  table

proc storageBase(chType: string): (string, bool) =
  ## `chType` without `Nullable(...)`, and whether it had it.
  if chType.startsWith("Nullable(") and chType.endsWith(")"):
    (chType["Nullable(".len ..< chType.len - 1], true)
  else:
    (chType, false)

proc physicalForm*(table: HubTable): HubTable =
  ## `table` in the store's physical form (the module header): the id and
  ## vocabulary types, the time aliases, the partition and the indexes.
  result = table
  for c in result.columns.mitems:
    let (base, nullable) = storageBase(c.chType)
    if base != "String" or c.hubOnly:
      continue
    if c.name in contentAddressIds:
      let fixed = "FixedString(" & $contentAddressLength & ")"
      c.chType = if nullable: "Nullable(" & fixed & ")" else: fixed
    elif c.closedVocabulary:
      c.chType = if nullable: "LowCardinality(Nullable(String))"
                 else: "LowCardinality(String)"
  var names = initHashSet[string]()
  for c in table.columns:
    names.incl(c.name)
  for c in table.columns:
    if c.name.endsWith(millisSuffix) and c.chType == "Int64" and c.isStored:
      let alias = c.name[0 ..< c.name.len - millisSuffix.len]
      if alias notin names:
        result.columns.add(HubColumn(name: alias, chType: "DateTime64(3)",
          alias: "fromUnixTimestamp64Milli(" & c.name & ")", hubOnly: true))
        names.incl(alias)
  for start in startTimeColumns:
    var present = false
    for c in table.columns:
      if c.name == start and c.chType == "Int64":
        present = true
    if present:
      result.partition = "toYYYYMM(fromUnixTimestamp64Milli(" & start & "))"
      result.indexes.add("INDEX " & start & "_minmax " & start &
        " TYPE minmax GRANULARITY 1")
      for column in bloomFilterColumns:
        if column in names:
          result.indexes.add("INDEX " & column & "_bloom " & column &
            " TYPE bloom_filter GRANULARITY 1")
      break

proc artifactTablesIn(detail: var string): seq[HubTable] =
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
    if name in consentTables or name in benchTables:
      # The hosts' consent and erasure rows are not stored as shipped: the
      # hub keeps them in its own `owner_consent` and `owner_erasure`. Its
      # benchmark tables are its own too, with what it verified of each
      # record (`benchmarks`).
      continue
    var table = describeTable(path, name, detail)
    if table.name.len == 0:
      return @[]
    if name == "users":
      # The hub keys an owner by the host that described it.
      table.columns.insert(HubColumn(name: "host_id", chType: "String",
        hubOnly: true), 0)
      table.key.insert("host_id", 0)
    result.add(table)

proc artifactTables*(detail: var string; physical = true): seq[HubTable] =
  ## The artifact format's tables, as a host builds them now, in name order:
  ## in the store's physical form, or, with `physical = false`, in the form
  ## a revision-3 hub created (the migration's source, and its test's).
  for table in artifactTablesIn(detail):
    result.add(if physical: physicalForm(table) else: table)

proc columnDefinition(c: HubColumn): string =
  c.name & " " & c.chType & (if c.isStored: "" else: " ALIAS " & c.alias)

proc engineClause(table: HubTable): string =
  ## The engine, with the partition placed before its `ORDER BY`.
  let engine =
    if table.engine.len > 0:
      table.engine
    elif table.key.len > 0:
      "ReplacingMergeTree ORDER BY (" & table.key.join(", ") & ")"
    else:
      "MergeTree ORDER BY tuple()"
  if table.partition.len == 0:
    return engine
  let at = engine.find(" ORDER BY ")
  doAssert at > 0, "an engine without ORDER BY: " & engine
  engine[0 ..< at] & " PARTITION BY " & table.partition & engine[at .. ^1]

proc createTableStatement*(table: HubTable; database: string): string =
  ## `CREATE TABLE IF NOT EXISTS`, so a hub that restarts finds its tables.
  ## Every name in it is a plain identifier (`artifactTables` refused any
  ## other), so nothing a host shipped is in this text.
  var columns: seq[string] = @[]
  for c in table.columns:
    columns.add(columnDefinition(c))
  columns.add(table.indexes)
  "CREATE TABLE IF NOT EXISTS " & database & "." & table.name & " (" &
    columns.join(", ") & ") ENGINE = " & table.engineClause &
    (if table.ttl.len > 0: " TTL " & table.ttl else: "")

proc fleetTables*(detail: var string;
                  extensionTables: openArray[HubTable] = [];
                  physical = true): seq[HubTable] =
  ## Every table of the fleet store: the artifact's, the hub's own, and
  ## the approved extensions' (`approved`). `physical = false`: the
  ## artifact's and the hub's in the form a revision-3 hub created them.
  result = artifactTables(detail, physical)
  if result.len > 0:
    for table in registryTables():
      result.add(if physical: physicalForm(table) else: table)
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
        " ADD COLUMN IF NOT EXISTS " & columnDefinition(column))
  ""

proc existingPartition(ch: ClickHouse; database, table: string): string =
  ch.execute("SELECT partition_key FROM system.tables WHERE database = " &
    "{d:String} AND name = {t:String} FORMAT TSV",
    [databaseParam(database), ("param_t", stringParam(table))]).strip().
    unescapeTsv()

proc existingIndexes(ch: ClickHouse; database, table: string): HashSet[string] =
  let answer = ch.execute("SELECT name FROM system.data_skipping_indices " &
    "WHERE database = {d:String} AND table = {t:String} FORMAT TSV",
    [databaseParam(database), ("param_t", stringParam(table))])
  for line in answer.splitLines():
    if line.len > 0:
      result.incl(unescapeTsv(line))

proc indexNames(table: HubTable): HashSet[string] =
  for clause in table.indexes:
    result.incl(clause.split(' ')[1])

proc inForm(ch: ClickHouse; database: string; table: HubTable;
            existing: seq[(string, string)]): bool =
  ## Whether the stored table already has `table`'s columns, types,
  ## partition and indexes.
  for column in table.columns:
    var same = false
    for (name, kind) in existing:
      if name == column.name and kind == column.chType:
        same = true
    if not same:
      return false
  existingPartition(ch, database, table.name) == table.partition and
    existingIndexes(ch, database, table.name) == table.indexNames

proc rebuildTable*(ch: ClickHouse; database: string; table: HubTable): string =
  ## The stored table `table.name` rebuilt into `table`'s form, every row
  ## kept (the module header, "Revision 4's migration"): "" when done or
  ## already in that form, otherwise why not, with the old table untouched.
  ## Run only while nothing inserts into it; the caller stops the
  ## materialized views that read it.
  let existing = existingColumns(ch, database, table.name)
  if existing.len == 0:
    discard ch.execute(createTableStatement(table, database))
    return ""
  if inForm(ch, database, table, existing):
    return ""
  let source = database & "." & table.name
  var staging = table
  staging.name = table.name & rebuildSuffix
  let target = database & "." & staging.name
  var copied: seq[string] = @[]
  for column in table.columns:
    if not column.isStored:
      continue
    for (name, kind) in existing:
      if name == column.name:
        copied.add(column.name)
        # A content address of another length would be padded by the copy,
        # not refused: count them first, so none is altered silently.
        if "FixedString(" & $contentAddressLength & ")" in column.chType and
            "FixedString" notin kind:
          let misfits = ch.execute("SELECT count() FROM " & source &
            " WHERE " & column.name & " IS NOT NULL AND length(" &
            column.name & ") != " & $contentAddressLength & " FORMAT TSV").
            strip()
          if misfits != "0":
            return source & "." & column.name & " holds " & misfits &
              " value(s) that are not " & $contentAddressLength &
              "-character ids"
  try:
    discard ch.execute("DROP TABLE IF EXISTS " & target)
    discard ch.execute(createTableStatement(staging, database))
    discard ch.execute("INSERT INTO " & target & " (" & copied.join(", ") &
      ") SELECT " & copied.join(", ") & " FROM " & source)
    let before = ch.execute("SELECT count() FROM " & source & " FORMAT TSV")
    let after = ch.execute("SELECT count() FROM " & target & " FORMAT TSV")
    if before != after:
      discard ch.execute("DROP TABLE IF EXISTS " & target)
      return source & ": the copy holds " & after.strip() & " rows, not " &
        before.strip()
    discard ch.execute("EXCHANGE TABLES " & source & " AND " & target)
    discard ch.execute("DROP TABLE " & target)
  except ClickHouseError as error:
    try:
      discard ch.execute("DROP TABLE IF EXISTS " & target)
    except ClickHouseError:
      discard
    return source & ": " & error.msg
  ""

proc migrateToRevision4(ch: ClickHouse; database: string;
                        tables: openArray[HubTable]): string =
  ## A store below revision 4 brought to the physical form (the module
  ## header): "" on success, otherwise the table that stopped it.
  for table in tables:
    let failure = rebuildTable(ch, database, table)
    if failure.len > 0:
      return "the revision 4 migration stopped at " & failure
  ""

proc migrateToRevision5(ch: ClickHouse; database: string;
                        tables: openArray[HubTable]): string =
  ## `key_daily` re-keyed by owner (revision 5): its rows are aggregates
  ## that never held the owner, so it is rebuilt from the raw executions
  ## still stored. A day past raw retention has no owner to rebuild by and
  ## is dropped. "" on success, otherwise why not.
  let d = database & "."
  var keyDaily: HubTable
  for table in tables:
    if table.name == "key_daily":
      keyDaily = table
    elif table.name == "executions":
      # The rollup's query reads columns that the spine gained later.
      let failure = migrateTable(ch, database, table)
      if failure.len > 0:
        return failure & ": a migration written by hand is needed"
  if keyDaily.name.len == 0:
    return "the revision 5 migration found no key_daily definition"
  try:
    discard ch.execute("DROP VIEW IF EXISTS " & d & "key_daily_mv")
    discard ch.execute("DROP TABLE IF EXISTS " & d & "key_daily")
    discard ch.execute(createTableStatement(keyDaily, database))
    if existingColumns(ch, database, "executions").len > 0:
      discard ch.execute(keyDailyInsert(d & "key_daily",
        d & "executions FINAL", ""))
  except ClickHouseError as error:
    return "the revision 5 migration stopped at key_daily: " & error.msg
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
    if (spine, revision) != (0'i64, 0'i64) and revision < 4:
      let failure = migrateToRevision4(ch, database, tables)
      if failure.len > 0:
        return failure
    if (spine, revision) != (0'i64, 0'i64) and revision < 5:
      let failure = migrateToRevision5(ch, database, tables)
      if failure.len > 0:
        return failure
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
