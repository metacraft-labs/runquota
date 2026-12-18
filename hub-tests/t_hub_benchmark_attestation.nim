## Benchmark records at the fleet hub, end to end from a real store's
## export (docs/database.md, "Benchmark records"): the verification of
## each record's GitHub Actions OIDC token, the stored records, results and
## attestations, keys across a rotation, and erasure.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A record whose token is good in every respect is attested; one that
##   fails one check is stored unattested with that reason: a token for
##   another host (`wrong-audience`; mutation: the binding dropped), signed
##   by another key (`bad-signature`; mutation: the signature not checked),
##   naming a key GitHub never published (`unknown-key`), of another
##   organisation (`wrong-owner`), claiming another commit
##   (`claims-mismatch`), from a GitHub-hosted runner (`not-self-hosted`;
##   mutation: the runner check dropped), issued long after the record
##   (`late`), carrying a jti another record was attested with
##   (`replayed`; mutation: the replay check dropped), or none at all
##   (`no-token`). Every record's results are stored.
## * The same artifact sent again changes nothing: its attested record is
##   not taken for a replay of itself.
## * A key GitHub published after the hub last fetched is fetched when a
##   token names it, and the record attests.
## * An owner's erasure removes their records with their results, and a
##   resend of a record it covers is dropped on arrival. Mutations: the
##   erasure not reaching the benchmark tables; the arrival filter dropped.
## * The operator approves a host in the class its hardware projects to.
##
## The keys are made here with `openssl`, and GitHub's JWKS is a file the
## hub fetches through a `file://` URL: the hub's code path is the one it
## runs against GitHub, with a different URL.
##
## NO MOCKS: the host library writes and exports the store; a real
## ClickHouse (`clickhouse_fixture`); the real `curl` and `openssl`.

import std/[json, options, os, osproc, strutils, tables, tempfiles, times,
  unittest]

import runquota_core/jwt
import runquota_core/sqlite_inproc
import runquota_fleet_hub
import runquota_observation_store
import support/[bench_tokens, clickhouse_fixture, hub_fixture]

proc scalar(path, sql: string): string =
  let outcome = runSqlite(path, sql)
  doAssert outcome.ok, sql & ": " & outcome.error
  outcome.output.strip()

const
  Host = "host-one"
  Service = 2001'i64
  Person = 3001'i64
  Owner = 42'i64
  RepoId = 777'i64
  Remote = "github.com/o/bench-repo"
  Suite = TaskIdentity(canonicalRemote: Remote, kind: "bench",
    name: "throughput")

proc claims(recordedAt: int64; jti: string): JsonNode =
  %*{"iss": githubIssuer, "aud": attestAudience(Host),
    "repository_owner_id": $Owner, "repository_id": $RepoId,
    "repository": "o/bench-repo", "sha": "abc123", "ref": "refs/heads/dev",
    "event_name": "push", "runner_environment": "self-hosted",
    "run_id": "1001", "run_attempt": "1", "jti": jti,
    "workflow_ref": "o/bench-repo/.github/workflows/b.yml@refs/heads/dev",
    "job_workflow_ref": "o/bench-repo/.github/workflows/b.yml@refs/heads/dev",
    "iat": recordedAt div 1000, "exp": recordedAt div 1000 + 300}

proc hardware(): HardwareProfile =
  HardwareProfile(cpuModel: "cpu", physicalCores: 4, logicalCores: 8,
    ramBytes: 17'i64 shl 30, swapBytes: 0, diskClass: dcNvme,
    fsType: "ext4", arch: "x86_64", os: "linux", osVersion: "6",
    kernelVersion: "6.1", virtualization: "bare-metal",
    cpuShareGroup: "local")

proc reasonsOf(db: ClickHouse): Table[string, string] =
  for line in db.execute("SELECT record_id, if(attested = 1, 'attested', " &
      "unattested_reason) FROM benchmark_records FINAL FORMAT TSV").
      splitLines():
    let f = line.split('\t')
    if f.len == 2:
      result[f[0]] = f[1]

