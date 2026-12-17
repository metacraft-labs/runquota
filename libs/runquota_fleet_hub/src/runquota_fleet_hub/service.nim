## The hub's HTTP surface as plain procedures: what `runquota-hubd` answers
## to `POST /v1/ingest`, `GET /v1/formats`, `GET /metrics` and the read
## routes `GET /v1/stats/top` and `GET /v1/stats/export`. The HTTP server
## around them only moves headers and bodies, so everything a host can send
## is tested here against a real ClickHouse, without a socket.
##
## ONE WRITER. `handleIngest` takes the service `var` and runs to the end:
## the caller runs one at a time for the whole hub (why: ONE WRITER in
## `ingest`). `runquota-hubd` calls it from its one event loop, which never
## runs two handlers at once. The read routes' ClickHouse work runs off that
## loop, on the read workers (`read_workers`); only their counting
## (`readResponse`) runs on it.
##
## WHAT IS RECORDED. Every artifact from an authenticated host is recorded
## in `ingest_batches` with its outcome, refused or accepted, except when
## the hub itself failed (`503 failed`), which is not the artifact's fault.
## A request without a known token is counted in `/metrics` by reason only:
## no host is known, and nothing it sent is kept, so an
## unauthenticated sender cannot make the hub store or log its bytes.
##
## WHAT IS LOGGED. Nothing here logs. A refusal's detail goes back to the
## host that shipped the artifact and may name ids; the hub stores only the
## reason and the digest, never the detail.

import std/[algorithm, json, monotimes, options, os, strutils, tables,
  tempfiles, times]

import runquota_observation_store
import ./approved
import ./benchmarks
import ./bench_read
import ./artifact
import ./clickhouse
import ./ingest
import ./read_api
import ./registry
import ./rollups
import runquota_zstd

const
  maxCompressedBytes* = 64'i64 * 1024 * 1024
    ## The compressed limit of a request body.
  unauthenticatedRefusal* = "refused-unauthenticated"
  tooLargeRefusal* = $arTooLarge
  malformedRefusal* = $arMalformed
  ingestSecondsBuckets = [0.1, 0.5, 1.0, 5.0, 15.0, 60.0, 300.0]
  zstdContentType = "application/zstd"
  prunedHeaderName* = "X-RunQuota-Unshipped-Pruned"

type
  HubResponse* = object
    status*: int
    contentType*: string
    body*: string
    retryAfterSeconds*: int
      ## Sent as `Retry-After` when above 0: a read refused as busy.

  HubMetrics = object
    batches: Table[(string, string), int64]
      ## (host, outcome); an unauthenticated request has host "".
    rowsInserted: Table[(string, string), int64]
      ## (host, table).
    unshippedPruned: Table[(string, string), int64]
    lastIngest: Table[string, float]
      ## Host to the Unix time of its last accepted artifact.
    reads: Table[(string, string), int64]
      ## (route, outcome) of each read request; never the reader's name,
      ## which the hub neither counts nor logs.
    ingestBuckets: array[ingestSecondsBuckets.len, int64]
    ingestCount: int64
    ingestSum: float

  HubService* = object
    ch*: ClickHouse
    scratchRoot*: string
      ## A directory private to the hub; each request gets a fresh one
      ## inside it, removed when it is answered.
    maxCompressedBytes*: int64
    maxArtifactBytes*: int64
    approved*: seq[ApprovedExtension]
      ## The extensions the operator approved (`approved`), whose tables
      ## the schema was created with.
    rollupDrift*: int64
      ## `rollups.rollupDrift` as last computed; -1 before it is, or when
      ## computing it failed.
    bench*: BenchSettings
      ## The organisation and GitHub's keys, for benchmark tokens
      ## (`benchmarks`).
    now*: proc (): int64 {.gcsafe.}
      ## Unix milliseconds; replaceable so a test can move to another day.
    metrics: HubMetrics

proc systemNowMillis(): int64 =
  int64(epochTime() * 1000)

proc newHubService*(ch: ClickHouse; scratchRoot: string): HubService =
  HubService(ch: ch, scratchRoot: scratchRoot,
    maxCompressedBytes: maxCompressedBytes, maxArtifactBytes: maxArtifactBytes,
    rollupDrift: -1, now: systemNowMillis)

proc jsonResponse(status: int; node: JsonNode): HubResponse =
  HubResponse(status: status, contentType: "application/json",
    body: $node)

