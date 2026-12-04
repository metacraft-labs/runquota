## Extension declarations as data: the ladder a product declares for its own
## extension table, and the one composer that turns it into DDL.
##
## WHY A LADDER IS DATA. A declaration used to carry SQL text that the daemon
## ran with its own rights on the whole store, so a client could drop a spine
## trigger or attach a file. Here a ladder is a list of steps, each a list of
## three kinds of operation (create the table, add a column, create an
## index), and RunQuota alone writes the SQL. The two key columns, the
## primary key on them and the foreign key to ``executions`` are always
## RunQuota's, so the table's shape holds by construction.
##
## ONE COMPOSER FOR EVERY CALLER. The store composes a declaration it is
## given; the client composes the same steps when it talks to a daemon that
## predates the data form, so what an older daemon runs is still RunQuota's
## composition and never text a product wrote. Both call ``composeSteps``.
##
## THE RULES are the store's rules for a declaration and are
## checked by ``ladderRefusal`` before anything is composed. A name is
## written into the DDL unquoted, so a name that would need quoting is
## refused rather than quoted; a default or an allowed value is written by
## the literal encoder below, never pasted as the client sent it.
##
## A column may be marked RELEASABLE: the owning product's statement that the
## column carries no path, branch name or command shape, so an export policy
## that redacts extension text may keep it. RunQuota records the mark and
## does not interpret the column (the store's opaque-extensions rule).

import std/[math, sets, strutils]


type
  LadderValueKind* = enum
    lvNull, lvText, lvInt, lvReal

  LadderValue* = object
    ## One value a ladder names: a column's default or one of its allowed
    ## values. Its own small type, so a product can spell a ladder without
    ## depending on RunQuota's wire codec; the protocol converts it to and
    ## from an extension-row cell.
    case kind*: LadderValueKind
    of lvNull: discard
    of lvText: text*: string
    of lvInt: number*: int64
    of lvReal: real*: float64

  LadderColumnType* = enum
    lctText = 1
    lctInteger = 2
    lctReal = 3
    lctBlob = 4

  LadderColumn* = object
    name*: string
    columnType*: LadderColumnType
    required*: bool
    hasDefault*: bool
    default*: LadderValue
    allowed*: seq[LadderValue]
    releasable*: bool

  LadderOpKind* = enum
    ## On the wire an operation's kind is its ordinal plus one (1 create the
    ## table, 2 add a column, 3 create an index); a case discriminant must
    ## start at zero.
    lokCreateTable
    lokAddColumn
    lokCreateIndex

  LadderOp* = object
    case kind*: LadderOpKind
    of lokCreateTable:
      columns*: seq[LadderColumn]
    of lokAddColumn:
      column*: LadderColumn
    of lokCreateIndex:
      indexName*: string
      unique*: bool
      indexColumns*: seq[string]

  LadderStep* = seq[LadderOp]
    ## Step ``i`` takes the extension's table from version ``i`` to ``i + 1``.

