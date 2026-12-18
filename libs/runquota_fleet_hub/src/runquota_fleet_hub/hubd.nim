## `runquota-hubd`: the fleet hub's daemon and its operator commands. The
## app is `runHubd(commandLineParams())`; everything is here so it is usable,
## and tested, as a library.
##
##   runquota-hubd serve --listen HOST:PORT --scratch DIR
##                       [--approved-extensions FILE]
##                       [--checkpoint-interval-millis N] [connection]
##   runquota-hubd schema --scratch DIR [--approved-extensions FILE]
##                        [connection]
##   runquota-hubd hosts add <fleet-name> --host-id ID [--role ROLE]
##                           [--daily-allowance-bytes N] [connection]
##   runquota-hubd hosts rebind <fleet-name> --host-id ID [connection]
##   runquota-hubd hosts list [connection]
##   runquota-hubd readers add <name> [connection]
##   runquota-hubd readers remove <name> [connection]
##   runquota-hubd readers list [connection]
##
## connection: --clickhouse URL (http://127.0.0.1:8123)
##             --clickhouse-user NAME (default)
##             --clickhouse-password-file PATH (no password)
##             --database NAME (runquota_fleet)
##
## `serve` creates the schema, then answers on HOST:PORT (loopback; the
## vhost in front of it terminates TLS) and prints `listening on HOST:PORT`
## once it does, with the port it got when asked for 0.
##
## ONE WRITER. Requests are handled on one event loop and every handler runs
## to its end without yielding, so one ingest runs at a time for the whole
## hub (why: ONE WRITER in `ingest`). A scrape of `/metrics` waits for an
## ingest in progress. The read workers (below) write one thing: GitHub's
## keys, fetched when a benchmark read finds them due, an idempotent write
## to `oidc_keys` that ingest makes too.
##
## READS NEVER HOLD THE LOOP. The read routes, the stats reads and the
## benchmark reads, are answered by a fixed pool of
## `read_workers.readWorkers` worker threads, so an ingest never waits on a
## read. At most that many reads are in flight for the hub and at most
## `read_workers.readsPerReader` for one bearer; within that, OIDC
## benchmark reads hold at most `read_workers.oidcReads` workers and
## bearers not known to be a reader's at most
## `read_workers.unverifiedReads`. A read over any of these is refused at
## once, `503 refused-busy` with a `Retry-After`, and never queued. A read
## has a deadline of `read_workers.readDeadlineMillis`, past which it is
## `503 failed`. On the loop a read is only read, refused when its bearer
## has no token's form, admitted or refused, and answered
## (`read_workers`). The hub listens only once the workers have read the
## registry's reader tokens, so a reader is known from the first request.
##
## THE COMPRESSED LIMIT AT THE SOCKET. The hub reads its requests itself
## (`readHead`, `readBody`), bounded, rather than with `std/asynchttpserver`, whose
## chunked-body branch appends without limit before any handler runs (Nim
## 2.2.4, `asynchttpserver.nim`, the `hasChunkedEncoding` branch). A body is
## read only by its `Content-Length`; one over the compressed limit is
## answered 413 from that length, before the token is read, so it is neither
## recorded nor counted per host; any `Transfer-Encoding` is answered 411 (the
## wire contract). At most `maxConnections` requests are read at once, at
## most `maxConnectionsPerPeer` from one address, the head within 10 s and
## the body within 120 s, the body a MiB at a time; and nothing a client
## sends can raise out of its own connection. A body within the limit is checked by `handleIngest` like any other.
##
## DURABILITY (`durability`). Before it serves, `serve` records what a power
## loss during its previous run may have lost, then writes a checkpoint
## every `--checkpoint-interval-millis` (60000 by default). SIGTERM and
## SIGINT stop it, on the event loop and so never during an ingest: a last
## checkpoint marked `stopped`, then exit 0.
##
## `hosts add` and `readers add` print the new token on stdout and nothing
## else, so it can be piped into the secret store; the hub keeps only its
## hash.
##
## THE ROUTES ARE A CLOSED VOCABULARY:
## `routeTable` lists every path the hub answers and the one method it
## answers it with. Any other path is `404 refused-route`; a listed path
## with another method is `405`.

