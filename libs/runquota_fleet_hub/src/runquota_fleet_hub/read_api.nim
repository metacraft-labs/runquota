## The hub's read API: `GET /v1/stats/top` and `GET /v1/stats/export`.
##
## AN ANSWER IS THE LOCAL SOCKET'S ANSWER. Each route answers the
## `StatsResponseMessage` the local daemon would give for the same subject,
## as JSON (`runquota_protocol/stats_json`), so `runquota stats --fleet`
## builds its answer with the code that builds a local one, and a fleet
## figure named like a local one means exactly what the local one means:
##
## * `top` is the ranking subject: per (`command_stats_id`, `host_id`,
##   `hardware_id`) the number of executions, their summed duration and
##   their longest, as the store's `queryRanking` computes them. It reads the
##   `key_daily` rollup, whose per-day count, sum and maximum add up to
##   exactly those figures, so a ranking over the fleet's whole history
##   never scans raw executions.
## * `export` is the export subject: one row per execution, newest first,
##   rendered by the store's own `exportRowJson` from `v_execution_export`,
##   whose columns are the store's `exportColumns`.
##
## GROUPING. Answers are per host and hardware identity: durations pooled
## across different hardware are not a weaker figure but a misleading one.
## `pool=hosts` (hosts sharing a hardware identity combined) and `pool=all`
## (one figure per key) are asked for by name, only for `top`, and the answer
## lists the host and hardware ids it combined. Every row on the hub has a
## hardware identity: ingest refuses an execution without one, as the store's
## merge does.
##
## NO REQUEST VALUE IS EVER SQL TEXT, AND NONE IS A QUERY PARAMETER. The
## statement a read runs is chosen by WHICH parameters are present, from text written below. The values themselves travel as rows of
## an external data table, `filter(name, value)`, in the request body: a
## typed `{name:Type}` parameter would be safe from injection but ClickHouse
## logs it, substituted, in `system.query_log`, where a shipped stats key or
## repository must not survive. Only the limit, a number this module
## parsed, is a parameter. Every read is sent read-only
## (`clickhouse.readOnlyParam`) and runs with a time limit and a row limit.
##
## LISTS COME BACK HEX-ENCODED, element by element: a host id or hardware id
## is a value a host shipped, and joining such values with a separator would
## let one that contains the separator invent another.
##
## OUTPUT IS DECODED, NOT PARSED AS TEXT. Every selected value is rendered by
## ClickHouse with a tag (`N` for NULL, `i` and a decimal integer, `x` and the
## bytes in hex), so a tab or newline in a value cannot split a TSV row, and
## a value's bytes come back exactly as stored.

import std/[options, strutils, tables, uri]

import runquota_core
import runquota_observation_store
import runquota_protocol/stats_json
import runquota_protocol/types
import ./clickhouse
import ./readers
import ./registry
import ./rowbinary

const
  topRoute* = "/v1/stats/top"
  exportRoute* = "/v1/stats/export"
  readRoutes* = [topRoute, exportRoute]
  maxReadLimit* = 600
  defaultTopLimit* = 20
  defaultExportLimit* = 250
  readTimeoutSeconds* = 30
  maxKeyBytes = 4096
  maxValueBytes = 2048

  refusedParameter* = "refused-parameter"
  refusedUnauthenticated* = "refused-unauthenticated"
  refusedHostToken* = "refused-host-token"

type
  Pool* = enum
    poolNone = ""
    poolHosts = "hosts"
    poolAll = "all"

  ReadRequest* = object
    route*: string
    keys*: seq[string]
      ## Zero or one.
    hosts*: seq[string]
      ## Fleet names.
    hardware*: seq[string]
      ## Zero or one.
    repositories*: seq[string]
      ## Zero or one.
    limit*: int
    pool*: Pool

  ReadOutcome* = object
    status*: int
      ## 200, or the refusal's HTTP status.
    reason*: string
      ## "ok", or the refusal's name (`refused-…`).
    detail*: string
      ## A refusal's explanation; names a parameter, never a value.
    body*: string
      ## The answer document when `status` is 200.
    failure*: string
      ## For a `503`, what failed, for the operator and the tests; never
      ## sent to the reader. ClickHouse's message can quote a statement but
      ## no request value, since none is in a statement.
    retryAfterSeconds*: int
      ## For a `503 refused-busy` (`read_workers`), the `Retry-After` the
      ## answer carries; 0 for none.

