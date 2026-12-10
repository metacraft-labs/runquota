## One extension id and version name one schema, at declaration and at
## merge; and the registry keeps the ladder it was declared with.
##
## The registry records each extension's ladder up to its version, in the
## ladder's one byte form, with that form's SHA-256 (schema version 13).
## Before it did, a second ladder under a registered id and version was
## answered `up-to-date` without being compared, and a merge pooled two
## stores' rows of one id whatever their ladders said.
##
## WHAT IS GUARDED, each with the mutation that breaks it:
##
## 1. A second ladder for a registered version is refused
##    `refused-ladder-conflict` and the table keeps its first shape; the
##    identical ladder is `up-to-date` (the control). Mutation: drop the
##    `ladderConflicts` check in `declareExtension`.
## 2. The comparison covers the versions both sides cover: an older
##    declaration whose first step differs is refused, a newer one that
##    extends the registered ladder migrates and records the longer ladder,
##    and one that rewrites a registered step is refused. A recorded ladder
##    that does not decode agrees with nothing.
## 3. A registration an older store made migrates with no ladder recorded.
##    A table an older SQL-text ladder created records its ladder on its
##    first data-form declaration (mutation: skip the recording), only when
##    the steps compose exactly its columns, at its version or as the base
##    of a migration (mutation: drop either `tableColumnsMatch` check), and
##    only steps that keep every rule, even for an id from before the rule
##    on ids (mutation: drop the `stepsRefusal` check on a registered id).
## 4. A registry write lands only on the row as read, so a declarer in
##    another process cannot have its ladder overwritten uncompared.
##    Mutation: let the gate insert a constant instead of `changes()`.
## 5. A merge of two stores whose recorded ladders differ is refused before
##    anything is written, naming both with digests recomputed from the
##    bytes, whatever digest the source stores, and when a source ladder
##    does not decode; stores whose ladders agree on the versions both cover
##    merge. Mutations: drop `ladderConflictDetail`, or compare the stored
##    digests instead of the ladders.
##
## NO MOCKS: real SQLite files written by the store's own code.

import std/[options, os, strutils, times, unittest]

import runquota_observation_store

proc scratchDir(name: string): string =
  result = getTempDir() / ("rq-ladder-" & name & "-" &
    $getCurrentProcessId() & "-" & $epochTime())
  removeDir(result)
  createDir(result)

proc removeScratch(dir: string) =
  ## Every statement on a store, and every `runSqlite`, takes a connection
  ## from the in-process pool and returns it open (`sqlite_inproc`), so the
  ## stores' files are still open when a case ends. POSIX unlinks an open
  ## file; Windows refuses ("being used by another process"). The pool is
  ## closed first, as the daemon does on its own shutdown.
  closePooledConnections()
  removeDir(dir)

const
  extId = "ladder_probe"
  extOwner = "runquota-ladder-test"

proc firstLadder(): seq[LadderStep] =
  @[@[createTable([
      ladderColumn("suite", lctText, required = true, releasable = true),
      ladderColumn("message", lctText)])],
    @[addColumn(ladderColumn("attempt", lctInteger, releasable = true))]]

proc otherLadder(): seq[LadderStep] =
  ## The same id's version 1, spelled by another product.
  @[@[createTable([ladderColumn("verdict", lctText, required = true)])]]

proc declaration(version: int64; steps: seq[LadderStep]):
    ExtensionDeclaration =
  ExtensionDeclaration(extensionId: extId, owner: extOwner,
    schemaVersion: version, steps: steps)

proc columnsOf(path, table: string): seq[string] =
  let outcome = runSqlite(path, "select name from pragma_table_info(" &
    "'" & table & "') order by cid;")
  doAssert outcome.ok, outcome.error
  for line in outcome.output.splitLines():
    if line.len > 0: result.add(line)

proc registryRow(store: ObservationStore): ExtensionRegistryRow =
  let entry = store.extensionRegistryEntry(extId)
  doAssert entry.isSome, "the probe is not registered"
  entry.get

