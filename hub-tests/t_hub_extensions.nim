## Extension rows on the hub (Fleet-Store § The hub's ingest, step 5; G16):
## an extension the operator approved gets its own table, composed from the
## approved declaration; every other extension's rows are carried.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * The approved list: its table is composed from the approved ladder, the
##   execution's start added; a malformed list is refused by name.
## * An artifact shipped under the approved declaration: its rows land in
##   the extension's table, each with its execution's start, and nothing is
##   carried; the resend inserts nothing. THE POSITIVE CONTROL. Mutations:
##   the start not copied; the anti-join removed.
## * A different ladder, or another version, under the approved id: carried,
##   not tabled; so is a registry row claiming another version over the
##   approved ladder. Mutations: the digest or the version not compared.
## * A carried row resent with another payload under its key keeps the
##   first. Mutation: carried rows compared by the whole row.
## * An approved row its table cannot hold (`'abc'` in an integer column):
##   `refused-malformed`, nothing inserted. Mutations: the value's kind not
##   checked against its column; tables inserted as they are encoded.
## * An approved row naming another host: `refused-foreign-host`; one whose
##   execution is nowhere: `refused-reference`; nothing inserted either way.
##   Mutations: the approved rows not bound; the reference not checked.
##
## NO MOCKS: a real ClickHouse server; the extension declared, its rows
## written and the artifact exported by the observation store's own code.

import std/[os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_observation_store
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture]

const Now = 20_000'i64 * 86_400_000 + 3_600_000

proc probeSteps(extra = false): seq[LadderStep] =
  result = @[@[createTable([ladderColumn("probe_label", lctText),
                            ladderColumn("probe_count", lctInteger)])]]
  if extra:
    result.add(@[addColumn(ladderColumn("probe_extra", lctText))])

proc listOf(id: string; version: int64; steps: seq[LadderStep]): string =
  "[{\"extension_id\": \"" & id & "\", \"schema_version\": " & $version &
    ", \"ladder\": \"" & encodeLadder(steps).toHex & "\"}]"

proc probeSpec(host: string; steps = probeSteps()): ArtifactSpec =
  result = defaultSpec(host)
  result.extension = ExtensionDeclaration(extensionId: "probe",
    owner: "tests", schemaVersion: int64(steps.len), steps: steps)