proc refuse(status: int; reason, detail: string): ReadOutcome =
  ReadOutcome(status: status, reason: reason, detail: detail)

proc parseReadQuery*(route, query: string; request: var ReadRequest;
                     error: var string): bool =
  ## Reads `query` (the request target after `?`, percent-encoded) for
  ## `route`. Refuses an unknown parameter, a repeated one other than
  ## `host`, and a value that does not parse as its type; `error` names the
  ## parameter, never its value.
  request = ReadRequest(route: route, limit:
    if route == topRoute: defaultTopLimit else: defaultExportLimit)
  error = ""
  var limitSeen, poolSeen = false
  for (name, value) in decodeQuery(query):
    case name
    of "key":
      if request.keys.len > 0:
        error = "key is given twice"; return false
      if value.len == 0 or value.len > maxKeyBytes:
        error = "key is empty or longer than " & $maxKeyBytes & " bytes"
        return false
      request.keys.add(value)
    of "host":
      if not isRegistryName(value):
        error = "host is not a fleet name"; return false
      if value notin request.hosts:
        request.hosts.add(value)
    of "hardware":
      if request.hardware.len > 0:
        error = "hardware is given twice"; return false
      if value.len == 0 or value.len > maxValueBytes:
        error = "hardware is empty or too long"; return false
      request.hardware.add(value)
    of "repository":
      if request.repositories.len > 0:
        error = "repository is given twice"; return false
      if value.len == 0 or value.len > maxValueBytes:
        error = "repository is empty or too long"; return false
      request.repositories.add(value)
    of "limit":
      if limitSeen:
        error = "limit is given twice"; return false
      limitSeen = true
      var n = 0
      try:
        n = parseInt(value)
      except ValueError:
        error = "limit is not a whole number"; return false
      if $n != value or n < 1 or n > maxReadLimit:
        error = "limit is not a whole number from 1 to " & $maxReadLimit
        return false
      request.limit = n
    of "pool":
      if route != topRoute:
        error = "pool is a parameter of " & topRoute & " only"; return false
      if poolSeen:
        error = "pool is given twice"; return false
      poolSeen = true
      case value
      of "hosts": request.pool = poolHosts
      of "all": request.pool = poolAll
      else:
        error = "pool is neither hosts nor all"; return false
    else:
      # The name is shown: it is not a value, and it is bounded by the
      # request head's size.
      error = "unknown parameter " & (if name.len <= 64: name
        else: name[0 ..< 64] & "…")
      return false
  true

proc bearerOf*(authorization: string): string =
  ## The token of a `Bearer` `Authorization` value; "" for any other.
  const scheme = "Bearer "
  if authorization.startsWith(scheme): authorization[scheme.len .. ^1].strip()
  else: ""

proc refuseBearerForm*(authorization: string): ReadOutcome =
  ## The refusal of an `authorization` that carries no token of either
  ## form; status 0 when it carries one. Reads nothing, so the hub can
  ## refuse such a request on its event loop (`read_workers`), and a request
  ## without a token costs the hub no query.
  let bearer = bearerOf(authorization)
  if bearer.len == 0:
    return refuse(401, refusedUnauthenticated, "no bearer token")
  if not isReaderTokenForm(bearer) and not isHostTokenForm(bearer):
    return refuse(401, refusedUnauthenticated, "unknown token")
  ReadOutcome(status: 0)

proc authorizeRead*(ch: ClickHouse; authorization: string): ReadOutcome =
  ## Whether `authorization` carries a reader token: status 200 when it
  ## does. A host's token is refused as one, since host tokens are
  ## never reader tokens; anything else is an unknown token.
  let malformed = refuseBearerForm(authorization)
  if malformed.status != 0:
    return malformed
  let bearer = bearerOf(authorization)
  if ch.loadReaders().authenticateReader(bearer).isSome:
    return ReadOutcome(status: 200, reason: "ok")
  if ch.loadRegistry().authenticate(bearer).isSome:
    return refuse(403, refusedHostToken,
      "a host's token cannot read; use a reader token")
  refuse(401, refusedUnauthenticated, "unknown token")

