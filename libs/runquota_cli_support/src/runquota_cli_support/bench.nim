## `runquota bench record`: a benchmark run's results, recorded through the
## local daemon with the CI job's OIDC token (docs/database.md, "Benchmark
## records").
##
## THE INTERCHANGE FILE is the continuous-benchmarking policy's JSON array:
## one object per metric with `name`, `unit`, `value`, `samples` and
## `shape`, and optionally `direction`, `verdict`, `condition_gap` and
## `extra`. An entry without `direction` takes `--direction`; with neither,
## the whole file is refused, naming the entries, as is a metric named twice
## or an entry missing a required field.
##
## THE TOKEN. In GitHub Actions, with `id-token: write`, the job's OIDC
## token is requested for the audience `runquota-hub/attest/<host_id>`, the
## host whose daemon records it, through `curl` with the request token on
## curl's standard input (`fleet_http`). The daemon refuses a token that has
## expired, names another host, or was used, and the fleet hub verifies its
## signature (https://docs.github.com/en/actions/security-for-github-actions/security-hardening-your-deployments/about-security-hardening-with-openid-connect).

import std/[json, options, os, osproc, strutils, tables, uri]

import runquota_client
import runquota_core/identity_ids
import runquota_core/jwt
import runquota_protocol

import ./fleet_http
import ./fleet_reader

type
  BenchFile* = object
    results*: seq[BenchmarkResultWire]
    problems*: seq[string]
      ## Why the file is refused; empty when it is not.

const benchUsage* = "usage: runquota bench record --suite NAME " &
  "[--direction smaller|bigger] [--mode measure|correctness] FILE.json"

proc parseBenchFile*(text: string; defaultDirection: Option[bool]): BenchFile =
  ## The interchange file's entries, or every reason it is refused.
  ## ``defaultDirection`` is `--direction` (`true` for `bigger`).
  var root: JsonNode
  try:
    root = parseJson(text)
  except CatchableError as e:
    result.problems.add("the file is not JSON: " & e.msg)
    return
  if root.kind != JArray:
    result.problems.add("the file is not a JSON array of entries")
    return
  if root.len == 0:
    result.problems.add("the file has no entries")
    return
  var seen: seq[string] = @[]
  var undirected: seq[string] = @[]
  for i, entry in root.elems:
    let label = "entry " & $(i + 1)
    if entry.kind != JObject:
      result.problems.add(label & " is not an object")
      continue
    proc text(key: string): Option[string] =
      if entry.hasKey(key) and entry[key].kind == JString:
        some(entry[key].getStr) else: none(string)
    let name = text("name")
    if name.isNone or name.get.len == 0:
      result.problems.add(label & " has no name")
      continue
    let named = label & " (" & name.get & ")"
    if name.get in seen:
      result.problems.add(named & " names a metric named before")
      continue
    seen.add(name.get)
    var e = BenchmarkResultWire(metric: name.get)
    let unit = text("unit")
    if unit.isNone:
      result.problems.add(named & " has no unit")
    else:
      e.unit = unit.get
    if not entry.hasKey("value") or entry["value"].kind notin {JInt, JFloat}:
      result.problems.add(named & " has no numeric value")
    else:
      e.value = entry["value"].getFloat
    if not entry.hasKey("samples") or entry["samples"].kind != JInt or
        entry["samples"].getBiggestInt < 1:
      result.problems.add(named & " has no samples (a whole number, 1 or " &
        "more)")
    else:
      e.samples = uint64(entry["samples"].getBiggestInt)
    let shape = text("shape")
    if shape.isNone or shape.get.len == 0:
      result.problems.add(named & " has no shape")
    else:
      e.shape = shape.get
    let direction = text("direction")
    if direction.isSome:
      case direction.get
      of "smaller": e.bigger = false
      of "bigger": e.bigger = true
      else:
        result.problems.add(named & " has direction " & direction.get &
          ", not smaller or bigger")
    elif defaultDirection.isSome:
      e.bigger = defaultDirection.get
    else:
      undirected.add(name.get)
    e.verdict = text("verdict").get("")
    e.conditionGap = text("condition_gap").get("")
    e.extra = text("extra").get("")
    for (field, value, limit) in [("unit", e.unit, benchmarkTextMax),
        ("shape", e.shape, benchmarkTextMax),
        ("verdict", e.verdict, benchmarkTextMax),
        ("condition_gap", e.conditionGap, benchmarkTextMax),
        ("extra", e.extra, benchmarkExtraMax)]:
      if value.len > limit:
        result.problems.add(named & ": " & field & " is over " & $limit &
          " bytes")
    if e.metric.len > benchmarkTextMax:
      result.problems.add(named & ": the name is over " & $benchmarkTextMax &
        " bytes")
    result.results.add(e)
  if undirected.len > 0:
    result.problems.add("no direction for " & undirected.join(", ") &
      ": give each entry \"direction\", or pass --direction")
  if result.results.len > benchmarkResultsMax:
    result.problems.add("at most " & $benchmarkResultsMax & " entries, not " &
      $result.results.len)