import std/[asyncdispatch, asyncnet, nativesockets, net, os, parseopt, posix,
  strutils, tables, times]

import ./approved
import ./benchmarks
import ./bench_read
import ./clickhouse
import ./consent
import ./ddl
import ./durability
import ./read_api
import ./read_workers
import ./readers
import ./registry
import ./service

const
  defaultEndpoint = "http://127.0.0.1:8123"
  defaultDatabase* = "runquota_fleet"
  usageText* = """usage:
  runquota-hubd serve --listen HOST:PORT --scratch DIR
                      [--approved-extensions FILE]
                      [--checkpoint-interval-millis N]
                      [--github-owner-id N] [--oidc-jwks-url URL]
                      [connection]
  runquota-hubd schema --scratch DIR [--approved-extensions FILE] [connection]
  runquota-hubd hosts add <fleet-name> --host-id ID [--role ROLE]
                          [--daily-allowance-bytes N] [connection]
  runquota-hubd hosts rebind <fleet-name> --host-id ID [connection]
  runquota-hubd hosts list [connection]
  runquota-hubd owners forget <fleet-name> <owner-uid> --scratch DIR
                             [connection]
  runquota-hubd readers add|remove <name> [connection]
  runquota-hubd readers list [connection]
  runquota-hubd bench repos add <github-repository-id> <remote>
                                --mainline REF [--mainline REF]...
                                --workflow REF [--workflow REF]... [connection]
  runquota-hubd bench repos remove <github-repository-id> [connection]
  runquota-hubd bench repos list [connection]
  runquota-hubd bench approve <fleet-name> <hardware-id> [--class ID]
                              [connection]
  runquota-hubd bench revoke <fleet-name> <class> [connection]
  runquota-hubd bench hosts [connection]
connection: --clickhouse URL --clickhouse-user NAME
            --clickhouse-password-file PATH --database NAME"""

type
  HubdArgs = object
    words: seq[string]
    clickhouse, user, passwordFile, database: string
    listen, scratch, hostId, role, approvedFile: string
    dailyAllowanceBytes, checkpointIntervalMillis: int64
    githubOwnerId: int64
    jwksUrl, benchClass: string
    mainline, workflow: seq[string]
    help: bool
      ## `--help` or `-h` anywhere: print the usage, run nothing.

  UsageError = object of CatchableError

proc parseArgs(params: seq[string]): HubdArgs =
  result = HubdArgs(clickhouse: defaultEndpoint, user: "default",
    database: defaultDatabase, dailyAllowanceBytes: defaultDailyAllowanceBytes,
    checkpointIntervalMillis: checkpointIntervalMillis)
  # A non-empty `longNoVal` is what makes parseopt take `--key value` as
  # well as `--key=value`; `--help` is the one bare switch.
  var p = initOptParser(params, longNoVal = @["help"],
    allowWhitespaceAfterColon = false)
  for kind, key, value in p.getopt():
    case kind
    of cmdArgument:
      result.words.add(key)
    of cmdLongOption, cmdShortOption:
      if (kind == cmdLongOption and key == "help") or
          (kind == cmdShortOption and key == "h"):
        result.help = true
        continue
      if kind == cmdShortOption:
        raise newException(UsageError, "unknown option -" & key)
      if value.len == 0:
        raise newException(UsageError, "--" & key & " needs a value")
      case key
      of "clickhouse": result.clickhouse = value
      of "clickhouse-user": result.user = value
      of "clickhouse-password-file": result.passwordFile = value
      of "database": result.database = value
      of "listen": result.listen = value
      of "scratch": result.scratch = value
      of "host-id": result.hostId = value
      of "role": result.role = value
      of "approved-extensions": result.approvedFile = value
      of "oidc-jwks-url": result.jwksUrl = value
      of "class": result.benchClass = value
      of "mainline": result.mainline.add(value)
      of "workflow": result.workflow.add(value)
      of "github-owner-id":
        try: result.githubOwnerId = parseBiggestInt(value)
        except ValueError:
          raise newException(UsageError, "--github-owner-id: " & value)
        if result.githubOwnerId <= 0:
          raise newException(UsageError, "--github-owner-id: a positive " &
            "number, the organisation's GitHub id")
      of "daily-allowance-bytes":
        try: result.dailyAllowanceBytes = parseBiggestInt(value)
        except ValueError:
          raise newException(UsageError, "--daily-allowance-bytes: " & value)
      of "checkpoint-interval-millis":
        try: result.checkpointIntervalMillis = parseBiggestInt(value)
        except ValueError:
          raise newException(UsageError, "--checkpoint-interval-millis: " &
            value)
        if result.checkpointIntervalMillis notin
            1_000'i64 .. maxCheckpointIntervalMillis:
          raise newException(UsageError,
            "--checkpoint-interval-millis: from 1000 to " &
            $maxCheckpointIntervalMillis)
      else:
        raise newException(UsageError, "unknown option --" & key)
    of cmdEnd:
      discard

