## Benchmarks at the fleet hub (docs/database.md, "Benchmark records"):
## the records and results a host ships, the verification of each record's
## GitHub Actions OIDC token, and the operator's registries of repositories
## and of the hosts and hardware classes allowed to produce baselines.
##
## WHAT A TOKEN MUST BE to attest a record (all of it, or the record is
## stored unattested with the first reason that failed):
## - RS256, signed by a key GitHub published (`oidc_keys`, every key ever
##   fetched, so a token signed before a rotation still verifies);
## - `iss` GitHub's; `aud` `runquota-hub/attest/<host_id>` naming the
##   record's host, which ingest has bound to the shipping credential: THE
##   BINDING, so a token is good only for its own host's records;
## - `repository_owner_id` the organisation's (hub configuration);
## - `repository_id` an operator-registered repository (`bench
##   repositories`) whose chain id is the record's task's repository, and
##   `sha` the record's commit;
## - `runner_environment` `self-hosted`: a GitHub-hosted runner is not
##   fleet hardware;
## - `iat` no later than the record plus 10 minutes, `exp` no earlier than
##   it less a minute (the daemon checked `exp` with its own clock);
## - its `jti`, and its (run, attempt, suite), not attested for another
##   record before.
## `exp` is not compared with the hub's clock: delivery is deferred by
## design, up to a day on a benchmark host.
##
## HOW: the keys are fetched with `curl` (GitHub's JWKS,
## https://token.actions.githubusercontent.com/.well-known/jwks) and the
## signature is checked with the `openssl` binary
## (https://docs.openssl.org/3.0/man1/openssl-dgst/): the hub links no
## cryptography library, and a record is verified once. A key is rebuilt
## as a DER SubjectPublicKeyInfo (RFC 8017 A.1.1, RFC 5280 4.1) from the
## JWK's modulus and exponent (RFC 7518 6.3.1).
##
## NO SHIPPED VALUE IN A STATEMENT'S TEXT (`clickhouse.nim`): rows go in
## as RowBinary, and the replay check sends its keys as an external table.

import std/[atomics, base64, json, monotimes, options, os, osproc, sets,
  streams, strutils, tables, tempfiles]

import runquota_core/identity_ids
import runquota_core/jwt
import runquota_core/sqlite_inproc
import ./clickhouse
import ./rowbinary

const
  githubIssuer* = "https://token.actions.githubusercontent.com"
  githubJwksUrl* = githubIssuer & "/.well-known/jwks"
  keyRefreshMillis* = 3_600_000'i64
    ## The keys are fetched again when the newest is older than this, the
    ## next time a token is verified.
  unknownKeyRefreshMillis* = 60_000'i64
    ## A token naming a key the hub has not seen fetches the keys again, at
    ## most this often.
  keyGraceMillis* = 86_400_000'i64
    ## A key GitHub stopped publishing still verifies tokens issued up to a
    ## day after it was last seen: a record waits up to a day to ship. A
    ## read token, which is live, needs a key published within two hours.
  issuedLateMillis = 600_000'i64
  expiredEarlyMillis = 60_000'i64
  recordColumns = ["host_id", "record_id", "hardware_id", "owner_uid",
    "task_id", "run_id", "git_commit", "git_ref", "mode",
    "recorded_at_unix_millis", "attested", "attested_push",
    "unattested_reason", "received_at_unix_millis"]
  resultColumns = ["host_id", "record_id", "metric", "unit", "value",
    "direction", "samples", "shape", "verdict", "condition_gap", "extra",
    "recorded_at_unix_millis", "attested_push"]
  attestationColumns = ["host_id", "record_id", "task_id", "mode",
    "github_repository_id", "repository_owner_id", "repository", "sha",
    "ref", "event_name", "workflow_ref", "job_workflow_ref", "run_id",
    "run_attempt", "runner_environment", "jti", "iat", "exp",
    "recorded_at_unix_millis", "attested_push", "verified_at_unix_millis"]

