## The fleet store's host half in the observation store (schema 14):
## the ship journal, ``exportSince``, ``ackExport`` and the pruned counts
## (``docs/database.md``, "Shipping to the fleet store").
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * The journal is written by the inserting transaction itself, for this
##   host's rows only, and only while it is on. A batch that rolls back
##   leaves neither rows nor entries; a merged-in row of another host is
##   never journaled; a child takes its execution's owner and start.
##   Mutations: a trigger's host condition dropped (the foreign run or
##   execution is journaled); the profile trigger taking its own NULL owner.
## * An export ships committed rows with their closure and nothing else:
##   the entries' rows, their runs, the identity rows they reference and
##   the extension's registry row; no trigger and no fleet table; the
##   default policy's redaction; the manifest names the format, the class
##   and the range. Mutation: the closure's task copy dropped (the
##   artifact's execution names a task it does not carry).
## * Consent: a share-owners account (by a glob over its name) ships as the
##   service class; an opted-in owner's rows ship only when they started
##   inside an interval; anyone else's never leave, and the cursor passes
##   them. Mutation: the interval check taking every row of a consenting
##   owner (the row from before the interval ships).
## * The cursor: an export without an ack re-exports the same range; an ack
##   past the last export is refused; a failure keeps the cursor and is
##   recorded; the batch limit and ``remaining`` hold.
## * Pruned before export: an eligible entry whose row is gone is
##   counted per table; an ineligible one is not. Mutation: counting every
##   missing row (the ineligible owner's is counted too).
## * A retention pass deletes the acknowledged entries only. Mutation:
##   the pass not pruning the journal.
## * A full export carries none of the fleet tables.
## * A re-export of an unacknowledged range does not count its pruned rows
##   again. Mutation: counting every pruned entry of the range.
## * An extension row ships with its parent execution (journaled and
##   acknowledged before it) and its registry row, redacted, its closed-set
##   column included. Mutations: the parent copy dropped; the redaction
##   evaluating CHECK constraints (it fails).
## * An unfinished ``.partial`` file is swept, and no artifact is left
##   under that suffix. Mutation: the sweep dropped.
## * A run copied as an execution's parent does not bring its owner's
##   ``users`` row when that owner is not eligible. Mutation: the owner
##   filter dropped.
##
## NO MOCKS: real SQLite files, the real migration ladder, the real writer
## statements, retention and export.

import std/[options, os, sets, strutils, tempfiles, unittest]

import runquota_core/identity_ids
import runquota_observation_store

const
  Host = "host-fleet"
  Service = 2001'i64     # named by [fleet] through a glob over its name
  Person = 2002'i64      # opts in for an interval
  Stranger = 2003'i64    # neither

proc scalar(path, sql: string): string =
  let outcome = runSqlite(path, sql)
  doAssert outcome.ok, sql & ": " & outcome.error
  outcome.output.strip()

proc hardware(): HardwareProfile =
  HardwareProfile(cpuModel: "cpu", physicalCores: 4, logicalCores: 8,
    ramBytes: 16'i64 shl 30, swapBytes: 0, diskClass: dcNvme, fsType: "ext4",
    arch: "x86_64", os: "linux", osVersion: "6", kernelVersion: "6.1",
    virtualization: "bare-metal", cpuShareGroup: "local")

var counter = 0

proc execution(runId, hw: string; owner: int64; startedAt: int64;
               profile = false): ExecutionRow =
  inc counter
  result = ExecutionRow(executionId: "exec-" & $counter, hostId: Host,
    hardwareId: some(hw), runId: runId, commandStatsId: "key",
    startedAtUnixMillis: startedAt, finishedAtUnixMillis: startedAt + 100,
    durationMillis: 100, termination: tExited, attempt: 1,
    peakRssBytes: 1000, maxProcesses: 1, captureCompleteness: ccComplete,
    ownerUid: some(owner),
    task: some(TaskIdentity(canonicalRemote: "github.com/o/secret-repo",
      kind: "test", name: "suite/secret")))
  if profile:
    result.cpuProfileIntervalMillis = 1000
    result.cpuProfileSamples = @[100'u16, 200'u16]

proc run(id: string; owner: int64; startedAt: int64): RunRow =
  RunRow(runId: id, hostId: Host, tool: "t", toolVersion: "1",
    invocationKind: "test", startedAtUnixMillis: startedAt,
    captureCompleteness: ccComplete, project: some("proj"),
    ownerUid: some(owner))

