## The hub's ingest gives exactly what the observation-store library's
## merge gives (Fleet-Store § The hub's ingest, § Inserting by the lattice):
## artifacts ingested into ClickHouse, then the fleet store dumped into an
## observation store, has the same canonical digest as merging the same
## artifacts into an empty store.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * One artifact, two artifacts of two hosts sharing identity rows (in
##   either order), and a crash after any table's insert followed by the
##   resend, all give merge's digest. Mutation: a table left out of the
##   insert.
## * A later artifact whose rows reference rows only the hub holds is
##   merged against them, gathered transitively. Mutations: references not
##   gathered; gathered rows' own references not followed.
## * Ingesting an artifact again inserts nothing; every row is skipped.
##   Mutation: the anti-join dropped.
## * An artifact with a row under another host's id, over the daily
##   allowance, with an identity row whose content does not match its id
##   (in either order with the genuine one), or referencing a row neither in
##   it nor in the hub, is refused with its reason, inserts nothing, and is
##   recorded in `ingest_batches`. Mutations: each check removed.
##
## NO MOCKS: the host library writes the artifacts and does the reference
## merge; a real ClickHouse server holds the fleet store.

import std/[os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_observation_store
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture]

const Now = 20_000'i64 * 86_400_000 + 3_600_000

proc sqlite(path, sql: string): string =
  let r = runSqlite(path, sql)
  doAssert r.ok, sql & ": " & r.error
  r.output.strip()

proc mergedDigest(dir: string; artifacts: openArray[string]): string =
  ## The reference: every artifact merged into an empty store.
  let path = dir / ("merged-" & $artifacts.len & "-" &
    $getCurrentProcessId() & ".sqlite")
  let store = openObservationStore(path)
  doAssert store.captureEnabled, store.report
  for a in artifacts:
    let report = mergeObservationStore(store, a)
    doAssert report.outcome == moMerged, report.detail
  closePooledConnections()
  result = canonicalDigest(path)
  doAssert result.len > 0

proc dumpDigest(db: ClickHouse; dir, name: string): string =
  ## The fleet store, as the merge's destination would hold it.
  let path = dir / ("dump-" & name & ".sqlite")
  let store = openObservationStore(path)
  doAssert store.captureEnabled, store.report
  var detail = ""
  var rows: seq[HubRows] = @[]
  let tables = artifactTables(detail)
  # Parents first: the store checks an owner when its execution is
  # inserted, not at the commit.
  for name in storedTables():
    for table in tables:
      if table.name == name:
        rows.add(db.fetchAllRows(table))
  writeIntoSqlite(path, rows)
  closePooledConnections()
  result = canonicalDigest(path)
  doAssert result.len > 0

proc variant(source, path, sql: string): string =
  copyFile(source, path)
  discard sqlite(path, sql)
  closePooledConnections()
  path

