## An extension's ladder as data, and the DDL RunQuota composes from it.
##
## A product that keeps its own facts beside the execution spine declares an
## extension table, ``ext_<extension_id>``, and a ladder of versions for it.
## The ladder used to be SQL text the product wrote and the daemon ran with
## its own rights on the whole store, so one declaration could drop the
## spine's immutability triggers or attach a file of the client's choosing.
## It is now DATA: each step is a list of three kinds of operation (create
## the table, add a column, create an index), and this module is the one
## place that turns a step into SQL.
##
## The rules are the observation store's "Declarations are data": a column
## name is a lowercase identifier of at most 64 bytes and never one of the
## two key columns; the table is created exactly once, as the first
## operation of step 0; an added required column carries a default
## (SQLite's own rule for ``alter table ... add column``,
## https://www.sqlite.org/lang_altertable.html#alter_table_add_column);
## defaults and allowed values are values of the column's type. A ladder
## that breaks one is refused BEFORE anything runs (``ladderProblem``).
##
## WHY THE KEY AND THE FOREIGN KEY ARE NOT PART OF THE DECLARATION. Every
## extension table is keyed on (``host_id``, ``execution_id``) with a foreign
## key to ``executions``; composing them here makes that shape true by
## construction instead of something a check has to catch afterwards.
##
## WHY VALUES ARE WRITTEN AS LITERALS. DDL takes no bound parameters, so a
## default or an allowed value has to appear in the statement's text. They
## are written by the encoders below -- an integer by ``$``, a real by its
## shortest round-trip form, text quoted with every ``'`` doubled
## (https://www.sqlite.org/lang_expr.html#literal_values_constants_) -- and a
## value those cannot write faithfully (a NUL byte, a NaN, an infinity) is
## refused rather than approximated.
##
## The module is pure: no SQLite, no I/O. The client links it to render the
## same DDL for a daemon older than the wire form that carries the ladder as
## data, so what such a daemon runs is still this composition.

import std/[math, strutils]

