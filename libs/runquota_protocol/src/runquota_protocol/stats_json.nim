## The JSON form of a stats answer: how the fleet hub's read API carries a
## `StatsResponseMessage` (Fleet-Store § The read API, "An answer is the
## local socket's answer").
##
## WHY THE SOCKET'S MESSAGE AND NOT A SHAPE OF ITS OWN. `runquota stats`
## builds every answer it prints from a `StatsResponseMessage`
## (`viewOfRanking`, `viewOfExport`, `viewOfSummary`). If the hub answers
## with the same message, field for field, `runquota stats --fleet` decodes
## it and hands it to the same builders, so a fleet figure named like a
## local one is computed by the same code (FS-6). A hub-specific shape would
## need a second builder, and the two would drift.
##
## WHAT TRAVELS. The fields a stats answer is built from: the subject, the
## key, what is known, the scope and span applied, whether capture is on,
## the rankings, the export rows and the diagnostic. Distributions,
## execution summaries and extension rows other than an export's are not
## read routes of the hub, so they are not encoded; a document carrying them
## is refused rather than half read. Beside the message the document carries
## `hosts`, a map from each `host_id` in the answer to its fleet name, and
## what a pooled answer combined, neither of which the local socket has.
##
## STRICT IN BOTH DIRECTIONS. The decoder refuses a missing field, a field
## of the wrong JSON kind, an unknown enum value and an integer outside its
## type, and says which: a reader that guessed would render a figure nobody
## measured. Unknown extra fields are refused too, so a hub that grew a field
## this client cannot show is noticed rather than ignored.
##
## Unsigned 64-bit values travel as JSON numbers when they fit in 53 bits
## and as decimal strings otherwise, because a JSON number past 2^53 loses
## precision in most readers; the decoder accepts both forms.

import std/[json, strutils, tables]

import runquota_core
import ./types

type
  StatsDocument* = object
    response*: StatsResponseMessage
    hosts*: OrderedTable[string, string]
      ## `host_id` to fleet name, for every host the answer names.
    pooled*: bool
      ## Whether the answer combined hosts or hardware identities, which a
      ## reader asked for by name (Fleet-Store FS-5). A pooled ranking's
      ## profile leaves out what was combined.
    pooledHostIds*, pooledHardwareIds*: seq[string]
      ## What a pooled answer combined, so it names what it pools.

const
  documentFields = ["subject", "statsKey", "knowledge", "scopeApplied",
    "spanApplied", "ownerUidPresent", "ownerUid", "captureEnabled",
    "rankings", "extensionRows", "diagnostic", "hosts", "pooled",
    "pooledHostIds", "pooledHardwareIds"]
  profileFields = ["hostId", "profileIdPresent", "profileId", "profileHash",
    "cpuModel", "logicalCores"]
  rankingFields = ["statsKey", "profile", "sampleCount",
    "totalDurationMillis", "maxDurationMillis"]
  rowFields = ["hostId", "executionId", "statsKey", "profile",
    "ownerUidPresent", "ownerUid", "columns", "values"]
  diagnosticFields = ["code", "message", "detail"]
  maxSafeJsonInteger = 9_007_199_254_740_991'u64

proc u64Json(value: uint64): JsonNode =
  if value <= maxSafeJsonInteger: %int64(value) else: %($value)

proc profileJson(p: ProfileIdentityWire): JsonNode =
  %*{"hostId": p.hostId, "profileIdPresent": p.profileIdPresent,
    "profileId": p.profileId, "profileHash": p.profileHash,
    "cpuModel": p.cpuModel, "logicalCores": u64Json(p.logicalCores)}

proc encodeStatsDocument*(document: StatsDocument): string =
  ## The document as compact JSON text.
  let r = document.response
  var rankings = newJArray()
  for entry in r.rankings:
    rankings.add(%*{"statsKey": entry.statsKey,
      "profile": profileJson(entry.profile),
      "sampleCount": u64Json(entry.sampleCount),
      "totalDurationMillis": u64Json(entry.totalDurationMillis),
      "maxDurationMillis": u64Json(entry.maxDurationMillis)})
  var rows = newJArray()
  for entry in r.extensionRows:
    rows.add(%*{"hostId": entry.hostId, "executionId": entry.executionId,
      "statsKey": entry.statsKey, "profile": profileJson(entry.profile),
      "ownerUidPresent": entry.ownerUidPresent,
      "ownerUid": u64Json(entry.ownerUid), "columns": entry.columns,
      "values": entry.values})
  var hosts = newJObject()
  for hostId, fleetName in document.hosts:
    hosts[hostId] = %fleetName
  $(%*{"subject": $r.subject, "statsKey": r.statsKey,
    "knowledge": $r.knowledge, "scopeApplied": $r.scopeApplied,
    "spanApplied": $r.spanApplied, "ownerUidPresent": r.ownerUidPresent,
    "ownerUid": u64Json(r.ownerUid), "captureEnabled": r.captureEnabled,
    "rankings": rankings, "extensionRows": rows,
    "diagnostic": {"code": $r.diagnostic.code,
      "message": r.diagnostic.message, "detail": r.diagnostic.detail},
    "hosts": hosts, "pooled": document.pooled,
    "pooledHostIds": document.pooledHostIds,
    "pooledHardwareIds": document.pooledHardwareIds})

type DocumentError = object of ValueError

proc fail(what: string) {.noreturn.} =
  raise newException(DocumentError, what)

