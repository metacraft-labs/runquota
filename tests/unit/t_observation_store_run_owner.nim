## Schema version 11: a run has an owner (`runs.owner_uid`).
##
## The owner of the session that registered a run, recorded by the daemon
## from peer credentials like `executions.owner_uid`. Before this version a
## run's owner could only be inferred from its executions, so a run with
## none belonged to nobody and sizing could count it only for every user.
## The daemon's side (it writes the owner at `RegisterSession`, and sizing
## scopes candidate runs by it) is covered against a real `runquotad` by
## `tests/integration/t_sizing_end_to_end.nim`, case "a run without
## executions is its owner's". This file covers the store's side:
##
## * the MIGRATION gives an existing run the owner its executions agree on,
##   and leaves NULL wherever they do not settle it: no executions, an
##   execution with no owner, or two owners. Falsifying mutations: dropping
##   the `count(distinct ...) = 1` term gives the two-owner run an owner;
##   dropping the `is null` term gives the half-unknown run one;
## * the SCHEMA refuses a run naming an owner with no `users` row, a change
##   of a run's owner, and deleting a `users` row a run still names, each
##   with a control that the same write succeeds when it is legitimate;
## * a run written through the store library keeps its owner, and NULL
##   stays NULL (never 0).
##
## No mocks: a real SQLite store built by the shipped migration ladder.

import std/[options, os, strutils, times, unittest]

import runquota_observation_store

proc scratchDir(name: string): string =
  result = getTempDir() / ("rq-runowner-" & name & "-" &
    $getCurrentProcessId() & "-" & $int64(epochTime() * 1000.0))
  removeDir(result)
  createDir(result)

suite "runs.owner_uid (schema 11)":
  test "version 11 gives a run the owner its executions agree on, and NULL otherwise":
    let dir = scratchDir("migrate")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "observations.sqlite3"
    # A VERSION-10 STORE, built by the shipped ladder's first ten steps,
    # every one of them frozen once shipped.
    var ddl = ""
    for step in 0 ..< 10:
      ddl.add(migrations[step] & "\n")
    check runSqlite(path, ddl & "pragma user_version = 10;").ok
    var rows = "insert into hosts values ('h', 1, 'b');\n" &
      "insert into host_profiles (host_id, profile_id, profile_hash, " &
      "valid_from_unix_millis, cpu_model, physical_cores, logical_cores, " &
      "ram_bytes, swap_bytes, disk_class, fs_type, arch, os, os_version, " &
      "kernel_version, virtualization, cpu_share_group) values ('h', 'p', " &
      "'x', 1, 'c', 1, 1, 1, 0, 'ssd', 'fs', 'amd64', 'linux', '1', '1', " &
      "'none', '');\n" &
      "insert into users (owner_uid, principal_kind, principal, " &
      "first_seen_at_unix_millis) values (1000, 'uid', '1000', 1), " &
      "(1001, 'uid', '1001', 1);\n"
    for run in ["one-owner", "two-owners", "half-unknown", "no-executions",
                "all-unknown"]:
      rows.add("insert into runs (run_id, host_id, tool, tool_version, " &
        "invocation_kind, started_at_unix_millis, capture_completeness) " &
        "values ('" & run & "', 'h', 't', '1', 'k', 1, 'complete');\n")
    proc exec(run, id, owner: string): string =
      "insert into executions (execution_id, host_id, host_profile_id, " &
        "run_id, command_stats_id, started_at_unix_millis, " &
        "finished_at_unix_millis, duration_millis, exit_status, " &
        "termination, attempt, peak_rss_bytes, max_processes, " &
        "major_page_faults, capture_completeness, owner_uid) values ('" &
        id & "', 'h', 'p', '" & run & "', 'k', 1, 2, 1, 0, 'exited', 1, " &
        "1, 1, 0, 'complete', " & owner & ");\n"
    rows.add(exec("one-owner", "a1", "1000"))
    rows.add(exec("one-owner", "a2", "1000"))
    rows.add(exec("two-owners", "b1", "1000"))
    rows.add(exec("two-owners", "b2", "1001"))
    rows.add(exec("half-unknown", "c1", "1000"))
    rows.add(exec("half-unknown", "c2", "null"))
    rows.add(exec("all-unknown", "d1", "null"))
    check runSqlite(path, rows).ok

    let store = openObservationStore(path)
    check store.captureEnabled
    check store.schemaVersion == spineSchemaVersion
    var owners: seq[(string, Option[int64])] = @[]
    for run in store.readRuns():
      owners.add((run.runId, run.ownerUid))
    check ("one-owner", some(1000'i64)) in owners
    # A WRONG OWNER IS WORSE THAN AN ABSENT ONE: whatever the executions do
    # not settle stays unknown.
    check ("two-owners", none(int64)) in owners
    check ("half-unknown", none(int64)) in owners
    check ("no-executions", none(int64)) in owners
    check ("all-unknown", none(int64)) in owners

  test "the schema refuses an unknown owner, a changed owner, and deleting a named owner":
    let dir = scratchDir("rules")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "observations.sqlite3")
    check store.captureEnabled
    check store.insertHost(HostRow(hostId: "h", createdAtUnixMillis: 1,
      lastBootId: "b"))
    proc run(id: string; owner: Option[int64]): RunRow =
      RunRow(runId: id, hostId: "h", tool: "t", toolVersion: "1",
        invocationKind: "k", startedAtUnixMillis: 1,
        captureCompleteness: ccComplete, ownerUid: owner)
    # AN OWNER WITH NO `users` ROW is refused; the same run is accepted once
    # the owner is recorded (the control).
    check not store.insertRun(run("orphan", some(2000'i64)))
    check "runs.owner_uid names no users row" in store.lastError
    check store.recordUser(2000, pkUid, "2000", none(string))
    check store.insertRun(run("owned", some(2000'i64)))
    check store.insertRun(run("unknown", none(int64)))
    var got: seq[(string, Option[int64])] = @[]
    for row in store.readRuns():
      got.add((row.runId, row.ownerUid))
    check got == @[("owned", some(2000'i64)), ("unknown", none(int64))]
    # THE OWNER NEVER CHANGES, not even from unknown to known; another column
    # of the same row may still be written (the control: retention marks a
    # run degraded this way).
    check not store.runStatement(
      "update runs set owner_uid = 0 where run_id = 'owned';")
    check "never changes" in store.lastError
    check not store.runStatement(
      "update runs set owner_uid = 2000 where run_id = 'unknown';")
    check "never changes" in store.lastError
    check store.runStatement(
      "update runs set capture_completeness = 'degraded' where run_id = 'owned';")
    # A `users` ROW A RUN NAMES IS KEPT; one nobody names may go (control).
    check not store.runStatement("delete from users where owner_uid = 2000;")
    check "never deleted" in store.lastError
    check store.recordUser(2001, pkUid, "2001", none(string))
    check store.runStatement("delete from users where owner_uid = 2001;")