proc gitOutput(args: openArray[string]): string =
  try:
    let (output, code) = execCmdEx(quoteShellCommand(@["git"] & @args))
    if code == 0: output.strip() else: ""
  except CatchableError:
    ""

proc benchRepository*(): string =
  ## The suite's repository as a canonical remote: GitHub Actions'
  ## `GITHUB_SERVER_URL`/`GITHUB_REPOSITORY`, else the checkout's `origin`.
  ## "" when neither gives one.
  let repository = getEnv("GITHUB_REPOSITORY")
  if repository.len > 0:
    let server = getEnv("GITHUB_SERVER_URL", "https://github.com")
    let remote = canonicalRemote(server & "/" & repository)
    if remote.isSome:
      return remote.get
  let origin = gitOutput(["remote", "get-url", "origin"])
  if origin.len > 0:
    let remote = canonicalRemote(origin)
    if remote.isSome:
      return remote.get
  ""

proc requestOidcToken*(audience: string; token, detail: var string): bool =
  ## The job's OIDC token for ``audience``, from GitHub Actions' token
  ## endpoint (`ACTIONS_ID_TOKEN_REQUEST_URL`, authorised by
  ## `ACTIONS_ID_TOKEN_REQUEST_TOKEN`). False with the reason when the
  ## endpoint is not offered (no `id-token: write`) or did not answer.
  let url = getEnv("ACTIONS_ID_TOKEN_REQUEST_URL")
  let bearer = getEnv("ACTIONS_ID_TOKEN_REQUEST_TOKEN")
  if url.len == 0 or bearer.len == 0:
    detail = "no OIDC token endpoint (the job lacks id-token: write)"
    return false
  let joined = url & (if '?' in url: "&" else: "?") & "audience=" &
    encodeUrl(audience)
  let reply = fleetRequest(joined, ["Authorization: bearer " & bearer])
  if not reply.reached or reply.httpStatus != 200:
    detail = "the OIDC token endpoint did not answer: " &
      (if reply.reached: "HTTP " & $reply.httpStatus else: reply.failure)
    return false
  try:
    let parsed = parseJson(reply.body)
    if parsed.kind == JObject and parsed.hasKey("value") and
        parsed["value"].kind == JString:
      token = parsed["value"].getStr
      return token.len > 0
  except CatchableError:
    discard
  detail = "the OIDC token endpoint's answer has no token"
  false

