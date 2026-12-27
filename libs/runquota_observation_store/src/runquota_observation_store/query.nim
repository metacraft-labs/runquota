## The read path over the observation store.
##
## A store only its writer can read is a log, not a
## system of record; this module is the half that makes it the latter.
##
## ONE INTERFACE, TWO AGGREGATIONS. The admission consumer wants a resource
## distribution over a stats key; the human and agent surfaces want rows,
## rankings and summaries. They are the SAME ROWS at different
## aggregations, so they share one set of filters and one notion of what a
## response carries. A second reader path would be a second thing to keep
## correct.
##
## Three rules are structural here rather than advisory, because each of
## them is a REFUSAL and refusals do not survive being left to care:
##
## * **Nothing is ever blended across hardware profiles.** A distribution
##   is computed per (``host_id``, ``hardware_id``) -- a hardware identity
##   is a content address shared by identical machines, so the host is half
##   of the key -- and the profile identity travels with the figures. There is deliberately no code path that pools rows
##   from two profiles into one set of numbers: a caller that wants
##   cross-host data asks for ``spanAllProfiles`` and gets one distribution
##   PER PROFILE, which it may combine itself if it decides that is sound.
## * **Unknown is not zero.** ``statsUnknown`` is a distinct value from a
##   distribution whose figures happen to be zero, and both are reachable:
##   a key with three zero-duration executions is KNOWN to be zero. Callers
##   treat unknown as "use the declared or default estimate", which is what
##   they would have done before the store existed.
## * **Row queries are scoped to an owner uid unless widened explicitly.**
##   The uid is passed in by the daemon from PEER CREDENTIALS; this module
##   never derives one and never defaults to "everybody".
##
## And one asymmetry that is a design decision rather than an oversight:
## ``estimateFor`` is NOT uid-scoped. The cost of compiling a translation
## unit is a property of the work and the hardware, not of who ran it, and
## scoping it per user would discard most of the history on exactly the
## machines that have the most — a CI server where a dozen accounts build
## the same tree. It takes no uid at all, so it cannot be given one by
## accident.

import std/[algorithm, options, strutils, tables]

from runquota_codec import jsonEscape
from runquota_core/utf8_text import repairedUtf8

import ./extensions, ./sqlite_cli, ./store, ./types

