## The hub's ingest of one artifact.
##
## THE MERGE IS THE REFERENCE. The hub does not reimplement the
## observation-store library's merge rules; it runs them. For one artifact:
##
## 1. **Check** the file (`checkArtifact`), **admit** it against the host's
##    daily allowance and minimum format (`admit`), and make the hub's own
##    **copy**, every `host_id` in it bound to the host's token
##    (`normalizeArtifact`).
## 2. **Gather** what the fleet store already holds that the merge needs:
##    every row whose key is a key of the copy's rows, and, transitively,
##    every row those rows reference (the store's own foreign keys, and
##    every `owner_uid` to that host's `users` row). The keys go to
##    ClickHouse as an external data table, so no shipped value is in a
##    query's text.
## 3. **Merge** the copy into a staging store that holds those rows, with
##    `mergeObservationStore`: every check the merge makes (the host and
##    hardware dimension, ids recomputed from their content, collisions,
##    owners, strict exports, ladders) is made here by the same code, and a
##    refusal of the merge is the artifact's refusal.
## 4. **Insert** what the merge changed in the staging store: every row that
##    was not among the gathered ones, parents before children, each table
##    waited for (`async_insert` with `wait_for_async_insert`). A row the
##    merge combined (a token replaced by real content, an earlier
##    `first_seen`, an owner's newer name) is inserted as a new version of
##    its key; `ReplacingMergeTree` keeps the last one inserted, and readers
##    read `FINAL`.
## 5. **Record** the batch and its outcome (`ingest_batches`).
##
## ONE WRITER. Inserting the merge's result is correct only if nothing else
## inserted rows under the same keys between step 2 and step 4. Identity
## rows (`tasks`, `repositories`, `projects`, `hardware_identities`) are
## shared by every host, so the caller runs ONE ingest at a time for the
## whole hub, not one per host.
##
## A CRASH part-way leaves a prefix of the tables, parents first. The host
## has not had its acknowledgement and resends; the resend gathers the
## prefix in step 2, so the merge does not count it as new.
##
## Extension rows: an extension the operator approved, shipped under the
## approved declaration, goes to its own table (`approved`), each row with
## its execution's start; every other is carried (`normalizeArtifact`). Both
## are inserted unless the store holds their key, after the spine, and an
## approved row whose execution is neither in the artifact nor in the store
## refuses the artifact (`refused-reference`) before anything is inserted.

import std/[os, sets, strutils, tables]

import runquota_core/sha256
import runquota_core/sqlite_inproc
import runquota_observation_store
import ./approved
import ./benchmarks
import ./artifact
import ./clickhouse
import ./consent
import ./ddl
import ./normalize
import ./registry
import ./transfer

const
  interruptedRefusal* = "interrupted"
    ## Only from `stopAfterTables`, the tests' crash.
  referenceRefusal* = "refused-reference"
  internalFailure* = "failed"
    ## Not the artifact's fault; the host retries.

type
  TableCount* = object
    table*: string
    inserted*: int
    skipped*: int

  IngestResult* = object
    refusal*: string
      ## "" when the artifact was ingested; else the reason.
    detail*: string
      ## For the host that shipped it. May name ids; never stored.
    digest*: string
    tables*: seq[TableCount]

  Reference = object
    child: string
    childColumns: seq[string]
    parent: string
    parentColumns: seq[string]

proc storedTables*(): seq[string] =
  ## The tables the fleet store holds artifact rows in, parents first.
  @["users"] & @mergedSpineTables & @[carriedExtensionTable]

proc outputLines(output: string): seq[string] =
  for line in output.splitLines():
    if line.len > 0:
      result.add(line)

proc sqliteKey(table: HubTable): seq[string] =
  for name in table.key:
    for c in table.columns:
      if c.name == name and not c.hubOnly:
        result.add(name)

