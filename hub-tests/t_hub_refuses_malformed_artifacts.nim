## An artifact over either size limit, with an extra table, view or
## trigger, or with a reference to a row neither in it nor in the hub, is
## refused with its reason, inserts nothing, is recorded and is counted.
##
## "With each check removed in turn, its case is accepted and the test
## fails" is each case's mutation, listed below and run against this test.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Over the compressed limit; over the decompressed one: 413. Mutations:
##   either limit removed.
## * An extra table, view or trigger: 422 `refused-schema`. Mutation: the
##   `sqlite_master` allow-list check removed.
## * A reference to a row neither in the artifact nor in the hub: 422
##   `refused-reference`. Mutation: the merge's refusal ignored.
## * A value its column cannot hold (`'abc'` in an `integer` column, which a
##   non-STRICT table keeps): 422 `refused-malformed`, before anything is
##   inserted, never a `503` the host would retry forever; so is one the
##   hub reads while gathering (`owner_uid`). Mutations: the value's kind
##   not checked against the column; the gathering outside the refusal.
## * A well-formed artifact through the same path: 200. THE POSITIVE
##   CONTROL, so the refusals are the cases', not the path's.
##
## * The policy floors, read from the manifest of an artifact at store
##   schema 17 or later: a service artifact under `default` (an agent's
##   rows not under `ci`), a person's artifact under `ci`, a `strict` one
##   and a `none` one: 422 `refused-policy`, nothing inserted. Mutation: the
##   floor check removed (each case is then accepted, or for `strict`
##   refused later by the merge, so its outcome differs).
##
## NO MOCKS: the host library writes the artifacts; the forged ones are
## real SQLite files changed with SQLite; a real ClickHouse server.

import std/[json, os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture, hub_fixture]

proc fixedNow(): int64 {.gcsafe.} = Now

suite "the hub refuses malformed artifacts":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_malformed_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  test "each malformed artifact: its reason, nothing inserted, counted":
    let a = buildArtifacts(dir / "a", defaultSpec("host-three"))[0]
    let cases = [
      ("extra table", variant(a, dir / "table.sqlite",
        "create table extra (x);"), 422, "refused-schema", 0'i64, 0'i64),
      ("extra view", variant(a, dir / "view.sqlite",
        "create view extra as select 1;"), 422, "refused-schema", 0, 0),
      ("extra trigger", variant(a, dir / "trigger.sqlite",
        "create trigger extra after insert on runs begin select 1; end;"),
        422, "refused-schema", 0, 0),
      ("missing reference", variant(a, dir / "orphan.sqlite",
        "pragma foreign_keys = off; delete from runs;"), 422,
        "refused-reference", 0, 0),
      ("a value its column cannot hold", variant(a, dir / "mistyped.sqlite",
        "update executions set duration_millis = 'abc' where rowid = " &
        "(select min(rowid) from executions);"), 422, "refused-malformed", 0,
        0),
      ("a value the hub reads to gather", variant(a, dir / "gather.sqlite",
        "update executions set owner_uid = 'abc' where rowid = " &
        "(select min(rowid) from executions);"), 422, "refused-malformed", 0,
        0),
      ("a service artifact under default", variant(a, dir / "svc.sqlite",
        "update export_manifest set value = 'default' where key = " &
        "'policy';"), 422, "refused-policy", 0, 0),
      ("a person's artifact under ci", variant(a, dir / "person.sqlite",
        "update export_manifest set value = 'person' where key = " &
        "'artifact.consent_class';"), 422, "refused-policy", 0, 0),
      ("a strict artifact", variant(a, dir / "strict.sqlite",
        "update export_manifest set value = 'strict' where key = " &
        "'policy';"), 422, "refused-policy", 0, 0),
      ("an unredacted artifact", variant(a, dir / "none.sqlite",
        "update export_manifest set value = 'none' where key = " &
        "'policy';"), 422, "refused-policy", 0, 0),
      ("over the compressed limit", a, 413, "refused-too-large", 1000, 0),
      ("over the decompressed limit", a, 413, "refused-too-large", 0,
        getFileSize(a) - 1),
      ("well formed", a, 200, "accepted", 0, 0)]
    for (name, artifact, status, outcome, compressedLimit,
         artifactLimit) in cases:
      checkpoint name
      let (db, _, _) = freshHub(ch.client)
      var plain = db
      let token = plain.addHost("three", "host-three", Now)
      var service = newHubService(db, dir / "scratch")
      service.now = fixedNow
      if compressedLimit > 0:
        service.maxCompressedBytes = compressedLimit
      if artifactLimit > 0:
        service.maxArtifactBytes = artifactLimit
      let r = service.handleIngest("Bearer " & token, "application/zstd", "",
        compressZstd(readFile(artifact)))
      checkpoint r.body
      check r.status == status
      check parseJson(r.body)["outcome"].getStr == outcome
      check db.count("executions") == (if status == 200: "4" else: "0")
      check db.execute("SELECT outcome FROM ingest_batches FORMAT TSV").
        strip() == outcome
      check ("runquota_hub_ingest_batches_total{host=\"three\",outcome=\"" &
        outcome & "\"} 1") in service.handleMetrics().body