type
  StatsScope* = enum
    ## Whose rows a query is about. The default is the narrow one.
    statsScopeOwner = "owner-uid"
    statsScopeHost = "host"

  ProfileSpan* = enum
    ## How many hardware profiles a query is allowed to reach. The default
    ## is the narrow one, and widening never merges.
    spanSingleProfile = "single-profile"
    spanAllProfiles = "all-profiles"

  StatsKnowledge* = enum
    ## Cold start, made a value rather than a convention. ``statsUnknown``
    ## MUST be distinguishable from a distribution that is known to be
    ## zero, because the caller's response to the two is different: use
    ## your own default, versus use this.
    statsUnknown = "unknown"
    statsKnown = "known"

  ProfileIdentity* = object
    ## The host and hardware a set of figures describes. EVERY response
    ## carries one, including an unknown one: client artifacts travel —
    ## Reprobuild's peer cache moves build records between machines — so a
    ## record written on a 32-core builder can be read on a laptop, and the
    ## reader needs what it takes to notice.
    hostId*: string
    hardwareId*: Option[string]
      ## The hardware identity (schema 12). ``none`` only for rows whose
      ## hardware could not be established. Such rows never reach a
      ## distribution; see ``estimateFor``.
    cpuModel*: string
    logicalCores*: int64

  ResourceDistribution* = object
    profile*: ProfileIdentity
    knowledge*: StatsKnowledge
    sampleCount*: int64
    durationMillisMin*: int64
    durationMillisP50*: int64
    durationMillisP90*: int64
    durationMillisMax*: int64
    peakRssBytesMax*: int64
    needRuns*: int64
      ## The runs behind ``needBytesMax``: those whose need was read to their
      ## end. 0: unknown, never "needs nothing".
    needBytesMax*: int64
      ## Shown, never sized or admitted by.

  StatsAnswer* = object
    ## What the admission consumer receives. ``distributions`` is empty
    ## when nothing is known, and holds ONE ENTRY PER PROFILE otherwise —
    ## never one entry summarising several.
    statsKey*: string
    span*: ProfileSpan
    knowledge*: StatsKnowledge
    distributions*: seq[ResourceDistribution]

  ExecutionSummary* = object
    ## One row, for the human and agent surfaces.
    executionId*: string
    statsKey*: string
    profile*: ProfileIdentity
    ownerUid*: Option[int64]
    startedAtUnixMillis*: int64
    durationMillis*: int64
    peakRssBytes*: int64
    exitStatus*: int64
    termination*: Termination

  KeyRanking* = object
    ## One ranked stats key, WITHIN one profile. Ranking across profiles
    ## in a single ordering would be the blending rule broken by another
    ## route: a key that is slow on a laptop and fast on a builder would
    ## rank on a number that describes neither machine.
    statsKey*: string
    profile*: ProfileIdentity
    sampleCount*: int64
    totalDurationMillis*: int64
    maxDurationMillis*: int64

  ExtensionQueryRow* = object
    ## One product-owned extension row, with the spine context of the
    ## execution it is attached to.
    ##
    ## THE VALUES ARE OPAQUE. RunQuota carries them as the text
    ## SQLite renders them and does not parse them; it does not know which
    ## of these columns is a duration and which is a name. ``columns`` is
    ## echoed back so a reader can pair them up without RunQuota having an
    ## opinion about the pairing. SQL NULL comes back as ``nullMarker``, so
    ## it stays distinguishable from the empty string.
    hostId*: string
    executionId*: string
    statsKey*: string
    profile*: ProfileIdentity
    ownerUid*: Option[int64]
    columns*: seq[string]
    values*: seq[string]

  ExportCellKind* = enum
    ## Enough type to render a cell as JSON and no more. The store knows
    ## which columns are integers because it wrote the schema; a consumer
    ## that had to guess would emit `"duration_millis": "412"` and every
    ## `jq` comparison against it would be a string comparison.
    exportText
    exportInt

  ExportCell* = object
    kind*: ExportCellKind
    isNull*: bool
      ## SQL NULL, kept distinct from the empty string and from zero. Four
      ## columns of `executions` are NULL on every row ever written, so a
      ## renderer that collapsed NULL to 0 would invent measurements.
    text*: string

  ExportColumn* = object
    name*: string
    kind*: ExportCellKind
    expression*: string

  RowQuery* = object
    ## A human-surface query. ``ownerUid`` is supplied by the daemon from
    ## peer credentials and is REQUIRED when ``scope`` is
    ## ``statsScopeOwner``: a scope-to-me query with nobody to scope to is
    ## refused (empty), never widened.
    statsKey*: string
      ## Empty means "every key".
    scope*: StatsScope
    ownerUid*: Option[int64]
    span*: ProfileSpan
    hostId*: string
    hardwareId*: Option[string]
      ## The host and hardware a ``spanSingleProfile`` query is about:
      ## both, because identical machines share a ``hardware_id``.
    limit*: int
      ## Zero or less means unbounded.

proc profileKey*(hostId: string; hardwareId: Option[string]): string =
  ## The key a profile's rows are grouped under: host and hardware.
  hostId & "\0" & hardwareId.get("")

proc percentile(sorted: openArray[int64]; percent: int): int64 =
  ## Nearest-rank percentile over an ascending sequence. Exact and
  ## interpolation-free, so a two-sample distribution reports one of its
  ## two samples rather than a number nobody measured.
  if sorted.len == 0:
    return 0
  var rank = (percent * sorted.len + 99) div 100
  if rank < 1:
    rank = 1
  if rank > sorted.len:
    rank = sorted.len
  sorted[rank - 1]

proc hardwareTable(store: ObservationStore): Table[string, HardwareProfile] =
  ## Every hardware identity in the store, by ``hardware_id``. Read once
  ## per query so that a response's hardware identity comes from the same
  ## snapshot as its figures.
  result = initTable[string, HardwareProfile]()
  for row in store.readHardwareIdentities():
    result[row.hardwareId] = row.hardware

proc identityFor(hardware: Table[string, HardwareProfile]; hostId: string;
                 hardwareId: Option[string]): ProfileIdentity =
  result = ProfileIdentity(hostId: hostId, hardwareId: hardwareId,
    cpuModel: "", logicalCores: 0)
  if hardwareId.isSome and hardware.hasKey(hardwareId.get):
    result.cpuModel = hardware[hardwareId.get].cpuModel
    result.logicalCores = hardware[hardwareId.get].logicalCores

