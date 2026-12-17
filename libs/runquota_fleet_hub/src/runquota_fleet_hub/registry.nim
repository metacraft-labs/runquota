## The hub's host registry and its record of the artifacts it received.
##
## WHO MAY SHIP. The operator issues each host a token with
## `runquota-hubd hosts add <fleet-name> --host-id ID` (`addHost`). The host
## id is bound when the token is issued, taken from that host's
## `runquota status --json`, so a token stolen before its host's first ship
## binds nothing the thief chose. A token is 32 random bytes from the
## operating system; the registry keeps its SHA-256 only, and a request's
## bearer is hashed and compared with those in the hub's memory, so the
## token's text never reaches ClickHouse, not even as a query parameter
## (which ClickHouse logs).
##
## A fleet name is issued once. A host id is bound to one fleet name, and
## stays taken after a rebind (`rebindHost`, for a reinstalled host), so the
## old id's history keeps its fleet name and no other host can claim it.
##
## HOW MUCH, AND HOW OLD. `ingest_batches` records every artifact the hub
## received, with its outcome. Two admission rules are computed from it
## (`admit`), never kept as counters that could drift from it:
##
## * the DAILY ALLOWANCE, so one host cannot fill the store: the
##   decompressed bytes of the artifacts accepted during the current UTC
##   day, plus this one's, may not pass the host's allowance, 2 GiB unless
##   the registry sets another. Over it the artifact is refused
##   `refused-host-quota`. Refused artifacts inserted nothing, so they do
##   not count.
## * the MINIMUM FORMAT: an artifact in an older schema version than
##   the newest one this host had accepted is refused
##   `refused-format-downgrade`, so a host cannot step back under a later
##   format's controls.
##
## Both read and write only this host's rows, and ingest is serialized for
## the whole hub (ONE WRITER in `ingest`), so the sum read before an insert
## is still the sum when the batch is recorded.
##
## Registry rows are versioned (`ReplacingMergeTree(version)`) and read with
## `FINAL`, so a rebind replaces the row it updates.

import std/[math, options, sysrand, strutils]

import runquota_core/sha256
import ./clickhouse
import ./hub_table
import ./rowbinary

const
  defaultDailyAllowanceBytes* = 2'i64 * 1024 * 1024 * 1024
  tokenPrefix = "rqfh_"
  millisPerDay = 86_400_000'i64

  registryColumns = ["fleet_name", "token_sha256", "host_id",
    "former_host_ids", "daily_allowance_bytes", "added_at_unix_millis",
    "version", "role"]

  batchColumns = ["fleet_name", "host_id", "received_at_unix_millis",
    "digest", "artifact_bytes", "format_version", "outcome", "detail",
    "rows_inserted", "rows_skipped", "unshipped_pruned",
    "lost_until_unix_millis", "rows_erased", "rows_erased_on_arrival"]

  acceptedOutcome* = "accepted"

type
  RegistryError* = object of CatchableError

  RegisteredHost* = object
    fleetName*: string
    hostId*: string
      ## The one host id this host's artifacts may carry.
    formerHostIds*: seq[string]
      ## Ids it was bound to before a rebind: history, no longer accepted.
    dailyAllowanceBytes*: int64
    addedAtUnixMillis*: int64
    role*: string
      ## What the operator says the host is for (`ci`, `workstation`, …);
      ## "" when not said. Shown beside its fleet name (`v_hosts`).
    tokenSha256: string
    version: int64

  HostRegistry* = object
    hosts*: seq[RegisteredHost]
      ## By fleet name.

  Admission* = enum
    adAdmitted = "admitted"
    adHostQuota = "refused-host-quota"
    adFormatDowngrade = "refused-format-downgrade"

  AdmissionCheck* = object
    refusal*: Admission
    detail*: string
      ## Figures only; never the artifact's content.

  IngestBatch* = object
    fleetName*: string
    hostId*: string
    receivedAtUnixMillis*: int64
    digest*: string
      ## The artifact's SHA-256, which the stored record keeps in place of
      ## anything the artifact holds.
    artifactBytes*: int64
      ## Decompressed.
    formatVersion*: int64
      ## The artifact's schema version; 0 when it was not read that far.
    outcome*: string
      ## `accepted`, or the refusal's reason.
    detail*: string
    rowsInserted*: seq[(string, int64)]
    rowsSkipped*: seq[(string, int64)]
      ## Per stored table, for an accepted artifact.
    unshippedPruned*: seq[(string, int64)]
      ## The host's `unshipped_pruned` counters sent with an accepted
      ## artifact (the wire contract). Recorded with the accepted batch
      ## only: a refused artifact is resent with the same counters, and
      ## recording them twice would count them twice.
    lostUntilUnixMillis*: int64
      ## For a `possibly-lost` row (`durability`), the end of the window
      ## that starts at `receivedAtUnixMillis`; 0 on every other row.
    rowsErased*: seq[(string, int64)]
      ## Per table, the stored rows the artifact's erasures removed
      ## (revision 5, `consent`).
    rowsErasedOnArrival*: seq[(string, int64)]
      ## Per table, the artifact's own rows a tombstone covered, which were
      ## not inserted.