proc runBenchRecord*(args: openArray[string]): int =
  ## `runquota bench record`: 0 recorded, 1 refused or failed (no daemon,
  ## capture off, a refused token or record), 2 a usage or input error.
  var suite = ""
  var file = ""
  var direction = none(bool)
  var correctness = false
  var i = 0
  while i < args.len:
    let arg = args[i]
    case arg
    of "--suite", "--direction", "--mode":
      if i + 1 >= args.len:
        stderr.writeLine(benchUsage)
        return 2
      let value = args[i + 1]
      inc i, 2
      case arg
      of "--suite": suite = value
      of "--direction":
        if value notin ["smaller", "bigger"]:
          stderr.writeLine("runquota bench record: --direction is smaller " &
            "or bigger")
          return 2
        direction = some(value == "bigger")
      else:
        if value notin ["measure", "correctness"]:
          stderr.writeLine("runquota bench record: --mode is measure or " &
            "correctness")
          return 2
        correctness = value == "correctness"
    else:
      if arg.startsWith("-") or file.len > 0:
        stderr.writeLine(benchUsage)
        return 2
      file = arg
      inc i
  if suite.len == 0 or file.len == 0:
    stderr.writeLine(benchUsage)
    return 2
  if not validTaskContent("bench", suite):
    stderr.writeLine("runquota bench record: " & suite &
      " is not a valid suite name")
    return 2
  var text = ""
  try:
    text = readFile(file)
  except CatchableError as e:
    stderr.writeLine("runquota bench record: cannot read " & file & ": " &
      e.msg)
    return 2
  let parsed = parseBenchFile(text, direction)
  if parsed.problems.len > 0:
    for problem in parsed.problems:
      stderr.writeLine("runquota bench record: " & file & ": " & problem)
    return 2
  let repository = benchRepository()
  if repository.len == 0:
    stderr.writeLine("runquota bench record: no repository: neither " &
      "GITHUB_REPOSITORY nor the checkout's origin names one")
    return 2
  var client: RunQuotaClient
  try:
    client = connectDefault()
  except CatchableError as e:
    stderr.writeLine("runquota bench record: no daemon: " & e.msg &
      " (a benchmark is recorded with its hardware, which the daemon " &
      "knows)")
    return 1
  defer: client.close()
  if not client.supportsRecordBenchmark():
    stderr.writeLine("runquota bench record: the daemon cannot record " &
      "benchmarks (protocol minor " & $client.capabilities.protocolMinor &
      ", needs " & $RecordBenchmarkMinor & ")")
    return 1
  var token = ""
  if getEnv("ACTIONS_ID_TOKEN_REQUEST_URL").len > 0:
    var hostId = ""
    try:
      let status = parseJson(client.inspectionJson("status"))
      if status.kind == JObject and status{"host_id"}.kind == JString:
        hostId = status["host_id"].getStr
    except CatchableError:
      discard
    if hostId.len == 0:
      stderr.writeLine("runquota bench record: the daemon reports no " &
        "host id (capture off?)")
      return 1
    var detail = ""
    if not requestOidcToken(attestAudience(hostId), token, detail):
      stderr.writeLine("runquota bench record: recording unattested: " &
        detail)
      token = ""
  var session = client.registerSession("runquota-bench", "1",
    project = "", entryPoint = "bench")
  defer: session.closeSession()
  let taskId = session.declareTask(repository, "bench", suite)
  if taskId.len == 0:
    stderr.writeLine("runquota bench record: the daemon would not take " &
      "the suite " & suite & " of " & repository)
    return 1
  let commit = getEnv("GITHUB_SHA", gitOutput(["rev-parse", "HEAD"]))
  let gitRef = getEnv("GITHUB_REF",
    gitOutput(["symbolic-ref", "--quiet", "HEAD"]))
  let recorded =
    try:
      session.recordBenchmark(RecordBenchmarkMessage(taskId: taskId,
        runId: getEnv("RUNQUOTA_RUN_ID"), gitCommit: commit, gitRef: gitRef,
        correctness: correctness, oidcJwt: token, results: parsed.results))
    except RunQuotaClientError as e:
      var why = e.msg
      if client.lastDiagnostic.detail.len > 0:
        why.add(" (" & client.lastDiagnostic.detail & ")")
      stderr.writeLine("runquota bench record: " & why)
      return 1
  echo "runquota bench record: ", parsed.results.len, " results of ", suite,
    " recorded as ", recorded.recordId, " on host ", recorded.hostId,
    ", hardware ", recorded.hardwareId,
    (if recorded.attestable: ", with a token for the hub to attest"
      else: ", unattested")
  0