suite "benchmark records at the hub":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_bench_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  test "tokens attest, or say why not; keys rotate; erasure; approval":
    let (db, one, _) = freshHub(ch.client)
    let key = newKey(dir, "k1")
    let other = newKey(dir, "other")
    writeJwks(dir / "jwks.json", [("k1", key)])
    let bench = BenchSettings(githubOwnerId: Owner,
      jwksUrl: "file://" & dir / "jwks.json")
    check db.addBenchRepository(RepoId, "https://github.com/o/bench-repo",
      @["refs/heads/dev"], @["o/bench-repo/.github/workflows/b.yml@refs/heads/dev"],
      Now) == ""

    let store = openObservationStore(dir / "store.sqlite")
    require store.captureEnabled
    require store.ensureHostRow(Host, "boot")
    let hw = store.ensureHostHardware(Host, hardware())
    require store.recordUser(Service, pkUid, $Service, some("ci-runner-1"), 1)
    require store.recordUser(Person, pkUid, $Person, some("alice"), 1)
    require store.setJournalHost(Host)
    require store.setShareConsent(Person, true, 500).sharing
    # The real clock, not the fixture's: a record that is not an attested
    # push leaves 90 days after it was recorded (the tables' TTL), so one
    # dated in the fixture's past would be gone on arrival.
    let realNow = int64(epochTime() * 1000)
    let at = realNow - 60_000
    proc put(id: string; owner: int64; token: string; jti: string;
             mode = bmMeasure) =
      let rec = BenchmarkRecord(recordId: id, hostId: Host, hardwareId: hw,
        ownerUid: owner, task: Suite, gitCommit: some("abc123"),
        gitRef: some("refs/heads/dev"), mode: mode,
        recordedAtUnixMillis: at,
        oidcJwt: (if token.len > 0: some(token) else: none(string)),
        oidcJti: (if token.len > 0: some(jti) else: none(string)))
      let why = store.recordBenchmark(rec, [BenchmarkResult(metric: "wall",
        unit: "ms", value: 12.5, direction: bdSmaller, samples: 10,
        shape: "unimodal")])
      checkpoint id & ": " & why
      doAssert why == ""
    put("r-good", Service, sign(dir, key, "k1", claims(at, "j1")), "j1")
    put("r-host", Service, sign(dir, key, "k1", claims(at, "j2").with("aud",
      %attestAudience("host-two"))), "j2")
    put("r-sig", Service, sign(dir, other, "k1", claims(at, "j3")), "j3")
    put("r-kid", Service, sign(dir, key, "k9", claims(at, "j4")), "j4")
    put("r-owner", Service, sign(dir, key, "k1", claims(at, "j5").with(
      "repository_owner_id", %"43")), "j5")
    put("r-sha", Service, sign(dir, key, "k1", claims(at, "j6").with("sha",
      %"zzz")), "j6")
    put("r-hosted", Service, sign(dir, key, "k1", claims(at, "j7").with(
      "runner_environment", %"github-hosted")), "j7")
    put("r-late", Service, sign(dir, key, "k1", claims(at, "j8").with("iat",
      %(at div 1000 + 3600))), "j8")
    put("r-none", Service, "", "")
    # The same run's correctness record: its own, not a replay of r-good.
    put("r-mode", Service, sign(dir, key, "k1", claims(at, "j10")), "j10",
      bmCorrectness)
    put("r-issuer", Service, sign(dir, key, "k1", claims(at, "j11").with(
      "iss", %"https://example.com")), "j11")
    put("r-repo", Service, sign(dir, key, "k1", claims(at, "j12").with(
      "repository_id", %"999")), "j12")
    put("p-1", Person, "", "")

    var exported = store.exportSince(FleetOwners(shareOwners:
      @["ci-runner-*"]), 0, dir / "spool", realNow)
    require exported.ok
    var sent: seq[string] = @[]
    for artifact in exported.artifacts:
      let kept = dir / ("sent-" & $sent.len & ".sqlite")
      copyFile(artifact.path, kept)
      sent.add(kept)
      let ingested = db.ingest(one, artifact.path, dir, bench = bench, now = realNow)
      checkpoint ingested.detail
      check ingested.refusal == ""
    check store.ackExport(exported.lastSeq, false, "", 0, realNow) == ""
    let reasons = db.reasonsOf()
    checkpoint $reasons
    check reasons.getOrDefault("r-good") == "attested"
    check reasons.getOrDefault("r-host") == "wrong-audience"
    check reasons.getOrDefault("r-sig") == "bad-signature"
    check reasons.getOrDefault("r-kid") == "unknown-key"
    check reasons.getOrDefault("r-owner") == "wrong-owner"
    check reasons.getOrDefault("r-sha") == "claims-mismatch"
    check reasons.getOrDefault("r-hosted") == "not-self-hosted"
    check reasons.getOrDefault("r-late") == "late"
    check reasons.getOrDefault("r-none") == "no-token"
    check reasons.getOrDefault("r-mode") == "attested"
    check reasons.getOrDefault("r-issuer") == "wrong-issuer"
    check reasons.getOrDefault("r-repo") == "claims-mismatch"
    check reasons.getOrDefault("p-1") == "no-token"
    check db.count("benchmark_results") == "13"
    check db.execute("SELECT arrayStringConcat(arraySort(groupArray(" &
      "record_id || ':' || toString(attested_push))), ',') FROM " &
      "benchmark_attestations FINAL").strip() == "r-good:1,r-mode:1"

    # Sent again: nothing changes, and r-good is no replay of itself.
    for path in sent:
      check db.ingest(one, path, dir, bench = bench, now = realNow).refusal == ""
    check db.reasonsOf() == reasons
    check db.execute("SELECT count() FROM benchmark_attestations FINAL").
      strip() == "2"

    # The host dropped the tokens once acknowledged; a backfill sends the
    # records again without them. What the hub decided stands.
    check store.backfillJournal(0).ok
    let again = store.exportSince(FleetOwners(shareOwners: @["ci-runner-*"]),
      0, dir / "spool", realNow)
    require again.ok
    for artifact in again.artifacts:
      check scalar(artifact.path, "select count(*) from benchmark_records " &
        "where oidc_jwt is not null;") == "0"
      check db.ingest(one, artifact.path, dir, bench = bench,
        now = realNow).refusal == ""
    check store.ackExport(again.lastSeq, false, "", 0, realNow) == ""
    check db.reasonsOf() == reasons

    # Without openssl the hub cannot decide a token: the artifact is
    # refused as the hub's own failure, sent again, and decided then.
    put("r-later", Service, sign(dir, key, "k1", claims(at, "j13").with(
      "run_id", %"1003")), "j13")
    let later = store.exportSince(FleetOwners(shareOwners: @["ci-runner-*"]),
      0, dir / "spool", realNow)
    require later.ok and later.artifacts.len == 1
    let savedPath = getEnv("PATH")
    createDir(dir / "bin")
    createSymlink(findExe("curl"), dir / "bin" / "curl")
    putEnv("PATH", dir / "bin")
    let refused = db.ingest(one, later.artifacts[0].path, dir, bench = bench,
      now = realNow)
    putEnv("PATH", savedPath)
    check refused.refusal == internalFailure
    check db.reasonsOf().getOrDefault("r-later") == ""
    check db.ingest(one, later.artifacts[0].path, dir, bench = bench,
      now = realNow).refusal == ""
    check store.ackExport(later.lastSeq, false, "", 0, realNow) == ""
    check db.reasonsOf().getOrDefault("r-later") == "attested"

    # GitHub publishes a new key; a token signed with it attests once the
    # hub fetches it, which the unknown kid causes.
    let rotated = newKey(dir, "k2")
    writeJwks(dir / "jwks.json", [("k1", key), ("k2", rotated)])
    put("r-rotated", Service, sign(dir, rotated, "k2", claims(at, "j9").with(
      "run_id", %"1002")), "j9")
    # The good token again, under another jti in the store: the hub reads
    # the token's own jti, which r-good was attested with.
    put("r-replay", Service, sign(dir, key, "k1", claims(at, "j1")), "j1b")
    exported = store.exportSince(FleetOwners(shareOwners: @["ci-runner-*"]),
      0, dir / "spool", realNow)
    require exported.ok
    for artifact in exported.artifacts:
      check db.ingest(one, artifact.path, dir, bench = bench,
        now = realNow + 120_000).refusal == ""
    check store.ackExport(exported.lastSeq, false, "", 0, realNow) == ""
    check db.reasonsOf().getOrDefault("r-rotated") == "attested"
    check db.reasonsOf().getOrDefault("r-replay") == "replayed"
    check db.execute("SELECT count() FROM oidc_keys FINAL").strip() == "2"

    # The person opts out: their record leaves the hub, and the artifact
    # that carried it, sent again, brings it back to nothing.
    check store.setShareConsent(Person, false, realNow).erasurePending
    exported = store.exportSince(FleetOwners(shareOwners: @["ci-runner-*"]),
      0, dir / "spool", realNow)
    require exported.ok
    for artifact in exported.artifacts:
      check db.ingest(one, artifact.path, dir, bench = bench, now = realNow).refusal == ""
    check db.execute("SELECT count() FROM benchmark_records WHERE " &
      "owner_uid = " & $Person).strip() == "0"
    check db.execute("SELECT count() FROM benchmark_results WHERE " &
      "record_id = 'p-1'").strip() == "0"
    for path in sent:
      check db.ingest(one, path, dir, bench = bench, now = realNow).refusal == ""
    check db.execute("SELECT count() FROM benchmark_records WHERE " &
      "owner_uid = " & $Person).strip() == "0"
    check db.execute("SELECT max(rows_erased_on_arrival[" &
      "'benchmark_records']) FROM ingest_batches").strip() == "1"
    check db.execute("SELECT count() FROM benchmark_records FINAL").strip() ==
      "15"

    # The operator approves host one in the class its hardware projects to.
    var description = ""
    let class = db.benchClassOf(hw, description)
    check class.len == 32
    check "x86_64|cpu|4|8|17GiB|nvme|bare-metal|local" == description
    check db.approveBenchHost("one", hw, Now, description) == class
    check db.benchHostsText().startsWith("one\t" & class)
    db.revokeBenchHost("one", class, Now + 1)
    check db.benchHostsText().strip() == ""
