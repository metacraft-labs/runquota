## The hub's benchmark reads (docs/database.md, "Benchmark records"):
## `GET /v1/bench/baseline` and `GET /v1/bench/history`.
##
## WHO READS. A GitHub Actions OIDC token requested for the audience
## `runquota-hub/read` reads its own repository only (the operator's
## `bench_repositories` entry of its `repository_id`): its signature, issuer,
## audience, organisation and expiry are checked, the expiry against the
## hub's clock. A reader token reads any repository, named by the
## `repository` parameter, which an OIDC token may not carry.
##
## WHAT A BASELINE READS: attested `measure` records of mainline pushes
## (`event_name` push, `ref` among the repository's mainline refs, and both
## `job_workflow_ref`, the file that defines the job, and `workflow_ref`, the
## workflow the run started from, among its allowed workflows, a list that
## is never empty), of the suite, from a host the operator
## approved in the class the `hardware` parameter's identity projects to;
## the first attempt of each commit, the newest `runs` commits by the
## push's `iat`; per metric, the median. History lists every approved
## class's records, re-runs included, newest first.
##
## THE REQUEST'S VALUES (suite, repository, hardware, metric) reach
## ClickHouse as an external table (`clickhouse.selectWithExternal`), never
## in a statement's text; the statement is fixed. The selection and the
## medians are computed here from the candidate rows.

import std/[algorithm, json, options, sequtils, strutils, tables, uri]

import runquota_core/identity_ids
import runquota_core/jwt
import runquota_protocol
import ./benchmarks
import ./clickhouse
import ./read_api
import ./rowbinary

const
  baselineRoute* = "/v1/bench/baseline"
  historyRoute* = "/v1/bench/history"
  benchRoutes* = [baselineRoute, historyRoute]
  defaultBaselineRuns* = 10
  minBaselineRuns* = 3
  maxBaselineRuns* = 50
  defaultHistoryLimit* = 50
  maxHistoryLimit* = 600

type
  BenchRequest* = object
    suite*, hardware*, metric*, repository*: string
    runs*, limit*: int

  BenchCandidate = object
    hostId, recordId, sha, fleetName, osVersion, kernelVersion, class: string
    iat, attempt: int64
    values: OrderedTable[string, (float64, string)]
      ## metric -> (value, direction)

proc refuse(status: int; reason, detail: string): ReadOutcome =
  ReadOutcome(status: status, reason: reason, detail: detail)

proc parseBenchQuery*(route, query: string; request: var BenchRequest;
                      error: var string): bool =
  ## The route's parameters, each at most once; an unknown one, a repeated
  ## one or a value out of range is refused, naming the parameter.
  request = BenchRequest(runs: defaultBaselineRuns,
    limit: defaultHistoryLimit)
  var seen: seq[string] = @[]
  for (key, value) in decodeQuery(query):
    if key in seen:
      error = "parameter " & key & " is repeated"
      return false
    seen.add(key)
    if value.len > 512:
      error = "parameter " & key & " is too long"
      return false
    case key
    of "suite": request.suite = value
    of "hardware": request.hardware = value
    of "metric": request.metric = value
    of "repository": request.repository = value
    of "runs":
      if route != baselineRoute:
        error = "parameter runs is for " & baselineRoute
        return false
      try: request.runs = parseInt(value)
      except ValueError:
        error = "parameter runs is not a number"
        return false
      if request.runs notin minBaselineRuns .. maxBaselineRuns:
        error = "parameter runs is from " & $minBaselineRuns & " to " &
          $maxBaselineRuns
        return false
    of "limit":
      if route != historyRoute:
        error = "parameter limit is for " & historyRoute
        return false
      try: request.limit = parseInt(value)
      except ValueError:
        error = "parameter limit is not a number"
        return false
      if request.limit notin 1 .. maxHistoryLimit:
        error = "parameter limit is from 1 to " & $maxHistoryLimit
        return false
    else:
      error = "unknown parameter " & key
      return false
  if request.suite.len == 0:
    error = "parameter suite is required"
    return false
  if route == baselineRoute and request.hardware.len == 0:
    error = "parameter hardware is required"
    return false
  true