const
  MaxLadderSteps* = 64
  MaxLadderOpsPerStep* = 64
  MaxCreateColumns* = 256
  MaxAllowedValues* = 64
  MaxIndexColumns* = 16
  MaxLadderIdentifier* = 64

  LadderKeyHostColumn* = "host_id"
  LadderKeyExecutionColumn* = "execution_id"

  ColumnFlagRequired* = 1'u8
  ColumnFlagHasDefault* = 2'u8
  ColumnFlagReleasable* = 4'u8
  KnownColumnFlags* = ColumnFlagRequired or ColumnFlagHasDefault or
    ColumnFlagReleasable

  # SQLite's keywords (https://www.sqlite.org/lang_keywords.html). A column
  # or index named by one would need quoting in the DDL, so it is refused.
  SqliteKeywords = [
    "abort", "action", "add", "after", "all", "alter", "always", "analyze",
    "and", "as", "asc", "attach", "autoincrement", "before", "begin",
    "between", "by", "cascade", "case", "cast", "check", "collate", "column",
    "commit", "conflict", "constraint", "create", "cross", "current",
    "current_date", "current_time", "current_timestamp", "database",
    "default", "deferrable", "deferred", "delete", "desc", "detach",
    "distinct", "do", "drop", "each", "else", "end", "escape", "except",
    "exclude", "exclusive", "exists", "explain", "fail", "filter", "first",
    "following", "for", "foreign", "from", "full", "generated", "glob",
    "group", "groups", "having", "if", "ignore", "immediate", "in", "index",
    "indexed", "initially", "inner", "insert", "instead", "intersect",
    "into", "is", "isnull", "join", "key", "last", "left", "like", "limit",
    "match", "materialized", "natural", "no", "not", "nothing", "notnull",
    "null", "nulls", "of", "offset", "on", "or", "order", "others", "outer",
    "over", "partition", "plan", "pragma", "preceding", "primary", "query",
    "raise", "range", "recursive", "references", "regexp", "reindex",
    "release", "rename", "replace", "restrict", "returning", "right",
    "rollback", "row", "rows", "savepoint", "select", "set", "table", "temp",
    "temporary", "then", "ties", "to", "transaction", "trigger", "unbounded",
    "union", "unique", "update", "using", "vacuum", "values", "view",
    "virtual", "when", "where", "window", "with", "without"]

  RowIdNames = ["rowid", "oid", "_rowid_"]

proc ladderTableName*(extensionId: string): string =
  "ext_" & extensionId

proc isLadderIdentifier*(name: string): bool =
  ## The name rule: a lowercase letter, then lowercase letters, digits and
  ## `_`, at most 64 bytes.
  if name.len == 0 or name.len > MaxLadderIdentifier:
    return false
  if name[0] notin {'a' .. 'z'}:
    return false
  for c in name:
    if c notin {'a' .. 'z', '0' .. '9', '_'}:
      return false
  true

proc isReservedName(name: string): bool =
  name in SqliteKeywords or name in RowIdNames

proc isExtensionIdentifier*(extensionId: string): bool =
  ## An extension id follows the name rule and holds no `__`, so a table
  ## name (``ext_<id>``) can never be another extension's index name
  ## (``ext_<id>__<name>``).
  isLadderIdentifier(extensionId) and "__" notin extensionId

proc cellMatches(cell: LadderValue; columnType: LadderColumnType): bool =
  case columnType
  of lctText: cell.kind == lvText
  of lctInteger: cell.kind == lvInt
  of lctReal:
    cell.kind == lvReal and classify(cell.real) notin {fcNan, fcInf, fcNegInf}
  of lctBlob: false
    # The wire has no blob cell, so a blob column takes no default and no
    # allowed set.

proc sameCell(a, b: LadderValue): bool =
  if a.kind != b.kind: return false
  case a.kind
  of lvNull: true
  of lvText: a.text == b.text
  of lvInt: a.number == b.number
  of lvReal: cast[uint64](a.real) == cast[uint64](b.real)

proc sqlLiteral*(cell: LadderValue): string =
  ## A literal for one value, written by RunQuota. Text doubles its quotes
  ## (a value holding NUL is refused before this is reached); a real is
  ## written so that it reads back as a real. Callers have checked the
  ## value's type.
  case cell.kind
  of lvNull: "null"
  of lvText: "'" & cell.text.replace("'", "''") & "'"
  of lvInt: $cell.number
  of lvReal:
    var text = $cell.real
    if '.' notin text and 'e' notin text and 'E' notin text:
      text.add(".0")
    text

proc columnRefusal(column: LadderColumn; added: bool): string =
  if not isLadderIdentifier(column.name):
    return "column name " & column.name.escape & " is not an identifier"
  if column.name in [LadderKeyHostColumn, LadderKeyExecutionColumn]:
    return "column name " & column.name & " is a key column"
  if isReservedName(column.name):
    return "column name " & column.name & " is an SQLite keyword or a row id"
  if column.hasDefault and not cellMatches(column.default, column.columnType):
    return "column " & column.name & ": the default is not of its type"
  if column.hasDefault and column.default.kind == lvText and
      '\0' in column.default.text:
    return "column " & column.name & ": the default holds a NUL byte"
  if column.allowed.len > MaxAllowedValues:
    return "column " & column.name & ": more than " & $MaxAllowedValues &
      " allowed values"
  for value in column.allowed:
    if not cellMatches(value, column.columnType):
      return "column " & column.name & ": an allowed value is not of its type"
    if value.kind == lvText and '\0' in value.text:
      return "column " & column.name & ": an allowed value holds a NUL byte"
  if column.hasDefault and column.allowed.len > 0:
    var found = false
    for value in column.allowed:
      if sameCell(value, column.default): found = true
    if not found:
      return "column " & column.name & ": the default is not an allowed value"
  if added and column.required and not column.hasDefault:
    return "column " & column.name &
      ": an added required column needs a default"
  ""

