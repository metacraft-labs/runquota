## An artifact naming a host id not bound to its token is refused with
## `refused-foreign-host` and inserts nothing; after `hosts rebind` the new
## id is accepted. A host writes only itself: every row, in every table,
## must carry the host id its token is bound to.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Another host's whole artifact, shipped with this host's token.
##   Mutation: the binding check removed.
## * This host's artifact with ONE row of one table under another host's id:
##   refused, naming the table. Mutation: only `hosts` checked.
## * After a rebind, the new id's artifact is accepted, the old id's
##   refused. Mutation: the former ids still accepted.
##
## Each refusal inserts nothing and is recorded in `ingest_batches`.
##
## NO MOCKS: the host library writes the artifacts; a real ClickHouse
## server holds the fleet store.

import std/[os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture, hub_fixture]

suite "the hub refuses a foreign host":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_foreign_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  test "another host's artifact, or one row of it, is refused":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let oneRow = variant(a, dir / "one-row.sqlite", "pragma foreign_keys = " &
      "off; update execution_cpu_profiles set host_id = 'host-two' where " &
      "rowid = (select min(rowid) from execution_cpu_profiles);")
    for (name, artifact, asSecond, table) in [
        ("whole artifact", a, true, ""),
        ("one row", oneRow, false, "execution_cpu_profiles")]:
      checkpoint name
      let (db, one, two) = freshHub(ch.client)
      let r = db.ingest(if asSecond: two else: one, artifact, dir)
      check r.refusal == foreignHostRefusal
      check table in r.detail
      for stored in ["hosts", "executions", "execution_cpu_profiles",
                     "users"]:
        check db.count(stored) == "0"
      check db.execute("SELECT outcome FROM ingest_batches FORMAT TSV").
        strip() == foreignHostRefusal

  test "after a rebind the new id is accepted, the old one refused":
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let b = buildArtifacts(dir / "b", defaultSpec("host-one-b"))[0]
    let (db, one, _) = freshHub(ch.client)
    check db.ingest(one, b, dir).refusal == foreignHostRefusal
    check db.ingest(one, a, dir).refusal == ""
    db.rebindHost("one", "host-one-b", Now + 1)
    var rebound: RegisteredHost
    for host in db.loadRegistry().hosts:
      if host.fleetName == "one":
        rebound = host
    check rebound.hostId == "host-one-b"
    check rebound.formerHostIds == @["host-one"]
    check db.ingest(rebound, b, dir).refusal == ""
    check db.ingest(rebound, a, dir).refusal == foreignHostRefusal
    check db.count("hosts FINAL") == "2"
