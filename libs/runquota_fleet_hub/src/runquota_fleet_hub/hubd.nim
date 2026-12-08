## `runquota-hubd`: the fleet hub's daemon and its operator commands
## (Fleet-Store § The hub's ingest, § CLI, § Deployment). The app is
## `runHubd(commandLineParams())`; everything is here so it is usable, and
## tested, as a library.
##
##   runquota-hubd serve --listen HOST:PORT --scratch DIR
##                       [--approved-extensions FILE] [connection]
##   runquota-hubd schema [--approved-extensions FILE] [connection]
##   runquota-hubd hosts add <fleet-name> --host-id ID [--role ROLE]
##                           [--daily-allowance-bytes N] [connection]
##   runquota-hubd hosts rebind <fleet-name> --host-id ID [connection]
##   runquota-hubd hosts list [connection]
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
## hub (§ Inserting by the lattice, "One writer"). A scrape of `/metrics`
## waits for an ingest in progress.
##
## THE COMPRESSED LIMIT AT THE SOCKET. The hub reads its requests itself
## (`readRequest`), bounded, rather than with `std/asynchttpserver`, whose
## chunked-body branch appends without limit before any handler runs (Nim
## 2.2.4, `asynchttpserver.nim`, the `hasChunkedEncoding` branch). A body is
## read only by its `Content-Length`; one over the compressed limit is
## answered 413 from that length, before the token is read, so it is neither
## recorded nor counted per host; any `Transfer-Encoding` is answered 411 (the
## wire contract). At most `maxConnections` requests are read at once, each
## within a deadline, so a slow or idle client holds a connection, never the
## hub. A body within the limit is checked by `handleIngest` like any other.
##
## `hosts add` prints the new token on stdout and nothing else, so it can be
## piped into the secret store; the hub keeps only its hash.

import std/[asyncdispatch, asyncnet, nativesockets, net, os, parseopt, posix,
  strutils, tables, times]

import ./approved
import ./clickhouse
import ./ddl
import ./registry
import ./service

const
  defaultEndpoint = "http://127.0.0.1:8123"
  defaultDatabase* = "runquota_fleet"
  usageText* = """usage:
  runquota-hubd serve --listen HOST:PORT --scratch DIR
                      [--approved-extensions FILE] [connection]
  runquota-hubd schema [--approved-extensions FILE] [connection]
  runquota-hubd hosts add <fleet-name> --host-id ID [--role ROLE]
                          [--daily-allowance-bytes N] [connection]
  runquota-hubd hosts rebind <fleet-name> --host-id ID [connection]
  runquota-hubd hosts list [connection]
connection: --clickhouse URL --clickhouse-user NAME
            --clickhouse-password-file PATH --database NAME"""

type
  HubdArgs = object
    words: seq[string]
    clickhouse, user, passwordFile, database: string
    listen, scratch, hostId, role, approvedFile: string
    dailyAllowanceBytes: int64

  UsageError = object of CatchableError

proc parseArgs(params: seq[string]): HubdArgs =
  result = HubdArgs(clickhouse: defaultEndpoint, user: "default",
    database: defaultDatabase, dailyAllowanceBytes: defaultDailyAllowanceBytes)
  # A non-empty `longNoVal` is what makes parseopt take `--key value` as
  # well as `--key=value`; no option here is a bare switch.
  var p = initOptParser(params, longNoVal = @["help"],
    allowWhitespaceAfterColon = false)
  for kind, key, value in p.getopt():
    case kind
    of cmdArgument:
      result.words.add(key)
    of cmdLongOption:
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
      of "daily-allowance-bytes":
        try: result.dailyAllowanceBytes = parseBiggestInt(value)
        except ValueError:
          raise newException(UsageError, "--daily-allowance-bytes: " & value)
      else:
        raise newException(UsageError, "unknown option --" & key)
    of cmdShortOption, cmdEnd:
      raise newException(UsageError, "unknown option -" & key)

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
    ## One request as `readRequest` read it.
    httpMethod*: string
    path*: string
      ## Without its query.
    headers*: Table[string, string]
      ## By lowercased name; a name given twice is refused.
    body*: string

