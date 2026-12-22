## The fleet store's views: the only thing Grafana and the read API query.
##
## Every base table is a `ReplacingMergeTree`, whose duplicates collapse only
## when ClickHouse merges parts, so every view reads its tables `FINAL`: a
## row inserted again (a resend, a token row replaced by real content, an
## owner's newer name) is counted once, as its last version.
##
## * `v_fleet_names`: every host id the registry binds or bound, with its
##   fleet name and role; `current` is 0 for an id a rebind retired, whose
##   rows keep their fleet name.
## * `v_hosts`: each host with its fleet name, role, and the hardware it was
##   last seen on, with that hardware's operating system.
## * `v_users`: each host's owners, with their latest names.
## * `v_owners`: owners collapsed across hosts, by a view and never by a
##   write: the hub stores each owner per host, as that host described it,
##   so no host can write another's. A Windows owner (`principal_kind =
##   'sid'`) is one person on every host, grouped by `owner_uid`, which is
##   derived from the SID and so equal everywhere; the shipped principal is
##   a redaction token and is not compared. Every other owner is a person of
##   its own host, keyed (`host_id`, `owner_uid`). `owner_key` names the
##   owner either way. NO HOST NAMES ANOTHER'S OWNER: `name` is the owner's
##   name only when every host that describes it agrees, NULL otherwise, and
##   `names` lists each host's own name for it beside that host's fleet
##   name. Taking the newest name across hosts would let any host rename
##   another's owner by shipping a later `name_updated_at`.
## * `v_runs` and `v_executions`: the events joined to their identities:
##   fleet name, project or task and repository, hardware, owner's latest
##   name, and `DateTime64(3)` start times for Grafana's time macros.
##
## * `v_hardware`: each hardware identity, as the store describes it.
## * `v_tasks`: each task with its kind, name and repository's canonical
##   remote, which a read API filter by repository resolves through.
## * `v_execution_export`: one row per execution under exactly the columns
##   `runquota stats export` prints, built from the store's own column list
##   (`exportColumns`) and its run-verdict expressions, so a fleet export row
##   has the local row's names, order and meaning; plus `fleet_name`
##   and `repository`, which the read API filters on and does not print. It
##   reads with `join_use_nulls = 1`, the local export's LEFT JOIN meaning:
##   ClickHouse otherwise fills an unmatched column with its type's default,
##   `''` or `0`, where SQLite says `null`. With the rows ingest accepts
##   every printed column's join matches (an execution names its run, its
##   hardware and its owner), and the run's end record, which may be
##   missing, is read through `coalesce` and `case`; so the setting changes
##   no answer today and keeps the meaning if that ever stops holding.
##
## A JOIN THAT MATCHES NOTHING READS NULL. Every view that joins is made
## with `join_use_nulls = 1`: a host no registry entry names reads a NULL
## fleet name, an owner no host described a NULL name, as SQLite's LEFT
## JOIN gives. Without it ClickHouse fills the column with its type's
## default, and Grafana would show and group `''` as a fleet name of its
## own. The setting is part of each such view, so it holds however the view
## is read: a view with a join and no setting of its own fails when read
## under another `join_use_nulls` than the reader's (ClickHouse error 80,
## a Nullable column where the view promised none). A view without a join
## (`v_fleet_names`, `v_owners`, `v_hardware`) needs none.
##
## COLUMNS BY NAME. No `v_*` view names a column by a qualified name
## (`t_hub_views` reads every view's columns and refuses one). Over a join
## ClickHouse names a column the joined side also has by its qualified
## name, `r.host_id`, which a dashboard could only quote; so `v_runs` and
## `v_executions` list their event's columns one by one
## (`r.host_id AS host_id`), never `r.*`. They are listed in the
## order the hub declares the table (`ddl.fleetTables`), which is the
## table's own order on a store created at this revision; a column added to
## an older store by `ALTER TABLE` sits last in the table and in its
## declared place in the view. A column the store gains appears in them by
## its own name, at the next start.
##
## A view holds no data, so each is created with `CREATE OR REPLACE VIEW`
## at every start (`ddl.createFleetSchema`): its definition is always this
## hub's.
##
## A VIEW RUNS AS THE HUB, NOT AS ITS READER. Each is created `DEFINER =
## CURRENT_USER SQL SECURITY DEFINER` (`viewHeader`), so its query runs with
## the privileges of the user that ran the schema step, and a reader needs
## the grant on the view alone: the account Grafana reads with holds
## `SELECT` on the views and the rollups and on nothing else. ClickHouse's
## default is `SQL SECURITY INVOKER`
## (`default_normal_view_sql_security`), under which such a reader is refused
## every view for want of the tables under it.
## https://clickhouse.com/docs/sql-reference/statements/create/view#sql_security

import std/strutils

import runquota_observation_store
import ./hub_table

const nulls = "SETTINGS join_use_nulls = 1"
  ## Every view that joins is made under this (module header, "A join that
  ## matches nothing").