type
  BenchSettings* = object
    ## The hub's benchmark configuration.
    githubOwnerId*: int64
      ## The organisation's numeric id; 0 when none is configured, and then
      ## no record attests (`wrong-owner`).
    jwksUrl*: string
      ## Where GitHub's keys are fetched (`githubJwksUrl`; a `file://` URL
      ## under test).

  ShippedRecord* = object
    recordId*, hardwareId*, taskId*, repositoryId*: string
    ownerUid*: int64
    runId*, gitCommit*, gitRef*: Option[string]
    mode*: string
    recordedAtUnixMillis*: int64
    jwt*: Option[string]

  ShippedResult* = object
    recordId*, metric*, unit*: string
    value*: float64
    direction*: string
    samples*: int64
    shape*: string
    verdict*, conditionGap*, extra*: Option[string]

  Attestation* = object
    githubRepositoryId*, repositoryOwnerId*, runId*, runAttempt*: int64
    iat*, exp*: int64
    repository*, sha*, refName*, eventName*, workflowRef*: string
    jobWorkflowRef*, runnerEnvironment*, jti*: string

  BenchVerdict* = object
    attested*: bool
    reason*: string
      ## One token, when not attested (docs/database.md).
    attestation*: Attestation

  OidcKey* = object
    kid*, modulus*, exponent*: string
      ## The JWK's `n` and `e`, base64url.
    seenAtUnixMillis*: int64
      ## When GitHub last published it, as the hub saw.

  KeySet* = object
    keys*: Table[string, OidcKey]
    newestUnixMillis*: int64
    decided*: bool
      ## Whether every key asked for is known, or known not to exist.

  BenchToolError* = object of CatchableError
    ## `curl` or `openssl` cannot run: the hub's fault, so the artifact is
    ## refused as an internal failure and sent again, never decided.

  BenchRepository* = object
    githubRepositoryId*: int64
    repositoryId*, canonicalRemote*: string
    mainlineRefs*, workflows*: seq[string]

var lastKeyFetchOk: Atomic[bool]
  ## Whether that fetch succeeded.
var lastKeyFetchAttempt: Atomic[int64]
  ## When the keys were last fetched, successfully or not: the rate bound
  ## of an unknown `kid`. ATOMIC because two threads ask: ingest on the
  ## hub's event loop, and benchmark reads on its read workers
  ## (`read_workers`). `currentKeys` claims a fetch by compare-and-swap, so
  ## of everyone who finds one due in the same minute, one fetches.

# ---------------------------------------------------------------------------
# The artifact's records
# ---------------------------------------------------------------------------

proc unhex(field: string): Option[string] =
  ## A hex field, or none for the `-` that marks NULL.
  if field == "-":
    return none(string)
  try: some(parseHexStr(field))
  except ValueError: none(string)

proc readShippedBenchmarks*(artifactPath, hostId: string;
                            records: var seq[ShippedRecord];
                            results: var seq[ShippedResult]): string =
  ## The benchmark records and results an artifact carries (none before
  ## schema 18): "" or why not, prefixed `foreign:` when a row names a host
  ## other than `hostId`, which a host may never write. Every text column travels as hex, so free
  ## text cannot break the reading.
  let tables = runReadOnlyScript(artifactPath, "select name from " &
    "sqlite_master where type = 'table' and name = 'benchmark_records';")
  if not tables.ok:
    return "cannot list the artifact's tables: " & tables.error.strip()
  if "benchmark_records" notin tables.output:
    return ""
  let rows = runReadOnlyScript(artifactPath, "select hex(r.host_id) || " &
    "'|' || hex(r.record_id) || '|' || hex(r.hardware_id) || '|' || " &
    "r.owner_uid || '|' || hex(r.task_id) || '|' || " &
    "hex(ifnull(t.repository_id, '')) || '|' || (case when r.run_id is " &
    "null then '-' else hex(r.run_id) end) || '|' || (case when r.git_commit is null then '-' else hex(r.git_commit) end) || '|' || " &
    "(case when r.git_ref is null then '-' else hex(r.git_ref) end) || '|' || hex(r.mode) || '|' || " &
    "r.recorded_at_unix_millis || '|' || (case when r.oidc_jwt is null then '-' else hex(r.oidc_jwt) end) " &
    "from benchmark_records r left join tasks t on t.task_id = r.task_id;")
  if not rows.ok:
    return "cannot read benchmark_records: " & rows.error.strip()
  for line in rows.output.splitLines():
    if line.len == 0:
      continue
    let f = line.split('|')
    if f.len != 12:
      return "an unreadable benchmark_records row"
    try:
      if parseHexStr(f[0]) != hostId:
        return "foreign: a benchmark record under a host id this token is " &
          "not bound to"
      records.add(ShippedRecord(recordId: parseHexStr(f[1]),
        hardwareId: parseHexStr(f[2]), ownerUid: parseBiggestInt(f[3]),
        taskId: parseHexStr(f[4]), repositoryId: parseHexStr(f[5]),
        runId: unhex(f[6]), gitCommit: unhex(f[7]), gitRef: unhex(f[8]),
        mode: parseHexStr(f[9]), recordedAtUnixMillis: parseBiggestInt(f[10]),
        jwt: unhex(f[11])))
    except ValueError:
      return "an unreadable benchmark_records row"
  let resultRows = runReadOnlyScript(artifactPath, "select hex(host_id) || " &
    "'|' || hex(record_id) || '|' || hex(metric) || '|' || hex(unit) || " &
    "'|' || printf('%!.17g', value) || '|' || hex(direction) || '|' || " &
    "samples || '|' || hex(shape) || '|' || (case when verdict is null then '-' else hex(verdict) end) || " &
    "'|' || (case when condition_gap is null then '-' else hex(condition_gap) end) || '|' || (case when extra is null " &
    "then '-' else hex(extra) end) from benchmark_results;")
  if not resultRows.ok:
    return "cannot read benchmark_results: " & resultRows.error.strip()
  var known = initHashSet[string]()
  for r in records:
    known.incl(r.recordId)
  for line in resultRows.output.splitLines():
    if line.len == 0:
      continue
    let f = line.split('|')
    if f.len != 11:
      return "an unreadable benchmark_results row"
    try:
      if parseHexStr(f[0]) != hostId:
        return "foreign: a benchmark result under a host id this token is " &
          "not bound to"
      let recordId = parseHexStr(f[1])
      if recordId notin known:
        return "a benchmark result whose record the artifact does not carry"
      results.add(ShippedResult(recordId: recordId, metric: parseHexStr(f[2]),
        unit: parseHexStr(f[3]), value: parseFloat(f[4]),
        direction: parseHexStr(f[5]), samples: parseBiggestInt(f[6]),
        shape: parseHexStr(f[7]), verdict: unhex(f[8]),
        conditionGap: unhex(f[9]), extra: unhex(f[10])))
    except ValueError:
      return "an unreadable benchmark_results row"
  ""

