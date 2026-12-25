## The fleet store's rollups, for trends past raw retention, and their drift
## check.
##
## `key_daily` holds one row per (`host_id`, `hardware_id`, `task_id`,
## `command_stats_id`, `termination`, UTC day) of executions, and
## `ambient_hourly` one per (`host_id`, UTC hour) of ambient samples. Both
## are `AggregatingMergeTree` tables fed by materialized views as rows
## arrive. A materialized view fires on every inserted block, duplicates
## included, so its inputs must arrive once: the hub's anti-join sees to
## that, and `rollupDrift` checks it.
##
## * `sample_count`, `duration_ms_*` and `peak_rss_bytes_max` mean what the
##   socket's figures mean, restricted to one day: a fleet figure named like
##   a local one must mean what the local one means.
## * `cpu_ms_*` and `io_bytes_*` count and sum only the rows where both of
##   their columns are known, so a mean is `sum / count` of known rows.
## * `need_count` counts the rows whose need was read to the run's end, and
##   `need_bytes_max` is the largest of theirs: 0 rows is "unknown", never
##   "needs nothing".
## * `duration_tdigest` is a `quantilesTDigest` state at 0.5, 0.9 and 0.99;
##   a percentile read from it is approximate and is named `…_approx` by
##   whoever reads it, never like the local exact figure.
## * `ambient_hourly` keeps each figure's mean (an `avg` state) and maximum,
##   and its sample count.
##
## A missing `hardware_id` or `task_id` is keyed as "": a sorting key is
## never Nullable.
##
## THE DRIFT CHECK. `rollupDrift` recomputes the last 7 days of both
## rollups from the base tables, read `FINAL`, and counts the keys whose
## counts, sums, minima or maxima differ: a row inserted twice, or a view
## that missed a block. `runquota-hubd` runs it at start and nightly and
## reports it as `runquota_hub_rollup_drift`. The t-digest and the means are
## not compared: they follow from the same rows as the sums and counts.

import std/strutils

import ./clickhouse
import ./hub_table

const
  driftDays* = 7
  durationQuantiles = "0.5, 0.9, 0.99"
  ambientFigures = [("cpu_busy_pct", "Float64"),
    ("mem_available_bytes", "Int64"), ("swap_in_rate", "Float64"),
    ("io_queue_depth", "Float64"), ("load_avg_1m", "Float64"),
    ("self_cpu_pct", "Float64"), ("self_rss_bytes", "Int64"),
    ("foreign_cpu_pct", "Float64"), ("foreign_rss_bytes", "Int64")]
    ## The ambient samples' figures, as the spine names and types them.
  keyDailyKey* = ["host_id", "hardware_id", "task_id", "command_stats_id",
    "termination", "owner_uid", "day"]
    ## `owner_uid` (revision 5) so an erasure reaches the rollup
    ## (`consent`): -1 for an execution with no owner, since a sorting key
    ## cannot be NULL.

proc col(name, chType: string): HubColumn =
  HubColumn(name: name, chType: chType, hubOnly: true)

proc rollupTables*(): seq[HubTable] =
  ## `key_daily` and `ambient_hourly`, for `ddl.createFleetSchema`.
  var keyDaily = HubTable(name: "key_daily", columns: @[
    col("host_id", "String"), col("hardware_id", "String"),
    col("task_id", "String"), col("command_stats_id", "String"),
    col("termination", "String"), col("owner_uid", "Int64"),
    col("day", "Date"),
    col("sample_count", "SimpleAggregateFunction(sum, UInt64)"),
    col("duration_ms_sum", "SimpleAggregateFunction(sum, Int64)"),
    col("duration_ms_min", "SimpleAggregateFunction(min, Int64)"),
    col("duration_ms_max", "SimpleAggregateFunction(max, Int64)"),
    col("peak_rss_bytes_max", "SimpleAggregateFunction(max, Int64)"),
    col("cpu_ms_count", "SimpleAggregateFunction(sum, UInt64)"),
    col("cpu_ms_sum", "SimpleAggregateFunction(sum, Int64)"),
    col("io_bytes_count", "SimpleAggregateFunction(sum, UInt64)"),
    col("io_bytes_sum", "SimpleAggregateFunction(sum, Int64)"),
    col("need_count", "SimpleAggregateFunction(sum, UInt64)"),
    col("need_bytes_max", "SimpleAggregateFunction(max, Int64)"),
    col("duration_tdigest", "AggregateFunction(quantilesTDigest(" &
      durationQuantiles & "), Int64)")],
    key: @keyDailyKey,
    engine: "AggregatingMergeTree PARTITION BY toYYYYMM(day) ORDER BY (" &
      keyDailyKey.join(", ") & ")")
  var ambient = HubTable(name: "ambient_hourly", columns: @[
    col("host_id", "String"), col("hour", "DateTime('UTC')"),
    col("sample_count", "SimpleAggregateFunction(sum, UInt64)")],
    key: @["host_id", "hour"],
    engine: "AggregatingMergeTree PARTITION BY toYYYYMM(hour) " &
      "ORDER BY (host_id, hour)")
  for (figure, kind) in ambientFigures:
    ambient.columns.add(col(figure & "_mean", "AggregateFunction(avg, " &
      kind & ")"))
    ambient.columns.add(col(figure & "_max", "SimpleAggregateFunction(max, " &
      kind & ")"))
  @[keyDaily, ambient]

