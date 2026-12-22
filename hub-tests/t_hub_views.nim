## The fleet store's views (`v_*`): what Grafana and
## the read API read.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Each host shows with its fleet name, role and operating system, and
##   every event with its fleet name and owner's name. THE POSITIVE CONTROL.
## * A row stored twice (a resend the anti-join missed, a merge not yet
##   run) is read once. Mutation: a view not reading FINAL.
## * `v_owners` groups a Windows owner by `owner_uid` across hosts and keeps
##   every other owner per host; a name is shown only when every host
##   agrees, each host's own beside it, so no host renames another's owner.
##   Mutations: Windows owners kept per host; every owner grouped by
##   `owner_uid`; the newest name across hosts taken.
## * After a rebind the retired id keeps its fleet name, not current.
##   Mutation: former ids left out of `v_fleet_names`.
## * A join that matches nothing reads NULL, never `''` or `0`: a host no
##   registry entry names, an owner no host described, a host with no
##   hardware. Grafana shows NULL as "no value" and drops it from a group,
##   where `''` would be a fleet name of its own. Mutation: a view made
##   without `join_use_nulls = 1`.
## * No `v_*` view names a column by a qualified name (`e.host_id`), and
##   `v_runs` and `v_executions` name every event column as the table
##   does (`host_id`), in the order the hub declares the table, which on
##   this fresh store is the table's own. Mutation: `r.*` / `e.*` in place
##   of the column list.
## * A reader granted only the views and the rollups, as Grafana's
##   `grafana_ro` is, reads every view (and sees the hosts through one) and
##   both rollups, and is refused every other table. ClickHouse runs a view
##   as its reader by default (`SQL SECURITY INVOKER`), which would refuse
##   such a reader every view. Mutation: a view made without
##   `DEFINER = CURRENT_USER SQL SECURITY DEFINER`.
##
## NO MOCKS: a real ClickHouse server, artifacts from the observation
## store's export ingested by the hub's own ingest. The Windows owners are
## inserted directly: the hosts that ship them are Windows hosts.

