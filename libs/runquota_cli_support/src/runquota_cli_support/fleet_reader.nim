## `runquota stats --fleet`: the local `stats` verbs over the fleet store,
## through the hub's read API (Fleet-Store § The read API, § CLI).
##
## THE SAME ANSWER, BUILT BY THE SAME CODE. The hub answers each read with
## the `StatsResponseMessage` the local daemon would give for the same
## subject (`runquota_protocol/stats_json`). This module decodes it and
## hands it to `viewOfRanking`, `viewOfExport` and `viewOfSummary`, the
## builders a local answer goes through, so a fleet figure named like a
## local one is computed by the same code (FS-6). What it adds is only what
## a fleet answer has and a local one does not: the hosts' fleet names and
## what a pooled answer combined.
##
## THE HUB IS REACHED THROUGH `curl`. The `runquota` binary wraps every
## leased command, and linking a TLS library into it would load that library
## at every start, so it links none; it runs the system's `curl` for the one
## request. The reader token goes to curl in a header read from its standard
## input (`-H @-`), never on its command line, where any local user could
## read it. A plain `http://` hub is accepted only on a loopback address,
## where no network carries the token.
##
## WHERE THE HUB AND THE TOKEN ARE.
## * The hub: `$RUNQUOTA_FLEET_HUB`, else `[fleet] hub` in the host
##   configuration.
## * The token: `$XDG_CONFIG_HOME/runquota/fleet-reader-token`
##   (`getConfigDir()`), mode 0600. On POSIX a token file that its group or
##   others may read is refused, as `ssh` refuses a readable key.
##
## STATUSES ARE THE LOCAL ONES. No hub answered, or it failed, is
## `daemon-unreachable` worded for the hub; a `401` or `403` is `denied`;
## both exit 4, an instrument that is not working, never an empty result.

import std/[json, os, osproc, streams, strutils, tables, uri]

import runquota_core
import runquota_daemon/host_config
import runquota_protocol
import runquota_protocol/stats_json
import ./stats

const
  fleetHubEnv* = "RUNQUOTA_FLEET_HUB"
  readerTokenFileName* = "fleet-reader-token"
  curlTimeoutSeconds = 90
  fleetProbeLimit = 600

type
  FleetReply* = object
    reached*: bool
      ## Whether a hub answered at all.
    httpStatus*: int
    body*: string
    failure*: string
      ## Why no hub answered, or what curl said.

proc isFleetName*(name: string): bool =
  ## The hub's rule for a fleet name (`runquota-hubd hosts add`).
  if name.len == 0 or name.len > 128 or
      name[0] notin {'a'..'z', 'A'..'Z', '0'..'9'}:
    return false
  for c in name:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '.', '_', '-', ':'}:
      return false
  true

proc readerTokenPath*(): string =
  getConfigDir() / "runquota" / readerTokenFileName

proc isLoopbackHttp(url: string): bool =
  let u = parseUri(url)
  u.scheme == "http" and u.hostname in ["127.0.0.1", "localhost", "::1",
    "[::1]"]

proc fleetHub*(hub: var string; error: var string): bool =
  ## The hub's base URL. `https://`, or `http://` on a loopback address.
  hub = getEnv(fleetHubEnv)
  if hub.len == 0:
    try:
      hub = readHostConfig().fleetHub
    except CatchableError as e:
      error = "the host configuration could not be read: " & e.msg
      return false
  if hub.len == 0:
    error = "no fleet hub is configured: set [fleet] hub in the host " &
      "configuration, or " & fleetHubEnv
    return false
  let scheme = parseUri(hub).scheme
  if scheme != "https" and not isLoopbackHttp(hub):
    error = "the fleet hub " & hub & " is not an https:// URL (plain " &
      "http is accepted only on a loopback address)"
    return false
  hub.removeSuffix('/')
  true

proc readReaderToken*(path: string; token: var string;
                      error: var string): bool =
  ## The reader token at `path`, refused when others may read it.
  if not fileExists(path):
    error = "no reader token at " & path & ": ask the hub's operator " &
      "for one (runquota-hubd readers add NAME)"
    return false
  when defined(posix):
    let perms = getFilePermissions(path)
    if perms * {fpGroupRead, fpGroupWrite, fpOthersRead,
                fpOthersWrite} != {}:
      error = "the reader token " & path & " may be read by others; " &
        "chmod 600 it"
      return false
  try:
    token = readFile(path).strip()
  except IOError as e:
    error = "the reader token " & path & " could not be read: " & e.msg
    return false
  if token.len == 0 or '\n' in token or '\r' in token:
    error = "the reader token " & path & " is not one token"
    return false
  true

