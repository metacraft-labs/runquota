## After `checkArtifact` accepts a file, the hub copies its rows into a file
## of its own, at the hub's schema version, with code of its own: no
## migration ever runs on what a host shipped. Every `host_id` in every table
## of that copy must be the one the host's token is bound to, so a host can
## write rows only as itself.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A genuine artifact's every table is copied row for row, and the copy
##   is at the hub's version with the artifact's manifest. THE POSITIVE
##   CONTROL for the refusals. Mutation: a table left out of the copy.
## * An artifact at an older format version the hub reads is copied into
##   the hub's version. Mutation: the copy taken at the artifact's version.
## * A row under another host's id, in `hosts`, `host_hardware`,
##   `executions`, an extension table or anywhere else, is refused
##   `refused-foreign-host`, naming the table. Mutation: the binding check
##   dropped, or limited to `hosts`.
## * An extension table's rows become carried rows exactly as the
##   observation-store library's merge carries them (the same payload, the
##   version the host's registry claims). Mutation: another rendering.
##
## NO MOCKS: the host library writes the artifacts; real SQLite files.

import std/[options, os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_observation_store
import runquota_fleet_hub/[artifact, normalize]

const Host = "host-normal"

proc sqlite(path, sql: string): string =
  let r = runSqlite(path, sql)
  doAssert r.ok, sql & ": " & r.error
  r.output.strip()

proc genuineArtifact(dir: string): string =
  let store = openObservationStore(dir / "store.sqlite")
  doAssert store.captureEnabled, store.report
  doAssert store.ensureHostRow(Host, "boot")
  let hw = store.ensureHostHardware(Host, HardwareProfile(cpuModel: "cpu",
    physicalCores: 2, logicalCores: 4, ramBytes: 8'i64 shl 30, swapBytes: 0,
    diskClass: dcNvme, fsType: "ext4", arch: "x86_64", os: "linux",
    osVersion: "6", kernelVersion: "6.1", virtualization: "bare-metal",
    cpuShareGroup: "local"))
  doAssert store.recordUser(2001, pkUid, "2001", some("ci-runner"), 1)
  doAssert store.setJournalHost(Host)
  doAssert appendStatementsAt(store.path, [
    runInsertStatement(RunRow(runId: "r", hostId: Host, tool: "t",
      toolVersion: "1", invocationKind: "test", startedAtUnixMillis: 10,
      captureCompleteness: ccComplete, project: some("p"),
      ownerUid: some(2001'i64))),
    executionInsertStatement(ExecutionRow(executionId: "e", hostId: Host,
      hardwareId: some(hw), runId: "r", commandStatsId: "k",
      startedAtUnixMillis: 10, finishedAtUnixMillis: 20, durationMillis: 10,
      termination: tExited, attempt: 1, peakRssBytes: 1, maxProcesses: 1,
      captureCompleteness: ccComplete, ownerUid: some(2001'i64),
      cpuProfileIntervalMillis: 1000, cpuProfileSamples: @[1'u16, 2'u16],
      task: some(TaskIdentity(canonicalRemote: "github.com/o/r",
        kind: "test", name: "n"))))]).ok
  let exported = store.exportSince(FleetOwners(shareOwners: @["2001"]), 0,
    dir / "spool", 100)
  doAssert exported.ok, exported.detail
  doAssert exported.artifacts.len == 1
  closePooledConnections()
  exported.artifacts[0].path

proc spineTables(path: string): seq[string] =
  for name in sqlite(path, "select name from sqlite_master where type = " &
      "'table' and name not like 'sqlite_%' and name not like 'ext_%' " &
      "order by name;").splitLines():
    result.add(name)

proc canonicalRows(path, table: string): string =
  var columns: seq[string] = @[]
  for name in sqlite(path, "select name from pragma_table_info('" & table &
      "') order by cid;").splitLines():
    columns.add(name)
  sqlite(path, "select " & canonicalRowExpression(columns) & " from " &
    table & " order by 1;")

suite "the hub's own copy of an artifact":
  var dir = ""
  var genuine = ""
  setup:
    dir = createTempDir("rq_hub_normal_", "")
    genuine = genuineArtifact(dir)
  teardown:
    closePooledConnections()
    removeDir(dir)

  proc variant(name, sql: string): string =
    result = dir / (name & ".sqlite")
    copyFile(genuine, result)
    discard sqlite(result, sql)
    closePooledConnections()

  proc normalized(path: string; host = Host): Normalized =
    let check = checkArtifact(path)
    doAssert check.refusal == arAccepted, check.detail
    let scratch = createTempDir("rq_hub_scratch_", "", dir)
    normalizeArtifact(path, check, host, scratch)

  test "every table is copied row for row (the positive control)":
    let n = normalized(genuine)
    checkpoint n.detail
    check n.refusal == ""
    check sqlite(n.path, "pragma user_version;") == $spineSchemaVersion
    check readExportManifest(n.path).ok
    check readExportManifest(n.path).policy == readExportManifest(genuine).policy
    for table in spineTables(genuine):
      checkpoint table
      check canonicalRows(n.path, table) == canonicalRows(genuine, table)
    check sqlite(n.path, "select count(*) from executions;") == "1"
    check sqlite(n.path, "select count(*) from execution_cpu_profiles;") == "1"

  test "an older format the hub reads is copied into the hub's version":
    # VACUITY GUARD: with one format only, "older" is the current one and
    # this case proves nothing.
    check minimumArtifactVersion < spineSchemaVersion
    # An older artifact as a host before schema 17 writes it: without the
    # consent tables a version-17 artifact carries, the benchmark tables of
    # version 18 and the six columns of version 19, and under `default`,
    # the only policy before `ci` (the hub's floors hold it to that).
    # `need_covers_run` goes before the column its check names.
    let old = variant("old", "drop table benchmark_results; drop table " &
      "benchmark_records; drop table fleet_consent; drop table " &
      "fleet_erasure; alter table executions drop column capture_reason; " &
      "alter table executions drop column stated_memory_bytes; " &
      "alter table executions drop column leaf_swap_peak_bytes; " &
      "alter table executions drop column leaf_peak_bytes; " &
      "alter table executions drop column need_covers_run; " &
      "alter table executions drop column need_bytes; " &
      "update export_manifest set value = 'default' where " &
      "key = 'policy'; pragma user_version = " & $minimumArtifactVersion &
      ";")
    let n = normalized(old)
    check n.refusal == ""
    check sqlite(n.path, "pragma user_version;") == $spineSchemaVersion
    check canonicalRows(n.path, "executions") ==
      canonicalRows(genuine, "executions")

  test "a row under another host's id is refused, in any table":
    check normalized(genuine, "host-other").refusal == "refused-foreign-host"
    for (table, sql) in [
        ("hosts", "insert into hosts (host_id, created_at_unix_millis, " &
          "last_boot_id) values ('host-other', 1, '');"),
        ("host_hardware", "pragma foreign_keys = off; insert into " &
          "host_hardware select 'host-other', " &
          "hardware_id, first_seen_at_unix_millis from host_hardware;"),
        ("executions", "pragma foreign_keys = off; update executions set " &
          "host_id = 'host-other';"),
        ("ext_probe", "create table ext_probe (host_id text, execution_id " &
          "text, note text); insert into ext_probe values ('host-other', " &
          "'e', 'x');")]:
      let n = normalized(variant(table, sql))
      checkpoint table & ": " & n.detail
      check n.refusal == "refused-foreign-host"
      # An extension table's rows are carried rows in the hub's copy.
      check (if table == "ext_probe": carriedExtensionTable else: table) in
        n.detail

  test "extension rows are carried exactly as the merge carries them":
    let withExt = variant("ext", "create table ext_probe (host_id text, " &
      "execution_id text, note text, n integer); insert into ext_probe " &
      "values ('" & Host & "', 'e', 'a|b''c', 7); insert into " &
      "extension_registry (extension_id, schema_version, owner, table_name, " &
      "registered_at_unix_millis, ladder, ladder_digest) values ('probe', " &
      "3, 'o', 'ext_probe', 1, null, null);")
    let n = normalized(withExt)
    checkpoint n.detail
    check n.refusal == ""
    check n.carriedExtensions == @["probe"]
    let merged = openObservationStore(dir / "merged.sqlite")
    check merged.captureEnabled
    let report = mergeObservationStore(merged, withExt)
    checkpoint report.detail
    check report.carriedExtensions == @["probe"]
    check canonicalRows(n.path, "carried_extension_rows") ==
      canonicalRows(merged.path, "carried_extension_rows")
    check sqlite(n.path, "select schema_version from " &
      "carried_extension_rows;") == "3"