proc authorizeBenchRead*(ch: ClickHouse; authorization: string;
                         settings: BenchSettings; nowUnixMillis: int64;
                         githubRepositoryId: var int64): ReadOutcome =
  ## 200 for a reader token (`githubRepositoryId` 0) or a valid OIDC read
  ## token (`githubRepositoryId` its repository).
  githubRepositoryId = 0
  const scheme = "Bearer "
  let bearer = if authorization.startsWith(scheme):
      authorization[scheme.len .. ^1].strip() else: ""
  if bearer.count('.') != 2:
    return ch.authorizeRead(authorization)
  let parts = parseJwt(bearer)
  if not parts.parsed or parts.alg != "RS256":
    return refuse(401, refusedUnauthenticated, "not a token the hub reads")
  # The keys under the same once-a-minute bound as ingest: a read naming
  # an unknown key causes at most one fetch a minute, whoever sends it. A
  # read token is live, so its key must be one GitHub publishes now (seen
  # within two hours).
  let keys = ch.currentKeys(settings, [parts.kid], nowUnixMillis).keys
  if not keys.hasKey(parts.kid):
    return refuse(401, refusedUnauthenticated, "the token does not verify")
  let key = keys[parts.kid]
  if key.seenAtUnixMillis < nowUnixMillis - 2 * keyRefreshMillis or
      not key.signatureVerifies(parts.signingInput, parts.signature):
    return refuse(401, refusedUnauthenticated, "the token does not verify")
  let exp = parts.intClaim("exp")
  if parts.stringClaim("iss") != some(githubIssuer) or
      readAudience notin parts.audiences or exp.isNone or
      exp.get * 1000 <= nowUnixMillis or settings.githubOwnerId == 0 or
      parts.intClaim("repository_owner_id") != some(settings.githubOwnerId):
    return refuse(401, refusedUnauthenticated,
      "the token is not a live read token of this organisation")
  let repository = parts.intClaim("repository_id")
  if repository.isNone:
    return refuse(401, refusedUnauthenticated, "the token names no repository")
  githubRepositoryId = repository.get
  ReadOutcome(status: 200, reason: "ok")

const candidateStatement = "SELECT e.host_id AS host_id, e.record_id AS " &
  "record_id, e.sha AS sha, e.iat AS iat, e.run_attempt AS run_attempt, " &
  "e.fleet_name AS fleet_name, e.os_version AS os_version, " &
  "e.kernel_version AS kernel_version, e.cls AS cls, res.metric AS metric, " &
  "res.direction AS direction, res.value AS value FROM (" &
  # The newest eligible records, bounded here: the results of no more than
    # `cap` records are ever read, however long the suite's history.
  "SELECT r.host_id AS host_id, r.record_id AS record_id, a.sha AS sha, " &
  "a.iat AS iat, a.run_attempt AS run_attempt, fn.fleet_name AS " &
  "fleet_name, hw.os_version AS os_version, hw.kernel_version AS " &
  "kernel_version, hw.cls AS cls " &
  "FROM benchmark_records AS r FINAL " &
  "INNER JOIN benchmark_attestations AS a FINAL ON a.host_id = r.host_id " &
  "AND a.record_id = r.record_id " &
  "INNER JOIN (SELECT h.hardware_id AS hardware_id, any(" & benchClassExpr &
  ") AS cls, any(h.os_version) AS os_version, any(h.kernel_version) AS " &
  "kernel_version FROM hardware_identities AS h FINAL GROUP BY " &
  "h.hardware_id) AS hw ON hw.hardware_id = r.hardware_id " &
  "INNER JOIN v_fleet_names AS fn ON fn.host_id = r.host_id " &
  "INNER JOIN (SELECT fleet_name, bench_class FROM bench_hosts FINAL WHERE " &
  "revoked = 0) AS bh ON bh.fleet_name = fn.fleet_name AND " &
  "bh.bench_class = hw.cls " &
  "INNER JOIN (SELECT github_repository_id, repository_id, mainline_refs, " &
  "workflows FROM bench_repositories FINAL WHERE removed = 0) AS br ON " &
  "br.github_repository_id = a.github_repository_id " &
  "WHERE r.attested = 1 AND r.mode = 'measure' AND a.event_name = 'push' " &
  "AND has(br.mainline_refs, a.ref) AND " &
  "has(br.workflows, a.job_workflow_ref) AND " &
  "has(br.workflows, a.workflow_ref) " &
  "AND br.repository_id = (SELECT repository_id FROM req) " &
  "AND r.task_id IN (SELECT task_id FROM tasks FINAL WHERE kind = 'bench' " &
  "AND name = (SELECT suite FROM req) AND repository_id = (SELECT " &
  "repository_id FROM req)) " &
  "AND ((SELECT hardware_id FROM req) = '' OR hw.cls = (SELECT any(" &
  benchClassExpr & ") FROM hardware_identities AS h WHERE h.hardware_id = " &
  "(SELECT hardware_id FROM req))) " &
  "ORDER BY a.iat DESC, r.host_id, r.record_id LIMIT {cap:UInt32}) AS e " &
  "INNER JOIN benchmark_results AS res FINAL ON res.host_id = e.host_id " &
  "AND res.record_id = e.record_id " &
  "WHERE (SELECT metric FROM req) = '' OR res.metric = (SELECT metric FROM " &
  "req) FORMAT JSONEachRow SETTINGS max_execution_time = 30"

