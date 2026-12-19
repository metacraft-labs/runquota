## Extension declarations as data: the ladder a product declares for its own
## extension table, and the one composer that turns it into DDL.
##
## WHY A LADDER IS DATA. A declaration used to carry SQL text that the daemon
## ran with its own rights on the whole store, so a client could drop a spine
## trigger or attach a file. Here a ladder is a list of steps, each a list of
## four kinds of operation (create the table, add a column, create an
## index, release a column), and RunQuota alone writes the SQL. The two key
## columns, the primary key on them and the foreign key to ``executions``
## are always RunQuota's, so the table's shape holds by construction.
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
## does not interpret the column (the store's opaque-extensions rule). A
## column is marked where it is declared, or by a RELEASE in a later step:
## the owner's statement about a column an earlier version declared, from
## that version on. A release composes no SQL; the mark lives in the
## recorded ladder alone, so the rows the table already holds stay as they
## are (protocol minor ``LadderReleaseMinor``).

import std/[math, sets, strutils]


type
  LadderValueKind* = enum
    lvNull, lvText, lvInt, lvReal

  LadderValue* = object
    ## One value a ladder names: a column's default or one of its allowed
    ## values. Its own small type, so a product can spell a ladder without
    ## depending on RunQuota's wire codec. ``encodeLadder`` writes it in an
    ## extension-row cell's byte form.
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
    ## table, 2 add a column, 3 create an index, 4 release a column, 5 create
    ## a run-keyed table); a case
    ## discriminant must start at zero.
    lokCreateTable
    lokAddColumn
    lokCreateIndex
    lokReleaseColumn
      ## Marks a column an EARLIER step declared releasable, from this
      ## step's version on. Composes no DDL.
    lokCreateRunTable
      ## Creates a RUN-KEYED table: keyed on (``host_id``, ``run_id``,
      ## ``row_index``) with a foreign key to ``runs``, for facts about a
      ## run that no execution carries (a build whose every action was a
      ## cache hit executes nothing). Like ``lokCreateTable``, exactly once,
      ## as the first operation of step 0 (protocol minor
      ## ``RunExtensionMinor``).

  LadderOp* = object
    case kind*: LadderOpKind
    of lokCreateTable, lokCreateRunTable:
      columns*: seq[LadderColumn]
    of lokAddColumn:
      column*: LadderColumn
    of lokCreateIndex:
      indexName*: string
      unique*: bool
      indexColumns*: seq[string]
    of lokReleaseColumn:
      releasedName*: string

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
  LadderKeyRunColumn* = "run_id"
  LadderKeyRowIndexColumn* = "row_index"
    ## The key of a run-keyed table (``lokCreateRunTable``) after
    ## ``host_id``: the run, and the row's index within it, which the
    ## client numbers. An integer and not a client-chosen text, so no
    ## key column of a run-keyed table can carry a path past an export
    ## policy that redacts extension text.
  LadderRunKeyColumns* = [LadderKeyHostColumn, LadderKeyRunColumn,
    LadderKeyRowIndexColumn]
  LadderRunReservedColumns* = [LadderKeyHostColumn, LadderKeyExecutionColumn,
    LadderKeyRunColumn, LadderKeyRowIndexColumn]
    ## The names no payload column of a run-keyed table may take: its own
    ## key, and ``execution_id``, so a table that has an ``execution_id``
    ## column is always execution-keyed and its shape is told from its
    ## columns. An execution-keyed table reserves only its own key, as it
    ## always has: a payload ``run_id`` there stays a payload column.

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

proc columnRefusal(column: LadderColumn; added: bool;
                   runKeyed = false): string =
  if not isLadderIdentifier(column.name):
    return "column name " & column.name.escape & " is not an identifier"
  if column.name in [LadderKeyHostColumn, LadderKeyExecutionColumn] or
      (runKeyed and column.name in LadderRunReservedColumns):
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

proc isRunKeyed*(steps: openArray[LadderStep]): bool =
  ## Whether this ladder creates a run-keyed table (``lokCreateRunTable``).
  ## A table's shape is fixed by the operation that creates it.
  steps.len > 0 and steps[0].len > 0 and
    steps[0][0].kind == lokCreateRunTable

proc keyColumnsOf*(runKeyed: bool): seq[string] =
  ## The key columns RunQuota composes for a table of this shape, in order.
  if runKeyed: @LadderRunKeyColumns
  else: @[LadderKeyHostColumn, LadderKeyExecutionColumn]