const
  maxExtensionIdentifierLength* = 64
    ## Column names, index names and extension ids.
  maxExtensionSteps* = 64
  maxExtensionOperationsPerStep* = 64
  maxExtensionColumnsPerTable* = 256
  maxExtensionAllowedValues* = 64
  maxExtensionIndexColumns* = 16
  extensionKeyColumns* = ["host_id", "execution_id"]
    ## RunQuota's, in every extension table; never a payload column name.
  sqliteKeywords* = [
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
    ## The 147 keywords of https://www.sqlite.org/lang_keywords.html. A name
    ## is written into DDL and into a row's insert unquoted, so a keyword
    ## is refused as a name rather than quoted.
  rowidAliases* = ["rowid", "oid", "_rowid_"]
    ## A column with one of these names shadows the table's row id, which
    ## RunQuota's own maintenance (export redaction) addresses rows by.

type
  ExtensionColumnType* = enum
    ectText = 1, ectInteger = 2, ectReal = 3, ectBlob = 4

  ExtensionLiteralKind* = enum
    elkText, elkInteger, elkReal

  ExtensionLiteral* = object
    ## A default or an allowed value. There is no blob literal: a blob
    ## column takes neither.
    case kind*: ExtensionLiteralKind
    of elkText: text*: string
    of elkInteger: integer*: int64
    of elkReal: real*: float64

  ExtensionColumnSpec* = object
    name*: string
    columnType*: ExtensionColumnType
    required*: bool
      ## ``not null``.
    hasDefault*: bool
    defaultValue*: ExtensionLiteral
    allowedValues*: seq[ExtensionLiteral]
      ## Empty: any value of the type. Otherwise the column is constrained
      ## to these; NULL stays allowed unless ``required``.

  ExtensionOperationKind* = enum
    ## A discriminant starts at 0; on the wire the kinds are 1, 2 and 3
    ## (``extensionOperationWireKind``).
    eokCreateTable, eokAddColumn, eokCreateIndex

  ExtensionOperation* = object
    case kind*: ExtensionOperationKind
    of eokCreateTable:
      columns*: seq[ExtensionColumnSpec]
    of eokAddColumn:
      column*: ExtensionColumnSpec
    of eokCreateIndex:
      indexName*: string
        ## The index is ``ext_<extension_id>__<indexName>``.
      unique*: bool
      indexColumns*: seq[string]

  ExtensionStep* = object
    ## Takes the table from version ``i`` to ``i + 1``, where ``i`` is the
    ## step's position in the ladder.
    operations*: seq[ExtensionOperation]

proc extensionOperationWireKind*(kind: ExtensionOperationKind): uint8 =
  uint8(ord(kind) + 1)

proc `==`*(a, b: ExtensionLiteral): bool =
  ## Variant objects get no derived equality in Nim. A real compares by
  ## its bits, so a NaN equals itself and 0.0 differs from -0.0: the
  ## question is whether two ladders say the same thing.
  if a.kind != b.kind:
    return false
  case a.kind
  of elkText: a.text == b.text
  of elkInteger: a.integer == b.integer
  of elkReal: cast[uint64](a.real) == cast[uint64](b.real)

proc `==`*(a, b: ExtensionOperation): bool =
  if a.kind != b.kind:
    return false
  case a.kind
  of eokCreateTable: a.columns == b.columns
  of eokAddColumn: a.column == b.column
  of eokCreateIndex:
    a.indexName == b.indexName and a.unique == b.unique and
      a.indexColumns == b.indexColumns

proc textLiteral*(value: string): ExtensionLiteral =
  ExtensionLiteral(kind: elkText, text: value)

proc integerLiteral*(value: int64): ExtensionLiteral =
  ExtensionLiteral(kind: elkInteger, integer: value)

proc realLiteral*(value: float64): ExtensionLiteral =
  ExtensionLiteral(kind: elkReal, real: value)

proc column*(name: string; columnType: ExtensionColumnType;
             required = false; allowed: openArray[ExtensionLiteral] = []):
    ExtensionColumnSpec =
  ExtensionColumnSpec(name: name, columnType: columnType, required: required,
    allowedValues: @allowed)

proc withDefault*(spec: ExtensionColumnSpec;
                  value: ExtensionLiteral): ExtensionColumnSpec =
  result = spec
  result.hasDefault = true
  result.defaultValue = value

proc createTable*(columns: openArray[ExtensionColumnSpec]): ExtensionOperation =
  ExtensionOperation(kind: eokCreateTable, columns: @columns)

proc addColumn*(spec: ExtensionColumnSpec): ExtensionOperation =
  ExtensionOperation(kind: eokAddColumn, column: spec)

proc createIndex*(name: string; columns: openArray[string];
                  unique = false): ExtensionOperation =
  ExtensionOperation(kind: eokCreateIndex, indexName: name, unique: unique,
    indexColumns: @columns)

proc isExtensionIdentifier*(name: string): bool =
  ## A lowercase letter, then lowercase letters, digits and ``_``, at most
  ## 64 bytes, and neither an SQLite keyword nor a name of the row id.
  ## Identifiers that pass are written into DDL and into a row's insert
  ## unquoted; nothing else ever is. The first character is a letter, as
  ## the row path's own rule (``isStorableIdentifier``) requires, so a
  ## column that can be declared can also be written.
  if name.len == 0 or name.len > maxExtensionIdentifierLength:
    return false
  if name[0] notin {'a' .. 'z'}:
    return false
  for c in name:
    if c notin {'a' .. 'z', '0' .. '9', '_'}:
      return false
  name notin sqliteKeywords and name notin rowidAliases

proc isExtensionId*(extensionId: string): bool =
  ## An extension id: an identifier (``isExtensionIdentifier``) without
  ## ``__``, which composes table names (``ext_<id>``) and index names
  ## (``ext_<id>__<name>``) that cannot collide.
  isExtensionIdentifier(extensionId) and "__" notin extensionId

proc extensionTableNameOf*(extensionId: string): string =
  "ext_" & extensionId

proc literalMatches(value: ExtensionLiteral;
                    columnType: ExtensionColumnType): bool =
  case columnType
  of ectText: value.kind == elkText
  of ectInteger: value.kind == elkInteger
  of ectReal: value.kind in {elkReal, elkInteger}
  of ectBlob: false

proc literalProblem(value: ExtensionLiteral): string =
  case value.kind
  of elkText:
    if '\0' in value.text: "a text value holds a NUL byte" else: ""
  of elkInteger: ""
  of elkReal:
    if value.real.classify in {fcNan, fcInf, fcNegInf}:
      "a real value is not finite"
    else: ""

proc columnProblem(spec: ExtensionColumnSpec; added: bool): string =
  if not isExtensionIdentifier(spec.name):
    return "column name `" & spec.name & "` is not a lowercase identifier " &
      "of at most 64 bytes"
  if spec.name in extensionKeyColumns:
    return "column name `" & spec.name & "` is one of RunQuota's key columns"
  if spec.hasDefault:
    if not literalMatches(spec.defaultValue, spec.columnType):
      return "the default of `" & spec.name & "` is not a " &
        $spec.columnType & " value"
    let problem = literalProblem(spec.defaultValue)
    if problem.len > 0:
      return "the default of `" & spec.name & "`: " & problem
    # A default the column's own constraint refuses would fail every row
    # that omits the column, silently: a row write has no answer.
    if spec.allowedValues.len > 0 and
        spec.defaultValue notin spec.allowedValues:
      return "the default of `" & spec.name & "` is not one of its " &
        "allowed values"
  if spec.allowedValues.len > maxExtensionAllowedValues:
    return "`" & spec.name & "` allows more than " &
      $maxExtensionAllowedValues & " values"
  for value in spec.allowedValues:
    if not literalMatches(value, spec.columnType):
      return "an allowed value of `" & spec.name & "` is not a " &
        $spec.columnType & " value"
    let problem = literalProblem(value)
    if problem.len > 0:
      return "an allowed value of `" & spec.name & "`: " & problem
  if added and spec.required and not spec.hasDefault:
    return "added column `" & spec.name & "` is required and has no default"
  ""

proc ladderProblem*(extensionId: string;
                    steps: openArray[ExtensionStep]): string =
  ## "" when ``steps`` is a ladder RunQuota can compose; otherwise why not.
  ## Checks the whole ladder, every step, before any of it may run: a step
  ## refused halfway up would leave a table no declared version describes.
  if not isExtensionIdentifier(extensionId):
    return "extension id `" & extensionId & "` is not a lowercase identifier"
  if "__" in extensionId:
    # `ext_<id>__<index>` names an index; an id holding `__` could name
    # another extension's index as its table.
    return "extension id `" & extensionId & "` holds `__`"
  if extensionTableNameOf(extensionId).len > maxExtensionIdentifierLength:
    return "extension id `" & extensionId & "` is too long for its table name"
  if steps.len == 0:
    return "the ladder has no step"
  if steps.len > maxExtensionSteps:
    return "the ladder has more than " & $maxExtensionSteps & " steps"
  var columns: seq[string] = @[]
  var indexes: seq[string] = @[]
  var created = false
  for i, step in steps:
    if step.operations.len == 0:
      return "step " & $i & " has no operation"
    if step.operations.len > maxExtensionOperationsPerStep:
      return "step " & $i & " has more than " &
        $maxExtensionOperationsPerStep & " operations"
    for j, op in step.operations:
      let at = "step " & $i & ", operation " & $j & ": "
      case op.kind
      of eokCreateTable:
        if created or i != 0 or j != 0:
          return at & "the table is created once, as the first operation " &
            "of step 0"
        if op.columns.len == 0:
          return at & "the table has no payload column"
        created = true
        for spec in op.columns:
          let problem = columnProblem(spec, added = false)
          if problem.len > 0:
            return at & problem
          if spec.name in columns:
            return at & "column `" & spec.name & "` is declared twice"
          columns.add(spec.name)
      of eokAddColumn:
        if not created or i == 0:
          return at & "a column is added in a later step than the create; " &
            "step 0 creates the table"
        let problem = columnProblem(op.column, added = true)
        if problem.len > 0:
          return at & problem
        if op.column.name in columns:
          return at & "column `" & op.column.name & "` is declared twice"
        columns.add(op.column.name)
      of eokCreateIndex:
        if not created:
          return at & "an index is created before the table"
        if not isExtensionIdentifier(op.indexName):
          return at & "index name `" & op.indexName & "` is not a " &
            "lowercase identifier"
        let full = extensionTableNameOf(extensionId) & "__" & op.indexName
        if full.len > 2 * maxExtensionIdentifierLength:
          return at & "index name `" & op.indexName & "` is too long"
        if full in indexes:
          return at & "index `" & op.indexName & "` is declared twice"
        indexes.add(full)
        if op.indexColumns.len == 0 or
            op.indexColumns.len > maxExtensionIndexColumns:
          return at & "an index names 1 to " & $maxExtensionIndexColumns &
            " columns"
        for name in op.indexColumns:
          if name notin columns and name notin extensionKeyColumns:
            return at & "index column `" & name & "` is not a column of " &
              "the table"
      if columns.len > maxExtensionColumnsPerTable:
        return at & "the table has more than " &
          $maxExtensionColumnsPerTable & " payload columns"
  ""

proc sqlLiteral*(value: ExtensionLiteral): string =
  ## The literal as SQL text. Callers have passed ``ladderProblem``, so the
  ## value is writable.
  case value.kind
  of elkText: "'" & value.text.replace("'", "''") & "'"
  of elkInteger: $value.integer
  of elkReal:
    # The shortest form that reads back to the same double, with a decimal
    # point or exponent so SQLite takes it as a real and not an integer.
    var text = $value.real
    if '.' notin text and 'e' notin text and 'E' notin text:
      text.add(".0")
    text

proc columnDdl(spec: ExtensionColumnSpec): string =
  result = spec.name & " " & toLowerAscii(($spec.columnType)[3 .. ^1])
  if spec.required:
    result.add(" not null")
  if spec.hasDefault:
    result.add(" default " & sqlLiteral(spec.defaultValue))
  if spec.allowedValues.len > 0:
    var values: seq[string] = @[]
    for value in spec.allowedValues:
      values.add(sqlLiteral(value))
    result.add(" check (" & spec.name & " in (" & values.join(", ") & "))")

proc composeStep*(extensionId: string; step: ExtensionStep): string =
  ## The DDL for one step, one statement per line. Callers have passed
  ## ``ladderProblem`` for the ladder this step belongs to.
  let table = extensionTableNameOf(extensionId)
  for op in step.operations:
    case op.kind
    of eokCreateTable:
      var parts = @["host_id text not null", "execution_id text not null"]
      for spec in op.columns:
        parts.add(columnDdl(spec))
      parts.add("primary key (host_id, execution_id)")
      parts.add("foreign key (host_id, execution_id) references " &
        "executions(host_id, execution_id)")
      result.add("create table " & table & " (" & parts.join(", ") & ");\n")
    of eokAddColumn:
      result.add("alter table " & table & " add column " &
        columnDdl(op.column) & ";\n")
    of eokCreateIndex:
      result.add("create " & (if op.unique: "unique " else: "") & "index " &
        table & "__" & op.indexName & " on " & table & "(" &
        op.indexColumns.join(", ") & ");\n")

proc composeLadder*(extensionId: string; steps: openArray[ExtensionStep]):
    seq[string] =
  ## One DDL script per step, for a daemon that still takes text. Callers
  ## have passed ``ladderProblem``.
  for step in steps:
    result.add(composeStep(extensionId, step))