# ---------------------------------------------------------------------------
# GitHub's keys
# ---------------------------------------------------------------------------

proc int64Of*(node: JsonNode): int64 =
  ## A JSON integer, or one ClickHouse quoted (64-bit integers are quoted
  ## by default in JSON output).
  if node.kind == JString: parseBiggestInt(node.getStr) else: node.getBiggestInt

proc jsonRows*(answer: string): seq[JsonNode] =
  ## The rows of a `FORMAT JSONEachRow` answer. JSON, not TSV, so a value
  ## holding a tab or a backslash comes back as it was stored.
  for line in answer.splitLines():
    if line.len > 0:
      result.add(parseJson(line))

proc loadKeys*(ch: ClickHouse): KeySet =
  ## Every key the hub has seen, with when each was last published, and
  ## when the newest fetch was.
  result.keys = initTable[string, OidcKey]()
  for row in jsonRows(ch.execute("SELECT kid, modulus, exponent, " &
      "seen_at_unix_millis FROM oidc_keys FINAL FORMAT JSONEachRow")):
    let seen = int64Of(row["seen_at_unix_millis"])
    result.keys[row["kid"].getStr] = OidcKey(kid: row["kid"].getStr,
      modulus: row["modulus"].getStr, exponent: row["exponent"].getStr,
      seenAtUnixMillis: seen)
    result.newestUnixMillis = max(result.newestUnixMillis, seen)

proc fetchKeys*(ch: ClickHouse; settings: BenchSettings;
                nowUnixMillis: int64): string =
  ## Fetches GitHub's keys and records each RSA key as published now: ""
  ## or why not. A key no longer published keeps its last time
  ## (`keyGraceMillis`).
  lastKeyFetchAttempt.store(nowUnixMillis)
  lastKeyFetchOk.store(false)
  let curl = findExe("curl")
  if curl.len == 0:
    return "no curl on PATH"
  let url = if settings.jwksUrl.len > 0: settings.jwksUrl else: githubJwksUrl
  # Within a read's deadline when `ch` carries one (`read_workers`).
  let seconds = min(30, ch.remainingMillis() div 1000)
  if seconds < 1:
    return "no time is left to fetch the keys"
  var body = ""
  try:
    let p = startProcess(curl, args = ["-q", "--silent", "--show-error",
      "--fail", "--max-time", $seconds, "--proto", "=https,file", "--", url],
      options = {poStdErrToStdOut})
    body = p.outputStream.readAll()
    let code = p.waitForExit()
    p.close()
    if code != 0:
      return "curl could not fetch the keys: " & body.strip()
  except CatchableError as error:
    return "curl could not run: " & error.msg
  var w: RowBinaryWriter
  var count = 0
  try:
    let parsed = parseJson(body)
    for key in parsed{"keys"}.getElems():
      if key.kind != JObject or key{"kty"}.getStr != "RSA":
        continue
      let kid = key{"kid"}.getStr
      let n = key{"n"}.getStr
      let e = key{"e"}.getStr
      var probe = ""
      if kid.len == 0 or kid.len > 256 or n.len == 0 or n.len > 2048 or
          e.len == 0 or e.len > 16 or not base64UrlDecode(n, probe) or
          not base64UrlDecode(e, probe):
        continue
      w.putString(kid)
      w.putString(n)
      w.putString(e)
      w.putInt64(nowUnixMillis)
      inc count
  except CatchableError:
    return "the keys are not the JWKS JSON GitHub publishes"
  if count == 0:
    return "the JWKS holds no RSA key"
  # Stored whatever is left of a read's deadline: the fetch succeeded and
  # this minute's fetch is claimed, so dropping the keys now would leave
  # every read refused until the next minute. A worker's write, the one a
  # read makes (`read_workers`), is idempotent: `oidc_keys` keeps the
  # newest sighting of each `kid`.
  var store = ch
  store.deadline = default(MonoTime)
  store.timeoutMillis = 0
  store.cancelOnClientClose = false
  store.insertRowBinary("oidc_keys", ["kid", "modulus", "exponent",
    "seen_at_unix_millis"], w.buf)
  lastKeyFetchOk.store(true)
  ""

