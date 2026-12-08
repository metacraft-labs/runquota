## What `runquota-hubd` answers to what a host sends: the wire contract of
## Fleet-Store § The hub's ingest, and the hub's metrics (§ Grafana
## dashboards).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * An accepted artifact answers 200 with its rows per table, is recorded
##   with those rows and its `unshipped_pruned` counters, and shows in
##   `/metrics`; the resend inserts nothing. THE POSITIVE CONTROL.
## * No token, an unknown one, another scheme: 401, nothing recorded,
##   counted with no host. Mutation: authentication skipped.
## * Over the compressed limit, and over the decompressed one: 413,
##   recorded. Mutations: either limit removed.
## * Another content type, an unreadable counters header, a body that is not
##   one zstd frame: 422 `refused-malformed`, recorded. Mutations: each check
##   removed.
## * A foreign host id: 422 with the reason; over the allowance: 429.
##   Mutation: the status map flattened to 422.
## * ClickHouse unreachable: 503 `failed`. Mutation: a failure answered as a
##   refusal.
## * `/v1/formats` names the format and every version the hub reads.
##
## NO MOCKS: a real ClickHouse server, artifacts written by the observation
## store's own export, the zstd library the hub links.

import std/[json, os, strutils, tempfiles, unittest]

import runquota_core/[sha256, sqlite_inproc]
import runquota_observation_store
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture]

const Now = 20_000'i64 * 86_400_000 + 3_600_000

proc fixedNow(): int64 {.gcsafe.} = Now

