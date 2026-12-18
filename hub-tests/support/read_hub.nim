## The hub process the read-worker tests share: a real ClickHouse, the
## built `runquota-hubd` serving on loopback, a host and three readers, one
## shipped artifact, a GitHub-style signing key, and the helpers that time
## raw HTTP exchanges against it (`t_hub_reads_never_hold_ingest`,
## `t_hub_read_admission`). Two files rather than one so that neither runs
## near the runner's per-file bound on a loaded host.
##
## NOT A MOCK: the built binary, a real ClickHouse server, real HTTP over
## loopback, an artifact from the observation store's export, and the
## hub's real OIDC verification against keys the tests control.

import std/[asyncdispatch, asyncnet, json, monotimes, net, os, osproc,
  posix, streams, strutils, tempfiles, times, unittest]

import runquota_core/jwt
import runquota_core/sqlite_inproc
import runquota_fleet_hub
import ./[artifacts, bench_tokens, clickhouse_fixture]

export asyncdispatch, monotimes, net, clickhouse_fixture

const
  hubd* = currentSourcePath().parentDir.parentDir.parentDir / "build" / "bin" /
    "runquota-hubd"
  exportPath* = "/v1/stats/export"
  historyPath* = "/v1/bench/history?suite=throughput"
  topPath* = "/v1/stats/top"
    ## A fast read: `top` reads none of the views the cases slow.
  owner* = 42'i64
    ## The organisation's GitHub id the hub is started with.
  repoId* = 777'i64
    ## The repository the OIDC read token names, registered for benchmarks.
  minimumSlowSeconds* = 10.0
    ## What a slowed read must take on its own for the timings below to
    ## mean anything.
  atOnceSeconds* = minimumSlowSeconds / 4
    ## A refusal "at once" (module header).
  hubWideCap* = 4
    ## The reads the hub answers at once: its read worker pool.
  perReaderCap* = 2
    ## The reads one reader may have in flight.

type
  Answer* = object
    status*: int
      ## 0 when the hub closed the connection without an answer.
    head*: string
      ## The status line and headers, lowercased.
    body*: string
    finished*: MonoTime

proc seconds*(a, b: MonoTime): float =
  float((b - a).inMicroseconds) / 1_000_000.0

proc exchange*(source: string; port: Port; request: string):
    Future[Answer] {.async.} =
  ## One request over a connection from loopback address `source`, read to
  ## the end: the hub answers one request per connection and closes it.
  let socket = newAsyncSocket()
  try:
    socket.bindAddr(Port(0), source)
    await socket.connect("127.0.0.1", port)
    await socket.send(request)
    var data = ""
    while true:
      let part = await socket.recv(65536)
      if part.len == 0:
        break
      data.add(part)
    result.finished = getMonoTime()
    let split = data.find("\r\n\r\n")
    if split > 0:
      result.head = data[0 ..< split].toLowerAscii
      result.body = data[split + 4 .. ^1]
      let parts = result.head.split(' ')
      if parts.len > 1:
        result.status = parseInt(parts[1])
  finally:
    socket.close()

proc readRequest*(token: string; target = exportPath): string =
  "GET " & target & " HTTP/1.1\r\nHost: hub\r\nAuthorization: Bearer " &
    token & "\r\n\r\n"

proc ingestRequest*(token, body: string): string =
  "POST /v1/ingest HTTP/1.1\r\nHost: hub\r\nAuthorization: Bearer " & token &
    "\r\nContent-Type: application/zstd\r\nContent-Length: " & $body.len &
    "\r\n\r\n" & body

proc outcomeOf*(answer: Answer): string =
  try: parseJson(answer.body){"outcome"}.getStr("")
  except CatchableError: ""

proc describe*(name: string; answer: Answer): string =
  name & ": " & $answer.status & " " &
    answer.body[0 ..< min(200, answer.body.len)]

proc report*(what: string; seconds: float; answer: Answer) =
  ## The timings, printed whether the case passes or not, so a run's log
  ## shows how far inside its bounds it was.
  echo "    timing: ", what, ": ", formatFloat(seconds, ffDecimal, 3),
    " s, ", answer.status

proc nowMillis*(): int64 =
  int64(epochTime() * 1000)

proc slowTheExportView*(db: ClickHouse) =
  ## The export view behind one that waits about 12 s before it answers
  ## (module header), well inside the 30 s a read statement is allowed:
  ## with a 20 s wait, four such reads at once on a host at load 50 took
  ## over 30 s and failed. The subquery's own settings make it one row per
  ## block on one thread, so the six sleeps add up. An ingest takes a few
  ## seconds on its own (each table waits for its insert to be flushed), so
  ## the read must be longer.
  discard db.execute("RENAME TABLE v_execution_export TO " &
    "v_execution_export_fast")
  discard db.execute("CREATE VIEW v_execution_export AS SELECT * FROM " &
    "v_execution_export_fast WHERE (SELECT count() FROM (SELECT " &
    "sleepEachRow(2) AS slept FROM numbers(6) SETTINGS max_block_size = 1, " &
    "max_threads = 1) WHERE slept = 0) = 6")