proc viewHeader(d, name: string): string =
  ## `CREATE OR REPLACE VIEW <d><name> … AS `, run as its definer (module
  ## header, "A view runs as the hub"). `d` is the database followed by `.`.
  "CREATE OR REPLACE VIEW " & d & name &
    " DEFINER = CURRENT_USER SQL SECURITY DEFINER AS "

proc exportViewStatement(database: string): string =
  ## `v_execution_export` (module header). The aliases are the local
  ## export's: `e` the execution, `r` its run, `x` the run's end record, `p`
  ## the hardware, `u` the owner. Each table is read `FINAL`, and an owner is
  ## the one of the execution's own host (`users` is keyed per host here).
  let d = database & "."
  proc final(table: string): string =
    "(SELECT * FROM " & d & table & " FINAL)"
  var selected: seq[string] = @[]
  for column in exportColumns():
    selected.add(column.expression & " AS " & column.name)
  viewHeader(d, "v_execution_export") & "SELECT " &
    selected.join(", ") & ", f.fleet_name AS fleet_name, " &
    "t.repository AS repository " &
    "FROM " & final("executions") & " AS e " &
    "LEFT JOIN " & final("runs") & " AS r ON r.host_id = e.host_id " &
    "AND r.run_id = e.run_id " &
    "LEFT JOIN " & final("run_ends") & " AS x ON x.host_id = r.host_id " &
    "AND x.run_id = r.run_id " &
    "LEFT JOIN " & final("hardware_identities") & " AS p " &
    "ON p.hardware_id = e.hardware_id " &
    "LEFT JOIN " & final("users") & " AS u ON u.host_id = e.host_id " &
    "AND u.owner_uid = e.owner_uid " &
    "LEFT JOIN " & d & "v_fleet_names AS f ON f.host_id = e.host_id " &
    "LEFT JOIN " & d & "v_tasks AS t ON t.task_id = e.task_id " &
    nulls

proc columnsAs(tables: openArray[HubTable]; name, alias: string): string =
  ## Every column of table `name`, each read through `alias` and named
  ## as itself: `r.host_id AS host_id, ...`. Written out because `r.*`
  ## over a join names a column the joined side also has `r.host_id`, which
  ## a reader cannot write unquoted (module header, "Columns by name").
  var columns: seq[string] = @[]
  for table in tables:
    if table.name == name:
      for column in table.columns:
        # An ALIAS column (the time aliases) is not in `SELECT *`, so it
        # cannot be read through the subquery; the view states its own.
        if column.isStored:
          columns.add(alias & "." & column.name & " AS " & column.name)
  columns.join(", ")

