## The hub's benchmark reads, `GET /v1/bench/baseline` and
## `GET /v1/bench/history` (docs/database.md, "Benchmark records"), over
## records a real store exported and the hub attested.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A baseline reads only a host the operator approved in the class the
##   caller's hardware projects to: before the approval it is empty, after
##   it holds the suite's records. Mutation: the approval join dropped.
## * It reads attested mainline pushes only: a run of the mainline ref that
##   was not a push, a push to another branch, a push to the mainline from
##   a workflow the repository's allow-list does not name, and one whose
##   job is defined by an allowed workflow but whose run was started by
##   another (a caller that is not on the list) are left out. Mutations:
##   the event, the ref, the workflow or the caller condition dropped.
## * A repository is registered only with a workflow allow-list: an empty
##   one is refused. Mutation: the registration check dropped.
## * The first attempt of a commit counts, not a re-run; the newest `runs`
##   commits by the push's `iat`; per metric the median. Mutation: the
##   re-run allowed to displace the first attempt.
## * History lists the class's records, re-runs included, newest first.
## * An OIDC read token reads its own repository: refused when it has
##   expired, carries the attest audience, belongs to another organisation,
##   names an unregistered repository, or comes with a `repository`
##   parameter. A reader token reads the repository it names, and must
##   name one. Mutation: the read token's expiry not checked.
##
## NO MOCKS: the host library writes and exports the store; a real
## ClickHouse; the real `curl` and `openssl` (`bench_tokens`).

import std/[json, options, os, strutils, tempfiles, times, unittest]

import runquota_core/jwt
import runquota_core/sqlite_inproc
import runquota_fleet_hub
import runquota_observation_store
import support/[bench_tokens, clickhouse_fixture, hub_fixture]

const
  Host = "host-one"
  Service = 2001'i64
  Owner = 42'i64
  RepoId = 777'i64
  Remote = "github.com/o/bench-repo"
  Suite = TaskIdentity(canonicalRemote: Remote, kind: "bench",
    name: "throughput")

proc hardware(): HardwareProfile =
  HardwareProfile(cpuModel: "cpu", physicalCores: 4, logicalCores: 8,
    ramBytes: 16'i64 shl 30, swapBytes: 0, diskClass: dcNvme,
    fsType: "ext4", arch: "x86_64", os: "linux", osVersion: "6",
    kernelVersion: "6.1", virtualization: "bare-metal",
    cpuShareGroup: "local")

