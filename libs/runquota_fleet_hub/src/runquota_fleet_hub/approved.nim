## The extensions the operator approved: the only ones the fleet store has
## tables for (Fleet-Store § The hub's ingest, step 5). Approval
## is how an extension's rows become queryable columns, so an unapproved
## declaration cannot create a table on the hub.
##
## The approved declarations are a list in the hub's Nix module options,
## handed to `runquota-hubd` as a JSON file:
##
##   [{"extension_id": "test_execution", "schema_version": 2,
##     "ladder": "<the ladder's byte form, in hex>"}, …]
##
## The ladder is the declaration's data form (`runquota_ladder`), as a
## host's `extension_registry.ladder` holds it (`select hex(ladder) …`). The
## hub reads the list at start and composes the tables from it, never from
## what a host shipped: a host's declaration never reaches the hub's DDL, and
## approving one is a change to the hub's configuration.
##
## COMPOSED BY THE STORE'S OWN CODE. The ladder is declared into an empty
## observation store (`declareExtension`), which composes the SQLite table a
## host would have, and the fleet table is derived from it like every other
## (`ddl.describeTable`), with the execution's `started_at_unix_millis`
## added, copied by the hub at ingest (§ Schema).
##
## AN ARTIFACT'S ROWS GO TO THE TABLE only when its own declaration is the
## approved one: the same version, and a ladder with the same digest. Any
## other version, or a different ladder under the same id and version, is
## carried (`carried_extension_rows`), as an unknown extension is.

import std/[json, os, strutils, tempfiles]

import runquota_core/sqlite_inproc
import runquota_observation_store
import ./ddl

const
  startedAtColumn* = "started_at_unix_millis"
    ## The hub's own column on an extension table: its execution's start.

type
  ApprovalError* = object of CatchableError

  ApprovedExtension* = object
    extensionId*: string
    schemaVersion*: int64
    ladderDigest*: string
      ## `ladderDigest` of the approved ladder's byte form.
    table*: HubTable
      ## `ext_<extension_id>`, keyed (`host_id`, `execution_id`), with the
      ## hub's `started_at_unix_millis` last.

proc parseHexBytes(text: string): string =
  if text.len mod 2 != 0:
    raise newException(ApprovalError, "the ladder is not hex")
  try:
    result = parseHexStr(text)
  except ValueError:
    raise newException(ApprovalError, "the ladder is not hex")

proc composeApproved(extensionId: string; schemaVersion: int64;
                     ladder: string): HubTable =
  var steps: seq[LadderStep]
  if not decodeLadder(ladder, steps):
    raise newException(ApprovalError, extensionId &
      ": the ladder does not decode")
  let dir = createTempDir("rq-hub-approved-", "")
  defer:
    closePooledConnections()
    try: removeDir(dir)
    except OSError: discard
  let store = openObservationStore(dir / "store.sqlite")
  if not store.captureEnabled:
    raise newException(ApprovalError, "no observation store: " & store.report)
  let outcome = store.declareExtension(ExtensionDeclaration(
    extensionId: extensionId, owner: "fleet-hub",
    schemaVersion: schemaVersion, steps: steps))
  if outcome != eoCreated:
    raise newException(ApprovalError, extensionId & ": the declaration is " &
      $outcome)
  var detail = ""
  result = describeTable(store.path, extensionTableName(extensionId), detail)
  if result.name.len == 0:
    raise newException(ApprovalError, extensionId & ": " & detail)
  if result.key != @[keyHostColumn, keyExecutionColumn]:
    raise newException(ApprovalError, extensionId &
      ": not keyed (host_id, execution_id)")
  for c in result.columns:
    if c.name == startedAtColumn:
      raise newException(ApprovalError, extensionId & ": has a column " &
        startedAtColumn & ", which the hub adds")
  result.columns.add(HubColumn(name: startedAtColumn, chType: "Int64",
    hubOnly: true))

proc parseApproved*(text: string): seq[ApprovedExtension] =
  ## The approved list (the module header's JSON). Raises `ApprovalError`
  ## naming what is wrong; an id listed twice is wrong, since a table has
  ## one shape.
  var node: JsonNode
  try:
    node = parseJson(text)
  except CatchableError:
    raise newException(ApprovalError, "the approved list is not JSON")
  if node.kind != JArray:
    raise newException(ApprovalError, "the approved list is not an array")
  for entry in node:
    if entry.kind != JObject or entry{"extension_id"}.isNil or
        entry{"extension_id"}.kind != JString or
        entry{"schema_version"}.isNil or
        entry{"schema_version"}.kind != JInt or entry{"ladder"}.isNil or
        entry{"ladder"}.kind != JString:
      raise newException(ApprovalError, "an approved entry needs " &
        "extension_id, schema_version and ladder")
    let id = entry["extension_id"].getStr
    if not isExtensionIdentifier(id):
      raise newException(ApprovalError, "not an extension id: " & id)
    for seen in result:
      if seen.extensionId == id:
        raise newException(ApprovalError, id & " is approved twice")
    let version = entry["schema_version"].getBiggestInt
    let ladder = parseHexBytes(entry["ladder"].getStr)
    result.add(ApprovedExtension(extensionId: id, schemaVersion: version,
      ladderDigest: ladderDigest(ladder),
      table: composeApproved(id, version, ladder)))

proc approvedTables*(approved: openArray[ApprovedExtension]): seq[HubTable] =
  for a in approved:
    result.add(a.table)
