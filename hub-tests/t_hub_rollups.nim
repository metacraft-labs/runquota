## The fleet store's rollups and their drift check (Fleet-Store § Schema,
## "Rollups"; § Inserting by the lattice, second line).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Ingested executions and ambient samples are rolled up per key and per
##   hour, each counted once, with their sums, extremes and an approximate
##   duration percentile; the drift is 0 and is reported in `/metrics`.
##   THE POSITIVE CONTROL.
## * The resend of an artifact adds nothing to a rollup. (The milestone's
##   "every rollup counts each row once".)
## * A block inserted twice, which the rollups count and the base tables
##   collapse, is found as drift, per key. Mutations: the drift check
##   comparing nothing; the base read without FINAL.
##
## NO MOCKS: a real ClickHouse server; executions from the observation
## store's export through the hub's ingest. The ambient samples are
## inserted directly: the test artifacts carry none.

import std/[os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture]

const
  Now = 20_000'i64 * 86_400_000 + 3_600_000
  DriftAt = 3'i64 * 86_400_000
    ## The drift check's "now": the test rows start in the epoch's first day.

proc driftNow(): int64 {.gcsafe.} = DriftAt

suite "the fleet store's rollups":
  var ch: ClickHouseFixture
  var dir = ""
  var db: ClickHouse
  var hosts: seq[RegisteredHost]
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_rollups_", "")
    doAssert createFleetSchema(ch.client, "fleet") == ""
    db = ch.client
    db.database = "fleet"
    discard db.addHost("one", "host-one", Now)
    discard db.addHost("two", "host-two", Now)
    hosts = db.loadRegistry().hosts
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc q(sql: string): string =
    db.execute(sql & " FORMAT TSV").strip()

  proc ingestAll(): seq[string] =
    for host in hosts:
      let artifact = buildArtifacts(dir / host.hostId,
        defaultSpec(host.hostId))[0]
      result.add(artifact)
      let r = db.ingestArtifact(host, artifact,
        createTempDir("scratch_", "", dir), Now)
      doAssert r.refusal == "", r.refusal & " " & r.detail

  proc addAmbient() =
    discard db.execute("INSERT INTO ambient_samples (host_id, " &
      "sampled_at_unix_millis, cpu_busy_pct, mem_available_bytes, " &
      "swap_in_rate, io_queue_depth, load_avg_1m, self_cpu_pct, " &
      "self_rss_bytes, foreign_cpu_pct, foreign_rss_bytes) VALUES " &
      "('host-one', 1000, 10, 100, 0, 1, 0.5, 1, 10, 2, 20), " &
      "('host-one', 2000, 30, 300, 0, 3, 1.5, 3, 30, 4, 40), " &
      "('host-one', 3600000, 50, 500, 0, 5, 2.5, 5, 50, 6, 60)")

  test "rolled up once, with their figures; no drift; in the metrics":
    discard ingestAll()
    addAmbient()
    check q("SELECT sum(sample_count) FROM key_daily") == "8"
    check q("SELECT count() FROM (SELECT host_id FROM key_daily GROUP BY " &
      "host_id, hardware_id, task_id, command_stats_id, termination, day)") ==
      "4"
    check q("SELECT sum(sample_count), sum(duration_ms_sum), " &
      "min(duration_ms_min), max(duration_ms_max), max(peak_rss_bytes_max), " &
      "sum(cpu_ms_count) FROM key_daily WHERE host_id = 'host-one'") ==
      "4\t400\t100\t100\t1001\t0"
    checkpoint "stored: " & q("SELECT host_id, hardware_id, task_id, " &
      "command_stats_id, termination, day, sum(sample_count), " &
      "sum(duration_ms_sum), min(duration_ms_min), max(duration_ms_max), " &
      "max(peak_rss_bytes_max), sum(cpu_ms_count), sum(cpu_ms_sum), " &
      "sum(io_bytes_count), sum(io_bytes_sum) FROM key_daily GROUP BY " &
      "host_id, hardware_id, task_id, command_stats_id, termination, day " &
      "ORDER BY ALL")
    checkpoint "base: " & q("SELECT host_id, hardware_id, task_id, " &
      "command_stats_id, termination, started_at_unix_millis, " &
      "duration_millis, peak_rss_bytes, cpu_user_millis, io_read_bytes " &
      "FROM executions FINAL ORDER BY ALL")
    check q("SELECT count() FROM key_daily WHERE task_id = '' OR " &
      "hardware_id = ''") == "0"
    check q("SELECT round(quantilesTDigestMerge(0.5, 0.9, 0.99)" &
      "(duration_tdigest)[1]) FROM key_daily") == "100"
    check q("SELECT hour, sum(sample_count), round(avgMerge(" &
      "cpu_busy_pct_mean)), max(mem_available_bytes_max) FROM " &
      "ambient_hourly GROUP BY hour ORDER BY hour") ==
      "1970-01-01 00:00:00\t2\t20\t300\n1970-01-01 01:00:00\t1\t50\t500"
    check rollupDrift(db, DriftAt) == 0
    var service = newHubService(db, dir / "scratch")
    service.now = driftNow
    check "runquota_hub_rollup_drift" notin service.handleMetrics().body
    service.checkRollups()
    check "runquota_hub_rollup_drift 0\n" in service.handleMetrics().body

  test "the resend adds nothing to a rollup":
    let artifacts = ingestAll()
    let r = db.ingestArtifact(hosts[0], artifacts[0],
      createTempDir("scratch_", "", dir), Now)
    check r.refusal == ""
    check q("SELECT sum(sample_count) FROM key_daily") == "8"
    check rollupDrift(db, DriftAt) == 0

  test "a block inserted twice is drift, per key":
    discard ingestAll()
    addAmbient()
    discard db.execute("INSERT INTO executions SELECT * FROM executions " &
      "WHERE host_id = 'host-one'")
    check q("SELECT sum(sample_count) FROM key_daily") == "12"
    check rollupDrift(db, DriftAt) == 2
    discard db.execute("INSERT INTO ambient_samples SELECT * FROM " &
      "ambient_samples WHERE sampled_at_unix_millis = 3600000")
    check rollupDrift(db, DriftAt) == 3
    # Outside the checked days, nothing is compared.
    check rollupDrift(db, DriftAt + 30'i64 * 86_400_000) == 0
