## The hub's own copy of an artifact `checkArtifact` accepted: the
## artifact's rows in a file the hub created, at the hub's schema version
## (Fleet-Store § The hub's ingest, steps 2 and 4).
##
## WHY A COPY. The hub never runs a migration on what a host shipped; it
## reads each format version it lists with code of its own. The copy is that
## code: a fresh file with the hub's artifact schema (`createArtifactSchema`),
## and for every table the format version has, `insert … select` of the
## columns both versions share. A column a later version added takes its
## declared default, as it does for an older client. Everything after this,
## the merge included, reads only the copy, so no file a host wrote is ever
## opened for writing or migrated.
##
## Reading the artifact this way runs no code from it and cannot write it:
## `checkArtifact` already allowed exactly the version's tables (no view, no
## trigger) and plain extension tables without generated columns, and the
## copy attaches the file read-only on a defensive connection that trusts no
## schema (`runScriptReadingUntrusted`).
##
## EXTENSION ROWS are carried, exactly as the observation-store library's
## merge carries a source extension the receiver does not know: one
## `carried_extension_rows` row each, with the payload rendering of
## `carriedPayloadExpression` and the schema version the host's own registry
## claims (0 when it has none). A table without the `host_id` and
## `execution_id` columns joins nothing and is left out, as the merge leaves
## it.
##
## An APPROVED extension (G16, `approved`) whose shipped declaration is the
## approved one, the same version and a ladder with the same digest, is not
## carried: its rows, the approved table's columns only, go to a second file
## (`approvedPath`), from which the ingest inserts them into the extension's
## fleet table. Any other declaration under an approved id is carried.
##
## THE BINDING (FS-9). Every `host_id` in every table of the copy must be the
## one the host's token is bound to, otherwise the artifact is refused
## `refused-foreign-host`, naming the table. `users` has no `host_id`: the hub
## keys an owner by the host that shipped it.

import std/[os, strutils]

import runquota_core/sqlite_inproc
import runquota_observation_store
import ./approved
import ./artifact
import ./ddl

const
  foreignHostRefusal* = "refused-foreign-host"
  copyFailedRefusal* = "refused-malformed"

type
  Normalized* = object
    refusal*: string
      ## "" when the copy was made and is bound to the host; else the
      ## refusal's reason.
    detail*: string
      ## Names a table or a count; never row content.
    path*: string
    carriedExtensions*: seq[string]
      ## The extension ids whose rows became carried rows.
    approvedPath*: string
      ## The approved extensions' rows, one table each.
    approvedExtensions*: seq[ApprovedExtension]
      ## The approved extensions whose rows are in `approvedPath`.

proc linesOf(output: string): seq[string] =
  for line in output.splitLines():
    if line.len > 0:
      result.add(line)

proc tableNames(path: string): seq[string] =
  linesOf(runSqlite(path, "select name from sqlite_master where type = " &
    "'table' and name not like 'sqlite_%' order by name;").output)

proc columnNames(path, table: string): seq[string] =
  ## A trusted file's table's columns, in order.
  var detail = ""
  for c in describeTable(path, table, detail).columns:
    result.add(c.name)

proc extensionVersion(artifactPath, extensionId: string): int64 =
  ## What the host's registry claims, as the merge reads it; 0 when absent.
  let outcome = runReadOnlyScript(artifactPath, "select coalesce((select " &
    "schema_version from extension_registry where extension_id = " &
    encodeText(extensionId) & "), 0);")
  try: parseBiggestInt(outcome.output.strip())
  except ValueError: 0

proc shippedLadderDigest(artifactPath, extensionId: string): string =
  ## The digest of the ladder the host's registry records; "" when none.
  let outcome = runReadOnlyScript(artifactPath, "select coalesce(hex((select " &
    "ladder from extension_registry where extension_id = " &
    encodeText(extensionId) & ")), '');")
  let text = outcome.output.strip()
  if not outcome.ok or text.len == 0 or text.len mod 2 != 0:
    return ""
  try: ladderDigest(parseHexStr(text))
  except ValueError: ""