proc connect(args: HubdArgs): ClickHouse =
  result = ClickHouse(endpoint: args.clickhouse, user: args.user,
    database: args.database)
  if args.passwordFile.len > 0:
    result.password = readFile(args.passwordFile).strip(leading = false)

proc approvedOf(args: HubdArgs): seq[ApprovedExtension] =
  ## The approved list `--approved-extensions` names; none without it.
  if args.approvedFile.len > 0:
    result = parseApproved(readFile(args.approvedFile))

proc createSchema(ch: ClickHouse; database: string;
                  approved: seq[ApprovedExtension]): string =
  ## `createFleetSchema` over a connection with no default database: the
  ## database may not exist yet, and its statements name it.
  var server = ch
  server.database = ""
  createFleetSchema(server, database, approvedTables(approved))

proc holdWriterLock(scratch: string): bool =
  ## ONE WRITER ACROSS PROCESSES: a second `serve` with the same scratch
  ## directory, an overlapping restart included, refuses to start. The lock
  ## (`lockf`, POSIX) is held until the process ends, and the kernel drops
  ## it with the process, so a crash leaves none behind. One hub, one
  ## scratch directory: the NixOS module gives it one.
  createDir(scratch)
  let fd = posix.open(cstring(scratch / "runquota-hubd.lock"),
    O_CREAT or O_RDWR, 0o600)
  fd >= 0 and lockf(fd, F_TLOCK, 0) == 0

proc nowMillis(): int64 =
  int64(epochTime() * 1000)

proc splitListen(listen: string): (string, Port) =
  let at = listen.rfind(':')
  if at <= 0:
    raise newException(UsageError, "--listen must be HOST:PORT")
  try:
    let port = parseInt(listen[at + 1 .. ^1])
    if port notin 0 .. 65535:
      raise newException(ValueError, "")
    (listen[0 ..< at], Port(port))
  except ValueError:
    raise newException(UsageError, "--listen must be HOST:PORT")

type
  HubRequest* = object
    ## One request as `readHead` and `readBody` read it.
    httpMethod*: string
    path*: string
      ## Without its query.
    query*: string
      ## The request target after its first `?`, still percent-encoded;
      ## "" when it has none.
    headers*: Table[string, string]
      ## By lowercased name; a name given twice is refused.
    body*: string

const
  maxHeaderBytes = 16 * 1024
    ## The request line and every header together.
  maxHeaderLines = 64
  headDeadlineMillis = 10_000
    ## A request whose head is not read by then is dropped unanswered.
  bodyDeadlineMillis = 120_000
    ## Likewise for its body: 64 MiB at well under 1 MiB/s.
  maxConnections* = 8
    ## Requests read at once; one more is answered 503 at once, so at most
    ## this many bodies are buffered.
  maxConnectionsPerPeer* = 2
    ## Of those, from one address, so one client cannot take them all.
  bodyPiece = 1024 * 1024
    ## A body is read in pieces of this size, so memory follows what
    ## arrived, not what was declared.