proc stepsRefusal*(steps: openArray[LadderStep]; upTo: int): string =
  ## Why the first ``upTo`` steps of this ladder must be refused, or "" if
  ## they may be composed: every rule of the steps themselves, without the
  ## rule on the extension's id, which an extension registered before that
  ## rule does not keep.
  if upTo < 1:
    return "a ladder needs at least one step"
  if steps.len > MaxLadderSteps:
    return "more than " & $MaxLadderSteps & " steps"
  if upTo > steps.len:
    return "version " & $upTo & " needs " & $upTo & " steps, the ladder has " &
      $steps.len
  let runKeyed = isRunKeyed(steps)
  var columns = initHashSet[string]()
  for key in keyColumnsOf(runKeyed):
    columns.incl(key)
  var indexes = initHashSet[string]()
  var releasable = initHashSet[string]()
    # Every column marked releasable so far, where it was declared or by a
    # release.
  for stepIndex in 0 ..< upTo:
    let step = steps[stepIndex]
    # The columns earlier steps declared: a release names one of them, never
    # a column its own step adds (that column is marked where it is
    # declared).
    let earlier = columns
    if step.len == 0:
      return "step " & $stepIndex & " is empty"
    if step.len > MaxLadderOpsPerStep:
      return "step " & $stepIndex & " has more than " & $MaxLadderOpsPerStep &
        " operations"
    for opIndex, op in step:
      let first = stepIndex == 0 and opIndex == 0
      case op.kind
      of lokCreateTable, lokCreateRunTable:
        if not first:
          return "the table is created by the first operation of step 0 " &
            "and nowhere else"
        if op.columns.len < 1 or op.columns.len > MaxCreateColumns:
          return "the table needs 1 to " & $MaxCreateColumns & " columns"
        for column in op.columns:
          let why = columnRefusal(column, added = false, runKeyed)
          if why.len > 0: return why
          if column.name in columns:
            return "column " & column.name & " is declared twice"
          columns.incl(column.name)
          if column.releasable: releasable.incl(column.name)
      of lokAddColumn:
        if first:
          return "step 0 must begin by creating the table"
        let why = columnRefusal(op.column, added = true, runKeyed)
        if why.len > 0: return why
        if op.column.name in columns:
          return "column " & op.column.name & " is declared twice"
        columns.incl(op.column.name)
        if op.column.releasable: releasable.incl(op.column.name)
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
      of lokReleaseColumn:
        if first:
          return "step 0 must begin by creating the table"
        let name = op.releasedName
        if name in keyColumnsOf(runKeyed):
          return "release names " & name & ", a key column"
        if not isLadderIdentifier(name) or name notin earlier:
          return "release names column " & name.escape &
            ", which no earlier step declares"
        if name in releasable:
          return "release names column " & name &
            ", which is already releasable"
        releasable.incl(name)
  ""

proc ladderRefusal*(extensionId: string; steps: openArray[LadderStep];
                    upTo: int): string =
  ## Why the first ``upTo`` steps of this ladder must be refused, or "" if
  ## they may be composed. Every rule a declaration must keep is checked
  ## here, before any SQL exists.
  if not isExtensionIdentifier(extensionId):
    return "extension id " & extensionId.escape & " is not an identifier"
  stepsRefusal(steps, upTo)

proc ladderColumnNames*(steps: openArray[LadderStep]; upTo: int): seq[string] =
  ## Every column the table has after the first ``upTo`` steps, in the order
  ## the composer writes them: the key columns, then each payload column.
  result = keyColumnsOf(isRunKeyed(steps))
  for stepIndex in 0 ..< min(upTo, steps.len):
    for op in steps[stepIndex]:
      case op.kind
      of lokCreateTable, lokCreateRunTable:
        for column in op.columns: result.add(column.name)
      of lokAddColumn: result.add(op.column.name)
      of lokCreateIndex, lokReleaseColumn: discard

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
  ## The statement for one operation; "" for a release, which changes no
  ## table.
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
  of lokCreateRunTable:
    # THE RUN'S KEY, AND A FOREIGN KEY TO ``runs``: a row names a run the
    # store holds, as an execution-keyed row names an execution.
    var parts = @[LadderKeyHostColumn & " text not null",
                  LadderKeyRunColumn & " text not null",
                  LadderKeyRowIndexColumn & " integer not null check (" &
                    LadderKeyRowIndexColumn & " >= 0)"]
    for column in op.columns:
      parts.add(columnDefinition(column))
    parts.add("primary key (" & LadderRunKeyColumns.join(", ") & ")")
    parts.add("foreign key (" & LadderKeyHostColumn & ", " &
      LadderKeyRunColumn & ") references runs(" & LadderKeyHostColumn & ", " &
      LadderKeyRunColumn & ")")
    "create table " & table & " (" & parts.join(", ") & ");"
  of lokAddColumn:
    "alter table " & table & " add column " & columnDefinition(op.column) & ";"
  of lokCreateIndex:
    "create " & (if op.unique: "unique " else: "") & "index " & table & "__" &
      op.indexName & " on " & table & " (" & op.indexColumns.join(", ") & ");"
  of lokReleaseColumn:
    ""