const benchExpiry = "toDateTime(intDiv(recorded_at_unix_millis, 1000)) + " &
  "INTERVAL 90 DAY DELETE WHERE attested_push = 0"
  ## A benchmark row that is not an attested push leaves 90 days after it
  ## was recorded (§ Retention).

proc registryTables*(): seq[HubTable] =
  ## The hub's own tables, beside the artifact's (`ddl.createFleetSchema`).
  proc col(name, chType: string): HubColumn =
    HubColumn(name: name, chType: chType, hubOnly: true)
  @[
    HubTable(name: "host_registry", columns: @[col("fleet_name", "String"),
      col("token_sha256", "String"), col("host_id", "String"),
      col("former_host_ids", "Array(String)"),
      col("daily_allowance_bytes", "Int64"),
      col("added_at_unix_millis", "Int64"), col("version", "Int64"),
      col("role", "String")],
      key: @["fleet_name"],
      engine: "ReplacingMergeTree(version) ORDER BY fleet_name"),
    HubTable(name: "ingest_batches", columns: @[col("fleet_name", "String"),
      col("host_id", "String"), col("received_at_unix_millis", "Int64"),
      col("digest", "String"), col("artifact_bytes", "Int64"),
      col("format_version", "Int64"), col("outcome", "String"),
      col("detail", "String"), col("rows_inserted", "Map(String, Int64)"),
      col("rows_skipped", "Map(String, Int64)"),
      col("unshipped_pruned", "Map(String, Int64)"),
      col("lost_until_unix_millis", "Int64"),
      col("rows_erased", "Map(String, Int64)"),
      col("rows_erased_on_arrival", "Map(String, Int64)")],
      engine: "MergeTree ORDER BY (fleet_name, received_at_unix_millis)"),
    # Consent and erasure (revision 5, `consent`): the hosts' intervals as
      # shipped, the latest state of each; and the tombstones, one per
      # erasure, which every later ingest obeys.
    HubTable(name: "owner_consent", columns: @[col("host_id", "String"),
      col("owner_uid", "Int64"), col("opened_at_unix_millis", "Int64"),
      col("closed_at_unix_millis", "Nullable(Int64)"),
      col("version", "Int64")],
      engine: "ReplacingMergeTree(version) ORDER BY (host_id, owner_uid, " &
        "opened_at_unix_millis)"),
    HubTable(name: "owner_erasure", columns: @[col("erasure_id", "String"),
      col("host_id", "String"), col("owner_uid", "Int64"),
      col("erased_before_unix_millis", "Int64"),
      col("requested_at_unix_millis", "Int64"), col("source", "String"),
      col("recorded_at_unix_millis", "Int64")],
      engine: "ReplacingMergeTree ORDER BY (host_id, owner_uid, " &
        "erased_before_unix_millis)"),
    # Benchmarks (revision 6, `benchmarks`): the hosts' records and results
    # as shipped, with what the hub decided of each record's token; the
    # attestations it verified; the operator's registries of repositories
    # and of the hosts and classes allowed to produce baselines; and every
    # signing key GitHub has published, kept across rotations. A record
    # that is not an attested push leaves after 90 days, its results and
    # attestation with it; an attested push is kept.
    HubTable(name: "benchmark_records", columns: @[col("host_id", "String"),
      col("record_id", "String"), col("hardware_id", "String"),
      col("owner_uid", "Int64"), col("task_id", "String"),
      col("run_id", "Nullable(String)"), col("git_commit", "Nullable(String)"),
      col("git_ref", "Nullable(String)"), col("mode", "String"),
      col("recorded_at_unix_millis", "Int64"), col("attested", "UInt8"),
      col("attested_push", "UInt8"), col("unattested_reason", "String"),
      col("received_at_unix_millis", "Int64")],
      engine: "ReplacingMergeTree ORDER BY (host_id, record_id)",
      ttl: benchExpiry),
    HubTable(name: "benchmark_results", columns: @[col("host_id", "String"),
      col("record_id", "String"), col("metric", "String"),
      col("unit", "String"), col("value", "Float64"),
      col("direction", "String"), col("samples", "Int64"),
      col("shape", "String"), col("verdict", "Nullable(String)"),
      col("condition_gap", "Nullable(String)"),
      col("extra", "Nullable(String)"),
      col("recorded_at_unix_millis", "Int64"),
      col("attested_push", "UInt8")],
      engine: "ReplacingMergeTree ORDER BY (host_id, record_id, metric)",
      ttl: benchExpiry),
    HubTable(name: "benchmark_attestations", columns: @[
      col("host_id", "String"), col("record_id", "String"),
      col("task_id", "String"), col("mode", "String"),
      col("github_repository_id", "Int64"),
      col("repository_owner_id", "Int64"), col("repository", "String"),
      col("sha", "String"), col("ref", "String"),
      col("event_name", "String"), col("workflow_ref", "String"),
      col("job_workflow_ref", "String"), col("run_id", "Int64"),
      col("run_attempt", "Int64"), col("runner_environment", "String"),
      col("jti", "String"), col("iat", "Int64"), col("exp", "Int64"),
      col("recorded_at_unix_millis", "Int64"), col("attested_push", "UInt8"),
      col("verified_at_unix_millis", "Int64")],
      engine: "ReplacingMergeTree ORDER BY (host_id, record_id)",
      ttl: benchExpiry),
    HubTable(name: "bench_repositories", columns: @[
      col("github_repository_id", "Int64"), col("repository_id", "String"),
      col("canonical_remote", "String"),
      col("mainline_refs", "Array(String)"),
      col("workflows", "Array(String)"), col("removed", "UInt8"),
      col("version", "Int64")],
      engine: "ReplacingMergeTree(version) ORDER BY github_repository_id"),
    HubTable(name: "bench_hosts", columns: @[col("fleet_name", "String"),
      col("bench_class", "String"), col("hardware_id", "String"),
      col("description", "String"), col("revoked", "UInt8"),
      col("version", "Int64")],
      engine: "ReplacingMergeTree(version) ORDER BY (fleet_name, " &
        "bench_class)"),
    HubTable(name: "oidc_keys", columns: @[col("kid", "String"),
      col("modulus", "String"), col("exponent", "String"),
      col("seen_at_unix_millis", "Int64")],
      engine: "ReplacingMergeTree(seen_at_unix_millis) ORDER BY kid"),
    # `durability`'s checkpoints: the newest by `sequence` is the one read.
    HubTable(name: "hub_checkpoints", columns: @[col("slot", "Int64"),
      col("sequence", "Int64"), col("at_unix_millis", "Int64"),
      col("boot_id", "String"), col("stopped", "Int64")],
      engine: "ReplacingMergeTree(sequence) ORDER BY slot")]