proc reasonPhrase(status: int): string =
  case status
  of 200: "OK"
  of 400: "Bad Request"
  of 401: "Unauthorized"
  of 404: "Not Found"
  of 405: "Method Not Allowed"
  of 411: "Length Required"
  of 413: "Content Too Large"
  of 422: "Unprocessable Content"
  of 429: "Too Many Requests"
  of 431: "Request Header Fields Too Large"
  of 503: "Service Unavailable"
  else: "Status"

proc plain(status: int; text: string): HubResponse =
  HubResponse(status: status, contentType: "text/plain", body: text & "\n")

proc header*(request: HubRequest; name: string): string =
  request.headers.getOrDefault(name.toLowerAscii, "")

proc readHead*(client: AsyncSocket; maxBody: int64):
    Future[(HubRequest, HubResponse)] {.async.} =
  ## Reads one HTTP/1.1 request (RFC 9112) from `client`, bounded: the head
  ## at `maxHeaderBytes` and `maxHeaderLines`, the body at `maxBody`, read
  ## only by its `Content-Length`. A refusal comes back as the response, with
  ## a status; status 0 means the request was read; -1 that the client went
  ## away. ANY `Transfer-Encoding` is refused (411): a chunked body declares
  ## no length to check before it is read (the wire contract).
  var request: HubRequest
  var used = 0
  let first = await client.recvLine(maxLength = maxHeaderBytes)
  if first.len == 0:
    return (request, HubResponse(status: -1))
  used += first.len
  let parts = first.split(' ')
  if first.len > maxHeaderBytes or parts.len != 3 or
      not parts[2].startsWith("HTTP/1."):
    return (request, plain(400, "bad request line"))
  request.httpMethod = parts[0]
  let target = parts[1]
  let mark = target.find('?')
  if mark < 0:
    request.path = target
  else:
    request.path = target[0 ..< mark]
    request.query = target[mark + 1 .. ^1]
  while true:
    let line = await client.recvLine(maxLength = maxHeaderBytes)
    used += line.len
    if used > maxHeaderBytes or request.headers.len >= maxHeaderLines:
      return (request, plain(431, "the request head is too large"))
    if line.len == 0:
      # The client went away inside the head.
      return (request, HubResponse(status: -1))
    if line == "\c\L":
      break
    let colon = line.find(':')
    if colon <= 0:
      return (request, plain(400, "bad header"))
    let name = line[0 ..< colon].strip().toLowerAscii
    if request.headers.hasKey(name):
      return (request, plain(400, "header " & name & " given twice"))
    request.headers[name] = line[colon + 1 .. ^1].strip()
  if request.headers.hasKey("transfer-encoding"):
    return (request, plain(411, "a Content-Length is required"))
  var length = 0
  if request.headers.hasKey("content-length"):
    let text = request.headers["content-length"]
    # At most 18 digits, so the value fits an int64 whatever they are.
    if text.len == 0 or text.len > 18 or not text.allCharsInSet(Digits):
      return (request, plain(400, "bad Content-Length"))
    let declared = parseBiggestInt(text)
    if declared > maxBody:
      return (request, HubResponse(status: 413,
        contentType: "text/plain", body: "the body is over " & $maxBody &
          " bytes\n"))
    length = int(declared)
  elif request.httpMethod == "POST":
    return (request, plain(411, "a Content-Length is required"))
  # The length to read, for `readBody`; the body itself is read after.
  request.body = newStringOfCap(0)
  request.headers["content-length"] = $length
  (request, HubResponse(status: 0))

