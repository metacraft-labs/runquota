## The fleet hub's reading of an artifact a host shipped, before anything
## from it is trusted (docs/database.md, "Shipping to the fleet store").
##
## An artifact is a SQLite file from a host that may be hostile. The hub
## never runs a migration on it and never trusts its schema. It checks, in
## this order, and refuses with the first reason that applies:
##
## 1. **Size** (`refused-too-large`): at most `maxArtifactBytes`
##    decompressed.
## 2. **A database at all** (`refused-malformed`): SQLite opens it and
##    `quick_check` says `ok`.
## 3. **A format the hub reads** (`refused-unknown-format`): its schema
##    version is one this hub knows, from `minimumArtifactVersion` to its
##    own.
## 4. **Exactly the schema of that version** (`refused-schema`): every row of
##    `sqlite_master` is one the host library writes into an artifact at
##    that version (tables, their automatic indexes, `export_manifest`),
##    byte for byte, or a plain `ext_*` table (no generated column) with its
##    automatic indexes.
##    No view, no trigger, no other table or index; and nothing the
##    version's artifact has may be missing.
## 5. **A fleet artifact** (`refused-manifest`): `export_manifest` names the
##    fleet artifact format.
##
## Every read goes through `runReadOnlyScript`: read-only, defensive, with
## the file's own schema untrusted and no database attachable. A bug in
## SQLite's parser is not stopped by that; the reader's process confinement
## is what stops it.

import std/[os, sets, strutils, tempfiles]

import runquota_core/sqlite_inproc
import runquota_observation_store
import ./clickhouse

const
  maxArtifactBytes* = 512'i64 * 1024 * 1024
    ## The decompressed limit of an artifact.
  minimumArtifactVersion* = 14'i64
    ## The first schema version that ships artifacts (the ship journal).

type
  ArtifactRefusal* = enum
    arAccepted = "accepted"
    arTooLarge = "refused-too-large"
    arMalformed = "refused-malformed"
    arUnknownFormat = "refused-unknown-format"
    arSchema = "refused-schema"
    arManifest = "refused-manifest"
    arPolicy = "refused-policy"
      ## Redacted under a policy its consent class does not allow (the
      ## hub's floors, `policyFloorRefusal`).

  ArtifactCheck* = object
    refusal*: ArtifactRefusal
    detail*: string
      ## Why, naming the object or value; never row content.
    version*: int64
    manifest*: seq[(string, string)]
    extensionTables*: seq[string]

proc policyFloorRefusal*(version: int64; consentClass,
                         policy: string): string =
  ## Why an artifact's policy breaks the floor of its consent class, or "".
  ## From store schema 17, where `ci` exists, a service artifact must be
  ## under `ci` and a person's under `default`; before it, a host shipped
  ## both under `default`, and `default` alone is accepted. Never `strict`
  ## (its ids are re-keyed per export, so it cannot join anything) and
  ## never `none`.
  let wanted =
    if version >= consentTablesVersion:
      case consentClass
      of "service": "ci"
      of "person": "default"
      else: ""
    else:
      if consentClass in ["service", "person"]: "default" else: ""
  if wanted.len == 0:
    return "an unknown consent class"
  if policy != wanted:
    return "a " & consentClass & " artifact at schema " & $version &
      " must be redacted under " & wanted & ", not " &
      (if policy.len == 0: "no policy" else: policy)
  ""

proc manifestValue*(check: ArtifactCheck; key: string): string =
  for (k, v) in check.manifest:
    if k == key:
      return v

proc outputLines(output: string): seq[string] =
  for line in output.splitLines():
    if line.len > 0:
      result.add(line)

const schemaQuery = "select type || '|' || name || '|' || tbl_name || " &
  "'|' || hex(coalesce(sql, '')) from sqlite_master order by type, name;"

proc expectedSchema(version: int64; detail: var string): HashSet[string] =
  ## The `sqlite_master` rows the host library writes into an artifact at
  ## `version`: its tables and indexes, and `export_manifest`, which the
  ## redaction adds.
  let dir = createTempDir("rq-hub-expected-", "")
  defer:
    try: removeDir(dir)
    except OSError: discard
  let path = dir / "expected.sqlite"
  if not createArtifactSchema(path, detail, version):
    return
  let redacted = redactArtifactInPlace(path, rpDefault, [])
  if redacted.outcome != xoExported:
    detail = "could not build the expected manifest: " & redacted.detail
    return
  let rows = runSqlite(path, schemaQuery)
  if not rows.ok:
    detail = rows.error.strip()
    return
  for line in outputLines(rows.output):
    result.incl(line)