# ---------------------------------------------------------------------------
# Statements
# ---------------------------------------------------------------------------

proc filterRows(request: ReadRequest): string =
  ## The `filter(name String, value String)` external table's rows.
  var w: RowBinaryWriter
  proc put(w: var RowBinaryWriter; name: string; values: seq[string]) =
    for value in values:
      w.putString(name)
      w.putString(value)
  w.put("key", request.keys)
  w.put("host", request.hosts)
  w.put("hardware", request.hardware)
  w.put("repository", request.repositories)
  w.buf

proc predicates(request: ReadRequest; repositoryByTask: bool): string =
  ## The WHERE clause's conditions, chosen by which filters are present.
  ## Every value is read from `filter`, never written here.
  proc values(name: string): string =
    "(SELECT value FROM filter WHERE name = '" & name & "')"
  if request.keys.len > 0:
    result.add(" AND command_stats_id IN " & values("key"))
  if request.hosts.len > 0:
    result.add(" AND host_id IN (SELECT host_id FROM v_fleet_names " &
      "WHERE fleet_name IN " & values("host") & ")")
  if request.hardware.len > 0:
    result.add(" AND hardware_id IN " & values("hardware"))
  if request.repositories.len > 0:
    if repositoryByTask:
      result.add(" AND task_id IN (SELECT task_id FROM v_tasks " &
        "WHERE repository IN " & values("repository") & ")")
    else:
      result.add(" AND repository IN " & values("repository"))

proc textOut(expression: string): string =
  "if(isNull(" & expression & "), 'N', concat('x', hex(assumeNotNull(" &
    expression & "))))"

proc intOut(expression: string): string =
  "if(isNull(" & expression & "), 'N', concat('i', toString(" &
    "assumeNotNull(" & expression & "))))"

const readSettings = " SETTINGS max_execution_time = " &
  $readTimeoutSeconds & ", result_overflow_mode = 'throw'"
  ## The row limit is sent beside these as an HTTP-interface setting
  ## (`run`): ClickHouse takes no query parameter inside SETTINGS.

proc topStatement*(request: ReadRequest): string =
  ## `top` over `key_daily`, grouped per host and hardware unless pooled.
  let groupBy =
    case request.pool
    of poolNone: "command_stats_id, host_id, hardware_id"
    of poolHosts: "command_stats_id, hardware_id"
    of poolAll: "command_stats_id"
  let hostOut =
    case request.pool
    of poolNone: textOut("host_id")
    of poolHosts, poolAll: "'N'"
  let hardwareOut =
    if request.pool == poolAll: "'N'"
    else: textOut("nullIf(hardware_id, '')")
  "SELECT " & textOut("command_stats_id") & ", " & hostOut & ", " &
    hardwareOut & ", " & intOut("sum(sample_count)") & ", " &
    intOut("sum(duration_ms_sum)") & ", " & intOut("max(duration_ms_max)") &
    ", " & textOut("arrayStringConcat(arrayMap(x -> hex(x), " &
    "arraySort(groupUniqArray(host_id))), ',')") & ", " &
    textOut("arrayStringConcat(arrayMap(x -> hex(x), arraySort(" &
    "groupUniqArray(hardware_id))), ',')") &
    " FROM key_daily WHERE 1 = 1" & predicates(request, true) &
    " GROUP BY " & groupBy & " ORDER BY sum(duration_ms_sum) DESC, " &
    groupBy & " LIMIT {limit:UInt32}" & readSettings & " FORMAT TSV"

proc exportStatement*(request: ReadRequest): string =
  ## `export` over `v_execution_export`, newest first, as the local export
  ## orders it.
  var selected: seq[string] = @[]
  for column in exportColumns():
    selected.add(
      case column.kind
      of exportText: textOut(column.name)
      of exportInt: intOut(column.name))
  "SELECT " & selected.join(", ") & " FROM v_execution_export WHERE 1 = 1" &
    predicates(request, false) &
    " ORDER BY started_at_unix_millis DESC, execution_id" &
    " LIMIT {limit:UInt32}" & readSettings & " FORMAT TSV"

