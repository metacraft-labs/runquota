## The hub's read API: its routes, its parameters, how it builds its
## queries, and how it groups (Fleet-Store § The read API).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * `top` and `export` answer two hosts' shipped rows, per host and
##   hardware: two hosts on identical hardware are two groups. THE POSITIVE
##   CONTROL. Mutation: `top` grouped without `host_id`.
## * The routes are a closed vocabulary: any other path is `404
##   refused-route`, a listed path with another method `405`. Mutation: a
##   prefix match on `/v1/stats/`.
## * Every parameter outside the list, repeated, or not of its type is
##   `400 refused-parameter`, naming the parameter and never echoing its
##   value. Mutations: an unknown parameter ignored; the limit clamped.
## * A stats key shaped like SQL (`x') OR 1=1 --`) matches nothing and
##   breaks nothing. Mutation: a value spliced into the statement.
## * No request value reaches `system.query_log`: the key, the repository,
##   the hardware id and the host filter are searched for in every statement
##   logged since the reads began.
##   Mutation: values sent as typed `{name:Type}` parameters.
## * The filters: `host` (by fleet name), `hardware`, `repository`, `key`
##   and `limit` each narrow the answer as named.
## * Pooling is by name and says what it pooled: `pool=hosts` combines the
##   two hosts on one hardware identity and lists both, `pool=all` one
##   figure per key; the pooled figures are the sums of the unpooled ones.
##
## NO MOCKS: a real ClickHouse server, the hub's own route handler, artifacts
## from the observation store's export ingested by the hub's own ingest.

import std/[json, os, sequtils, strutils, tables, tempfiles, unittest, uri]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import runquota_fleet_hub/hubd
import support/[artifacts, clickhouse_fixture]

const Now = 20_000'i64 * 86_400_000 + 3_600_000

