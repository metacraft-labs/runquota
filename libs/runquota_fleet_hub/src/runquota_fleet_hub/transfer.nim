## Rows between SQLite files the hub trusts and the fleet store in
## ClickHouse, value for value.
##
## The hub's ingest is a merge: the rows it holds for an artifact's keys go
## into a staging store, the observation-store library merges the artifact
## into it, and what the merge added goes back to ClickHouse. Every value
## must therefore come back as SQLite would compare it: the same storage
## class and the same bytes.
##
## ONLY TRUSTED FILES. The SQLite side is always a file the hub wrote (a
## staging store, a normalized copy of an artifact), never a host's file
## itself, so it is read with the ordinary connection.
##
## HOW VALUES TRAVEL.
## * SQLite -> the hub: each value is rendered by SQLite with its storage
##   class: `N` for NULL, `i<digits>`, `r<17 significant digits>` (enough
##   for any double to round-trip, https://www.sqlite.org/printf.html, the
##   `!` flag), `x<hex>` for text and blobs. The hub refuses a value whose
##   class its ClickHouse column cannot hold (`TransferError`).
## * the hub -> ClickHouse: `RowBinary`, under a fixed statement; no value
##   is ever in a statement's text.
## * ClickHouse -> the hub: each value rendered by ClickHouse the same way
##   (`hex` for strings, `toString` for numbers, whose float form is the
##   shortest that round-trips), parsed, and bound to SQLite as a typed
##   value (`runBound`), so a float reaches SQLite as its exact bits.
##   Strings become blobs in a column SQLite declares `blob`, text
##   otherwise.
## * Keys the hub asks for travel as an external data table, outside the
##   query text, so no shipped value lands in ClickHouse's query log
##   (which keeps the text, and the parameters, of every query).

import std/[strutils]

import runquota_core/sqlite_inproc
import runquota_observation_store
import ./clickhouse
import ./ddl
import ./rowbinary

type
  TransferError* = object of CatchableError

  HubRows* = object
    ## Rows of one table, in its SQLite column order (the hub's own columns
    ## left out).
    table*: HubTable
    rows*: seq[seq[SqlValue]]

  KeyBatch* = object
    ## Key tuples to look up, as an external table `batch`.
    columns*: seq[(string, string)]
      ## The hub table's key columns asked for, and their ClickHouse types.
    rows*: string
      ## `RowBinary`.
    count*: int

proc baseType(chType: string): string =
  ## The type a value is written as: without `Nullable(...)` and
  ## `LowCardinality(...)`, which change how ClickHouse stores a column but
  ## not how `RowBinary` carries its value.
  result = chType
  for wrapper in ["Nullable(", "LowCardinality(", "Nullable("]:
    if result.startsWith(wrapper) and result.endsWith(")"):
      result = result[wrapper.len ..< result.len - 1]

proc fixedLength(base: string): int =
  ## N for `FixedString(N)`; 0 for any other type.
  if base.startsWith("FixedString(") and base.endsWith(")"):
    try:
      return parseInt(base["FixedString(".len ..< base.len - 1])
    except ValueError:
      return 0
  0

proc isText(base: string): bool =
  base == "String" or base.fixedLength > 0

proc isNullable(column: HubColumn): bool =
  column.chType.startsWith("Nullable(")

proc sqliteColumns*(table: HubTable): seq[HubColumn] =
  ## The table's columns that SQLite has.
  for c in table.columns:
    if not c.hubOnly and c.isStored:
      result.add(c)

proc columnOf(table: HubTable; name: string): HubColumn =
  for c in table.columns:
    if c.name == name:
      return c
  raise newException(TransferError, table.name & " has no column " & name)

proc encodedSqlite(column: string): string =
  ## A value rendered with its storage class (module header).
  let c = quoteIdentifier(column)
  "case when " & c & " is null then 'N' when typeof(" & c & ") = " &
    "'integer' then 'i' || " & c & " when typeof(" & c & ") = 'real' " &
    "then 'r' || printf('%!.17g', " & c & ") else 'x' || hex(" & c &
    ") end"