proc referencesOf(path: string; byName: Table[string, HubTable]):
    seq[Reference] =
  ## The trusted file's foreign keys, and every `owner_uid` as a reference
  ## to `users` (the store checks those with triggers, not keys).
  let outcome = runSqlite(path, "select m.name, f.id, f.\"table\", " &
    "f.\"from\", coalesce(f.\"to\", '') from sqlite_master m, " &
    "pragma_foreign_key_list(m.name) f where m.type = 'table' order by " &
    "m.name, f.id, f.seq;")
  if not outcome.ok:
    raise newException(TransferError, "cannot read the foreign keys")
  var current = ""
  for line in outputLines(outcome.output):
    let f = line.split('|')
    if f.len != 5:
      raise newException(TransferError, "cannot read the foreign keys")
    let id = f[0] & "#" & f[1]
    if id != current:
      current = id
      result.add(Reference(child: f[0], parent: f[2]))
    result[^1].childColumns.add(f[3])
    if f[4].len > 0:
      result[^1].parentColumns.add(f[4])
  for r in result.mitems:
    if r.parentColumns.len == 0 and byName.hasKey(r.parent):
      r.parentColumns = sqliteKey(byName[r.parent])
  for name, table in byName:
    if name == "users":
      continue
    for c in table.columns:
      if c.name == "owner_uid":
        result.add(Reference(child: name, childColumns: @["owner_uid"],
          parent: "users", parentColumns: @["owner_uid"]))

proc count(path, table: string): int =
  try: parseInt(runSqlite(path, "select count(*) from " &
    quoteIdentifier(table) & ";").output.strip())
  except ValueError: -1

proc fileDigest(path: string): string =
  ## The file's SHA-256, read a MiB at a time rather than whole: an
  ## artifact may be the decompressed limit's 512 MiB.
  var ctx = initSha256()
  var file = open(path)
  defer: file.close()
  var buffer = newString(1024 * 1024)
  while true:
    let n = file.readBuffer(addr buffer[0], buffer.len)
    if n <= 0:
      break
    ctx.update(buffer.toOpenArray(0, n - 1))
  "sha256:" & ctx.finishHex()

proc columnIndex(columns: seq[HubColumn]; name: string): int =
  for i, c in columns:
    if c.name == name:
      return i
  raise newException(TransferError, "no column " & name)

proc findColumn(columns: seq[HubColumn]; name: string): int =
  ## `columnIndex` for a column that may be absent: -1 then.
  for i, c in columns:
    if c.name == name:
      return i
  -1

proc rowKey(row: seq[SqlValue]): string =
  ## One row's identity, storage classes included.
  for v in row:
    result.add($ord(v.kind) & ":")
    case v.kind
    of svNull: discard
    of svInt: result.add($v.intValue)
    of svFloat: result.add($cast[uint64](v.floatValue))
    of svText, svBlob: result.add($v.bytes.len & ":" & v.bytes)
    result.add("|")

proc gather(ch: ClickHouse; copyPath, gatheredPath, hostId: string;
            byName: Table[string, HubTable]; references: seq[Reference]) =
  ## Step 2 of the module header, into `gatheredPath`: until nothing new
  ## arrives, the stored rows under the copy's keys and under every key a
  ## copied or gathered row references.
  var changed = true
  while changed:
    changed = false
    for name in storedTables():
      if name == carriedExtensionTable or not byName.hasKey(name):
        continue
      let table = byName[name]
      let filter =
        if name == "users": @[("host_id", hostId)]
        else: @[]
      var sources: seq[(string, string, seq[string], seq[string])] = @[]
      let key = sqliteKey(table)
      if key.len > 0:
        sources.add((copyPath, name, key, key))
      for r in references:
        if r.parent == name and r.parentColumns.len == r.childColumns.len:
          sources.add((copyPath, r.child, r.childColumns, r.parentColumns))
          sources.add((gatheredPath, r.child, r.childColumns, r.parentColumns))
      var fetched: seq[HubRows] = @[]
      for (path, child, childColumns, parentColumns) in sources:
        let keys = keysOf(path, child, childColumns, parentColumns, table)
        if keys.count > 0:
          fetched.add(ch.fetchRows(table, keys, filter))
      let before = count(gatheredPath, name)
      writeIntoSqlite(gatheredPath, fetched, checkForeignKeys = false)
      if count(gatheredPath, name) != before:
        changed = true

