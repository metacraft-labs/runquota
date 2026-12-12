## `runquota fleet ship [--now] [--backfill-since DATE]`: the fleet shipper,
## a short-lived process a timer starts on every host that ships
## (docs/database.md, "Shipping to the fleet store").
##
## IT KEEPS NO STATE. The cursor, the backoff and the deferral live in the
## daemon's store; the shipper reads them from `runquota fleet status
## --json` and writes them back through `AckExport`. Each run:
##
## 1. Exits quietly when the host does not ship, or when the next attempt is
##    not due yet (unless `--now`).
## 2. With `--backfill-since DATE`, has the daemon journal this host's rows
##    since that UTC date (`BackfillJournal`) first.
## 3. Asks for the next artifacts (`ExportSince`). `fleet export deferred`
##    (`[fleet] defer-while-leased` while a lease is held) is not a failure:
##    it exits 0. Nor is `fleet export not ready` (a daemon that has just
##    started and is still opening its store): the next run asks again.
## 4. Compresses each artifact with zstd and POSTs it to the hub's
##    `/v1/ingest` with the host's bearer token and the pruned counts.
## 5. When every artifact of the batch is answered 2xx, acknowledges the
##    batch's last `seq`; up to `maxBatches` batches a run.
## 6. On any failure, deletes the batch's artifacts, records the failure and
##    the next attempt (5 minutes, doubling to an hour) through `AckExport`
##    without moving the cursor, and exits 1. The next attempt resends the
##    whole batch, which the hub's idempotent inserts make harmless.
##
## THE HUB IS TRUSTED THROUGH ITS PINNED AUTHORITY ONLY. An `https://` hub
## is contacted with `[fleet] hub-ca-file` as the only certificate
## authority (`fleet_http`); without one the shipper refuses to ship and
## records why. A plain `http://` hub is accepted only on a loopback
## address, which the host file already enforces.
##
## IT RUNS AS THE DAEMON'S ACCOUNT. Exports are host-administrator only,
## and the artifacts are written into the daemon's private spool, which
## the shipper reads and then deletes.

import std/[json, options, os, strutils, times]

import runquota_client
import runquota_protocol
import runquota_zstd
import ./fleet_http

const
  ingestRoute* = "/v1/ingest"
  prunedHeader* = "X-RunQuota-Unshipped-Pruned"
    ## The hub's header for the pruned counts (`table=rows,...`).
  maxBatches* = 20
    ## Batches a run ships at most; the timer's next run takes the rest.
  firstBackoffMillis* = 5'i64 * 60 * 1000
  maxBackoffMillis* = 60'i64 * 60 * 1000
  postTimeoutSeconds = 300
    ## A POST's bound: an artifact is at most a few megabytes compressed.
  deferredMarker* = "fleet export deferred"
    ## The daemon's stable refusal text for a deferred export.
  notReadyMarker* = "fleet export not ready"
    ## The daemon's stable refusal text while its store is still being
    ## opened (just after it starts).

type
  ShipOptions* = object
    now*: bool
      ## Ignore the backoff's next attempt.
    backfillSince*: Option[int64]
      ## `--backfill-since`, as UTC milliseconds.

  ShipSettings = object
    hub, tokenFile, caFile: string
    consecutiveFailures: int64
    nextAttemptAtUnixMillis: Option[int64]

