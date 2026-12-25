## Benchmark records in the observation store (schema 18): the record a
## `runquota bench record` call writes, its results, and how they travel
## to the fleet hub (docs/database.md, "Benchmark records").
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A record and its results are written in one transaction, and the
##   record, not each result, is journaled: the results travel with it.
##   Mutation: the record's journal trigger removed.
## * A record is refused whole, naming why, and nothing of it is written:
##   no results, more than the bound, a metric named twice, a task that is
##   not a `bench` task, a token whose `jti` the store already holds, text
##   past its bound. Mutations: the `jti` uniqueness dropped; the duplicate
##   metric check dropped (the second result would overwrite the first).
## * A service account's record ships under `ci` whole: the token, the
##   ref, `extra`, its results, and the closure the hub needs (the suite's
##   task and repository, the hardware identity, the owner's row).
##   Mutations: the results not copied; the task closure leaving out the
##   record's task. Once acknowledged, the host drops the token and keeps
##   its jti.
## * A person's record ships only inside their consent, under `default`:
##   no token, no `extra`, the ref a token; a stranger's never ships.
##   Mutation: the token kept in a person's artifact.
## * An owner's erasure covers their records: a record made before it never
##   ships again. Mutation: the export ignoring erasures for records.
## * A backfill journals the records since its date.
## * Artifacts carry the two tables from schema 18 on, and an artifact of
##   schema 17 does not.
##
## NO MOCKS: a real store file, the library's own export, and `sqlite3`
## for reading the artifacts back.

import std/[options, os, strutils, tempfiles, unittest]

import runquota_observation_store

const
  Host = "host-bench"
  Service = 2001'i64  # named by [fleet] through a glob over its name
  Person = 2002'i64   # opts in for an interval
  Stranger = 2003'i64 # neither
  Suite = TaskIdentity(canonicalRemote: "github.com/o/bench-repo",
    kind: "bench", name: "throughput")

proc scalar(path, sql: string): string =
  let outcome = runSqlite(path, sql)
  doAssert outcome.ok, sql & ": " & outcome.error
  outcome.output.strip()

proc hardware(): HardwareProfile =
  HardwareProfile(cpuModel: "cpu", physicalCores: 4, logicalCores: 8,
    ramBytes: 16'i64 shl 30, swapBytes: 0, diskClass: dcNvme, fsType: "ext4",
    arch: "x86_64", os: "linux", osVersion: "6", kernelVersion: "6.1",
    virtualization: "bare-metal", cpuShareGroup: "local")

# Every case closes the in-process SQLite connection pool before it removes
# its directory. The store's bound writes and reads run on pooled
# connections, which stay open, idle, after each call, so in every case that
# opens a store the pool still holds the store file when the case ends.
# Windows, unlike POSIX, refuses to delete an open file, so without the close
# `removeDir` raises there after every check has passed. The last case opens
# no store and closes the pool for uniformity.

proc setup(dir: string): (ObservationStore, string) =
  let store = openObservationStore(dir / "s.sqlite")
  doAssert store.captureEnabled, store.report
  doAssert store.ensureHostRow(Host, "boot")
  let hw = store.ensureHostHardware(Host, hardware())
  doAssert store.recordUser(Service, pkUid, $Service, some("ci-runner-1"), 1)
  doAssert store.recordUser(Person, pkUid, $Person, some("alice"), 1)
  doAssert store.recordUser(Stranger, pkUid, $Stranger, some("bob"), 1)
  (store, hw)

proc record(id, hw: string; owner, at: int64;
            jti = none(string)): BenchmarkRecord =
  BenchmarkRecord(recordId: id, hostId: Host, hardwareId: hw,
    ownerUid: owner, task: Suite, gitCommit: some("abc123"),
    gitRef: some("refs/heads/dev"), mode: bmMeasure,
    recordedAtUnixMillis: at,
    oidcJwt: (if jti.isSome: some("header.payload-" & jti.get & ".sig")
    else: none(string)),
    oidcJti: jti)

proc result(metric: string; value = 1.5): BenchmarkResult =
  BenchmarkResult(metric: metric, unit: "ms", value: value,
    direction: bdSmaller, samples: 10, shape: "unimodal",
    extra: some("alert-threshold=110%"))

let owners = FleetOwners(shareOwners: @["ci-*"])

proc artifactOf(exported: FleetExport; class: ConsentClass): string =
  for a in exported.artifacts:
    if a.consentClass == class:
      return a.path
  ""