# THE PREDICATES BIND THEIR VALUES. A stats key, an owner and a profile id
# arrive in a client's query; each becomes a ``?`` in the statement and a
# value in ``params``, never SQL text.

proc statsKeyPredicate(statsKey: string; params: var seq[SqlValue];
                       prefix = ""): string =
  if statsKey.len == 0: "" else:
    params.add(sqlText(statsKey))
    " and " & prefix & "command_stats_id = ?"

proc ownerPredicate(scope: StatsScope; ownerUid: Option[int64];
                    params: var seq[SqlValue]; prefix = ""): string =
  ## ``owner_uid = N`` also excludes NULL rows, which is correct: a row
  ## whose owner the transport could not report belongs to nobody in
  ## particular, and handing it to whoever happens to be asking would be
  ## the over-sharing the per-user boundary exists to prevent.
  case scope
  of statsScopeHost: ""
  of statsScopeOwner:
    if ownerUid.isNone: " and 0 = 1"
    else:
      params.add(sqlInt(ownerUid.get))
      " and " & prefix & "owner_uid = ?"

proc profilePredicate(span: ProfileSpan; hostId: string;
                      hardwareId: Option[string];
                      params: var seq[SqlValue]; prefix = ""): string =
  ## One profile is one HOST and one HARDWARE: a ``hardware_id`` alone
  ## would select every identical machine's rows.
  case span
  of spanAllProfiles: result = ""
  of spanSingleProfile:
    params.add(sqlText(hostId))
    result = " and " & prefix & "host_id = ?"
    if hardwareId.isNone:
      result.add(" and " & prefix & "hardware_id is null")
    else:
      params.add(sqlText(hardwareId.get))
      result.add(" and " & prefix & "hardware_id = ?")

proc limitClause(limit: int): string =
  if limit > 0: " limit " & $limit else: ""

proc estimateFor*(store: ObservationStore; statsKey: string;
                  span = spanSingleProfile; hostId = "";
                  hardwareId = none(string)): StatsAnswer =
  ## The admission consumer's read: what has this kind of work cost before,
  ## as a resource distribution over ``statsKey``.
  ##
  ## HOST-WIDE ON PURPOSE, and it takes no uid parameter so that it cannot
  ## be narrowed by a caller who thinks it should be. See the module
  ## header.
  ##
  ## Rows whose ``hardware_id`` is NULL are EXCLUDED, never pooled: a
  ## duration measured on hardware nobody recorded is not a weaker
  ## statistic, it is a misleading one, and the specification refuses the
  ## same pooling at merge time for the same reason.
  result = StatsAnswer(statsKey: statsKey, span: span,
    knowledge: statsUnknown, distributions: @[])
  if store.isNil or not store.captureEnabled:
    return
  let hardware = store.hardwareTable()
  var params: seq[SqlValue] = @[]
  let sql = "select " & [
      selectText("host_id"), selectText("hardware_id"),
      selectInt("duration_millis"), selectInt("peak_rss_bytes"),
      # The need of a run read to its end; a lower bound counts for nothing.
    "case when need_covers_run = 1 then cast(need_bytes as text) " &
      "else '' end"
  ].join(" || '|' || ") &
    " from executions where hardware_id is not null" &
    statsKeyPredicate(statsKey, params) &
    profilePredicate(span, hostId, hardwareId, params) &
    " order by host_id, hardware_id, started_at_unix_millis;"

  var durations = initTable[string, seq[int64]]()
  var peaks = initTable[string, int64]()
  var needs = initTable[string, tuple[runs, bytes: int64]]()
  var owners = initTable[string, (string, string)]()
  var order: seq[string] = @[]
  for row in store.runQuery(sql, params):
    let host = decodeText(row[0])
    let hw = decodeText(row[1])
    let id = profileKey(host, some(hw))
    if not durations.hasKey(id):
      durations[id] = @[]
      peaks[id] = 0
      owners[id] = (host, hw)
      order.add(id)
    durations[id].add(parseBiggestInt(row[2]))
    let peak = parseBiggestInt(row[3])
    if peak > peaks[id]:
      peaks[id] = peak
    if row[4].len > 0:
      let known = needs.getOrDefault(id)
      needs[id] = (known.runs + 1, max(known.bytes, parseBiggestInt(row[4])))

  # ONE DISTRIBUTION PER PROFILE. There is no branch below that merges two
  # `order` entries, and that is the whole of the "does not silently blend"
  # rule: a caller asking across profiles receives several answers, each
  # qualified, rather than one answer qualified by nothing.
  order.sort()
  for id in order:
    var samples = durations[id]
    samples.sort()
    result.distributions.add(ResourceDistribution(
      profile: identityFor(hardware, owners[id][0], some(owners[id][1])),
      knowledge: statsKnown,
      sampleCount: int64(samples.len),
      durationMillisMin: samples[0],
      durationMillisP50: percentile(samples, 50),
      durationMillisP90: percentile(samples, 90),
      durationMillisMax: samples[^1],
      peakRssBytesMax: peaks[id],
      needRuns: needs.getOrDefault(id).runs,
      needBytesMax: needs.getOrDefault(id).bytes))

  if result.distributions.len > 0:
    result.knowledge = statsKnown
    return

  # COLD START. The answer still carries the hardware identity it was asked
  # about, and it is `statsUnknown` rather than a distribution of zeros:
  # "no history" and "known to cost nothing" are different facts and the
  # caller does different things with them.
  result.knowledge = statsUnknown
  if span == spanSingleProfile:
    result.distributions.add(ResourceDistribution(
      profile: identityFor(hardware, hostId, hardwareId),
      knowledge: statsUnknown,
      sampleCount: 0,
      durationMillisMin: 0,
      durationMillisP50: 0,
      durationMillisP90: 0,
      durationMillisMax: 0,
      peakRssBytesMax: 0))