proc fleetGet*(hub, route: string; params: openArray[(string, string)];
               token: string): FleetReply =
  ## One GET of the read API, through `curl`. The body and the HTTP status
  ## come back; a curl failure (no hub, TLS, timeout) is `reached = false`.
  let url = hub & route & (if params.len > 0: "?" & encodeQuery(params)
                           else: "")
  let marker = "\n--runquota-http-status:"
  # `-q` FIRST: curl reads no `.curlrc`, whose options (a trace file, a
  # proxy, an output file) could write the token somewhere or move the body.
  # A loopback `http` hub is reached directly, never through a proxy that
  # `http_proxy` names: the token travels unencrypted there.
  var args = @["-q", "--silent", "--show-error", "--max-time",
    $curlTimeoutSeconds, "--proto", "=https,http", "--header", "@-",
    "--write-out", marker & "%{http_code}"]
  if isLoopbackHttp(hub):
    args.add(["--noproxy", "*"])
  args.add(["--", url])
  var process: Process
  try:
    process = startProcess("curl", args = args, options = {poUsePath})
  except OSError as e:
    return FleetReply(failure: "curl could not be started: " & e.msg)
  try:
    let input = process.inputStream
    input.write("Authorization: Bearer " & token & "\n")
    input.close()
    # curl's own messages go to stderr and never into the body. They are
    # short (`--silent --show-error`), so reading stdout first cannot fill
    # the stderr pipe.
    let output = process.outputStream.readAll()
    let messages = process.errorStream.readAll()
    let code = process.waitForExit()
    let at = output.rfind(marker)
    if code != 0 or at < 0:
      return FleetReply(failure: "curl failed (exit " & $code & "): " &
        messages.strip())
    var status = 0
    try:
      status = parseInt(output[at + marker.len .. ^1].strip())
    except ValueError:
      return FleetReply(failure: "curl reported no HTTP status")
    FleetReply(reached: status != 0, httpStatus: status,
      body: output[0 ..< at],
      failure: if status == 0: "the hub did not answer" else: "")
  finally:
    process.close()

proc fleetOptionsProblem*(options: StatsOptions): string =
  ## A value the hub would refuse as `refused-parameter`, found before
  ## asking it, so it is a usage error (exit 2) rather than a failed hub.
  ## The bounds are the hub's (Fleet-Store § The read API, "Parameters").
  for host in options.hosts:
    if not isFleetName(host):
      return "--host " & host & " is not a fleet name: 1 to 128 of " &
        "letters, digits, '.', '_', '-' and ':', starting with a letter " &
        "or digit"
  if options.statsKey.len > 4096:
    return "the stats key is longer than 4096 bytes"
  if options.hardware.len > 2048:
    return "--hardware is longer than 2048 bytes"
  if options.repository.len > 2048:
    return "--repository is longer than 2048 bytes"
  ""

proc queryParams*(options: StatsOptions; keyOnly = false;
                  probe = false): seq[(string, string)] =
  ## The read API parameters for `options`. `keyOnly` drops every filter
  ## but the key, for the widened probe.
  if options.statsKey.len > 0:
    result.add(("key", options.statsKey))
  if not keyOnly:
    for host in options.hosts:
      result.add(("host", host))
    if options.hardware.len > 0:
      result.add(("hardware", options.hardware))
    if options.repository.len > 0:
      result.add(("repository", options.repository))
    if options.pool.len > 0 and options.verb == svTop:
      result.add(("pool", options.pool))
  let limit =
    if probe: uint32(fleetProbeLimit)
    else: min(options.limit, uint32(fleetProbeLimit))
  if limit > 0'u32:
    result.add(("limit", $limit))

proc refusalDetail(body: string): string =
  try:
    let node = parseJson(body)
    node{"outcome"}.getStr("") & ": " & node{"detail"}.getStr("")
  except CatchableError:
    body.strip()

proc fleetView*(options: StatsOptions): StatsAnswerView =
  ## The fleet's answer to `options`, as the view the local renderers
  ## consume.
  var hub, token, error = ""
  if not fleetHub(hub, error) or
      not readReaderToken(readerTokenPath(), token, error):
    return hubUnreachableView(options, error)
  let route =
    if options.verb == svTop: "/v1/stats/top" else: "/v1/stats/export"
  let reply = fleetGet(hub, route, queryParams(options), token)
  if not reply.reached:
    return hubUnreachableView(options, "no fleet hub answered at " & hub &
      ": " & reply.failure)
  if reply.httpStatus in [401, 403]:
    return hubUnreachableView(options, refusalDetail(reply.body), asDenied)
  if reply.httpStatus != 200:
    return hubUnreachableView(options, "the fleet hub answered HTTP " &
      $reply.httpStatus & ": " & refusalDetail(reply.body))
  var document: StatsDocument
  if not decodeStatsDocument(reply.body, document, error):
    return hubUnreachableView(options, "the fleet hub's answer could not " &
      "be read: " & error)
  let empty = document.response.rankings.len == 0 and
    document.response.extensionRows.len == 0
  var probe = 0
  if empty:
    # The widened question, as locally: the key alone, counted through the
    # ranking. Only ever upgrades unknown-key to no-rows-in-scope.
    let widened = fleetGet(hub, "/v1/stats/top",
      queryParams(options, keyOnly = true, probe = true), token)
    var wide: StatsDocument
    if widened.reached and widened.httpStatus == 200 and
        decodeStatsDocument(widened.body, wide, error):
      for entry in wide.response.rankings:
        probe += int(min(entry.sampleCount, uint64(high(int32))))
  result =
    case options.verb
    of svTop: viewOfRanking(options, document.response, probe)
    of svExport: viewOfExport(options, document.response, probe)
    of svSummary: viewOfSummary(options, document.response, probe)
    of svCapture: hubUnreachableView(options, "capture has no fleet form")
  result.fleet = true
  result.hostNames = document.hosts
  if options.verb == svTop:
    result.pool = if document.pooled: options.pool else: ""
    result.pooledHostIds = document.pooledHostIds
    result.pooledHardwareIds = document.pooledHardwareIds
  elif options.verb == svSummary:
    result.pool = options.pool
