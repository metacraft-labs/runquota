## Consent and erasure at the fleet hub (docs/database.md, "Shipping to the
## fleet store"): the hosts' consent intervals and erasures as they arrive
## in artifacts (store schema 17 and later), the tombstones they leave, the
## erasure of stored rows, and the operator's `owners forget`.
##
## A TOMBSTONE IS FOREVER. An erasure records (host, owner, erased_before)
## in `owner_erasure`, then deletes that owner's rows of that host that
## started before `erased_before`, and every later ingest drops such rows
## on arrival (`ingest`). So a row erased once is never inserted again,
## whether a resend, a backfill or a restored host store brings it.
##
## THE DELETES, in the order that keeps every reference whole: the rows
## reached through an execution (profiles, extension and carried rows),
## then the executions (the owner's own, and every execution of a run the
## tombstone covers, whoever owns it: a run's executions go with it, as on
## the host), then those runs, with their run ends; then the owner's
## benchmark records made before the erasure, their results and
## attestations first.
## `key_daily` twice. Before the executions go, every day an erased
## execution counts in (another owner's, in a covered run; the owner's own,
## past the erasure's day) is recomputed without it.
## After the deletes, the owner's rows of every day up to the erasure's
## day go, and that day is recomputed from the raw rows that remain. Each `DELETE` is
## a lightweight one, applied synchronously
## (https://clickhouse.com/docs/en/sql-reference/statements/delete), and
## `OPTIMIZE ... PARTITION ID ... FINAL` then rewrites each partition a
## delete touched, so the rows are gone from disk, not only masked until a
## merge; `optimize_throw_if_noop` makes a merge ClickHouse declines (no
## room, say) an error rather than a silent success
## (https://clickhouse.com/docs/en/sql-reference/statements/optimize).
##
## NO SHIPPED VALUE IN A STATEMENT'S TEXT, which `system.query_log` keeps:
## a statement names its rows through a subquery on `owner_erasure` by the
## erasure's id, a digest, and the tombstone itself is written as
## `RowBinary` (`clickhouse.nim`, the logging rule).

import std/[options, sets, strutils, tables]

import runquota_core/sha256
import runquota_core/sqlite_inproc
import runquota_observation_store
import ./clickhouse
import ./registry
import ./rowbinary
import ./rollups

type
  ShippedConsent* = object
    ownerUid*: int64
    openedAtUnixMillis*: int64
    closedAtUnixMillis*: Option[int64]

  ShippedErasure* = object
    ownerUid*: int64
    erasedBeforeUnixMillis*: int64
    requestedAtUnixMillis*: int64

  ForgetResult* = object
    ok*: bool
    detail*: string
    erased*: seq[(string, int64)]
      ## Per table, the rows removed.

const
  consentColumns = ["host_id", "owner_uid", "opened_at_unix_millis",
    "closed_at_unix_millis", "version"]
  erasureColumns = ["erasure_id", "host_id", "owner_uid",
    "erased_before_unix_millis", "requested_at_unix_millis", "source",
    "recorded_at_unix_millis"]
  operatorErasureOutcome* = "erased-by-operator"
    ## `ingest_batches.outcome` of an operator's erasure (`owners forget`):
    ## recorded like a host's, with the rows it removed.
  syncDelete = [("lightweight_deletes_sync", "2"), ("mutations_sync", "2")]
    ## Each delete returns once it is applied, so the next one and the
    ## caller's reads see it.

proc erasureId*(hostId: string; ownerUid, erasedBefore: int64): string =
  ## The tombstone's id: a digest of what it covers, so the same erasure
  ## sent twice is one tombstone, and the id discloses nothing.
  sha256Hex(hostId & "|" & $ownerUid & "|" & $erasedBefore)[0 ..< 32]