proc isRegistryName*(name: string): bool =
  ## Fleet names and host ids: 1 to 128 of letters, digits, `.`, `_`, `-`
  ## and `:`, starting with a letter or digit. They are printed in refusals
  ## and metrics labels, so nothing else is accepted.
  if name.len == 0 or name.len > 128:
    return false
  if name[0] notin {'a'..'z', 'A'..'Z', '0'..'9'}:
    return false
  for c in name:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '.', '_', '-', ':'}:
      return false
  true

proc isBound*(host: RegisteredHost; hostId: string): bool =
  ## Whether an artifact row carrying `hostId` may come from this host.
  hostId == host.hostId

proc parseArray(text: string): seq[string] =
  ## A TSV `Array(String)` of names `isRegistryName` accepted: `['a','b']`.
  let inner = text.strip()
  if inner.len < 2 or inner[0] != '[' or inner[^1] != ']':
    raise newException(RegistryError, "unreadable registry array")
  for part in inner[1 ..< inner.len - 1].split(','):
    if part.len == 0:
      continue
    if part.len < 2 or part[0] != '\'' or part[^1] != '\'':
      raise newException(RegistryError, "unreadable registry array")
    result.add(part[1 ..< part.len - 1])

proc loadRegistry*(ch: ClickHouse): HostRegistry =
  ## Every registered host, as of now. The table is one row per host, so the
  ## hub reads it whole for each request instead of caching it: an operator's
  ## `hosts add` takes effect at the next request.
  let text = ch.execute("SELECT fleet_name, token_sha256, host_id, " &
    "former_host_ids, daily_allowance_bytes, added_at_unix_millis, version, " &
    "role " &
    "FROM host_registry FINAL ORDER BY fleet_name FORMAT TSV")
  for line in text.splitLines():
    if line.len == 0:
      continue
    let f = line.split('\t')
    if f.len != registryColumns.len:
      raise newException(RegistryError, "unreadable registry row")
    try:
      result.hosts.add(RegisteredHost(fleetName: f[0], tokenSha256: f[1],
        hostId: f[2], formerHostIds: parseArray(f[3]),
        dailyAllowanceBytes: parseBiggestInt(f[4]),
        addedAtUnixMillis: parseBiggestInt(f[5]),
        version: parseBiggestInt(f[6]), role: f[7]))
    except ValueError:
      raise newException(RegistryError, "unreadable registry row")

