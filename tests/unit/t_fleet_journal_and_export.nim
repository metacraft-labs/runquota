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
## * Erasures that cannot be read refuse the export: nothing is written and
##   the cursor stays, so an erased row waiting in the journal never ships.
##   Mutation: the failed read of `fleet_erasure` taken for an empty table
##   (the erased run ships), or the failed read of the executions under an
##   erased run taken for none (the export fails later, for another reason).
## * An export rests on complete reads or does not happen: consent intervals
##   or owner names that cannot be read refuse it and the cursor stays.
##   Mutations: either failed read taken for an empty answer (an ok export
##   without the consenting owner's, or the listed service's, run). Pruned
##   counters that cannot be read are unknown in the status, not zero, and
##   refuse the export. Mutation: that read taken for no counters.
## * The cursor: an export without an ack re-exports the same range; an ack
##   past the last export is refused; a failure keeps the cursor and is
##   recorded; the batch limit and ``remaining`` hold.
## * Pruned before export: an eligible entry whose row is gone is
##   counted per table; an ineligible one is not. Mutation: counting every
##   missing row (the ineligible owner's is counted too).
## * A retention pass deletes the acknowledged entries only. Mutation:
##   the pass not pruning the journal.
## * A full export carries none of the fleet tables.
## * An export leaves no pooled SQLite connection open on the artifact it
##   built, under either name, for either class or policy, nor on a full
##   export's copy under ``ci``. Windows cannot rename or delete an open
##   file, so a connection left in the pool there fails the publish
##   (``moveFile``) and every clean-up after it; on POSIX the rename
##   succeeds and only the pool's count shows it. Mutation: the
##   ``closePooledConnections`` in ``redaction.releasableByTable`` dropped
##   (the service class's ``.partial`` and the ``ci`` copy each keep one).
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
## * BACKFILL (`backfillJournal`): with the journal on, every row of this
##   host started at or after the date is journaled, in every journaled
##   table, parents before children (runs, then run ends and executions,
##   then profiles and extension rows), in batches of whole runs; an
##   execution after the date whose run started before it is journaled
##   without its run; nothing of another host or from before the date;
##   refused while the journal is off, before and after it was on; the
##   oldest row the store still holds is reported. The ordinary export then
##   ships them by the ordinary consent rule: a listed account whatever its
##   rows' start, a consenting owner only inside an interval. One-run
##   batches give exactly the entries one batch gives. Mutations: the host
##   filter dropped (for executions, and for their children); the date
##   filter dropped; executions journaled before runs; the batch loop
##   stopping after its first batch.
##
## * DEFERRAL (`deferExport`, schema 16): no live lease ships and records
##   nothing; a live lease defers and records when deferring began; within
##   a day it stays deferred from that start; after a day it ships anyway,
##   counted each time; a failed ack keeps the deferral; an export with no
##   lease live ends it; an ack clears it only when nothing is left
##   pending, so a forced run drains the backlog. Mutations: the day's
##   bound not checked (deferred forever); a lease-free export keeping the
##   start (the next lease is forced at once); every ack clearing it (one
##   batch a day); the forced count not kept.
##
## * PRUNED COUNTERS: an export decides the counters it answers BEFORE its
##   write (those read at its start plus its own), never by a read after
##   it. Mutation: only its own counts. A counter row that cannot be parsed
##   is counted as unparsed in the status and the export, never read as 0.
##   Mutation: read as 0.
##
## NO MOCKS: real SQLite files, the real migration ladder, the real writer
## statements, retention and export.

import std/[options, os, sets, strutils, tempfiles, unittest]

import runquota_core/identity_ids
import runquota_observation_store

const
  Host = "host-fleet"
  Service = 2001'i64  # named by [fleet] through a glob over its name
  Person = 2002'i64   # opts in for an interval
  Stranger = 2003'i64 # neither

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
    let dup = e # the same execution id again: the batch is refused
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

proc personRuns(artifacts: seq[FleetArtifact];
                consentClass: ConsentClass): string =
  ## The run ids of `consentClass`'s artifact, in order, or "" when none.
  for artifact in artifacts:
    if artifact.consentClass == consentClass:
      return scalar(artifact.path, "select group_concat(run_id) from " &
        "(select run_id from executions order by run_id);")