proc statusOf*(outcome: string): int =
  ## The HTTP status the wire contract gives an outcome.
  if outcome == acceptedOutcome: 200
  elif outcome == unauthenticatedRefusal: 401
  elif outcome == tooLargeRefusal: 413
  elif outcome == $adHostQuota: 429
  elif outcome == internalFailure or outcome == interruptedRefusal: 503
  else: 422

proc refusalResponse(outcome, digest, detail: string): HubResponse =
  jsonResponse(statusOf(outcome), %*{"outcome": outcome, "digest": digest,
    "detail": detail})

proc count(metrics: var HubMetrics; host, outcome: string) =
  metrics.batches.mgetOrPut((host, outcome), 0) += 1

proc observeSeconds(metrics: var HubMetrics; seconds: float) =
  for i, bound in ingestSecondsBuckets:
    if seconds <= bound:
      metrics.ingestBuckets[i] += 1
  metrics.ingestCount += 1
  metrics.ingestSum += seconds

const maxPrunedTables = 64

proc parsePruned*(header: string; counts: var seq[(string, int64)]): bool =
  ## `<table>=<count>,…` (the wire contract); empty is no counters. False
  ## for anything else: a table that is not one an artifact ships (a stored
  ## table, or an `ext_*` one), a count that is not a non-negative integer,
  ## a table named twice, more than `maxPrunedTables` tables. The names
  ## become `/metrics` labels and `ingest_batches` keys, so a host must not
  ## be able to mint them.
  counts = @[]
  let text = header.strip()
  if text.len == 0:
    return true
  for part in text.split(','):
    let pair = part.strip().split('=')
    if pair.len != 2 or not isPlainIdentifier(pair[0]) or
        counts.len >= maxPrunedTables:
      return false
    if pair[0] notin storedTables() and
        not pair[0].startsWith(extensionTablePrefix):
      return false
    for (seen, _) in counts:
      if seen == pair[0]:
        return false
    var n = 0'i64
    try: n = parseBiggestInt(pair[1])
    except ValueError: return false
    if n < 0:
      return false
    counts.add((pair[0], n))
  true

proc bearerOf(authorization: string): string =
  const scheme = "Bearer "
  if authorization.len > scheme.len and
      authorization[0 ..< scheme.len].cmpIgnoreCase(scheme) == 0:
    authorization[scheme.len .. ^1].strip()
  else:
    ""