proc readShippedConsent*(artifactPath: string;
                         consents: var seq[ShippedConsent];
                         erasures: var seq[ShippedErasure]): string =
  ## The consent intervals and erasures an artifact carries (none before
  ## schema 17, whose artifacts have neither table): "" or why not.
  let tables = runReadOnlyScript(artifactPath,
    "select name from sqlite_master " &
    "where type = 'table' and name in ('fleet_consent', 'fleet_erasure');")
  if not tables.ok:
    return "cannot list the artifact's tables: " & tables.error.strip()
  let names = tables.output
  if "fleet_consent" in names:
    let rows = runReadOnlyScript(artifactPath, "select owner_uid || '|' || " &
      "opened_at_unix_millis || '|' || coalesce(closed_at_unix_millis, " &
      "'-') from fleet_consent;")
    if not rows.ok:
      return "cannot read fleet_consent: " & rows.error.strip()
    for line in rows.output.splitLines():
      let f = line.split('|')
      if f.len != 3:
        continue
      try:
        consents.add(ShippedConsent(ownerUid: parseBiggestInt(f[0]),
          openedAtUnixMillis: parseBiggestInt(f[1]),
          closedAtUnixMillis: (if f[2] == "-": none(int64)
          else: some(int64(parseBiggestInt(f[2]))))))
      except ValueError:
        return "an unreadable fleet_consent row"
  if "fleet_erasure" in names:
    let rows = runReadOnlyScript(artifactPath, "select owner_uid || '|' || " &
      "erased_before_unix_millis || '|' || requested_at_unix_millis from " &
      "fleet_erasure;")
    if not rows.ok:
      return "cannot read fleet_erasure: " & rows.error.strip()
    for line in rows.output.splitLines():
      let f = line.split('|')
      if f.len != 3:
        continue
      try:
        erasures.add(ShippedErasure(ownerUid: parseBiggestInt(f[0]),
          erasedBeforeUnixMillis: parseBiggestInt(f[1]),
          requestedAtUnixMillis: parseBiggestInt(f[2])))
      except ValueError:
        return "an unreadable fleet_erasure row"
  ""

proc loadTombstones*(ch: ClickHouse; hostId: string): Table[int64, int64] =
  ## Each owner of `hostId` with a tombstone, and the latest
  ## `erased_before` among them. The host id is the statement's only
  ## parameter.
  let answer = ch.execute("SELECT owner_uid, max(erased_before_unix_millis) " &
    "FROM owner_erasure WHERE host_id = {h:String} GROUP BY owner_uid " &
    "FORMAT TSV", [("param_h", stringParam(hostId))])
  for line in answer.splitLines():
    let f = line.split('\t')
    if f.len == 2:
      try:
        result[parseBiggestInt(f[0])] = parseBiggestInt(f[1])
      except ValueError:
        raise newException(ClickHouseError, "an unreadable tombstone")

proc recordConsent*(ch: ClickHouse; hostId: string;
                    consents: openArray[ShippedConsent]) =
  ## The intervals as shipped; the latest state of each wins (a closed one
  ## outranks its open self).
  if consents.len == 0:
    return
  var w: RowBinaryWriter
  for c in consents:
    w.putString(hostId)
    w.putInt64(c.ownerUid)
    w.putInt64(c.openedAtUnixMillis)
    w.putNullableInt64(c.closedAtUnixMillis)
    w.putInt64(c.closedAtUnixMillis.get(0))
  ch.insertRowBinary("owner_consent", consentColumns, w.buf)

proc recordTombstone*(ch: ClickHouse; hostId: string; ownerUid,
                      erasedBefore, requestedAt: int64; source: string;
                      nowUnixMillis: int64): string =
  ## Writes the tombstone and returns its id.
  result = erasureId(hostId, ownerUid, erasedBefore)
  var w: RowBinaryWriter
  w.putString(result)
  w.putString(hostId)
  w.putInt64(ownerUid)
  w.putInt64(erasedBefore)
  w.putInt64(requestedAt)
  w.putString(source)
  w.putInt64(nowUnixMillis)
  ch.insertRowBinary("owner_erasure", erasureColumns, w.buf)

proc executionTables(ch: ClickHouse): seq[string] =
  ## The stored tables keyed by an execution, besides `executions`: the
  ## profiles, the carried extension rows and every approved extension's.
  result = @["execution_cpu_profiles", "execution_memory_profiles",
    carriedExtensionTable]
  let answer = ch.execute("SELECT name FROM system.tables WHERE database = " &
    "currentDatabase() AND startsWith(name, 'ext_') AND engine NOT LIKE " &
    "'%View' FORMAT TSV")
  for line in answer.splitLines():
    if line.len > 0 and isPlainIdentifier(line):
      result.add(line)