proc ladderRefusal*(extensionId: string; steps: openArray[LadderStep];
                    upTo: int): string =
  ## Why the first ``upTo`` steps of this ladder must be refused, or "" if
  ## they may be composed. Every rule a declaration must keep is checked
  ## here, before any SQL exists.
  if not isExtensionIdentifier(extensionId):
    return "extension id " & extensionId.escape & " is not an identifier"
  if upTo < 1:
    return "a ladder needs at least one step"
  if steps.len > MaxLadderSteps:
    return "more than " & $MaxLadderSteps & " steps"
  if upTo > steps.len:
    return "version " & $upTo & " needs " & $upTo & " steps, the ladder has " &
      $steps.len
  var columns = initHashSet[string]()
  columns.incl(LadderKeyHostColumn)
  columns.incl(LadderKeyExecutionColumn)
  var indexes = initHashSet[string]()
  for stepIndex in 0 ..< upTo:
    let step = steps[stepIndex]
    if step.len == 0:
      return "step " & $stepIndex & " is empty"
    if step.len > MaxLadderOpsPerStep:
      return "step " & $stepIndex & " has more than " & $MaxLadderOpsPerStep &
        " operations"
    for opIndex, op in step:
      let first = stepIndex == 0 and opIndex == 0
      case op.kind
      of lokCreateTable:
        if not first:
          return "the table is created by the first operation of step 0 " &
            "and nowhere else"
        if op.columns.len < 1 or op.columns.len > MaxCreateColumns:
          return "the table needs 1 to " & $MaxCreateColumns & " columns"
        for column in op.columns:
          let why = columnRefusal(column, added = false)
          if why.len > 0: return why
          if column.name in columns:
            return "column " & column.name & " is declared twice"
          columns.incl(column.name)
      of lokAddColumn:
        if first:
          return "step 0 must begin by creating the table"
        let why = columnRefusal(op.column, added = true)
        if why.len > 0: return why
        if op.column.name in columns:
          return "column " & op.column.name & " is declared twice"
        columns.incl(op.column.name)
      of lokCreateIndex:
        if first:
          return "step 0 must begin by creating the table"
        if not isLadderIdentifier(op.indexName) or
            isReservedName(op.indexName):
          return "index name " & op.indexName.escape & " is not an identifier"
        if op.indexName in indexes:
          return "index " & op.indexName & " is declared twice"
        indexes.incl(op.indexName)
        if op.indexColumns.len < 1 or op.indexColumns.len > MaxIndexColumns:
          return "index " & op.indexName & " needs 1 to " &
            $MaxIndexColumns & " columns"
        for name in op.indexColumns:
          if name notin columns:
            return "index " & op.indexName & " names column " & name.escape &
              ", which the table does not have at that step"
  ""

proc columnDefinition(column: LadderColumn): string =
  result = column.name & " " & ($column.columnType)[3 .. ^1].toLowerAscii
  if column.required:
    result.add(" not null")
  if column.hasDefault:
    result.add(" default " & sqlLiteral(column.default))
  if column.allowed.len > 0:
    var literals: seq[string] = @[]
    for value in column.allowed:
      literals.add(sqlLiteral(value))
    result.add(" check (" & column.name & " in (" & literals.join(", ") & "))")

