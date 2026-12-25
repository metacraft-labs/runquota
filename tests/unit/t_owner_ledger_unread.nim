## An owner table that cannot be read is not an empty one.
##
## The daemon reads `users` once when it opens the store, to learn which
## principal holds which owner id. These cases make that read FAIL FOR REAL
## -- the table's root page is overwritten in the file, as a damaged disk
## would leave it -- and check what the store and the owner ledger
## (`runquota_daemon/owners`) then do:
##
## * the read says it failed, where an empty table says it worked with no
##   rows (and the old reader, which answers both with nothing, is the
##   control that shows the two used to look alike);
## * while the ledger is unread, a Hello writes no row, a known owner's
##   included, and a principal that collides with a stored one is not
##   refused at its Hello because nothing can tell it apart yet;
## * after a read that works, that principal is refused from then on, the
##   stored principal is unchanged, and a batch with the rows of two real
##   owners commits whole.
##
## WHY AT THE LEDGER AND NOT THROUGH A DAEMON. A collision needs two
## principals on one owner id. For a uid the principal IS the id (the
## `users` check constraint), so on Linux and macOS none can arise, and a
## daemon test process has one uid besides. As in
## `t_observation_store_users`, the colliding principal is therefore handed
## to the ledger directly, with another SID on Alice's id, which is exactly
## what a collision would look like; the store and its damage are real.
##
## FALSIFYING MUTATIONS: seeding the ledger from the failed read as if it
## were an empty table fails the second case (the colliding principal gets
## a row, and its upsert aborts the writer batch); letting a known owner's
## row through while unread fails it too;
## turning the failed read back into an empty one fails the first; refusing a
## second principal at its Hello while unread fails the second (the real
## Alice is refused); retrying before the interval fails it at the exact
## interval check;
## skipping a row that does not decode, as if the rest were the table, fails
## the third.

import std/[options, os, strutils, times, unittest]

import runquota_core/owner_id
import runquota_core/sqlite_inproc
import runquota_ipc
import runquota_observation_store
import runquota_daemon/owners

const
  AliceSid = "S-1-5-21-1111111111-2222222222-3333333333-1001"
  BobSid = "S-1-5-21-1111111111-2222222222-3333333333-1002"
  CarolSid = "S-1-5-21-1111111111-2222222222-3333333333-1003"

proc scratchDir(name: string): string =
  result = getTempDir() / ("rq-unread-" & name & "-" & $getCurrentProcessId() &
    "-" & $int64(epochTime() * 1000.0))
  removeDir(result)
  createDir(result)

proc sidPrincipal(sid: string): OwnerPrincipal =
  OwnerPrincipal(ownerId: ownerIdFromSid(sid), kind: opkSid, principal: sid)

proc scalar(path, sql: string): int64 =
  let outcome = runSqlite(path, sql)
  doAssert outcome.ok, outcome.error
  parseBiggestInt(outcome.output.strip())

proc recordOwner(store: ObservationStore; ledger: var OwnerLedger;
                 sid: string; atUnixMillis: int64) =
  let principal = sidPrincipal(sid)
  let decision = ledger.decide(principal, some(sid), atUnixMillis, true)
  doAssert decision.refusal.len == 0, decision.refusal
  doAssert decision.statement.len > 0
  doAssert store.runStatement(decision.statement), store.lastError
  ledger.confirm(principal, some(sid))

type SavedPage = object
  offset: int64
  bytes: string

proc damageTable(path, table: string): SavedPage =
  ## Overwrites the first bytes of ``table``'s root page IN THE FILE, after a
  ## checkpoint has moved every page out of the write-ahead log, and drops
  ## this process's pooled connections so no cached copy hides the damage.
  ## Returns what was there, for ``restorePage``.
  let checkpoint = runSqlite(path, "pragma wal_checkpoint(TRUNCATE);")
  doAssert checkpoint.ok, checkpoint.error
  let root = scalar(path, "select rootpage from sqlite_master where name = '" &
    table & "';")
  let pageSize = scalar(path, "pragma page_size;")
  closePooledConnections()
  result.offset = (root - 1) * pageSize
  var file = open(path, fmReadWriteExisting)
  defer: file.close()
  file.setFilePos(result.offset)
  result.bytes = newString(16)
  doAssert file.readBuffer(addr result.bytes[0], 16) == 16
  file.setFilePos(result.offset)
  let garbage = repeat('\xFF', 16)
  doAssert file.writeBuffer(unsafeAddr garbage[0], 16) == 16

proc restorePage(path: string; saved: SavedPage) =
  closePooledConnections()
  var file = open(path, fmReadWriteExisting)
  defer: file.close()
  file.setFilePos(saved.offset)
  doAssert file.writeBuffer(unsafeAddr saved.bytes[0], 16) == 16

const FixtureHost = "host-unread"

