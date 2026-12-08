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
## THE COMPRESSED LIMIT AT THE SOCKET. The HTTP server reads no body over
## the compressed limit: it answers 413 from the request's length, before
## the token is read, so such a request is neither recorded nor counted per
## host (the wire contract says so). A body within the limit is checked by
## `handleIngest` like any other.
##
## `hosts add` prints the new token on stdout and nothing else, so it can be
## piped into the secret store; the hub keeps only its hash.

import std/[asyncdispatch, asynchttpserver, nativesockets, parseopt, strutils,
  times]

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

proc respond(request: Request; response: HubResponse) {.async.} =
  var headers = newHttpHeaders()
  if response.contentType.len > 0:
    headers["Content-Type"] = response.contentType
  await request.respond(HttpCode(response.status), response.body, headers)

proc header(request: Request; name: string): string =
  if request.headers.hasKey(name): request.headers[name, 0] else: ""

proc route*(service: var HubService; request: Request): HubResponse =
  ## The answer to one request: the wire contract's two endpoints and
  ## `/metrics`.
  let path = request.url.path
  let wanted =
    case path
    of "/v1/ingest": HttpPost
    of "/v1/formats", "/metrics": HttpGet
    else:
      return HubResponse(status: 404, contentType: "text/plain",
        body: "not found\n")
  if request.reqMethod != wanted:
    return HubResponse(status: 405, contentType: "text/plain",
      body: "method not allowed\n")
  case path
  of "/v1/ingest":
    service.handleIngest(request.header("Authorization"),
      request.header("Content-Type"), request.header(prunedHeaderName),
      request.body)
  of "/v1/formats": handleFormats()
  else: service.handleMetrics()

proc serveHub*(service: ref HubService; host: string; port: Port;
               announce: proc (host: string; port: Port) {.gcsafe.}) {.async.} =
  ## Answers requests on `host`:`port` until the process ends; `announce`
  ## is called with the bound address once the socket listens.
  let server = newAsyncHttpServer(
    maxBody = int(service.maxCompressedBytes))
  server.listen(port, host)
  announce(host, server.getPort())
  proc handle(request: Request) {.async, gcsafe.} =
    var response: HubResponse
    {.cast(gcsafe).}:
      response = route(service[], request)
    await request.respond(response)
  while true:
    if server.shouldAcceptRequest():
      await server.acceptRequest(handle)
    else:
      await sleepAsync(100)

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
