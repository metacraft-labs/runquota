## The hub's ingest gives exactly what the observation-store library's
## merge gives (Fleet-Store § The hub's ingest, § Inserting by the lattice;
## RFS-F2's `t_hub_lattice_conformance`): artifacts ingested into
## ClickHouse, then the fleet store dumped into an observation store, has the
## same canonical digest as merging the same artifacts into an empty store.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * One artifact; two artifacts of two hosts sharing identity rows, in
##   either order; and a crash after any table's insert followed by the
##   resend: each gives merge's digest. Mutation: a table left out of the
##   insert.
## * One host's two batches with a hardware change between them, in either
##   order: both hardware identities and both `host_hardware` facts, as the
##   merge holds them. Mutation: a table left out of the insert.
## * A later artifact whose rows reference rows only the hub holds is
##   merged against them, gathered transitively. Mutations: references not
##   gathered; gathered rows' own references not followed.
## * An identity row whose content does not match its id is refused
##   `refused-identity-collision` in either order with the genuine one, and
##   the store keeps merge's digest of the genuine one. Mutation: the merge's
##   refusal ignored.
##
## NO MOCKS: the host library writes the artifacts and does the reference
## merge; a real ClickHouse server holds the fleet store.

import std/[os, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_observation_store
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture, hub_fixture]

suite "the hub's ingest conforms to the merge":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_lattice_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc ingested(db: ClickHouse; host: RegisteredHost; artifact: string;
                stopAfterTables = -1): IngestResult =
    result = db.ingest(host, artifact, dir, stopAfterTables)
    checkpoint host.fleetName & ": " & result.refusal & " " & result.detail

  test "one artifact gives merge's digest":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let (db, one, _) = freshHub(ch.client)
    let r = db.ingested(one, a)
    check r.refusal == ""
    var inserted = 0
    for t in r.tables:
      inserted += t.inserted
    check inserted > 10
    check db.dumpDigest(dir) == mergedDigest(dir, [a])

  test "two hosts sharing identity rows, in either order":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    var spec = defaultSpec("host-two")
    spec.startedAt = 50_000
    let b = buildArtifacts(dir / "b", spec)[0]
    let want = mergedDigest(dir, [a, b])
    check mergedDigest(dir, [b, a]) == want
    for order in [@[0, 1], @[1, 0]]:
      let (db, one, two) = freshHub(ch.client)
      for i in order:
        let r = if i == 0: db.ingested(one, a) else: db.ingested(two, b)
        check r.refusal == ""
      check db.dumpDigest(dir) == want

  test "a hardware change between one host's batches, in either order":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    var spec = defaultSpec("host-one")
    spec.startedAt = 50_000
    spec.firstRun = 10
    spec.hardware = hardware()
    spec.hardware.ramBytes = 64'i64 shl 30
    let b = buildArtifacts(dir / "b", spec)[0]
    let want = mergedDigest(dir, [a, b])
    check mergedDigest(dir, [b, a]) == want
    for order in [@[a, b], @[b, a]]:
      let (db, one, _) = freshHub(ch.client)
      for artifact in order:
        check db.ingested(one, artifact).refusal == ""
      check db.count("hardware_identities FINAL") == "2"
      check db.count("host_hardware FINAL") == "2"
      check db.dumpDigest(dir) == want

  test "a later artifact whose rows reference rows only the hub holds":
    # The profiles of executions a first artifact shipped, alone: their
    # executions, and the runs, hardware, tasks and owners those reference,
    # are gathered from the fleet store transitively.
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let later = variant(a, dir / "later.sqlite", "pragma foreign_keys = " &
      "off; delete from run_ends; delete from executions; delete from runs;")
    check sqlite(later, "select count(*) from execution_cpu_profiles;") != "0"
    let (db, one, _) = freshHub(ch.client)
    check db.ingested(one, a).refusal == ""
    check db.ingested(one, later).refusal == ""
    check db.dumpDigest(dir) == mergedDigest(dir, [a, later])

  test "a crash after any table's insert, then the resend":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let want = mergedDigest(dir, [a])
    let tables = storedTables()
    for stop in 0 ..< tables.len:
      let (db, one, _) = freshHub(ch.client)
      let partial = db.ingested(one, a, stopAfterTables = stop)
      check partial.refusal == interruptedRefusal
      check db.ingested(one, a).refusal == ""
      checkpoint "stopped after " & $stop
      check db.dumpDigest(dir) == want

  test "an identity differing under its id is refused in either order":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let forged = variant(a, dir / "forged.sqlite",
      "update tasks set name = 'forged' where rowid = (select min(rowid) " &
      "from tasks);")
    block alone:
      let (db, one, _) = freshHub(ch.client)
      check db.ingested(one, forged).refusal == "refused-identity-collision"
      check db.count("executions") == "0"
      check db.count("tasks") == "0"
    block afterTheGenuine:
      let (db, one, _) = freshHub(ch.client)
      check db.ingested(one, a).refusal == ""
      check db.ingested(one, forged).refusal == "refused-identity-collision"
      check db.dumpDigest(dir) == mergedDigest(dir, [a])
