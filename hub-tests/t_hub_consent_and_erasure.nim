## Consent and erasure at the fleet hub, end to end from a real store's
## exports (docs/database.md, "Shipping to the fleet store"): the host's
## `share on|off` and the operator's `owners forget`.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Consent is never retroactive, and an erasure removes the owner's rows.
##   A person opts in, ships, opts out; the erasure the host sends removes
##   that owner's runs, executions, profiles and `key_daily` rows from the
##   hub, records a tombstone and the closed interval, and leaves the other
##   owner's rows alone. Mutations: the erasure not applied at the hub; the
##   rollup not erased; the delete not limited to the owner.
## * A run's executions go with it, whoever owns them: a service account's
##   execution in the person's session is erased with the person's run, and
##   neither returns when the service artifact that carried them is sent
##   again. Mutation: the hub keeping a covered run another owner's
##   execution names.
## * Every rollup day an erased execution counts in follows: the service
##   account's day that counted its execution in the person's session, and
##   the person's own next day, which an execution of that session started
##   after midnight counted. After the erasure, and after one that splits a
##   day, every `key_daily` key matches the raw rows (`rollupDrift` finds
##   none). Mutations: those days not recomputed; the owner's own days left
##   out of them.
## * A crash between an erasure's rollup delete and its recompute leaves
##   no day short: the erasure applied after one (every affected day's rows
##   gone, none recomputed, as a crash leaves them) and the erasure applied
##   again after one at its own step both leave the days whole. Mutation:
##   either recompute made only when its delete found rows.
## * A row erased once never comes back: the person's first artifact sent
##   again is accepted, inserts none of their rows, and counts them as
##   erased on arrival. Mutation: the ingest's tombstone filter removed.
## * The erasure's own day in `key_daily` is recomputed, not dropped: a
##   tombstone between two of an owner's runs on one UTC day leaves that
##   day's rollup holding exactly the later run's executions. Mutation: the
##   recompute removed (the day's rollup is then empty).
## * `owners forget` erases a listed service account's rows from the hub by
##   its owner id, with a tombstone whose source is the operator, and is
##   recorded in `ingest_batches` with what it removed. Mutation: the
##   forget not erasing `key_daily`.
##
## NO MOCKS: the host library writes and exports the store; a real
## ClickHouse server.