const
  cpuKnown = "isNotNull(cpu_user_millis) AND isNotNull(cpu_sys_millis)"
  cpuMillis = "assumeNotNull(cpu_user_millis) + assumeNotNull(cpu_sys_millis)"
  ioKnown = "isNotNull(io_read_bytes) AND isNotNull(io_write_bytes)"
  ioBytes = "assumeNotNull(io_read_bytes) + assumeNotNull(io_write_bytes)"
  # A need that is only a lower bound is left out.
  needKnown = "isNotNull(need_bytes) AND coalesce(need_covers_run, 0) = 1"
  # The ids are `FixedString(71)` in `executions` and `String` here (a
  # missing one is keyed as ''), so each is read as text first: '' would
  # otherwise become 71 zero bytes. `termination` is `LowCardinality`.
  executionKey = "host_id, coalesce(CAST(hardware_id AS Nullable(String)), " &
    "'') AS hardware_id, coalesce(CAST(task_id AS Nullable(String)), '') " &
    "AS task_id, command_stats_id, CAST(termination AS String) AS " &
    "termination, coalesce(owner_uid, -1) AS owner_uid, " &
    "toDate(fromUnixTimestamp64Milli(started_at_unix_millis), 'UTC') AS day"
  ambientKey = "host_id, toStartOfHour(fromUnixTimestamp64Milli(" &
    "sampled_at_unix_millis, 'UTC')) AS hour"

proc keyDailyFigures(): string =
  ## The executions' figures per key, as plain aggregates.
  "count() AS sample_count, sum(duration_millis) AS duration_ms_sum, " &
    "min(duration_millis) AS duration_ms_min, max(duration_millis) AS " &
    "duration_ms_max, max(peak_rss_bytes) AS peak_rss_bytes_max, " &
    "countIf(" & cpuKnown & ") AS cpu_ms_count, sumIf(" & cpuMillis & ", " &
    cpuKnown & ") AS cpu_ms_sum, countIf(" & ioKnown & ") AS " &
    "io_bytes_count, sumIf(" & ioBytes & ", " & ioKnown & ") AS " &
    "io_bytes_sum, countIf(" & needKnown & ") AS need_count, " &
    "maxIf(assumeNotNull(need_bytes), " & needKnown & ") AS need_bytes_max"

proc keyDailySelect*(source, where: string): string =
  ## `key_daily`'s rows computed from `source` (an `executions` table,
  ## `FINAL` or not) under `where` ("" for every row): the materialized
  ## view's query, which a rebuild and an erasure's recomputed day share so
  ## the three never disagree.
  "SELECT " & executionKey & ", " & keyDailyFigures() &
    ", quantilesTDigestState(" & durationQuantiles & ")(duration_millis) " &
    "AS duration_tdigest FROM " & source &
    (if where.len > 0: " WHERE " & where else: "") & " GROUP BY " &
    keyDailyKey.join(", ")

proc keyDailyInsert*(target, source, where: string): string =
  ## Rows of `key_daily` computed again into `target`, WITH THE COLUMNS
  ## NAMED: a column added to a store that exists stands at its end, not
  ## where a new store has it, and an insert by position would then write
  ## each figure into its neighbour.
  var columns = @keyDailyKey
  for figure in keyDailyFigures().split(", "):
    let parts = figure.split(" AS ")
    if parts.len > 1: columns.add(parts[^1])
  "INSERT INTO " & target & " (" & (columns & "duration_tdigest").join(", ") &
    ") " & keyDailySelect(source, where)

