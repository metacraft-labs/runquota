## Host tokens are never reader tokens: a host's token may only write that
## host's rows, and a reader's may only read.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A reader's token reads both read routes: 200 and the rows a host
##   shipped. THE POSITIVE CONTROL: without it every refusal below could be
##   a read API that refuses everything.
## * A host's token on a read route is `403 refused-host-token` and carries
##   no rows. Mutation: `authorizeRead` accepting any registered token.
## * A reader's token on ingest is `401` and inserts nothing; the host's own
##   token is accepted. Mutation: ingest authenticating readers too.
## * No token, another scheme, a token of the reader form that was never
##   issued, and a removed reader's token are `401 refused-unauthenticated`.
##   Mutation: `authenticateReader` ignoring `removed`.
## * The registry keeps the token's hash and never its text, and no query
##   the hub ran holds the text (`system.query_log`). Mutation: the token
##   stored, or sent as a query parameter.
## * `runquota-hubd readers add` prints the token and nothing else;
##   `readers list` names the reader; `readers remove` withdraws it.
##
## NO MOCKS: a real ClickHouse server, the hub's own handlers and the built
## `runquota-hubd`, an artifact written by the observation store's export.

import std/[json, os, osproc, streams, strutils, tables, tempfiles,
  unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import runquota_fleet_hub/hubd
import support/[artifacts, clickhouse_fixture]

const
  Now = 20_000'i64 * 86_400_000 + 3_600_000
  hubdBinary = currentSourcePath().parentDir.parentDir / "build" / "bin" /
    "runquota-hubd"

proc fixedNow(): int64 {.gcsafe.} = Now

suite "reader tokens and host tokens":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_tokens_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc get(service: var HubService; path, authorization: string): HubResponse =
    result = service.route(HubRequest(httpMethod: "GET", path: path,
      query: "", headers: {"authorization": authorization}.toTable))
    checkpoint path & " " & $result.status & " " & result.body

  test "a host token cannot read and a reader token cannot ship":
    doAssert createFleetSchema(ch.client, "fleet") == ""
    var db = ch.client
    db.database = "fleet"
    let hostToken = db.addHost("one", "host-one", Now)
    let readerToken = db.addReader("alice", Now)
    check readerToken.startsWith(readerTokenPrefix)
    check isReaderTokenForm(readerToken)
    var service = newHubService(db, dir / "scratch")
    service.now = fixedNow

    # The reader's token on ingest: unknown there, nothing inserted.
    let artifact = buildArtifacts(dir / "a", defaultSpec("host-one"))[0]
    let body = compressZstd(readFile(artifact))
    let refused = service.handleIngest("Bearer " & readerToken,
      "application/zstd", "", body)
    check refused.status == 401
    check db.execute("SELECT count() FROM executions").strip() == "0"
    # The host's own token ships the same artifact.
    check service.handleIngest("Bearer " & hostToken, "application/zstd", "",
      body).status == 200
    let shipped = db.execute("SELECT count() FROM executions").strip()
    check shipped != "0"

    # The positive control: the reader reads both routes.
    for path in ["/v1/stats/top", "/v1/stats/export"]:
      let ok = service.get(path, "Bearer " & readerToken)
      check ok.status == 200
      let answer = parseJson(ok.body)
      check answer["rankings"].len + answer["extensionRows"].len > 0

    # The host's token on a read route.
    for path in ["/v1/stats/top", "/v1/stats/export"]:
      let r = service.get(path, "Bearer " & hostToken)
      check r.status == 403
      check parseJson(r.body)["outcome"].getStr == "refused-host-token"
      check "rankings" notin r.body

    # Nothing, another scheme, a never-issued token of the reader form.
    let forged = readerTokenPrefix & repeat("0", 64)
    for authorization in ["", "Basic " & readerToken, "Bearer " & forged,
                          "Bearer " & readerToken & "x"]:
      let r = service.get("/v1/stats/top", authorization)
      check r.status == 401
      check parseJson(r.body)["outcome"].getStr == "refused-unauthenticated"

    # A removed reader.
    db.removeReader("alice", Now + 1)
    check service.get("/v1/stats/top", "Bearer " & readerToken).status == 401
    # The name can be issued again, with a new token; the old stays refused.
    let again = db.addReader("alice", Now + 2)
    check again != readerToken
    check service.get("/v1/stats/top", "Bearer " & again).status == 200
    check service.get("/v1/stats/top", "Bearer " & readerToken).status == 401

    # Only hashes are kept, and no statement carried a token.
    let stored = db.execute("SELECT token_sha256 FROM reader_registry " &
      "FORMAT TSV")
    check readerToken notin stored
    check again notin stored
    # Read back every logged statement and search it here: a search sent
    # to ClickHouse as a parameter would itself be logged with the text.
    discard db.execute("SYSTEM FLUSH LOGS")
    let logged = db.execute("SELECT query FROM system.query_log " &
      "FORMAT TSVRaw")
    check logged.len > 0
    for token in [readerToken, again, hostToken]:
      check token[5 .. ^1] notin logged

    # The read counts reached /metrics, by route and outcome only.
    let metrics = service.handleMetrics().body
    check "runquota_hub_reads_total{route=\"/v1/stats/top\"," &
      "outcome=\"refused-host-token\"} 1" in metrics
    check "alice" notin metrics

  test "runquota-hubd readers add, list and remove":
    check fileExists(hubdBinary)
    writeFile(dir / "password", ch.client.password & "\n")
    let connection = @["--clickhouse", ch.client.endpoint,
      "--clickhouse-user", ch.client.user,
      "--clickhouse-password-file", dir / "password",
      "--database", "fleet_cli"]
    proc run(words: seq[string]): (string, int) =
      let p = startProcess(hubdBinary, args = words & connection,
        options = {poStdErrToStdOut})
      let output = p.outputStream.readAll()
      result = (output, p.waitForExit())
      p.close()
      checkpoint words.join(" ") & ": " & output
    check run(@["schema", "--scratch", dir / "scratch"])[1] == 0
    let (added, code) = run(@["readers", "add", "bob"])
    check code == 0
    check added.strip().splitLines().len == 1
    check isReaderTokenForm(added.strip())
    check run(@["readers", "list"])[0].startsWith("bob\t")
    check run(@["readers", "add", "bob"])[1] == 1
    check run(@["readers", "remove", "bob"])[1] == 0
    check run(@["readers", "list"])[0].strip() == ""
    check run(@["readers", "remove", "bob"])[1] == 1
    let (usage, usageCode) = run(@["readers", "add"])
    check usageCode == 2
    check "usage:" in usage