proc eraseStored*(ch: ClickHouse; erasure: string): seq[(string, int64)] =
  ## Applies the tombstone `erasure` (its id) to the stored rows, in the
  ## module header's order: per table, the rows removed. Idempotent: run
  ## again, it removes nothing more. Raises `ClickHouseError`.
  let id = [("param_e", stringParam(erasure))]
  let tomb = "(SELECT host_id, owner_uid, erased_before_unix_millis FROM " &
    "owner_erasure WHERE erasure_id = {e:String} LIMIT 1)"
  let coveredRuns = "SELECT r.host_id, r.run_id FROM runs AS r INNER JOIN " &
    tomb & " AS t ON r.host_id = t.host_id AND r.owner_uid = t.owner_uid " &
    "WHERE r.started_at_unix_millis < t.erased_before_unix_millis"
  # One SELECT, no UNION: ClickHouse refuses a union inside a mutation's
  # subquery ("UNION mode ... must be normalized").
  let erasedExecutions = "SELECT x.host_id, x.execution_id FROM executions " &
    "AS x INNER JOIN " & tomb & " AS t ON x.host_id = t.host_id WHERE " &
    "(x.owner_uid = t.owner_uid AND x.started_at_unix_millis < " &
    "t.erased_before_unix_millis) OR (x.host_id, x.run_id) IN (" &
    coveredRuns & ")"
  # Every execution of a covered run is gone by the time this is read, so
  # the guard only keeps a run whose execution a concurrent ingest added.
  let erasedRuns = coveredRuns & " AND (r.host_id, r.run_id) NOT IN " &
    "(SELECT host_id, run_id FROM executions)"
  var own = initHashSet[string]()
    ## "table|partition" this erasure deleted from: its own, whose merge
    ## must succeed (`optimize_throw_if_noop`).
  proc erase(table, where: string): int64 =
    let counted = ch.execute("SELECT count() FROM " & table & " WHERE " &
      where & " FORMAT TSV", id).strip()
    try: result = parseBiggestInt(counted)
    except ValueError: raise newException(ClickHouseError,
      "an unreadable count of " & table)
    if result > 0:
      for line in ch.execute("SELECT DISTINCT _partition_id FROM " & table &
          " WHERE " & where & " FORMAT TSV", id).splitLines():
        if line.len > 0:
          own.incl(table & "|" & line)
      discard ch.execute("DELETE FROM " & table & " WHERE " & where,
        @id & @syncDelete)
  # EVERY ROLLUP DAY AN ERASED EXECUTION COUNTS IN, before the executions
  # go: another owner's (a service account's step in a person's session)
  # and the owner's own past the erasure's day (a covered run that crossed
  # midnight). Those (host, owner, day) are known only while the
  # executions exist, so they are recomputed now from the executions that
  # remain once the erased ones are left out. Both statements always run,
  # whatever the delete found: a rerun after a crash between them (the
  # rows deleted, the recompute not made) recomputes, and a rerun after
  # both recomputes the same figures. Once the executions are gone there is
  # no such day. The rows replaced here are not counted as erased.
  let dayOf = "toDate(fromUnixTimestamp64Milli(started_at_unix_millis), " &
    "'UTC')"
  let affectedDays = "SELECT host_id, coalesce(owner_uid, -1), " & dayOf &
    " FROM executions WHERE (host_id, execution_id) IN (" &
    erasedExecutions & ")"
  discard erase("key_daily", "(host_id, owner_uid, day) IN (" &
    affectedDays & ")")
  discard ch.execute("INSERT INTO key_daily " & keyDailySelect(
    "executions FINAL", "(host_id, coalesce(owner_uid, -1), " & dayOf &
    ") IN (" & affectedDays & ") AND (host_id, execution_id) NOT IN (" &
    erasedExecutions & ")"), id)
  for table in ch.executionTables():
    let n = erase(table, "(host_id, execution_id) IN (" & erasedExecutions &
      ")")
    if n > 0:
      result.add((table, n))
  let executions = erase("executions", "(host_id, execution_id) IN (" &
    erasedExecutions & ")")
  if executions > 0:
    result.add(("executions", executions))
  # The run ends before their runs, both by the runs that lost their last
  # execution, which the executions' delete above has just decided.
  let runEnds = erase("run_ends", "(host_id, run_id) IN (" & erasedRuns & ")")
  if runEnds > 0:
    result.add(("run_ends", runEnds))
  let runs = erase("runs", "(host_id, run_id) IN (" & erasedRuns & ")")
  if runs > 0:
    result.add(("runs", runs))
  # The owner's benchmark records made before the erasure, their results
  # and attestations first (`benchmarks`).
  let erasedRecords = "SELECT b.host_id, b.record_id FROM benchmark_records " &
    "AS b INNER JOIN " & tomb & " AS t ON b.host_id = t.host_id AND " &
    "b.owner_uid = t.owner_uid WHERE b.recorded_at_unix_millis < " &
    "t.erased_before_unix_millis"
  for table in ["benchmark_results", "benchmark_attestations",
                "benchmark_records"]:
    let n = erase(table, "(host_id, record_id) IN (" & erasedRecords & ")")
    if n > 0:
      result.add((table, n))
  # The rollup, by day: every day up to the erasure's own is the owner's
  # rows deleted; that day is recomputed from the raw rows that remain.
  let owner = "(host_id, owner_uid) IN (SELECT host_id, owner_uid FROM " &
    "owner_erasure WHERE erasure_id = {e:String})"
  let boundary = "(SELECT toDate(fromUnixTimestamp64Milli(" &
    "erased_before_unix_millis), 'UTC') FROM owner_erasure WHERE " &
    "erasure_id = {e:String} LIMIT 1)"
  let rollup = erase("key_daily", owner & " AND day <= " & boundary)
  if rollup > 0:
    result.add(("key_daily", rollup))
  # Always, as above: a crash after the delete must not leave the day
  # empty on the rerun, which deletes nothing.
  discard ch.execute("INSERT INTO key_daily " & keyDailySelect(
    "executions FINAL", "(host_id, coalesce(owner_uid, -1)) IN (SELECT " &
    "host_id, owner_uid FROM owner_erasure WHERE erasure_id = " &
    "{e:String}) AND toDate(fromUnixTimestamp64Milli(" &
    "started_at_unix_millis), 'UTC') = " & boundary), id)
  # THE ROWS LEAVE THE DISK: every partition of every table an erasure
  # deletes from that still holds a part with masked rows, read from
  # `system.parts` rather than from this run's counts. So a run that
  # stopped after its deletes (a declined merge throws, and the host sends
  # the artifact again) compacts on the next, which deletes nothing. Only a
  # partition this erasure deleted from must merge now (a refusal throws,
  # and the artifact is sent again); any other is compacted as far as
  # ClickHouse will, so one partition that cannot merge never stops every
  # later erasure, and with it every host that sends one.
  # https://clickhouse.com/docs/en/operations/system-tables/parts
  var erasable = ch.executionTables()
  erasable.add(["executions", "run_ends", "runs", "key_daily",
    "benchmark_results", "benchmark_attestations", "benchmark_records"])
  for table in erasable:
    let partitions = ch.execute("SELECT DISTINCT partition_id FROM " &
      "system.parts WHERE database = currentDatabase() AND table = " &
      "{t:String} AND active AND has_lightweight_delete FORMAT TSV",
      [("param_t", stringParam(table))])
    for line in partitions.splitLines():
      # A partition id is the hub's own (a month, `all`): checked anyway,
      # since it is written into the OPTIMIZE statement.
      if line.len > 0 and line.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9',
          '_', '-'}):
        let mustMerge = (table & "|" & line) in own
        discard ch.execute("OPTIMIZE TABLE " & table & " PARTITION ID '" &
          line & "' FINAL", [("optimize_throw_if_noop",
            if mustMerge: "1" else: "0")])