suite "the hub's HTTP surface":
  var ch: ClickHouseFixture
  var dir = ""
  var databases = 0
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_service_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc freshService(tokens: var seq[string]): HubService =
    ## An empty fleet store in its own database, with hosts `one`
    ## (`host-one`), `two` (`host-two`) and `tiny` (an allowance of 1 byte).
    inc databases
    let name = "fleet_" & $databases
    doAssert createFleetSchema(ch.client, name) == ""
    var db = ch.client
    db.database = name
    tokens = @[db.addHost("one", "host-one", Now),
      db.addHost("two", "host-two", Now),
      db.addHost("tiny", "host-tiny", Now, dailyAllowanceBytes = 1)]
    result = newHubService(db, dir / ("scratch-" & name))
    result.now = fixedNow

  proc outcomes(service: HubService): string =
    service.ch.execute("SELECT fleet_name, outcome FROM ingest_batches " &
      "ORDER BY received_at_unix_millis, outcome FORMAT TSV").strip()

  proc post(service: var HubService; token, body: string;
            pruned = ""): HubResponse =
    result = service.handleIngest("Bearer " & token, "application/zstd",
      pruned, body)
    checkpoint $result.status & " " & result.body

  test "an accepted artifact: 200, its rows, recorded, in the metrics":
    var tokens: seq[string]
    var service = freshService(tokens)
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let body = compressZstd(readFile(a))
    let r = service.post(tokens[0], body,
      "executions=3, runs=1, ext_unknown=2, ext_other=3")
    check r.status == 200
    check r.contentType == "application/json"
    let answer = parseJson(r.body)
    check answer["outcome"].getStr == "accepted"
    check answer["digest"].getStr.startsWith("sha256:")
    check answer["tables"]["executions"]["inserted"].getInt == 4
    check answer["tables"]["executions"]["skipped"].getInt == 0
    check service.ch.execute("SELECT rows_inserted['executions'], " &
      "unshipped_pruned['executions'], unshipped_pruned['runs'], " &
      "unshipped_pruned['carried_extension_rows'], " &
      "length(mapKeys(unshipped_pruned)) FROM ingest_batches FORMAT TSV").
      strip() == "4\t3\t1\t5\t3"
    let metrics = service.handleMetrics().body
    check "runquota_hub_ingest_batches_total{host=\"one\"," &
      "outcome=\"accepted\"} 1" in metrics
    check "runquota_hub_rows_inserted_total{host=\"one\"," &
      "table=\"executions\"} 4" in metrics
    check "runquota_hub_unshipped_pruned_total{host=\"one\"," &
      "table=\"executions\"} 3" in metrics
    check "runquota_hub_last_ingest_timestamp_seconds{host=\"one\"} " &
      $(float(Now) / 1000.0) in metrics
    check "runquota_hub_ingest_seconds_count 1" in metrics

    let again = service.post(tokens[0], body)
    check again.status == 200
    check parseJson(again.body)["tables"]["executions"]["inserted"].getInt ==
      0
    check parseJson(again.body)["tables"]["executions"]["skipped"].getInt == 4
    check service.outcomes() == "one\taccepted\none\taccepted"

  test "no token, an unknown one, another scheme: 401, nothing recorded":
    var tokens: seq[string]
    var service = freshService(tokens)
    let body = compressZstd("anything")
    let wrong = tokens[0][0 ..< ^1] & (if tokens[0][^1] == '0': "1" else: "0")
    for authorization in ["", "Bearer ", "Bearer " & wrong,
                          "Basic " & tokens[0], tokens[0]]:
      checkpoint authorization
      let r = service.handleIngest(authorization, "application/zstd", "",
        body)
      check r.status == 401
      check parseJson(r.body)["outcome"].getStr == "refused-unauthenticated"
    check service.outcomes() == ""
    check "runquota_hub_ingest_batches_total{host=\"\"," &
      "outcome=\"refused-unauthenticated\"} 5" in service.handleMetrics().body

  test "over either size limit: 413, recorded":
    var tokens: seq[string]
    var service = freshService(tokens)
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let body = compressZstd(readFile(a))
    service.maxCompressedBytes = body.len - 1
    let compressed = service.post(tokens[0], body)
    check compressed.status == 413
    check parseJson(compressed.body)["outcome"].getStr == "refused-too-large"
    service.maxCompressedBytes = maxCompressedBytes
    service.maxArtifactBytes = getFileSize(a) - 1
    let decompressed = service.post(tokens[0], body)
    check decompressed.status == 413
    check parseJson(decompressed.body)["outcome"].getStr ==
      "refused-too-large"
    check service.outcomes() ==
      "one\trefused-too-large\none\trefused-too-large"
    check service.ch.execute("SELECT max(artifact_bytes) FROM " &
      "ingest_batches").strip() == $(getFileSize(a) - 1)
    check service.ch.execute("SELECT count() FROM executions").strip() == "0"

  test "another content type, bad counters, not a frame: 422 malformed":
    var tokens: seq[string]
    var service = freshService(tokens)
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let body = compressZstd(readFile(a))
    for (name, contentType, pruned, payload) in [
        ("content type", "application/octet-stream", "", body),
        ("counters", "application/zstd", "executions=-1", body),
        ("counters twice", "application/zstd", "runs=1,runs=2", body),
        ("counters name", "application/zstd", "runs;drop=1", body),
        ("counters table", "application/zstd", "no_such_table=1", body),
        ("not a frame", "application/zstd", "", readFile(a))]:
      checkpoint name
      let r = service.handleIngest("Bearer " & tokens[0], contentType,
        pruned, payload)
      check r.status == 422
      check parseJson(r.body)["outcome"].getStr == "refused-malformed"
    check service.ch.execute("SELECT count() FROM ingest_batches WHERE " &
      "outcome = 'refused-malformed'").strip() == "6"
    check service.ch.execute("SELECT count() FROM executions").strip() == "0"
    # The charset parameter and the header's case do not matter.
    check service.handleIngest("bearer " & tokens[0],
      "Application/Zstd; charset=binary", "", body).status == 200

  test "a foreign host: 422 with its reason; over the allowance: 429":
    var tokens: seq[string]
    var service = freshService(tokens)
    let a = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let body = compressZstd(readFile(a))
    let foreign = service.post(tokens[1], body)
    check foreign.status == 422
    let answer = parseJson(foreign.body)
    check answer["outcome"].getStr == "refused-foreign-host"
    check answer["digest"].getStr == "sha256:" & sha256Hex(readFile(a))
    let quota = service.post(tokens[2], body)
    check quota.status == 429
    check parseJson(quota.body)["outcome"].getStr == "refused-host-quota"
    check service.outcomes() ==
      "two\trefused-foreign-host\ntiny\trefused-host-quota"
    let metrics = service.handleMetrics().body
    check "runquota_hub_ingest_batches_total{host=\"two\"," &
      "outcome=\"refused-foreign-host\"} 1" in metrics

  test "ClickHouse unreachable: 503 failed":
    var tokens: seq[string]
    var service = freshService(tokens)
    service.ch.endpoint = "http://127.0.0.1:1"
    let r = service.post(tokens[0], compressZstd("anything"))
    check r.status == 503
    check parseJson(r.body)["outcome"].getStr == "failed"

  test "/v1/formats names every version the hub reads":
    let r = handleFormats()
    check r.status == 200
    let answer = parseJson(r.body)
    check answer["artifact_format"].getStr == "runquota.fleet-artifact.v1"
    var versions: seq[int64] = @[]
    for v in answer["versions"]:
      versions.add(v.getBiggestInt)
    check versions[0] == minimumArtifactVersion
    check versions[^1] == spineSchemaVersion
    check versions.len == int(spineSchemaVersion - minimumArtifactVersion + 1)
