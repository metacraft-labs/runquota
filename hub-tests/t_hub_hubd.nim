## `runquota-hubd` as an operator and a host meet it: its commands, and its
## HTTP server answering the ingest wire contract.
## `t_hub_service` covers every outcome of an ingest; this test covers what
## the binary adds: the commands, the routes, the headers reaching the
## handler, and a rebind.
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
## * A usage error exits 2 and prints the usage. `--help` and `-h`, alone
##   or after a command, print the usage on stdout and exit 0. Mutation:
##   `--help` read as an option that needs a value.
## * A second `serve` on the same scratch directory exits 1. Mutation: the
##   writer lock not taken.
## * The hub's own request reader: a chunked body, or a POST without a
##   length, is 411; a declared length over the compressed limit is 413
##   before the body is read; an oversized head is 431; a header given twice
##   or a bad request line is 400, a length past int64 too; a third
##   connection from one address is 503 while two are open; and the hub
##   answers afterwards.
##   Mutations: `Transfer-Encoding` accepted; the declared length not
##   checked.
##
## NO MOCKS: the built binary (`build/bin/runquota-hubd`, built by
## `run_tests.sh` from apps/hub-entrypoints.txt), a real ClickHouse server,
## real HTTP over loopback, artifacts from the observation store's export.

import std/[httpclient, json, net, os, osproc, streams, strutils,
  tempfiles, unittest]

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

    check run(@["schema", "--scratch", dir / "scratch"])[1] == 0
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
    # Asked for, the usage is the answer: stdout, exit 0, and no connection
    # needed.
    for asked in [@["--help"], @["-h"], @["serve", "--help"]]:
      # stdout alone: startProcess merges stderr into it by default.
      let p = startProcess(hubd, args = asked, options = {})
      let output = p.outputStream.readAll()
      let code = p.waitForExit()
      p.close()
      checkpoint asked.join(" ") & ": " & $code & ": " & output
      check code == 0
      check output.startsWith("usage:")

    let server = startProcess(hubd, args = @["serve", "--listen",
      "127.0.0.1:0", "--scratch", dir / "scratch"] & connection)
    defer:
      server.terminate()
      discard server.waitForExit()
      server.close()
    let ready = server.outputStream.readLine()
    checkpoint ready
    check ready.startsWith("listening on 127.0.0.1:")
    # One writer: a second hub on the same scratch directory refuses to
    # start.
    let second = startProcess(hubd, args = @["serve", "--listen",
      "127.0.0.1:0", "--scratch", dir / "scratch"] & connection,
      options = {poStdErrToStdOut})
    var waited = 0
    while second.running and waited < 30_000:
      sleep(100)
      waited += 100
    if second.running:
      second.kill()
    check second.waitForExit() == 1
    check "another runquota-hubd serves" in second.outputStream.readAll()
    second.close()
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
    # What the hub's own reader refuses, over a raw socket: the status
    # line, and the hub still answering afterwards.
    let port = Port(parseInt(base.split(':')[^1]))
    proc raw(request: string): string =
      let socket = newSocket()
      defer: socket.close()
      socket.connect("127.0.0.1", port)
      socket.send(request)
      while true:
        let part = socket.recv(65536, timeout = 30_000)
        if part.len == 0:
          break
        result.add(part)
      checkpoint result.splitLines()[0]
    # A chunked body, even beside a Content-Length (RFC 9112, 6.3: the
    # length must not be trusted then).
    check raw("POST /v1/ingest HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: " &
      "chunked\r\nContent-Length: 5\r\n\r\n10\r\n0123456789abcdef\r\n").
      startsWith("HTTP/1.1 411 ")
    check raw("POST /v1/ingest HTTP/1.1\r\nContent-Length: " &
      $(maxCompressedBytes + 1) & "\r\n\r\n").startsWith("HTTP/1.1 413 ")
    check raw("POST /v1/ingest HTTP/1.1\r\n\r\n").startsWith(
      "HTTP/1.1 411 ")
    check raw("GET /metrics HTTP/1.1\r\nX-Big: " & repeat('a', 20_000) &
      "\r\n\r\n").startsWith("HTTP/1.1 431 ")
    check raw("GET /metrics HTTP/1.1\r\nA: 1\r\na: 2\r\n\r\n").
      startsWith("HTTP/1.1 400 ")
    check raw("nonsense\r\n\r\n").startsWith("HTTP/1.1 400 ")
    # A length past int64, which once raised out of the reader and stopped
    # the hub: 400, and the hub answers on.
    check raw("POST /v1/ingest HTTP/1.1\r\nContent-Length: " &
      "9999999999999999999\r\n\r\n").startsWith("HTTP/1.1 400 ")
    # Two idle connections from one address hold all of its share.
    var idle: seq[Socket] = @[]
    for _ in 0 ..< 2:
      let socket = newSocket()
      socket.connect("127.0.0.1", port)
      idle.add(socket)
    sleep(300)
    check raw("GET /metrics HTTP/1.1\r\n\r\n").startsWith("HTTP/1.1 503 ")
    for socket in idle:
      socket.close()
    sleep(500)
    check raw("GET /metrics HTTP/1.1\r\n\r\n").startsWith("HTTP/1.1 200 ")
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