proc currentKeys*(ch: ClickHouse; settings: BenchSettings;
                  kids: openArray[string]; nowUnixMillis: int64): KeySet =
  ## The keys, fetched again when the newest is over an hour old or a
  ## `kid` in `kids` is unknown, at most once a minute whatever asks
  ## (ingest or a read). `decided` is false when an unknown `kid` could not
  ## be settled: no fetch this minute succeeded, so the key may yet exist.
  result = ch.loadKeys()
  var unknown = false
  for kid in kids:
    if kid.len > 0 and not result.keys.hasKey(kid):
      unknown = true
  let due = nowUnixMillis - result.newestUnixMillis >= keyRefreshMillis or
    unknown
  if due:
    var last = lastKeyFetchAttempt.load()
    if nowUnixMillis - last >= unknownKeyRefreshMillis and
        lastKeyFetchAttempt.compareExchange(last, nowUnixMillis):
      if ch.fetchKeys(settings, nowUnixMillis).len == 0:
        result = ch.loadKeys()
  result.decided = true
  for kid in kids:
    if kid.len > 0 and not result.keys.hasKey(kid) and
        not lastKeyFetchOk.load():
      result.decided = false

proc derLength(n: int): string =
  if n < 0x80:
    return $char(n)
  var bytes = ""
  var v = n
  while v > 0:
    bytes = $char(v and 0xff) & bytes
    v = v shr 8
  $char(0x80 or bytes.len) & bytes

proc derTagged(tag: int; content: string): string =
  $char(tag) & derLength(content.len) & content

proc derUnsigned(bytes: string): string =
  ## An INTEGER from big-endian magnitude bytes: leading zeros dropped, one
  ## zero added when the high bit is set, so it reads as positive.
  var i = 0
  while i < bytes.len - 1 and bytes[i] == '\0':
    inc i
  var magnitude = bytes[i .. ^1]
  if magnitude.len > 0 and (ord(magnitude[0]) and 0x80) != 0:
    magnitude = "\0" & magnitude
  derTagged(0x02, magnitude)

proc publicKeyPem*(key: OidcKey; pem: var string): bool =
  ## The key as a PEM `PUBLIC KEY` (SubjectPublicKeyInfo).
  var n, e: string
  if not base64UrlDecode(key.modulus, n) or
      not base64UrlDecode(key.exponent, e) or n.len == 0 or e.len == 0:
    return false
  let rsaKey = derTagged(0x30, derUnsigned(n) & derUnsigned(e))
  # AlgorithmIdentifier: rsaEncryption (1.2.840.113549.1.1.1), NULL.
  const algorithm = "\x30\x0d\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01" &
    "\x05\x00"
  let info = derTagged(0x30, algorithm & derTagged(0x03, "\0" & rsaKey))
  let encoded = base64.encode(info)
  pem = "-----BEGIN PUBLIC KEY-----\n"
  var i = 0
  while i < encoded.len:
    pem.add(encoded[i ..< min(i + 64, encoded.len)] & "\n")
    i += 64
  pem.add("-----END PUBLIC KEY-----\n")
  true

proc signatureVerifies*(key: OidcKey; signingInput, signature: string): bool =
  ## RS256: `openssl dgst -sha256 -verify` over the signing input. Raises
  ## `BenchToolError` when `openssl` cannot run, which is the hub's fault
  ## and must not decide a record.
  let openssl = findExe("openssl")
  if openssl.len == 0:
    raise newException(BenchToolError, "no openssl on PATH")
  var pem = ""
  if not key.publicKeyPem(pem):
    return false
  var dir = ""
  try:
    dir = createTempDir("runquota_hub_jws_", "")
    writeFile(dir / "key.pem", pem)
    writeFile(dir / "input", signingInput)
    writeFile(dir / "signature", signature)
    let p = startProcess(openssl, args = ["dgst", "-sha256", "-verify",
      dir / "key.pem", "-signature", dir / "signature", dir / "input"],
      options = {poStdErrToStdOut})
    let output = p.outputStream.readAll()
    let code = p.waitForExit()
    p.close()
    if code == 0:
      return true
    # Only openssl's own verdict decides a record; any other failure (a
    # missing library, a key it cannot read) is the hub's.
    if "Verification failure" notin output:
      raise newException(BenchToolError, "openssl could not verify: " &
        output.strip())
    result = false
  except OSError, IOError:
    raise newException(BenchToolError, "openssl could not run: " &
      getCurrentExceptionMsg())
  finally:
    if dir.len > 0:
      try: removeDir(dir)
      except OSError: discard