# ---------------------------------------------------------------------------
# `runquota bench compare` and `runquota bench history`
# ---------------------------------------------------------------------------

const
  compareUsage* = "usage: runquota bench compare --suite NAME " &
    "[--baseline-runs N] [--threshold P% | --threshold-from-extra] FILE.json"
  historyUsage* = "usage: runquota bench history --suite NAME " &
    "[--metric M] [--repository R] [--limit N] [--json]"
  baselineFloor* = 3
    ## Fewer attested results than this in the class: no baseline.
  defaultThresholdPercent* = 120.0

type
  CompareOutcome* = object
    exitCode*: int
      ## 0 no regression, 1 a regression, 3 no baseline.
    markdown*: string
    regressions*: seq[string]

proc thresholdFromExtra*(extra: string; fallback: float64): float64 =
  ## The policy's per-metric `alert-threshold=NNN%` token, clamped to
  ## [105 %, 120 %]; `fallback` when the entry has none.
  for token in extra.splitWhitespace():
    if token.startsWith("alert-threshold=") and token.endsWith("%"):
      try:
        let value = parseFloat(token["alert-threshold=".len ..< token.len - 1])
        return clamp(value, 105.0, 120.0)
      except ValueError:
        discard
  fallback

proc compareBench*(suite, runnerOs: string;
                   entries: seq[BenchmarkResultWire]; baseline: JsonNode;
                   thresholdPercent: float64;
                   fromExtra: bool): CompareOutcome =
  ## The comparison of a run's `entries` with the hub's `baseline`
  ## document: a metric regresses when it is past the threshold in its
  ## recorded direction. Its markdown begins with the comment marker the
  ## workflow finds its comment by.
  var byMetric = initTable[string, JsonNode]()
  if baseline.kind == JObject:
    for m in baseline{"metrics"}.getElems():
      byMetric[m{"metric"}.getStr] = m
  result.markdown = "<!-- runquota-bench:" & suite & ":" & runnerOs &
    " -->\n### Benchmark `" & suite & "`\n\n" &
    "| metric | value | baseline (median of n) | change | |\n" &
    "|---|---|---|---|---|\n"
  var compared = 0
  for e in entries:
    let threshold =
      if fromExtra: thresholdFromExtra(e.extra, thresholdPercent)
      else: thresholdPercent
    if not byMetric.hasKey(e.metric) or
        byMetric[e.metric]{"count"}.getInt < baselineFloor:
      let n = if byMetric.hasKey(e.metric): byMetric[e.metric]{"count"}.getInt
              else: 0
      result.markdown.add("| " & e.metric & " | " & $e.value & " " & e.unit &
        " | none (" & $n & " of " & $baselineFloor & ") | | UNMET |\n")
      continue
    inc compared
    let m = byMetric[e.metric]
    let median = m{"median"}.getFloat
    let bigger = m{"direction"}.getStr == "bigger"
    let change = if median == 0.0: 0.0 else: e.value / median * 100.0
    let regressed =
      if median == 0.0: false
      elif bigger: e.value * threshold / 100.0 < median
      else: change > threshold
    if regressed:
      result.regressions.add(e.metric)
    result.markdown.add("| " & e.metric & " | " & $e.value & " " & e.unit &
      " | " & $median & " (" & $m{"count"}.getInt & ") | " &
      formatFloat(change, ffDecimal, 1) & "% | " &
      (if regressed: "REGRESSION (" & (if bigger: "bigger" else: "smaller") &
        " is better, threshold " & formatFloat(threshold, ffDecimal, 0) &
        "%)" else: "ok") & " |\n")
  result.exitCode =
    if result.regressions.len > 0: 1
    elif compared == 0: 3
    else: 0