proc hardwareStatement(): string =
  ## The hardware identities a `top` answer names, read from the ids in
  ## `filter`.
  "SELECT " & textOut("hardware_id") & ", " & textOut("cpu_model") & ", " &
    intOut("logical_cores") & " FROM v_hardware WHERE hardware_id IN " &
    "(SELECT value FROM filter WHERE name = 'hardware')" & readSettings &
    " FORMAT TSV"

proc fleetNamesStatement(): string =
  "SELECT " & textOut("host_id") & ", " & textOut("fleet_name") &
    " FROM v_fleet_names WHERE host_id IN " &
    "(SELECT value FROM filter WHERE name = 'host_id')" & readSettings &
    " FORMAT TSV"

# ---------------------------------------------------------------------------
# Running them
# ---------------------------------------------------------------------------

type ReadError = object of CatchableError

proc cell(field: string): Option[string] =
  ## A tagged value back to its bytes; none for NULL.
  if field == "N":
    return none(string)
  if field.len == 0:
    raise newException(ReadError, "an empty value from ClickHouse")
  case field[0]
  of 'x':
    try: some(parseHexStr(field[1 .. ^1]))
    except ValueError: raise newException(ReadError, "unreadable text value")
  of 'i': some(field[1 .. ^1])
  else: raise newException(ReadError, "an untagged value from ClickHouse")

proc rowsOf(answer: string; width: int): seq[seq[Option[string]]] =
  for line in answer.splitLines():
    if line.len == 0:
      continue
    let fields = line.split('\t')
    if fields.len != width:
      raise newException(ReadError, "a row of " & $fields.len &
        " values where " & $width & " were selected")
    var row: seq[Option[string]] = @[]
    for f in fields:
      row.add(cell(f))
    result.add(row)

proc run(ch: ClickHouse; statement: string; filter: string;
         limit: int): string =
  ## One read. `max_result_rows` is a second bound behind each statement's
  ## own LIMIT: a statement that lost its LIMIT fails rather than answers
  ## without one.
  ch.selectWithExternal(statement, [readOnlyParam, ("param_limit", $limit),
    ("max_result_rows", $limit)], "filter",
    [("name", "String"), ("value", "String")], filter)

proc idList(value: Option[string]): seq[string] =
  ## A `top` row's hex-encoded id list (module header), decoded.
  for part in value.get("").split(','):
    if part.len > 0:
      try: result.add(parseHexStr(part))
      except ValueError: raise newException(ReadError, "unreadable id list")

proc u64Of(value: Option[string]): uint64 =
  if value.isNone: 0'u64
  else:
    try: uint64(parseBiggestInt(value.get))
    except ValueError: raise newException(ReadError, "unreadable figure")

proc filterOf(name: string; values: openArray[string]): string =
  var w: RowBinaryWriter
  for v in values:
    w.putString(name)
    w.putString(v)
  w.buf

proc fleetNames(ch: ClickHouse; hostIds: seq[string]):
    OrderedTable[string, string] =
  result = initOrderedTable[string, string]()
  if hostIds.len == 0:
    return
  let answer = ch.run(fleetNamesStatement(), filterOf("host_id", hostIds),
    max(hostIds.len, 1))
  for row in rowsOf(answer, 2):
    if row[0].isSome and row[1].isSome:
      result[row[0].get] = row[1].get
  for id in hostIds:
    if not result.hasKey(id):
      result[id] = ""

proc baseResponse(subject: StatsSubject; request: ReadRequest):
    StatsResponseMessage =
  StatsResponseMessage(subject: subject,
    statsKey: if request.keys.len > 0: request.keys[0] else: "",
    knowledge: statsKnowledgeWireUnknown,
    scopeApplied: statsScopeWireHost, spanApplied: profileSpanWireAll,
    captureEnabled: true, diagnostic: Diagnostic(code: diagOk))