# ---------------------------------------------------------------------------
# Verification
# ---------------------------------------------------------------------------

proc loadBenchRepositories*(ch: ClickHouse): Table[int64, BenchRepository] =
  ## The operator's registered repositories, removed ones left out.
  let answer = ch.execute("SELECT github_repository_id, repository_id, " &
    "canonical_remote, mainline_refs, workflows FROM bench_repositories " &
    "FINAL WHERE removed = 0 FORMAT JSONEachRow")
  for line in answer.splitLines():
    if line.len == 0:
      continue
    try:
      let row = parseJson(line)
      # ClickHouse quotes a 64-bit integer in JSON by default.
      let id = row["github_repository_id"]
      var repository = BenchRepository(
        githubRepositoryId: (if id.kind == JString: parseBiggestInt(id.getStr)
        else: id.getBiggestInt),
        repositoryId: row["repository_id"].getStr,
        canonicalRemote: row["canonical_remote"].getStr)
      for r in row["mainline_refs"].getElems():
        repository.mainlineRefs.add(r.getStr)
      for r in row["workflows"].getElems():
        repository.workflows.add(r.getStr)
      result[repository.githubRepositoryId] = repository
    except CatchableError:
      raise newException(ClickHouseError, "an unreadable bench_repositories " &
        "row")

proc verifyRecord*(record: ShippedRecord; hostId: string;
                   settings: BenchSettings; keys: Table[string, OidcKey];
                   repositories: Table[int64, BenchRepository]):
                   BenchVerdict =
  ## Every check of the module header but the replay, which needs the
  ## stored attestations (`recordBenchmarks`).
  proc fail(reason: string): BenchVerdict =
    BenchVerdict(attested: false, reason: reason)
  if record.jwt.isNone:
    return fail("no-token")
  let parts = parseJwt(record.jwt.get)
  if not parts.parsed or parts.alg != "RS256":
    return fail("bad-signature")
  if not keys.hasKey(parts.kid):
    return fail("unknown-key")
  if not keys[parts.kid].signatureVerifies(parts.signingInput,
      parts.signature):
    return fail("bad-signature")
  # A key GitHub withdrew verifies only what it signed before then, with a
  # day's grace for a record that waited to ship.
  let issued = parts.intClaim("iat")
  if issued.isNone or issued.get * 1000 > keys[parts.kid].seenAtUnixMillis +
      keyGraceMillis:
    return fail("unknown-key")
  if parts.stringClaim("iss") != some(githubIssuer):
    return fail("wrong-issuer")
  if attestAudience(hostId) notin parts.audiences:
    return fail("wrong-audience")
  let owner = parts.intClaim("repository_owner_id")
  if settings.githubOwnerId == 0 or owner != some(settings.githubOwnerId):
    return fail("wrong-owner")
  let repositoryId = parts.intClaim("repository_id")
  if repositoryId.isNone or not repositories.hasKey(repositoryId.get) or
      repositories[repositoryId.get].repositoryId != record.repositoryId or
      parts.stringClaim("sha").isNone or
      some(parts.stringClaim("sha").get) != record.gitCommit:
    return fail("claims-mismatch")
  if parts.stringClaim("runner_environment") != some("self-hosted"):
    return fail("not-self-hosted")
  let iat = parts.intClaim("iat")
  let exp = parts.intClaim("exp")
  if iat.isNone or exp.isNone or
      iat.get * 1000 > record.recordedAtUnixMillis + issuedLateMillis or
      exp.get * 1000 < record.recordedAtUnixMillis - expiredEarlyMillis:
    return fail("late")
  let jti = parts.stringClaim("jti")
  let runId = parts.intClaim("run_id")
  let attempt = parts.intClaim("run_attempt")
  if jti.isNone or runId.isNone or attempt.isNone:
    return fail("claims-mismatch")
  BenchVerdict(attested: true, attestation: Attestation(
    githubRepositoryId: repositoryId.get, repositoryOwnerId: owner.get,
    runId: runId.get, runAttempt: attempt.get, iat: iat.get, exp: exp.get,
    repository: parts.stringClaim("repository").get(""),
    sha: parts.stringClaim("sha").get, refName: parts.stringClaim("ref").get(""),
    eventName: parts.stringClaim("event_name").get(""),
    workflowRef: parts.stringClaim("workflow_ref").get(""),
    jobWorkflowRef: parts.stringClaim("job_workflow_ref").get(""),
    runnerEnvironment: "self-hosted", jti: jti.get))