proc setup(dir: string): (ObservationStore, string) =
  let store = openObservationStore(dir / "s.sqlite")
  doAssert store.captureEnabled, store.report
  doAssert store.ensureHostRow(Host, "boot")
  let hw = store.ensureHostHardware(Host, hardware())
  doAssert store.recordUser(Service, pkUid, $Service, some("ci-runner-1"), 1)
  doAssert store.recordUser(Person, pkUid, $Person, some("alice"), 1)
  doAssert store.recordUser(Stranger, pkUid, $Stranger, some("bob"), 1)
  (store, hw)

proc write(store: ObservationStore; runs: openArray[RunRow];
           executions: openArray[ExecutionRow]): bool =
  var statements: seq[string] = @[]
  for r in runs:
    statements.add(runInsertStatement(r))
  for e in executions:
    statements.add(executionInsertStatement(e))
  appendStatementsAt(store.path, statements).ok

let owners = FleetOwners(shareOwners: @["ci-*"])

suite "the ship journal":
  test "off until turned on; on, it journals this host's rows with their owners":
    let dir = createTempDir("rqfleet_journal_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.write([run("r0", Service, 1000)],
      [execution("r0", hw, Service, 1000)])
    check scalar(store.path, "select count(*) from ship_journal;") == "0"
    check store.setJournalHost(Host)
    let e = execution("r1", hw, Service, 2000, profile = true)
    check store.write([run("r1", Service, 2000)], [e])
    check scalar(store.path, "select group_concat(table_name || ':' || " &
      "owner_uid || ':' || started_at_unix_millis, ',') from (select * " &
      "from ship_journal order by seq);") ==
      "runs:2001:2000,executions:2001:2000,execution_cpu_profiles:2001:2000"
    # A merged-in row of another host is never journaled: that host ships
    # its own.
    check runSqlite(store.path, "pragma foreign_keys = off;\n" &
      "insert into hosts values ('other-host', 1, '');\n" &
      "insert into runs (run_id, host_id, tool, tool_version, " &
      "invocation_kind, started_at_unix_millis, capture_completeness) " &
      "values ('foreign', 'other-host', 't', '1', 'k', 1, 'complete');").ok
    var foreign = execution("foreign", hw, Service, 2500)
    foreign.hostId = "other-host"
    foreign.hardwareId = none(string)
    check appendStatementsAt(store.path,
      [executionInsertStatement(foreign)]).ok
    check scalar(store.path, "select count(*) from executions where " &
      "host_id = 'other-host';") == "1"
    check scalar(store.path, "select count(*) from ship_journal where " &
      "host_id <> " & encodeText(Host) & ";") == "0"
    # A batch that rolls back leaves neither its rows nor its entries.
    let before = scalar(store.path, "select count(*) from ship_journal;")
    let dup = e   # the same execution id again: the batch is refused
    check not appendStatementsAt(store.path,
      [runInsertStatement(run("r2", Service, 3000)),
       executionInsertStatement(dup)]).ok
    check scalar(store.path, "select count(*) from ship_journal;") == before
    check scalar(store.path, "select count(*) from runs where run_id = " &
      "'r2';") == "0"
    # Off again: nothing more is journaled.
    check store.setJournalHost("")
    check store.write([run("r3", Service, 4000)], [])
    check scalar(store.path, "select count(*) from ship_journal;") == before