const
  maxHeaderBytes = 16 * 1024
    ## The request line and every header together.
  maxHeaderLines = 64
  requestDeadlineMillis = 120_000
    ## A request not read in full by then is dropped unanswered.
  maxConnections* = 8
    ## Requests read at once; one more is answered 503 at once, so at most
    ## this many bodies are buffered.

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

proc readRequest*(client: AsyncSocket; maxBody: int64):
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
  request.path = parts[1].split('?')[0]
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
    if text.len == 0 or text.len > 19 or not text.allCharsInSet(Digits):
      return (request, plain(400, "bad Content-Length"))
    let declared = parseBiggestInt(text)
    if declared > maxBody:
      return (request, HubResponse(status: 413,
        contentType: "text/plain", body: "the body is over " & $maxBody &
          " bytes\n"))
    length = int(declared)
  elif request.httpMethod == "POST":
    return (request, plain(411, "a Content-Length is required"))
  if length > 0:
    request.body = await client.recv(length)
    if request.body.len != length:
      return (request, HubResponse(status: -1))
  (request, HubResponse(status: 0))

proc writeResponse(client: AsyncSocket; response: HubResponse) {.async.} =
  var head = "HTTP/1.1 " & $response.status & " " &
    reasonPhrase(response.status) & "\r\n"
  if response.contentType.len > 0:
    head.add("Content-Type: " & response.contentType & "\r\n")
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

proc route*(service: var HubService; request: HubRequest): HubResponse =
  ## The answer to one request: the wire contract's two endpoints and
  ## `/metrics`.
  let wanted =
    case request.path
    of "/v1/ingest": "POST"
    of "/v1/formats", "/metrics": "GET"
    else:
      return plain(404, "not found")
  if request.httpMethod != wanted:
    return plain(405, "method not allowed")
  case request.path
  of "/v1/ingest":
    service.handleIngest(request.header("Authorization"),
      request.header("Content-Type"), request.header(prunedHeaderName),
      request.body)
  of "/v1/formats": handleFormats()
  else: service.handleMetrics()

proc serveHub*(service: ref HubService; host: string; port: Port;
               announce: proc (host: string; port: Port) {.gcsafe.}) {.async.} =
  ## Answers requests on `host`:`port` until the process ends, one request
  ## per connection; `announce` is called with the bound address once the
  ## socket listens. Requests are READ concurrently, at most
  ## `maxConnections` at once, and HANDLED one at a time: `route` runs to
  ## its end without yielding.
  let server = newAsyncSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(port, host)
  server.listen()
  announce(host, server.getLocalAddr()[1])
  var open = 0
  proc serveOne(client: AsyncSocket) {.async.} =
    inc open
    defer:
      dec open
      client.close()
    if open > maxConnections:
      await client.writeResponse(plain(503, "busy"))
      return
    let reading = client.readRequest(service.maxCompressedBytes)
    if not await reading.withTimeout(requestDeadlineMillis):
      return
    let (request, refusal) = reading.read()
    if refusal.status < 0:
      return
    var response = refusal
    if refusal.status == 0:
      {.cast(gcsafe).}:
        response = route(service[], request)
    await client.writeResponse(response)
    if refusal.status != 0:
      await client.drain()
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

proc announceOnStdout(host: string; port: Port) =
  stdout.writeLine("listening on " & host & ":" & $port.int)
  stdout.flushFile()

proc runHubd*(params: seq[string]): int =
  ## The app: 0 on success, 1 on a failure, 2 on a usage error. Errors go to
  ## stderr.
  var args: HubdArgs
  try:
    args = parseArgs(params)
    let words = args.words
    if words.len == 0:
      raise newException(UsageError, "no command")
    case words[0]
    of "schema":
      if words.len != 1:
        raise newException(UsageError, "schema takes no argument")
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
      service[].checkRollups()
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
    else:
      raise newException(UsageError, "unknown command " & words[0])
    0
  except UsageError as error:
    stderr.writeLine("runquota-hubd: " & error.msg & "\n" & usageText)
    2
  except CatchableError as error:
    stderr.writeLine("runquota-hubd: " & error.msg)
    1