proc handleIngest*(service: var HubService; authorization, contentType,
                   unshippedPruned, body: string): HubResponse =
  ## `POST /v1/ingest` with the request's `Authorization`, `Content-Type`
  ## and `X-RunQuota-Unshipped-Pruned` header values ("" when absent) and its
  ## body. Never raises.
  let started = getMonoTime()
  var host: RegisteredHost
  try:
    let found = loadRegistry(service.ch).authenticate(bearerOf(authorization))
    if found.isNone:
      service.metrics.count("", unauthenticatedRefusal)
      return refusalResponse(unauthenticatedRefusal, "",
        "no known host token")
    host = found.get
  except CatchableError:
    # No host is known yet: say nothing about the hub's insides.
    service.metrics.count("", internalFailure)
    return refusalResponse(internalFailure, "", "the hub cannot serve now")

  let now = service.now()
  var batch = IngestBatch(fleetName: host.fleetName, hostId: host.hostId,
    receivedAtUnixMillis: now)
  # Refusals made here, before the artifact is read, are recorded here;
  # `ingestArtifact` records its own.
  proc refuse(service: var HubService; reason, detail: string): HubResponse =
    batch.outcome = reason
    try:
      service.ch.recordBatch(batch)
    except CatchableError as error:
      service.metrics.count(host.fleetName, internalFailure)
      return refusalResponse(internalFailure, batch.digest, error.msg)
    service.metrics.count(host.fleetName, reason)
    refusalResponse(reason, batch.digest, detail)

  if contentType.split(';')[0].strip().toLowerAscii != zstdContentType:
    return service.refuse(malformedRefusal,
      "the body must be " & zstdContentType)
  if body.len > service.maxCompressedBytes:
    return service.refuse(tooLargeRefusal, "the body is over " &
      $service.maxCompressedBytes & " bytes")
  var pruned: seq[(string, int64)]
  if not parsePruned(unshippedPruned, pruned):
    return service.refuse(malformedRefusal,
      "unreadable " & prunedHeaderName & " header")
  # An extension the hub has no table for is counted where its rows go,
  # under `carried_extension_rows`, so a host cannot mint a label per name.
  var approvedNames: seq[string] = @[]
  for a in service.approved:
    approvedNames.add(a.table.name)
  var folded: seq[(string, int64)] = @[]
  for (table, n) in pruned:
    let key =
      if table.startsWith(extensionTablePrefix) and table notin approvedNames:
        carriedExtensionTable
      else: table
    var found = false
    for entry in folded.mitems:
      if entry[0] == key:
        entry[1] += n
        found = true
    if not found:
      folded.add((key, n))
  pruned = folded

  var scratch = ""
  try:
    createDir(service.scratchRoot)
    scratch = createTempDir("ingest_", "", service.scratchRoot)
  except CatchableError as error:
    service.metrics.count(host.fleetName, internalFailure)
    return refusalResponse(internalFailure, "", error.msg)
  defer:
    try: removeDir(scratch)
    except CatchableError: discard

  let artifactPath = scratch / "artifact.sqlite"
  var written = 0'i64
  case decompressToFile(body, artifactPath, service.maxArtifactBytes, written)
  of zsOk: discard
  of zsTooLarge:
    batch.artifactBytes = written
    return service.refuse(tooLargeRefusal, "the artifact is over " &
      $service.maxArtifactBytes & " bytes decompressed")
  of zsMalformed:
    return service.refuse(malformedRefusal, "the body is not one zstd frame")

  let work = scratch / "work"
  var outcome: IngestResult
  try:
    createDir(work)
    outcome = ingestArtifact(service.ch, host, artifactPath, work, now,
      unshippedPruned = pruned, approved = service.approved,
      bench = service.bench)
  except CatchableError as error:
    # ClickHouse unreachable, a full disk: the hub's failure, not the
    # artifact's. Not recorded; the host resends after its backoff.
    service.metrics.count(host.fleetName, internalFailure)
    return refusalResponse(internalFailure, "", error.msg)

  service.metrics.observeSeconds(
    float((getMonoTime() - started).inMilliseconds) / 1000.0)
  if outcome.refusal.len > 0:
    service.metrics.count(host.fleetName, outcome.refusal)
    return refusalResponse(outcome.refusal, outcome.digest, outcome.detail)

  service.metrics.count(host.fleetName, acceptedOutcome)
  service.metrics.lastIngest[host.fleetName] = float(now) / 1000.0
  var tables = newJObject()
  for t in outcome.tables:
    tables[t.table] = %*{"inserted": t.inserted, "skipped": t.skipped}
    service.metrics.rowsInserted.mgetOrPut((host.fleetName, t.table), 0) +=
      int64(t.inserted)
  for (table, n) in pruned:
    service.metrics.unshippedPruned.mgetOrPut((host.fleetName, table), 0) += n
  jsonResponse(200, %*{"outcome": acceptedOutcome, "digest": outcome.digest,
    "tables": tables})

proc checkRollups*(service: var HubService) =
  ## Recomputes `rollupDrift` (the nightly job). A failure leaves it -1, so
  ## the gauge disappears rather than reading as no drift.
  try:
    service.rollupDrift = rollupDrift(service.ch, service.now())
  except CatchableError:
    service.rollupDrift = -1

proc handleFormats*(): HubResponse =
  ## `GET /v1/formats`: the schema versions this hub reads.
  var versions = newJArray()
  for v in minimumArtifactVersion .. spineSchemaVersion:
    versions.add(%v)
  jsonResponse(200, %*{"artifact_format": fleetArtifactFormat,
    "versions": versions})

proc labelValue(value: string): string =
  ## A Prometheus label value: `\`, `"` and newline escaped
  ## (https://prometheus.io/docs/instrumenting/exposition_formats/).
  for c in value:
    case c
    of '\\': result.add("\\\\")
    of '"': result.add("\\\"")
    of '\n': result.add("\\n")
    else: result.add(c)

proc renderPairs(lines: var seq[string]; name, help, kind, first,
                 second: string; values: Table[(string, string), int64]) =
  lines.add("# HELP " & name & " " & help)
  lines.add("# TYPE " & name & " " & kind)
  var keys: seq[(string, string)] = @[]
  for key in values.keys:
    keys.add(key)
  keys.sort()
  for key in keys:
    lines.add(name & "{" & first & "=\"" & labelValue(key[0]) & "\"," &
      second & "=\"" & labelValue(key[1]) & "\"} " & $values[key])