proc viewStatements*(database: string;
                     tables: openArray[HubTable]): seq[string] =
  ## The views' DDL for `database`, a plain identifier the caller checked,
  ## over the fleet store's `tables` (`ddl.fleetTables`), whose `runs` and
  ## `executions` columns `v_runs` and `v_executions` list.
  let d = database & "."
  proc final(table: string): string =
    "(SELECT * FROM " & d & table & " FINAL)"
  @[
    viewHeader(d, "v_fleet_names") & "" &
      "SELECT fleet_name, host_id, role, toUInt8(1) AS current " &
      "FROM " & final("host_registry") & " " &
      "UNION ALL " &
      "SELECT fleet_name, arrayJoin(former_host_ids) AS host_id, role, " &
      "toUInt8(0) AS current FROM " & final("host_registry"),

    viewHeader(d, "v_hosts") & "" &
      "SELECT h.host_id AS host_id, h.created_at_unix_millis AS " &
      "created_at_unix_millis, fromUnixTimestamp64Milli(" &
      "h.created_at_unix_millis) AS created_at, h.last_boot_id AS " &
      "last_boot_id, f.fleet_name AS fleet_name, f.role AS role, " &
      "f.current AS current, latest.hardware_id AS hardware_id, " &
      "hw.os AS os, hw.os_version AS os_version, hw.arch AS arch " &
      "FROM " & final("hosts") & " AS h " &
      "LEFT JOIN " & d & "v_fleet_names AS f ON f.host_id = h.host_id " &
      "LEFT JOIN (SELECT host_id, argMax(hardware_id, " &
      "first_seen_at_unix_millis) AS hardware_id FROM " &
      final("host_hardware") & " GROUP BY host_id) AS latest " &
      "ON latest.host_id = h.host_id " &
      "LEFT JOIN " & final("hardware_identities") & " AS hw " &
      "ON hw.hardware_id = latest.hardware_id " & nulls,

    viewHeader(d, "v_users") & "" &
      "SELECT u.host_id AS host_id, u.owner_uid AS owner_uid, " &
      "u.principal_kind AS principal_kind, u.principal AS principal, " &
      "u.name AS name, u.first_seen_at_unix_millis AS " &
      "first_seen_at_unix_millis, u.name_updated_at_unix_millis AS " &
      "name_updated_at_unix_millis, f.fleet_name AS fleet_name " &
      "FROM " & final("users") & " AS u " &
      "LEFT JOIN " & d & "v_fleet_names AS f ON f.host_id = u.host_id " &
      nulls,

    # The key is computed in a subquery under other names: ClickHouse
      # resolves an alias before a column, so an aggregate aliased like the
      # column the key reads would be read inside the key.
    viewHeader(d, "v_owners") & "" &
      "SELECT owner_key, any(kind) AS principal_kind, " &
      "if(uniqExact(owner_name) = 1, any(owner_name), NULL) AS name, " &
      "arraySort(groupUniqArray((fleet, owner_name))) AS names, " &
      "min(first_seen) AS first_seen_at_unix_millis, " &
      "groupUniqArray(host) AS host_ids, " &
      "groupUniqArray(fleet) AS fleet_names " &
      "FROM (SELECT if(principal_kind = 'sid', 'sid:' || " &
      "toString(owner_uid), host_id || ':' || toString(owner_uid)) AS " &
      "owner_key, principal_kind AS kind, name AS owner_name, " &
      "first_seen_at_unix_millis " &
      "AS first_seen, host_id AS host, fleet_name AS fleet FROM " & d &
      "v_users) GROUP BY owner_key",

    viewHeader(d, "v_runs") & "" &
      "SELECT " & columnsAs(tables, "runs", "r") & ", " &
      "fromUnixTimestamp64Milli(r.started_at_unix_millis) AS " &
      "started_at, f.fleet_name AS fleet_name, p.name AS project, " &
      "u.name AS owner_name, if(u.principal_kind = 'sid', 'sid:' || " &
      "toString(r.owner_uid), r.host_id || ':' || toString(r.owner_uid)) " &
      "AS owner_key " &
      "FROM " & final("runs") & " AS r " &
      "LEFT JOIN " & d & "v_fleet_names AS f ON f.host_id = r.host_id " &
      "LEFT JOIN " & final("projects") & " AS p " &
      "ON p.project_id = r.project_id " &
      "LEFT JOIN " & d & "v_users AS u ON u.host_id = r.host_id " &
      "AND u.owner_uid = r.owner_uid " & nulls,

    viewHeader(d, "v_executions") & "" &
      "SELECT " & columnsAs(tables, "executions", "e") & ", " &
      "fromUnixTimestamp64Milli(e.started_at_unix_millis) AS " &
      "started_at, f.fleet_name AS fleet_name, t.kind AS task_kind, " &
      "t.name AS task_name, t.repository_id AS repository_id, " &
      "repo.canonical_remote AS repository, hw.cpu_model AS cpu_model, " &
      "hw.os AS os, u.name AS owner_name, if(u.principal_kind = 'sid', " &
      "'sid:' || toString(e.owner_uid), e.host_id || ':' || " &
      "toString(e.owner_uid)) AS owner_key " &
      "FROM " & final("executions") & " AS e " &
      "LEFT JOIN " & d & "v_fleet_names AS f ON f.host_id = e.host_id " &
      "LEFT JOIN " & final("tasks") & " AS t ON t.task_id = e.task_id " &
      "LEFT JOIN " & final("repositories") & " AS repo " &
      "ON repo.repository_id = t.repository_id " &
      "LEFT JOIN " & final("hardware_identities") & " AS hw " &
      "ON hw.hardware_id = e.hardware_id " &
      "LEFT JOIN " & d & "v_users AS u ON u.host_id = e.host_id " &
      "AND u.owner_uid = e.owner_uid " & nulls,

    viewHeader(d, "v_hardware") & "" &
      "SELECT * FROM " & final("hardware_identities"),

    viewHeader(d, "v_tasks") & "" &
      "SELECT t.task_id AS task_id, t.kind AS kind, t.name AS name, " &
      "t.repository_id AS repository_id, repo.canonical_remote AS " &
      "repository FROM " & final("tasks") & " AS t " &
      "LEFT JOIN " & final("repositories") & " AS repo " &
      "ON repo.repository_id = t.repository_id " & nulls,

    # The record of received batches: the store's health, which Grafana
    # reads through a view like everything else (its read-only user may read
    # only the views and the rollups), with its time as a `DateTime64(3)`
    # for Grafana's macros.
    viewHeader(d, "v_ingest_batches") & "" &
      "SELECT fleet_name, host_id, received_at_unix_millis, " &
      "fromUnixTimestamp64Milli(received_at_unix_millis) AS received_at, " &
      "digest, artifact_bytes, format_version, outcome, detail, " &
      "rows_inserted, rows_skipped, unshipped_pruned, " &
      "lost_until_unix_millis FROM " & d & "ingest_batches",

    exportViewStatement(database)]

proc viewNames*(): seq[string] =
  ## The views `viewStatements` creates, in creation order: the bare names
  ## (`v_hosts`), as `system.tables` lists them.
  # The names do not depend on the tables' columns. Each statement starts
  # with `viewHeader`'s `CREATE OR REPLACE VIEW <d><name> `, so the name is
  # the identifier that follows it, up to the first space: the clauses after
  # it (`DEFINER = ...`) are not part of the name.
  const prefix = "CREATE OR REPLACE VIEW "
  for statement in viewStatements("d", []):
    doAssert statement.startsWith(prefix)
    let qualified = statement[prefix.len .. ^1].split(' ', 1)[0]
    result.add(qualified.split('.')[^1])