import std/[options, os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import runquota_observation_store
import support/[artifacts, clickhouse_fixture, hub_fixture]

const
  DriftNow = 2 * 86_400_000'i64
    ## A clock on 1970-01-03: the drift window covers the test's two days.
  Host = "host-one"
  Service = 2001'i64
  Person = 3001'i64

proc runRow(id: string; owner, at: int64): RunRow =
  RunRow(runId: id, hostId: Host, tool: "tool", toolVersion: "1",
    invocationKind: "test", startedAtUnixMillis: at,
    captureCompleteness: ccComplete, project: some("project"),
    ownerUid: some(owner))

proc execRow(runId, hw: string; owner, at: int64; e: int): ExecutionRow =
  result = ExecutionRow(executionId: runId & "-exec-" & $e, hostId: Host,
    hardwareId: some(hw), runId: runId, commandStatsId: "key-" & $e,
    startedAtUnixMillis: at + int64(e), finishedAtUnixMillis: at + 100,
    durationMillis: 100, termination: tExited, attempt: 1,
    peakRssBytes: 1000, maxProcesses: 1, captureCompleteness: ccComplete,
    ownerUid: some(owner),
    task: some(TaskIdentity(canonicalRemote: "github.com/o/repo",
      kind: "test", name: "suite/case-" & $e)))
  if e == 0:
    result.cpuProfileIntervalMillis = 1000
    result.cpuProfileSamples = @[100'u16, 200'u16]

proc write(store: ObservationStore; hw: string;
           rows: openArray[(string, int64, int64)]) =
  var statements: seq[string] = @[]
  for (id, owner, at) in rows:
    statements.add(runInsertStatement(runRow(id, owner, at)))
    for e in 0 ..< 2:
      statements.add(executionInsertStatement(execRow(id, hw, owner, at, e)))
  let written = appendStatementsAt(store.path, statements)
  doAssert written.ok, written.error

proc ownerRows(db: ClickHouse; table: string; owner: int64): string =
  db.execute("SELECT count() FROM " & table & " WHERE owner_uid = " &
    $owner).strip()

proc profilesOf(db: ClickHouse; owner: int64): string =
  db.execute("SELECT count() FROM execution_cpu_profiles WHERE " &
    "execution_id IN (SELECT execution_id FROM executions WHERE " &
    "owner_uid = " & $owner & ")").strip()

suite "consent and erasure at the hub":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_erasure_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  test "share off erases at the hub, a resend stays erased, forget erases":
    let (db, one, _) = freshHub(ch.client)
    let owners = FleetOwners(shareOwners: @["ci-runner-*"])
    let store = openObservationStore(dir / "store.sqlite")
    require store.captureEnabled
    require store.ensureHostRow(Host, "boot")
    let hw = store.ensureHostHardware(Host, hardware())
    require store.recordUser(Service, pkUid, $Service, some("ci-runner-1"), 1)
    require store.recordUser(Person, pkUid, $Person, some("alice"), 1)
    require store.setJournalHost(Host)
    require store.setShareConsent(Person, true, 500).sharing
    store.write(hw, [("svc-1", Service, 1500'i64), ("p-1", Person, 1000'i64),
                     ("p-2", Person, 2000'i64), ("svc-2", Service, 5000'i64)])
    # A person's session with one service account's execution in it.
    let mixed = appendStatementsAt(store.path, [
      runInsertStatement(runRow("p-mixed", Person, 1200)),
      executionInsertStatement(execRow("p-mixed", hw, Service, 1200, 1)),
      # And the person's own step, after midnight: a day past the erasure's.
      executionInsertStatement(execRow("p-mixed", hw, Person, 86_400_500,
        3))])
    require mixed.ok
    var exported = store.exportSince(owners, 0, dir / "spool", 2500)
    require exported.ok
    require exported.artifacts.len == 2
    var personArtifact = ""
    var serviceArtifact = ""
    for artifact in exported.artifacts:
      # Kept aside: each is sent again after the erasure.
      if artifact.consentClass == consentPerson:
        personArtifact = dir / "person-first.sqlite"
        copyFile(artifact.path, personArtifact)
      else:
        serviceArtifact = dir / "service-first.sqlite"
        copyFile(artifact.path, serviceArtifact)
      let ingested = db.ingest(one, artifact.path, dir)
      checkpoint $artifact.consentClass & ": " & ingested.detail
      check ingested.refusal == ""
    check store.ackExport(exported.lastSeq, false, "", 0, 2600) == ""
    # Anti-vacuity: the person's rows are there, rollup included.
    check db.ownerRows("executions", Person) == "5"
    check db.profilesOf(Person) == "2"
    check db.ownerRows("key_daily", Person) != "0"
    check db.ownerRows("executions", Service) == "5"
    check db.ownerRows("runs", Person) == "3"
    check db.execute("SELECT count() FROM owner_consent FINAL WHERE " &
      "owner_uid = " & $Person & " AND closed_at_unix_millis IS NULL").
      strip() == "1"

    # Off: the erasure travels and is applied.
    check store.setShareConsent(Person, false, 3000).erasurePending
    exported = store.exportSince(owners, 0, dir / "spool", 3100)
    require exported.ok
    require exported.artifacts.len == 1
    check db.ingest(one, exported.artifacts[0].path, dir).refusal == ""
    check db.ownerRows("executions", Person) == "0"
    check db.ownerRows("runs", Person) == "0"
    check db.profilesOf(Person) == "0"
    check db.ownerRows("key_daily", Person) == "0"
    # The other owner's rows are untouched, rollup included, but for its
    # execution in the person's session, which went with that run.
    check db.ownerRows("executions", Service) == "4"
    check db.ownerRows("runs", Service) == "2"
    check db.execute("SELECT count() FROM executions WHERE run_id = " &
      "'p-mixed'").strip() == "0"
    check db.ownerRows("key_daily", Service) != "0"
    # Its rollup no longer counts the execution erased with the person's
    # run: nothing differs from the raw rows.
    check db.rollupDrift(DriftNow) == 0
    check db.execute("SELECT closed_at_unix_millis FROM owner_consent " &
      "FINAL WHERE owner_uid = " & $Person).strip() == "3000"
    check db.execute("SELECT source || ':' || toString(" &
      "erased_before_unix_millis) FROM owner_erasure FINAL WHERE " &
      "owner_uid = " & $Person).strip() == "host:3000"

    # The first artifact again: accepted, none of the person's rows return,
    # and they are counted as erased on arrival.
    let resent = db.ingest(one, personArtifact, dir)
    check resent.refusal == ""
    check db.ownerRows("executions", Person) == "0"
    check db.ownerRows("runs", Person) == "0"
    # And the service artifact again: the person's run does not come back
    # as its execution's parent, nor does that execution.
    check db.ingest(one, serviceArtifact, dir).refusal == ""
    check db.ownerRows("runs", Person) == "0"
    check db.execute("SELECT count() FROM executions WHERE run_id = " &
      "'p-mixed'").strip() == "0"
    check db.ownerRows("executions", Service) == "4"
    check db.execute("SELECT max(rows_erased_on_arrival['executions']) " &
      "FROM ingest_batches").strip() == "5"
    # The erasure itself recorded what it removed: the person's five
    # executions and the service account's one in the person's session.
    check db.execute("SELECT max(rows_erased['executions']) FROM " &
      "ingest_batches").strip() == "6"

    # A tombstone between the service account's two runs, on one UTC day:
    # the earlier run goes, and the day's rollup is recomputed from what
    # remains, the later run's two executions.
    let between = db.recordTombstone(Host, Service, 3000, 3000, "host", Now)
    check db.eraseStored(between).len > 0
    # A crash in a later attempt, after the executions went and the day's
    # rollup rows were deleted, before the day was recomputed; the host
    # sends the artifact again and the erasure is applied again.
    discard db.execute("DELETE FROM key_daily WHERE owner_uid = " &
      $Service, [("lightweight_deletes_sync", "2")])
    discard db.eraseStored(between)
    check db.ownerRows("executions", Service) == "2"
    check db.ownerRows("runs", Service) == "1"
    check db.execute("SELECT sum(sample_count) FROM key_daily WHERE " &
      "owner_uid = " & $Service).strip() == "2"
    check db.rollupDrift(DriftNow) == 0

    # The operator erases a listed service account the host keeps shipping.
    let forgot = db.forgetOwner("one", Service, Now)
    check forgot.ok
    checkpoint forgot.detail
    check db.ownerRows("executions", Service) == "0"
    check db.ownerRows("runs", Service) == "0"
    check db.ownerRows("key_daily", Service) == "0"
    # Two tombstones of this owner now: the one between its runs and the
    # operator's.
    check db.execute("SELECT count() FROM owner_erasure FINAL WHERE " &
      "owner_uid = " & $Service & " AND source = 'operator'").strip() == "1"
    # Recorded where every erasure is, with what it removed.
    check db.execute("SELECT rows_erased['executions'] FROM " &
      "ingest_batches WHERE outcome = 'erased-by-operator'").strip() == "2"
    # An unknown fleet name is refused, and erases nothing.
    check not db.forgetOwner("no-such-host", Service, Now).ok

  test "a crash between an erasure's rollup delete and its recompute":
    let (db, one, _) = freshHub(ch.client)
    let owners = FleetOwners(shareOwners: @["ci-runner-*"])
    let store = openObservationStore(dir / "store.sqlite")
    require store.captureEnabled
    require store.ensureHostRow(Host, "boot")
    let hw = store.ensureHostHardware(Host, hardware())
    require store.recordUser(Service, pkUid, $Service, some("ci-runner-1"), 1)
    require store.recordUser(Person, pkUid, $Person, some("alice"), 1)
    require store.setJournalHost(Host)
    require store.setShareConsent(Person, true, 500).sharing
    store.write(hw, [("svc-1", Service, 1500'i64), ("p-1", Person, 1000'i64)])
    require appendStatementsAt(store.path, [
      runInsertStatement(runRow("p-mixed", Person, 1200)),
      executionInsertStatement(execRow("p-mixed", hw, Service, 1200, 1))]).ok
    var exported = store.exportSince(owners, 0, dir / "spool", 2500)
    require exported.ok
    for artifact in exported.artifacts:
      check db.ingest(one, artifact.path, dir).refusal == ""
    check store.ackExport(exported.lastSeq, false, "", 0, 2600) == ""
    check db.rollupDrift(DriftNow) == 0
    # An earlier attempt at the erasure below deleted every day's rollup
    # rows it would recompute, then stopped.
    discard db.execute("DELETE FROM key_daily WHERE 1",
      [("lightweight_deletes_sync", "2")])
    check store.setShareConsent(Person, false, 3000).erasurePending
    exported = store.exportSince(owners, 0, dir / "spool", 3100)
    require exported.ok
    require exported.artifacts.len == 1
    check db.ingest(one, exported.artifacts[0].path, dir).refusal == ""
    # The service account's day is whole again; nothing differs.
    check db.ownerRows("key_daily", Service) != "0"
    check db.ownerRows("key_daily", Person) == "0"
    check db.rollupDrift(DriftNow) == 0