proc decodeValue(encoded: string; column: HubColumn; table: string): SqlValue =
  ## One rendered value as the typed value its column holds.
  let where = table & "." & column.name
  if encoded == "N":
    if not column.isNullable:
      raise newException(TransferError, "NULL in " & where)
    return sqlNull()
  if encoded.len == 0:
    raise newException(TransferError, "an unreadable value in " & where)
  let body = encoded[1 .. ^1]
  let base = column.chType.baseType
  try:
    case (if base.isText: "String" else: base)
    of "Int64":
      if encoded[0] != 'i':
        raise newException(TransferError, "not an integer in " & where)
      return sqlInt(parseBiggestInt(body))
    of "Float64":
      case encoded[0]
      of 'i': return sqlFloat(float64(parseBiggestInt(body)))
      of 'r':
        case body
        of "inf": return sqlFloat(Inf)
        of "-inf": return sqlFloat(NegInf)
        of "nan", "-nan":
          raise newException(TransferError, "NaN in " & where)
        else: return sqlFloat(parseFloat(body))
      else:
        raise newException(TransferError, "not a number in " & where)
    of "String":
      if encoded[0] != 'x':
        raise newException(TransferError, "not text in " & where)
      let bytes = parseHexStr(body)
      if "BLOB" in column.sqliteType.toUpperAscii:
        return sqlBlob(bytes)
      return sqlText(bytes)
    else:
      raise newException(TransferError, "unsupported type " &
        column.chType & " of " & where)
  except ValueError:
    raise newException(TransferError, "an unreadable value in " & where)

proc putValue(w: var RowBinaryWriter; value: SqlValue; column: HubColumn) =
  if column.isNullable:
    if value.kind == svNull:
      w.putUInt8(1)
      return
    w.putUInt8(0)
  # THE COLUMN'S TYPE DECIDES THE ENCODING, and a value of another kind is
  # refused: `RowBinary` has no per-value tags, so a text written where an
  # `Int64` belongs would shift every later column of the row. Rows read
  # from SQLite were already refused at `decodeValue` (a non-STRICT table
  # keeps `'abc'` in an `integer` column); this is the second line, for a
  # row any other code builds.
  let base = column.chType.baseType
  let fits =
    case value.kind
    of svNull: false
    of svInt: base == "Int64"
    of svFloat: base == "Float64"
    of svText, svBlob: base.isText
  if not fits:
    raise newException(TransferError, (if value.kind == svNull: "NULL"
      else: "a " & $value.kind & " value") & " in " & column.name & ", " &
      base)
  case value.kind
  of svNull: discard
  of svInt:
    w.putInt64(value.intValue)
  of svFloat:
    w.putFloat64(value.floatValue)
  of svText, svBlob:
    let fixed = base.fixedLength
    if fixed == 0:
      w.putString(value.bytes)
    elif value.bytes.len != fixed:
      # `FixedString` pads a shorter value with zero bytes: a malformed id
      # would be stored as another id. Refused instead.
      raise newException(TransferError, "a value of " & $value.bytes.len &
        " bytes in " & column.name & ", " & base)
    else:
      w.putRaw(value.bytes)

proc readSqliteRows*(sqlitePath: string; table: HubTable;
                     filter = ""): HubRows =
  ## Every row of `table` in the trusted file `sqlitePath` (`filter`, the
  ## hub's own SQL, narrows them).
  result.table = table
  let columns = table.sqliteColumns
  if columns.len == 0:
    return
  var parts: seq[string] = @[]
  for c in columns:
    parts.add(encodedSqlite(c.name))
  let outcome = runSqlite(sqlitePath, "select " & parts.join(" || '|' || ") &
    " from " & quoteIdentifier(table.name) &
    (if filter.len > 0: " where " & filter else: "") & ";")
  if not outcome.ok:
    raise newException(TransferError, "cannot read " & table.name & ": " &
      outcome.error.strip())
  for line in outcome.output.splitLines():
    if line.len == 0:
      continue
    let fields = line.split('|')
    if fields.len != columns.len:
      raise newException(TransferError, "an unreadable row of " & table.name)
    var row: seq[SqlValue] = @[]
    for i, c in columns:
      row.add(decodeValue(fields[i], c, table.name))
    result.rows.add(row)

type
  EncodedRows* = object
    ## Rows encoded for one insert (`encodeRows`), not yet sent.
    table*: string
    columns*: seq[string]
    body*: string
    count*: int

