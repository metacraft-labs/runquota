## A small client over ClickHouse's HTTP interface
## (https://clickhouse.com/docs/en/interfaces/http), as the fleet hub uses it:
## on loopback, with fixed statements.
##
## THE ONE RULE: no value a host shipped is ever part of a statement's
## text. Such a value reaches ClickHouse only in a request BODY:
## - as rows of a `RowBinary` insert (`insertRowBinary`), under a statement
##   built from identifiers this module checks;
## - as an external data table (`selectWithExternal`;
##   https://clickhouse.com/docs/en/engines/table-engines/special/external-data),
##   which a fixed statement reads like a table.
## That shuts out injection, and keeps shipped values out of
## `system.query_log`, which records each query's text: an erased row must
## not survive there.
##
## TYPED QUERY PARAMETERS ARE NOT A BODY. `{name:Type}` with a `param_<name>`
## value is parsed as a value and is safe from injection, but ClickHouse
## (measured on 26.2.5) logs the query with every parameter's value
## substituted into it, as `_CAST(<value>, '<Type>')`. Parameters therefore
## carry only what the hub may log: a host id, a table name, a count, never
## a shipped key or value (`t_hub_clickhouse_client` pins this).
##
## Errors raise `ClickHouseError` carrying the server's message. The message
## can quote a statement, never a row, because no row is in a statement.

import std/[httpclient, monotimes, strutils, times, uri]

const readOnlyParam* = ("readonly", "2")
  ## A read statement's request parameter: read-only, settings still
  ## changeable by the statement's own SETTINGS
  ## (https://clickhouse.com/docs/operations/settings/permissions-for-queries#readonly).
  ## Sent with the request rather than in the statement because ClickHouse
  ## honours `cancel_http_readonly_queries_on_client_close` only for a
  ## request that is read-only itself: measured on 26.2.5, a statement with
  ## `readonly = 1` only in its SETTINGS kept running after its client went
  ## away, one sent with this parameter stopped.

const defaultTimeoutMillis* = 120_000
  ## A statement's client timeout when `ClickHouse.timeoutMillis` is 0:
  ## ingest's, whose waited-for async inserts can take long on a busy server.

type
  ClickHouse* = object
    endpoint*: string
      ## `http://127.0.0.1:<port>`: the HTTP interface on loopback.
    user*: string
    password*: string
    database*: string
      ## The default database of every request, "" for the server's.
    timeoutMillis*: int
      ## How long a request may wait for ClickHouse to send anything
      ## (`std/httpclient`'s timeout, per socket read); 0 for
      ## `defaultTimeoutMillis`.
    deadline*: MonoTime
      ## When set (not the zero `MonoTime`), no request starts after it, and
      ## each wait for data from ClickHouse is capped at what is left of it:
      ## a read's deadline (`read_workers`, A READ HAS A DEADLINE). It is
      ## not a wall-clock bound on a response that keeps arriving.
    cancelOnClientClose*: bool
      ## Send `cancel_http_readonly_queries_on_client_close = 1`, so a
      ## read-only statement stops on the server when the client gives up
      ## on it. See
      ## https://clickhouse.com/docs/operations/settings/settings#cancel_http_readonly_queries_on_client_close

  ClickHouseError* = object of CatchableError
    httpStatus*: int

proc isPlainIdentifier*(name: string): bool =
  ## An unquoted identifier: a letter or `_`, then letters, digits and `_`.
  ## Table and column names are spliced into statements, so they are only
  ## ever names the hub itself chose, and this check refuses anything else.
  if name.len == 0 or name.len > 128:
    return false
  if not (name[0] in {'a'..'z', 'A'..'Z', '_'}):
    return false
  for c in name:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
      return false
  true

proc escapeParamText(value: string): string =
  ## A parameter value is read in ClickHouse's "escaped" text form, in which
  ## a backslash starts an escape sequence; a string inside an array literal
  ## additionally ends at an unescaped quote. Escaping backslash, quote, tab,
  ## newline and carriage return makes every byte string round-trip.
  for c in value:
    case c
    of '\\': result.add("\\\\")
    of '\'': result.add("\\'")
    of '\t': result.add("\\t")
    of '\n': result.add("\\n")
    of '\r': result.add("\\r")
    else: result.add(c)

proc stringParam*(value: string): string =
  ## The `param_<name>` value of a `{name:String}` parameter.
  escapeParamText(value)

proc stringArrayParam*(values: openArray[string]): string =
  ## The `param_<name>` value of a `{name:Array(String)}` parameter.
  result = "["
  for i, v in values:
    if i > 0:
      result.add(",")
    result.add("'" & escapeParamText(v) & "'")
  result.add("]")