suite "export since the cursor":
  test "rows with their closure, by consent, redacted, under a manifest":
    let dir = createTempDir("rqfleet_export_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    # The person consents from 5000; their run at 1000 started before.
    check store.runStatement("insert into fleet_consent values (" &
      $Person & ", 5000, null);")
    check store.write(
      [run("svc", Service, 6000), run("early", Person, 1000),
       run("late", Person, 6000), run("other", Stranger, 6000)],
      [execution("svc", hw, Service, 6000, profile = true),
       execution("early", hw, Person, 1000),
       execution("late", hw, Person, 6000),
       execution("other", hw, Stranger, 6000)])
    let spool = dir / "spool"
    let exported = store.exportSince(owners, 0, spool, 7000)
    check exported.ok
    checkpoint exported.detail
    check exported.firstSeq > 0
    check not exported.remaining
    check exported.artifacts.len == 2
    for artifact in exported.artifacts:
      check fileExists(artifact.path)
      check artifact.digest.startsWith("sha256:")
      check artifact.policy == rpDefault
      let p = artifact.path
      # No code and no fleet table travels.
      check scalar(p, "select count(*) from sqlite_master where type = " &
        "'trigger';") == "0"
      check scalar(p, "select count(*) from sqlite_master where name in " &
        "('ship_journal', 'fleet_shipping', 'fleet_consent', " &
        "'fleet_unshipped_pruned', 'store_metadata');") == "0"
      check scalar(p, "select value from export_manifest where key = " &
        "'artifact.format';") == fleetArtifactFormat
      check scalar(p, "select value from export_manifest where key = " &
        "'artifact.last_seq';") == $exported.lastSeq
      # The closure: every execution's task and run are in the file.
      check scalar(p, "select count(*) from executions e where not exists " &
        "(select 1 from tasks t where t.task_id = e.task_id) or not exists " &
        "(select 1 from runs r where r.host_id = e.host_id and r.run_id = " &
        "e.run_id);") == "0"
      check scalar(p, "select count(*) from hosts;") == "1"
      # The default policy redacted the task's name.
      check "[redacted:task:" in scalar(p, "select name from tasks;")
      case artifact.consentClass
      of consentService:
        check scalar(p, "select group_concat(run_id) from executions;") ==
          "svc"
        check scalar(p, "select count(*) from execution_cpu_profiles;") == "1"
        check artifact.rows == 3
      of consentPerson:
        # Only the run that started inside the interval.
        check scalar(p, "select group_concat(run_id) from executions;") ==
          "late"
    # The stranger's and the early rows never left.
    for artifact in exported.artifacts:
      check scalar(artifact.path, "select count(*) from executions where " &
        "owner_uid = " & $Stranger & " or run_id = 'early';") == "0"

  test "the cursor moves only on an ack, within what was exported":
    let dir = createTempDir("rqfleet_cursor_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    for i in 0 ..< 5:
      check store.write([run("r" & $i, Service, 1000 + i)],
        [execution("r" & $i, hw, Service, 1000 + i)])
    # Ten entries (a run and an execution each); a batch of four.
    let first = store.exportSince(owners, 4, dir / "spool", 9000)
    check first.ok
    check first.remaining
    let again = store.exportSince(owners, 4, dir / "spool", 9001)
    check again.firstSeq == first.firstSeq
    check again.lastSeq == first.lastSeq
    # An ack past the export is refused; one within it moves the cursor.
    check store.ackExport(first.lastSeq + 1, false, "", 0, 9002).len > 0
    check store.ackExport(first.lastSeq, false, "", 0, 9002) == ""
    var status = store.fleetStatus()
    check status.ackedSeq == first.lastSeq
    check status.lastSuccessAtUnixMillis == some(9002'i64)
    # A failure keeps the cursor and is recorded.
    check store.ackExport(0, true, "hub said 503", 9900, 9003) == ""
    status = store.fleetStatus()
    check status.ackedSeq == first.lastSeq
    check status.consecutiveFailures == 1
    check status.lastError == "hub said 503"
    check status.nextAttemptAtUnixMillis == some(9900'i64)
    let next = store.exportSince(owners, 4, dir / "spool", 9004)
    check next.firstSeq > first.lastSeq
    # A retention pass removes the acknowledged entries only.
    let backlog = status.backlog
    let pass = store.applyRetention(Host, 9005, noRetention())
    check pass.applied
    check pass.journalEntriesRemoved == 4
    check scalar(store.path, "select count(*) from ship_journal;") ==
      $backlog

  test "a row pruned before export is counted when its owner was eligible":
    let dir = createTempDir("rqfleet_pruned_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    let gone = execution("a", hw, Service, 1000)
    let strangers = execution("b", hw, Stranger, 1000)
    check store.write([run("a", Service, 1000), run("b", Stranger, 1000)],
      [gone, strangers])
    # Both executions disappear before the export, as a retention pass
    # would remove them.
    check runSqlite(store.path, "pragma foreign_keys = off;\ndelete from " &
      "executions;").ok
    let exported = store.exportSince(owners, 0, dir / "spool", 2000)
    check exported.ok
    check ("executions", 1'i64) in exported.unshippedPruned
    check scalar(store.path, "select row_count from fleet_unshipped_pruned " &
      "where table_name = 'executions';") == "1"
    # The shipper retries without an ack (the hub is down): the same range
    # is answered again, and the same lost row is not counted twice.
    let again = store.exportSince(owners, 0, dir / "spool", 2001)
    check again.ok
    check again.firstSeq == exported.firstSeq
    check scalar(store.path, "select row_count from fleet_unshipped_pruned " &
      "where table_name = 'executions';") == "1"

  test "a full export carries none of the fleet tables":
    let dir = createTempDir("rqfleet_fullexport_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.write([run("r", Service, 1000)],
      [execution("r", hw, Service, 1000)])
    let copy = dir / "export.sqlite"
    check exportObservationStore(store.path, copy, rpDefault).outcome ==
      xoExported
    check scalar(copy, "select count(*) from sqlite_master where name in " &
      "('ship_journal', 'fleet_shipping', 'fleet_consent', " &
      "'fleet_unshipped_pruned') or name like '%__fleet_journal';") == "0"

proc probeDeclaration(): ExtensionDeclaration =
  ## An extension with a closed-set text column (a CHECK constraint in its
  ## table), a free text column and a number.
  ExtensionDeclaration(extensionId: "fleetx_probe",
    owner: "runquota-fleet-test", schemaVersion: 1, steps: @[@[createTable([
      ladderColumn("outcome", lctText).withAllowed([ladderText("pass"),
        ladderText("fail")]),
      ladderColumn("note", lctText),
      ladderColumn("wall_millis", lctInteger)])]])

suite "extension rows, parents and the spool":
  test "an extension row ships redacted, with its parent and its registry row":
    let dir = createTempDir("rqfleet_ext_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.declareExtension(probeDeclaration()) == eoCreated
    check store.ensureExtensionJournalTriggers()
    let e = execution("ext", hw, Service, 1000)
    check store.write([run("ext", Service, 1000)], [e])
    let spool = dir / "spool"
    let first = store.exportSince(owners, 0, spool, 2000)
    check first.ok
    check store.ackExport(first.lastSeq, false, "", 0, 2001) == ""
    # The extension row arrives after its execution was shipped and
    # acknowledged: only the child is pending.
    check store.insertExtensionRow(probeDeclaration(), ExtensionRow(
      hostId: Host, executionId: e.executionId,
      columns: @["outcome", "note", "wall_millis"],
      values: @[extText("pass"), extText("/home/secret/notes.txt"),
                extInt(5)])) == ewWritten
    # An earlier export that died mid-way left an unfinished file.
    let stale = spool / "stale.sqlite.partial"
    writeFile(stale, "unredacted")
    let second = store.exportSince(owners, 0, spool, 3000)
    check second.ok
    checkpoint second.detail
    check not fileExists(stale)
    for kind, file in walkDir(spool):
      check ".partial" notin file
    check second.artifacts.len == 1
    if second.artifacts.len == 1:
      let p = second.artifacts[0].path
      let table = extensionTableName("fleetx_probe")
      check scalar(p, "select count(*) from " & table & ";") == "1"
      # Redacted like every extension text, the closed-set one included
      # (its CHECK must not fail the redaction), and the number kept.
      check scalar(p, "select outcome from " & table & ";").startsWith(
        "[redacted:extension:")
      check scalar(p, "select wall_millis from " & table & ";") == "5"
      check "/home/secret" notin readFile(p)
      # The parent execution travels with it, and the registry row.
      check scalar(p, "select count(*) from executions where " &
        "execution_id = " & encodeText(e.executionId) & ";") == "1"
      check scalar(p, "select count(*) from extension_registry where " &
        "table_name = " & encodeText(table) & ";") == "1"

  test "a parent run of another owner travels without that owner's identity":
    let dir = createTempDir("rqfleet_owner_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    # The run is the stranger's; the execution in it is the service's.
    check store.write([run("mixed", Stranger, 1000)],
      [execution("mixed", hw, Service, 1000)])
    let exported = store.exportSince(owners, 0, dir / "spool", 2000)
    check exported.ok
    check exported.artifacts.len == 1
    if exported.artifacts.len == 1:
      let p = exported.artifacts[0].path
      check scalar(p, "select count(*) from runs;") == "1"
      check scalar(p, "select count(*) from users where owner_uid = " &
        $Stranger & ";") == "0"
      check scalar(p, "select count(*) from users where owner_uid = " &
        $Service & ";") == "1"
