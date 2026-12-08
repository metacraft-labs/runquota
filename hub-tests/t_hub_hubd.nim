## `runquota-hubd` as an operator and a host meet it: its commands, and its
## HTTP server answering the wire contract (Fleet-Store § The hub's ingest).
## `t_hub_service` covers every outcome of an ingest; this test covers what
## the binary adds: the commands, the routes, the headers reaching the
## handler, and a rebind (FS-9).
##
## WHAT IS GUARDED.
##
## * `schema`, `hosts add` (a token on stdout, nothing else), `hosts list`.
## * An artifact POSTed with its token and counters header: 200 and its
##   rows; the counters reach `ingest_batches`. THE POSITIVE CONTROL.
## * No token: 401. A route that does not exist: 404; the wrong method: 405.
##   `/v1/formats` and `/metrics` answer.
## * `hosts rebind`: the old host id's artifact is now `refused-foreign-host`
##   and the new one's is accepted.
## * A usage error exits 2 and prints the usage.
##
## NO MOCKS: the built binary (`build/bin/runquota-hubd`, built by
## `run_tests.sh` from apps/hub-entrypoints.txt), a real ClickHouse server,
## real HTTP over loopback, artifacts from the observation store's export.

import std/[httpclient, json, os, osproc, streams, strutils, tempfiles,
  unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture]

const hubd = currentSourcePath().parentDir.parentDir / "build" / "bin" /
  "runquota-hubd"

suite "runquota-hubd":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hubd_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  test "its commands, its server, and a rebind":
    check fileExists(hubd)
    writeFile(dir / "password", ch.client.password & "\n")
    let connection = @["--clickhouse", ch.client.endpoint,
      "--clickhouse-user", ch.client.user,
      "--clickhouse-password-file", dir / "password",
      "--database", "fleet"]
    proc run(words: seq[string]): (string, int) =
      let p = startProcess(hubd, args = words & connection,
        options = {poStdErrToStdOut})
      let output = p.outputStream.readAll()
      result = (output, p.waitForExit())
      p.close()
      checkpoint words.join(" ") & ": " & output

    check run(@["schema"])[1] == 0
    let (added, addedCode) = run(@["hosts", "add", "one", "--host-id",
      "host-one", "--role", "ci"])
    check addedCode == 0
    let token = added.strip()
    check token.startsWith("rqfh_")
    check token.splitLines().len == 1
    check run(@["hosts", "list"])[0].strip() == "one\thost-one\t\t" &
      $defaultDailyAllowanceBytes & "\tci"

    let (usage, usageCode) = run(@["hosts", "add", "one"])
    check usageCode == 2
    check "usage:" in usage

    let server = startProcess(hubd, args = @["serve", "--listen",
      "127.0.0.1:0", "--scratch", dir / "scratch"] & connection)
    defer:
      server.terminate()
      discard server.waitForExit()
      server.close()
    let ready = server.outputStream.readLine()
    checkpoint ready
    check ready.startsWith("listening on 127.0.0.1:")
    let base = "http://" & ready["listening on ".len .. ^1]

    let client = newHttpClient(timeout = 120_000)
    defer: client.close()
    proc post(token: string; body: string; pruned = ""): Response =
      client.headers = newHttpHeaders({"Content-Type": "application/zstd"})
      if token.len > 0:
        client.headers["Authorization"] = "Bearer " & token
      if pruned.len > 0:
        client.headers[prunedHeaderName] = pruned
      result = client.request(base & "/v1/ingest", httpMethod = HttpPost,
        body = body)
      checkpoint $result.code & " " & result.body

    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let accepted = post(token, compressZstd(readFile(a)), "executions=2")
    check accepted.code == Http200
    check accepted.headers["Content-Type"] == "application/json"
    check parseJson(accepted.body)["tables"]["executions"]["inserted"].
      getInt == 4
    var db = ch.client
    db.database = "fleet"
    check db.execute("SELECT unshipped_pruned['executions'] FROM " &
      "ingest_batches FORMAT TSV").strip() == "2"

    check post("", compressZstd(readFile(a))).code == Http401
    check client.request(base & "/v1/nothing").code == Http404
    check client.request(base & "/v1/ingest", httpMethod = HttpGet).code ==
      Http405
    check client.request(base & "/v1/formats", httpMethod = HttpPost).code ==
      Http405
    let formats = client.request(base & "/v1/formats")
    check formats.code == Http200
    check parseJson(formats.body)["artifact_format"].getStr ==
      "runquota.fleet-artifact.v1"
    let metrics = client.request(base & "/metrics")
    check metrics.code == Http200
    check "runquota_hub_ingest_batches_total{host=\"one\"," &
      "outcome=\"accepted\"} 1" in metrics.body

    # A reinstalled host: its new id is accepted, its old one no longer.
    check run(@["hosts", "rebind", "one", "--host-id", "host-one-b"])[1] == 0
    check run(@["hosts", "list"])[0].strip() == "one\thost-one-b\thost-one\t" &
      $defaultDailyAllowanceBytes & "\tci"
    let b = buildArtifacts(dir / "b", defaultSpec("host-one-b"))[0]
    check post(token, compressZstd(readFile(b))).code == Http200
    let old = post(token, compressZstd(readFile(a)))
    check old.code == Http422
    check parseJson(old.body)["outcome"].getStr == "refused-foreign-host"