proc composeOp(extensionId: string; op: LadderOp): string =
  let table = ladderTableName(extensionId)
  case op.kind
  of lokCreateTable:
    var parts = @[LadderKeyHostColumn & " text not null",
                  LadderKeyExecutionColumn & " text not null"]
    for column in op.columns:
      parts.add(columnDefinition(column))
    parts.add("primary key (" & LadderKeyHostColumn & ", " &
      LadderKeyExecutionColumn & ")")
    parts.add("foreign key (" & LadderKeyHostColumn & ", " &
      LadderKeyExecutionColumn & ") references executions(" &
      LadderKeyHostColumn & ", " & LadderKeyExecutionColumn & ")")
    "create table " & table & " (" & parts.join(", ") & ");"
  of lokAddColumn:
    "alter table " & table & " add column " & columnDefinition(op.column) & ";"
  of lokCreateIndex:
    "create " & (if op.unique: "unique " else: "") & "index " & table & "__" &
      op.indexName & " on " & table & " (" & op.indexColumns.join(", ") & ");"

proc composeSteps*(extensionId: string; steps: openArray[LadderStep];
                   fromVersion, toVersion: int): seq[string] =
  ## The DDL taking the extension's table from ``fromVersion`` to
  ## ``toVersion``: one string per step, its statements separated by
  ## newlines. The caller has checked ``ladderRefusal`` for ``toVersion``.
  for stepIndex in fromVersion ..< toVersion:
    var statements: seq[string] = @[]
    for op in steps[stepIndex]:
      statements.add(composeOp(extensionId, op))
    result.add(statements.join("\n"))

proc releasableColumns*(steps: openArray[LadderStep]; upTo: int): seq[string] =
  ## The columns the first ``upTo`` steps mark releasable, in order.
  for stepIndex in 0 ..< min(upTo, steps.len):
    for op in steps[stepIndex]:
      case op.kind
      of lokCreateTable:
        for column in op.columns:
          if column.releasable: result.add(column.name)
      of lokAddColumn:
        if op.column.releasable: result.add(op.column.name)
      of lokCreateIndex: discard

# -------------------------------------------------------------------------
# Builders, so a product spells a ladder without writing a variant literal.
# -------------------------------------------------------------------------

proc ladderColumn*(name: string; columnType: LadderColumnType;
                   required = false; releasable = false): LadderColumn =
  LadderColumn(name: name, columnType: columnType, required: required,
    releasable: releasable)

proc withDefault*(column: LadderColumn; value: LadderValue): LadderColumn =
  result = column
  result.hasDefault = true
  result.default = value

proc withAllowed*(column: LadderColumn;
                  values: openArray[LadderValue]): LadderColumn =
  result = column
  result.allowed = @values

proc createTable*(columns: openArray[LadderColumn]): LadderOp =
  LadderOp(kind: lokCreateTable, columns: @columns)

proc addColumn*(column: LadderColumn): LadderOp =
  LadderOp(kind: lokAddColumn, column: column)

proc createIndex*(name: string; columns: openArray[string];
                  unique = false): LadderOp =
  LadderOp(kind: lokCreateIndex, indexName: name, unique: unique,
    indexColumns: @columns)

proc ladderText*(value: string): LadderValue = LadderValue(kind: lvText, text: value)
proc ladderInt*(value: int64): LadderValue = LadderValue(kind: lvInt, number: value)
proc ladderReal*(value: float64): LadderValue = LadderValue(kind: lvReal, real: value)
proc ladderNull*(): LadderValue = LadderValue(kind: lvNull)

# -------------------------------------------------------------------------
# Equality. Nim derives no `==` for a case object, and a product compares
# the ladder it declares with the one a shared module defines.
# -------------------------------------------------------------------------

proc `==`*(a, b: LadderValue): bool = sameCell(a, b)

proc `==`*(a, b: LadderColumn): bool =
  a.name == b.name and a.columnType == b.columnType and
    a.required == b.required and a.hasDefault == b.hasDefault and
    (not a.hasDefault or a.default == b.default) and
    a.allowed == b.allowed and a.releasable == b.releasable

proc `==`*(a, b: LadderOp): bool =
  if a.kind != b.kind: return false
  case a.kind
  of lokCreateTable: a.columns == b.columns
  of lokAddColumn: a.column == b.column
  of lokCreateIndex:
    a.indexName == b.indexName and a.unique == b.unique and
      a.indexColumns == b.indexColumns