proc exactFields(node: JsonNode; fields: openArray[string]; what: string) =
  if node.kind != JObject:
    fail(what & " is not an object")
  for name in fields:
    if not node.hasKey(name):
      fail(what & " has no field " & name)
  for name, _ in node.fields:
    if name notin fields:
      fail(what & " has an unknown field " & name)

proc str(node: JsonNode; name, what: string): string =
  let v = node[name]
  if v.kind != JString:
    fail(what & "." & name & " is not a string")
  v.getStr

proc boolean(node: JsonNode; name, what: string): bool =
  let v = node[name]
  if v.kind != JBool:
    fail(what & "." & name & " is not a boolean")
  v.getBool

proc u64(node: JsonNode; name, what: string): uint64 =
  let v = node[name]
  case v.kind
  of JInt:
    if v.getBiggestInt < 0:
      fail(what & "." & name & " is negative")
    uint64(v.getBiggestInt)
  of JString:
    try:
      parseBiggestUInt(v.getStr)
    except ValueError:
      fail(what & "." & name & " is not an unsigned integer")
  else:
    fail(what & "." & name & " is not an unsigned integer")

proc enumOf[T: enum](node: JsonNode; name, what: string): T =
  let text = str(node, name, what)
  for value in T:
    if $value == text:
      return value
  fail(what & "." & name & " is not a known value: " & text)

proc strings(node: JsonNode; name, what: string): seq[string] =
  let v = node[name]
  if v.kind != JArray:
    fail(what & "." & name & " is not an array")
  for item in v:
    if item.kind != JString:
      fail(what & "." & name & " holds a non-string")
    result.add(item.getStr)

proc profileOf(node: JsonNode; what: string): ProfileIdentityWire =
  exactFields(node, profileFields, what)
  ProfileIdentityWire(hostId: str(node, "hostId", what),
    profileIdPresent: boolean(node, "profileIdPresent", what),
    profileId: str(node, "profileId", what),
    profileHash: str(node, "profileHash", what),
    cpuModel: str(node, "cpuModel", what),
    logicalCores: u64(node, "logicalCores", what))

proc decodeStatsDocument*(text: string; document: var StatsDocument;
                          error: var string): bool =
  ## Reads `text` into `document`. On any departure from the form above it
  ## returns false and says what in `error`; `document` is then unspecified.
  error = ""
  try:
    let node = parseJson(text)
    exactFields(node, documentFields, "the answer")
    var r = StatsResponseMessage(
      subject: enumOf[StatsSubject](node, "subject", "the answer"),
      statsKey: str(node, "statsKey", "the answer"),
      knowledge: enumOf[StatsKnowledgeWire](node, "knowledge", "the answer"),
      scopeApplied: enumOf[StatsScopeWire](node, "scopeApplied",
        "the answer"),
      spanApplied: enumOf[ProfileSpanWire](node, "spanApplied",
        "the answer"),
      ownerUidPresent: boolean(node, "ownerUidPresent", "the answer"),
      ownerUid: u64(node, "ownerUid", "the answer"),
      captureEnabled: boolean(node, "captureEnabled", "the answer"))
    let rankings = node["rankings"]
    if rankings.kind != JArray:
      fail("the answer.rankings is not an array")
    for i, entry in rankings.elems:
      let what = "rankings[" & $i & "]"
      exactFields(entry, rankingFields, what)
      r.rankings.add(KeyRankingWire(statsKey: str(entry, "statsKey", what),
        profile: profileOf(entry["profile"], what & ".profile"),
        sampleCount: u64(entry, "sampleCount", what),
        totalDurationMillis: u64(entry, "totalDurationMillis", what),
        maxDurationMillis: u64(entry, "maxDurationMillis", what)))
    let rows = node["extensionRows"]
    if rows.kind != JArray:
      fail("the answer.extensionRows is not an array")
    for i, entry in rows.elems:
      let what = "extensionRows[" & $i & "]"
      exactFields(entry, rowFields, what)
      var row = ExtensionRowWire(hostId: str(entry, "hostId", what),
        executionId: str(entry, "executionId", what),
        statsKey: str(entry, "statsKey", what),
        profile: profileOf(entry["profile"], what & ".profile"),
        ownerUidPresent: boolean(entry, "ownerUidPresent", what),
        ownerUid: u64(entry, "ownerUid", what),
        columns: strings(entry, "columns", what),
        values: strings(entry, "values", what))
      if row.columns.len != row.values.len:
        fail(what & " has " & $row.columns.len & " columns and " &
          $row.values.len & " values")
      r.extensionRows.add(row)
    let diagnostic = node["diagnostic"]
    exactFields(diagnostic, diagnosticFields, "the answer.diagnostic")
    r.diagnostic = Diagnostic(
      code: enumOf[DiagnosticCode](diagnostic, "code",
        "the answer.diagnostic"),
      message: str(diagnostic, "message", "the answer.diagnostic"),
      detail: str(diagnostic, "detail", "the answer.diagnostic"))
    let hosts = node["hosts"]
    if hosts.kind != JObject:
      fail("the answer.hosts is not an object")
    var names = initOrderedTable[string, string]()
    for hostId, fleetName in hosts.fields:
      if fleetName.kind != JString:
        fail("the answer.hosts." & hostId & " is not a string")
      names[hostId] = fleetName.getStr
    document = StatsDocument(response: r, hosts: names,
      pooled: boolean(node, "pooled", "the answer"),
      pooledHostIds: strings(node, "pooledHostIds", "the answer"),
      pooledHardwareIds: strings(node, "pooledHardwareIds", "the answer"))
    true
  except DocumentError as e:
    error = e.msg
    false
  except JsonParsingError as e:
    error = "the answer is not JSON: " & e.msg
    false