suite "a record and its results":
  test "written together; the record is journaled, the results travel with it":
    let dir = createTempDir("rq-bench-", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.recordBenchmark(record("r-1", hw, Service, 1000, some("j-1")),
      [result("wall"), result("rss", 2.0)]) == ""
    check scalar(store.path, "select count(*) from benchmark_records;") == "1"
    check scalar(store.path, "select count(*) from benchmark_results;") == "2"
    check scalar(store.path, "select group_concat(table_name || ':' || " &
      "row_id) from ship_journal where table_name like 'benchmark%';") ==
      "benchmark_records:r-1"
    check scalar(store.path, "select kind || '/' || name from tasks;") ==
      "bench/throughput"

  test "refused whole, naming why, and nothing written":
    let dir = createTempDir("rq-bench-", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.recordBenchmark(record("r-0", hw, Service, 1000, some("j-1")),
      [result("wall")]) == ""
    proc refused(rec: BenchmarkRecord; results: openArray[BenchmarkResult];
                 says: string): bool =
      let why = store.recordBenchmark(rec, results)
      checkpoint why
      why.len > 0 and says in why
    check refused(record("r-1", hw, Service, 1000), [], "no results")
    var many: seq[BenchmarkResult] = @[]
    for i in 0 .. maxBenchmarkResults:
      many.add(result("m" & $i))
    check refused(record("r-2", hw, Service, 1000), many, "at most")
    check refused(record("r-3", hw, Service, 1000),
      [result("wall"), result("wall", 9.0)], "twice")
    var notBench = record("r-4", hw, Service, 1000)
    notBench.task.kind = "test"
    check refused(notBench, [result("wall")], "bench")
    check refused(record("r-5", hw, Service, 1000, some("j-1")),
      [result("wall")], "already")
    var long = result("wall")
    long.extra = some('x'.repeat(maxBenchmarkExtraBytes + 1))
    check refused(record("r-6", hw, Service, 1000), [long], "extra")
    check scalar(store.path, "select count(*) from benchmark_records;") == "1"
    check scalar(store.path, "select count(*) from benchmark_results;") == "1"

suite "benchmark records travel by consent":
  test "a service account's record ships whole under ci, with its closure":
    let dir = createTempDir("rq-bench-", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.recordBenchmark(record("r-1", hw, Service, 1000, some("j-1")),
      [result("wall"), result("rss", 2.0)]) == ""
    let exported = store.exportSince(owners, 0, dir / "spool", 2000)
    require exported.ok
    let art = exported.artifactOf(consentService)
    require art.len > 0
    check scalar(art, "select oidc_jwt || ' ' || git_ref from " &
      "benchmark_records;") == "header.payload-j-1.sig refs/heads/dev"
    check scalar(art, "select count(*) from benchmark_results where extra " &
      "= 'alert-threshold=110%';") == "2"
    check scalar(art, "select kind || '/' || name from tasks;") ==
      "bench/throughput"
    check scalar(art, "select canonical_remote from repositories;") ==
      "github.com/o/bench-repo"
    check scalar(art, "select count(*) from hardware_identities where " &
      "hardware_id = " & encodeText(hw) & ";") == "1"
    check scalar(art, "select name from users where owner_uid = " &
      $Service & ";") == "ci-runner-1"
    check scalar(art, "select value from export_manifest where key = " &
      "'policy';") == "ci"
    # Once the hub has it, the host keeps no copy of the token: it names
    # the GitHub account that triggered the job.
    check store.ackExport(exported.lastSeq, false, "", 0, 2100) == ""
    check scalar(store.path, "select coalesce(oidc_jwt, 'gone') || ' ' || " &
      "oidc_jti from benchmark_records;") == "gone j-1"

  test "a person's record ships inside consent under default; a stranger's never":
    let dir = createTempDir("rq-bench-", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.setShareConsent(Person, true, 500).sharing
    check store.recordBenchmark(record("p-1", hw, Person, 1000),
      [result("wall")]) == ""
    check store.recordBenchmark(record("s-1", hw, Stranger, 1000),
      [result("wall")]) == ""
    let exported = store.exportSince(owners, 0, dir / "spool", 2000)
    require exported.ok
    let art = exported.artifactOf(consentPerson)
    require art.len > 0
    check scalar(art, "select group_concat(record_id) from " &
      "benchmark_records;") == "p-1"
    check scalar(art, "select coalesce(oidc_jwt, 'none') from " &
      "benchmark_records;") == "none"
    check scalar(art, "select count(*) from benchmark_results where extra " &
      "is null;") == "1"
    check scalar(art, "select git_ref from benchmark_records;").startsWith(
      "[redacted:branch:")
    check scalar(art, "select value from export_manifest where key = " &
      "'policy';") == "default"
    check exported.artifactOf(consentService).len == 0

  test "an erasure covers the owner's records":
    let dir = createTempDir("rq-bench-", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.setShareConsent(Person, true, 500).sharing
    check store.recordBenchmark(record("p-1", hw, Person, 1000),
      [result("wall")]) == ""
    check store.setShareConsent(Person, false, 1500).erasurePending
    let exported = store.exportSince(owners, 0, dir / "spool", 2000)
    require exported.ok
    for a in exported.artifacts:
      check scalar(a.path, "select count(*) from sqlite_master where name " &
        "= 'benchmark_records';") == "0" or
        scalar(a.path, "select count(*) from benchmark_records;") == "0"

  test "a backfill journals the records since its date":
    let dir = createTempDir("rq-bench-", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.recordBenchmark(record("old", hw, Service, 1000),
      [result("wall")]) == ""
    check store.recordBenchmark(record("new", hw, Service, 3000),
      [result("wall")]) == ""
    check store.setJournalHost(Host)
    let backfilled = store.backfillJournal(2000)
    checkpoint backfilled.detail
    check backfilled.ok
    check scalar(store.path, "select group_concat(row_id) from ship_journal " &
      "where table_name = 'benchmark_records';") == "new"

suite "the artifact schema":
  test "the benchmark tables travel from schema 18 on":
    let dir = createTempDir("rq-bench-", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    var detail = ""
    check createArtifactSchema(dir / "a17.sqlite", detail, atVersion = 17)
    check createArtifactSchema(dir / "a18.sqlite", detail, atVersion = 18)
    check benchTablesVersion == 18
    for table in benchTables:
      check scalar(dir / "a17.sqlite", "select count(*) from sqlite_master " &
        "where name = " & encodeText(table) & ";") == "0"
      check scalar(dir / "a18.sqlite", "select count(*) from sqlite_master " &
        "where name = " & encodeText(table) & ";") == "1"