suite "consent and erasure":
  test "share on and off: an interval, an erasure, and erased rows never ship":
    let dir = createTempDir("rqfleet_share_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    # On opens an interval; on again changes nothing.
    var state = store.setShareConsent(Person, true, 1000)
    check state.ok
    check state.sharing
    check state.sinceUnixMillis == 1000
    state = store.setShareConsent(Person, true, 1500)
    check state.sinceUnixMillis == 1000
    check store.write([run("p1", Person, 1200), run("p2", Person, 2500)],
      [execution("p1", hw, Person, 1200), execution("p2", hw, Person, 2500)])
    # Off closes it and records the erasure of everything before it.
    state = store.setShareConsent(Person, false, 3000)
    check state.ok
    check not state.sharing
    check state.erasurePending
    check scalar(store.path, "select owner_uid || ':' || " &
      "erased_before_unix_millis from fleet_erasure;") == $Person & ":3000"
    check scalar(store.path, "select closed_at_unix_millis from " &
      "fleet_consent where owner_uid = " & $Person & ";") == "3000"
    # Rows consented to and then erased do not ship, nor does one after off.
    check store.write([run("p3", Person, 3500)],
      [execution("p3", hw, Person, 3500)])
    var exported = store.exportSince(owners, 0, dir / "spool", 3600)
    check exported.ok
    checkpoint exported.detail
    check personRuns(exported.artifacts, consentPerson) == ""
    # On again: only what starts inside the new interval ships, never the
    # erased rows, even when a backfill journals them all again.
    check store.setShareConsent(Person, true, 4000).sharing
    check store.write([run("p4", Person, 4500)],
      [execution("p4", hw, Person, 4500)])
    # A run opened before the off, with an execution after the new on: the
    # run is erased, so its execution never ships (it could not travel
    # without its run).
    check store.write([run("p-long", Person, 2800)],
      [execution("p-long", hw, Person, 4300)])
    check store.backfillJournal(0).ok
    exported = store.exportSince(owners, 0, dir / "spool", 4600)
    check exported.ok
    check personRuns(exported.artifacts, consentPerson) == "p4"
    # The erasure holds whatever the listing: a listed owner's rows before
    # an erasure never ship either (the operator's route writes one too).
    check runSqlite(store.path, "insert into fleet_erasure values (" &
      $Service & ", 5000, 5000);").ok
    check store.write([run("s1", Service, 4800), run("s2", Service, 5200)],
      [execution("s1", hw, Service, 4800), execution("s2", hw, Service, 5200)])
    check store.backfillJournal(0).ok
    exported = store.exportSince(owners, 0, dir / "spool", 5300)
    check exported.ok
    check personRuns(exported.artifacts, consentService) == "s2"

  test "an export that cannot read the erasures refuses, and ships nothing":
    # FALSIFYING MUTATION: taking the failed read of `fleet_erasure` for an
    # empty table ships the erased run and moves nothing to stop it.
    let dir = createTempDir("rqfleet_erasure_read_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.setShareConsent(Person, true, 1000).sharing
    check store.write([run("p1", Person, 1200)],
      [execution("p1", hw, Person, 1200)])
    # Off: p1 is erased while its entries still wait in the journal.
    check store.setShareConsent(Person, false, 3000).erasurePending
    # The export window is what was journaled BEFORE the erasure, so the
    # artifact itself needs nothing from `fleet_erasure`: only the decision
    # whether p1 is erased does.
    let window = parseInt(scalar(store.path, "select count(*) from " &
      "ship_journal where seq < (select min(seq) from ship_journal where " &
      "table_name = 'fleet_erasure');"))
    # VACUITY GUARD: the window holds p1, inside its consent interval.
    check scalar(store.path, "select count(*) from ship_journal where " &
      "seq < (select min(seq) from ship_journal where table_name = " &
      "'fleet_erasure') and table_name = 'runs' and owner_uid = " &
      $Person & ";") == "1"
    let ackedBefore = store.fleetStatus().ackedSeq
    let spool = dir / "spool"
    # The table cannot be read: renamed away from another connection.
    check runSqlite(store.path,
      "alter table fleet_erasure rename to fleet_erasure_away;").ok
    var exported = store.exportSince(owners, window, spool, 3600)
    checkpoint exported.detail
    check not exported.ok
    check "could not read the fleet erasures" in exported.detail
    check exported.artifacts.len == 0
    check personRuns(exported.artifacts, consentPerson) == ""
    check store.fleetStatus().ackedSeq == ackedBefore
    var written: seq[string] = @[]
    if dirExists(spool):
      for path in walkDir(spool):
        written.add(path.path)
    checkpoint "in the spool: " & written.join(", ")
    check written.len == 0
    # NEGATIVE CONTROL: readable again, the same export works and p1, which
    # is erased, is still not in it.
    check runSqlite(store.path,
      "alter table fleet_erasure_away rename to fleet_erasure;").ok
    exported = store.exportSince(owners, window, spool, 3700)
    checkpoint exported.detail
    check exported.ok
    check personRuns(exported.artifacts, consentPerson) == ""
    # The executions under an erased run cannot be read: refused for that
    # reason, before anything is copied.
    check runSqlite(store.path,
      "alter table executions rename to executions_away;").ok
    exported = store.exportSince(owners, window, spool, 3800)
    checkpoint exported.detail
    check not exported.ok
    check "could not read the executions under an erased run" in
      exported.detail
    check store.fleetStatus().ackedSeq == ackedBefore
    check runSqlite(store.path,
      "alter table executions_away rename to executions;").ok

  test "an export that cannot read the consent intervals refuses, and the cursor stays":
    # FALSIFYING MUTATION: taking the failed read of `fleet_consent` for
    # "nobody consented" exports nothing of p1 and answers ok, so the ack
    # that follows moves the cursor past p1 for good.
    let dir = createTempDir("rqfleet_consent_read_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.setShareConsent(Person, true, 1000).sharing
    # The consent entry itself ships and is acknowledged first, so what is
    # left in the window needs nothing from `fleet_consent` but the decision
    # whether p1 may ship.
    var exported = store.exportSince(owners, 0, dir / "spool", 1100)
    check exported.ok
    check store.ackExport(exported.lastSeq, false, "", 0, 1100) == ""
    check store.write([run("p1", Person, 1200)],
      [execution("p1", hw, Person, 1200)])
    let ackedBefore = store.fleetStatus().ackedSeq
    check runSqlite(store.path,
      "alter table fleet_consent rename to fleet_consent_away;").ok
    exported = store.exportSince(owners, 0, dir / "spool", 1300)
    checkpoint exported.detail
    check not exported.ok
    check "could not read the consent intervals" in exported.detail
    check exported.artifacts.len == 0
    check store.fleetStatus().ackedSeq == ackedBefore
    # NEGATIVE CONTROL: readable again, p1 ships.
    check runSqlite(store.path,
      "alter table fleet_consent_away rename to fleet_consent;").ok
    exported = store.exportSince(owners, 0, dir / "spool", 1400)
    checkpoint exported.detail
    check exported.ok
    check personRuns(exported.artifacts, consentPerson) == "p1"

  test "an export that cannot read the owner names refuses, and the cursor stays":
    # FALSIFYING MUTATION: taking the failed read of `users` for "nobody
    # listed by name" judges the `ci-*` service a person who never
    # consented, so its run is passed by the cursor and never ships.
    let dir = createTempDir("rqfleet_users_read_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.write([run("s1", Service, 1200)],
      [execution("s1", hw, Service, 1200)])
    let ackedBefore = store.fleetStatus().ackedSeq
    check runSqlite(store.path, "alter table users rename to users_away;").ok
    var exported = store.exportSince(owners, 0, dir / "spool", 1300)
    checkpoint exported.detail
    check not exported.ok
    check "could not read the owner names" in exported.detail
    check exported.artifacts.len == 0
    check store.fleetStatus().ackedSeq == ackedBefore
    # NEGATIVE CONTROL: readable again, the service's run ships.
    check runSqlite(store.path, "alter table users_away rename to users;").ok
    exported = store.exportSince(owners, 0, dir / "spool", 1400)
    checkpoint exported.detail
    check exported.ok
    check personRuns(exported.artifacts, consentService) == "s1"

  test "pruned counters that cannot be read are unknown, not zero, and no export runs":
    # FALSIFYING MUTATION: taking the failed read of
    # `fleet_unshipped_pruned` for no counters reports zero pruned rows and
    # lets the export run.
    let dir = createTempDir("rqfleet_pruned_read_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.write([run("s1", Service, 1200)],
      [execution("s1", hw, Service, 1200)])
    check runSqlite(store.path, "alter table fleet_unshipped_pruned rename " &
      "to fleet_unshipped_pruned_away;").ok
    let status = store.fleetStatus()
    check status.ok
    checkpoint status.unshippedPrunedFailure
    check status.unshippedPrunedFailure.len > 0
    check status.unshippedPruned.len == 0
    let exported = store.exportSince(owners, 0, dir / "spool", 1300)
    checkpoint exported.detail
    check not exported.ok
    check "could not read the unshipped-pruned counters" in exported.detail
    check runSqlite(store.path, "alter table fleet_unshipped_pruned_away " &
      "rename to fleet_unshipped_pruned;").ok
    check store.fleetStatus().unshippedPrunedFailure == ""

  test "consent and erasure travel in the owner's artifact, and backfill":
    let dir = createTempDir("rqfleet_share_ship_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.setShareConsent(Person, true, 1000).sharing
    # The open interval travels in the person artifact, with no event row.
    var exported = store.exportSince(owners, 0, dir / "spool", 1100)
    check exported.ok
    checkpoint exported.detail
    check exported.artifacts.len == 1
    if exported.artifacts.len == 1:
      let p = exported.artifacts[0].path
      check exported.artifacts[0].consentClass == consentPerson
      check scalar(p, "select owner_uid || ':' || opened_at_unix_millis || " &
        "':' || coalesce(closed_at_unix_millis, '-') from fleet_consent;") ==
        $Person & ":1000:-"
      check scalar(p, "select count(*) from fleet_erasure;") == "0"
    check store.ackExport(exported.lastSeq, false, "", 0, 1200) == ""
    # Off: the closed interval and the erasure travel next, and the erasure
    # is pending until the hub acknowledges it.
    check store.write([run("q1", Person, 1500)],
      [execution("q1", hw, Person, 1500)])
    var state = store.setShareConsent(Person, false, 2000)
    check state.erasurePending
    exported = store.exportSince(owners, 0, dir / "spool", 2100)
    check exported.ok
    check exported.artifacts.len == 1
    if exported.artifacts.len == 1:
      let p = exported.artifacts[0].path
      check scalar(p, "select owner_uid || ':' || closed_at_unix_millis " &
        "from fleet_consent;") == $Person & ":2000"
      check scalar(p, "select owner_uid || ':' || " &
        "erased_before_unix_millis from fleet_erasure;") == $Person & ":2000"
      # The erased row itself does not travel.
      check scalar(p, "select count(*) from executions;") == "0"
    check store.shareState(Person).erasurePending
    check store.ackExport(exported.lastSeq, false, "", 0, 2200) == ""
    check not store.shareState(Person).erasurePending
    # A listed owner's erasure travels in the service artifact.
    check runSqlite(store.path, "insert into fleet_erasure values (" &
      $Service & ", 3000, 3000);").ok
    exported = store.exportSince(owners, 0, dir / "spool", 3100)
    check exported.ok
    check exported.artifacts.len == 1
    if exported.artifacts.len == 1:
      check exported.artifacts[0].consentClass == consentService
      check scalar(exported.artifacts[0].path, "select owner_uid from " &
        "fleet_erasure;") == $Service
    check store.ackExport(exported.lastSeq, false, "", 0, 3200) == ""
    # A backfill journals every consent and erasure row again, so a hub
    # that lost them gets them back.
    let before = scalar(store.path, "select count(*) from ship_journal " &
      "where table_name in ('fleet_consent', 'fleet_erasure') and seq > " &
      $exported.lastSeq & ";")
    check before == "0"
    check store.backfillJournal(0).ok
    check scalar(store.path, "select count(*) from ship_journal where " &
      "table_name in ('fleet_consent', 'fleet_erasure') and seq > " &
      $exported.lastSeq & ";") == "3"

  test "an erasure recorded while the journal is off travels once it is on":
    let dir = createTempDir("rqfleet_share_off_journal_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, _) = setup(dir)
    check store.setJournalHost("")
    check store.setShareConsent(Person, true, 1000).sharing
    let state = store.setShareConsent(Person, false, 2000)
    check state.ok
    check state.erasurePending
    check scalar(store.path, "select count(*) from ship_journal;") == "0"
    # On: the interval and the erasure are journaled, and the export carries
    # them in the person artifact.
    check store.setJournalHost(Host)
    check scalar(store.path, "select group_concat(table_name, ',') from " &
      "(select table_name from ship_journal order by seq);") ==
      "fleet_consent,fleet_erasure"
    let exported = store.exportSince(owners, 0, dir / "spool", 2100)
    check exported.ok
    check exported.artifacts.len == 1
    if exported.artifacts.len == 1:
      check scalar(exported.artifacts[0].path, "select owner_uid from " &
        "fleet_erasure;") == $Person
    check store.shareState(Person).erasurePending
    check store.ackExport(exported.lastSeq, false, "", 0, 2200) == ""
    check not store.shareState(Person).erasurePending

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
      # The service class ships under `ci`, a person under `default`.
      check artifact.policy == (if artifact.consentClass == consentService:
        rpCi else: rpDefault)
      check scalar(artifact.path, "select value from export_manifest " &
        "where key = 'policy';") == $artifact.policy
      let p = artifact.path
      # No code travels, and no daemon-owned table but the two whose rows
      # the hub keeps (consent and erasure, schema 17).
      check scalar(p, "select count(*) from sqlite_master where type = " &
        "'trigger';") == "0"
      check scalar(p, "select count(*) from sqlite_master where name in " &
        "('ship_journal', 'fleet_shipping', 'fleet_unshipped_pruned', " &
        "'store_metadata');") == "0"
      check scalar(p, "select count(*) from sqlite_master where name in " &
        "('fleet_consent', 'fleet_erasure');") == "2"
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
      # `default` redacted the task's name; `ci` keeps it for the fleet's
      # dashboards.
      if artifact.consentClass == consentPerson:
        check "[redacted:task:" in scalar(p, "select name from tasks;")
      else:
        check "[redacted:" notin scalar(p, "select name from tasks;")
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

  test "an export's counters are decided before its write, and carry the earlier counts":
    # FALSIFYING MUTATION: the counters as this export counted them only,
    # without those read at its start: the answer says 1, not 6, and
    # disagrees with what the write left.
    let dir = createTempDir("rqfleet_pruned_totals_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.write([run("a", Service, 1000)],
      [execution("a", hw, Service, 1000)])
    # Five rows were counted by earlier exports; this export's one is added.
    check runSqlite(store.path, "insert into fleet_unshipped_pruned " &
      "(table_name, row_count) values ('executions', 5);").ok
    check runSqlite(store.path, "pragma foreign_keys = off;\ndelete from " &
      "executions;").ok
    let exported = store.exportSince(owners, 0, dir / "spool", 2000)
    checkpoint exported.detail
    check exported.ok
    check exported.unshippedPruned == @[("executions", 6'i64)]
    # The answer is what the write left.
    check store.fleetStatus().unshippedPruned == exported.unshippedPruned

  test "a counter row that cannot be parsed is counted, not read as 0":
    # FALSIFYING MUTATION: such a row read as a count of 0 (as before): it
    # appears in the counters as 0 and the unparsed count stays 0.
    let dir = createTempDir("rqfleet_pruned_unparsed_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, _) = setup(dir)
    check store.setJournalHost(Host)
    # The column is declared integer, but SQLite keeps a text that is not a
    # number as text.
    check runSqlite(store.path, "insert into fleet_unshipped_pruned " &
      "(table_name, row_count) values ('executions', 3), ('runs', 'x');").ok
    let status = store.fleetStatus()
    check status.ok
    check status.unshippedPrunedFailure == ""
    check status.unshippedPrunedUnparsed == 1
    check status.unshippedPruned == @[("executions", 3'i64)]
    # The export says so too, and still runs on the counters it could read.
    let exported = store.exportSince(owners, 0, dir / "spool", 2000)
    checkpoint exported.detail
    check exported.ok
    check exported.unshippedPrunedUnparsed == 1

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
      "'fleet_erasure', 'fleet_unshipped_pruned') or name like " &
      "'%__fleet_journal';") == "0"

  test "an export leaves no pooled connection open on what it built":
    let dir = createTempDir("rqfleet_pool_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.runStatement("insert into fleet_consent values (" &
      $Person & ", 0, null);")
    check store.write([run("svc", Service, 1000), run("p", Person, 1000)],
      [execution("svc", hw, Service, 1000),
       execution("p", hw, Person, 1000)])
    let exported = store.exportSince(owners, 0, dir / "spool", 2000)
    check exported.ok
    checkpoint exported.detail
    # Both classes, so both policies: `ci` (the service class) is the one
    # whose redaction reads the copy's extension registry.
    check exported.artifacts.len == 2
    for artifact in exported.artifacts:
      checkpoint $artifact.consentClass
      check pooledConnectionCount(artifact.path & ".partial") == 0
      check pooledConnectionCount(artifact.path) == 0
    # A full export under `ci` goes through the same redaction pass.
    let copy = dir / "export-ci.sqlite"
    check exportObservationStore(store.path, copy, rpCi).outcome ==
      xoExported
    check pooledConnectionCount(copy) == 0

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

  test "a parent run of another owner travels without that owner's name":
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
      # The run must name a users row, so the stranger's travels, with no
      # name: nothing but the owner id the run already holds.
      check scalar(p, "select count(*) from users where owner_uid = " &
        $Stranger & " and name is null;") == "1"
      check "bob" notin readFile(p)
      check scalar(p, "select count(*) from users where owner_uid = " &
        $Service & " and name is not null;") == "1"

suite "backfill":
  test "this host's rows since a date are journaled, parents first, and ship by consent":
    let dir = createTempDir("rqfleet_backfill_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.declareExtension(probeDeclaration()) == eoCreated
    check store.ensureExtensionJournalTriggers()
    # History from before shipping was turned on: nothing journals it.
    var svc = execution("svc", hw, Service, 1000, profile = true)
    svc.memoryProfileIntervalMillis = 1000
    svc.memoryProfileSamples = @[10'u16, 20'u16]
    # `straddle` started before the date and its execution after it: the
    # execution is journaled, the run is not (the export copies it as the
    # execution's parent).
    check store.write(
      [run("old", Service, 500), run("svc", Service, 1000),
       run("early", Person, 1000), run("other", Stranger, 1000),
       run("straddle", Service, 700)],
      [execution("old", hw, Service, 500), svc,
       execution("early", hw, Person, 1000),
       execution("other", hw, Stranger, 1000),
       execution("straddle", hw, Service, 900),
       # Before the date, in a run that is backfilled: not journaled.
        execution("straddle", hw, Service, 750)])
    check appendStatementsAt(store.path,
      [runEndInsertStatement(Host, "straddle", 950, 0)]).ok
    check appendStatementsAt(store.path,
      [runEndInsertStatement(Host, "svc", 1100, 0)]).ok
    check store.insertExtensionRow(probeDeclaration(), ExtensionRow(
      hostId: Host, executionId: svc.executionId,
      columns: @["outcome", "note", "wall_millis"],
      values: @[extText("pass"), extText("n"), extInt(5)])) == ewWritten
    # Another host's rows, merged in, in every journaled table: that host
    # ships its own.
    check runSqlite(store.path, "pragma foreign_keys = off;\n" &
      "insert into hosts values ('other-host', 1, '');\n" &
      "insert into runs (run_id, host_id, tool, tool_version, " &
      "invocation_kind, started_at_unix_millis, capture_completeness) " &
      "values ('foreign', 'other-host', 't', '1', 'k', 2000, 'complete');").ok
    var foreign = execution("foreign", hw, Service, 2000, profile = true)
    foreign.hostId = "other-host"
    foreign.hardwareId = none(string)
    check appendStatementsAt(store.path, [executionInsertStatement(foreign),
      runEndInsertStatement("other-host", "foreign", 2100, 0)]).ok
    # The other host also has a run named like one of this host's, with an
    # execution and a profile after the date: a backfill reaching rows by
    # run id must still take only this host's.
    check runSqlite(store.path, "pragma foreign_keys = off;\n" &
      "insert into runs (run_id, host_id, tool, tool_version, " &
      "invocation_kind, started_at_unix_millis, capture_completeness) " &
      "values ('svc', 'other-host', 't', '1', 'k', 2000, 'complete');").ok
    var namesake = execution("svc", hw, Service, 2000, profile = true)
    namesake.hostId = "other-host"
    namesake.hardwareId = none(string)
    check appendStatementsAt(store.path,
      [executionInsertStatement(namesake)]).ok
    # Both of the other host's executions carry a profile.
    check scalar(store.path, "select count(*) from execution_cpu_profiles " &
      "where host_id = 'other-host';") == "2"

    # Refused while the journal is off: there is no host to backfill for.
    check not store.backfillJournal(800).ok
    check scalar(store.path, "select count(*) from ship_journal;") == "0"

    check store.setJournalHost(Host)
    # The person consents from 5000, after their run.
    check store.runStatement("insert into fleet_consent values (" &
      $Person & ", 5000, null);")
    # One execution per batch, so every run is a batch of its own.
    let filled = store.backfillJournal(800, batchExecutions = 1)
    check filled.ok
    checkpoint filled.detail
    # Every row of this host started at or after 800, in every journaled
    # table (3 runs, 1 run end, 4 executions, a cpu and a memory profile,
    # an extension row), and nothing of another host or from before: not
    # `straddle`'s run nor its end record. And every consent record, whatever
    # its time (the person's one interval): a hub that lost it gets it back.
    check filled.entries == 12
    check scalar(store.path, "select group_concat(table_name, ',') from " &
      "ship_journal j join executions e on e.execution_id = j.row_id " &
      "and e.host_id = j.host_id where e.run_id = 'straddle';") ==
      "executions"
    check scalar(store.path, "select count(*) from ship_journal where " &
      "row_id = 'straddle';") == "0"
    check scalar(store.path, "select group_concat(table_name, ',') from " &
      "(select distinct table_name from ship_journal order by " &
      "table_name);") == "execution_cpu_profiles," &
      "execution_memory_profiles,executions," &
      extensionTableName("fleetx_probe") & ",fleet_consent,run_ends,runs"
    check scalar(store.path, "select count(*) from ship_journal where " &
      "host_id <> " & encodeText(Host) & " or started_at_unix_millis < " &
      "800;") == "0"
    check scalar(store.path, "select count(*) from ship_journal where " &
      "row_id in ('old', 'foreign') or row_id = " &
      encodeText(foreign.executionId) & ";") == "0"
    check filled.oldestStartedAtUnixMillis == some(500'i64)
    # Parents before children, across windows: each run before its end and
    # its executions, each execution before its profiles and extension row.
    check scalar(store.path, "select count(*) from ship_journal c join " &
      "executions e on e.host_id = c.host_id and e.execution_id = " &
      "c.row_id join ship_journal p on p.table_name = 'runs' and " &
      "p.row_id = e.run_id where c.table_name = 'executions' and " &
      "p.seq > c.seq;") == "0"
    check scalar(store.path, "select count(*) from ship_journal c join " &
      "ship_journal p on p.row_id = c.row_id and p.table_name = 'runs' " &
      "where c.table_name = 'run_ends' and p.seq > c.seq;") == "0"
    check scalar(store.path, "select count(*) from ship_journal c join " &
      "ship_journal p on p.row_id = c.row_id and p.table_name = " &
      "'executions' where c.table_name not in ('runs', 'run_ends', " &
      "'executions') and p.seq > c.seq;") == "0"

    # The ordinary export ships them under the ordinary consent rule: the
    # listed account whatever its rows' start, the person only inside an
    # interval (their run started before it), the stranger never.
    let exported = store.exportSince(owners, 0, dir / "spool", 7000)
    check exported.ok
    checkpoint exported.detail
    var shipped: seq[string] = @[]
    for artifact in exported.artifacts:
      for runId in scalar(artifact.path,
          "select run_id from executions;").splitLines():
        if runId.len > 0:
          shipped.add(runId)
    # `straddle`'s execution ships too, with its run copied as its parent.
    check shipped.len == 2
    check shipped.toHashSet == ["straddle", "svc"].toHashSet

    # Shipping turned off again: refused, and nothing more is appended.
    let before = scalar(store.path, "select count(*) from ship_journal;")
    check store.setJournalHost("")
    check not store.backfillJournal(0).ok
    check scalar(store.path, "select count(*) from ship_journal;") == before

  test "the batch bound changes the transactions, not the entries":
    let dir = createTempDir("rqfleet_backfill_windows_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    var runs: seq[RunRow] = @[]
    var executions: seq[ExecutionRow] = @[]
    for i in 0 ..< 7:
      # Two share a millisecond, which no batch boundary depends on.
      let at = 1000'i64 + int64(i div 2) * 10
      runs.add(run("w" & $i, Service, at))
      executions.add(execution("w" & $i, hw, Service, at))
    check store.write(runs, executions)
    check store.setJournalHost(Host)
    const sorted = "select group_concat(e, ',') from (select table_name " &
      "|| ':' || row_id as e from ship_journal order by e);"
    let whole = store.backfillJournal(0)
    check whole.ok
    check whole.entries == 14 # 7 runs and 7 executions
    let wholeEntries = scalar(store.path, sorted)
    check store.runStatement("delete from ship_journal;")
    # One run per batch.
    let windowed = store.backfillJournal(0, batchExecutions = 1,
      batchRuns = 1)
    check windowed.ok
    # The same entries, each exactly once.
    check windowed.entries == whole.entries
    check scalar(store.path, sorted) == wholeEntries

suite "deferral while leased":
  test "a live lease defers for a day, then ships, counted; an ack clears it":
    let dir = createTempDir("rqfleet_defer_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    # Something pending, so there is something to defer.
    check store.write([run("p1", Service, 500)],
      [execution("p1", hw, Service, 500)])
    var decision = fdDefer
    # No lease: ship, and nothing is recorded.
    check store.deferExport(false, 1000, decision) == ""
    check decision == fdShip
    check store.fleetStatus().deferringSinceUnixMillis.isNone
    # A live lease: deferred from now.
    check store.deferExport(true, 1000, decision) == ""
    check decision == fdDefer
    check store.fleetStatus().deferringSinceUnixMillis == some(1000'i64)
    # Still live within the day: still deferred, from the same start.
    check store.deferExport(true, 1000 + maxDeferralMillis - 1,
      decision) == ""
    check decision == fdDefer
    check store.fleetStatus().deferringSinceUnixMillis == some(1000'i64)
    check store.fleetStatus().forcedAfterDeferral == 0
    # A day of deferral: ship anyway, counted each time.
    check store.deferExport(true, 1000 + maxDeferralMillis, decision) == ""
    check decision == fdShipForced
    check store.fleetStatus().forcedAfterDeferral == 1
    check store.deferExport(true, 2000 + maxDeferralMillis, decision) == ""
    check decision == fdShipForced
    check store.fleetStatus().forcedAfterDeferral == 2
    # A failed attempt keeps the deferral; a successful ack clears it, and
    # the count stays.
    check store.ackExport(0, true, "hub down", 0, 3000) == ""
    check store.fleetStatus().deferringSinceUnixMillis == some(1000'i64)
    let shipped = store.exportSince(owners, 0, dir / "spool", 3001)
    require shipped.ok
    require shipped.lastSeq > 0
    check store.ackExport(shipped.lastSeq, false, "", 0, 3001) == ""
    let after = store.fleetStatus()
    check after.deferringSinceUnixMillis.isNone
    check after.forcedAfterDeferral == 2
    # The next live lease starts a new deferral from its own time.
    check store.write([run("p2", Service, 4000)],
      [execution("p2", hw, Service, 4000)])
    check store.deferExport(true, 5000, decision) == ""
    check decision == fdDefer
    check store.fleetStatus().deferringSinceUnixMillis == some(5000'i64)
    # An export with no lease live ends it: a later lease is not forced by
    # a start that no longer describes anything.
    check store.deferExport(false, 6000, decision) == ""
    check decision == fdShip
    check store.fleetStatus().deferringSinceUnixMillis.isNone

  test "with nothing pending a live lease neither defers nor forces":
    # An always-leased host whose backlog is drained: there is nothing to
    # defer, so the export is an ordinary one, uncounted, and it ends any
    # deferral; rows written later start a deferral of their own, from
    # their own time, rather than shipping at once under a day-old start.
    let dir = createTempDir("rqfleet_defer_empty_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    var decision = fdDefer
    check store.deferExport(true, 1000, decision) == ""
    check decision == fdShip
    check store.fleetStatus().deferringSinceUnixMillis.isNone
    check store.write([run("e1", Service, 1500)],
      [execution("e1", hw, Service, 1500)])
    check store.deferExport(true, 2000, decision) == ""
    check decision == fdDefer
    check store.deferExport(true, 2000 + maxDeferralMillis, decision) == ""
    check decision == fdShipForced
    check store.fleetStatus().forcedAfterDeferral == 1
    let all = store.exportSince(owners, 0, dir / "spool", 3000)
    require all.ok
    require not all.remaining
    # Acknowledged by a failed attempt only, so the start is still there:
    # the drained backlog alone ends it, at the next export.
    check store.ackExport(0, true, "hub down", 0, 3001) == ""
    check store.ackExport(all.lastSeq, false, "", 0, 3002) == ""
    check store.fleetStatus().backlog == 0
    for at in [4000'i64, 5000 + maxDeferralMillis, 6000 + 2 *
        maxDeferralMillis]:
      check store.deferExport(true, at, decision) == ""
      check decision == fdShip
    let drained = store.fleetStatus()
    check drained.deferringSinceUnixMillis.isNone
    check drained.forcedAfterDeferral == 1
    # A deferral whose backlog drained some other way (here: the start set
    # while rows were pending, then everything acknowledged in one go) is
    # ended by the next export rather than forcing anything.
    check store.write([run("e2", Service, 7000)],
      [execution("e2", hw, Service, 7000)])
    check store.deferExport(true, 8000, decision) == ""
    check decision == fdDefer
    let late = store.exportSince(owners, 0, dir / "spool", 8001)
    require late.ok
    check store.runStatement("update fleet_shipping set acked_seq = " &
      $late.lastSeq & " where id = 1;")
    check store.fleetStatus().deferringSinceUnixMillis == some(8000'i64)
    check store.deferExport(true, 9000 + maxDeferralMillis, decision) == ""
    check decision == fdShip
    check store.fleetStatus().deferringSinceUnixMillis.isNone
    check store.fleetStatus().forcedAfterDeferral == 1

  test "an ack clears the deferral only when nothing is left pending":
    let dir = createTempDir("rqfleet_defer_drain_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let (store, hw) = setup(dir)
    check store.setJournalHost(Host)
    check store.write([run("d1", Service, 1000)],
      [execution("d1", hw, Service, 1000)])
    var decision = fdShip
    check store.deferExport(true, 1000, decision) == ""
    check decision == fdDefer
    # A day later, forced: one small batch is exported and acknowledged
    # while entries remain, and the deferral stays, so the rest is forced
    # too rather than waiting another day.
    check store.deferExport(true, 1000 + maxDeferralMillis, decision) == ""
    check decision == fdShipForced
    let partial = store.exportSince(owners, 1, dir / "spool", 2000)
    check partial.ok
    check partial.remaining
    check store.ackExport(partial.lastSeq, false, "", 0, 2001) == ""
    check store.fleetStatus().deferringSinceUnixMillis == some(1000'i64)
    let rest = store.exportSince(owners, 0, dir / "spool", 2002)
    check rest.ok
    check not rest.remaining
    check store.ackExport(rest.lastSeq, false, "", 0, 2003) == ""
    check store.fleetStatus().deferringSinceUnixMillis.isNone