proc handleMetrics*(service: HubService): HubResponse =
  ## `GET /metrics` in Prometheus's text format: the counters since the hub
  ## started.
  let m = service.metrics
  var lines: seq[string] = @[]
  lines.renderPairs("runquota_hub_ingest_batches_total",
    "Artifacts received, by host and outcome; host is empty when no host " &
    "token was presented.", "counter", "host", "outcome", m.batches)
  lines.renderPairs("runquota_hub_rows_inserted_total",
    "Rows inserted, by host and table.", "counter", "host", "table",
    m.rowsInserted)
  lines.renderPairs("runquota_hub_unshipped_pruned_total",
    "Rows a host pruned before shipping them, as its accepted artifacts " &
    "reported.", "counter", "host", "table", m.unshippedPruned)
  lines.add("# HELP runquota_hub_last_ingest_timestamp_seconds " &
    "When each host's last artifact was accepted.")
  lines.add("# TYPE runquota_hub_last_ingest_timestamp_seconds gauge")
  var hosts: seq[string] = @[]
  for h in m.lastIngest.keys:
    hosts.add(h)
  hosts.sort()
  for h in hosts:
    lines.add("runquota_hub_last_ingest_timestamp_seconds{host=\"" &
      labelValue(h) & "\"} " & $m.lastIngest[h])
  lines.add("# HELP runquota_hub_ingest_seconds How long an ingest took.")
  lines.add("# TYPE runquota_hub_ingest_seconds histogram")
  for i, bound in ingestSecondsBuckets:
    lines.add("runquota_hub_ingest_seconds_bucket{le=\"" & $bound & "\"} " &
      $m.ingestBuckets[i])
  lines.add("runquota_hub_ingest_seconds_bucket{le=\"+Inf\"} " &
    $m.ingestCount)
  lines.add("runquota_hub_ingest_seconds_sum " & $m.ingestSum)
  lines.add("runquota_hub_ingest_seconds_count " & $m.ingestCount)
  lines.renderPairs("runquota_hub_reads_total",
    "Read API requests, by route and outcome.", "counter", "route",
    "outcome", m.reads)
  if service.rollupDrift >= 0:
    lines.add("# HELP runquota_hub_rollup_drift Rollup keys of the last " &
      $driftDays & " days that differ from the base tables.")
    lines.add("# TYPE runquota_hub_rollup_drift gauge")
    lines.add("runquota_hub_rollup_drift " & $service.rollupDrift)
  HubResponse(status: 200, contentType: "text/plain; version=0.0.4",
    body: lines.join("\n") & "\n")

proc readResponse*(service: var HubService; route: string;
                   outcome: ReadOutcome): HubResponse =
  ## The answer to a read route, counted in `/metrics` by route and outcome.
  ## A refusal's body names its reason and, for a parameter, which one;
  ## never a value the request carried. `runquota-hubd` gets `outcome` from
  ## its read workers (`read_workers`), so it calls this on its event loop,
  ## where the counters live.
  service.metrics.reads.mgetOrPut((route, outcome.reason), 0) += 1
  if outcome.status == 200:
    HubResponse(status: 200, contentType: "application/json",
      body: outcome.body)
  else:
    var response = jsonResponse(outcome.status, %*{"outcome": outcome.reason,
      "detail": outcome.detail})
    response.retryAfterSeconds = outcome.retryAfterSeconds
    response

proc handleReadRequest*(service: var HubService; route, query,
                        authorization: string): HubResponse =
  ## A read route (`read_api.handleRead`) answered on the calling thread,
  ## then counted (`readResponse`). For library use and the tests;
  ## `runquota-hubd` answers reads on its read workers instead, so that
  ## none waits on ClickHouse on the event loop.
  service.readResponse(route,
    service.ch.handleRead(route, query, authorization))

proc handleBenchReadRequest*(service: var HubService; route, query,
                             authorization: string): HubResponse =
  ## A benchmark read (`bench_read.handleBenchRead`) answered on the
  ## calling thread, then counted like the other reads (`readResponse`).
  ## For library use and the tests; `runquota-hubd` answers benchmark reads
  ## on its read workers too.
  service.readResponse(route, service.ch.handleBenchRead(route, query,
    authorization, service.bench, service.now()))