suite "the hub's ingest":
  var ch: ClickHouseFixture
  var dir = ""
  var databases = 0
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_ingest_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc freshHub(): (ClickHouse, RegisteredHost, RegisteredHost) =
    ## An empty fleet store in its own database, with two hosts registered.
    inc databases
    let name = "fleet_" & $databases
    doAssert createFleetSchema(ch.client, name) == ""
    var db = ch.client
    db.database = name
    discard db.addHost("one", "host-one", Now)
    discard db.addHost("two", "host-two", Now)
    let registry = db.loadRegistry()
    (db, registry.hosts[0], registry.hosts[1])

  proc ingest(db: ClickHouse; host: RegisteredHost; artifact: string;
              stopAfterTables = -1): IngestResult =
    let scratch = createTempDir("rq_hub_scratch_", "", dir)
    result = db.ingestArtifact(host, artifact, scratch, Now,
      stopAfterTables = stopAfterTables)
    checkpoint host.fleetName & ": " & result.refusal & " " & result.detail

  test "one artifact gives merge's digest":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let (db, one, _) = freshHub()
    let r = db.ingest(one, a)
    check r.refusal == ""
    var inserted = 0
    for t in r.tables:
      inserted += t.inserted
    check inserted > 10
    check db.dumpDigest(dir, "one") == mergedDigest(dir, [a])

  test "two hosts sharing identity rows, in either order":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    var spec = defaultSpec("host-two")
    spec.startedAt = 50_000
    let b = buildArtifacts(dir / "b", spec)[0]
    let want = mergedDigest(dir, [a, b])
    check mergedDigest(dir, [b, a]) == want
    for order in [@[0, 1], @[1, 0]]:
      let (db, one, two) = freshHub()
      for i in order:
        let r = if i == 0: db.ingest(one, a) else: db.ingest(two, b)
        check r.refusal == ""
      check db.dumpDigest(dir, "order-" & $order[0]) == want

  test "a later artifact whose rows reference rows only the hub holds":
    # The profiles of executions a first artifact shipped, alone: their
    # executions, and the runs, hardware, tasks and owners those reference,
    # are gathered from the fleet store transitively.
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let later = variant(a, dir / "later.sqlite", "pragma foreign_keys = " &
      "off; delete from run_ends; delete from executions; delete from runs;")
    check sqlite(later, "select count(*) from execution_cpu_profiles;") != "0"
    let (db, one, _) = freshHub()
    check db.ingest(one, a).refusal == ""
    check db.ingest(one, later).refusal == ""
    check db.dumpDigest(dir, "later") == mergedDigest(dir, [a, later])

  test "ingesting again inserts nothing":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let (db, one, _) = freshHub()
    check db.ingest(one, a).refusal == ""
    let again = db.ingest(one, a)
    check again.refusal == ""
    var skipped = 0
    for t in again.tables:
      checkpoint t.table
      check t.inserted == 0
      skipped += t.skipped
    check skipped > 10
    check db.dumpDigest(dir, "again") == mergedDigest(dir, [a])

  test "a crash after any table's insert, then the resend":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let want = mergedDigest(dir, [a])
    let tables = storedTables()
    for stop in 0 ..< tables.len:
      let (db, one, _) = freshHub()
      let partial = db.ingest(one, a, stopAfterTables = stop)
      check partial.refusal == interruptedRefusal
      check db.ingest(one, a).refusal == ""
      checkpoint "stopped after " & $stop
      check db.dumpDigest(dir, "crash-" & $stop) == want

  test "refusals: their reason, nothing inserted, recorded":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let forged = variant(a, dir / "forged.sqlite",
      "update tasks set name = 'forged' where rowid = (select min(rowid) " &
      "from tasks);")
    let orphan = variant(a, dir / "orphan.sqlite",
      "pragma foreign_keys = off; delete from runs;")
    for (name, artifact, asHost, want) in [
        ("foreign host", a, 1, foreignHostRefusal),
        ("forged identity", forged, 0, "refused-identity-collision"),
        ("orphan", orphan, 0, "refused-reference")]:
      let (db, one, two) = freshHub()
      let r = db.ingest(if asHost == 0: one else: two, artifact)
      checkpoint name
      check r.refusal == want
      check db.execute("SELECT count() FROM executions").strip() == "0"
      check db.execute("SELECT outcome FROM ingest_batches FORMAT TSV").
        strip() == want
    # The forged identity in the other order: the genuine row first.
    let (db, one, _) = freshHub()
    check db.ingest(one, a).refusal == ""
    check db.ingest(one, forged).refusal == "refused-identity-collision"
    check db.dumpDigest(dir, "forged-after") == mergedDigest(dir, [a])

  test "over the daily allowance is refused before anything is read":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let (db0, _, _) = freshHub()
    var db = db0
    discard db.addHost("tiny", "host-tiny", Now, dailyAllowanceBytes = 1)
    var tiny: RegisteredHost
    for h in db.loadRegistry().hosts:
      if h.fleetName == "tiny":
        tiny = h
    let r = db.ingest(tiny, a)
    check r.refusal == "refused-host-quota"
    check db.execute("SELECT count() FROM hosts").strip() == "0"