import std/[algorithm, strutils, tempfiles, os, unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import support/[artifacts, clickhouse_fixture]

const Now = 20_000'i64 * 86_400_000 + 3_600_000

suite "the fleet store's views":
  var ch: ClickHouseFixture
  var dir = ""
  var db: ClickHouse
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_views_", "")
    doAssert createFleetSchema(ch.client, "fleet") == ""
    db = ch.client
    db.database = "fleet"
    discard db.addHost("one", "host-one", Now, role = "ci")
    discard db.addHost("two", "host-two", Now)
    for host in db.loadRegistry().hosts:
      let artifact = buildArtifacts(dir / host.hostId,
        defaultSpec(host.hostId))[0]
      let scratch = createTempDir("scratch_", "", dir)
      let r = db.ingestArtifact(host, artifact, scratch, Now)
      doAssert r.refusal == "", r.refusal & " " & r.detail
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc q(sql: string): string =
    db.execute(sql & " FORMAT TSV").strip()

  test "hosts and events carry their fleet names and owners":
    check q("SELECT fleet_name, role, os, current, hardware_id != '' " &
      "FROM v_hosts ORDER BY fleet_name") == "one\tci\tlinux\t1\t1\n" &
      "two\t\tlinux\t1\t1"
    check q("SELECT count() FROM v_executions") == "8"
    check q("SELECT count() FROM v_executions WHERE fleet_name IS NULL") ==
      "0"
    # The name as shipped (a `default` export ships it as a redaction
    # token), from the host's own owner row.
    let shipped = q("SELECT DISTINCT name FROM users FINAL")
    check shipped.len > 0
    check q("SELECT DISTINCT owner_name FROM v_executions") == shipped
    check q("SELECT DISTINCT os FROM v_executions") == "linux"
    check q("SELECT toTypeName(started_at) FROM v_executions LIMIT 1") ==
      "DateTime64(3)"
    check q("SELECT fleet_name, count() FROM v_runs GROUP BY fleet_name " &
      "ORDER BY fleet_name") == "one\t2\ntwo\t2"
    check q("SELECT DISTINCT owner_key FROM v_runs ORDER BY owner_key") ==
      "host-one:2001\nhost-two:2001"

  test "the events' columns are read by their own names":
    # `r.*` and `e.*` over a join named the shared columns `r.host_id`
    # and `e.host_id`, which a reader can only quote. No view the hub
    # makes may name a column so: every `v_*` view in the store is read,
    # and the list is checked to hold every view the hub creates, so a
    # view that failed to appear cannot pass by its absence.
    check q("SELECT name FROM system.tables WHERE database = 'fleet' " &
      "AND startsWith(name, 'v_') ORDER BY name") ==
      viewNames().sorted().join("\n")
    check q("SELECT count() FROM system.columns WHERE database = " &
      "'fleet' AND startsWith(table, 'v_')") != "0"
    check q("SELECT groupArray(table || '.' || name) FROM system.columns " &
      "WHERE database = 'fleet' AND startsWith(table, 'v_') AND " &
      "position(name, '.') > 0") == "[]"
    check q("SELECT count() FROM (SELECT host_id, hardware_id, task_id, " &
      "owner_uid FROM v_executions)") == "8"
    check q("SELECT count() FROM (SELECT host_id, project_id, owner_uid " &
      "FROM v_runs)") == "4"
    # Every event column, in the table's order (a fresh store's), before
    # the view's own.
    for (view, table) in [("v_runs", "runs"), ("v_executions",
                          "executions")]:
      checkpoint view
      # Its stored columns: the time aliases (revision 4) are computed when
      # read, and the view states its own times.
      let tableColumns = q("SELECT name FROM system.columns WHERE " &
        "database = 'fleet' AND table = '" & table & "' AND " &
        "default_kind != 'ALIAS' ORDER BY position")
      let viewColumns = q("SELECT name FROM system.columns WHERE " &
        "database = 'fleet' AND table = '" & view & "' ORDER BY position")
      check viewColumns.startsWith(tableColumns & "\n")
    check q("SELECT toTypeName(repository) FROM v_executions LIMIT 1") ==
      "Nullable(String)"

  test "a row stored twice is read once":
    for table in ["executions", "runs", "users", "hosts", "host_registry",
                  "hardware_identities", "host_hardware"]:
      discard db.execute("INSERT INTO " & table & " SELECT * FROM " & table)
    check q("SELECT count() FROM executions") == "16"
    check q("SELECT count() FROM v_executions") == "8"
    check q("SELECT count() FROM v_runs") == "4"
    check q("SELECT count() FROM v_hosts") == "2"
    check q("SELECT count() FROM v_users") == "2"

  test "Windows owners are one person across hosts, others per host":
    discard db.execute("INSERT INTO users (host_id, owner_uid, " &
      "principal_kind, principal, name, first_seen_at_unix_millis, " &
      "name_updated_at_unix_millis) VALUES " &
      "('host-one', 777, 'sid', 'redacted-1', 'alice', 3, 5), " &
      "('host-two', 777, 'sid', 'redacted-2', 'alice-b', 4, 9)")
    let shipped = q("SELECT DISTINCT name FROM users FINAL WHERE " &
      "owner_uid = 2001")
    check q("SELECT owner_key, name, first_seen_at_unix_millis, " &
      "arraySort(host_ids), arraySort(fleet_names) FROM v_owners " &
      "ORDER BY owner_key") ==
      "host-one:2001\t" & shipped & "\t1\t['host-one']\t['one']\n" &
      "host-two:2001\t" & shipped & "\t1\t['host-two']\t['two']\n" &
      "sid:777\t\\N\t3\t['host-one','host-two']\t['one','two']"
    # Each host's own name, and no host's name taken for the others', even
    # one shipped as renamed far in the future.
    check q("SELECT names FROM v_owners WHERE owner_key = 'sid:777'") ==
      "[('one','alice'),('two','alice-b')]"
    discard db.execute("INSERT INTO users (host_id, owner_uid, " &
      "principal_kind, principal, name, first_seen_at_unix_millis, " &
      "name_updated_at_unix_millis) VALUES " &
      "('host-two', 777, 'sid', 'redacted-2', 'alice', 4, 9)")
    check q("SELECT name FROM v_owners WHERE owner_key = 'sid:777'") ==
      "alice"

  test "a retired host id keeps its fleet name":
    db.rebindHost("one", "host-one-b", Now + 1)
    check q("SELECT host_id, current FROM v_fleet_names WHERE " &
      "fleet_name = 'one' ORDER BY host_id") ==
      "host-one\t0\nhost-one-b\t1"
    check q("SELECT fleet_name, current FROM v_hosts WHERE " &
      "host_id = 'host-one'") == "one\t0"
    check q("SELECT count() FROM v_executions WHERE fleet_name = 'one'") ==
      "4"

  test "a join that matches nothing reads NULL":
    # A host no registry entry names, and its run and execution by an
    # owner it never described: rows the ingest would refuse, inserted
    # directly so every view has a join with nothing to match.
    proc copyAsHostX(table, replaced: string) =
      # One of host-one's rows, under host-x. The filter is in a subquery:
      # ClickHouse resolves an alias before a column, so a WHERE beside
      # `REPLACE ('host-x' AS host_id)` would read the alias and copy
      # nothing.
      discard db.execute("INSERT INTO " & table & " SELECT * REPLACE (" &
        replaced & ") FROM (SELECT * FROM " & table & " FINAL WHERE " &
        "host_id = 'host-one' LIMIT 1)")
      require q("SELECT count() FROM " & table & " WHERE host_id = " &
        "'host-x'") == "1"
    copyAsHostX("hosts", "'host-x' AS host_id")
    copyAsHostX("runs", "'host-x' AS host_id, 9999 AS owner_uid")
    copyAsHostX("executions", "'host-x' AS host_id, 9999 AS owner_uid")
    copyAsHostX("users", "'host-x' AS host_id")
    check q("SELECT isNull(fleet_name), isNull(role), isNull(current), " &
      "isNull(hardware_id), isNull(os) FROM v_hosts WHERE " &
      "host_id = 'host-x'") == "1\t1\t1\t1\t1"
    check q("SELECT isNull(fleet_name) FROM v_users WHERE " &
      "host_id = 'host-x'") == "1"
    check q("SELECT isNull(fleet_name), isNull(owner_name), owner_key " &
      "FROM v_runs WHERE host_id = 'host-x'") == "1\t1\thost-x:9999"
    check q("SELECT isNull(fleet_name), isNull(owner_name), owner_key " &
      "FROM v_executions WHERE host_id = 'host-x'") ==
      "1\t1\thost-x:9999"
    # A grouping skips the unnamed host rather than naming it `''`.
    check q("SELECT arraySort(fleet_names) FROM v_owners WHERE " &
      "owner_key = 'host-x:2001'") == "[]"
    check q("SELECT DISTINCT fleet_name FROM v_executions ORDER BY " &
      "fleet_name") == "one\ntwo\n\\N"
    # The executions the hub ingested still match everything.
    check q("SELECT countIf(isNull(fleet_name) OR isNull(owner_name) OR " &
      "isNull(cpu_model)) FROM v_executions WHERE host_id != 'host-x'") ==
      "0"

  test "the record of received batches is a view, with its time":
    # Grafana may read only the views and the rollups, so the store's
    # health is read through v_ingest_batches, never the table.
    check q("SELECT count() FROM v_ingest_batches WHERE outcome = " &
      "'accepted'") == "2"
    check q("SELECT count() FROM v_ingest_batches") ==
      q("SELECT count() FROM ingest_batches")
    check q("SELECT countIf(received_at != fromUnixTimestamp64Milli(" &
      "received_at_unix_millis)) FROM v_ingest_batches") == "0"
    check q("SELECT arraySort(groupUniqArray(fleet_name)) FROM " &
      "v_ingest_batches") == "['one','two']"

  test "a reader granted only the views and the rollups reads them and nothing else":
    # The store's tables, read as the hub; each is then read as the reader.
    let names = db.execute("SELECT name FROM system.tables " &
      "WHERE database = 'fleet' AND engine != 'MaterializedView' " &
      "ORDER BY name FORMAT TSV").strip().splitLines()
    var views, rollups, refused: seq[string]
    for name in names:
      let granted = name.startsWith("v_") or
        name in ["key_daily", "ambient_hourly"]
      var denied = ""
      try:
        discard ch.reader.execute("SELECT count() FROM fleet." & name)
      except ClickHouseError as e:
        denied = e.msg
      if granted:
        check denied == ""
        if denied != "": echo "  ", name, ": ", denied
        if name.startsWith("v_"): views.add name else: rollups.add name
      else:
        check "ACCESS_DENIED" in denied
        refused.add name
    # Not vacuous: the store has its views, both rollups and raw tables.
    check views.len >= 10
    check rollups.len == 2
    check "executions" in refused and "hosts" in refused
    # A view read as the reader shows the hosts, not an empty result.
    check ch.reader.execute("SELECT count() FROM fleet.v_hosts").strip() == "2"