proc composeSteps*(extensionId: string; steps: openArray[LadderStep];
                   fromVersion, toVersion: int): seq[string] =
  ## The DDL taking the extension's table from ``fromVersion`` to
  ## ``toVersion``: one string per step, its statements separated by
  ## newlines. The caller has checked ``ladderRefusal`` for ``toVersion``.
  ## A step of releases alone composes "": it changes no table, only the
  ## ladder the store records.
  for stepIndex in fromVersion ..< toVersion:
    var statements: seq[string] = @[]
    for op in steps[stepIndex]:
      let statement = composeOp(extensionId, op)
      if statement.len > 0:
        statements.add(statement)
    result.add(statements.join("\n"))

proc releasableColumns*(steps: openArray[LadderStep]; upTo: int): seq[string] =
  ## The columns the first ``upTo`` steps mark releasable, in the order they
  ## are marked: where a column is declared, or by a later release.
  for stepIndex in 0 ..< min(upTo, steps.len):
    for op in steps[stepIndex]:
      case op.kind
      of lokCreateTable, lokCreateRunTable:
        for column in op.columns:
          if column.releasable: result.add(column.name)
      of lokAddColumn:
        if op.column.releasable: result.add(op.column.name)
      of lokCreateIndex: discard
      of lokReleaseColumn:
        if op.releasedName notin result: result.add(op.releasedName)

proc hasReleases*(steps: openArray[LadderStep]; upTo: int): bool =
  ## Whether any of the first ``upTo`` steps releases a column, which only
  ## a daemon at ``LadderReleaseMinor`` or above can be told.
  for stepIndex in 0 ..< min(upTo, steps.len):
    for op in steps[stepIndex]:
      if op.kind == lokReleaseColumn: return true
  false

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

proc createRunTable*(columns: openArray[LadderColumn]): LadderOp =
  ## A run-keyed table (``lokCreateRunTable``).
  LadderOp(kind: lokCreateRunTable, columns: @columns)

proc ladderIsRunKeyed*(encoded: string): bool =
  ## Whether a ladder in ``encodeLadder``'s form creates a run-keyed table,
  ## read from its first operation's kind byte (after the u32 step count
  ## and the first step's u32 operation count) without decoding the rest.
  encoded.len > 8 and ord(encoded[8]) == 5

proc hasRunTable*(steps: openArray[LadderStep]; upTo: int): bool =
  ## Whether the first ``upTo`` steps create a run-keyed table, which only
  ## a daemon at ``RunExtensionMinor`` or above can be told.
  upTo > 0 and isRunKeyed(steps)

proc addColumn*(column: LadderColumn): LadderOp =
  LadderOp(kind: lokAddColumn, column: column)

proc createIndex*(name: string; columns: openArray[string];
                  unique = false): LadderOp =
  LadderOp(kind: lokCreateIndex, indexName: name, unique: unique,
    indexColumns: @columns)

proc releaseColumn*(name: string): LadderOp =
  ## Marks ``name``, a column an earlier step declared, releasable from
  ## this step's version on.
  LadderOp(kind: lokReleaseColumn, releasedName: name)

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
  of lokCreateTable, lokCreateRunTable: a.columns == b.columns
  of lokAddColumn: a.column == b.column
  of lokCreateIndex:
    a.indexName == b.indexName and a.unique == b.unique and
      a.indexColumns == b.indexColumns
  of lokReleaseColumn: a.releasedName == b.releasedName

# -------------------------------------------------------------------------
# The canonical encoding. ONE BYTE FORM for a ladder, used on the wire (the
# tail of a data-form `DeclareExtension`, after the version) and by the
# store, which keeps it in its registry and takes the ladder's digest over
# it. Little-endian integers; a string is a u32 length and its bytes; a
# value is a u8 kind (0 null, 1 text, 2 integer, 3 real), its text, a u64
# integer and the u64 bits of a real, every field present whatever the kind,
# so the form matches an extension-row cell byte for byte.
#
# CANONICAL because it is a function of the steps alone: the encoder writes
# zeros in the fields a value's kind does not use, and the store encodes the
# steps it decoded rather than keeping the bytes a client sent (a decoder
# drops whatever a sender put in those unused fields), so two declarations of
# one ladder always encode, and digest, alike.
# -------------------------------------------------------------------------