proc readBody*(client: AsyncSocket; length: int):
    Future[(bool, string)] {.async.} =
  ## Reads a body of `length` bytes, a piece at a time: (true, the body),
  ## or (false, "") when the client went away first.
  var body = ""
  while body.len < length:
    let piece = await client.recv(min(bodyPiece, length - body.len))
    if piece.len == 0:
      return (false, "")
    body.add(piece)
  (true, body)

proc writeResponse(client: AsyncSocket; response: HubResponse) {.async.} =
  var head = "HTTP/1.1 " & $response.status & " " &
    reasonPhrase(response.status) & "\r\n"
  if response.contentType.len > 0:
    head.add("Content-Type: " & response.contentType & "\r\n")
  if response.retryAfterSeconds > 0:
    # RFC 9110, 10.2.3: a delay in seconds.
    head.add("Retry-After: " & $response.retryAfterSeconds & "\r\n")
  head.add("Content-Length: " & $response.body.len & "\r\n" &
    "Connection: close\r\n\r\n")
  await client.send(head & response.body)

proc drain(client: AsyncSocket) {.async.} =
  ## After answering a request whose rest was not read: stop sending, then
  ## read off what the client is still sending (at most 64 KiB, for at most a
  ## second) before the socket is closed. Closing with unread input makes
  ## the kernel reset the connection, and the client would lose the answer
  ## (RFC 9112, 9.6, "tear-down").
  try:
    discard posix.shutdown(SocketHandle(client.getFd), SHUT_WR)
    var left = 64 * 1024
    while left > 0:
      let part = client.recv(min(left, 16 * 1024))
      if not await part.withTimeout(1000):
        break
      let data = part.read()
      if data.len == 0:
        break
      left -= data.len
  except CatchableError:
    discard

const routeTable* = [("/v1/ingest", "POST"), ("/v1/formats", "GET"),
  ("/metrics", "GET"), (topRoute, "GET"), (exportRoute, "GET"),
  (baselineRoute, "GET"), (historyRoute, "GET")]
  ## Every path the hub answers, with its method: the hub's whole vocabulary
  ## (module header).

proc route*(service: var HubService; request: HubRequest): HubResponse =
  ## The answer to one request, for a path in `routeTable`.
  var wanted = ""
  for (path, verb) in routeTable:
    if path == request.path:
      wanted = verb
  if wanted.len == 0:
    return plain(404, "refused-route")
  if request.httpMethod != wanted:
    return plain(405, "method not allowed")
  case request.path
  of "/v1/ingest":
    service.handleIngest(request.header("Authorization"),
      request.header("Content-Type"), request.header(prunedHeaderName),
      request.body)
  of "/v1/formats": handleFormats()
  of "/metrics": service.handleMetrics()
  of baselineRoute, historyRoute:
    service.handleBenchReadRequest(request.path, request.query,
      request.header("Authorization"))
  else:
    service.handleReadRequest(request.path, request.query,
      request.header("Authorization"))

