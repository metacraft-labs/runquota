## The identity chain in the observation store (schema 12).
##
## Hardware, repositories, tasks and projects are rows of their own, under
## content-address ids (``runquota_core/identity_ids``), and every event
## references them by id. This file proves the store's half of that:
##
##   * the migration from version 11 carries every fact over -- hardware
##     from the profiles, each execution's hardware id, each run's project --
##     counts what it could not resolve, and lands on the fresh schema;
##   * a run's project and an execution's task are written with their
##     identity rows, and a hardware identity is never closed in place;
##   * reads stay qualified by host AND hardware when two hosts share one;
##   * retention prunes tasks and repositories nothing references, and
##     never a project or a hardware row;
##   * merge recomputes every identity id, refuses a tampered row and a
##     collision, treats a redacted row as weaker in either order, combines
##     first-seen times by minimum, and refuses a strict export, whose ids
##     are rekeyed and still join inside it.
##
## NO MOCKS: real SQLite files, the real migration ladder, the real writer
## statements, retention, export and merge.

import std/[options, os, sets, strutils, tempfiles, unittest]

import runquota_core/identity_ids
import runquota_observation_store

proc hardware(cpuModel: string): HardwareProfile =
  HardwareProfile(cpuModel: cpuModel, physicalCores: 8, logicalCores: 16,
    ramBytes: 32'i64 shl 30, swapBytes: 0, diskClass: dcNvme, fsType: "ext4",
    arch: "x86_64", os: "linux", osVersion: "6", kernelVersion: "6.1",
    virtualization: "bare-metal", cpuShareGroup: "local")

proc scalar(path, sql: string): string =
  let outcome = runSqlite(path, sql)
  doAssert outcome.ok, sql & ": " & outcome.error
  outcome.output.strip()

proc userVersion(path: string): int64 =
  parseBiggestInt(scalar(path, "pragma user_version;"))

proc schemaFingerprint(path: string): string =
  scalar(path, "select type || '|' || name || '|' || coalesce(sql, '') " &
    "from sqlite_master where name not like 'sqlite_%' order by type, name;")

proc run(id, host: string; project = none(string)): RunRow =
  RunRow(runId: id, hostId: host, tool: "t", toolVersion: "1",
    invocationKind: "test", startedAtUnixMillis: 1_000,
    captureCompleteness: ccComplete, project: project)

var nextExecution = 0