proc normalizeArtifact*(artifactPath: string; check: ArtifactCheck;
                        boundHostId, scratchDir: string;
                        approved: openArray[ApprovedExtension] = []):
    Normalized =
  ## The module header's copy, in `scratchDir`, and the binding check.
  result.path = scratchDir / "normalized.sqlite"
  result.approvedPath = scratchDir / "approved.sqlite"
  var detail = ""
  if check.refusal != arAccepted:
    return Normalized(refusal: $check.refusal, detail: check.detail)
  if not createArtifactSchema(result.path, detail):
    return Normalized(refusal: copyFailedRefusal,
      detail: "cannot create the hub's copy: " & detail)
  let formatPath = scratchDir / "format.sqlite"
  if not createArtifactSchema(formatPath, detail, check.version):
    return Normalized(refusal: copyFailedRefusal,
      detail: "cannot build format " & $check.version & ": " & detail)
  let formatTables = tableNames(formatPath)
  # The artifact is attached READ-ONLY as `src` by
  # `runScriptReadingUntrusted`, on a defensive connection that trusts no
  # schema; `ap` is the hub's own file.
  var sql = "pragma foreign_keys = off;\n" &
    "attach database " & encodeText(result.approvedPath) & " as ap;\nbegin;\n"
  # The manifest the reader already read: the copy carries the same pairs.
  sql.add("create table " & exportManifestTable &
    " (key text primary key, value text not null);\n")
  for (key, value) in check.manifest:
    sql.add("insert into " & exportManifestTable & " (key, value) values (" &
      encodeText(key) & ", " & encodeText(value) & ");\n")
  for table in tableNames(result.path):
    if table notin formatTables:
      continue
    let wanted = columnNames(formatPath, table)
    var shared: seq[string] = @[]
    for column in columnNames(result.path, table):
      if column in wanted:
        shared.add(quoteIdentifier(column))
    if shared.len == 0:
      continue
    sql.add("insert into main." & quoteIdentifier(table) & " (" &
      shared.join(", ") & ") select " & shared.join(", ") & " from src." &
      quoteIdentifier(table) & ";\n")
  for table in check.extensionTables:
    let extensionId = table[extensionTablePrefix.len .. ^1]
    if not isStorableIdentifier(extensionId):
      continue
    let columns = linesOf(runReadOnlyScript(artifactPath, "select name from " &
      "pragma_table_info(" & encodeText(table) & ") order by cid;").output)
    if keyHostColumn notin columns or keyExecutionColumn notin columns:
      continue
    var match = -1
    for i, a in approved:
      if a.extensionId == extensionId and
          a.schemaVersion == extensionVersion(artifactPath, extensionId) and
          a.ladderDigest == shippedLadderDigest(artifactPath, extensionId):
        match = i
    if match >= 0:
      var wanted: seq[string] = @[]
      for c in approved[match].table.columns:
        if not c.hubOnly:
          wanted.add(quoteIdentifier(c.name))
      sql.add("create table ap." & quoteIdentifier(table) & " as select " &
        wanted.join(", ") & " from src." & quoteIdentifier(table) & ";\n")
      result.approvedExtensions.add(approved[match])
      continue
    sql.add("insert or ignore into main." & carriedExtensionTable &
      " (extension_id, schema_version, " & keyHostColumn & ", " &
      keyExecutionColumn & ", payload, queryable) select " &
      encodeText(extensionId) & ", " &
      $extensionVersion(artifactPath, extensionId) & ", " & keyHostColumn &
      ", " & keyExecutionColumn & ", " & carriedPayloadExpression(columns) &
      ", 0 from src." & quoteIdentifier(table) & ";\n")
    result.carriedExtensions.add(extensionId)
  sql.add("commit;\ndetach database src;\ndetach database ap;\n" &
    "pragma foreign_keys = on;\n")
  let copied = runScriptReadingUntrusted(result.path, artifactPath, "src",
    sql)
  closePooledConnections(result.path)
  if not copied.ok:
    return Normalized(refusal: copyFailedRefusal,
      detail: "the artifact's rows cannot be copied")
  # Both files: the approved extensions' rows are bound like every other.
  closePooledConnections(result.approvedPath)
  for path in [result.path, result.approvedPath]:
    for table in tableNames(path):
      if "host_id" notin columnNames(path, table):
        continue
      let foreign = runSqlite(path, "select count(*) from " &
        quoteIdentifier(table) & " where host_id is not " &
        encodeText(boundHostId) & ";")
      let count = foreign.output.strip()
      if not foreign.ok or count != "0":
        return Normalized(refusal: foreignHostRefusal, path: result.path,
          detail: (if foreign.ok: count else: "unreadable") & " row(s) of " &
            table & " under a host id this token is not bound to")