proc serveHub*(service: ref HubService; host: string; port: Port;
               announce: proc (host: string; port: Port) {.gcsafe.}) {.async.} =
  ## Answers requests on `host`:`port` until the process ends, one request
  ## per connection; `announce` is called with the bound address once the
  ## socket listens. Requests are READ concurrently, at most
  ## `maxConnections` at once, and HANDLED one at a time: `route` runs to
  ## its end without yielding. The read routes are the exception: their
  ## work runs on the read workers (`read_workers`), and the connection
  ## awaits the answer while the loop serves others.
  let reads = startReadPool(service.ch)
  discard await reads.seeded
  let server = newAsyncSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(port, host)
  server.listen()
  announce(host, server.getLocalAddr()[1])
  var open = 0
  var perPeer = initCountTable[string]()
  proc serveOne(client: AsyncSocket) {.async.} =
    var peer = ""
    try:
      peer = client.getPeerAddr()[0]
    except CatchableError:
      discard
    inc open
    perPeer.inc(peer)
    defer:
      dec open
      perPeer.inc(peer, -1)
      client.close()
    # Nothing a client sends may stop the hub: whatever this raises ends
    # this connection only.
    try:
      if open > maxConnections or perPeer[peer] > maxConnectionsPerPeer:
        await client.writeResponse(plain(503, "busy"))
        await client.drain()
        return
      let head = client.readHead(service.maxCompressedBytes)
      if not await head.withTimeout(headDeadlineMillis):
        return
      var (request, refusal) = head.read()
      if refusal.status < 0:
        return
      if refusal.status == 0:
        let body = client.readBody(parseInt(request.header("Content-Length")))
        let inTime = await body.withTimeout(bodyDeadlineMillis)
        if not inTime:
          return
        let (complete, data) = body.read()
        if not complete:
          return
        request.body = data
        var response: HubResponse
        if (request.path in readRoutes or request.path in benchRoutes) and
            request.httpMethod == "GET":
          var now = 0'i64
          {.cast(gcsafe).}:
            now = service.now()
          let outcome = await reads.read(request.path, request.query,
            request.header("Authorization"), service.bench, now)
          {.cast(gcsafe).}:
            response = service[].readResponse(request.path, outcome)
        else:
          {.cast(gcsafe).}:
            response = route(service[], request)
        await client.writeResponse(response)
      else:
        await client.writeResponse(refusal)
        await client.drain()
    except CatchableError:
      discard
  while true:
    let client = await server.accept()
    asyncCheck serveOne(client)

proc checkRollupsNightly(service: ref HubService) {.async.} =
  ## The rollups' drift check, once a day after the one at start. It runs
  ## on the event loop like a request, so never beside an ingest.
  while true:
    await sleepAsync(24 * 60 * 60 * 1000)
    {.cast(gcsafe).}:
      service[].checkRollups()

proc keepCheckpoints(ch: ClickHouse; bootId: string;
                     intervalMillis: int64) {.async.} =
  ## The checkpoint every `intervalMillis`. It runs on the event loop, so
  ## never during an ingest. A failed one ends the hub (exit 1), and the
  ## unit restarts it: without its checkpoints the next start's window
  ## would be wrong.
  while true:
    await sleepAsync(int(intervalMillis))
    try:
      {.cast(gcsafe).}:
        ch.writeCheckpoint(Checkpoint(atUnixMillis: nowMillis(),
          bootId: bootId))
    except CatchableError as error:
      stderr.writeLine("runquota-hubd: no checkpoint: " & error.msg)
      quit(1)

proc stopOnSignals(ch: ClickHouse; bootId: string) =
  ## SIGTERM and SIGINT, taken on the event loop (`addSignal`: blocked,
  ## then read from a signalfd), so a stop never interrupts an ingest or
  ## a ClickHouse call in progress: the last checkpoint, `stopped`, is
  ## written between two requests, then the hub exits 0. Installed before
  ## the start's recovery, so a stop that early waits for the loop too.
  for signal in [SIGTERM, SIGINT]:
    addSignal(signal.int, proc (fd: AsyncFD): bool {.gcsafe.} =
      try:
        {.cast(gcsafe).}:
          ch.writeCheckpoint(Checkpoint(atUnixMillis: nowMillis(),
            bootId: bootId, stopped: true))
      except CatchableError as error:
        stderr.writeLine("runquota-hubd: no last checkpoint: " & error.msg)
        quit(1)
      quit(0))

proc announceOnStdout(host: string; port: Port) =
  stdout.writeLine("listening on " & host & ":" & $port.int)
  stdout.flushFile()