proc readTop(ch: ClickHouse; request: ReadRequest): StatsDocument =
  let answer = ch.run(topStatement(request), filterRows(request),
    request.limit)
  let rows = rowsOf(answer, 8)
  var hardwareIds, hostIds: seq[string] = @[]
  for row in rows:
    for id in idList(row[6]):
      if id.len > 0 and id notin hostIds:
        hostIds.add(id)
    if row[2].isSome and row[2].get notin hardwareIds:
      hardwareIds.add(row[2].get)
  var hardware = initTable[string, (string, uint64)]()
  if hardwareIds.len > 0:
    for row in rowsOf(ch.run(hardwareStatement(),
        filterOf("hardware", hardwareIds), hardwareIds.len), 3):
      if row[0].isSome:
        hardware[row[0].get] = (row[1].get(""), u64Of(row[2]))
  var response = baseResponse(statsSubjectRanking, request)
  var pooledHosts, pooledHardware: seq[string] = @[]
  for row in rows:
    var profile = ProfileIdentityWire(hostId: row[1].get(""))
    if row[2].isSome:
      profile.profileIdPresent = true
      profile.profileId = row[2].get
      if hardware.hasKey(profile.profileId):
        profile.cpuModel = hardware[profile.profileId][0]
        profile.logicalCores = hardware[profile.profileId][1]
    response.rankings.add(KeyRankingWire(statsKey: row[0].get(""),
      profile: profile, sampleCount: u64Of(row[3]),
      totalDurationMillis: u64Of(row[4]), maxDurationMillis: u64Of(row[5])))
    if request.pool != poolNone:
      for id in idList(row[6]):
        if id.len > 0 and id notin pooledHosts:
          pooledHosts.add(id)
      for id in idList(row[7]):
        if id.len > 0 and id notin pooledHardware:
          pooledHardware.add(id)
  if response.rankings.len > 0:
    response.knowledge = statsKnowledgeWireKnown
  StatsDocument(response: response, hosts: ch.fleetNames(hostIds),
    pooled: request.pool != poolNone, pooledHostIds: pooledHosts,
    pooledHardwareIds: pooledHardware)

proc readExport(ch: ClickHouse; request: ReadRequest): StatsDocument =
  let columns = exportColumns()
  let answer = ch.run(exportStatement(request), filterRows(request),
    request.limit)
  var response = baseResponse(statsSubjectExport, request)
  var hostIds: seq[string] = @[]
  var hostColumn = -1
  for i, c in columns:
    if c.name == "host_id":
      hostColumn = i
  for row in rowsOf(answer, columns.len):
    var cells: seq[ExportCell] = @[]
    for i, column in columns:
      cells.add(ExportCell(kind: column.kind, isNull: row[i].isNone,
        text: row[i].get("")))
    if hostColumn >= 0 and row[hostColumn].isSome and
        row[hostColumn].get notin hostIds:
      hostIds.add(row[hostColumn].get)
    response.extensionRows.add(ExtensionRowWire(
      hostId: if hostColumn >= 0: row[hostColumn].get("") else: "",
      statsKey: response.statsKey, columns: @["row_json"],
      values: @[exportRowJson(columns, cells)]))
  if response.extensionRows.len > 0:
    response.knowledge = statsKnowledgeWireKnown
  StatsDocument(response: response, hosts: ch.fleetNames(hostIds))

proc handleRead*(ch: ClickHouse; route, query, authorization: string):
    ReadOutcome =
  ## One read request: authorized first, then its parameters, then run. A
  ## ClickHouse failure, while authorizing or reading, is `503` and says
  ## nothing of the request's values.
  try:
    let auth = ch.authorizeRead(authorization)
    if auth.status != 200:
      return auth
    var request: ReadRequest
    var error = ""
    if not parseReadQuery(route, query, request, error):
      return refuse(400, refusedParameter, error)
    let document =
      if route == topRoute: ch.readTop(request)
      else: ch.readExport(request)
    ReadOutcome(status: 200, reason: "ok",
      body: encodeStatsDocument(document))
  except ClickHouseError, ReadError, RegistryError:
    var outcome = refuse(503, "failed", "the fleet store could not answer")
    outcome.failure = getCurrentExceptionMsg()
    outcome
