## `runquota stats --fleet`: the local `stats` verbs over the fleet store,
## through the hub's read API.
##
## THE SAME ANSWER, BUILT BY THE SAME CODE. The hub answers each read with
## the `StatsResponseMessage` the local daemon would give for the same
## subject (`runquota_protocol/stats_json`). This module decodes it and
## hands it to `viewOfRanking`, `viewOfExport` and `viewOfSummary`, the
## builders a local answer goes through, so a fleet figure named like a
## local one is computed by the same code and means the same. What it adds
## is only what a fleet answer has and a local one does not: the hosts' fleet
## names and what a pooled answer combined.
##
## THE HUB IS REACHED THROUGH `curl` (`fleet_http`), with the reader token
## on curl's standard input, never its command line. A plain `http://` hub is
## accepted only on a loopback address, where no network carries the token.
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

import std/[json, os, strutils, tables, times, uri]

import runquota_core
import runquota_daemon/host_config
import runquota_protocol
import runquota_protocol/stats_json
import ./fleet_http
import ./stats

export fleet_http.FleetReply

const
  fleetHubEnv* = "RUNQUOTA_FLEET_HUB"
  readerTokenFileName* = "fleet-reader-token"
  fleetProbeLimit = 600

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

proc fleetHub*(hub: var string; error: var string): bool =
  ## The hub's base URL. `https://`, or `http://` on a loopback address.
  hub = getEnv(fleetHubEnv)
  if hub.len == 0:
    try:
      let host = readHostConfig()
      if host.ignoredReason.len > 0:
        error = "no fleet hub is configured: " & host.ignoredReason
        return false
      hub = host.fleetHub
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
  readTokenFile(path, "reader token", "ask the hub's operator for one " &
    "(runquota-hubd readers add NAME)", token, error)

const
  busyRetryBudgetMillis* = 30_000
    ## How long `fleetGet` keeps asking a hub that answers `refused-busy`.
  maxBusyWaitSeconds = 10
    ## The longest `Retry-After` honoured at once.

proc isRefusedBusy*(reply: FleetReply): bool =
  ## Whether the hub refused the read only because it was answering as many
  ## reads as it takes at once (`503 refused-busy`).
  if not reply.reached or reply.httpStatus != 503:
    return false
  try: parseJson(reply.body){"outcome"}.getStr("") == "refused-busy"
  except CatchableError: false

proc fleetGet*(hub, route: string; params: openArray[(string, string)];
               token: string;
               retryBudgetMillis = busyRetryBudgetMillis): FleetReply =
  ## One GET of the read API (`fleet_http.fleetRequest`). A BUSY HUB IS
  ## ASKED AGAIN: the hub refuses a read beyond the few it answers at once
  ## with `503 refused-busy` and a `Retry-After`, rather than queueing it,
  ## so the read is sent again after that many seconds (1 when absent, at
  ## most `maxBusyWaitSeconds`) for as long as `retryBudgetMillis` allows,
  ## 30 s by default. Then the last answer is returned as it came, and the
  ## caller reports it as it reports any unavailable hub (exit 4).
  let url = hub & route & (if params.len > 0: "?" & encodeQuery(params)
    else: "")
  let started = epochTime()
  while true:
    result = fleetRequest(url, ["Authorization: Bearer " & token])
    if not result.isRefusedBusy:
      return
    let wait = clamp(result.retryAfterSeconds, 1, maxBusyWaitSeconds)
    let spent = int((epochTime() - started) * 1000)
    if spent + wait * 1000 > retryBudgetMillis:
      return
    sleep(wait * 1000)

proc fleetOptionsProblem*(options: StatsOptions): string =
  ## A value the hub would refuse as `refused-parameter`, found before
  ## asking it, so it is a usage error (exit 2) rather than a failed hub.
  ## The bounds are the hub's.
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