suite "the hub's read API":
  var ch: ClickHouseFixture
  var dir = ""
  var db: ClickHouse
  var service: HubService
  var reader = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_read_", "")
    doAssert createFleetSchema(ch.client, "fleet") == ""
    db = ch.client
    db.database = "fleet"
    discard db.addHost("one", "host-one", Now)
    discard db.addHost("two", "host-two", Now)
    reader = db.addReader("reader", Now)
    for host in db.loadRegistry().hosts:
      let artifact = buildArtifacts(dir / host.hostId,
        defaultSpec(host.hostId))[0]
      let scratch = createTempDir("scratch_", "", dir)
      let r = db.ingestArtifact(host, artifact, scratch, Now)
      doAssert r.refusal == "", r.refusal & " " & r.detail
    service = newHubService(db, dir / "scratch")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc call(httpMethod, path: string; params: seq[(string, string)] = @[];
            token = ""): HubResponse =
    let bearer = if token.len > 0: token else: reader
    result = service.route(HubRequest(httpMethod: httpMethod, path: path,
      query: encodeQuery(params),
      headers: {"authorization": "Bearer " & bearer}.toTable))
    checkpoint httpMethod & " " & path & "?" & encodeQuery(params) & " -> " &
      $result.status & " " & result.body[0 ..< min(300, result.body.len)]

  proc shippedKey(n: int): string =
    ## The n-th stats key as shipped: the export may have redacted it, so
    ## the filters are asked about the values the hub holds.
    var keys: seq[string] = @[]
    for line in db.execute("SELECT DISTINCT command_stats_id FROM " &
        "key_daily ORDER BY command_stats_id FORMAT TSVRaw").splitLines():
      if line.len > 0: keys.add(line)
    keys[n]

  proc shippedRepository(): string =
    db.execute("SELECT DISTINCT repository FROM v_tasks FORMAT TSVRaw").strip()

  proc read(path: string; params: seq[(string, string)] = @[]): JsonNode =
    let r = call("GET", path, params)
    if r.status != 200:
      # What failed, which the HTTP body never carries.
      checkpoint db.handleRead(path, encodeQuery(params),
        "Bearer " & reader).failure
    doAssert r.status == 200, r.body
    parseJson(r.body)

  test "per host and hardware: two hosts on one hardware are two groups":
    let top = read("/v1/stats/top")
    var groups = initTable[(string, string), int]()
    for entry in top["rankings"]:
      groups.mgetOrPut((entry["profile"]["hostId"].getStr,
        entry["profile"]["profileId"].getStr), 0) += 1
    check groups.len == 2
    let hardware = toSeq(groups.keys).mapIt(it[1])
    check hardware[0] == hardware[1]
    check hardware[0].len > 0
    for entry in top["rankings"]:
      check entry["profile"]["cpuModel"].getStr == "cpu-model"
      check entry["profile"]["logicalCores"].getInt == 8
    check top["hosts"]["host-one"].getStr == "one"
    check top["hosts"]["host-two"].getStr == "two"
    check top["pooled"].getBool == false
    let exported = read("/v1/stats/export")
    check exported["extensionRows"].len == 8
    for row in exported["extensionRows"]:
      let fields = parseJson(row["values"][0].getStr)
      check fields["host_id"].getStr in ["host-one", "host-two"]
      check fields.hasKey("run_git_commit")

  test "the routes are a closed vocabulary":
    for path in ["/v1/stats", "/v1/stats/", "/v1/stats/topx",
                 "/v1/stats/top/", "/v1/stats/summary", "/v1/stats/../ingest",
                 "/"]:
      let r = call("GET", path)
      check r.status == 404
      check r.body.strip() == "refused-route"
    check call("POST", "/v1/stats/top").status == 405
    check call("GET", "/v1/ingest").status == 405

  test "parameters outside the list, repeated, or mistyped are refused":
    const secret = "SECRETVALUE"
    for (path, params, named) in [
        ("/v1/stats/top", @[("keys", secret)], "keys"),
        ("/v1/stats/top", @[("key", "a"), ("key", secret)], "key"),
        ("/v1/stats/top", @[("limit", "0")], "limit"),
        ("/v1/stats/top", @[("limit", "601")], "limit"),
        ("/v1/stats/top", @[("limit", "01")], "limit"),
        ("/v1/stats/top", @[("limit", secret)], "limit"),
        ("/v1/stats/top", @[("pool", secret)], "pool"),
        ("/v1/stats/export", @[("pool", "all")], "pool"),
        ("/v1/stats/top", @[("host", "not a name " & secret)], "host"),
        ("/v1/stats/top", @[("hardware", "a"), ("hardware", "b")],
          "hardware"),
        ("/v1/stats/export", @[("repository", "")], "repository"),
        ("/v1/stats/top", @[("limit", "1"), ("limit", "2")], "limit"),
        ("/v1/stats/top", @[("pool", "all"), ("pool", "all")], "pool"),
        ("/v1/stats/export", @[("repository", "a"), ("repository", "b")],
          "repository")]:
      let r = call("GET", path, params)
      check r.status == 400
      let answer = parseJson(r.body)
      check answer["outcome"].getStr == "refused-parameter"
      check named in answer["detail"].getStr
      check secret notin r.body

  test "a key shaped like SQL matches nothing and breaks nothing":
    for key in ["x') OR 1=1 --", "key-0' OR '1'='1", "key-0\\", "\0key"]:
      let top = read("/v1/stats/top", @[("key", key)])
      check top["rankings"].len == 0
      let exported = read("/v1/stats/export", @[("key", key)])
      check exported["extensionRows"].len == 0

  test "no request value reaches system.query_log":
    let key = shippedKey(0)
    let repository = shippedRepository()
    check repository.len > 0
    let hardware = read("/v1/stats/top", @[("key", key)])["rankings"][0][
      "profile"]["profileId"].getStr
    check hardware.len > 0
    # Everything logged from here on is the reads'.
    let since = db.execute("SELECT now64(6)").strip()
    sleep(10)
    check read("/v1/stats/top", @[("key", key), ("hardware", hardware),
      ("repository", repository), ("host", "one")])["rankings"].len == 1
    check read("/v1/stats/export", @[("key", key), ("hardware", hardware),
      ("repository", repository), ("host", "one")])["extensionRows"].len == 2
    discard db.execute("SYSTEM FLUSH LOGS")
    let logged = db.execute("SELECT query FROM system.query_log WHERE " &
      "query_start_time_microseconds > toDateTime64('" & since & "', 6) " &
      "FORMAT TSVRaw")
    check "FROM key_daily" in logged
    check "v_execution_export" in logged
    check "v_fleet_names" in logged
    check key notin logged
    check repository notin logged
    check hardware notin logged
    check "'one'" notin logged

  test "each filter narrows the answer as named":
    let hosts = read("/v1/stats/export", @[("host", "one")])
    check hosts["extensionRows"].len == 4
    for row in hosts["extensionRows"]:
      check row["hostId"].getStr == "host-one"
    check read("/v1/stats/top", @[("host", "nobody")])["rankings"].len == 0
    check read("/v1/stats/export", @[("host", "one"), ("host", "two")])[
      "extensionRows"].len == 8
    let hardware = read("/v1/stats/top")["rankings"][0]["profile"][
      "profileId"].getStr
    check read("/v1/stats/export", @[("hardware", hardware)])[
      "extensionRows"].len == 8
    check read("/v1/stats/export", @[("hardware", "hw-none")])[
      "extensionRows"].len == 0
    check read("/v1/stats/top", @[("repository", "github.com/o/other")])[
      "rankings"].len == 0
    let keyed = read("/v1/stats/top", @[("key", shippedKey(1))])
    check keyed["rankings"].len == 2
    for entry in keyed["rankings"]:
      check entry["statsKey"].getStr == shippedKey(1)
    check read("/v1/stats/top", @[("repository", shippedRepository())])[
      "rankings"].len == 4
    check read("/v1/stats/top", @[("limit", "1")])["rankings"].len == 1
    check read("/v1/stats/export", @[("limit", "3")])[
      "extensionRows"].len == 3

  test "pooling is by name and says what it pooled":
    let key = shippedKey(0)
    let unpooled = read("/v1/stats/top", @[("key", key)])
    check unpooled["rankings"].len == 2
    var count, total, longest = 0
    for entry in unpooled["rankings"]:
      count += entry["sampleCount"].getInt
      total += entry["totalDurationMillis"].getInt
      longest = max(longest, entry["maxDurationMillis"].getInt)
    for pool in ["hosts", "all"]:
      let pooled = read("/v1/stats/top", @[("key", key), ("pool", pool)])
      check pooled["pooled"].getBool
      check pooled["rankings"].len == 1
      let entry = pooled["rankings"][0]
      check entry["profile"]["hostId"].getStr == ""
      check entry["profile"]["profileIdPresent"].getBool == (pool == "hosts")
      check entry["sampleCount"].getInt == count
      check entry["totalDurationMillis"].getInt == total
      check entry["maxDurationMillis"].getInt == longest
      check pooled["pooledHostIds"].mapIt(it.getStr) ==
        @["host-one", "host-two"]
      check pooled["pooledHardwareIds"].len == 1