suite "extension rows on the hub":
  var ch: ClickHouseFixture
  var dir = ""
  var databases = 0
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_ext_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc freshHub(list: string): (ClickHouse, RegisteredHost,
                                 seq[ApprovedExtension]) =
    inc databases
    let name = "fleet_" & $databases
    let approved = parseApproved(list)
    doAssert createFleetSchema(ch.client, name, approvedTables(approved)) == ""
    var db = ch.client
    db.database = name
    discard db.addHost("one", "host-one", Now)
    (db, db.loadRegistry().hosts[0], approved)

  proc ingest(db: ClickHouse; host: RegisteredHost; artifact: string;
              approved: seq[ApprovedExtension]): IngestResult =
    let scratch = createTempDir("scratch_", "", dir)
    result = db.ingestArtifact(host, artifact, scratch, Now,
      approved = approved)
    checkpoint result.refusal & " " & result.detail

  proc q(db: ClickHouse; sql: string): string =
    db.execute(sql & " FORMAT TSV").strip()

  test "the approved list composes its table; a bad list is refused":
    let approved = parseApproved(listOf("probe", 1, probeSteps()))
    check approved.len == 1
    var columns: seq[string] = @[]
    for c in approved[0].table.columns:
      columns.add(c.name & ":" & c.chType)
    check columns == @["host_id:String", "execution_id:String",
      "probe_label:Nullable(String)", "probe_count:Nullable(Int64)",
      "started_at_unix_millis:Int64"]
    check approved[0].table.key == @["host_id", "execution_id"]
    for (name, list) in [
        ("not json", "nope"),
        ("not hex", "[{\"extension_id\": \"probe\", \"schema_version\": 1, " &
          "\"ladder\": \"zz\"}]"),
        ("twice", listOf("probe", 1, probeSteps())[0 ..< ^1] & ", " &
          listOf("probe", 1, probeSteps())[1 .. ^1]),
        ("bad id", listOf("Probe!", 1, probeSteps())),
        ("version past the ladder", listOf("probe", 3, probeSteps())),
        ("no ladder", "[{\"extension_id\": \"probe\", " &
          "\"schema_version\": 1}]")]:
      checkpoint name
      expect ApprovalError:
        discard parseApproved(list)

  test "approved rows land in their table with their execution's start":
    let (db, one, approved) = freshHub(listOf("probe", 1, probeSteps()))
    let a = buildArtifacts(dir / "a", probeSpec("host-one"))[0]
    let r = db.ingest(one, a, approved)
    check r.refusal == ""
    check db.q("SELECT count() FROM ext_probe") == "4"
    check db.q("SELECT count() FROM carried_extension_rows") == "0"
    check db.q("SELECT count() FROM ext_probe AS x JOIN executions AS e " &
      "ON e.host_id = x.host_id AND e.execution_id = x.execution_id " &
      "WHERE x.started_at_unix_millis = e.started_at_unix_millis " &
      "AND x.probe_label = e.execution_id") == "4"
    var counted = false
    for t in r.tables:
      if t.table == "ext_probe":
        counted = true
        check t.inserted == 4
    check counted
    let again = db.ingest(one, a, approved)
    check again.refusal == ""
    for t in again.tables:
      if t.table == "ext_probe":
        check t.inserted == 0
        check t.skipped == 4
    check db.q("SELECT count() FROM ext_probe") == "4"

  test "another ladder or version under the approved id is carried":
    for (name, shippedSteps) in [("another ladder", probeSteps(true)),
                                 ("another version", probeSteps(true))]:
      checkpoint name
      # Approved: the one-step ladder at version 1, or the two-step ladder
      # at version 1 (its first step), against a two-step shipment.
      let list =
        if name == "another ladder": listOf("probe", 2, @[probeSteps()[0],
          @[addColumn(ladderColumn("probe_other", lctText))]])
        else: listOf("probe", 1, probeSteps())
      let (db, one, approved) = freshHub(list)
      let a = buildArtifacts(dir / name, probeSpec("host-one",
        shippedSteps))[0]
      check db.ingest(one, a, approved).refusal == ""
      check db.q("SELECT count() FROM ext_probe") == "0"
      check db.q("SELECT count() FROM carried_extension_rows WHERE " &
        "extension_id = 'probe'") == "4"

  test "a carried row is kept as first shipped, by its key":
    # No extension approved: every row is carried. A resend whose payload
    # changed under the same key keeps the first, as the merge does.
    let (db, one, approved) = freshHub("[]")
    let a = buildArtifacts(dir / "a", probeSpec("host-one"))[0]
    check db.ingest(one, a, approved).refusal == ""
    let payloads = "SELECT payload FROM carried_extension_rows FINAL " &
      "ORDER BY execution_id"
    let first = db.q(payloads)
    let changed = dir / "changed.sqlite"
    copyFile(a, changed)
    let r = runSqlite(changed, "update ext_probe set probe_label = 'changed';")
    doAssert r.ok, r.error
    closePooledConnections()
    # Not vacuous: on a hub of its own, the changed artifact's payloads
    # differ from the first's.
    let (other, otherOne, _) = freshHub("[]")
    check other.ingest(otherOne, changed, approved).refusal == ""
    check other.q(payloads) != first
    check db.ingest(one, changed, approved).refusal == ""
    check db.q("SELECT count() FROM carried_extension_rows FINAL") == "4"
    check db.q(payloads) == first

  test "a registry claiming another version over the approved ladder":
    # The ladder's digest covers the steps up to the version a store
    # declared, so only a forged registry row separates the two: the
    # approved ladder under a version it does not reach is carried.
    let (db, one, approved) = freshHub(listOf("probe", 1, probeSteps()))
    let a = buildArtifacts(dir / "a", probeSpec("host-one"))[0]
    let path = dir / "forged-version.sqlite"
    copyFile(a, path)
    let r = runSqlite(path, "update extension_registry set " &
      "schema_version = 2 where extension_id = 'probe';")
    doAssert r.ok, r.error
    closePooledConnections()
    check db.ingest(one, path, approved).refusal == ""
    check db.q("SELECT count() FROM ext_probe") == "0"
    check db.q("SELECT count() FROM carried_extension_rows WHERE " &
      "extension_id = 'probe'") == "4"

  test "an approved row its table cannot hold refuses, inserting nothing":
    # The merge never types extension rows, so the hub's own encoding is
    # what refuses this one; every table is encoded before any is inserted.
    let (db, one, approved) = freshHub(listOf("probe", 1, probeSteps()))
    let a = buildArtifacts(dir / "a", probeSpec("host-one"))[0]
    let path = dir / "mistyped.sqlite"
    copyFile(a, path)
    let r = runSqlite(path, "pragma foreign_keys = off; update ext_probe " &
      "set probe_count = 'abc' where rowid = (select min(rowid) from " &
      "ext_probe);")
    doAssert r.ok, r.error
    closePooledConnections()
    let refused = db.ingest(one, path, approved)
    check refused.refusal == "refused-malformed"
    check "probe_count" in refused.detail
    for table in ["hosts", "executions", "ext_probe"]:
      check db.q("SELECT count() FROM " & table) == "0"

  test "approved rows are bound and their executions must exist":
    let (db, one, approved) = freshHub(listOf("probe", 1, probeSteps()))
    let a = buildArtifacts(dir / "a", probeSpec("host-one"))[0]
    for (name, sql, want) in [
        ("foreign", "update ext_probe set host_id = 'host-two' where " &
          "rowid = (select min(rowid) from ext_probe);",
          foreignHostRefusal),
        ("nowhere", "update ext_probe set execution_id = 'nowhere' where " &
          "rowid = (select min(rowid) from ext_probe);", referenceRefusal)]:
      checkpoint name
      let path = dir / (name & ".sqlite")
      copyFile(a, path)
      # The extension table references its execution; a forged artifact
      # is written with that check off.
      let r = runSqlite(path, "pragma foreign_keys = off; " & sql)
      doAssert r.ok, r.error
      closePooledConnections()
      check db.ingest(one, path, approved).refusal == want
      check db.q("SELECT count() FROM executions") == "0"
      check db.q("SELECT count() FROM ext_probe") == "0"