proc kidOf(record: ShippedRecord): string =
  if record.jwt.isSome:
    let parts = parseJwt(record.jwt.get)
    if parts.parsed:
      return parts.kid
  ""

proc recordBenchmarks*(ch: ClickHouse; hostId: string;
                       records: openArray[ShippedRecord];
                       results: openArray[ShippedResult];
                       settings: BenchSettings;
                       nowUnixMillis: int64): seq[(string, int64)] =
  ## Verifies each record's token and stores the records, their results
  ## and the attestations: per table, the rows written. A record sent
  ## again is decided again and replaces itself. Raises `ClickHouseError`.
  if records.len == 0:
    return @[]
  var kids: seq[string] = @[]
  for r in records:
    kids.add(r.kidOf())
  let keys = ch.currentKeys(settings, kids, nowUnixMillis)
  let repositories = ch.loadBenchRepositories()
  var verdicts: seq[BenchVerdict] = @[]
  for r in records:
    let v = verifyRecord(r, hostId, settings, keys.keys, repositories)
    # Keys over an hour old after `currentKeys` mean its fetch failed: a
    # key that looks withdrawn may only be unrefreshed.
    let stale = nowUnixMillis - keys.newestUnixMillis >= keyRefreshMillis
    if v.reason == "unknown-key" and (not keys.decided or stale):
      # GitHub's keys could not be fetched: the key may exist. Not decided
      # now; the artifact is refused and sent again.
      raise newException(BenchToolError, "GitHub's signing keys could not " &
        "be fetched")
    verdicts.add(v)

  # REPLAY: a `jti`, or a (run, attempt, suite, host, mode), attested for
  # another record before, or twice in this artifact. The record's own
  # earlier attestation (a resend) is not a replay. A run's legs on several
  # hosts, and its correctness and measure records, are each their own.
  var probe: RowBinaryWriter
  var probed = 0
  for i, v in verdicts:
    if v.attested:
      probe.putString(v.attestation.jti)
      probe.putInt64(v.attestation.runId)
      probe.putInt64(v.attestation.runAttempt)
      probe.putString(records[i].taskId)
      probe.putString(records[i].mode)
      inc probed
  proc runKey(runId, attempt: int64; taskId, host, mode: string): string =
    "run:" & $runId & "/" & $attempt & "/" & taskId & "/" & host & "/" & mode
  var held = initTable[string, string]()
    ## A jti or a run key already attested, to the record that holds it.
  if probed > 0:
    let answer = ch.selectWithExternal("SELECT a.jti, a.run_id, " &
      "a.run_attempt, a.task_id, a.host_id, a.mode, a.record_id FROM " &
      "benchmark_attestations AS a FINAL WHERE a.jti IN (SELECT jti FROM " &
      "probe) OR (a.run_id, a.run_attempt, a.task_id, a.mode) IN (SELECT " &
      "run_id, run_attempt, task_id, mode FROM probe) FORMAT JSONEachRow",
      [], "probe", [("jti", "String"), ("run_id", "Int64"),
      ("run_attempt", "Int64"), ("task_id", "String"), ("mode", "String")],
      probe.buf)
    for row in jsonRows(answer):
      let holder = row["host_id"].getStr & "/" & row["record_id"].getStr
      held["jti:" & row["jti"].getStr] = holder
      held[runKey(int64Of(row["run_id"]), int64Of(row["run_attempt"]),
        row["task_id"].getStr, row["host_id"].getStr, row["mode"].getStr)] =
        holder
  for i in 0 ..< verdicts.len:
    if not verdicts[i].attested:
      continue
    let a = verdicts[i].attestation
    let own = hostId & "/" & records[i].recordId
    let keysOf = ["jti:" & a.jti, runKey(a.runId, a.runAttempt,
      records[i].taskId, hostId, records[i].mode)]
    var replayed = false
    for k in keysOf:
      if held.hasKey(k) and held[k] != own:
        replayed = true
    if replayed:
      verdicts[i] = BenchVerdict(attested: false, reason: "replayed")
    else:
      for k in keysOf:
        held[k] = own

  # A record the hub already holds, sent again without its token (the host
  # drops it once acknowledged, and a backfill sends the record again),
  # keeps what was decided, attested or not: neither it nor its results
  # are written again.
  var tokenless: RowBinaryWriter
  var tokenlessCount = 0
  for r in records:
    if r.jwt.isNone:
      tokenless.putString(hostId)
      tokenless.putString(r.recordId)
      inc tokenlessCount
  var keep = initHashSet[string]()
  if tokenlessCount > 0:
    for row in jsonRows(ch.selectWithExternal("SELECT record_id FROM " &
        "benchmark_records FINAL WHERE (host_id, " &
        "record_id) IN (SELECT host_id, record_id FROM sent) FORMAT " &
        "JSONEachRow", [], "sent", [("host_id", "String"),
        ("record_id", "String")], tokenless.buf)):
      keep.incl(row["record_id"].getStr)

  var recordRows, resultRows, attestationRows: RowBinaryWriter
  var pushOf = initTable[string, bool]()
  var attestations = 0'i64
  var written = 0'i64
  for i, r in records:
    if r.recordId in keep:
      continue
    inc written
    let v = verdicts[i]
    let push = v.attested and v.attestation.eventName == "push"
    pushOf[r.recordId] = push
    recordRows.putString(hostId)
    recordRows.putString(r.recordId)
    recordRows.putString(r.hardwareId)
    recordRows.putInt64(r.ownerUid)
    recordRows.putString(r.taskId)
    recordRows.putNullableString(r.runId)
    recordRows.putNullableString(r.gitCommit)
    recordRows.putNullableString(r.gitRef)
    recordRows.putString(r.mode)
    recordRows.putInt64(r.recordedAtUnixMillis)
    recordRows.putUInt8(uint8(ord(v.attested)))
    recordRows.putUInt8(uint8(ord(push)))
    recordRows.putString(v.reason)
    recordRows.putInt64(nowUnixMillis)
    if v.attested:
      let a = v.attestation
      attestationRows.putString(hostId)
      attestationRows.putString(r.recordId)
      attestationRows.putString(r.taskId)
      attestationRows.putString(r.mode)
      attestationRows.putInt64(a.githubRepositoryId)
      attestationRows.putInt64(a.repositoryOwnerId)
      attestationRows.putString(a.repository)
      attestationRows.putString(a.sha)
      attestationRows.putString(a.refName)
      attestationRows.putString(a.eventName)
      attestationRows.putString(a.workflowRef)
      attestationRows.putString(a.jobWorkflowRef)
      attestationRows.putInt64(a.runId)
      attestationRows.putInt64(a.runAttempt)
      attestationRows.putString(a.runnerEnvironment)
      attestationRows.putString(a.jti)
      attestationRows.putInt64(a.iat)
      attestationRows.putInt64(a.exp)
      attestationRows.putInt64(r.recordedAtUnixMillis)
      attestationRows.putUInt8(uint8(ord(push)))
      attestationRows.putInt64(nowUnixMillis)
      inc attestations
  var recordedAt = initTable[string, int64]()
  for r in records:
    recordedAt[r.recordId] = r.recordedAtUnixMillis
  var resultsWritten = 0'i64
  for x in results:
    if x.recordId in keep:
      continue
    inc resultsWritten
    resultRows.putString(hostId)
    resultRows.putString(x.recordId)
    resultRows.putString(x.metric)
    resultRows.putString(x.unit)
    resultRows.putFloat64(x.value)
    resultRows.putString(x.direction)
    resultRows.putInt64(x.samples)
    resultRows.putString(x.shape)
    resultRows.putNullableString(x.verdict)
    resultRows.putNullableString(x.conditionGap)
    resultRows.putNullableString(x.extra)
    resultRows.putInt64(recordedAt.getOrDefault(x.recordId))
    resultRows.putUInt8(uint8(ord(pushOf.getOrDefault(x.recordId))))
  # Parents first: the attestation and the results, then the record, so a
  # read that finds a record finds what belongs to it.
  if attestations > 0:
    ch.insertRowBinary("benchmark_attestations", attestationColumns,
      attestationRows.buf)
  if resultsWritten > 0:
    ch.insertRowBinary("benchmark_results", resultColumns, resultRows.buf)
  if written > 0:
    ch.insertRowBinary("benchmark_records", recordColumns, recordRows.buf)
  result = @[("benchmark_records", written),
    ("benchmark_results", resultsWritten)]
  if attestations > 0:
    result.add(("benchmark_attestations", attestations))