proc estimateForAt*(path: string; statsKey: string;
                    span = spanSingleProfile; hostId = "";
                    hardwareId = none(string)): StatsAnswer =
  ## Path-addressed ``estimateFor``, for the aggregate publisher's
  ## background thread: it must not touch the ``ObservationStore`` ref the
  ## daemon thread owns, exactly as ``appendBatchAt`` must not.
  ##
  ## THE SAME CALL, NOT A SECOND ONE. The whole point of publishing what
  ## ``estimateFor`` answers is that a table miss costs a round trip and
  ## changes no number, so this delegates rather than reimplementing: a
  ## divergent second aggregation here would turn the published table into
  ## the second source of truth the specification forbids.
  ##
  ## An empty path is a store that is off, and answers ``statsUnknown``
  ## like any other closed store.
  if path.len == 0:
    return StatsAnswer(statsKey: statsKey, span: span,
      knowledge: statsUnknown, distributions: @[])
  let handle = ObservationStore(path: path, status: ssOpen)
  handle.estimateFor(statsKey, span, hostId, hardwareId)

proc queryExecutions*(store: ObservationStore;
                      query: RowQuery): seq[ExecutionSummary] =
  ## The human surfaces' row read. Scoped to ``query.ownerUid`` unless the
  ## caller widened to ``statsScopeHost``.
  if store.isNil or not store.captureEnabled:
    return @[]
  let hardware = store.hardwareTable()
  var params: seq[SqlValue] = @[]
  let sql = "select " & [
      selectText("execution_id"), selectText("command_stats_id"),
      selectText("hardware_id"), selectInt("owner_uid"),
      selectInt("started_at_unix_millis"), selectInt("duration_millis"),
      selectInt("peak_rss_bytes"), selectInt("exit_status"),
      selectText("termination"), selectText("host_id")
    ].join(" || '|' || ") &
    " from executions where 1 = 1" &
    statsKeyPredicate(query.statsKey, params) &
    ownerPredicate(query.scope, query.ownerUid, params) &
    profilePredicate(query.span, query.hostId, query.hardwareId, params) &
    " order by started_at_unix_millis desc, execution_id" &
    limitClause(query.limit) & ";"
  for row in store.runQuery(sql, params):
    let hardwareId =
      if row[2].isNullField: none(string) else: some(decodeText(row[2]))
    result.add(ExecutionSummary(
      executionId: decodeText(row[0]),
      statsKey: decodeText(row[1]),
      profile: identityFor(hardware, decodeText(row[9]), hardwareId),
      ownerUid:
        if row[3].isNullField: none(int64) else: some(parseBiggestInt(row[3])),
      startedAtUnixMillis: parseBiggestInt(row[4]),
      durationMillis: parseBiggestInt(row[5]),
      peakRssBytes: parseBiggestInt(row[6]),
      exitStatus: parseBiggestInt(row[7]),
      termination: parseEnum[Termination](decodeText(row[8]))))