proc fixtureHardware(): HardwareProfile =
  HardwareProfile(
    cpuModel: "Unread Fixture 4", physicalCores: 4, logicalCores: 4,
    ramBytes: 8_000_000_000'i64, swapBytes: 0, diskClass: dcSsd,
    fsType: "ntfs", arch: "amd64", os: "windows", osVersion: "1",
    kernelVersion: "1", virtualization: "none", cpuShareGroup: "")

proc hostFixture(store: ObservationStore) =
  doAssert store.insertHost(HostRow(hostId: FixtureHost,
    createdAtUnixMillis: 1, lastBootId: "boot")), store.lastError
  doAssert store.ensureHostHardware(FixtureHost, fixtureHardware(), 1) ==
    profileHash(fixtureHardware()), store.lastError
  doAssert store.insertRun(RunRow(runId: "run-unread", hostId: FixtureHost,
    tool: "unread-fixture", toolVersion: "1", invocationKind: "test",
    startedAtUnixMillis: 1, captureCompleteness: ccComplete,
    droppedObservations: 0)), store.lastError

proc execution(id: string; owner: int64): ExecutionRow =
  ExecutionRow(
    executionId: id, hostId: FixtureHost,
    hardwareId: some(profileHash(fixtureHardware())),
    runId: "run-unread", commandStatsId: "key-" & id,
    leaseId: none(int64), startedAtUnixMillis: 5_000,
    finishedAtUnixMillis: 5_100, durationMillis: 100, exitStatus: 0,
    termination: tExited, attempt: 1, retryOf: none(string),
    peakRssBytes: 1_000, cpuUserMillis: none(int64),
    cpuSysMillis: none(int64), maxProcesses: 1, majorPageFaults: 0,
    ioReadBytes: none(int64), ioWriteBytes: none(int64),
    captureCompleteness: ccComplete, droppedObservations: 0,
    ownerUid: some(owner))

