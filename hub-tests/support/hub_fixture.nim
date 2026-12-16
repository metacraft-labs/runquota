## What the hub's ingest tests share: a fleet store of their own in a real
## ClickHouse server, the merge's reference digest, the fleet store's dump,
## and forged variants of a real artifact.
##
## NOT A MOCK: the merge is the observation-store library's, the dump reads
## the fleet store back through the hub's own row transfer.

import std/[os, strutils, tempfiles]

import runquota_core/sqlite_inproc
import runquota_observation_store
import runquota_fleet_hub

const Now* = 20_000'i64 * 86_400_000 + 3_600_000
  ## The hub's clock in these tests: a UTC day's first hour.

var stores = 0

proc sqlite*(path, sql: string): string =
  let r = runSqlite(path, sql)
  doAssert r.ok, sql & ": " & r.error
  r.output.strip()

proc mergedDigest*(dir: string; artifacts: openArray[string]): string =
  ## The reference: every artifact merged, in order, into an empty store.
  inc stores
  let path = dir / ("merged-" & $stores & ".sqlite")
  let store = openObservationStore(path)
  doAssert store.captureEnabled, store.report
  for a in artifacts:
    let report = mergeObservationStore(store, a)
    doAssert report.outcome == moMerged, report.detail
  closePooledConnections()
  result = canonicalDigest(path)
  doAssert result.len > 0

proc dumpDigest*(db: ClickHouse; dir: string): string =
  ## The fleet store, as the merge's destination would hold it.
  inc stores
  let path = dir / ("dump-" & $stores & ".sqlite")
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

proc variant*(source, path, sql: string): string =
  ## A copy of `source` at `path` with `sql` run on it: a forged artifact.
  copyFile(source, path)
  discard sqlite(path, sql)
  closePooledConnections()
  path

proc freshHub*(server: ClickHouse): (ClickHouse, RegisteredHost,
                                    RegisteredHost) =
  ## An empty fleet store in a database of its own on `server`, with hosts
  ## `one` (`host-one`) and `two` (`host-two`) registered.
  inc stores
  let name = "fleet_" & $stores
  doAssert createFleetSchema(server, name) == ""
  var db = server
  db.database = name
  discard db.addHost("one", "host-one", Now)
  discard db.addHost("two", "host-two", Now)
  let registry = db.loadRegistry()
  (db, registry.hosts[0], registry.hosts[1])

proc ingest*(db: ClickHouse; host: RegisteredHost; artifact, dir: string;
             stopAfterTables = -1; bench = BenchSettings();
             now = Now): IngestResult =
  ## `artifact` ingested as `host` ships it, with a scratch directory of
  ## its own under `dir`.
  let scratch = createTempDir("rq_hub_scratch_", "", dir)
  db.ingestArtifact(host, artifact, scratch, now,
    stopAfterTables = stopAfterTables, bench = bench)

proc count*(db: ClickHouse; table: string): string =
  db.execute("SELECT count() FROM " & table).strip()