proc queryExtensionRows*(store: ObservationStore; query: RowQuery;
                         extensionId: string;
                         columns: openArray[string]): seq[ExtensionQueryRow] =
  ## Product-owned extension rows, for the executions ``query`` selects.
  ##
  ## THE SCOPE RULES ARE NOT RESTATED HERE, THEY ARE REUSED. This runs
  ## ``queryExecutions`` first and then asks for the extension rows of what
  ## came back, so an execution the caller may not see cannot become
  ## visible because a product attached a fact to it — and the uid and
  ## profile rules cannot drift out of step with the ones above, because
  ## there is only one copy of them.
  ##
  ## RUNQUOTA DOES NOT INTERPRET THE PAYLOAD. The only column names
  ## it writes into the statement against the extension table are the SPINE
  ## KEY it is joined by; every other name arrived from the caller and is
  ## checked only for being a storable identifier. Values come back as
  ## text, unparsed.
  if store.isNil or not store.captureEnabled:
    return @[]
  if not isStorableIdentifier(extensionId):
    return @[]
  var selected: seq[string] = @[]
  var names: seq[string] = @[]
  for name in columns:
    if not isStorableIdentifier(name):
      return @[]
    selected.add(selectText(name))
    names.add(name)
  if selected.len == 0:
    return @[]

  var visible = initTable[string, ExecutionSummary]()
  var wanted: seq[string] = @[]
  var params: seq[SqlValue] = @[]
  for row in store.queryExecutions(query):
    visible[row.executionId] = row
    wanted.add("?")
    params.add(sqlText(row.executionId))
  if wanted.len == 0:
    return @[]

  let sql = "select " & (@[selectText(keyHostColumn),
      selectText(keyExecutionColumn)] & selected).join(" || '|' || ") &
    " from " & extensionTableName(extensionId) &
    " where " & keyExecutionColumn & " in (" & wanted.join(", ") & ")" &
    " order by " & keyHostColumn & ", " & keyExecutionColumn & ";"
  for row in store.runQuery(sql, params):
    let executionId = decodeText(row[1])
    if not visible.hasKey(executionId):
      continue
    let spine = visible[executionId]
    var values: seq[string] = @[]
    for index in 0 ..< names.len:
      let field = row[2 + index]
      values.add(if field.isNullField: nullMarker else: decodeText(field))
    result.add(ExtensionQueryRow(
      hostId: decodeText(row[0]),
      executionId: executionId,
      statsKey: spine.statsKey,
      profile: spine.profile,
      ownerUid: spine.ownerUid,
      columns: names,
      values: values))