proc sameDigest(a, b: string): bool =
  ## Constant-time over equal lengths. Hashes of 256-bit secrets leak nothing
  ## useful by timing, but the comparison costs nothing to make so.
  if a.len != b.len:
    return false
  var diff = 0
  for i in 0 ..< a.len:
    diff = diff or (ord(a[i]) xor ord(b[i]))
  diff == 0

proc isLowerHex*(text: string): bool =
  ## Whether `text` is lowercase hexadecimal digits only, as a token is
  ## written (`newToken`); false for "".
  text.len > 0 and text.allCharsInSet({'0' .. '9', 'a' .. 'f'})

proc isHostTokenForm*(bearer: string): bool =
  ## Whether `bearer` has a host token's form: the prefix and 64 lowercase
  ## hex digits. A made-up value of another form is refused unread.
  bearer.startsWith(tokenPrefix) and bearer.len == tokenPrefix.len + 64 and
    isLowerHex(bearer[tokenPrefix.len .. ^1])

proc authenticate*(registry: HostRegistry; bearer: string):
    Option[RegisteredHost] =
  ## The host whose token `bearer` is, if any. Only a value of the token's
  ## form is hashed, so a stored hash presented as a token never matches.
  if not isHostTokenForm(bearer):
    return none(RegisteredHost)
  let presented = sha256Hex(bearer)
  for host in registry.hosts:
    if sameDigest(presented, host.tokenSha256):
      return some(host)
  none(RegisteredHost)

proc newToken(): string =
  var raw: array[32, byte]
  if not urandom(raw):
    raise newException(RegistryError,
      "the operating system's random source failed")
  result = tokenPrefix
  for b in raw:
    result.add(toHex(b.int, 2).toLowerAscii)

proc writeHost(ch: ClickHouse; host: RegisteredHost) =
  var w: RowBinaryWriter
  w.putString(host.fleetName)
  w.putString(host.tokenSha256)
  w.putString(host.hostId)
  w.putVarUInt(host.formerHostIds.len.uint64)
  for id in host.formerHostIds:
    w.putString(id)
  w.putInt64(host.dailyAllowanceBytes)
  w.putInt64(host.addedAtUnixMillis)
  w.putInt64(host.version)
  w.putString(host.role)
  ch.insertRowBinary("host_registry", registryColumns, w.buf)

proc checkUnbound(registry: HostRegistry; hostId: string) =
  for host in registry.hosts:
    if host.hostId == hostId or hostId in host.formerHostIds:
      raise newException(RegistryError, "host id " & hostId &
        " is already bound to " & host.fleetName)