suite "benchmark reads at the hub":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_bench_reads_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  test "baseline and history: approved class, mainline pushes, first attempts":
    let (db, one, _) = freshHub(ch.client)
    let key = newKey(dir, "k1")
    writeJwks(dir / "jwks.json", [("k1", key)])
    let bench = BenchSettings(githubOwnerId: Owner,
      jwksUrl: "file://" & dir / "jwks.json")
    # No workflow allow-list: refused, since an empty list would admit any
    # workflow's push.
    check "workflow" in db.addBenchRepository(RepoId,
      "https://github.com/o/bench-repo", @["refs/heads/dev"], @[], Now)
    check db.addBenchRepository(RepoId, "https://github.com/o/bench-repo",
      @["refs/heads/dev"], @["w"], Now) == ""
    let store = openObservationStore(dir / "store.sqlite")
    require store.captureEnabled
    require store.ensureHostRow(Host, "boot")
    let hw = store.ensureHostHardware(Host, hardware())
    require store.recordUser(Service, pkUid, $Service, some("ci-runner-1"), 1)
    require store.setJournalHost(Host)
    let realNow = int64(epochTime() * 1000)
    let t0 = realNow - 600_000
    var n = 0
    proc put(sha: string; at: int64; value: float64; attempt = 1;
             event = "push"; refName = "refs/heads/dev"; workflow = "w";
             caller = "") =
      inc n
      let claims = %*{"iss": githubIssuer, "aud": attestAudience(Host),
        "repository_owner_id": $Owner, "repository_id": $RepoId,
        "repository": "o/bench-repo", "sha": sha, "ref": refName,
        "event_name": event, "runner_environment": "self-hosted",
        "run_id": $(1000 + n), "run_attempt": $attempt, "jti": "j" & $n,
        "workflow_ref": (if caller.len > 0: caller else: workflow),
        "job_workflow_ref": workflow,
        "iat": at div 1000, "exp": at div 1000 + 300}
      let token = sign(dir, key, "k1", claims)
      doAssert store.recordBenchmark(BenchmarkRecord(recordId: "r" & $n,
        hostId: Host, hardwareId: hw, ownerUid: Service, task: Suite,
        gitCommit: some(sha), gitRef: some(refName), mode: bmMeasure,
        recordedAtUnixMillis: at, oidcJwt: some(token),
        oidcJti: some("j" & $n)), [BenchmarkResult(metric: "wall",
        unit: "ms", value: value, direction: bdSmaller, samples: 5,
        shape: "unimodal")]) == ""
    put("c1", t0, 10.0)
    put("c2", t0 + 1000, 20.0)
    put("c3", t0 + 2000, 30.0)
    put("c4", t0 + 3000, 40.0)
    # A re-run of c4: were it to displace the first attempt, the median of
    # the newest three would be 25, not 30.
    put("c4", t0 + 4000, 25.0, attempt = 2)
    # Not a push, on the mainline ref: only the event condition leaves it
    # out (a pull request's run carries its own merge ref as well).
    put("c5", t0 + 5000, 5000.0, event = "workflow_dispatch")
    put("c6", t0 + 6000, 6000.0, refName = "refs/heads/feature")
    # A push to the mainline from a workflow the allow-list does not name.
    put("c7", t0 + 7000, 7000.0, workflow = "other")
    # The allowed workflow's job, called from a workflow the list does not
    # name: job_workflow_ref passes, workflow_ref does not.
    put("c8", t0 + 8000, 8000.0, caller = "other")
    let exported = store.exportSince(FleetOwners(shareOwners:
      @["ci-runner-*"]), 0, dir / "spool", realNow)
    require exported.ok
    for artifact in exported.artifacts:
      check db.ingest(one, artifact.path, dir, bench = bench,
        now = realNow).refusal == ""

    let read = sign(dir, key, "k1", %*{"iss": githubIssuer,
      "aud": readAudience, "repository_owner_id": $Owner,
      "repository_id": $RepoId, "exp": realNow div 1000 + 300})
    proc get(route, query, token: string): ReadOutcome =
      db.handleBenchRead(route, query, "Bearer " & token, bench, realNow)
    let baselineQuery = "suite=throughput&hardware=" & hw & "&runs=3"

    # Not approved yet: nothing is a baseline.
    var answer = get(baselineRoute, baselineQuery, read)
    checkpoint answer.detail & answer.failure
    check answer.status == 200
    check parseJson(answer.body){"metrics"}.len == 0

    var description = ""
    let class = db.approveBenchHost("one", hw, Now, description)
    require class.len == 32
    answer = get(baselineRoute, baselineQuery, read)
    checkpoint answer.body & answer.failure
    check answer.status == 200
    let doc = parseJson(answer.body)
    check doc{"class"}.getStr == class
    let wall = doc{"metrics"}[0]
    check wall{"metric"}.getStr == "wall"
    check wall{"direction"}.getStr == "smaller"
    check wall{"count"}.getInt == 3
    check wall{"median"}.getFloat == 30.0
    check wall{"commits"} == %*["c4", "c3", "c2"]

    answer = get(historyRoute, "suite=throughput", read)
    checkpoint answer.body & answer.failure
    check answer.status == 200
    let history = parseJson(answer.body){"classes"}
    check history.len == 1
    var shas: seq[string] = @[]
    for r in history[0]{"records"}.getElems():
      shas.add(r{"sha"}.getStr & "/" & $r{"attempt"}.getInt)
    check shas == @["c4/2", "c4/1", "c3/1", "c2/1", "c1/1"]

    # Who reads.
    let expired = sign(dir, key, "k1", %*{"iss": githubIssuer,
      "aud": readAudience, "repository_owner_id": $Owner,
      "repository_id": $RepoId, "exp": realNow div 1000 - 5})
    check get(baselineRoute, baselineQuery, expired).status == 401
    let attest = sign(dir, key, "k1", %*{"iss": githubIssuer,
      "aud": attestAudience(Host), "repository_owner_id": $Owner,
      "repository_id": $RepoId, "exp": realNow div 1000 + 300})
    check get(baselineRoute, baselineQuery, attest).status == 401
    let foreign = sign(dir, key, "k1", %*{"iss": githubIssuer,
      "aud": readAudience, "repository_owner_id": "43",
      "repository_id": $RepoId, "exp": realNow div 1000 + 300})
    check get(baselineRoute, baselineQuery, foreign).status == 401
    let unregistered = sign(dir, key, "k1", %*{"iss": githubIssuer,
      "aud": readAudience, "repository_owner_id": $Owner,
      "repository_id": "999", "exp": realNow div 1000 + 300})
    check get(baselineRoute, baselineQuery, unregistered).status == 403
    check get(baselineRoute, baselineQuery & "&repository=" & Remote,
      read).status == 400
    let reader = db.addReader("alice", Now)
    check get(baselineRoute, baselineQuery, reader).status == 400
    answer = get(baselineRoute, baselineQuery & "&repository=" & Remote,
      reader)
    check answer.status == 200
    check parseJson(answer.body){"metrics"}[0]{"median"}.getFloat == 30.0
    # Parameters: one of each, in range.
    check get(baselineRoute, "suite=throughput", read).status == 400
    check get(baselineRoute, baselineQuery & "&runs=2", read).status == 400
    check get(baselineRoute, baselineQuery & "&suite=x", read).status == 400
    check get(historyRoute, "suite=throughput&runs=3", read).status == 400