const classStatement = "SELECT any(" & benchClassExpr & ") AS class FROM " &
  "hardware_identities AS h WHERE h.hardware_id = (SELECT hardware_id FROM " &
  "req) FORMAT JSONEachRow"

proc requestTable(repositoryId: string; request: BenchRequest;
                  withHardware: bool): string =
  var w: RowBinaryWriter
  w.putString(repositoryId)
  w.putString(request.suite)
  w.putString(if withHardware: request.hardware else: "")
  w.putString(request.metric)
  w.buf

const requestColumns = [("repository_id", "String"), ("suite", "String"),
  ("hardware_id", "String"), ("metric", "String")]

proc candidates(ch: ClickHouse; repositoryId: string; request: BenchRequest;
                withHardware: bool; cap: int): seq[BenchCandidate] =
  ## The newest `cap` eligible records and their results. `cap` is the
  ## statement's one typed parameter, a number.
  let answer = ch.selectWithExternal(candidateStatement,
    [readOnlyParam, ("param_cap", $cap),
     ("max_result_rows", $(cap * benchmarkResultsMax)),
     ("result_overflow_mode", "throw")], "req", requestColumns,
    requestTable(repositoryId, request, withHardware))
  var byRecord = initOrderedTable[string, BenchCandidate]()
  for row in jsonRows(answer):
    let key = row["host_id"].getStr & "/" & row["record_id"].getStr
    if not byRecord.hasKey(key):
      byRecord[key] = BenchCandidate(hostId: row["host_id"].getStr,
        recordId: row["record_id"].getStr, sha: row["sha"].getStr,
        iat: int64Of(row["iat"]), attempt: int64Of(row["run_attempt"]),
        fleetName: row["fleet_name"].getStr,
        osVersion: row["os_version"].getStr,
        kernelVersion: row["kernel_version"].getStr, class: row["cls"].getStr)
    byRecord[key].values[row["metric"].getStr] = (row["value"].getFloat,
      row["direction"].getStr)
  toSeq(byRecord.values)

proc newestFirst(a, b: BenchCandidate): int =
  result = cmp(b.iat, a.iat)
  if result == 0:
    result = cmp(a.hostId & "/" & a.recordId, b.hostId & "/" & b.recordId)

proc median*(values: seq[float64]): float64 =
  ## The median: the middle value, or the mean of the two middle ones.
  var sorted = values
  sorted.sort()
  let n = sorted.len
  if n == 0: 0.0
  elif n mod 2 == 1: sorted[n div 2]
  else: (sorted[n div 2 - 1] + sorted[n div 2]) / 2.0