proc addHost*(ch: ClickHouse; fleetName, hostId: string; nowUnixMillis: int64;
              dailyAllowanceBytes = defaultDailyAllowanceBytes;
              role = ""): string =
  ## Issues a host's token, bound to `fleetName` and `hostId`, and returns it.
  ## The token is shown to the operator this once; the hub keeps its hash.
  ## Not for concurrent use: the operator runs one registry command at a time.
  if not isRegistryName(fleetName):
    raise newException(RegistryError, "not a usable fleet name")
  if not isRegistryName(hostId):
    raise newException(RegistryError, "not a usable host id")
  if dailyAllowanceBytes <= 0:
    raise newException(RegistryError, "the daily allowance must be positive")
  if role.len > 0 and not isRegistryName(role):
    raise newException(RegistryError, "not a usable role")
  let registry = ch.loadRegistry()
  for host in registry.hosts:
    if host.fleetName == fleetName:
      raise newException(RegistryError, "fleet name " & fleetName &
        " is already issued; rebind it instead")
  registry.checkUnbound(hostId)
  result = newToken()
  ch.writeHost(RegisteredHost(fleetName: fleetName,
    tokenSha256: sha256Hex(result), hostId: hostId,
    dailyAllowanceBytes: dailyAllowanceBytes,
    addedAtUnixMillis: nowUnixMillis, version: nowUnixMillis, role: role))

proc rebindHost*(ch: ClickHouse; fleetName, newHostId: string;
                 nowUnixMillis: int64) =
  ## Binds a reinstalled host's new id to its fleet name and token. The old
  ## id is kept as history: its rows keep the fleet name, and it is no longer
  ## accepted from anyone.
  if not isRegistryName(newHostId):
    raise newException(RegistryError, "not a usable host id")
  let registry = ch.loadRegistry()
  var found = -1
  for i, host in registry.hosts:
    if host.fleetName == fleetName:
      found = i
  if found < 0:
    raise newException(RegistryError, "no host named " & fleetName)
  registry.checkUnbound(newHostId)
  var host = registry.hosts[found]
  host.formerHostIds.add(host.hostId)
  host.hostId = newHostId
  host.version = max(host.version + 1, nowUnixMillis)
  ch.writeHost(host)

proc singleInt(answer: string): int64 =
  try: parseBiggestInt(answer.strip())
  except ValueError:
    raise newException(RegistryError, "unreadable ingest figure")

proc admit*(ch: ClickHouse; host: RegisteredHost; artifactBytes,
            formatVersion, nowUnixMillis: int64): AdmissionCheck =
  ## Whether `host` may ship an artifact of `artifactBytes` (decompressed)
  ## in schema version `formatVersion` now: the module header's two rules.
  let params = [("param_f", stringParam(host.fleetName)),
    ("param_day", $(nowUnixMillis - floorMod(nowUnixMillis, millisPerDay)))]
  let newest = ch.execute("SELECT max(format_version) FROM ingest_batches " &
    "WHERE fleet_name = {f:String} AND outcome = '" & acceptedOutcome & "'",
    params[0 .. 0]).singleInt
  if formatVersion < newest:
    return AdmissionCheck(refusal: adFormatDowngrade, detail: "format " &
      $formatVersion & " after this host shipped " & $newest)
  let used = ch.execute("SELECT sum(artifact_bytes) FROM ingest_batches " &
    "WHERE fleet_name = {f:String} AND outcome = '" & acceptedOutcome &
    "' AND received_at_unix_millis >= {day:Int64}", params).singleInt
  if used + artifactBytes > host.dailyAllowanceBytes:
    return AdmissionCheck(refusal: adHostQuota, detail: $used &
      " bytes accepted today, " & $artifactBytes & " more would pass " &
      $host.dailyAllowanceBytes)
  AdmissionCheck(refusal: adAdmitted)

proc recordBatch*(ch: ClickHouse; batch: IngestBatch) =
  ## One received artifact and what became of it.
  var w: RowBinaryWriter
  w.putString(batch.fleetName)
  w.putString(batch.hostId)
  w.putInt64(batch.receivedAtUnixMillis)
  w.putString(batch.digest)
  w.putInt64(batch.artifactBytes)
  w.putInt64(batch.formatVersion)
  w.putString(batch.outcome)
  w.putString(batch.detail)
  for counts in [batch.rowsInserted, batch.rowsSkipped, batch.unshippedPruned]:
    w.putMap(counts)
  w.putInt64(batch.lostUntilUnixMillis)
  w.putMap(batch.rowsErased)
  w.putMap(batch.rowsErasedOnArrival)
  ch.insertRowBinary("ingest_batches", batchColumns, w.buf)