suite "owner_ledger_unread":
  test "a failed read of the owner table is not an empty table":
    let dir = scratchDir("read")
    defer:
      closePooledConnections()
      removeDir(dir)
    let empty = openObservationStore(dir / "empty.sqlite3")
    let emptyRead = empty.readUsersChecked()
    check emptyRead.ok
    check emptyRead.rows.len == 0
    let store = openObservationStore(dir / "observations.sqlite3")
    var ledger = initOwnerLedger()
    store.recordOwner(ledger, AliceSid, 1_000)
    check store.readUsersChecked().rows.len == 1
    let saved = damageTable(store.path, "users")
    let failed = store.readUsersChecked()
    # VACUITY GUARD: the damage really broke the read.
    check not failed.ok
    check failed.failure == rfDamaged
    check failed.rows.len == 0
    check store.readFailures >= 1
    check store.lastReadFailure == rfDamaged
    # THE CONTROL: the old reader answers the damaged table and the empty
    # one alike, with nothing.
    check store.readUsers().len == 0
    check empty.readUsers().len == 0
    restorePage(store.path, saved)
    let again = store.readUsersChecked()
    check again.ok
    check again.rows.len == 1
    check store.lastReadFailure == rfNone

  test "a users row that does not decode fails the whole read":
    # A PARTIAL READ IS A FAILED READ. The row is written past the table's
    # check constraints (`ignore_check_constraints`), as a damaged or
    # foreign writer could leave it: a principal kind the reader does not
    # know. The read must fail whole, Alice's good row included.
    let dir = scratchDir("partial")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "observations.sqlite3")
    var ledger = initOwnerLedger()
    store.recordOwner(ledger, AliceSid, 1_000)
    let before = store.readUsersChecked()
    # NEGATIVE CONTROL: the same table reads whole before the bad row.
    check before.ok
    check before.rows.len == 1
    let insert = runSqlite(store.path, "pragma ignore_check_constraints = on; " &
      "insert into users (owner_uid, principal_kind, principal, name, " &
      "first_seen_at_unix_millis, name_updated_at_unix_millis) " &
      "values (7, 'gid', '7', null, 2000, null);")
    doAssert insert.ok, insert.error
    # VACUITY GUARD: the bad row is really in the table.
    check scalar(store.path, "select count(*) from users;") == 2
    let partial = store.readUsersChecked()
    check not partial.ok
    check partial.failure == rfPartial
    check partial.rows.len == 0
    check store.lastReadFailure == rfPartial

  test "while unread nothing is written; after a read a collision is refused and two real owners commit":
    let dir = scratchDir("collide")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "observations.sqlite3")
    var seedLedger = initOwnerLedger()
    store.recordOwner(seedLedger, AliceSid, 1_000)
    let saved = damageTable(store.path, "users")
    let failed = store.readUsersChecked()
    check not failed.ok
    # The daemon at start: a failed read leaves the ledger UNREAD.
    var ledger = initOwnerLedger()
    ledger.markUnread(failed.failure, 2_000)
    check ledger.unread
    check not ledger.mayRecord()
    # A principal claiming Alice's id with Bob's SID, as a collision would.
    let forged = OwnerPrincipal(ownerId: ownerIdFromSid(AliceSid),
      kind: opkSid, principal: BobSid)
    let forgedDecision = ledger.decide(forged, some("CORP\\bob"), 3_000, true)
    check forgedDecision.refusal.len == 0
    check forgedDecision.statement.len == 0
    # THE REAL ALICE says Hello after the forged principal, in the same
    # spell. Without the table neither outranks the other, so she is not
    # locked out by whoever connected first: served, nothing written.
    let aliceDecision = ledger.decide(sidPrincipal(AliceSid),
      some("CORP\\alice"), 3_100, true)
    check aliceDecision.refusal.len == 0
    check aliceDecision.statement.len == 0
    check ledger.collisionsRefused == 0
    # A new owner writes nothing either.
    let carolDecision = ledger.decide(sidPrincipal(CarolSid),
      some("CORP\\carol"), 3_200, true)
    check carolDecision.statement.len == 0
    check ledger.pending(ownerIdFromSid(CarolSid), 3_300).statement.len == 0
    # The spacing is 30 s unless a test sets it (the daemon-level test does).
    check DefaultOwnerReadRetryMillis == 30_000
    # A retry is claimed once; a second ask before the interval is refused.
    # EXACTLY AT the interval a retry is due, one millisecond before it is
    # not.
    check not ledger.retryDue(2_000 + DefaultOwnerReadRetryMillis - 1,
      DefaultOwnerReadRetryMillis)
    check ledger.retryDue(2_000 + DefaultOwnerReadRetryMillis,
      DefaultOwnerReadRetryMillis)
    ledger.beginRetry(2_000 + DefaultOwnerReadRetryMillis)
    check not ledger.retryDue(2_000 + 2 * DefaultOwnerReadRetryMillis,
      DefaultOwnerReadRetryMillis)
    restorePage(store.path, saved)
    ledger.finishRetry(store.readUsersChecked())
    check not ledger.unread
    check ledger.isRefused(forged)
    check ledger.collisionsRefused == 1
    check not ledger.isRefused(sidPrincipal(AliceSid))
    check ledger.decide(forged, some("CORP\\bob"), 4_000, true).refusal.len > 0
    check store.userRow(ownerIdFromSid(AliceSid)).get.principal == AliceSid
    # ONE WRITER BATCH: every row the ledger now owes, a run, and an
    # execution of each real owner. Nothing in it aborts, so it commits
    # whole. A ledger that still owed the colliding principal's row would
    # put an upsert in it that the immutable principal aborts, and both
    # executions would be lost with the batch.
    hostFixture(store)
    startObservationWriter(store.path)
    defer: stopObservationWriter()
    for ownerId in ledger.unrecorded():
      let owed = ledger.pending(ownerId, 5_000)
      if owed.statement.len > 0:
        check owed.principal.principal != BobSid
        check enqueueUserRecord(owed.statement, ownerId)
        ledger.confirm(owed.principal, owed.name)
    check enqueueExecutionRow(execution("exec-alice",
      ownerIdFromSid(AliceSid)))
    check enqueueExecutionRow(execution("exec-carol",
      ownerIdFromSid(CarolSid)))
    flushObservationWriter()
    check observationWriteFailures() == 0
    check scalar(store.path, "select count(*) from executions where " &
      "execution_id in ('exec-alice', 'exec-carol');") == 2
    check store.userRow(ownerIdFromSid(CarolSid)).get.principal == CarolSid
    check store.userRow(ownerIdFromSid(AliceSid)).get.principal == AliceSid

  test "with no row for the id, the first principal seen while unread keeps it":
    # Two principals on one id while unread, and the table, once read, has
    # no row for that id: as outside an unread spell, the first sighting
    # keeps the id and the second is refused, counted once.
    let dir = scratchDir("first")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "observations.sqlite3")
    var seedLedger = initOwnerLedger()
    store.recordOwner(seedLedger, CarolSid, 1_000)
    let saved = damageTable(store.path, "users")
    var ledger = initOwnerLedger()
    ledger.markUnread(store.readUsersChecked().failure, 2_000)
    let first = sidPrincipal(AliceSid)
    let second = OwnerPrincipal(ownerId: first.ownerId, kind: opkSid,
      principal: BobSid)
    check ledger.decide(first, some("CORP\\alice"), 3_000, true).refusal.len == 0
    check ledger.decide(second, some("CORP\\bob"), 3_100, true).refusal.len == 0
    restorePage(store.path, saved)
    let read = store.readUsersChecked()
    # VACUITY GUARD: the table read whole, and has no row for the id.
    require read.ok
    check store.userRow(first.ownerId).isNone
    ledger.beginRetry(2_000 + DefaultOwnerReadRetryMillis)
    ledger.finishRetry(read)
    check not ledger.isRefused(first)
    check ledger.isRefused(second)
    check ledger.collisionsRefused == 1
    check ledger.pending(first.ownerId, 4_000).principal.principal == AliceSid