proc refusalOf(report: MergeReport): string =
  case report.outcome
  of moMerged: ""
  of moRefusedIdentities: "refused-identity-collision"
  of moRefusedOwners: "refused-owner-collision"
  of moRefusedNoHostDimension: "refused-no-host-dimension"
  of moRefusedLadderConflict: "refused-ladder-conflict"
  of moFailed:
    # A constraint the artifact's rows break is the artifact's fault: a
    # resend fails the same way, and a 4xx tells the host so. Anything else
    # (a full scratch disk, an I/O error) is the hub's.
    let detail = report.detail.toUpperAscii
    if "FOREIGN KEY" in detail: referenceRefusal
    elif "CONSTRAINT" in detail or "UNIQUE" in detail or "CHECK" in detail or
        "NOT NULL" in detail or "DATATYPE MISMATCH" in detail:
      copyFailedRefusal
    else: internalFailure
  else: copyFailedRefusal

proc ingestArtifact*(ch: ClickHouse; host: RegisteredHost;
                     artifactPath, scratchDir: string; nowUnixMillis: int64;
                     unshippedPruned: seq[(string, int64)] = @[];
                     approved: seq[ApprovedExtension] = @[];
                     stopAfterTables = -1;
                     bench = BenchSettings()): IngestResult =
  ## The module header's five steps for one artifact `host` shipped, using
  ## `scratchDir` (empty, private to this ingest). The caller runs one
  ## ingest at a time for the whole hub. `stopAfterTables` stops after that
  ## many stored tables were inserted, as a crash would (tests only).
  ## `unshippedPruned` is the host's counters sent with the artifact,
  ## recorded with it if it is accepted.
  var size = -1'i64
  try: size = getFileSize(artifactPath)
  except CatchableError: discard
  var batch = IngestBatch(fleetName: host.fleetName, hostId: host.hostId,
    receivedAtUnixMillis: nowUnixMillis, artifactBytes: max(size, 0))
  proc refuse(reason, detail: string): IngestResult =
    # The hub's own failure is not the artifact's, and is not recorded
    # (the wire contract): the host resends after its backoff.
    if reason != internalFailure:
      batch.outcome = reason
      ch.recordBatch(batch)
    IngestResult(refusal: reason, detail: detail, digest: batch.digest)

  let check = checkArtifact(artifactPath)
  if check.refusal != arTooLarge and size >= 0:
    batch.digest = fileDigest(artifactPath)
  batch.formatVersion = check.version
  if check.refusal != arAccepted:
    return refuse($check.refusal, check.detail)
  let admission = ch.admit(host, size, check.version, nowUnixMillis)
  if admission.refusal != adAdmitted:
    return refuse($admission.refusal, admission.detail)
  let copy = normalizeArtifact(artifactPath, check, host.hostId, scratchDir,
    approved)
  if copy.refusal.len > 0:
    return refuse(copy.refusal, copy.detail)

  var detail = ""
  var byName = initTable[string, HubTable]()
  for table in artifactTables(detail):
    byName[table.name] = table
  for name in storedTables():
    if not byName.hasKey(name):
      return refuse(internalFailure, "the hub has no table " & name)
  # Steps 2 to 4 read the artifact's values, and a value its column
  # cannot hold (`decodeValue`, `encodeRows`) refuses the artifact before
  # anything is inserted: every table's new rows are worked out and ENCODED
  # first, then inserted, parents first.
  # The copy's own foreign keys: the hub's file, so a failure is the hub's.
  let references = referencesOf(copy.path, byName)
  var pending: seq[(EncodedRows, TableCount)] = @[]
  var shippedConsents: seq[ShippedConsent] = @[]
  var shippedErasures: seq[ShippedErasure] = @[]
  var erasedExecutions = initHashSet[string]()
  var erasedRuns = initHashSet[string]()
  var onArrival = initOrderedTable[string, int64]()
  var benchRecords: seq[ShippedRecord] = @[]
  var benchResults: seq[ShippedResult] = @[]
  try:

    # Step 2.
    let gatheredPath = scratchDir / "gathered.sqlite"
    if not createArtifactSchema(gatheredPath, detail):
      return refuse(internalFailure, detail)
    ch.gather(copy.path, gatheredPath, host.hostId, byName, references)

    # Step 3.
    let stage = openObservationStore(scratchDir / "stage.sqlite")
    if not stage.captureEnabled:
      return refuse(internalFailure, stage.report)
    var gathered: seq[HubRows] = @[]
    for name in storedTables():
      if name != carriedExtensionTable:
        gathered.add(readSqliteRows(gatheredPath, byName[name]))
    try:
      writeIntoSqlite(stage.path, gathered)
    except TransferError as error:
      return refuse(internalFailure, "the stored rows are incomplete: " &
        error.msg)
    var before = initTable[string, HashSet[string]]()
    for name in storedTables():
      if name == carriedExtensionTable:
        continue
      var keys = initHashSet[string]()
      for row in readSqliteRows(stage.path, byName[name]).rows:
        keys.incl(rowKey(row))
      before[name] = keys
    let report = mergeObservationStore(stage, copy.path)
    closePooledConnections(stage.path)
    let refusal = refusalOf(report)
    if refusal.len > 0:
      return refuse(refusal, report.detail)

    # CONSENT AND ERASURE (store schema 17): the intervals and erasures the
    # artifact carries, and every tombstone of this host, the new ones
    # included. A row a tombstone covers is not inserted, wherever it came
    # from (`consent`).
    let consentFailure = readShippedConsent(artifactPath, shippedConsents,
      shippedErasures)
    if consentFailure.len > 0:
      return refuse(copyFailedRefusal, consentFailure)
    var tombstones = ch.loadTombstones(host.hostId)
    for e in shippedErasures:
      tombstones[e.ownerUid] = max(tombstones.getOrDefault(e.ownerUid,
        low(int64)), e.erasedBeforeUnixMillis)
    if tombstones.len > 0:
      # Worked out on the stage, which holds the artifact's rows and the
      # stored ones they reference: the executions and runs a tombstone
      # covers. A run another owner's surviving execution names is kept.
      let executionsTable = byName["executions"]
      let runsTable = byName["runs"]
      proc covered(row: seq[SqlValue]; columns: seq[HubColumn]): bool =
        let owner = row[columns.columnIndex("owner_uid")]
        let started = row[columns.columnIndex("started_at_unix_millis")]
        owner.kind == svInt and started.kind == svInt and
          owner.intValue in tombstones and
          started.intValue < tombstones[owner.intValue]
      # The runs first: a run the tombstone covers takes every execution
      # it names, whoever owns it (as the host's export does), so it never
      # comes back as a parent.
      let runColumns = sqliteColumns(runsTable)
      var coveredRuns = initHashSet[string]()
      for row in readSqliteRows(stage.path, runsTable).rows:
        if covered(row, runColumns):
          coveredRuns.incl(rowKey(@[row[runColumns.columnIndex("host_id")],
            row[runColumns.columnIndex("run_id")]]))
      let execColumns = sqliteColumns(executionsTable)
      var survivingRuns = initHashSet[string]()
      for row in readSqliteRows(stage.path, executionsTable).rows:
        let key = rowKey(@[row[execColumns.columnIndex("host_id")],
          row[execColumns.columnIndex("execution_id")]])
        let run = rowKey(@[row[execColumns.columnIndex("host_id")],
          row[execColumns.columnIndex("run_id")]])
        if covered(row, execColumns) or run in coveredRuns:
          erasedExecutions.incl(key)
        else:
          survivingRuns.incl(run)
      for run in coveredRuns:
        if run notin survivingRuns:
          erasedRuns.incl(run)

    # BENCHMARK RECORDS (store schema 18): bound to this host like every
    # row, and dropped on arrival when a tombstone covers their owner at the
    # time they were recorded; their results go with them.
    var shippedRecords: seq[ShippedRecord] = @[]
    var shippedResults: seq[ShippedResult] = @[]
    let benchFailure = readShippedBenchmarks(artifactPath, host.hostId,
      shippedRecords, shippedResults)
    if benchFailure.startsWith("foreign:"):
      return refuse(foreignHostRefusal, benchFailure["foreign:".len .. ^1].
        strip())
    if benchFailure.len > 0:
      return refuse(copyFailedRefusal, benchFailure)
    var droppedRecords = initHashSet[string]()
    for r in shippedRecords:
      if r.ownerUid in tombstones and
          r.recordedAtUnixMillis < tombstones[r.ownerUid]:
        droppedRecords.incl(r.recordId)
        onArrival["benchmark_records"] =
          onArrival.getOrDefault("benchmark_records") + 1
      else:
        benchRecords.add(r)
    for x in shippedResults:
      if x.recordId in droppedRecords:
        onArrival["benchmark_results"] =
          onArrival.getOrDefault("benchmark_results") + 1
      else:
        benchResults.add(x)

    proc erasedOnArrival(table: HubTable; row: seq[SqlValue]): bool =
      ## Whether a tombstone covers this row, through its execution or run.
      if erasedExecutions.len == 0 and erasedRuns.len == 0:
        return false
      # Rows are in the table's SQLite column order (`readSqliteRows`).
      let columns = sqliteColumns(table)
      let hostAt = columns.findColumn("host_id")
      let execAt = columns.findColumn("execution_id")
      if hostAt >= 0 and execAt >= 0 and table.name != "runs" and
          table.name != "run_ends":
        return rowKey(@[row[hostAt], row[execAt]]) in erasedExecutions
      let runAt = columns.findColumn("run_id")
      if hostAt >= 0 and runAt >= 0 and table.name in ["runs", "run_ends"]:
        return rowKey(@[row[hostAt], row[runAt]]) in erasedRuns
      false

    # Step 4.
    # The approved extensions' rows, each with its execution's start: from
    # the copy, else from the store; one found in neither refuses the
    # artifact here, before anything is inserted.
    var extensionRows: seq[HubRows] = @[]
    for a in copy.approvedExtensions:
      let shipped = HubTable(name: a.table.name, key: a.table.key,
        columns: sqliteColumns(a.table))
      let rows = readSqliteRows(copy.approvedPath, shipped)
      let executions = byName["executions"]
      let keys = keysOf(copy.approvedPath, a.table.name, a.table.key,
        executions.key, executions)
      var started = initTable[string, SqlValue]()
      let startedAt = sqliteColumns(executions).columnIndex(startedAtColumn)
      let keyAt = [sqliteColumns(executions).columnIndex(keyHostColumn),
        sqliteColumns(executions).columnIndex(keyExecutionColumn)]
      for source in [readSqliteRows(copy.path, executions),
                     ch.fetchRows(executions, keys)]:
        for row in source.rows:
          started[rowKey(@[row[keyAt[0]], row[keyAt[1]]])] = row[startedAt]
      var table = a.table
      for c in table.columns.mitems:
        c.hubOnly = false
      var withStart = HubRows(table: table)
      let rowKeyAt = [shipped.columns.columnIndex(keyHostColumn),
        shipped.columns.columnIndex(keyExecutionColumn)]
      for row in rows.rows:
        let key = rowKey(@[row[rowKeyAt[0]], row[rowKeyAt[1]]])
        if not started.hasKey(key):
          return refuse(referenceRefusal, a.extensionId &
            ": a row whose execution is neither in the artifact nor stored")
        withStart.rows.add(row & started[key])
      extensionRows.add(withStart)

    for name in storedTables():
      let table = byName[name]
      var fresh = HubRows(table: table)
      if name == carriedExtensionTable:
        # By key, as the merge keeps the first row it was given under one.
        let carried = readSqliteRows(copy.path, table)
        let keyColumns = sqliteKey(table)
        var keyAt: seq[int] = @[]
        for k in keyColumns:
          keyAt.add(sqliteColumns(table).columnIndex(k))
        proc keyOf(row: seq[SqlValue]): string =
          var key: seq[SqlValue] = @[]
          for i in keyAt:
            key.add(row[i])
          rowKey(key)
        let keys = keysOf(copy.path, name, keyColumns, keyColumns, table)
        var held = initHashSet[string]()
        for row in ch.fetchRows(table, keys).rows:
          held.incl(keyOf(row))
        for row in carried.rows:
          if keyOf(row) notin held:
            if erasedOnArrival(table, row):
              onArrival[name] = onArrival.getOrDefault(name) + 1
            else:
              fresh.rows.add(row)
      else:
        for row in readSqliteRows(stage.path, table).rows:
          if rowKey(row) notin before[name]:
            if erasedOnArrival(table, row):
              onArrival[name] = onArrival.getOrDefault(name) + 1
            else:
              fresh.rows.add(row)
      let shipped = count(copy.path, name)
      pending.add((encodeRows(fresh, [("host_id", host.hostId)]),
        TableCount(table: name, inserted: fresh.rows.len,
          skipped: max(shipped - fresh.rows.len, 0))))

    for rows in extensionRows:
      # The anti-join by key: a row the store holds under its key is
      # skipped, as the merge keeps the first row it was given.
      let keyAt = [rows.table.columns.columnIndex(keyHostColumn),
        rows.table.columns.columnIndex(keyExecutionColumn)]
      let keys = keysOf(copy.approvedPath, rows.table.name, rows.table.key,
        rows.table.key, rows.table)
      var held = initHashSet[string]()
      var stored = rows.table
      stored.columns.setLen(stored.columns.len - 1)
      for row in ch.fetchRows(stored, keys).rows:
        held.incl(rowKey(@[row[keyAt[0]], row[keyAt[1]]]))
      var fresh = HubRows(table: rows.table)
      for row in rows.rows:
        let key = rowKey(@[row[keyAt[0]], row[keyAt[1]]])
        if key notin held:
          if key in erasedExecutions:
            onArrival[rows.table.name] =
              onArrival.getOrDefault(rows.table.name) + 1
          else:
            fresh.rows.add(row)
      pending.add((encodeRows(fresh), TableCount(table: rows.table.name,
        inserted: fresh.rows.len, skipped: rows.rows.len - fresh.rows.len)))
  except TransferError as error:
    return refuse(copyFailedRefusal, "a value that does not fit its " &
      "column: " & error.msg)

  # THE ERASURES FIRST, then the rows: a tombstone is in place before any
  # row it covers could arrive, and the erasure's recomputed rollup day is
  # done before the fresh rows' own aggregates are added. A crash part way
  # leaves the artifact unacknowledged; the host sends it again, and every
  # step here is idempotent.
  ch.recordConsent(host.hostId, shippedConsents)
  var erasedCounts = initOrderedTable[string, int64]()
  for e in shippedErasures:
    let id = ch.recordTombstone(host.hostId, e.ownerUid,
      e.erasedBeforeUnixMillis, e.requestedAtUnixMillis, "host",
      nowUnixMillis)
    for (table, n) in ch.eraseStored(id):
      erasedCounts[table] = erasedCounts.getOrDefault(table) + n
  for table, n in erasedCounts:
    batch.rowsErased.add((table, n))
  for table, n in onArrival:
    batch.rowsErasedOnArrival.add((table, n))

  for i, (encoded, counted) in pending:
    ch.insertEncoded(encoded)
    result.tables.add(counted)
    if i == stopAfterTables:
      return IngestResult(refusal: interruptedRefusal, digest: batch.digest,
        tables: result.tables)

  # The benchmark records, verified, after the rows they name (their task
  # and hardware identity came with the stored tables).
  # A tool the hub needs (curl, openssl) or GitHub's keys unavailable is
  # the hub's failure: the artifact is sent again, and every step above is
  # idempotent, so nothing is decided on a fault of the hub's.
  try:
    for (table, n) in ch.recordBenchmarks(host.hostId, benchRecords,
        benchResults, bench, nowUnixMillis):
      result.tables.add(TableCount(table: table, inserted: int(n),
        skipped: 0))
  except BenchToolError as error:
    return refuse(internalFailure, error.msg)

  # Step 5.
  batch.outcome = acceptedOutcome
  for count in result.tables:
    batch.rowsInserted.add((count.table, int64(count.inserted)))
    batch.rowsSkipped.add((count.table, int64(count.skipped)))
  batch.unshippedPruned = unshippedPruned
  ch.recordBatch(batch)
  result.digest = batch.digest