proc readToken(audience: string; token, detail: var string): bool =
  ## The job's OIDC token for `audience` in GitHub Actions, else the reader
  ## token; false with why when neither is at hand.
  if getEnv("ACTIONS_ID_TOKEN_REQUEST_URL").len > 0:
    return requestOidcToken(audience, token, detail)
  readReaderToken(readerTokenPath(), token, detail)

proc daemonHardwareId(): string =
  try:
    var client = connectDefault()
    defer: client.close()
    let status = parseJson(client.inspectionJson("status"))
    if status.kind == JObject and status{"hardware_id"}.kind == JString:
      return status["hardware_id"].getStr
  except CatchableError:
    discard
  ""

proc runBenchCompare*(args: openArray[string]): int =
  ## `runquota bench compare`: 0 no regression, 1 a regression, 3 no
  ## baseline, 4 comparison unavailable (no token, no hub, no daemon), 2 a
  ## usage or input error. The markdown comment goes to stdout either way.
  var suite, file = ""
  var runs = 10
  var threshold = defaultThresholdPercent
  var fromExtra = false
  var i = 0
  while i < args.len:
    let arg = args[i]
    case arg
    of "--threshold-from-extra":
      fromExtra = true
      inc i
    of "--suite", "--baseline-runs", "--threshold":
      if i + 1 >= args.len:
        stderr.writeLine(compareUsage)
        return 2
      let value = args[i + 1]
      inc i, 2
      case arg
      of "--suite": suite = value
      of "--baseline-runs":
        try: runs = parseInt(value)
        except ValueError: runs = 0
        if runs notin 3 .. 50:
          stderr.writeLine("runquota bench compare: --baseline-runs is 3 " &
            "to 50")
          return 2
      else:
        try: threshold = parseFloat(value.strip(chars = {'%'}))
        except ValueError: threshold = 0.0
        if threshold <= 100.0:
          stderr.writeLine("runquota bench compare: --threshold is a " &
            "percentage above 100%, such as 120%")
          return 2
    else:
      if arg.startsWith("-") or file.len > 0:
        stderr.writeLine(compareUsage)
        return 2
      file = arg
      inc i
  if suite.len == 0 or file.len == 0:
    stderr.writeLine(compareUsage)
    return 2
  var text = ""
  try: text = readFile(file)
  except CatchableError as e:
    stderr.writeLine("runquota bench compare: cannot read " & file & ": " &
      e.msg)
    return 2
  # The baseline's recorded direction decides; an entry's own is not needed.
  let parsed = parseBenchFile(text, some(false))
  if parsed.problems.len > 0:
    for problem in parsed.problems:
      stderr.writeLine("runquota bench compare: " & file & ": " & problem)
    return 2
  let runnerOs = getEnv("RUNNER_OS", hostOS)
  proc unavailable(why: string): int =
    stderr.writeLine("runquota bench compare: comparison unavailable: " & why)
    echo compareBench(suite, runnerOs, parsed.results, newJNull(), threshold,
      fromExtra).markdown.replace("UNMET", "UNMET (unavailable)")
    4
  var hub, error = ""
  if not fleetHub(hub, error):
    return unavailable(error)
  let hardware = daemonHardwareId()
  if hardware.len == 0:
    return unavailable("the daemon reports no hardware identity")
  var token, detail = ""
  if not readToken(readAudience, token, detail):
    return unavailable(detail)
  var params = @[("suite", suite), ("hardware", hardware),
    ("runs", $runs)]
  if getEnv("ACTIONS_ID_TOKEN_REQUEST_URL").len == 0:
    let repository = benchRepository()
    if repository.len == 0:
      stderr.writeLine("runquota bench compare: no repository: neither " &
        "GITHUB_REPOSITORY nor the checkout's origin names one")
      return 2
    params.add(("repository", repository))
  let reply = fleetGet(hub, "/v1/bench/baseline", params, token)
  if not reply.reached:
    return unavailable("the fleet hub did not answer: " & reply.failure)
  if reply.httpStatus == 400:
    stderr.writeLine("runquota bench compare: the hub refused the request: " &
      reply.body)
    return 2
  if reply.httpStatus != 200:
    return unavailable("the fleet hub answered HTTP " & $reply.httpStatus)
  var baseline: JsonNode
  try: baseline = parseJson(reply.body)
  except CatchableError:
    return unavailable("the fleet hub's answer is not JSON")
  let outcome = compareBench(suite, runnerOs, parsed.results, baseline,
    threshold, fromExtra)
  echo outcome.markdown
  if outcome.exitCode == 1 and getEnv("GITHUB_ACTIONS") == "true":
    echo "::warning::benchmark " & suite & " regressed: " &
      outcome.regressions.join(", ")
  outcome.exitCode