proc legacyRegistration(path, id: string; steps: seq[LadderStep]) =
  ## What an extension registered while ladders were SQL text looks like at
  ## this schema: its table, and a registry row with no ladder.
  let ddl = composeSteps(id, steps, 0, 1).join("\n")
  let outcome = runSqlite(path, "pragma foreign_keys = on;\n" & ddl & "\n" &
    "insert into extension_registry (extension_id, schema_version, " &
    "owner, table_name, registered_at_unix_millis) values ('" & id &
    "', 1, '" & extOwner & "', 'ext_" & id & "', 1);")
  doAssert outcome.ok, outcome.error

suite "a second ladder for a registered version":
  test "is refused, and the identical ladder is up to date":
    let dir = scratchDir("same-version")
    let path = dir / "observations.sqlite3"
    let store = openObservationStore(path)
    check store.status == ssOpen
    check store.declareExtension(declaration(1, firstLadder()[0 .. 0])) ==
      eoCreated
    let shape = columnsOf(path, "ext_" & extId)
    let recorded = store.registryRow()
    check recorded.ladder == encodeLadder(firstLadder()[0 .. 0])
    check recorded.ladderDigest ==
      "sha256:" & sha256Hex(encodeLadder(firstLadder()[0 .. 0]))

    check store.declareExtension(declaration(1, otherLadder())) ==
      eoRefusedLadderConflict
    check columnsOf(path, "ext_" & extId) == shape
    check store.registryRow().ladderDigest == recorded.ladderDigest

    # The control: the same ladder again changes nothing and is accepted.
    check store.declareExtension(declaration(1, firstLadder()[0 .. 0])) ==
      eoUpToDate
    removeScratch(dir)

  test "is compared on the versions both sides cover":
    let dir = scratchDir("covered")
    let path = dir / "observations.sqlite3"
    let store = openObservationStore(path)
    check store.declareExtension(declaration(1, firstLadder()[0 .. 0])) ==
      eoCreated

    # Newer and rewriting the registered step: refused, nothing runs.
    var rewritten = otherLadder()
    rewritten.add(firstLadder()[1])
    check store.declareExtension(declaration(2, rewritten)) ==
      eoRefusedLadderConflict
    check store.registryRow().schemaVersion == 1
    check "attempt" notin columnsOf(path, "ext_" & extId)

    # Newer and extending it: migrated, and the longer ladder recorded.
    check store.declareExtension(declaration(2, firstLadder())) == eoMigrated
    check store.registryRow().schemaVersion == 2
    check store.registryRow().ladder == encodeLadder(firstLadder())
    check "attempt" in columnsOf(path, "ext_" & extId)

    # Older: the identical first step is accepted, another one refused.
    check store.declareExtension(declaration(1, firstLadder()[0 .. 0])) ==
      eoAcceptedOlder
    check store.declareExtension(declaration(1, otherLadder())) ==
      eoRefusedLadderConflict
    removeScratch(dir)

  test "a table an older ladder created records its ladder once declared as data":
    let dir = scratchDir("legacy")
    let path = dir / "observations.sqlite3"
    block:
      let store = openObservationStore(path)
      check store.status == ssOpen
    legacyRegistration(path, extId, firstLadder())
    let store = openObservationStore(path)
    check store.registryRow().ladder.len == 0
    check releasableColumns(store.registryRow()).len == 0

    check store.declareExtension(declaration(1, firstLadder()[0 .. 0])) ==
      eoUpToDate
    let reopened = openObservationStore(path)
    let row = reopened.registryRow()
    check row.ladder == encodeLadder(firstLadder()[0 .. 0])
    check row.ladderDigest == "sha256:" & sha256Hex(row.ladder)
    check releasableColumns(row) == @["suite"]
    # Recorded, so now it is compared.
    check reopened.declareExtension(declaration(1, otherLadder())) ==
      eoRefusedLadderConflict
    removeScratch(dir)

  test "an older store's registration migrates with no ladder recorded":
    # Built to version 11 by the store's own migrations, so the store's own
    # open takes it through 12 (with its prelude) and 13.
    let dir = scratchDir("migrated")
    let path = dir / "observations.sqlite3"
    var script = "pragma foreign_keys = on;\n"
    for version in 0 ..< 11:
      script.add("begin immediate;\n" & migrations[version] &
        "\npragma user_version = " & $(version + 1) & ";\ncommit;\n")
    script.add(composeSteps(extId, firstLadder(), 0, 1).join("\n") & "\n" &
      "insert into extension_registry (extension_id, schema_version, " &
      "owner, table_name, registered_at_unix_millis) values ('" & extId &
      "', 1, '" & extOwner & "', 'ext_" & extId & "', 1);\n")
    let built = runSqlite(path, script)
    check built.ok
    checkpoint built.error
    let store = openObservationStore(path)
    check store.status == ssOpen
    check store.schemaVersion == spineSchemaVersion
    let row = store.registryRow()
    check row.schemaVersion == 1
    check row.ladder.len == 0 and row.ladderDigest.len == 0
    removeScratch(dir)


  test "a legacy registration's ladder keeps the rules of its steps":
    # An id from before the rule on ids keeps its id, but a ladder recorded
    # for it is held to every rule of the steps: here a step that adds a
    # key column and a keyword, with no table created.
    let dir = scratchDir("legacy-id")
    let path = dir / "observations.sqlite3"
    discard openObservationStore(path)
    let legacyId = "legacy__probe"
    legacyRegistration(path, legacyId, firstLadder())
    let store = openObservationStore(path)
    let hostile = @[@[addColumn(ladderColumn("host_id", lctText,
      releasable = true)), addColumn(ladderColumn("select", lctText,
      releasable = true))]]
    check store.declareExtension(ExtensionDeclaration(extensionId: legacyId,
      owner: extOwner, schemaVersion: 1, steps: hostile)) == eoRefusedFormat
    check store.extensionRegistryEntry(legacyId).get.ladder.len == 0
    # The control: its true ladder is recorded, and it migrates, keeping
    # its id.
    check store.declareExtension(ExtensionDeclaration(extensionId: legacyId,
      owner: extOwner, schemaVersion: 2, steps: firstLadder())) == eoMigrated
    check store.extensionRegistryEntry(legacyId).get.ladder ==
      encodeLadder(firstLadder())
    removeScratch(dir)

  test "a legacy table records only a ladder that composes its columns":
    let dir = scratchDir("legacy-shape")
    let path = dir / "observations.sqlite3"
    discard openObservationStore(path)
    legacyRegistration(path, extId, firstLadder())
    let store = openObservationStore(path)
    # A valid ladder, but of another table: refused at its version and as
    # the base of a migration, and nothing is recorded.
    check store.declareExtension(declaration(1, otherLadder())) ==
      eoRefusedLadderConflict
    var otherThenAttempt = otherLadder()
    otherThenAttempt.add(firstLadder()[1])
    check store.declareExtension(declaration(2, otherThenAttempt)) ==
      eoRefusedLadderConflict
    check store.registryRow().ladder.len == 0
    check store.registryRow().schemaVersion == 1
    check "attempt" notin columnsOf(path, "ext_" & extId)
    # The control: the ladder that built it migrates it and is recorded.
    check store.declareExtension(declaration(2, firstLadder())) == eoMigrated
    check store.registryRow().ladder == encodeLadder(firstLadder())
    removeScratch(dir)

  test "a recorded ladder that does not decode is never read as agreeing":
    let dir = scratchDir("undecodable")
    let path = dir / "observations.sqlite3"
    let store = openObservationStore(path)
    check store.declareExtension(declaration(1, firstLadder()[0 .. 0])) ==
      eoCreated
    check runSqlite(path, "update extension_registry set ladder = x'00' " &
      "where extension_id = '" & extId & "';").ok
    check store.declareExtension(declaration(1, firstLadder()[0 .. 0])) ==
      eoRefusedLadderConflict
    removeScratch(dir)

  test "a registry write lands only on the row as it was read":
    # The registry is read outside the declaration's transaction, so its
    # writes name the row as read. A row another process moved in between
    # aborts the write rather than overwrite a ladder never compared.
    let dir = scratchDir("moved")
    let path = dir / "observations.sqlite3"
    let store = openObservationStore(path)
    check store.declareExtension(declaration(1, firstLadder()[0 .. 0])) ==
      eoCreated
    let asRead = "update extension_registry set schema_version = 2 " &
      "where extension_id = '" & extId & "' and schema_version = 1;\n"
    let moved = asRead.replace("schema_version = 1", "schema_version = 7")
    let refused = runSqlite(path, "begin immediate;\n" &
      registryUnmovedGate(moved) & "commit;\n")
    check not refused.ok
    check registryMovedConstraint in refused.error
    check store.registryRow().schemaVersion == 1
    # The control: the row as read is written.
    check runSqlite(path, "begin immediate;\n" & registryUnmovedGate(asRead) &
      "commit;\n").ok
    check store.registryRow().schemaVersion == 2
    removeScratch(dir)

  test "the registry refuses a digest without its ladder":
    let dir = scratchDir("pair")
    let path = dir / "observations.sqlite3"
    block:
      let store = openObservationStore(path)
      check store.status == ssOpen
    let insert = runSqlite(path, "insert into extension_registry " &
      "(extension_id, schema_version, owner, table_name, " &
      "registered_at_unix_millis, ladder_digest) values ('" & extId &
      "', 1, 'o', 'ext_" & extId & "', 1, 'sha256:" & repeat('0', 64) &
      "');")
    check not insert.ok
    check "constraint" in insert.error.toLowerAscii
    removeScratch(dir)