proc queryRunExtensionRows*(store: ObservationStore; query: RowQuery;
                            extensionId: string;
                            columns: openArray[string]):
    seq[ExtensionQueryRow] =
  ## The rows of a RUN-KEYED extension (``createRunTable``) the caller may
  ## see, with ``run_id`` and ``row_index`` as the first two columns of
  ## each, then the caller's.
  ##
  ## THE SCOPE IS THE RUN'S OWNER, under the same rule as an execution's
  ## (``ownerPredicate``): ``runs.owner_uid`` is the registering session's
  ## peer credentials, so a run another user registered is never visible
  ## to a scope-to-me query. A run has no hardware and no stats key, so
  ## those are empty on every row, and the span does not narrow it beyond
  ## its host. RunQuota writes only the run's key into the statement;
  ## every other column name arrived from the caller.
  if store.isNil or not store.captureEnabled:
    return @[]
  if not isStorableIdentifier(extensionId):
    return @[]
  let entry = store.extensionRegistryEntry(extensionId)
  if entry.isNone or not entry.get.isRunKeyed:
    return @[]
  var selected: seq[string] = @[]
  var names = @[keyRunColumn, keyRowIndexColumn]
  for name in columns:
    if not isStorableIdentifier(name):
      return @[]
    selected.add(selectText("x." & name))
    names.add(name)
  var params: seq[SqlValue] = @[]
  let owner = ownerPredicate(query.scope, query.ownerUid, params, "r.")
  var hostClause = ""
  if query.span == spanSingleProfile:
    params.add(sqlText(query.hostId))
    hostClause = " and x." & keyHostColumn & " = ?"
  let sql = "select " & (@[selectText("x." & keyHostColumn),
      selectText("x." & keyRunColumn), selectText("x." & keyRowIndexColumn),
      selectText("r.owner_uid")] & selected).join(" || '|' || ") &
    " from " & extensionTableName(extensionId) & " x join runs r on " &
    "r.host_id = x." & keyHostColumn & " and r.run_id = x." & keyRunColumn &
    " where 1 = 1" & owner & hostClause &
    " order by r.started_at_unix_millis, x." & keyHostColumn & ", x." &
    keyRunColumn & ", x." & keyRowIndexColumn & limitClause(query.limit) & ";"
  for row in store.runQuery(sql, params):
    var values: seq[string] = @[decodeText(row[1]), decodeText(row[2])]
    for index in 0 ..< selected.len:
      let field = row[4 + index]
      values.add(if field.isNullField: nullMarker else: decodeText(field))
    let ownerField = row[3]
    result.add(ExtensionQueryRow(
      hostId: decodeText(row[0]),
      executionId: "",
      statsKey: "",
      ownerUid:
      if ownerField.isNullField: none(int64)
        else: some(parseBiggestInt(decodeText(ownerField))),
      columns: names,
      values: values))

proc textColumn(name, expression: string): ExportColumn =
  ExportColumn(name: name, kind: exportText, expression: expression)

proc intColumn(name, expression: string): ExportColumn =
  ExportColumn(name: name, kind: exportInt, expression: expression)