proc runBenchHistory*(args: openArray[string]): int =
  ## `runquota bench history`: each metric's baseline series per approved
  ## hardware class. 0 printed, 4 unavailable, 2 a usage error.
  var suite, metric, repository = ""
  var limit = 50
  var asJson = false
  var i = 0
  while i < args.len:
    let arg = args[i]
    if arg == "--json":
      asJson = true
      inc i
      continue
    if arg notin ["--suite", "--metric", "--repository", "--limit"] or
        i + 1 >= args.len:
      stderr.writeLine(historyUsage)
      return 2
    let value = args[i + 1]
    inc i, 2
    case arg
    of "--suite": suite = value
    of "--metric": metric = value
    of "--repository": repository = value
    else:
      try: limit = parseInt(value)
      except ValueError: limit = 0
      if limit notin 1 .. 600:
        stderr.writeLine("runquota bench history: --limit is 1 to 600")
        return 2
  if suite.len == 0:
    stderr.writeLine(historyUsage)
    return 2
  var hub, error = ""
  if not fleetHub(hub, error):
    stderr.writeLine("runquota bench history: " & error)
    return 4
  var token, detail = ""
  if not readToken(readAudience, token, detail):
    stderr.writeLine("runquota bench history: " & detail)
    return 4
  var params = @[("suite", suite), ("limit", $limit)]
  if metric.len > 0:
    params.add(("metric", metric))
  if getEnv("ACTIONS_ID_TOKEN_REQUEST_URL").len == 0:
    if repository.len == 0:
      repository = benchRepository()
    params.add(("repository", repository))
  let reply = fleetGet(hub, "/v1/bench/history", params, token)
  if not reply.reached or reply.httpStatus != 200:
    stderr.writeLine("runquota bench history: the fleet hub " &
      (if reply.reached: "answered HTTP " & $reply.httpStatus & ": " &
        reply.body else: "did not answer: " & reply.failure))
    return (if reply.reached and reply.httpStatus == 400: 2 else: 4)
  if asJson:
    echo reply.body
    return 0
  try:
    let doc = parseJson(reply.body)
    for c in doc{"classes"}.getElems():
      echo "class ", c{"class"}.getStr
      var kernel = ""
      for r in c{"records"}.getElems():
        var values: seq[string] = @[]
        for m, v in r{"values"}.pairs:
          values.add(m & "=" & $v.getFloat)
        let k = r{"os_version"}.getStr & "/" & r{"kernel_version"}.getStr
        echo "  ", r{"sha"}.getStr, "  ", r{"host"}.getStr, "  attempt ",
          r{"attempt"}.getInt, "  ", values.join(" "),
          (if kernel.len > 0 and k != kernel: "  (" & kernel & " before)"
            else: "")
        kernel = k
  except CatchableError:
    stderr.writeLine("runquota bench history: the fleet hub's answer is " &
      "not the history document")
    return 4
  0
