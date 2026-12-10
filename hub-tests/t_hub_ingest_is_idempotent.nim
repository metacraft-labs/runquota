## The same artifact ingested twice inserts nothing the second time, and
## every rollup counts each row once (RFS-F2's
## `t_hub_ingest_is_idempotent`; Fleet-Store § Inserting by the lattice).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * The resend: every table answers 0 inserted, its rows skipped; the
##   store keeps merge's digest of the one artifact; the rollups count each
##   execution once and show no drift. Mutation: the anti-join dropped.
## * Resent through the HTTP surface: 200 with every row skipped, and two
##   batches recorded, both accepted.
##
## NO MOCKS: the host library writes the artifacts and does the reference
## merge; a real ClickHouse server holds the fleet store.

import std/[json, os, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture, hub_fixture]

proc fixedNow(): int64 {.gcsafe.} = Now

suite "the hub's ingest is idempotent":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_idempotent_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  test "the resend inserts nothing and rolls nothing up twice":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let (db, one, _) = freshHub(ch.client)
    check db.ingest(one, a, dir).refusal == ""
    let again = db.ingest(one, a, dir)
    check again.refusal == ""
    var skipped = 0
    for t in again.tables:
      checkpoint t.table
      check t.inserted == 0
      skipped += t.skipped
    check skipped > 10
    check db.dumpDigest(dir) == mergedDigest(dir, [a])
    check db.count("executions") == "4"
    check db.execute("SELECT sum(sample_count) FROM key_daily") == "4\n"
    # The test rows start in the epoch's first day.
    check rollupDrift(db, 3'i64 * 86_400_000) == 0

  test "resent over the HTTP surface: 200, every row skipped":
    let (db, _, _) = freshHub(ch.client)
    var plain = db
    let token = plain.addHost("three", "host-three", Now)
    var service = newHubService(db, dir / "scratch")
    service.now = fixedNow
    let a = buildArtifacts(dir / "a", defaultSpec("host-three"))[0]
    let body = compressZstd(readFile(a))
    for attempt in 0 .. 1:
      let r = service.handleIngest("Bearer " & token, "application/zstd", "",
        body)
      check r.status == 200
      var inserted = 0
      for _, t in parseJson(r.body)["tables"]:
        inserted += t["inserted"].getInt
      checkpoint $attempt
      check (inserted > 0) == (attempt == 0)
    check db.execute("SELECT outcome FROM ingest_batches WHERE " &
      "fleet_name = 'three' FORMAT TSV") == "accepted\naccepted\n"