# ---------------------------------------------------------------------------
# The operator's registries
# ---------------------------------------------------------------------------

proc addBenchRepository*(ch: ClickHouse; githubRepositoryId: int64;
                         remote: string; mainlineRefs, workflows: seq[string];
                         nowUnixMillis: int64): string =
  ## `runquota-hubd bench repos add`: "" or why not.
  if githubRepositoryId <= 0:
    return "a GitHub repository id is a positive number"
  let canonical = canonicalRemote(remote)
  if canonical.isNone:
    return "not a repository remote: " & remote
  if mainlineRefs.len == 0:
    return "name at least one mainline ref (--mainline refs/heads/dev)"
  # The workflow allow-list is required: a baseline reads only a push to a
  # mainline ref from a listed workflow (its token's `job_workflow_ref`, the
  # file that defines the job at its ref). An empty list once meant "any
  # workflow", so a push to the mainline from any other workflow of the
  # repository that could mint a token would have counted.
  if workflows.len == 0:
    return "name at least one workflow allowed to produce baselines " &
      "(--workflow owner/repo/.github/workflows/<file>@refs/heads/dev)"
  for r in mainlineRefs & workflows:
    if r.len == 0 or r.len > 512 or r.contains({'\0'..'\x1f'}):
      return "not a ref or workflow: " & r
  var w: RowBinaryWriter
  w.putInt64(githubRepositoryId)
  w.putString(repositoryId(canonical.get))
  w.putString(canonical.get)
  w.putStringArray(mainlineRefs)
  w.putStringArray(workflows)
  w.putUInt8(0)
  w.putInt64(nowUnixMillis)
  ch.insertRowBinary("bench_repositories", ["github_repository_id",
    "repository_id", "canonical_remote", "mainline_refs", "workflows",
    "removed", "version"], w.buf)
  ""