proc backoffMillis*(consecutiveFailures: int64): int64 =
  ## The wait before the next attempt after `consecutiveFailures` failures
  ## in a row (at least 1): 5 minutes, doubling, at most an hour.
  result = firstBackoffMillis
  var n = max(1'i64, consecutiveFailures)
  while n > 1 and result < maxBackoffMillis:
    result *= 2
    dec n
  result = min(result, maxBackoffMillis)

proc parseShipDate*(text: string; unixMillis: var int64): bool =
  ## `--backfill-since`'s DATE, `YYYY-MM-DD`, as that UTC midnight.
  try:
    let day = parse(text, "yyyy-MM-dd", utc())
    unixMillis = day.toTime.toUnix * 1000
    unixMillis >= 0
  except TimeParseError, ValueError:
    false

proc parseShipArgs*(args: openArray[string]; options: var ShipOptions;
                    error: var string): bool =
  ## The words after `fleet ship`.
  var i = 0
  while i < args.len:
    case args[i]
    of "--now":
      options.now = true
    of "--backfill-since":
      if i + 1 >= args.len:
        error = "--backfill-since needs a DATE (YYYY-MM-DD, UTC)"
        return false
      var since = 0'i64
      if not parseShipDate(args[i + 1], since):
        error = "--backfill-since: not a YYYY-MM-DD date: " & args[i + 1]
        return false
      options.backfillSince = some(since)
      inc i
    else:
      error = "unknown argument to fleet ship: " & args[i]
      return false
    inc i
  true

proc nowMillis(): int64 =
  (epochTime() * 1000).int64

proc readSettings(client: var RunQuotaClient; settings: var ShipSettings;
                  configured: var bool; error: var string): bool =
  ## `[fleet]` and the backoff, from the daemon (`fleet status --json`).
  let fleet =
    try: parseJson(client.inspectionJson("observations")){"observations"}{
      "fleet"}
    except JsonParsingError, ValueError:
      error = "the daemon's fleet state is not JSON"
      return false
  if fleet.isNil or fleet.kind != JObject:
    error = "the daemon reports no fleet state (it predates the fleet store)"
    return false
  configured = fleet{"configured"}.getBool and fleet{"fleet_ship"}.getBool
  settings.hub = fleet{"hub"}.getStr
  settings.tokenFile = fleet{"token_file"}.getStr
  settings.caFile = fleet{"hub_ca_file"}.getStr
  let store = fleet{"store"}
  if not store.isNil and store.kind == JObject:
    settings.consecutiveFailures = store{"consecutive_failures"}.getBiggestInt
    let next = store{"next_attempt_at_unix_millis"}
    if not next.isNil and next.kind == JInt:
      settings.nextAttemptAtUnixMillis = some(next.getBiggestInt)
  true

proc prunedValue(counts: seq[(string, uint64)]): string =
  var parts: seq[string] = @[]
  for (table, rows) in counts:
    parts.add(table & "=" & $rows)
  parts.join(",")

proc removeArtifacts(paths: openArray[string]) =
  for path in paths:
    for file in [path, path & ".zst"]:
      try: removeFile(file)
      except OSError: discard

proc refusedWith(client: RunQuotaClient; e: ref RunQuotaClientError;
                 marker: string): bool =
  ## Whether the daemon's refusal is the stable text `marker`.
  e.msg.startsWith(marker) or client.lastDiagnostic.message.startsWith(marker)

proc recordFailure(client: var RunQuotaClient; settings: ShipSettings;
                   why: string): bool {.discardable.} =
  ## The cursor stays; the failure and the next attempt are recorded. The
  ## wait follows the failures in a row: after a batch this run
  ## acknowledged, the daemon's count restarted at zero, and so does this.
  ## True when the daemon refused the record as not ready (its store is
  ## still being opened): nothing was recorded, and the run is "not now".
  let failures = settings.consecutiveFailures + 1
  let next = nowMillis() + backoffMillis(failures)
  try:
    client.ackExport(AckExportMessage(failed: true, error: why,
      nextAttemptAtUnixMillis: uint64(next)))
  except RunQuotaClientError as e:
    if client.refusedWith(e, notReadyMarker):
      return true
    stderr.writeLine("runquota fleet ship: could not record the failure: " &
      e.msg)

proc postArtifact(settings: ShipSettings; token: string; path: string;
                  pruned: string; why: var string): bool =
  ## One artifact, compressed and POSTed. True on a 2xx.
  let compressed = path & ".zst"
  try:
    writeFile(compressed, compressZstd(readFile(path)))
  except IOError, OSError, ValueError:
    why = "could not compress " & path & ": " & getCurrentExceptionMsg()
    return false
  var headers = @["Authorization: Bearer " & token,
    "Content-Type: application/zstd"]
  if pruned.len > 0:
    headers.add(prunedHeader & ": " & pruned)
  let reply = fleetRequest(settings.hub.strip(chars = {'/'},
    leading = false) & ingestRoute, headers, bodyFile = compressed,
    caFile = settings.caFile, timeoutSeconds = postTimeoutSeconds)
  if not reply.reached:
    why = "the hub was not reached: " & reply.failure
    return false
  if reply.httpStatus div 100 != 2:
    why = "the hub refused the artifact (HTTP " & $reply.httpStatus & "): " &
      reply.body.strip()[0 ..< min(reply.body.strip().len, 300)]
    return false
  true

when defined(windows):
  proc getCurrentProcess(): pointer {.stdcall, dynlib: "kernel32",
    importc: "GetCurrentProcess".}
  proc setPriorityClass(process: pointer; class: uint32): int32 {.stdcall,
    dynlib: "kernel32", importc: "SetPriorityClass".}
  const processModeBackgroundBegin = 0x00100000'u32
    ## Lowers this process's CPU, I/O and memory priority to background:
    ## https://learn.microsoft.com/windows/win32/api/processthreadsapi/nf-processthreadsapi-setpriorityclass

proc enterBackgroundPriority() =
  ## On Windows the scheduled task can lower only the CPU priority, so the
  ## shipper lowers its own I/O to very low, as `nice 19` with idle I/O and
  ## `taskpolicy -b` do on Linux and macOS. Best effort: a refusal leaves
  ## the task's priority. It covers this process (the export's reads and
  ## the compression), not the `curl` it starts, which background mode is
  ## not passed to: curl runs at the task's below-normal CPU priority, and
  ## its own I/O is the network and one artifact read.
  when defined(windows):
    discard setPriorityClass(getCurrentProcess(), processModeBackgroundBegin)

proc runFleetShip*(args: openArray[string]): int =
  ## The `runquota fleet ship` verb: 0 shipped or nothing to do, 1 failed
  ## (recorded for the next attempt), 2 a usage error.
  var options: ShipOptions
  var error = ""
  if not parseShipArgs(args, options, error):
    stderr.writeLine("runquota fleet ship: " & error)
    return 2
  enterBackgroundPriority()
  var client: RunQuotaClient
  try:
    client = connectDefault()
  except CatchableError as e:
    stderr.writeLine("runquota fleet ship: no daemon: " & e.msg)
    return 1
  defer: client.close()
  var settings: ShipSettings
  var configured = false
  if not client.readSettings(settings, configured, error):
    stderr.writeLine("runquota fleet ship: " & error)
    return 1
  if not configured:
    echo "runquota fleet ship: this host does not ship (no [fleet], or " &
      "fleet-ship is off)"
    return 0
  if not options.now and settings.nextAttemptAtUnixMillis.isSome and
      settings.nextAttemptAtUnixMillis.get > nowMillis():
    echo "runquota fleet ship: the next attempt is not due yet"
    return 0
  # What would make every POST fail is recorded before anything is
  # exported.
  if settings.hub.len == 0:
    error = "[fleet] has no hub"
  elif not settings.hub.startsWith("https://") and
      not isLoopbackHttp(settings.hub):
    # The host file refuses this too; checked again here, on the URL as
    # curl will parse it, because the token travels unencrypted.
    error = "[fleet] hub " & settings.hub & " is neither https:// nor " &
      "http:// on a loopback address"
  elif settings.hub.startsWith("https://") and settings.caFile.len == 0:
    error = "[fleet] hub is https:// but hub-ca-file is not set: the " &
      "shipper trusts only that certificate authority"
  elif settings.tokenFile.len == 0:
    error = "[fleet] has no token-file"
  var token = ""
  if error.len == 0:
    discard readTokenFile(settings.tokenFile, "host token", "ask the " &
      "hub's operator for one (runquota-hubd hosts add NAME --host-id ID)",
      token, error)
  if error.len > 0:
    stderr.writeLine("runquota fleet ship: " & error)
    if client.recordFailure(settings, error):
      # Reported, and recorded by the next run once the store is open.
      echo "runquota fleet ship: not ready: the daemon is still opening " &
        "its store"
      return 0
    return 1
  if options.backfillSince.isSome:
    try:
      let filled = client.backfillJournal(options.backfillSince.get)
      echo "runquota fleet ship: backfilled ", filled.entries,
        " journal entries", (if filled.oldestStartedAtUnixMillis > 0:
          "; the store holds rows from " &
          $fromUnix(filled.oldestStartedAtUnixMillis div 1000).utc
        else: "; the store holds no rows of this host")
    except RunQuotaClientError as e:
      if client.refusedWith(e, notReadyMarker):
        echo "runquota fleet ship: not ready: the daemon is still opening " &
          "its store; run it again shortly"
        return 0
      stderr.writeLine("runquota fleet ship: the backfill failed: " & e.msg)
      return 1
  var shipped = 0
  for batch in 0 ..< maxBatches:
    var answer: ExportAnswerMessage
    try:
      answer = client.exportSince()
    except RunQuotaClientError as e:
      if client.refusedWith(e, deferredMarker):
        echo "runquota fleet ship: deferred: a lease is live"
        return 0
      if client.refusedWith(e, notReadyMarker):
        echo "runquota fleet ship: not ready: the daemon is still opening " &
          "its store"
        return 0
      client.recordFailure(settings, "export: " & e.msg)
      stderr.writeLine("runquota fleet ship: the export failed: " & e.msg)
      return 1
    var paths: seq[string] = @[]
    for artifact in answer.artifacts:
      paths.add(artifact.path)
    let pruned = prunedValue(answer.unshippedPruned)
    var why = ""
    for path in paths:
      if not postArtifact(settings, token, path, pruned, why):
        break
    removeArtifacts(paths)
    if why.len > 0:
      client.recordFailure(settings, why)
      stderr.writeLine("runquota fleet ship: " & why)
      return 1
    if answer.lastSeq > 0:
      try:
        client.ackExport(AckExportMessage(seq: answer.lastSeq))
        settings.consecutiveFailures = 0
      except RunQuotaClientError as e:
        stderr.writeLine("runquota fleet ship: the hub holds the batch, " &
          "but the acknowledgement failed: " & e.msg)
        return 1
    shipped += paths.len
    if not answer.remaining:
      break
  echo "runquota fleet ship: shipped ", shipped, " artifact(s)"
  0

proc runFleetShare*(args: openArray[string]): int =
  ## `runquota fleet share on|off`: the caller's own consent to ship their
  ## rows to the fleet store (docs/database.md, "Shipping to the fleet
  ## store"). ``off`` also has the rows shipped so far erased from the fleet
  ## store, by the next ship. 0 done, 1 refused or failed, 2 a usage error.
  if args.len != 1 or args[0] notin ["on", "off"]:
    stderr.writeLine("usage: runquota fleet share on|off")
    return 2
  var client: RunQuotaClient
  try:
    client = connectDefault()
  except CatchableError as e:
    stderr.writeLine("runquota fleet share: no daemon: " & e.msg)
    return 1
  defer: client.close()
  let answer =
    try: client.shareConsent(args[0] == "on")
    except RunQuotaClientError as e:
      var why = e.msg
      if client.lastDiagnostic.detail.len > 0:
        why.add(" (" & client.lastDiagnostic.detail & ")")
      stderr.writeLine("runquota fleet share: " & why)
      return 1
  if answer.sharing:
    echo "runquota fleet share: your rows started since ",
      $fromUnix(answer.sinceUnixMillis div 1000).utc,
      " ship to the fleet store"
  else:
    echo "runquota fleet share: your rows do not ship to the fleet store"
  if answer.erasurePending:
    echo "runquota fleet share: the rows of yours shipped before are to be " &
      "erased from the fleet store; the next ship asks for it"
  0