proc exportColumns*(): seq[ExportColumn] =
  ## EVERY COLUMN THE SPINE HOLDS, plus the `runs`, `users` and
  ## `hardware_identities` context that makes one row readable on its own.
  ##
  ## WHY A ROW CARRIES ITS OWN CONTEXT. `command_stats_id` is opaque to
  ## RunQuota by design, so a row that carried only that would need a join
  ## the caller cannot perform — `runquotad` is the only sanctioned reader,
  ## so there is no second query to make. The tool, the workspace, the git
  ## commit and the hardware therefore travel WITH each execution rather
  ## than being left in a table the caller cannot reach.
  ##
  ## WHY THE UNWRITTEN COLUMNS ARE HERE ANYWAY. `io_read_bytes` and
  ## `io_write_bytes` are NULL on every row ever written, because nothing in
  ## the lease-finish path measures them, and `cpu_user_millis` and
  ## `cpu_sys_millis` are NULL on a row whose finish carried no totals (an
  ## older client). Omitting them would make their absence a mystery a
  ## reader has to go and discover; emitting them as `null` makes it a
  ## fact they can see.
  ##
  ## THE LIST IS EXPLICIT AND NEVER `select *`. Column ORDER and column
  ## NAMES are what a caller's `jq` is written against, and `select *`
  ## would let a migration silently rename or reorder somebody's field.
  ##
  ## `carried_extension_rows` IS NOT REACHABLE FROM HERE, and that is now
  ## explicit rather than incidental. Its `queryable` column is pinned to
  ## zero by a CHECK constraint precisely so those rows are never
  ## answered; until this export existed, nothing selected the table and
  ## the rule held by accident. Nothing below joins it.
  result = @[
    # --- the execution itself --------------------------------------------
    textColumn("execution_id", "e.execution_id"),
    textColumn("host_id", "e.host_id"),
    textColumn("hardware_id", "e.hardware_id"),
    textColumn("run_id", "e.run_id"),
    textColumn("command_stats_id", "e.command_stats_id"),
    intColumn("lease_id", "e.lease_id"),
    intColumn("started_at_unix_millis", "e.started_at_unix_millis"),
    intColumn("finished_at_unix_millis", "e.finished_at_unix_millis"),
    intColumn("duration_millis", "e.duration_millis"),
    intColumn("exit_status", "e.exit_status"),
    textColumn("termination", "e.termination"),
    intColumn("attempt", "e.attempt"),
    textColumn("retry_of", "e.retry_of"),
    intColumn("peak_rss_bytes", "e.peak_rss_bytes"),
    intColumn("cpu_user_millis", "e.cpu_user_millis"),
    intColumn("cpu_sys_millis", "e.cpu_sys_millis"),
    intColumn("max_processes", "e.max_processes"),
    intColumn("major_page_faults", "e.major_page_faults"),
    intColumn("io_read_bytes", "e.io_read_bytes"),
    intColumn("io_write_bytes", "e.io_write_bytes"),
    textColumn("capture_completeness", "e.capture_completeness"),
    textColumn("capture_reason", "e.capture_reason"),
    intColumn("dropped_observations", "e.dropped_observations"),
    # Recorded for reading only: nothing is sized or admitted by them.
    intColumn("need_bytes", "e.need_bytes"),
    intColumn("need_covers_run", "e.need_covers_run"),
    intColumn("leaf_peak_bytes", "e.leaf_peak_bytes"),
    intColumn("leaf_swap_peak_bytes", "e.leaf_swap_peak_bytes"),
    intColumn("stated_memory_bytes", "e.stated_memory_bytes"),
    intColumn("owner_uid", "e.owner_uid"),
    textColumn("task_id", "e.task_id"),
    # --- who that owner is -----------------------------------------------
    # From `users`, where each owner's name is recorded once. `owner_uid` is
    # the uid on POSIX but a hash on Windows, and neither is something a
    # reader can map to a person by eye. NULL for a row whose owner is
    # unknown, and for an owner whose account has never resolved. It is the
    # name as last refreshed, not as it was when the row ran: a renamed
    # account shows its new name on its old rows, which is the point of
    # keeping it in one place.
    textColumn("owner_name", "u.name"),
    # --- what invocation it belonged to ----------------------------------
    textColumn("run_tool", "r.tool"),
    textColumn("run_tool_version", "r.tool_version"),
    textColumn("run_invocation_kind", "r.invocation_kind"),
    intColumn("run_started_at_unix_millis", "r.started_at_unix_millis"),
    intColumn("run_finished_at_unix_millis", "r.finished_at_unix_millis"),
    intColumn("run_exit_status", "r.exit_status"),
    textColumn("run_workspace_id", "r.workspace_id"),
    textColumn("run_profile", "r.profile"),
    textColumn("run_git_commit", "r.git_commit"),
    textColumn("run_git_branch", "r.git_branch"),
    # THE RUN'S VERDICT, NOT ITS REGISTRATION ROW'S. The `runs` row was
    # written when the run began; what the daemon lost afterwards is in the
    # run's end record (`run_ends`), and the two together are the verdict.
    textColumn("run_capture_completeness", runVerdictCompleteness("r", "x")),
    intColumn("run_dropped_observations", runVerdictDropped("r", "x")),
    # --- what hardware it ran on -----------------------------------------
    textColumn("cpu_model", "p.cpu_model"),
    intColumn("physical_cores", "p.physical_cores"),
    intColumn("logical_cores", "p.logical_cores"),
    intColumn("ram_bytes", "p.ram_bytes"),
    intColumn("swap_bytes", "p.swap_bytes"),
    textColumn("disk_class", "p.disk_class"),
    textColumn("fs_type", "p.fs_type"),
    textColumn("arch", "p.arch"),
    textColumn("os", "p.os"),
    textColumn("os_version", "p.os_version"),
    textColumn("kernel_version", "p.kernel_version"),
    textColumn("virtualization", "p.virtualization"),
    textColumn("cpu_share_group", "p.cpu_share_group")]

proc exportRowJson*(columns: seq[ExportColumn];
                    cells: seq[ExportCell]): string =
  ## One execution as one JSON object: the row `runquota stats export`
  ## prints. THE ONE RENDERER of an export row. The daemon renders its rows
  ## with it, and so does the fleet hub's read API, so a fleet export row is
  ## byte for byte what a local one would be for the same facts.
  ##
  ## NULL IS `null`, NEVER 0 AND NEVER "". Four of these columns are NULL
  ## on every row this daemon has ever written, and a renderer that turned
  ## an unmeasured column into a zero would be reporting a measurement
  ## nobody took.
  var parts: seq[string] = @[]
  for index, column in columns:
    if index >= cells.len:
      break
    let cell = cells[index]
    parts.add(jsonEscape(column.name) & ":" &
      (if cell.isNull: "null"
        elif cell.kind == exportInt: cell.text
        # Stored text an older daemon took unchecked (a session name, a
        # command id) may hold bytes that are not UTF-8: shown as U+FFFD.
        else: jsonEscape(repairedUtf8(cell.text))))
  "{" & parts.join(",") & "}"