proc execution(host, runId: string; hardwareId: Option[string];
               key = "key"; task = none(TaskIdentity);
               startedAt = 2_000'i64): ExecutionRow =
  inc nextExecution
  ExecutionRow(executionId: "exec-" & $nextExecution, hostId: host,
    hardwareId: hardwareId, runId: runId, commandStatsId: key,
    startedAtUnixMillis: startedAt, finishedAtUnixMillis: startedAt + 500,
    durationMillis: 500, termination: tExited, attempt: 1,
    peakRssBytes: 1_000, maxProcesses: 1, captureCompleteness: ccComplete,
    task: task)

proc task(remote, name: string): TaskIdentity =
  TaskIdentity(canonicalRemote: remote, kind: "test", name: name)

proc freshStore(dir, name: string): ObservationStore =
  result = openObservationStore(dir / name)
  doAssert result.captureEnabled, result.report

suite "migration to schema 12":
  test "a version-11 store with rows migrates and keeps every fact":
    let dir = createTempDir("runquota_identity_v11_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "observations.sqlite"
    var ladder = ""
    for i in 0 ..< 11:
      ladder.add(migrations[i] & "\n")
    # Two hosts with IDENTICAL hardware (one hash), and host-a with an
    # earlier, closed profile too. A run with a project whose name holds a
    # newline and a quote, one with none. Executions: resolved, NULL, and
    # one naming a profile row that is missing (a store that went through
    # the order-dependent merge can hold one; foreign keys are off for it,
    # as they were for whatever wrote it).
    let created = runSqlite(path, ladder & """
insert into hosts values ('host-a', 500, 'boot-a'), ('host-b', 600, 'boot-b');
insert into host_profiles values
  ('host-a', 'prof-a-old', 'sha256:old', 100, 900, 'old-cpu', 4, 8, 1, 0,
   'ssd', 'ext4', 'x86_64', 'linux', '5', '5.1', 'bare-metal', 'local'),
  ('host-a', 'prof-a', 'sha256:same', 900, null, 'cpu', 8, 16, 2, 0,
   'nvme', 'ext4', 'x86_64', 'linux', '6', '6.1', 'bare-metal', 'local'),
  ('host-b', 'prof-b', 'sha256:same', 700, null, 'cpu', 8, 16, 2, 0,
   'nvme', 'ext4', 'x86_64', 'linux', '6', '6.1', 'bare-metal', 'local');
insert into runs (run_id, host_id, tool, tool_version, invocation_kind,
  started_at_unix_millis, capture_completeness, project, entry_point)
  values ('run-1', 'host-a', 't', '1', 'build', 1000, 'complete',
          'proj ''x''' || char(10) || 'line', 'build'),
         ('run-2', 'host-b', 't', '1', 'build', 1000, 'complete', null, null);
insert into executions (execution_id, host_id, host_profile_id, run_id,
  command_stats_id, started_at_unix_millis, finished_at_unix_millis,
  duration_millis, exit_status, termination, attempt, peak_rss_bytes,
  max_processes, major_page_faults, capture_completeness)
  values ('e-old', 'host-a', 'prof-a-old', 'run-1', 'k', 1, 2, 1, 0,
          'exited', 1, 10, 1, 0, 'complete'),
         ('e-a', 'host-a', 'prof-a', 'run-1', 'k', 3, 4, 1, 0,
          'exited', 1, 20, 1, 0, 'complete'),
         ('e-b', 'host-b', 'prof-b', 'run-2', 'k', 5, 6, 1, 0,
          'exited', 1, 30, 1, 0, 'complete'),
         ('e-null', 'host-b', null, 'run-2', 'k', 7, 8, 1, 0,
          'exited', 1, 40, 1, 0, 'complete');
insert into execution_cpu_profiles values ('host-a', 'e-a', 1000,
  x'e803', 'client-tree');
insert into ambient_samples values ('host-a', 50, 1.0, 1, 0.0, 0.0, 0.0,
  0.0, 0, 1.0, 1);
create table ext_probe (host_id text not null, execution_id text not null,
  figure integer, primary key (host_id, execution_id),
  foreign key (host_id, execution_id)
    references executions(host_id, execution_id));
insert into ext_probe values ('host-b', 'e-b', 42);
pragma user_version = 11;
""")
    check created.ok
    check runSqlite(path, "pragma foreign_keys = off;\n" &
      "insert into executions (execution_id, host_id, host_profile_id, " &
      "run_id, command_stats_id, started_at_unix_millis, " &
      "finished_at_unix_millis, duration_millis, exit_status, termination, " &
      "attempt, peak_rss_bytes, max_processes, major_page_faults, " &
      "capture_completeness) values ('e-lost', 'host-b', 'prof-gone', " &
      "'run-2', 'k', 9, 10, 1, 0, 'exited', 1, 50, 1, 0, 'complete');").ok

    let store = openObservationStore(path)
    check store.status == ssOpen
    check userVersion(path) == spineSchemaVersion

    # Hardware: one row per distinct hash, one pair per (host, hash), the
    # pair's first_seen the earliest valid_from.
    let identities = store.readHardwareIdentities()
    check identities.len == 2
    var ids = initHashSet[string]()
    for row in identities:
      ids.incl(row.hardwareId)
    check ids == toHashSet(["sha256:old", "sha256:same"])
    let pairs = store.readHostHardware()
    check pairs.len == 3
    for pair in pairs:
      if pair.hostId == "host-b":
        check pair.hardwareId == "sha256:same"
        check pair.firstSeenAtUnixMillis == 700
      elif pair.hardwareId == "sha256:old":
        check pair.firstSeenAtUnixMillis == 100
      else:
        check pair.firstSeenAtUnixMillis == 900

    # Each execution names its profile's hash; NULL stays NULL; the one
    # whose profile row is missing is NULL and counted.
    for e in store.readExecutions():
      case e.executionId
      of "e-old": check e.hardwareId == some("sha256:old")
      of "e-a", "e-b": check e.hardwareId == some("sha256:same")
      of "e-null", "e-lost": check e.hardwareId.isNone
      else: check false
      check e.taskId.isNone
    check store.readStoreMetadata("v12_unresolved_hardware") == some(1'i64)

    # The run's project became a projects row under its content address,
    # and reads back by name, bytes intact.
    let name = "proj 'x'\nline"
    check store.readProjects() == @[ProjectRow(projectId: projectId(name),
      name: name)]
    for r in store.readRuns():
      if r.runId == "run-1":
        check r.project == some(name)
        check r.projectId == some(projectId(name))
        check r.entryPoint == some("build")
      else:
        check r.project.isNone
        check r.projectId.isNone

    # Old ambient samples keep a NULL hardware id; the rows that point at
    # executions survived the rebuild and still bind.
    let samples = store.readAmbientSamples()
    check samples.len == 1
    check samples[0].hardwareId.isNone
    check store.readCpuProfiles().len == 1
    check scalar(path, "select figure from ext_probe;") == "42"
    check scalar(path, "select count(*) from sqlite_master where " &
      "name = 'host_profiles';") == "0"
    # Every reference resolves except the one execution deliberately
    # inserted with foreign keys off -- and that one now names NO hardware,
    # so it is no longer a dangling reference either.
    check scalar(path, "pragma foreign_key_check;") == ""
    # Still immutable.
    check not runSqlite(path, "update executions set duration_millis = 9;").ok

  test "migrating lands on exactly the fresh schema":
    let dir = createTempDir("runquota_identity_converge_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    var ladder = ""
    for i in 0 ..< 11:
      ladder.add(migrations[i] & "\n")
    check runSqlite(dir / "migrated.sqlite",
      ladder & "pragma user_version = 11;").ok
    check openObservationStore(dir / "migrated.sqlite").status == ssOpen
    check openObservationStore(dir / "fresh.sqlite").status == ssOpen
    check schemaFingerprint(dir / "migrated.sqlite") ==
      schemaFingerprint(dir / "fresh.sqlite")

  test "a project with no id fails the step and leaves version 11":
    # The step runs with the project ids the store read beforehand. A run
    # whose project is missing from them (written after the read) must fail
    # the step's guard rather than lose its project. Falsifying mutation:
    # dropping the `v12_guard` insert lets the step commit with that run's
    # project_id NULL.
    let dir = createTempDir("runquota_identity_guard_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "observations.sqlite"
    var ladder = ""
    for i in 0 ..< 11:
      ladder.add(migrations[i] & "\n")
    check runSqlite(path, ladder & """
insert into hosts values ('h', 1, 'b');
insert into runs (run_id, host_id, tool, tool_version, invocation_kind,
  started_at_unix_millis, capture_completeness, project)
  values ('r1', 'h', 't', '1', 'build', 1, 'complete', 'known'),
         ('r2', 'h', 't', '1', 'build', 1, 'complete', 'late');
pragma user_version = 11;
""").ok
    let step = runSqlite(path, "begin immediate;\n" &
      "create temp table v12_project_ids (name text primary key, " &
      "project_id text not null);\n" &
      "insert into temp.v12_project_ids values ('known', " &
      "'" & projectId("known") & "');\n" & migrations[11] &
      "\npragma user_version = 12;\ncommit;")
    check not step.ok
    check "constraint" in step.error.toLowerAscii
    check userVersion(path) == 11
    check scalar(path, "select count(*) from pragma_table_info('runs') " &
      "where name = 'project';") == "1"
    check scalar(path, "select count(*) from sqlite_master where " &
      "name = 'host_profiles';") == "1"
    # With the store's own prelude the same store migrates.
    check openObservationStore(path).status == ssOpen
    check userVersion(path) == spineSchemaVersion

suite "identity rows are written with the events":
  test "a run writes its project, an execution its task and repository":
    let dir = createTempDir("runquota_identity_write_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = freshStore(dir, "s.sqlite")
    check store.ensureHostRow("host-a", "boot")
    let hw = store.ensureHostHardware("host-a", hardware("cpu"))
    check hw == profileHash(hardware("cpu"))
    check store.insertRun(run("run-1", "host-a", some("reprobuild")))
    # Through the WRITER'S statements, the path the daemon uses.
    let t = task("github.com/o/n", "suite/case")
    check appendStatementsAt(store.path,
      [executionInsertStatement(execution("host-a", "run-1", some(hw),
        task = some(t)))]).ok
    let repo = repositoryId("github.com/o/n")
    check store.readRepositories() == @[RepositoryRow(repositoryId: repo,
      canonicalRemote: "github.com/o/n")]
    check store.readTasks() == @[TaskRow(taskId: taskId(repo, "test",
      "suite/case"), repositoryId: repo, kind: "test", name: "suite/case")]
    check store.readExecutions()[0].taskId == some(taskId(repo, "test",
      "suite/case"))
    check store.readProjects()[0].projectId == projectId("reprobuild")
    # A second execution of the same task writes no second identity row.
    check appendStatementsAt(store.path,
      [executionInsertStatement(execution("host-a", "run-1", some(hw),
        task = some(t)))]).ok
    check store.readTasks().len == 1
    check store.readRepositories().len == 1

  test "hardware is never closed in place; returning hardware keeps its row":
    let dir = createTempDir("runquota_identity_hw_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = freshStore(dir, "s.sqlite")
    check store.ensureHostRow("host-a", "boot")
    let first = store.ensureHostHardware("host-a", hardware("one"), 1_000)
    let again = store.ensureHostHardware("host-a", hardware("one"), 2_000)
    check first == again
    let second = store.ensureHostHardware("host-a", hardware("two"), 3_000)
    check second != first
    let back = store.ensureHostHardware("host-a", hardware("one"), 4_000)
    check back == first
    check store.readHardwareIdentities().len == 2
    let pairs = store.readHostHardware()
    check pairs.len == 2
    for pair in pairs:
      if pair.hardwareId == first:
        check pair.firstSeenAtUnixMillis == 1_000
      else:
        check pair.firstSeenAtUnixMillis == 3_000

suite "reads stay qualified by host and hardware":
  test "two hosts with identical hardware are not pooled":
    let dir = createTempDir("runquota_identity_reads_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = freshStore(dir, "s.sqlite")
    for host in ["host-a", "host-b"]:
      check store.ensureHostRow(host, "boot")
    let hw = store.ensureHostHardware("host-a", hardware("cpu"))
    check store.ensureHostHardware("host-b", hardware("cpu")) == hw
    check store.insertRun(run("run-a", "host-a"))
    check store.insertRun(run("run-b", "host-b"))
    var rows: seq[ExecutionRow] = @[]
    for i in 0 ..< 3:
      rows.add(execution("host-a", "run-a", some(hw)))
    rows.add(execution("host-b", "run-b", some(hw)))
    check store.appendBatch(newSeq[RunRow](), rows)
    let one = store.estimateFor("key", spanSingleProfile, "host-a", some(hw))
    check one.distributions.len == 1
    check one.distributions[0].sampleCount == 3
    check one.distributions[0].profile.hostId == "host-a"
    check one.distributions[0].profile.hardwareId == some(hw)
    let all = store.estimateFor("key", spanAllProfiles)
    check all.distributions.len == 2
    var counts: seq[int64] = @[]
    for d in all.distributions:
      counts.add(d.sampleCount)
    check counts.len == 2 and 3'i64 in counts and 1'i64 in counts
    let ranking = store.queryRanking(RowQuery(scope: statsScopeHost,
      span: spanAllProfiles))
    check ranking.len == 2
    check foldedAggregate(store.path, "key", "host-b", hw).count == 1

suite "retention prunes unreferenced identities":
  test "tasks then repositories go when nothing references them":
    let dir = createTempDir("runquota_identity_retention_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = freshStore(dir, "s.sqlite")
    check store.ensureHostRow("host-a", "boot")
    let hw = store.ensureHostHardware("host-a", hardware("cpu"))
    check store.insertRun(run("run-1", "host-a", some("proj")))
    # An old execution of task `gone` (repository `old`), a new one of task
    # `kept` (repository `new`).
    check store.appendBatch(newSeq[RunRow](), [
      execution("host-a", "run-1", some(hw), task = some(task("old.example/r",
        "gone")), startedAt = 100),
      execution("host-a", "run-1", some(hw), task = some(task("new.example/r",
        "kept")), startedAt = 10_000)])
    check store.readTasks().len == 2
    var policy = noRetention()
    policy.maxExecutionAgeMillis = some(5_000'i64)
    let report = store.applyRetention("host-a", 11_000, policy)
    check report.applied
    check report.executionsRemoved == 1
    check report.tasksRemoved == 1
    check report.repositoriesRemoved == 1
    let tasks = store.readTasks()
    check tasks.len == 1 and tasks[0].name == "kept"
    let repos = store.readRepositories()
    check repos.len == 1 and repos[0].canonicalRemote == "new.example/r"
    # Never pruned: the project (runs are kept), the hardware rows.
    check store.readProjects().len == 1
    check store.readHardwareIdentities().len == 1
    check store.readHostHardware().len == 1
    check report.hardwareIdentitiesRetained == 1
    check store.orphanReport().orphans == 0

  test "the detector sees an execution whose task is missing":
    let dir = createTempDir("runquota_identity_orphan_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = freshStore(dir, "s.sqlite")
    check store.ensureHostRow("host-a", "boot")
    let hw = store.ensureHostHardware("host-a", hardware("cpu"))
    check store.insertRun(run("run-1", "host-a"))
    check store.appendBatch(newSeq[RunRow](), [execution("host-a", "run-1",
      some(hw), task = some(task("", "t")))])
    check store.orphanReport().orphans == 0
    check runSqlite(store.path, "pragma foreign_keys = off;\n" &
      "delete from tasks;").ok
    let orphans = store.orphanReport()
    check orphans.executionsWithoutTask == 1
    check orphans.orphans == 1

proc storeWithTask(dir, name, host, remote, taskName: string;
                   firstSeen = 1_000'i64; created = 0'i64): string =
  ## A store holding one host, its hardware, one run with a project and one
  ## execution of a task. Returns its path.
  let store = freshStore(dir, name)
  doAssert store.ensureHostRow(host, "boot-" & name)
  if created > 0:
    doAssert runSqlite(store.path, "update hosts set " &
      "created_at_unix_millis = " & $created & ";").ok
  let hw = store.ensureHostHardware(host, hardware("cpu"), firstSeen)
  doAssert store.insertRun(run("run-" & name, host, some("proj")))
  doAssert store.appendBatch(newSeq[RunRow](), [execution(host,
    "run-" & name, some(hw), task = some(task(remote, taskName)))])
  store.path

suite "merge joins identities by content address":
  test "a union, with first-seen and created-at the earlier of the two":
    let dir = createTempDir("runquota_identity_merge_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let a = storeWithTask(dir, "a.sqlite", "host-x", "github.com/o/n", "t",
      firstSeen = 5_000, created = 900)
    let b = storeWithTask(dir, "b.sqlite", "host-x", "github.com/o/n", "t",
      firstSeen = 2_000, created = 400)
    let c = storeWithTask(dir, "c.sqlite", "host-y", "github.com/o/n", "u")
    let bootBefore = scalar(a, "select last_boot_id from hosts;")
    let report = mergeObservationStores(a, b)
    check report.outcome == moMerged
    check report.detail == ""
    check scalar(a, "select first_seen_at_unix_millis from host_hardware;") ==
      "2000"
    check scalar(a, "select created_at_unix_millis from hosts;") == "400"
    check scalar(a, "select last_boot_id from hosts;") == bootBefore
    check scalar(a, "select count(*) from tasks;") == "1"
    check scalar(a, "select count(*) from repositories;") == "1"
    check scalar(a, "select count(*) from projects;") == "1"
    let third = mergeObservationStores(a, c)
    check third.outcome == moMerged
    check third.tasksAdded == 1
    check third.hostsAdded == 1
    # A host new to the receiver carries no boot id from the source.
    check scalar(a, "select last_boot_id from hosts where host_id = " &
      "'host-y';") == ""
    check scalar(a, "select count(*) from hardware_identities;") == "1"
    check scalar(a, "select count(*) from host_hardware;") == "2"

  test "the earlier first-seen and created-at win from either side":
    # The other direction from the test above: the DESTINATION holds the
    # earlier times, and a later source must not move them. Falsifying
    # mutation: taking the source's value instead of the minimum.
    let dir = createTempDir("runquota_identity_min_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let early = storeWithTask(dir, "early.sqlite", "host-x", "", "t",
      firstSeen = 2_000, created = 400)
    let late = storeWithTask(dir, "late.sqlite", "host-x", "", "t",
      firstSeen = 5_000, created = 900)
    check mergeObservationStores(early, late).outcome == moMerged
    check scalar(early, "select first_seen_at_unix_millis from " &
      "host_hardware;") == "2000"
    check scalar(early, "select created_at_unix_millis from hosts;") == "400"

  test "a row whose id does not match its content is refused":
    let dir = createTempDir("runquota_identity_tamper_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let a = storeWithTask(dir, "a.sqlite", "host-x", "github.com/o/n", "t")
    let b = storeWithTask(dir, "b.sqlite", "host-y", "github.com/o/n", "u")
    check runSqlite(b, "update tasks set name = 'forged';").ok
    let before = scalar(a, "select count(*) from executions;")
    let report = mergeObservationStores(a, b)
    check report.outcome == moRefusedIdentities
    check "do not match" in report.detail
    check scalar(a, "select count(*) from executions;") == before
    check scalar(a, "select count(*) from hosts;") == "1"

  test "a collision of real content is refused":
    let dir = createTempDir("runquota_identity_collide_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let a = storeWithTask(dir, "a.sqlite", "host-x", "github.com/o/n", "t")
    let b = storeWithTask(dir, "b.sqlite", "host-y", "github.com/o/n", "t")
    # Both rows forged identically on the destination so that the SOURCE
    # row is the honest one and the ids collide with different content.
    check runSqlite(a, "pragma foreign_keys = off;\n" &
      "update tasks set name = 'other';").ok
    let report = mergeObservationStores(a, b)
    check report.outcome == moRefusedIdentities
    check "collision" in report.detail

  test "a redacted row is weaker, in either order":
    let dir = createTempDir("runquota_identity_redacted_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let real = storeWithTask(dir, "real.sqlite", "host-x",
      "github.com/o/secret", "suite/secret")
    let exported = dir / "export.sqlite"
    check exportObservationStore(real, exported, rpDefault).outcome ==
      xoExported
    # The export keeps ids and redacts the names.
    check scalar(exported, "select task_id from tasks;") ==
      scalar(real, "select task_id from tasks;")
    check "[redacted:task:" in scalar(exported, "select name from tasks;")
    check "[redacted:repository:" in scalar(exported,
      "select canonical_remote from repositories;")
    check "[redacted:project:" in scalar(exported, "select name from projects;")
    # Token rows first, then the real ones: the real content replaces them.
    let first = storeWithTask(dir, "first.sqlite", "host-z", "", "z")
    check mergeObservationStores(first, exported).outcome == moMerged
    check "[redacted:" in scalar(first, "select name from tasks where " &
      "task_id = '" & scalar(real, "select task_id from tasks;") & "';")
    check mergeObservationStores(first, real).outcome == moMerged
    check scalar(first, "select name from tasks where task_id = '" &
      scalar(real, "select task_id from tasks;") & "';") == "suite/secret"
    # Real first, then the tokens: the real content stays.
    let second = storeWithTask(dir, "second.sqlite", "host-z", "", "z")
    check mergeObservationStores(second, real).outcome == moMerged
    check mergeObservationStores(second, exported).outcome == moMerged
    check scalar(second, "select name from tasks where task_id = '" &
      scalar(real, "select task_id from tasks;") & "';") == "suite/secret"
    check scalar(second, "select canonical_remote from repositories where " &
      "canonical_remote <> '';") == "github.com/o/secret"

  test "a redacted row never replaces another redacted row":
    # The only change an identity row undergoes is toward real content. A
    # second token row for the same id (a source redacted differently) is
    # ignored, not swapped in. Falsifying mutation: dropping the
    # "incoming row holds no token" condition from the upsert.
    let dir = createTempDir("runquota_identity_token_token_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let real = storeWithTask(dir, "real.sqlite", "host-x", "github.com/o/n",
      "t")
    let one = dir / "one.sqlite"
    check exportObservationStore(real, one, rpDefault).outcome == xoExported
    let two = dir / "two.sqlite"
    check exportObservationStore(real, two, rpDefault).outcome == xoExported
    check runSqlite(two, "update tasks set name = " &
      "'[redacted:task:ffffffffffffffff]';").ok
    let dest = storeWithTask(dir, "dest.sqlite", "host-z", "", "z")
    check mergeObservationStores(dest, one).outcome == moMerged
    let held = scalar(dest, "select name from tasks where task_id = '" &
      scalar(real, "select task_id from tasks;") & "';")
    check "[redacted:task:" in held
    check mergeObservationStores(dest, two).outcome == moMerged
    check scalar(dest, "select name from tasks where task_id = '" &
      scalar(real, "select task_id from tasks;") & "';") == held

  test "a strict export rekeys every identity id and is never merged":
    let dir = createTempDir("runquota_identity_strict_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let real = storeWithTask(dir, "real.sqlite", "host-x", "github.com/o/n",
      "t")
    let exported = dir / "strict.sqlite"
    let report = exportObservationStore(real, exported, rpStrict)
    check report.outcome == xoExported
    check report.detail == ""
    # Every id is keyed, none is a content address any more, and they still
    # join inside the export.
    check scalar(exported, "select count(*) from tasks where " &
      "substr(task_id, 1, 5) <> 'hmac:' or substr(repository_id, 1, 5) " &
      "<> 'hmac:';") == "0"
    check scalar(exported, "select count(*) from executions where " &
      "substr(task_id, 1, 5) <> 'hmac:';") == "0"
    check scalar(exported, "select count(*) from runs where " &
      "project_id is not null and substr(project_id, 1, 5) <> 'hmac:';") ==
      "0"
    check scalar(exported, "select count(*) from executions e join tasks t " &
      "on t.task_id = e.task_id join repositories r on r.repository_id = " &
      "t.repository_id;") == "1"
    check scalar(exported, "pragma foreign_key_check;") == ""
    let dest = storeWithTask(dir, "dest.sqlite", "host-y", "", "y")
    let merged = mergeObservationStores(dest, exported)
    check merged.outcome == moRefusedIdentities
    check "strict" in merged.detail

suite "review findings: bounds, tokens and shapes":
  test "a strict export keys the identity content tokens too":
    # A content cell's unkeyed token is a hash of a guessable value: it
    # would let anyone match a test name or a remote, and join two strict
    # exports, undoing the keyed ids. Falsifying mutation: passing no key to
    # `redactCell` makes both exports' tokens equal and equal to the
    # unkeyed token.
    let dir = createTempDir("runquota_identity_strict_tokens_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let real = storeWithTask(dir, "real.sqlite", "host-x", "github.com/o/n",
      "suite/secret")
    let one = dir / "one.sqlite"
    let two = dir / "two.sqlite"
    check exportObservationStore(real, one, rpStrict).outcome == xoExported
    check exportObservationStore(real, two, rpStrict).outcome == xoExported
    for (table, column, category, value) in [
        ("tasks", "name", rcTask, "suite/secret"),
        ("repositories", "canonical_remote", rcRepository, "github.com/o/n"),
        ("projects", "name", rcProject, "proj")]:
      let a = scalar(one, "select " & column & " from " & table & ";")
      let b = scalar(two, "select " & column & " from " & table & ";")
      check a.startsWith("[redacted:" & $category & ":")
      check a != redactionToken(category, value)
      check a != b
    # `default` keeps the unkeyed, stable token: it is not for handing out.
    let plain = dir / "plain.sqlite"
    check exportObservationStore(real, plain, rpDefault).outcome == xoExported
    check scalar(plain, "select name from tasks;") ==
      redactionToken(rcTask, "suite/secret")

  test "the migration leaves an out-of-bounds project name unrecorded":
    # A version-11 store did not bound `runs.project`. A name the projects
    # table cannot hold (empty, or over 256 bytes) must not fail the step
    # on every open. Falsifying mutation: dropping the bound from the
    # prelude's select makes the step's CHECK fail and the store stay at 10.
    let dir = createTempDir("runquota_identity_long_project_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "observations.sqlite"
    var ladder = ""
    for i in 0 ..< 11:
      ladder.add(migrations[i] & "\n")
    check runSqlite(path, ladder & """
insert into hosts values ('h', 1, 'b');
insert into runs (run_id, host_id, tool, tool_version, invocation_kind,
  started_at_unix_millis, capture_completeness, project)
  values ('r1', 'h', 't', '1', 'build', 1, 'complete', 'ok'),
         ('r2', 'h', 't', '1', 'build', 1, 'complete', ''),
         ('r3', 'h', 't', '1', 'build', 1, 'complete', printf('%.300c', 'p'));
pragma user_version = 11;
""").ok
    check openObservationStore(path).status == ssOpen
    check userVersion(path) == spineSchemaVersion
    check scalar(path, "select name from projects;") == "ok"
    check scalar(path, "select count(*) from runs where project_id is null;") ==
      "2"
    check scalar(path, "select value from store_metadata where key = " &
      "'v12_unrecorded_projects';") == "2"

  test "the writer drops an out-of-bounds project or task, not the batch":
    let dir = createTempDir("runquota_identity_writer_bounds_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = freshStore(dir, "s.sqlite")
    check store.ensureHostRow("host-a", "boot")
    let hw = store.ensureHostHardware("host-a", hardware("cpu"))
    check store.insertRun(run("run-1", "host-a", some("")))
    check store.insertRun(run("run-2", "host-a", some('p'.repeat(300))))
    check store.readProjects().len == 0
    check appendStatementsAt(store.path, [
      executionInsertStatement(execution("host-a", "run-1", some(hw),
        task = some(task("https://github.com/o/n", "t")))),
      executionInsertStatement(execution("host-a", "run-1", some(hw),
        task = some(task("github.com/o/n", 'n'.repeat(600)))))]).ok
    check store.readExecutions().len == 2
    for row in store.readExecutions():
      check row.taskId.isNone
    check store.readTasks().len == 0
    check store.readRepositories().len == 0

  test "the writer replaces a redacted identity row with its real content":
    # A store that merged a `default` export holds token rows; the daemon
    # writing the same identity has the real content. Falsifying mutation:
    # `insert or ignore` for identity rows leaves the tokens in place.
    let dir = createTempDir("runquota_identity_writer_upgrade_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let real = storeWithTask(dir, "real.sqlite", "host-x", "github.com/o/n",
      "suite/secret")
    let exported = dir / "export.sqlite"
    check exportObservationStore(real, exported, rpDefault).outcome ==
      xoExported
    let dest = storeWithTask(dir, "dest.sqlite", "host-z", "", "z")
    check mergeObservationStores(dest, exported).outcome == moMerged
    let store = openObservationStore(dest)
    check store.captureEnabled
    let hw = store.ensureHostHardware("host-z", hardware("cpu"))
    check store.insertRun(run("run-new", "host-z", some("proj")))
    check appendStatementsAt(dest, [executionInsertStatement(execution(
      "host-z", "run-new", some(hw),
      task = some(task("github.com/o/n", "suite/secret"))))]).ok
    check scalar(dest, "select count(*) from tasks where name like " &
      "'[redacted:%';") == "0"
    check scalar(dest, "select count(*) from repositories where " &
      "canonical_remote like '[redacted:%';") == "0"
    check scalar(dest, "select count(*) from projects where name like " &
      "'[redacted:%';") == "0"
    check scalar(dest, "select name from tasks where name <> 'z';") ==
      "suite/secret"

  test "merge refuses a redacted row under a malformed id, and HMAC: in caps":
    let dir = createTempDir("runquota_identity_shape_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let real = storeWithTask(dir, "real.sqlite", "host-x", "github.com/o/n",
      "t")
    let exported = dir / "export.sqlite"
    check exportObservationStore(real, exported, rpDefault).outcome ==
      xoExported
    check runSqlite(exported, "insert into projects values ('anything', " &
      "'[redacted:project:0000000000000000]');").ok
    let dest = storeWithTask(dir, "dest.sqlite", "host-z", "", "z")
    let refused = mergeObservationStores(dest, exported)
    check refused.outcome == moRefusedIdentities
    check "anything" in refused.detail
    check scalar(dest, "select count(*) from projects where project_id = " &
      "'anything';") == "0"
    let keyed = dir / "keyed.sqlite"
    check exportObservationStore(real, keyed, rpDefault).outcome == xoExported
    check runSqlite(keyed, "pragma foreign_keys = off;\n" &
      "update runs set project_id = 'HMAC:00';").ok
    let caps = mergeObservationStores(dest, keyed)
    check caps.outcome == moRefusedIdentities
    check "hmac" in caps.detail

  test "an ambient sample with no hardware is refused":
    let dir = createTempDir("runquota_identity_ambient_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = freshStore(dir, "s.sqlite")
    check store.ensureHostRow("host-a", "boot")
    let hw = store.ensureHostHardware("host-a", hardware("cpu"))
    var sample = AmbientSampleRow(hostId: "host-a", sampledAtUnixMillis: 10,
      cpuBusyPct: 1.0)
    check not store.insertAmbientSample(sample)
    check ambientInsertStatement(sample) == ""
    sample.hardwareId = some(hw)
    check store.insertAmbientSample(sample)
    check scalar(store.path, "select count(*) from ambient_samples;") == "1"

suite "the version-12 rebuild keeps what version 11 put on runs":
  test "owner_uid, its index and both owner triggers survive the migration":
    # A fresh store and a migrated one both pass through version 12, so
    # comparing them cannot catch a rebuild of `runs` that drops what
    # version 11 added. This builds a version-11 store with an owned run and
    # migrates it. Falsifying mutation: dropping the trigger re-creation
    # from the version-12 step lets the unknown and the changed owner in.
    let dir = createTempDir("runquota_identity_v11_owner_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "observations.sqlite"
    var ladder = ""
    for i in 0 ..< 11:
      ladder.add(migrations[i] & "\n")
    check runSqlite(path, ladder & """
insert into hosts values ('h', 1, 'b');
insert into users (owner_uid, principal_kind, principal,
  first_seen_at_unix_millis) values (1000, 'uid', '1000', 1);
insert into runs (run_id, host_id, tool, tool_version, invocation_kind,
  started_at_unix_millis, capture_completeness, project, owner_uid)
  values ('owned', 'h', 't', '1', 'build', 1, 'complete', 'p', 1000);
pragma user_version = 11;
""").ok
    check openObservationStore(path).status == ssOpen
    check userVersion(path) == spineSchemaVersion
    check scalar(path, "select owner_uid from runs where run_id = 'owned';") ==
      "1000"
    check scalar(path, "select count(*) from sqlite_master where type = " &
      "'index' and name = 'runs_by_owner';") == "1"
    # The triggers are there and do their work on the migrated store.
    let unknown = runSqlite(path, "insert into runs (run_id, host_id, tool, " &
      "tool_version, invocation_kind, started_at_unix_millis, " &
      "capture_completeness, owner_uid) values ('stranger', 'h', 't', '1', " &
      "'build', 1, 'complete', 2000);")
    check not unknown.ok
    check "names no users row" in unknown.error
    let changed = runSqlite(path,
      "update runs set owner_uid = null where run_id = 'owned';")
    check not changed.ok
    check "never changes" in changed.error
    let removed = runSqlite(path, "delete from users where owner_uid = 1000;")
    check not removed.ok