proc encodeRows*(rows: HubRows; hubValues: openArray[(string, string)] = []):
    EncodedRows =
  ## `rows` as the `RowBinary` body of their insert, with `hubValues`
  ## filling the hub's own (String) columns. Raises `TransferError` for a
  ## value that does not fit its column, so a caller can encode every table
  ## before inserting any.
  result = EncodedRows(table: rows.table.name, count: rows.rows.len)
  for c in rows.table.columns:
    if c.isStored:
      result.columns.add(c.name)
  var w: RowBinaryWriter
  for row in rows.rows:
    var i = 0
    for c in rows.table.columns:
      if not c.isStored:
        continue
      if c.hubOnly:
        var found = false
        for (name, value) in hubValues:
          if name == c.name:
            w.putString(value)
            found = true
        if not found:
          raise newException(TransferError, "no value for the hub's " &
            rows.table.name & "." & c.name)
      else:
        w.putValue(row[i], c)
        inc i
  result.body = w.buf

proc insertEncoded*(ch: ClickHouse; encoded: EncodedRows) =
  ## Sends `encodeRows`' result. Waits until a following read sees it.
  if encoded.count > 0:
    ch.insertRowBinary(encoded.table, encoded.columns, encoded.body)

proc insertRows*(ch: ClickHouse; rows: HubRows;
                 hubValues: openArray[(string, string)] = []) =
  ## `rows` into their ClickHouse table, with `hubValues` filling the hub's
  ## own (String) columns. Waits until a following read sees them.
  if rows.rows.len > 0:
    ch.insertEncoded(encodeRows(rows, hubValues))

proc encodedClickHouse(column: HubColumn): string =
  let value = "assumeNotNull(" & column.name & ")"
  let rendered =
    case column.chType.baseType
    of "Int64": "concat('i', toString(" & value & "))"
    of "Float64": "concat('r', toString(" & value & "))"
    else: "concat('x', hex(" & value & "))"
  "if(isNull(" & column.name & "), 'N', " & rendered & ")"

proc selectRows(ch: ClickHouse; table: HubTable; keys: KeyBatch;
                byKeys: bool; hubFilter: openArray[(string, string)]): HubRows =
  result.table = table
  let columns = table.sqliteColumns
  var parts: seq[string] = @[]
  for c in columns:
    parts.add(encodedClickHouse(c))
  var conditions: seq[string] = @[]
  var params: seq[(string, string)] = @[]
  for i, (name, value) in hubFilter:
    discard table.columnOf(name)
    conditions.add(name & " = {f" & $i & ":String}")
    params.add(("param_f" & $i, stringParam(value)))
  var names: seq[string] = @[]
  for (name, _) in keys.columns:
    discard table.columnOf(name)
    names.add(name)
  if byKeys:
    if keys.count == 0:
      return
    conditions.add("(" & names.join(", ") & ") IN (SELECT " &
      names.join(", ") & " FROM batch)")
  let statement = "SELECT " & parts.join(", ") & " FROM " & table.name &
    (if table.key.len > 0: " FINAL" else: "") &
    (if conditions.len > 0: " WHERE " & conditions.join(" AND ") else: "") &
    " FORMAT TSV"
  let answer =
    if byKeys:
      ch.selectWithExternal(statement, params, "batch", keys.columns,
        keys.rows)
    else:
      ch.execute(statement, params)
  for line in answer.splitLines():
    if line.len == 0:
      continue
    let fields = line.split('\t')
    if fields.len != columns.len:
      raise newException(TransferError, "an unreadable row of " & table.name)
    var row: seq[SqlValue] = @[]
    for i, c in columns:
      row.add(decodeValue(fields[i], c, table.name))
    result.rows.add(row)

proc fetchRows*(ch: ClickHouse; table: HubTable; keys: KeyBatch;
                hubFilter: openArray[(string, string)] = []): HubRows =
  ## The hub's rows of `table` whose key columns match a tuple of `keys`
  ## (and the hub's own columns `hubFilter`), as the merge sees them
  ## (`FINAL`).
  selectRows(ch, table, keys, true, hubFilter)

proc fetchAllRows*(ch: ClickHouse; table: HubTable;
                   hubFilter: openArray[(string, string)] = []): HubRows =
  selectRows(ch, table, KeyBatch(), false, hubFilter)