proc queryExport*(store: ObservationStore;
                  query: RowQuery): seq[seq[ExportCell]] =
  ## Every recorded fact about the executions ``query`` selects, as cells.
  ##
  ## THE SCOPE RULES ARE THE SAME ONES, REUSED RATHER THAN RESTATED. A
  ## second copy of the uid predicate is a second thing that can drift out
  ## of step with the first, and this one is the whole per-user boundary:
  ## `ownerPredicate` refuses rather than widens when the caller's uid is
  ## unknown, and this query is built from it exactly as the typed reads
  ## above are.
  ##
  ## LEFT JOINS, because a row whose profile or run could not be resolved
  ## is still a real execution. An inner join would silently drop exactly
  ## the rows whose context is missing — which are the rows a reader most
  ## needs to be told about.
  if store.isNil or not store.captureEnabled:
    return @[]
  let columns = exportColumns()
  var selected: seq[string] = @[]
  for column in columns:
    selected.add(
      case column.kind
      of exportText: selectText(column.expression)
      of exportInt: selectInt(column.expression))
  var params: seq[SqlValue] = @[]
  let sql = "select " & selected.join(" || '|' || ") &
    " from executions e" &
    " left join runs r on r.host_id = e.host_id and r.run_id = e.run_id" &
    runVerdictJoin("r", "x") &
    " left join hardware_identities p on p.hardware_id = e.hardware_id" &
    " left join users u on u.owner_uid = e.owner_uid" &
    " where 1 = 1" &
    statsKeyPredicate(query.statsKey, params, "e.") &
    ownerPredicate(query.scope, query.ownerUid, params, "e.") &
    profilePredicate(query.span, query.hostId, query.hardwareId, params,
      "e.") &
    " order by e.started_at_unix_millis desc, e.execution_id" &
    limitClause(query.limit) & ";"
  for row in store.runQuery(sql, params):
    if row.len != columns.len:
      continue
    var cells: seq[ExportCell] = @[]
    for index, column in columns:
      let field = row[index]
      if field.isNullField:
        cells.add(ExportCell(kind: column.kind, isNull: true, text: ""))
      else:
        cells.add(ExportCell(kind: column.kind, isNull: false,
          text: if column.kind == exportText: decodeText(field) else: field))
    result.add(cells)

proc queryRanking*(store: ObservationStore;
                   query: RowQuery): seq[KeyRanking] =
  ## The human surfaces' ranking read: the costliest stats keys, ranked
  ## WITHIN a profile and never across one.
  if store.isNil or not store.captureEnabled:
    return @[]
  let hardware = store.hardwareTable()
  var params: seq[SqlValue] = @[]
  let sql = "select " & [
      selectText("command_stats_id"), selectText("hardware_id"),
      selectInt("count(*)"), selectInt("sum(duration_millis)"),
      selectInt("max(duration_millis)"), selectText("host_id")
    ].join(" || '|' || ") &
    " from executions where 1 = 1" &
    statsKeyPredicate(query.statsKey, params) &
    ownerPredicate(query.scope, query.ownerUid, params) &
    profilePredicate(query.span, query.hostId, query.hardwareId, params) &
    " group by command_stats_id, host_id, hardware_id" &
    " order by sum(duration_millis) desc, command_stats_id" &
    limitClause(query.limit) & ";"
  for row in store.runQuery(sql, params):
    let hardwareId =
      if row[1].isNullField: none(string) else: some(decodeText(row[1]))
    result.add(KeyRanking(
      statsKey: decodeText(row[0]),
      profile: identityFor(hardware, decodeText(row[5]), hardwareId),
      sampleCount: parseBiggestInt(row[2]),
      totalDurationMillis: parseBiggestInt(row[3]),
      maxDurationMillis: parseBiggestInt(row[4])))