proc remainingMillis*(ch: ClickHouse): int =
  ## What is left of `ch.deadline`, in milliseconds; `high(int)` without
  ## one.
  if ch.deadline == default(MonoTime):
    return high(int)
  int((ch.deadline - getMonoTime()).inMilliseconds)

proc request(ch: ClickHouse; query: string;
             params: openArray[(string, string)]; body: string;
             multipart: MultipartData = nil): string =
  var fields = @[("query", query)]
  if ch.database.len > 0:
    fields.add(("database", ch.database))
  for (name, value) in params:
    fields.add((name, value))
  if ch.cancelOnClientClose:
    fields.add(("cancel_http_readonly_queries_on_client_close", "1"))
  let url = ch.endpoint & "/?" & encodeQuery(fields)
  var timeout =
    if ch.timeoutMillis > 0: ch.timeoutMillis else: defaultTimeoutMillis
  let left = ch.remainingMillis()
  if left <= 0:
    raise newException(ClickHouseError,
      "the request's deadline passed before ClickHouse was asked")
  timeout = min(timeout, left)
  var client = newHttpClient(timeout = timeout)
  defer: client.close()
  client.headers = newHttpHeaders({
    "X-ClickHouse-User": ch.user,
    "X-ClickHouse-Key": ch.password})
  var response: Response
  try:
    response = client.request(url, httpMethod = HttpPost, body = body,
      multipart = multipart)
  except CatchableError as error:
    raise newException(ClickHouseError,
      "ClickHouse at " & ch.endpoint & " did not answer: " & error.msg)
  let code = response.code.int
  let answer = response.body
  if code != 200:
    var e = newException(ClickHouseError,
      "ClickHouse refused (HTTP " & $code & "): " & answer.strip())
    e.httpStatus = code
    raise e
  answer

proc execute*(ch: ClickHouse; statement: string;
              params: openArray[(string, string)] = []): string =
  ## Runs a fixed statement the hub wrote, with typed parameters as
  ## `("param_<name>", value)` pairs (see `stringParam`,
  ## `stringArrayParam`). Returns the answer's text.
  ch.request(statement, params, "")

proc insertRowBinary*(ch: ClickHouse; table: string;
                      columns: openArray[string]; rows: string;
                      waitForAsync = true) =
  ## Inserts `rows`, a `RowBinary` body, into `table`. The statement holds
  ## only the table's and the columns' names, which must be plain
  ## identifiers. With `waitForAsync` the insert is buffered by
  ## `async_insert` and returns once its buffer is flushed to a part, so a
  ## following read sees it: the next artifact's anti-join must find the
  ## rows this one inserted.
  if not isPlainIdentifier(table):
    raise newException(ClickHouseError, "not a plain table name: " & table)
  for c in columns:
    if not isPlainIdentifier(c):
      raise newException(ClickHouseError, "not a plain column name: " & c)
  let statement = "INSERT INTO " & table & " (" & columns.join(", ") &
    ") FORMAT RowBinary"
  var settings: seq[(string, string)] = @[]
  if waitForAsync:
    settings = @[("async_insert", "1"), ("wait_for_async_insert", "1")]
  discard ch.request(statement, settings, rows)

proc selectWithExternal*(ch: ClickHouse; statement: string;
                         params: openArray[(string, string)];
                         tableName: string;
                         columns: openArray[(string, string)];
                         rows: string): string =
  ## Runs `statement`, which reads `tableName` as a table whose `columns`
  ## are (name, ClickHouse type) and whose rows are `rows`, a `RowBinary`
  ## body. The rows travel as a multipart file part, outside the query text,
  ## so they never reach `system.query_log`. The hub's ingest sends a
  ## batch's keys this way when it asks which of them it already holds.
  if not isPlainIdentifier(tableName):
    raise newException(ClickHouseError, "not a plain table name: " &
      tableName)
  var structure: seq[string] = @[]
  for (name, kind) in columns:
    if not isPlainIdentifier(name):
      raise newException(ClickHouseError, "not a plain column name: " & name)
    structure.add(name & " " & kind)
  var fields = @params
  fields.add((tableName & "_structure", structure.join(", ")))
  fields.add((tableName & "_format", "RowBinary"))
  var parts = newMultipartData()
  parts.add(tableName, rows, filename = tableName & ".bin",
    contentType = "application/octet-stream", useStream = false)
  ch.request(statement, fields, "", parts)