proc writeIntoSqlite*(sqlitePath: string; tables: openArray[HubRows];
                      checkForeignKeys = true) =
  ## Every row into the trusted file `sqlitePath`, in one transaction. A row
  ## whose key is there already is left as it is. With `checkForeignKeys`
  ## the references are checked at the commit, so the tables may come in any
  ## order; without, they are not checked at all (a collection of rows whose
  ## parents are still being gathered).
  var statements: seq[BoundStatement] = @[]
  for rows in tables:
    var names: seq[string] = @[]
    var marks: seq[string] = @[]
    for c in rows.table.sqliteColumns:
      names.add(quoteIdentifier(c.name))
      marks.add("?")
    let sql = "insert or ignore into " & quoteIdentifier(rows.table.name) &
      " (" & names.join(", ") & ") values (" & marks.join(", ") & ")"
    for row in rows.rows:
      statements.add(BoundStatement(sql: sql, params: row))
  if statements.len == 0:
    return
  var outcome: SqlOutcome
  if checkForeignKeys:
    statements.insert(BoundStatement(sql: "pragma defer_foreign_keys = on"), 0)
    outcome = runBound(sqlitePath, statements)
  else:
    # `foreign_keys` cannot change inside a transaction, so this one is
    # opened here, and the pooled connection is dropped afterwards so no
    # later use inherits the setting.
    statements.insert(BoundStatement(sql: "begin immediate"), 0)
    statements.insert(BoundStatement(sql: "pragma foreign_keys = off"), 0)
    statements.add(BoundStatement(sql: "commit"))
    outcome = runBound(sqlitePath, statements, transaction = false)
    closePooledConnections(sqlitePath)
  if not outcome.ok:
    raise newException(TransferError, "cannot write the rows: " &
      outcome.error.strip())

proc keysOf*(sqlitePath, sourceTable: string;
             sourceColumns, keyColumns: openArray[string];
             table: HubTable): KeyBatch =
  ## The distinct tuples of `sourceColumns` in `sourceTable` of a trusted
  ## file, as values of `table`'s `keyColumns`; tuples with a NULL are left
  ## out (they reference nothing).
  if sourceColumns.len != keyColumns.len or sourceColumns.len == 0:
    raise newException(TransferError, "a key needs one source column per " &
      "key column")
  var targets: seq[HubColumn] = @[]
  for name in keyColumns:
    var c = table.columnOf(name)
    c.chType = c.chType.baseType
    targets.add(c)
    result.columns.add((c.name, c.chType))
  var parts, present: seq[string] = @[]
  for name in sourceColumns:
    parts.add(encodedSqlite(name))
    present.add(quoteIdentifier(name) & " is not null")
  let outcome = runSqlite(sqlitePath, "select distinct " &
    parts.join(" || '|' || ") & " from " & quoteIdentifier(sourceTable) &
    " where " & present.join(" and ") & ";")
  if not outcome.ok:
    raise newException(TransferError, "cannot read keys of " & sourceTable &
      ": " & outcome.error.strip())
  var w: RowBinaryWriter
  for line in outcome.output.splitLines():
    if line.len == 0:
      continue
    let fields = line.split('|')
    if fields.len != targets.len:
      raise newException(TransferError, "an unreadable key of " & sourceTable)
    for i, c in targets:
      w.putValue(decodeValue(fields[i], c, table.name), c)
    inc result.count
  result.rows = w.buf

proc insertFromSqlite*(ch: ClickHouse; table: HubTable; sqlitePath: string;
                       filter = "";
                       hubValues: openArray[(string, string)] = []): int =
  ## `readSqliteRows` then `insertRows`; the number of rows.
  let rows = readSqliteRows(sqlitePath, table, filter)
  ch.insertRows(rows, hubValues)
  rows.rows.len

proc fetchIntoSqlite*(ch: ClickHouse; table: HubTable; sqlitePath: string;
                      keys: KeyBatch;
                      hubFilter: openArray[(string, string)] = []): int =
  ## `fetchRows` then `writeIntoSqlite`; the number of rows fetched.
  let rows = ch.fetchRows(table, keys, hubFilter)
  writeIntoSqlite(sqlitePath, [rows])
  rows.rows.len

proc fetchAllIntoSqlite*(ch: ClickHouse; table: HubTable; sqlitePath: string;
                         hubFilter: openArray[(string, string)] = []): int =
  let rows = ch.fetchAllRows(table, hubFilter)
  writeIntoSqlite(sqlitePath, [rows])
  rows.rows.len