proc slowTheFleetNamesView*(db: ClickHouse) =
  ## `v_fleet_names` behind a view that waits about 12 s, as
  ## `slowTheExportView` does the export view. Shorter than the export
  ## view's 20 s: the benchmark statement does more besides, and on a
  ## loaded host it measured 32 s with a 20 s wait, past the 30 s a read
  ## statement is allowed.
  discard db.execute("RENAME TABLE v_fleet_names TO v_fleet_names_fast")
  discard db.execute("CREATE VIEW v_fleet_names AS SELECT * FROM " &
    "v_fleet_names_fast WHERE (SELECT count() FROM (SELECT " &
    "sleepEachRow(2) AS slept FROM numbers(6) SETTINGS max_block_size = 1, " &
    "max_threads = 1) WHERE slept = 0) = 6")

type
  ReadHub* = object
    ## One case's hub and everything it was set up with.
    ch*: ClickHouseFixture
    dir*: string
    server*: Process
    port*: Port
    db*: ClickHouse
    hostToken*, alice*, bob*, carol*: string
    artifactBody*: string
    signingKey*: string

proc startHub*(h: var ReadHub) =
  ## The hub, serving; `h.port` is where.
  h.server = startProcess(hubd, args = @["serve", "--listen", "127.0.0.1:0",
    "--scratch", h.dir / "scratch", "--checkpoint-interval-millis", "300000",
    "--github-owner-id", $owner,
    "--oidc-jwks-url", "file://" & h.dir / "jwks.json",
    "--clickhouse", h.ch.client.endpoint,
    "--clickhouse-user", h.ch.client.user,
    "--clickhouse-password-file", h.dir / "password", "--database", "fleet"])
  let ready = h.server.outputStream.readLine()
  checkpoint ready
  doAssert ready.startsWith("listening on 127.0.0.1:"), ready
  h.port = Port(parseInt(ready.split(':')[^1]))

proc stopHub*(h: var ReadHub) =
  h.server.terminate()
  discard h.server.waitForExit()
  h.server.close()
  h.server = nil

proc oidcToken*(h: ReadHub; jti: string): string =
  ## A live OIDC read token of the registered repository.
  sign(h.dir, h.signingKey, "k1", %*{"iss": githubIssuer,
    "aud": readAudience, "repository_owner_id": $owner,
    "repository_id": $repoId, "jti": jti,
    "exp": nowMillis() div 1000 + 900})

proc openReadHub*(): ReadHub =
  ## A case's setup: ClickHouse, the hub, its host and readers (each read
  ## once, so the hub knows them), one artifact shipped, the export view
  ## slowed.
  result.ch = startClickHouse()
  result.dir = createTempDir("rq_hub_reads_", "")
  writeFile(result.dir / "password", result.ch.client.password & "\n")
  result.signingKey = newKey(result.dir, "k1")
  writeJwks(result.dir / "jwks.json", [("k1", result.signingKey)])
  result.startHub()
  result.db = result.ch.client
  result.db.database = "fleet"
  result.hostToken = result.db.addHost("one", "host-one", nowMillis())
  result.alice = result.db.addReader("alice", nowMillis())
  result.bob = result.db.addReader("bob", nowMillis())
  result.carol = result.db.addReader("carol", nowMillis())
  doAssert result.db.addBenchRepository(repoId,
    "https://github.com/o/bench-repo", @["refs/heads/dev"],
    @["o/bench-repo/.github/workflows/b.yml@refs/heads/dev"],
    nowMillis()) == ""
  let artifact = buildArtifacts(result.dir / "a", defaultSpec("host-one"))[0]
  result.artifactBody = compressZstd(readFile(artifact))
  let shipped = waitFor exchange("127.0.0.2", result.port,
    ingestRequest(result.hostToken, result.artifactBody))
  doAssert shipped.status == 200, describe("the first ingest", shipped)
  # Each reader known to the hub before a case begins.
  for token in [result.alice, result.bob, result.carol]:
    let warm = waitFor exchange("127.0.0.4", result.port,
      readRequest(token, topPath))
    doAssert warm.status == 200, describe("a first read", warm)
  result.db.slowTheExportView()

proc closeReadHub*(h: var ReadHub) =
  ## A case's teardown. A case that failed with the server stopped must not
  ## leave it so.
  if h.ch.process != nil:
    discard posix.kill(Pid(h.ch.process.processID), SIGCONT)
  if h.server != nil:
    h.stopHub()
  closePooledConnections()
  removeDir(h.dir)
  h.ch.stop()