suite "a merge of two stores whose ladders differ":
  test "is refused before anything is written, naming both":
    let dir = scratchDir("merge")
    let here = dir / "here.sqlite3"
    let there = dir / "there.sqlite3"
    let destination = openObservationStore(here)
    check destination.declareExtension(
      declaration(1, firstLadder()[0 .. 0])) == eoCreated
    let source = openObservationStore(there)
    check source.declareExtension(declaration(1, otherLadder())) == eoCreated
    let report = destination.mergeObservationStore(there)
    check report.outcome == moRefusedLadderConflict
    checkpoint report.detail
    check extId in report.detail
    check "here" in report.detail and "in the source" in report.detail
    check report.knownExtensions.len == 0
    removeScratch(dir)

  test "stores whose ladders agree on the versions both cover merge":
    let dir = scratchDir("merge-agree")
    let here = dir / "here.sqlite3"
    let there = dir / "there.sqlite3"
    let destination = openObservationStore(here)
    check destination.declareExtension(declaration(2, firstLadder())) ==
      eoCreated
    let source = openObservationStore(there)
    check source.declareExtension(
      declaration(1, firstLadder()[0 .. 0])) == eoCreated
    let report = destination.mergeObservationStore(there)
    checkpoint report.detail
    check report.outcome == moMerged
    removeScratch(dir)

  test "a source's stored digest is not believed":
    # The source's digest is copied from the destination's beside another
    # ladder; the ladders are what is compared.
    let dir = scratchDir("merge-forged")
    let here = dir / "here.sqlite3"
    let there = dir / "there.sqlite3"
    let destination = openObservationStore(here)
    check destination.declareExtension(
      declaration(1, firstLadder()[0 .. 0])) == eoCreated
    let source = openObservationStore(there)
    check source.declareExtension(declaration(1, otherLadder())) == eoCreated
    let digest = "sha256:" & sha256Hex(encodeLadder(firstLadder()[0 .. 0]))
    check runSqlite(there, "update extension_registry set ladder_digest = '" &
      digest & "';").ok
    let report = destination.mergeObservationStore(there)
    checkpoint report.detail
    check report.outcome == moRefusedLadderConflict
    # The digest named for the source is the one of its bytes.
    check "sha256:" & sha256Hex(encodeLadder(otherLadder())) in report.detail
    removeScratch(dir)

  test "an undecodable source ladder refuses the merge":
    let dir = scratchDir("merge-undecodable")
    let here = dir / "here.sqlite3"
    let there = dir / "there.sqlite3"
    let destination = openObservationStore(here)
    check destination.declareExtension(
      declaration(1, firstLadder()[0 .. 0])) == eoCreated
    let source = openObservationStore(there)
    check source.declareExtension(
      declaration(1, firstLadder()[0 .. 0])) == eoCreated
    check runSqlite(there, "update extension_registry set ladder = x'00';").ok
    let report = destination.mergeObservationStore(there)
    checkpoint report.detail
    check report.outcome == moRefusedLadderConflict
    removeScratch(dir)