proc putU8(output: var string; value: uint8) =
  output.add(char(value))

proc putU32(output: var string; value: uint32) =
  for shift in countup(0, 24, 8):
    output.add(char((value shr uint32(shift)) and 0xff'u32))

proc putU64(output: var string; value: uint64) =
  for shift in countup(0, 56, 8):
    output.add(char((value shr uint64(shift)) and 0xff'u64))

proc putString(output: var string; value: string) =
  output.putU32(uint32(value.len))
  output.add(value)

proc putValue(output: var string; value: LadderValue) =
  output.putU8(uint8(ord(value.kind)))
  case value.kind
  of lvNull:
    output.putString(""); output.putU64(0); output.putU64(0)
  of lvText:
    output.putString(value.text); output.putU64(0); output.putU64(0)
  of lvInt:
    output.putString(""); output.putU64(cast[uint64](value.number))
    output.putU64(0)
  of lvReal:
    output.putString(""); output.putU64(0)
    output.putU64(cast[uint64](value.real))

proc putColumn(output: var string; column: LadderColumn) =
  var flags = 0'u8
  if column.required: flags = flags or ColumnFlagRequired
  if column.hasDefault: flags = flags or ColumnFlagHasDefault
  if column.releasable: flags = flags or ColumnFlagReleasable
  output.putString(column.name)
  output.putU8(uint8(ord(column.columnType)))
  output.putU8(flags)
  if column.hasDefault:
    output.putValue(column.default)
  output.putU32(uint32(column.allowed.len))
  for value in column.allowed:
    output.putValue(value)

proc encodeLadder*(steps: openArray[LadderStep]): string =
  ## A u32 count of steps; per step a u32 count of operations; per
  ## operation a u8 kind (1 create the table, 2 add a column, 3 create an
  ## index, 4 release a column, 5 create a run-keyed table) and its payload
  ## (kind 5's is kind 1's).
  result.putU32(uint32(steps.len))
  for step in steps:
    result.putU32(uint32(step.len))
    for op in step:
      result.putU8(uint8(ord(op.kind) + 1))
      case op.kind
      of lokCreateTable, lokCreateRunTable:
        result.putU32(uint32(op.columns.len))
        for column in op.columns:
          result.putColumn(column)
      of lokAddColumn:
        result.putColumn(op.column)
      of lokCreateIndex:
        result.putString(op.indexName)
        result.putU8(if op.unique: 1'u8 else: 0'u8)
        result.putU32(uint32(op.indexColumns.len))
        for name in op.indexColumns:
          result.putString(name)
      of lokReleaseColumn:
        result.putString(op.releasedName)

type LadderCursor = object
  data: string
  pos: int

proc takeU8(c: var LadderCursor; value: var uint8): bool =
  if c.pos + 1 > c.data.len: return false
  value = uint8(ord(c.data[c.pos])); inc c.pos
  true

proc takeU32(c: var LadderCursor; value: var uint32): bool =
  if c.pos + 4 > c.data.len: return false
  value = 0
  for i in 0 ..< 4:
    value = value or (uint32(ord(c.data[c.pos + i])) shl uint32(i * 8))
  inc c.pos, 4
  true

proc takeU64(c: var LadderCursor; value: var uint64): bool =
  if c.pos + 8 > c.data.len: return false
  value = 0
  for i in 0 ..< 8:
    value = value or (uint64(ord(c.data[c.pos + i])) shl uint64(i * 8))
  inc c.pos, 8
  true

proc takeString(c: var LadderCursor; value: var string;
                limit: int): bool =
  ## BOUNDED BEFORE ALLOCATING: a length above ``limit`` is refused before
  ## its bytes are read.
  var length: uint32
  if not c.takeU32(length): return false
  if int64(length) > int64(limit) or c.pos + int(length) > c.data.len:
    return false
  value = c.data.substr(c.pos, c.pos + int(length) - 1)
  inc c.pos, int(length)
  true

const MaxLadderText = 1_048_576
  ## The longest text value a ladder carries (a default or an allowed
  ## value), refused before it is read. A frame is bounded by its own
  ## negotiated limit too; this bound also holds for a ladder read back
  ## from a store.

proc takeValue(c: var LadderCursor; value: var LadderValue): bool =
  var kindRaw: uint8
  var text: string
  var number, realBits: uint64
  if not c.takeU8(kindRaw): return false
  if kindRaw > uint8(ord(high(LadderValueKind))): return false
  if not c.takeString(text, MaxLadderText): return false
  if not c.takeU64(number): return false
  if not c.takeU64(realBits): return false
  value = case LadderValueKind(kindRaw)
    of lvNull: ladderNull()
    of lvText: ladderText(text)
    of lvInt: ladderInt(cast[int64](number))
    of lvReal: ladderReal(cast[float64](realBits))
  true

proc takeColumn(c: var LadderCursor; column: var LadderColumn): bool =
  # Every flag bit this form does not know is refused: a bit a daemon
  # ignored would be a rule it silently dropped.
  var name: string
  var typeRaw, flags: uint8
  if not c.takeString(name, MaxLadderIdentifier): return false
  if not c.takeU8(typeRaw): return false
  if typeRaw < 1 or typeRaw > 4: return false
  if not c.takeU8(flags): return false
  if (flags and not KnownColumnFlags) != 0: return false
  column = LadderColumn(name: name, columnType: LadderColumnType(typeRaw),
    required: (flags and ColumnFlagRequired) != 0,
    hasDefault: (flags and ColumnFlagHasDefault) != 0,
    releasable: (flags and ColumnFlagReleasable) != 0)
  if column.hasDefault:
    if not c.takeValue(column.default): return false
  var allowedCount: uint32
  if not c.takeU32(allowedCount): return false
  if allowedCount > uint32(MaxAllowedValues): return false
  for _ in 0 ..< allowedCount:
    var value: LadderValue
    if not c.takeValue(value): return false
    column.allowed.add(value)
  true

proc decodeLadder*(data: string; pos: var int;
                   steps: var seq[LadderStep];
                   releases = true; runTables = true): bool =
  ## Reads ``encodeLadder``'s form from ``data`` at ``pos`` and advances
  ## ``pos`` past it. Every count is bounded before anything is allocated,
  ## and an operation kind this form does not define is refused. Leaves
  ## ``pos`` and ``steps`` unchanged on a refusal. ``releases`` false reads
  ## the form as it was before kind 4 (a release) existed, which refuses
  ## it: the wire form from a client below ``LadderReleaseMinor``.
  ## ``runTables`` false likewise refuses kind 5 (a run-keyed table), the
  ## form from a client below ``RunExtensionMinor``.
  var c = LadderCursor(data: data, pos: pos)
  var stepCount: uint32
  if not c.takeU32(stepCount): return false
  if stepCount > uint32(MaxLadderSteps): return false
  var decoded: seq[LadderStep] = @[]
  for _ in 0 ..< stepCount:
    var opCount: uint32
    if not c.takeU32(opCount): return false
    if opCount > uint32(MaxLadderOpsPerStep): return false
    var step: LadderStep = @[]
    for _ in 0 ..< opCount:
      var kindRaw: uint8
      if not c.takeU8(kindRaw): return false
      case kindRaw
      of 1, 5:
        if kindRaw == 5 and not runTables: return false
        var columnCount: uint32
        if not c.takeU32(columnCount): return false
        if columnCount > uint32(MaxCreateColumns): return false
        var columns: seq[LadderColumn] = @[]
        for _ in 0 ..< columnCount:
          var column: LadderColumn
          if not c.takeColumn(column): return false
          columns.add(column)
        step.add(if kindRaw == 5: createRunTable(columns)
          else: createTable(columns))
      of 2:
        var column: LadderColumn
        if not c.takeColumn(column): return false
        step.add(LadderOp(kind: lokAddColumn, column: column))
      of 3:
        var name: string
        var uniqueRaw: uint8
        var count: uint32
        if not c.takeString(name, MaxLadderIdentifier): return false
        if not c.takeU8(uniqueRaw): return false
        if uniqueRaw > 1: return false
        if not c.takeU32(count): return false
        if count > uint32(MaxIndexColumns): return false
        var columns: seq[string] = @[]
        for _ in 0 ..< count:
          var column: string
          if not c.takeString(column, MaxLadderIdentifier): return false
          columns.add(column)
        step.add(LadderOp(kind: lokCreateIndex, indexName: name,
          unique: uniqueRaw == 1, indexColumns: columns))
      of 4:
        if not releases: return false
        var name: string
        if not c.takeString(name, MaxLadderIdentifier): return false
        step.add(LadderOp(kind: lokReleaseColumn, releasedName: name))
      else:
        return false
    decoded.add(step)
  steps = decoded
  pos = c.pos
  true

proc decodeLadder*(data: string; steps: var seq[LadderStep]): bool =
  ## The whole of ``data`` is one ladder, with nothing after it.
  var pos = 0
  var decoded: seq[LadderStep]
  if not decodeLadder(data, pos, decoded) or pos != data.len: return false
  steps = decoded
  true