proc isExtensionRow(fields: seq[string]): string =
  ## The extension table's name when this `sqlite_master` row is a plain
  ## `ext_*` table or one of its automatic indexes, else "".
  let (kind, name, table) = (fields[0], fields[1], fields[2])
  if not table.startsWith("ext_") or not clickhouse.isPlainIdentifier(table):
    return ""
  if kind == "table" and name == table:
    let sql = parseHexStr(fields[3])
    let head = "CREATE TABLE " & table
    if sql.len >= head.len and sql[0 ..< head.len].toUpperAscii ==
        head.toUpperAscii:
      return table
  elif kind == "index" and name.startsWith("sqlite_autoindex_" & table &
      "_") and fields[3].len == 0:
    return table
  ""

proc checkArtifact*(path: string): ArtifactCheck =
  ## The checks of the module header, in order. Never raises.
  var size = -1'i64
  try: size = getFileSize(path)
  except CatchableError: discard
  if size < 0:
    return ArtifactCheck(refusal: arMalformed, detail: "no artifact file")
  if size > maxArtifactBytes:
    return ArtifactCheck(refusal: arTooLarge,
      detail: $size & " bytes, over " & $maxArtifactBytes)
  let probe = runReadOnlyScript(path, "pragma quick_check; " &
    "pragma user_version;")
  let probed = outputLines(probe.output)
  if not probe.ok or probed.len != 2 or probed[0] != "ok":
    return ArtifactCheck(refusal: arMalformed,
      detail: "not a sound SQLite database")
  var version = 0'i64
  try: version = parseBiggestInt(probed[1])
  except ValueError: discard
  if version < minimumArtifactVersion or version > spineSchemaVersion:
    return ArtifactCheck(refusal: arUnknownFormat, version: version,
      detail: "schema version " & $version & "; this hub reads " &
        $minimumArtifactVersion & " to " & $spineSchemaVersion)
  result.version = version
  var detail = ""
  let expected = expectedSchema(version, detail)
  if expected.len == 0:
    result.refusal = arUnknownFormat
    result.detail = "the hub cannot build schema version " & $version &
      ": " & detail
    return
  let actual = runReadOnlyScript(path, schemaQuery)
  if not actual.ok:
    result.refusal = arMalformed
    result.detail = "its schema cannot be read"
    return
  var seen = initHashSet[string]()
  var extensions = initOrderedSet[string]()
  for line in outputLines(actual.output):
    let fields = line.split('|')
    if fields.len != 4:
      result.refusal = arSchema
      result.detail = "an unreadable schema row"
      return
    if line in expected:
      seen.incl(line)
      continue
    let extension = isExtensionRow(fields)
    if extension.len > 0:
      extensions.incl(extension)
      continue
    result.refusal = arSchema
    result.detail = "an unexpected " & fields[0] & " named " &
      (if clickhouse.isPlainIdentifier(fields[1]): fields[1]
        else: "(a name the hub does not print)")
    return
  for row in expected:
    if row notin seen:
      result.refusal = arSchema
      result.detail = "missing " & row.split('|')[0] & " " &
        row.split('|')[1]
      return
  for table in extensions:
    # A generated column's expression runs whenever the column is read, so
    # an extension table may only hold stored values.
    let generated = runReadOnlyScript(path, "select count(*) from " &
      "pragma_table_xinfo('" & table & "') where hidden != 0;")
    if not generated.ok or generated.output.strip() != "0":
      result.refusal = arSchema
      result.detail = "a generated column in " & table
      return
    result.extensionTables.add(table)
  let manifest = runReadOnlyScript(path, "select hex(key) || '|' || " &
    "hex(value) from " & exportManifestTable & " order by key;")
  if not manifest.ok:
    result.refusal = arManifest
    result.detail = "its manifest cannot be read"
    return
  for line in outputLines(manifest.output):
    let f = line.split('|')
    if f.len == 2:
      result.manifest.add((parseHexStr(f[0]), parseHexStr(f[1])))
  if result.manifestValue("artifact.format") != fleetArtifactFormat:
    result.refusal = arManifest
    result.detail = "not a fleet artifact (format " &
      (if result.manifestValue("artifact.format").len == 0: "missing"
        else: "unknown") & ")"
    return
  # THE POLICY FLOORS, before anything is admitted or inserted: the host
  # classifies its owners, and the floor stops it shipping a class less
  # redacted than the class allows.
  let floor = policyFloorRefusal(result.version,
    result.manifestValue("artifact.consent_class"),
    result.manifestValue("policy"))
  if floor.len > 0:
    result.refusal = arPolicy
    result.detail = floor
    return
  result.refusal = arAccepted