proc baselineDocument*(found: seq[BenchCandidate]; request: BenchRequest;
                       class: string): JsonNode =
  ## The first attempt of each commit, the newest `runs` commits, and per
  ## metric the median of their values.
  var first = initTable[string, BenchCandidate]()
  for c in found:
    if not first.hasKey(c.sha) or c.attempt < first[c.sha].attempt or
        (c.attempt == first[c.sha].attempt and c.iat < first[c.sha].iat):
      first[c.sha] = c
  var chosen = toSeq(first.values)
  chosen.sort(newestFirst)
  if chosen.len > request.runs:
    chosen.setLen(request.runs)
  var metrics = newJArray()
  var names: seq[string] = @[]
  for c in chosen:
    for m in c.values.keys:
      if m notin names:
        names.add(m)
  names.sort()
  for m in names:
    var values: seq[float64] = @[]
    var commits = newJArray()
    var direction = ""
    for c in chosen:
      if c.values.hasKey(m):
        values.add(c.values[m][0])
        direction = c.values[m][1]
        commits.add(%c.sha)
    metrics.add(%*{"metric": m, "direction": direction,
      "median": median(values), "count": values.len, "commits": commits})
  %*{"suite": request.suite, "class": class, "runs": request.runs,
    "metrics": metrics}

proc historyDocument*(found: seq[BenchCandidate]; request: BenchRequest):
    JsonNode =
  ## Every class's records, newest first, at most `limit` per class.
  var byClass = initOrderedTable[string, seq[BenchCandidate]]()
  for c in found:
    byClass.mgetOrPut(c.class, @[]).add(c)
  var classes = newJArray()
  var names = toSeq(byClass.keys)
  names.sort()
  for class in names:
    var records = byClass[class]
    records.sort(newestFirst)
    if records.len > request.limit:
      records.setLen(request.limit)
    var rows = newJArray()
    for c in records:
      var values = newJObject()
      for m, v in c.values:
        values[m] = %v[0]
      rows.add(%*{"sha": c.sha, "iat": c.iat, "attempt": c.attempt,
        "host": c.fleetName, "os_version": c.osVersion,
        "kernel_version": c.kernelVersion, "values": values})
    classes.add(%*{"class": class, "records": rows})
  %*{"suite": request.suite, "classes": classes}

proc handleBenchRead*(ch: ClickHouse; route, query, authorization: string;
                      settings: BenchSettings; nowUnixMillis: int64):
                      ReadOutcome =
  ## One bench read: authorized, its parameters read, then run. A
  ## ClickHouse failure is `503` and says nothing of the request's values.
  try:
    var githubRepositoryId = 0'i64
    let auth = ch.authorizeBenchRead(authorization, settings, nowUnixMillis,
      githubRepositoryId)
    if auth.status != 200:
      return auth
    var request: BenchRequest
    var error = ""
    if not parseBenchQuery(route, query, request, error):
      return refuse(400, refusedParameter, error)
    var repositoryId = ""
    if githubRepositoryId != 0:
      if request.repository.len > 0:
        return refuse(400, refusedParameter, "parameter repository is for " &
          "reader tokens; an OIDC token reads its own repository")
      let repositories = ch.loadBenchRepositories()
      if not repositories.hasKey(githubRepositoryId):
        return refuse(403, "refused-repository",
          "the token's repository is not registered for benchmarks")
      repositoryId = repositories[githubRepositoryId].repositoryId
    else:
      # A canonical remote as the CLI sends it, or a URL that has one.
      let canonical =
        if request.repository.len == 0: none(string)
        elif isCanonicalRemote(request.repository): some(request.repository)
        else: canonicalRemote(request.repository)
      if canonical.isNone:
        return refuse(400, refusedParameter,
          "parameter repository is required with a reader token")
      repositoryId = repositoryId(canonical.get)
    if route == baselineRoute:
      let classRows = jsonRows(ch.selectWithExternal(classStatement,
        [readOnlyParam], "req", requestColumns,
        requestTable(repositoryId, request, true)))
      let class = if classRows.len == 1: classRows[0]["class"].getStr else: ""
      # Room for re-runs: a commit's later attempts are read and set aside.
      let found = ch.candidates(repositoryId, request, true,
        request.runs * 8)
      ReadOutcome(status: 200, reason: "ok",
        body: $baselineDocument(found, request, class))
    else:
      let found = ch.candidates(repositoryId, request, false,
        min(request.limit * 16, 10_000))
      ReadOutcome(status: 200, reason: "ok",
        body: $historyDocument(found, request))
  except ClickHouseError, ValueError, KeyError, BenchToolError, JsonParsingError:
    var outcome = refuse(503, "failed", "the fleet store could not answer")
    outcome.failure = getCurrentExceptionMsg()
    outcome
