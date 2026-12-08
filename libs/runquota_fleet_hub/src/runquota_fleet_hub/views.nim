## The fleet store's views: the only thing Grafana and the read API query
## (Fleet-Store § Schema, `v_*`; § Grafana dashboards).
##
## Every base table is a `ReplacingMergeTree`, whose duplicates collapse only
## when ClickHouse merges parts, so every view reads its tables `FINAL`: a
## row inserted again (a resend, a token row replaced by real content, an
## owner's newer name) is counted once, as its last version.
##
## * `v_fleet_names`: every host id the registry binds or bound, with its
##   fleet name and role; `current` is 0 for an id a rebind retired, whose
##   rows keep their fleet name (FS-9).
## * `v_hosts`: each host with its fleet name, role, and the hardware it was
##   last seen on, with that hardware's operating system.
## * `v_users`: each host's owners, with their latest names.
## * `v_owners`: owners collapsed across hosts, by a view and never by a
##   write (§ The hub's ingest, "Owners are per host on the hub"). A Windows
##   owner (`principal_kind = 'sid'`) is one person on every host, grouped
##   by `owner_uid`, which is derived from the SID and so equal everywhere;
##   the shipped principal is a redaction token and is not compared. Every
##   other owner is a person of its own host, keyed (`host_id`,
##   `owner_uid`). `owner_key` names the owner either way. NO HOST NAMES
##   ANOTHER'S OWNER: `name` is the owner's name only when every host that
##   describes it agrees, NULL otherwise, and `names` lists each host's own
##   name for it beside that host's fleet name. Taking the newest name across
##   hosts would let any host rename another's owner by shipping a later
##   `name_updated_at` (§ The hub's ingest, "Owners are per host").
## * `v_runs` and `v_executions`: the events joined to their identities:
##   fleet name, project or task and repository, hardware, owner's latest
##   name, and `DateTime64(3)` start times for Grafana's time macros.
##
## A view holds no data, so each is created with `CREATE OR REPLACE VIEW`
## at every start (`ddl.createFleetSchema`): its definition is always this
## hub's.

import std/strutils

proc viewStatements*(database: string): seq[string] =
  ## The views' DDL for `database`, a plain identifier the caller checked.
  let d = database & "."
  proc final(table: string): string =
    "(SELECT * FROM " & d & table & " FINAL)"
  @[
    "CREATE OR REPLACE VIEW " & d & "v_fleet_names AS " &
      "SELECT fleet_name, host_id, role, toUInt8(1) AS current " &
      "FROM " & final("host_registry") & " " &
      "UNION ALL " &
      "SELECT fleet_name, arrayJoin(former_host_ids) AS host_id, role, " &
      "toUInt8(0) AS current FROM " & final("host_registry"),

    "CREATE OR REPLACE VIEW " & d & "v_hosts AS " &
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
      "ON hw.hardware_id = latest.hardware_id",

    "CREATE OR REPLACE VIEW " & d & "v_users AS " &
      "SELECT u.host_id AS host_id, u.owner_uid AS owner_uid, " &
      "u.principal_kind AS principal_kind, u.principal AS principal, " &
      "u.name AS name, u.first_seen_at_unix_millis AS " &
      "first_seen_at_unix_millis, u.name_updated_at_unix_millis AS " &
      "name_updated_at_unix_millis, f.fleet_name AS fleet_name " &
      "FROM " & final("users") & " AS u " &
      "LEFT JOIN " & d & "v_fleet_names AS f ON f.host_id = u.host_id",

    # The key is computed in a subquery under other names: ClickHouse
    # resolves an alias before a column, so an aggregate aliased like the
    # column the key reads would be read inside the key.
    "CREATE OR REPLACE VIEW " & d & "v_owners AS " &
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

    "CREATE OR REPLACE VIEW " & d & "v_runs AS " &
      "SELECT r.*, fromUnixTimestamp64Milli(r.started_at_unix_millis) AS " &
      "started_at, f.fleet_name AS fleet_name, p.name AS project, " &
      "u.name AS owner_name, if(u.principal_kind = 'sid', 'sid:' || " &
      "toString(r.owner_uid), r.host_id || ':' || toString(r.owner_uid)) " &
      "AS owner_key " &
      "FROM " & final("runs") & " AS r " &
      "LEFT JOIN " & d & "v_fleet_names AS f ON f.host_id = r.host_id " &
      "LEFT JOIN " & final("projects") & " AS p " &
      "ON p.project_id = r.project_id " &
      "LEFT JOIN " & d & "v_users AS u ON u.host_id = r.host_id " &
      "AND u.owner_uid = r.owner_uid",

    "CREATE OR REPLACE VIEW " & d & "v_executions AS " &
      "SELECT e.*, fromUnixTimestamp64Milli(e.started_at_unix_millis) AS " &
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
      "AND u.owner_uid = e.owner_uid"]

proc viewNames*(): seq[string] =
  ## The views `viewStatements` creates, in creation order.
  for statement in viewStatements("d"):
    result.add(statement.split(" AS ")[0].split(".")[^1])