proc runHubd*(params: seq[string]): int =
  ## The app: 0 on success, 1 on a failure, 2 on a usage error. Errors go to
  ## stderr.
  var args: HubdArgs
  try:
    args = parseArgs(params)
    if args.help:
      stdout.writeLine(usageText)
      return 0
    let words = args.words
    if words.len == 0:
      raise newException(UsageError, "no command")
    case words[0]
    of "schema":
      if words.len != 1 or args.scratch.len == 0:
        raise newException(UsageError, "schema needs --scratch")
      # It replaces the rollups' views, so never beside a serving hub.
      if not holdWriterLock(args.scratch):
        stderr.writeLine("runquota-hubd: another runquota-hubd serves from " &
          args.scratch)
        return 1
      let failure = createSchema(args.connect(), args.database,
        args.approvedOf())
      if failure.len > 0:
        stderr.writeLine("runquota-hubd: " & failure)
        return 1
    of "serve":
      if words.len != 1 or args.listen.len == 0 or args.scratch.len == 0:
        raise newException(UsageError, "serve needs --listen and --scratch")
      let (host, port) = splitListen(args.listen)
      if not holdWriterLock(args.scratch):
        stderr.writeLine("runquota-hubd: another runquota-hubd serves from " &
          args.scratch)
        return 1
      let ch = args.connect()
      let approved = args.approvedOf()
      let failure = createSchema(ch, args.database, approved)
      if failure.len > 0:
        stderr.writeLine("runquota-hubd: " & failure)
        return 1
      let service = new HubService
      service[] = newHubService(ch, args.scratch)
      service.approved = approved
      service.bench = BenchSettings(githubOwnerId: args.githubOwnerId,
        jwksUrl: args.jwksUrl)
      let bootId = currentBootId()
      stopOnSignals(ch, bootId)
      let window = ch.recoverDurability(bootId, nowMillis())
      if window.found:
        stderr.writeLine("runquota-hubd: batches acknowledged from " &
          $window.fromUnixMillis & " to " & $window.untilUnixMillis &
          " may be lost (" & window.reason & "); recorded as possibly-lost")
      service[].checkRollups()
      asyncCheck keepCheckpoints(ch, bootId, args.checkpointIntervalMillis)
      asyncCheck checkRollupsNightly(service)
      waitFor serveHub(service, host, port, announceOnStdout)
    of "hosts":
      if words.len < 2:
        raise newException(UsageError, "hosts add|rebind|list")
      let ch = args.connect()
      case words[1]
      of "add":
        if words.len != 3 or args.hostId.len == 0:
          raise newException(UsageError,
            "hosts add <fleet-name> --host-id ID")
        stdout.writeLine(ch.addHost(words[2], args.hostId, nowMillis(),
          args.dailyAllowanceBytes, args.role))
      of "rebind":
        if words.len != 3 or args.hostId.len == 0:
          raise newException(UsageError,
            "hosts rebind <fleet-name> --host-id ID")
        ch.rebindHost(words[2], args.hostId, nowMillis())
      of "list":
        if words.len != 2:
          raise newException(UsageError, "hosts list takes no argument")
        for host in ch.loadRegistry().hosts:
          stdout.writeLine([host.fleetName, host.hostId,
            host.formerHostIds.join(","), $host.dailyAllowanceBytes,
            host.role].join("\t"))
      else:
        raise newException(UsageError, "hosts add|rebind|list")
    of "owners":
      # `owners forget <fleet-name> <owner_uid>`: the operator's erasure
      # (docs/database.md, "Shipping to the fleet store"), under the
      # writer lock, so it never runs beside an ingest.
      if words.len != 4 or words[1] != "forget":
        raise newException(UsageError, "owners forget <fleet-name> " &
          "<owner-uid>")
      var ownerUid: int64
      try: ownerUid = parseBiggestInt(words[3])
      except ValueError:
        raise newException(UsageError, "owners forget: the owner is an " &
          "owner id (an integer), not " & words[3])
      if args.scratch.len == 0:
        raise newException(UsageError, "owners forget needs --scratch")
      if not holdWriterLock(args.scratch):
        stderr.writeLine("runquota-hubd: another runquota-hubd serves from " &
          args.scratch & "; stop it first")
        return 1
      let forgot = args.connect().forgetOwner(words[2], ownerUid, nowMillis())
      if not forgot.ok:
        stderr.writeLine("runquota-hubd: owners forget: " & forgot.detail)
        return 1
      for (table, n) in forgot.erased:
        stdout.writeLine(table & "\t" & $n)
    of "readers":
      if words.len != 3 and not (words.len == 2 and words[1] == "list"):
        raise newException(UsageError, "readers add|remove <name>, " &
          "readers list")
      let ch = args.connect()
      case words[1]
      of "add":
        stdout.writeLine(ch.addReader(words[2], nowMillis()))
      of "remove":
        ch.removeReader(words[2], nowMillis())
      of "list":
        for reader in ch.loadReaders().readers:
          if not reader.removed:
            stdout.writeLine(reader.name & "\t" & $reader.addedAtUnixMillis)
      else:
        raise newException(UsageError, "readers add|remove|list")
    of "bench":
      # Benchmarks (docs/database.md, "Benchmark records"): the
      # repositories whose mainline pushes produce baselines, and the hosts
      # and hardware classes allowed to produce them.
      if words.len < 2:
        raise newException(UsageError, "bench repos|approve|revoke|hosts")
      let ch = args.connect()
      case words[1]
      of "repos":
        if words.len == 3 and words[2] == "list":
          for r in ch.loadBenchRepositories().values:
            stdout.writeLine([$r.githubRepositoryId, r.canonicalRemote,
              r.mainlineRefs.join(","), r.workflows.join(",")].join("\t"))
        elif words.len == 5 and words[2] == "add":
          var id: int64
          try: id = parseBiggestInt(words[3])
          except ValueError:
            raise newException(UsageError, "bench repos add: the GitHub " &
              "repository id is a number, not " & words[3])
          let failure = ch.addBenchRepository(id, words[4], args.mainline,
            args.workflow, nowMillis())
          if failure.len > 0:
            stderr.writeLine("runquota-hubd: bench repos add: " & failure)
            return 1
        elif words.len == 4 and words[2] == "remove":
          var id: int64
          try: id = parseBiggestInt(words[3])
          except ValueError:
            raise newException(UsageError, "bench repos remove: the GitHub " &
              "repository id is a number, not " & words[3])
          ch.removeBenchRepository(id, nowMillis())
        else:
          raise newException(UsageError, "bench repos add|remove|list")
      of "approve":
        if words.len != 4:
          raise newException(UsageError, "bench approve <fleet-name> " &
            "<hardware-id> [--class ID]")
        var found = false
        for host in ch.loadRegistry().hosts:
          if host.fleetName == words[2]:
            found = true
        if not found:
          stderr.writeLine("runquota-hubd: no host is registered as " &
            words[2])
          return 1
        var description = ""
        let class = ch.benchClassOf(words[3], description)
        if class.len == 0:
          stderr.writeLine("runquota-hubd: the hub holds no hardware " &
            "identity " & words[3])
          return 1
        stdout.writeLine("class " & class & ": " & description)
        # The operator confirms by naming the class back: a host's own
        # claim decides nothing until then.
        if args.benchClass.len == 0:
          stdout.writeLine("not approved: run again with --class " & class &
            " to approve " & words[2] & " in this class")
          return 0
        if args.benchClass != class:
          stderr.writeLine("runquota-hubd: --class " & args.benchClass &
            " is not this hardware's class")
          return 1
        discard ch.approveBenchHost(words[2], words[3], nowMillis(),
          description)
        stdout.writeLine("approved " & words[2] & " in class " & class)
      of "revoke":
        if words.len != 4:
          raise newException(UsageError, "bench revoke <fleet-name> <class>")
        ch.revokeBenchHost(words[2], words[3], nowMillis())
      of "hosts":
        stdout.write(ch.benchHostsText())
      else:
        raise newException(UsageError, "bench repos|approve|revoke|hosts")
    else:
      raise newException(UsageError, "unknown command " & words[0])
    0
  except UsageError as error:
    stderr.writeLine("runquota-hubd: " & error.msg & "\n" & usageText)
    2
  except CatchableError as error:
    stderr.writeLine("runquota-hubd: " & error.msg)
    1