proc rollupViewStatements*(database: string): seq[string] =
  ## The materialized views that feed the rollups, for `database`, a plain
  ## identifier the caller checked. Each is dropped and created again at
  ## start, before the hub takes a request, so its definition is always
  ## this hub's and no insert runs in between.
  let d = database & "."
  var ambientFigureSql: seq[string] = @[]
  for (figure, _) in ambientFigures:
    ambientFigureSql.add("avgState(" & figure & ") AS " & figure & "_mean")
    ambientFigureSql.add("max(" & figure & ") AS " & figure & "_max")
  @[
    "DROP VIEW IF EXISTS " & d & "key_daily_mv",
    "CREATE MATERIALIZED VIEW " & d & "key_daily_mv TO " & d &
      "key_daily AS " & keyDailySelect(d & "executions", ""),
    "DROP VIEW IF EXISTS " & d & "ambient_hourly_mv",
    "CREATE MATERIALIZED VIEW " & d & "ambient_hourly_mv TO " & d &
      "ambient_hourly AS SELECT " & ambientKey & ", count() AS " &
      "sample_count, " & ambientFigureSql.join(", ") & " FROM " & d &
      "ambient_samples GROUP BY host_id, hour"]

proc rollupDrift*(ch: ClickHouse; nowUnixMillis: int64): int64 =
  ## The number of rollup keys in the last `driftDays` UTC days whose
  ## figures differ from the base tables' (the module header). `ch` names
  ## the fleet database. Raises `ClickHouseError` when ClickHouse fails.
  # Clamped at the epoch: a `Date` before 1970 is not representable, and
  # would make the stored side's bound read nothing.
  let since = $max(0'i64, nowUnixMillis div 86_400_000 * 86_400_000 -
    int64(driftDays - 1) * 86_400_000)
  let keyColumns = keyDailyKey.join(", ")
  var compared: seq[string] = @[]
  for figure in ["sample_count", "duration_ms_sum", "duration_ms_min",
                 "duration_ms_max", "peak_rss_bytes_max", "cpu_ms_count",
                 "cpu_ms_sum", "io_bytes_count", "io_bytes_sum",
                 "need_count", "need_bytes_max"]:
    compared.add("r." & figure & " != b." & figure)
  let executions = ch.execute("SELECT count() FROM (SELECT " & keyColumns &
    ", sum(sample_count) AS sample_count, sum(duration_ms_sum) AS " &
    "duration_ms_sum, min(duration_ms_min) AS duration_ms_min, " &
    "max(duration_ms_max) AS duration_ms_max, max(peak_rss_bytes_max) AS " &
    "peak_rss_bytes_max, sum(cpu_ms_count) AS cpu_ms_count, " &
    "sum(cpu_ms_sum) AS cpu_ms_sum, sum(io_bytes_count) AS io_bytes_count, " &
    "sum(io_bytes_sum) AS io_bytes_sum, sum(need_count) AS need_count, " &
    "max(need_bytes_max) AS need_bytes_max FROM key_daily WHERE day >= " &
    "toDate(fromUnixTimestamp64Milli(toInt64(" & since & ")), 'UTC') " &
    "GROUP BY " & keyColumns & ") AS r FULL OUTER JOIN (SELECT " &
    executionKey & ", " & keyDailyFigures() & " FROM executions FINAL " &
    "WHERE started_at_unix_millis >= " & since & " GROUP BY " & keyColumns &
    ") AS b USING (" & keyColumns & ") WHERE " & compared.join(" OR ") &
    " FORMAT TSV")
  var ambientCompared = @["r.sample_count != b.sample_count"]
  var ambientStored = @["sum(sample_count) AS sample_count"]
  var ambientBase = @["count() AS sample_count"]
  for (figure, _) in ambientFigures:
    ambientCompared.add("r." & figure & "_max != b." & figure & "_max")
    ambientStored.add("max(" & figure & "_max) AS " & figure & "_max")
    ambientBase.add("max(" & figure & ") AS " & figure & "_max")
  let ambient = ch.execute("SELECT count() FROM (SELECT host_id, hour, " &
    ambientStored.join(", ") & " FROM ambient_hourly WHERE hour >= " &
    "fromUnixTimestamp64Milli(toInt64(" & since & "), 'UTC') GROUP BY " &
    "host_id, hour) AS r FULL OUTER JOIN (SELECT " & ambientKey & ", " &
    ambientBase.join(", ") & " FROM ambient_samples FINAL WHERE " &
    "sampled_at_unix_millis >= " & since & " GROUP BY host_id, hour) AS b " &
    "USING (host_id, hour) WHERE " & ambientCompared.join(" OR ") &
    " FORMAT TSV")
  try:
    parseBiggestInt(executions.strip()) + parseBiggestInt(ambient.strip())
  except ValueError:
    raise newException(ClickHouseError, "unreadable drift count")