proc removeBenchRepository*(ch: ClickHouse; githubRepositoryId: int64;
                            nowUnixMillis: int64) =
  var w: RowBinaryWriter
  w.putInt64(githubRepositoryId)
  w.putString("")
  w.putString("")
  w.putStringArray([])
  w.putStringArray([])
  w.putUInt8(1)
  w.putInt64(nowUnixMillis)
  ch.insertRowBinary("bench_repositories", ["github_repository_id",
    "repository_id", "canonical_remote", "mainline_refs", "workflows",
    "removed", "version"], w.buf)

const benchClassText* = "concat(h.arch, '|', h.cpu_model, '|', " &
  "toString(h.physical_cores), '|', toString(h.logical_cores), '|', " &
  "toString(intDiv(h.ram_bytes + 1073741823, 1073741824)), 'GiB|', " &
  "h.disk_class, '|', " &
  "h.virtualization, '|', h.cpu_share_group)"
  ## The fields of a hardware identity (alias `h`) that bear on a
  ## benchmark, as one canonical text: the RAM rounded up to a whole GiB
  ## (an operating system reports its memory less what the firmware
  ## reserves, so twins share a class, and machines of different sizes do
  ## not); no kernel or OS version.
const benchClassExpr* = "lower(hex(substring(SHA256(" & benchClassText &
  "), 1, 16)))"
  ## The class id: the first 32 hex digits of that text's SHA-256.

proc benchClassOf*(ch: ClickHouse; hardwareId: string;
                   description: var string): string =
  ## The class a stored hardware identity projects to, and its fields; ""
  ## when the hub holds no such identity.
  var w: RowBinaryWriter
  w.putString(hardwareId)
  let rows = jsonRows(ch.selectWithExternal("SELECT " & benchClassExpr &
    " AS class, " & benchClassText & " AS description FROM " &
    "hardware_identities AS h FINAL WHERE h.hardware_id = (SELECT id FROM " &
    "wanted) LIMIT 1 FORMAT JSONEachRow", [], "wanted", [("id", "String")],
    w.buf))
  if rows.len != 1:
    return ""
  description = rows[0]["description"].getStr
  rows[0]["class"].getStr

proc approveBenchHost*(ch: ClickHouse; fleetName, hardwareId: string;
                       nowUnixMillis: int64; description: var string): string =
  ## `runquota-hubd bench approve`: the class `hardwareId` projects to,
  ## recorded as one `fleetName` may produce baselines in. The class, or ""
  ## when the hub holds no such hardware identity.
  result = ch.benchClassOf(hardwareId, description)
  if result.len == 0:
    return
  var w: RowBinaryWriter
  w.putString(fleetName)
  w.putString(result)
  w.putString(hardwareId)
  w.putString(description)
  w.putUInt8(0)
  w.putInt64(nowUnixMillis)
  ch.insertRowBinary("bench_hosts", ["fleet_name", "bench_class",
    "hardware_id", "description", "revoked", "version"], w.buf)

proc revokeBenchHost*(ch: ClickHouse; fleetName, benchClass: string;
                      nowUnixMillis: int64) =
  ## `runquota-hubd bench revoke`: the host no longer produces baselines
  ## in that class.
  var w: RowBinaryWriter
  w.putString(fleetName)
  w.putString(benchClass)
  w.putString("")
  w.putString("")
  w.putUInt8(1)
  w.putInt64(nowUnixMillis)
  ch.insertRowBinary("bench_hosts", ["fleet_name", "bench_class",
    "hardware_id", "description", "revoked", "version"], w.buf)

proc benchHostsText*(ch: ClickHouse): string =
  ## `runquota-hubd bench hosts`: one line per approved (fleet name, class).
  ch.execute("SELECT fleet_name, bench_class, description FROM bench_hosts " &
    "FINAL WHERE revoked = 0 ORDER BY fleet_name, bench_class FORMAT TSV")