proc forgetOwner*(ch: ClickHouse; fleetName: string; ownerUid: int64;
                  nowUnixMillis: int64): ForgetResult =
  ## `runquota-hubd owners forget <fleet-name> <owner_uid>`: a tombstone
  ## with `source = operator` and `erased_before` now, under the fleet
  ## name's current host id and every former one, each applied. The caller
  ## holds the hub's writer lock. Never raises.
  var hostIds: seq[string] = @[]
  try:
    for host in ch.loadRegistry().hosts:
      if host.fleetName == fleetName:
        hostIds.add(host.hostId)
        hostIds.add(host.formerHostIds)
  except ClickHouseError as error:
    return ForgetResult(detail: "cannot read the host registry: " & error.msg)
  if hostIds.len == 0:
    return ForgetResult(detail: "no host is registered as " & fleetName)
  var totals = initOrderedTable[string, int64]()
  try:
    for hostId in hostIds:
      let id = ch.recordTombstone(hostId, ownerUid, nowUnixMillis,
        nowUnixMillis, "operator", nowUnixMillis)
      var batch = IngestBatch(fleetName: fleetName, hostId: hostId,
        receivedAtUnixMillis: nowUnixMillis,
        outcome: operatorErasureOutcome)
      for (table, n) in ch.eraseStored(id):
        totals[table] = totals.getOrDefault(table) + n
        batch.rowsErased.add((table, n))
      # The record of what the operator erased, where the hub records
      # every erasure: no owner in it, only the counts.
      ch.recordBatch(batch)
  except ClickHouseError as error:
    return ForgetResult(detail: "the erasure stopped: " & error.msg)
  result.ok = true
  for table, n in totals:
    result.erased.add((table, n))
