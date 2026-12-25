## Shipping to the fleet store, the host's half (``docs/database.md``,
## "Shipping to the fleet store").
##
## The journal itself is written by insert triggers (schema version 14,
## ``schema.migrationV14``), in the inserting statement's own transaction,
## so no insert path can miss an entry. This module turns the journal on
## and off, gives every extension table its trigger, and implements the two
## requests the shipper makes through the daemon: ``exportSince`` writes
## fleet artifacts from the entries after the acknowledged cursor, and
## ``ackExport`` moves the cursor or records a failure.
##
## AN EXPORT NEVER WRITES THE ROWS IT SHIPS. It reads them in one read
## transaction over committed rows and copies them into a small, fresh
## artifact file; the only writes to the store are to the daemon-owned
## ``fleet_*`` tables (the exported range and the pruned counts), in a
## short transaction of their own. It runs no ``quick_check``, no
## ``vacuum into`` and no whole-store scan: every row it reads is found
## through a primary key, from the journal entry that names it.

import std/[algorithm, options, os, sets, strutils, tables]

import runquota_core/sha256 as core_sha256

import ./canonical, ./extensions, ./redaction, ./schema, ./sqlite_cli, ./store,
  ./types

const
  fleetArtifactFormat* = "runquota.fleet-artifact.v1"
    ## The format the hub reads, recorded in each artifact's manifest.
  defaultExportEntries* = 50_000
    ## ``ExportSince``'s default batch, in journal entries.
  fleetTables* = ["ship_journal", "fleet_shipping", "fleet_consent",
                  "fleet_erasure", "fleet_unshipped_pruned",
                  "benchmark_records", "benchmark_results"]
    ## The daemon-owned tables of schema 14 (`fleet_erasure`: 17; the
    ## benchmark tables: 18). None is merged or part of a full export; the
    ## consent and benchmark tables travel to the hub in artifacts.
  consentTables* = ["fleet_consent", "fleet_erasure"]
    ## The daemon-owned tables whose rows travel to the hub (schema 17):
    ## consent intervals and erasures, placed in the artifact of their
    ## owner's class. Keyed in the journal by ``owner_uid|time``.
  consentTablesVersion* = 17'i64
    ## The first store schema whose artifacts carry ``consentTables``.
  benchTables* = ["benchmark_records", "benchmark_results"]
    ## Benchmark records and their results (schema 18). A record is
    ## journaled, keyed by ``record_id``; its results travel with it.
  benchTablesVersion* = 18'i64
    ## The first store schema whose artifacts carry ``benchTables``.
  journaledSpineTables* = ["runs", "run_ends", "executions",
                           "execution_cpu_profiles",
                           "execution_memory_profiles"]
    ## The spine tables whose inserts are journaled. Every ``ext_*`` table
    ## is journaled too, through a trigger made with the table.
  journalTriggerSuffix* = "__fleet_journal"
  maxExportEntries* = 500_000
    ## The most entries one ``ExportSince`` reads, whatever it asks for:
    ## the selection is held in memory and handed to SQLite as a script,
    ## so an unbounded request is an unbounded allocation in the daemon.
  partialSuffix = ".partial"
    ## An artifact is built under its final name plus this and renamed
    ## only once it is redacted and compacted, so a crash never leaves an
    ## unredacted file under a name the shipper would send.
  sqlInsertChunk = 400
    ## Rows per ``insert ... values`` statement when the export hands its
    ## selection to SQLite.

type
  FleetOwners* = object
    ## ``[fleet] share-owners`` and ``agent-owners``: whose rows ship as the
    ## service and agent class. Account names, decimal uids, or globs over
    ## names with ``*`` and ``?``.
    shareOwners*: seq[string]
    agentOwners*: seq[string]

  ConsentClass* = enum
    ## The two artifacts an export may write: one for the accounts
    ## ``[fleet]`` names, one for the owners who opted in.
    consentService = "service" ## service and agent accounts
    consentPerson = "person" ## an owner who opted in

  FleetArtifact* = object
    consentClass*: ConsentClass
    policy*: RedactionPolicy
    path*: string
    sizeBytes*: int64
    digest*: string
      ## ``sha256:`` and the 64 lowercase hex digits of the file.
    rows*: int64
      ## Event rows in the artifact (the journaled tables), including the
      ## runs and executions the selected rows needed as their parents;
      ## the identity rows are not counted.

  FleetExport* = object
    ok*: bool
    detail*: string
      ## Why ``ok`` is false.
    firstSeq*: int64
    lastSeq*: int64
      ## The entries this export covered, shipped or skipped. 0 and 0 when
      ## nothing was pending.
    remaining*: bool
    artifacts*: seq[FleetArtifact]
    unshippedPruned*: seq[(string, int64)]
      ## Per table, as of this export, in table order: the counters read at
      ## the export's start plus what this export counted.
    unshippedPrunedUnparsed*: int
      ## Counter rows that could not be parsed at the export's start, and so
      ## are missing from ``unshippedPruned``.

  FleetStatus* = object
    ok*: bool
    detail*: string
    journalOn*: bool
    journalHostId*: string
    ackedSeq*: int64
    lastExportedSeq*: int64
    backlog*: int64
      ## Journal entries after the acknowledged cursor.
    lastSuccessAtUnixMillis*: Option[int64]
    consecutiveFailures*: int64
    nextAttemptAtUnixMillis*: Option[int64]
    lastError*: string
    unshippedPruned*: seq[(string, int64)]
    unshippedPrunedFailure*: string
      ## "" when the counters were read; else why not, and
      ## ``unshippedPruned`` is then empty because it is unknown, not zero.
    unshippedPrunedUnparsed*: int
      ## Counter rows that could not be parsed and are not in
      ## ``unshippedPruned``: the counters shown are then a lower bound.
    deferringSinceUnixMillis*: Option[int64]
      ## When the daemon began deferring exports because a lease was live
      ## (`deferExport`); none when it is not deferring.
    forcedAfterDeferral*: int64
      ## Exports made anyway after `maxDeferralMillis` of deferral.

  JournalEntry = object
    seq: int64
    table: string
    hostId: string
    rowId: string
    owner: Option[int64]
    startedAt: Option[int64]

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

proc hexText(hex: string): string =
  ## The bytes ``hex(...)`` rendered, back. Malformed input yields "".
  if hex.len mod 2 != 0:
    return ""
  result = newStringOfCap(hex.len div 2)
  var i = 0
  while i + 1 < hex.len:
    try:
      result.add(char(parseHexInt(hex[i .. i + 1])))
    except ValueError:
      return ""
    i += 2

proc optInt(field: string): Option[int64] =
  if field.len == 0:
    return none(int64)
  try: some(parseBiggestInt(field))
  except ValueError: none(int64)

proc lines(outcome: SqliteOutcome): seq[string] =
  for line in outcome.output.splitLines():
    if line.len > 0:
      result.add(line)

proc keyColumn*(table: string): string =
  ## The second column of a journaled table's merge key (the first is
  ## ``host_id``).
  if table in ["runs", "run_ends"]: "run_id"
  elif table == "benchmark_records": "record_id"
  else: "execution_id"

proc isExtensionTable(name: string): bool =
  name.startsWith(extensionTablePrefix)

proc isPlainIdentifier(name: string): bool =
  ## A table name this module may write into SQL text: letters, digits and
  ## ``_``. Every journaled name is one (the spine's, and an extension's,
  ## which ``runquota_ladder`` restricts); anything else is skipped.
  if name.len == 0:
    return false
  for ch in name:
    if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
      return false
  true

proc globMatches*(pattern, text: string): bool =
  ## ``*`` matches any run, ``?`` one character; nothing else is special.
  var p = 0
  var t = 0
  var star = -1
  var mark = 0
  while t < text.len:
    if p < pattern.len and (pattern[p] == '?' or pattern[p] == text[t]):
      inc p
      inc t
    elif p < pattern.len and pattern[p] == '*':
      star = p
      mark = t
      inc p
    elif star >= 0:
      p = star + 1
      inc mark
      t = mark
    else:
      return false
  while p < pattern.len and pattern[p] == '*':
    inc p
  p == pattern.len

proc ownerMatches(patterns: openArray[string]; ownerUid: int64;
                  principal: string; name: Option[string]): bool =
  ## Whether one of ``patterns`` names this owner: a pattern equal to its
  ## decimal uid (POSIX) or its principal (a Windows SID), or a glob
  ## matching its account name.
  for pattern in patterns:
    if pattern == $ownerUid or pattern == principal:
      return true
    if name.isSome and globMatches(pattern, name.get):
      return true
  false

proc ownerNamed*(owners: FleetOwners; ownerUid: int64; principal: string;
                 name: Option[string]): bool =
  ## Whether ``[fleet]`` names this owner, in either list.
  ownerMatches(owners.shareOwners & owners.agentOwners, ownerUid,
    principal, name)

proc serviceAccountNamed*(owners: FleetOwners; ownerUid: int64;
                          principal: string; name: Option[string]): bool =
  ## Whether this owner is a service account whose name the ``ci`` policy
  ## keeps: named by ``share-owners`` and NOT by ``agent-owners``. An
  ## account in both is treated as an agent account, the side that keeps
  ## the name redacted: a person's login names that person.
  ownerMatches(owners.shareOwners, ownerUid, principal, name) and
    not ownerMatches(owners.agentOwners, ownerUid, principal, name)

# ---------------------------------------------------------------------------
# The journal's switch and the extension triggers
# ---------------------------------------------------------------------------

proc setJournalHost*(store: ObservationStore; hostId: string): bool =
  ## Turns the journal on for ``hostId``'s rows, or off with "". Keeps the
  ## cursor and the backoff state either way. Writes nothing when the
  ## journal is already in that state: the daemon re-applies it after every
  ## reload and declaration, on hosts that never ship too, and a write
  ## would take the store's write lock each time.
  let current = runSqlite(store.path, "select coalesce(hex(journal_host_id)" &
    ", '-') from fleet_shipping where id = 1;")
  if current.ok:
    let lines = current.lines
    let now = if lines.len == 0: "" elif lines[0] == "-": ""
              else: hexText(lines[0])
    if now == hostId and (lines.len > 0 or hostId.len == 0):
      return true
  let value = if hostId.len > 0: encodeText(hostId) else: "null"
  # Turned on: every consent interval and erasure is journaled too, so one
  # recorded while the journal was off still travels (the hub's inserts of
  # them are idempotent, so a repeat costs nothing).
  let consentRecords =
    if hostId.len == 0: ""
    else:
      "insert into ship_journal (table_name, host_id, row_id, owner_uid, " &
        "started_at_unix_millis) select 'fleet_consent', " & value & ", " &
        "owner_uid || '|' || opened_at_unix_millis, owner_uid, " &
        "opened_at_unix_millis from fleet_consent;\ninsert into " &
        "ship_journal (table_name, host_id, row_id, owner_uid, " &
        "started_at_unix_millis) select 'fleet_erasure', " & value & ", " &
        "owner_uid || '|' || erased_before_unix_millis, owner_uid, " &
        "erased_before_unix_millis from fleet_erasure;\n"
  store.runStatement("begin immediate;\n" &
    "insert into fleet_shipping (id, journal_host_id) values (1, " & value &
    ") on conflict (id) do update set journal_host_id = excluded." &
    "journal_host_id;\n" & consentRecords & "commit;")

proc extensionJournalTrigger*(table: string): string =
  ## The insert trigger that journals one extension table's rows: like the
  ## profiles', it takes the owner and start of the row's execution.
  "create trigger if not exists " & table & journalTriggerSuffix &
    " after insert on " & table & " when new.host_id = (select " &
    "journal_host_id from fleet_shipping where id = 1) begin insert into " &
    "ship_journal (table_name, host_id, row_id, owner_uid, " &
    "started_at_unix_millis) select " & encodeText(table) & ", new.host_id, " &
    "new.execution_id, e.owner_uid, e.started_at_unix_millis from " &
    "executions e where e.host_id = new.host_id and e.execution_id = " &
    "new.execution_id; end;"

proc ensureExtensionJournalTriggers*(store: ObservationStore): bool =
  ## Gives every ``ext_*`` table its journal trigger. Idempotent; the
  ## daemon runs it when it turns the journal on and after a declaration
  ## creates a table. A table created while the journal was off journals
  ## from when its trigger exists, like every other row.
  # EXECUTION-KEYED TABLES ONLY. A run-keyed table (`createRunTable`) is
  # not journaled, so it is not shipped: the fleet artifact and the hub key
  # every extension row by its execution, and a run's rows have none. Its
  # rows stay on the host until shipping them is specified.
  # QUALIFIED, both names: inside the subquery an unqualified `name` binds
  # to the pragma's own column, so the filter would match no table at all.
  let tables = runSqlite(store.path,
    "select hex(m.name) from sqlite_master m where m.type = 'table' and " &
    "substr(m.name, 1, " & $extensionTablePrefix.len & ") = " &
    encodeText(extensionTablePrefix) & " and exists (select 1 from " &
    "pragma_table_info(m.name) c where c.name = " &
    encodeText(keyExecutionColumn) & ");")
  if not tables.ok:
    return false
  var sql = ""
  for line in tables.lines:
    let table = hexText(line)
    if isPlainIdentifier(table):
      sql.add(extensionJournalTrigger(table) & "\n")
  sql.len == 0 or store.runStatement(sql)

# ---------------------------------------------------------------------------
# Status
# ---------------------------------------------------------------------------

proc readUnshippedPruned(path: string; counters: var seq[(string, int64)];
                         unparsed: var int): string =
  ## The pruned-before-export counters into ``counters``. "" when read, else
  ## why not: a failed read is not "nothing pruned". A row whose table name
  ## or count cannot be parsed is left out and COUNTED in ``unparsed``, never
  ## read as a count of 0.
  let outcome = runSqlite(path,
    "select hex(table_name) || '|' || row_count from fleet_unshipped_pruned " &
    "order by table_name;")
  if not outcome.ok:
    return outcome.error.strip()
  for line in outcome.lines:
    let parts = line.split('|')
    let name = if parts.len == 2: hexText(parts[0]) else: ""
    let count = if parts.len == 2: optInt(parts[1]) else: none(int64)
    if name.len == 0 or count.isNone:
      inc unparsed
      continue
    counters.add((name, count.get))
  ""

proc fleetStatus*(store: ObservationStore): FleetStatus =
  ## What ``runquota fleet status`` reports. Never raises.
  result.ok = false
  let outcome = runSqlite(store.path,
    "select coalesce(hex(journal_host_id), '') || '|' || acked_seq || '|' || " &
    "last_exported_seq || '|' || coalesce(last_success_at_unix_millis, '') " &
    "|| '|' || consecutive_failures || '|' || " &
    "coalesce(next_attempt_at_unix_millis, '') || '|' || " &
    "coalesce(hex(last_error), '') || '|' || (select count(*) from " &
    "ship_journal where seq > f.acked_seq) || '|' || " &
    "coalesce(deferring_since_unix_millis, '') || '|' || " &
    "forced_after_deferral from fleet_shipping f where id = 1;")
  if not outcome.ok:
    result.detail = outcome.error.strip()
    return
  result.ok = true
  let rows = outcome.lines
  if rows.len == 0:
    # Never configured: no row, the journal off, nothing pending.
    let pending = runSqlite(store.path, "select count(*) from ship_journal;")
    result.backlog = optInt(pending.output.strip()).get(0)
    result.unshippedPrunedFailure = readUnshippedPruned(store.path,
      result.unshippedPruned, result.unshippedPrunedUnparsed)
    return
  let f = rows[0].split('|')
  if f.len != 10:
    result.ok = false
    result.detail = "unreadable fleet_shipping row"
    return
  result.journalHostId = hexText(f[0])
  result.journalOn = result.journalHostId.len > 0
  result.ackedSeq = optInt(f[1]).get(0)
  result.lastExportedSeq = optInt(f[2]).get(0)
  result.lastSuccessAtUnixMillis = optInt(f[3])
  result.consecutiveFailures = optInt(f[4]).get(0)
  result.nextAttemptAtUnixMillis = optInt(f[5])
  result.lastError = hexText(f[6])
  result.backlog = optInt(f[7]).get(0)
  result.deferringSinceUnixMillis = optInt(f[8])
  result.forcedAfterDeferral = optInt(f[9]).get(0)
  result.unshippedPrunedFailure = readUnshippedPruned(store.path,
    result.unshippedPruned, result.unshippedPrunedUnparsed)

# ---------------------------------------------------------------------------
# AckExport
# ---------------------------------------------------------------------------

proc ackExport*(store: ObservationStore; seq: int64; failed: bool;
                error: string; nextAttemptAtUnixMillis: int64;
                nowUnixMillis: int64): string =
  ## Records the shipper's outcome. Empty on success, else the refusal.
  ## A success moves the cursor to ``seq`` when that is ahead of it and no
  ## further than an export has answered; the failure count resets. A
  ## failure keeps the cursor and records the error and the next attempt.
  let status = store.fleetStatus()
  if not status.ok:
    return "fleet state unreadable: " & status.detail
  if failed:
    let next = if nextAttemptAtUnixMillis > 0: $nextAttemptAtUnixMillis
               else: "null"
    if not store.runStatement(
        "insert into fleet_shipping (id) values (1) on conflict (id) do " &
        "nothing;\nupdate fleet_shipping set consecutive_failures = " &
        "consecutive_failures + 1, last_error = " & encodeText(error) &
        ", next_attempt_at_unix_millis = " & next & " where id = 1;"):
      return "could not record the failure: " & store.lastError
    return ""
  if seq < 0 or seq > status.lastExportedSeq:
    return "acknowledged seq " & $seq & " is past the last export (" &
      $status.lastExportedSeq & ")"
  # A benchmark record's token goes once the hub has it: it names the
  # GitHub account that triggered the job, which the record's owner (the
  # runner account) does not speak for, and the hub keeps what it verified.
  if not store.runStatement(
      "update benchmark_records set oidc_jwt = null where oidc_jwt is not " &
      "null and record_id in (select row_id from ship_journal where " &
      "table_name = 'benchmark_records' and host_id = " &
      "benchmark_records.host_id and seq <= " & $seq & ");\n" &
      "update fleet_shipping set acked_seq = max(acked_seq, " & $seq &
      "), consecutive_failures = 0, last_error = null, " &
      "next_attempt_at_unix_millis = null, deferring_since_unix_millis = " &
      "case when coalesce((select max(seq) from ship_journal), 0) <= " &
      "max(acked_seq, " & $seq & ") then null else " &
      "deferring_since_unix_millis end, last_success_at_unix_millis = " &
      $nowUnixMillis & " where id = 1;"):
    return "could not record the acknowledgement: " & store.lastError
  ""

type
  FleetBackfill* = object
    ## What ``backfillJournal`` did.
    ok*: bool
    detail*: string
      ## Why not, when not ``ok``.
    entries*: int64
      ## The journal entries it appended.
    oldestStartedAtUnixMillis*: Option[int64]
      ## The earliest start of a run or an execution of this host the store
      ## still holds: how far back any backfill can reach, since retention
      ## pruned what is older. None when the store holds none.

const
  backfillBatchExecutions* = 20_000
    ## A backfill batch's bound in executions started since the date: whole
    ## runs are added to a batch until the next would pass it (a run larger
    ## than the bound is a batch of its own). With a profile or two per
    ## execution that is under 100,000 entries, each reached through an
    ## index, so the batch's transaction holds the store's write lock well
    ## under SQLite's busy timeout and a queued writer batch never gives up
    ## behind it (the writer drops what it cannot write).
  backfillBatchRuns* = 1_000
    ## A batch's bound in runs, which keeps its run list short.

  journalHostSql = "(select journal_host_id from fleet_shipping where id = 1)"
    ## The journal's host, read inside each statement as the insert
    ## triggers read it: when a reload turns shipping off meanwhile, the
    ## statements match nothing.

proc backfillBatchSql(runIds: openArray[string]; sinceUnixMillis: int64;
                      extensionTables: openArray[string]): string =
  ## One batch of whole runs as one transaction whose last output line is
  ## the count of entries it appended. Every statement reaches its rows
  ## through an index by run (the primary keys of `runs` and `run_ends`,
  ## `executions_by_run`, then each child's primary key from its
  ## execution), never by scanning a table. Each writes the columns the
  ## table's insert trigger writes, so an entry is the one the trigger
  ## would have made, and the tables go PARENTS FIRST: the runs; their end
  ## records; the executions; then the executions' profiles and extension
  ## rows, which take their execution's owner and start. A run and its
  ## executions are always in one batch, so the order holds across batches.
  ## A run that started before the date is not journaled (the export copies
  ## it as an execution's parent), and neither is its end record.
  var ids: seq[string] = @[]
  for id in runIds:
    ids.add(encodeText(id))
  let runs = "(" & ids.join(", ") & ")"
  let since = $sinceUnixMillis
  result = "begin immediate;\n" &
    "create temp table if not exists fleet_backfill_mark (seq integer);\n" &
    "delete from temp.fleet_backfill_mark;\n" &
    "insert into temp.fleet_backfill_mark select coalesce(max(seq), 0) " &
    "from ship_journal;\n" &
    "insert into ship_journal (table_name, host_id, row_id, owner_uid, " &
    "started_at_unix_millis) select 'runs', host_id, run_id, owner_uid, " &
    "started_at_unix_millis from runs where host_id = " & journalHostSql &
    " and run_id in " & runs & " and started_at_unix_millis >= " & since &
    " order by started_at_unix_millis, run_id;\n" &
    "insert into ship_journal (table_name, host_id, row_id, owner_uid, " &
    "started_at_unix_millis) select 'run_ends', x.host_id, x.run_id, " &
    "r.owner_uid, r.started_at_unix_millis from runs r join run_ends x on " &
    "x.host_id = r.host_id and x.run_id = r.run_id where r.host_id = " &
    journalHostSql & " and r.run_id in " & runs & " and " &
    "r.started_at_unix_millis >= " & since & " order by " &
    "r.started_at_unix_millis, r.run_id;\n" &
    "insert into ship_journal (table_name, host_id, row_id, owner_uid, " &
    "started_at_unix_millis) select 'executions', host_id, execution_id, " &
    "owner_uid, started_at_unix_millis from executions where host_id = " &
    journalHostSql & " and run_id in " & runs & " and " &
    "started_at_unix_millis >= " & since & " order by " &
    "started_at_unix_millis, execution_id;\n"
  var children = @["execution_cpu_profiles", "execution_memory_profiles"]
  for table in extensionTables:
    children.add(table)
  for table in children:
    result.add("insert into ship_journal (table_name, host_id, row_id, " &
      "owner_uid, started_at_unix_millis) select " & encodeText(table) &
      ", c.host_id, c.execution_id, e.owner_uid, e.started_at_unix_millis " &
      "from executions e join " & table & " c on c.host_id = e.host_id " &
      "and c.execution_id = e.execution_id where e.host_id = " &
      journalHostSql & " and e.run_id in " & runs & " and " &
      "e.started_at_unix_millis >= " & since & " order by " &
      "e.started_at_unix_millis, c.execution_id;\n")
  result.add("select count(*) from ship_journal where seq > (select seq " &
    "from temp.fleet_backfill_mark);\ncommit;\n")

proc backfillBatches(store: ObservationStore; hostId: string;
                     sinceUnixMillis: int64; batchExecutions,
                     batchRuns: int; batches: var seq[seq[string]];
                     detail: var string): bool =
  ## The runs to journal, grouped into batches: every run of `hostId` that
  ## started at or after the date or has an execution that did, with that
  ## count of executions. One read, outside any write transaction (the
  ## store is in WAL mode, so it holds no lock the writer waits on).
  let host = encodeText(hostId)
  let since = $sinceUnixMillis
  let answer = runSqlite(store.path, "select hex(run_id), sum(n) from (" &
    "select run_id, 0 as n from runs where host_id = " & host & " and " &
    "started_at_unix_millis >= " & since & " union all select run_id, 1 " &
    "from executions where host_id = " & host & " and " &
    "started_at_unix_millis >= " & since & ") group by run_id order by " &
    "run_id;")
  if not answer.ok:
    detail = "could not read the runs to backfill: " & answer.error
    return false
  var batch: seq[string] = @[]
  var executions = 0
  for line in answer.lines:
    let fields = line.split('|')
    if fields.len != 2:
      detail = "unreadable run list line: " & line
      return false
    let count =
      try: parseInt(fields[1])
      except ValueError:
        detail = "unreadable run list line: " & line
        return false
    if batch.len > 0 and (executions + count > batchExecutions or
                          batch.len >= batchRuns):
      batches.add(batch)
      batch = @[]
      executions = 0
    batch.add(hexText(fields[0]))
    executions += count
  if batch.len > 0:
    batches.add(batch)
  true

proc backfillJournal*(store: ObservationStore; sinceUnixMillis: int64;
                      batchExecutions = backfillBatchExecutions;
                      batchRuns = backfillBatchRuns): FleetBackfill =
  ## ``runquota fleet ship --backfill-since``: journals every row of the
  ## journal's host that started at or after ``sinceUnixMillis`` and is
  ## still in the store, in every journaled table, so the ordinary export
  ## ships it under the ordinary consent rule. A batch of whole runs at a
  ## time, each its own short transaction through the tables' indexes
  ## (``backfillBatchExecutions``), never the whole history at once. Rows
  ## the hub already holds are journaled again; the hub's inserts are
  ## idempotent, so that costs transfer, not duplicates, and so does a
  ## backfill run again after one stopped part way. Refused while the
  ## journal is off, and not ``ok`` when it was turned off part way.
  ## Never raises.
  result.ok = false
  let status = store.fleetStatus()
  if not status.ok:
    result.detail = "fleet state unreadable: " & status.detail
    return
  if not status.journalOn or status.journalHostId.len == 0:
    result.detail = "the ship journal is off: [fleet] is not configured"
    return
  # Execution-keyed tables only, as the journal triggers
  # (``ensureExtensionJournalTriggers``): a run-keyed table is not shipped.
  let tables = runSqlite(store.path,
    "select hex(m.name) from sqlite_master m where m.type = 'table' and " &
    "substr(m.name, 1, " & $extensionTablePrefix.len & ") = " &
    encodeText(extensionTablePrefix) & " and exists (select 1 from " &
    "pragma_table_info(m.name) c where c.name = " &
    encodeText(keyExecutionColumn) & ") order by m.name;")
  if not tables.ok:
    result.detail = "could not list the extension tables: " & tables.error
    return
  var extensionTables: seq[string] = @[]
  for line in tables.lines:
    let table = hexText(line)
    if isPlainIdentifier(table):
      extensionTables.add(table)
  var batches: seq[seq[string]] = @[]
  if not store.backfillBatches(status.journalHostId, sinceUnixMillis,
      max(1, batchExecutions), max(1, batchRuns), batches, result.detail):
    return
  proc stillShipping(store: ObservationStore; hostId: string;
                     entries: int64; detail: var string): bool =
    # Before every batch and after the last: a batch run while shipping was
    # off appends nothing, and must not pass for a complete backfill even
    # when shipping came back on before the next one.
    let now = store.fleetStatus()
    if not now.ok:
      detail = "could not re-read the fleet state after " & $entries &
        " entries: " & now.detail
      return false
    if now.journalHostId != hostId:
      detail = "shipping was turned off during the backfill, after " &
        $entries & " entries"
      return false
    true
  # Every consent interval and erasure first, whatever its time: a hub that
  # lost them gets its tombstones back before the rows they cover.
  let consent = store.runCountingStatement("begin immediate;\n" &
    "insert into ship_journal (table_name, host_id, row_id, owner_uid, " &
    "started_at_unix_millis) select 'fleet_consent', " &
    encodeText(status.journalHostId) & ", owner_uid || '|' || " &
    "opened_at_unix_millis, owner_uid, opened_at_unix_millis from " &
    "fleet_consent;\ninsert into ship_journal (table_name, host_id, " &
    "row_id, owner_uid, started_at_unix_millis) select 'fleet_erasure', " &
    encodeText(status.journalHostId) & ", owner_uid || '|' || " &
    "erased_before_unix_millis, owner_uid, erased_before_unix_millis from " &
    "fleet_erasure;\nselect (select count(*) from fleet_consent) + " &
    "(select count(*) from fleet_erasure);\ncommit;")
  if consent < 0:
    result.detail = "could not journal the consent records after " &
      $result.entries & " entries: " & store.lastError
    return
  result.entries += consent
  # This host's benchmark records since the date, each with its results.
  let records = store.runCountingStatement("begin immediate;\n" &
    "insert into ship_journal (table_name, host_id, row_id, owner_uid, " &
    "started_at_unix_millis) select 'benchmark_records', host_id, " &
    "record_id, owner_uid, recorded_at_unix_millis from benchmark_records " &
    "where host_id = " & encodeText(status.journalHostId) & " and " &
    "recorded_at_unix_millis >= " & $sinceUnixMillis & ";\nselect " &
    "changes();\ncommit;")
  if records < 0:
    result.detail = "could not journal the benchmark records after " &
      $result.entries & " entries: " & store.lastError
    return
  result.entries += records
  for batch in batches:
    if not store.stillShipping(status.journalHostId, result.entries,
        result.detail):
      return
    let appended = store.runCountingStatement(backfillBatchSql(batch,
      sinceUnixMillis, extensionTables))
    if appended < 0:
      result.detail = "could not journal the backfill after " &
        $result.entries & " entries: " & store.lastError
      return
    result.entries += appended
  if not store.stillShipping(status.journalHostId, result.entries,
      result.detail):
    return
  # `none` when the store holds no row of this host: NULL would print as an
  # empty answer, which reads as a failure.
  let oldest = runSqlite(store.path, "select ifnull(min(m), 'none') from " &
    "(select min(started_at_unix_millis) as m from runs where host_id = " &
    encodeText(status.journalHostId) & " union all select " &
    "min(started_at_unix_millis) from executions where host_id = " &
    encodeText(status.journalHostId) & " union all select " &
    "min(recorded_at_unix_millis) from benchmark_records where host_id = " &
    encodeText(status.journalHostId) & ");")
  if not oldest.ok or oldest.lines.len == 0:
    result.detail = "journaled " & $result.entries & " entries, but could " &
      "not read the oldest start the store holds: " & oldest.error
    return
  result.oldestStartedAtUnixMillis = optInt(oldest.lines[0])
  result.ok = true

const
  maxDeferralMillis* = 24'i64 * 60 * 60 * 1000
    ## How long `[fleet] defer-while-leased` may hold exports back: after
    ## a day of deferral the host ships anyway, so a benchmark host that is
    ## always leased still ships once a day.

type
  FleetDeferral* = enum
    ## `deferExport`'s answer.
    fdShip = "ship"
      ## No lease is live: export.
    fdDefer = "defer"
      ## A lease is live and the deferral is younger than a day: export
      ## nothing now.
    fdShipForced = "ship-forced"
      ## A lease is live but the deferral is a day old: export anyway, and
      ## it is counted.

type
  ShareState* = object
    ## An owner's consent after `runquota fleet share on|off`.
    ok*: bool
    detail*: string
      ## Why not, when ``ok`` is false.
    sharing*: bool
    sinceUnixMillis*: int64
      ## The open interval's start, or 0.
    erasurePending*: bool
      ## An erasure is recorded and the hub has not acknowledged it.

proc shareState*(store: ObservationStore; ownerUid: int64): ShareState =
  ## ``ownerUid``'s consent as recorded. ``erasurePending``: an erasure of
  ## this owner is journaled and the hub has not acknowledged its batch.
  # Pending: an erasure of this owner journaled above the acknowledged
  # cursor (acknowledged entries are pruned, so none left means none
  # pending); or, while the journal is off, one requested since the last
  # successful ship, which the journal sends once it is on again.
  let outcome = runSqlite(store.path, "select coalesce((select " &
    "opened_at_unix_millis from fleet_consent where owner_uid = " &
    $ownerUid & " and closed_at_unix_millis is null), 0) || '|' || " &
    "((select count(*) from ship_journal where table_name = " &
    "'fleet_erasure' and owner_uid = " & $ownerUid & " and seq > " &
    "coalesce((select acked_seq from fleet_shipping where id = 1), 0)) + " &
    "(select count(*) from fleet_erasure where owner_uid = " & $ownerUid &
    " and coalesce((select journal_host_id from fleet_shipping where id = " &
    "1), '') = '' and requested_at_unix_millis > coalesce((select " &
    "last_success_at_unix_millis from fleet_shipping where id = 1), 0)));")
  if not outcome.ok:
    return ShareState(detail: "fleet consent unreadable: " &
      outcome.error.strip())
  let f = outcome.output.strip().split('|')
  if f.len != 2:
    return ShareState(detail: "fleet consent unreadable")
  let since = optInt(f[0]).get(0)
  ShareState(ok: true, sharing: since > 0, sinceUnixMillis: since,
    erasurePending: optInt(f[1]).get(0) > 0)

proc setShareConsent*(store: ObservationStore; ownerUid: int64; on: bool;
                      nowUnixMillis: int64): ShareState =
  ## `runquota fleet share on|off` for ``ownerUid``, which the caller took
  ## from peer credentials. ``on`` opens an interval from now unless one is
  ## open. ``off`` closes the open one, if any, and records the erasure of
  ## every row of the owner that started before now, whether or not an
  ## interval was open: what was shipped under an earlier interval is
  ## erased too. One transaction. Never raises.
  let sql =
    if on:
      "begin immediate;\ninsert into fleet_consent (owner_uid, " &
        "opened_at_unix_millis, closed_at_unix_millis) select " & $ownerUid &
        ", " & $nowUnixMillis & ", null where not exists (select 1 from " &
        "fleet_consent where owner_uid = " & $ownerUid & " and " &
        "closed_at_unix_millis is null);\ncommit;"
    else:
      "begin immediate;\nupdate fleet_consent set closed_at_unix_millis = " &
        $nowUnixMillis & " where owner_uid = " & $ownerUid & " and " &
        "closed_at_unix_millis is null;\ninsert or ignore into fleet_erasure " &
        "(owner_uid, erased_before_unix_millis, requested_at_unix_millis) " &
        "values (" & $ownerUid & ", " & $nowUnixMillis & ", " &
        $nowUnixMillis & ");\ncommit;"
  if not store.runStatement(sql):
    return ShareState(detail: "could not record the consent: " &
      store.lastError)
  store.shareState(ownerUid)

proc deferExport*(store: ObservationStore; leaseLive: bool;
                  nowUnixMillis: int64; decision: var FleetDeferral): string =
  ## `[fleet] defer-while-leased`, decided by the daemon at each
  ## ExportSince (the shipper keeps no state). `leaseLive` is whether any
  ## lease is held now. The first deferral records when deferring began;
  ## an export with no lease live clears it, and so does a successful
  ## `ackExport` that leaves nothing pending, so a forced run drains the
  ## backlog instead of one batch a day. Each export made anyway after
  ## `maxDeferralMillis` is counted in `forced_after_deferral`.
  ##
  ## NOTHING PENDING, NOTHING TO DEFER. With the backlog empty an export
  ## carries nothing, so it is an ordinary one even while a lease is live:
  ## not counted, and it ends any deferral. Otherwise a host that is always
  ## leased would, once drained, count a forced export at every tick, and
  ## rows written during its next measurement would ship at once under a
  ## start a day old; with the deferral ended they start their own.
  ## Empty on success, else why not (then `decision` is `fdShip`). Never
  ## raises.
  decision = fdShip
  let status = store.fleetStatus()
  if not status.ok:
    return "fleet state unreadable: " & status.detail
  if not leaseLive or status.backlog <= 0:
    # No lease, or nothing pending: the deferral, if any, is over. Kept,
    # it would force the next rows' shipping at once, under a start that
    # no longer describes anything.
    if status.deferringSinceUnixMillis.isSome and not store.runStatement(
        "update fleet_shipping set deferring_since_unix_millis = null " &
        "where id = 1;"):
      return "could not end the deferral: " & store.lastError
    return ""
  if status.deferringSinceUnixMillis.isNone:
    if not store.runStatement("insert into fleet_shipping (id) values (1) " &
        "on conflict (id) do nothing;\nupdate fleet_shipping set " &
        "deferring_since_unix_millis = " & $nowUnixMillis & " where id = 1;"):
      return "could not record the deferral: " & store.lastError
    decision = fdDefer
    return ""
  if nowUnixMillis - status.deferringSinceUnixMillis.get < maxDeferralMillis:
    decision = fdDefer
    return ""
  if not store.runStatement("update fleet_shipping set " &
      "forced_after_deferral = forced_after_deferral + 1 where id = 1;"):
    return "could not count the forced export: " & store.lastError
  decision = fdShipForced
  ""

proc pruneAcknowledgedJournal*(store: ObservationStore): int64 =
  ## The retention pass's part: deletes the entries at or below the
  ## acknowledged cursor, which the hub holds. -1 on failure. Never an
  ## entry above it: an export skips and counts an entry whose row a pass
  ## removed.
  store.runCountingStatement("begin immediate;\ndelete from ship_journal " &
    "where seq <= coalesce((select acked_seq from fleet_shipping where id = " &
    "1), 0);\nselect changes();\ncommit;\n")

# ---------------------------------------------------------------------------
# ExportSince
# ---------------------------------------------------------------------------

proc readEntries(path: string; afterSeq: int64; limit: int;
                 entries: var seq[JournalEntry]; detail: var string): bool =
  let outcome = runSqlite(path,
    "select seq || '|' || hex(table_name) || '|' || hex(host_id) || '|' || " &
    "hex(row_id) || '|' || coalesce(owner_uid, '') || '|' || " &
    "coalesce(started_at_unix_millis, '') from ship_journal where seq > " &
    $afterSeq & " order by seq limit " & $limit & ";")
  if not outcome.ok:
    detail = outcome.error.strip()
    return false
  for line in outcome.lines:
    let f = line.split('|')
    if f.len != 6:
      detail = "unreadable journal entry"
      return false
    entries.add(JournalEntry(seq: optInt(f[0]).get(0), table: hexText(f[1]),
      hostId: hexText(f[2]), rowId: hexText(f[3]), owner: optInt(f[4]),
      startedAt: optInt(f[5])))
  true

proc serviceOwners(path: string; owners: FleetOwners;
                   candidates: HashSet[int64];
                   namedServices: var HashSet[int64];
                   failure: var string): HashSet[int64] =
  ## Which of ``candidates`` ``[fleet]`` names, by uid, principal or name;
  ## ``namedServices`` gets those of them whose names ``ci`` keeps
  ## (``serviceAccountNamed``). ``failure`` says why ``users`` could not be
  ## read: an owner listed by name would then be judged a person, and its
  ## rows passed by the cursor, never to ship.
  if candidates.len == 0 or
      owners.shareOwners.len + owners.agentOwners.len == 0:
    return
  let outcome = runSqlite(path,
    "select owner_uid || '|' || hex(principal) || '|' || " &
    "coalesce(hex(name), '-') from users;")
  if not outcome.ok:
    failure = outcome.error.strip()
    return
  var seen = initHashSet[int64]()
  for line in outcome.lines:
    let f = line.split('|')
    if f.len != 3:
      continue
    let uid = optInt(f[0])
    if uid.isNone or uid.get notin candidates:
      continue
    seen.incl(uid.get)
    let name = if f[2] == "-": none(string) else: some(hexText(f[2]))
    if owners.ownerNamed(uid.get, hexText(f[1]), name):
      result.incl(uid.get)
      if owners.serviceAccountNamed(uid.get, hexText(f[1]), name):
        namedServices.incl(uid.get)
  # An owner with no `users` row is still named by its decimal uid, and has
  # no name for `ci` to keep.
  for uid in candidates:
    if uid notin seen and owners.ownerNamed(uid, $uid, none(string)):
      result.incl(uid)

proc erasures(path: string; erased: var Table[int64, int64]): string =
  ## Each owner's latest erasure into ``erased``: every row of that owner
  ## that started before it is never exported again. "" when the table was
  ## read, else why it was not.
  ##
  ## A FAILED READ IS NOT "NOTHING ERASED". Taken for an empty table, it
  ## would let the export ship every erased row in its window, and a
  ## backfill puts an owner's whole history there; a shipped row cannot be
  ## called back. So the caller refuses the export instead.
  let outcome = runSqlite(path, "select owner_uid || '|' || " &
    "max(erased_before_unix_millis) from fleet_erasure group by owner_uid;")
  if not outcome.ok:
    return outcome.error
  for line in outcome.lines:
    let f = line.split('|')
    if f.len == 2:
      let owner = optInt(f[0])
      let before = optInt(f[1])
      if owner.isSome and before.isSome:
        erased[owner.get] = before.get
  ""

proc erasedRunExecutions(path: string; hostId: string;
                         erasures: Table[int64, int64];
                         executions: var HashSet[string]): string =
  ## The executions of ``hostId`` whose RUN an erasure covers, whoever owns
  ## the execution, into ``executions``: a run's executions are erased with
  ## it, so a run erased once never travels again as an execution's parent.
  ## "" when every read worked, else why one did not (see ``erasures``).
  for owner, before in erasures:
    let outcome = runSqlite(path, "select hex(e.execution_id) from " &
      "executions e join runs r on r.host_id = e.host_id and r.run_id = " &
      "e.run_id where e.host_id = " & encodeText(hostId) & " and " &
      "r.owner_uid = " & $owner & " and r.started_at_unix_millis < " &
      $before & ";")
    if not outcome.ok:
      return outcome.error
    for line in outcome.lines:
      executions.incl(hexText(line))
  ""

proc erased(erasures: Table[int64, int64]; owner: int64;
            startedAt: Option[int64]): bool =
  ## Whether an erasure covers this row. A row with no start time is
  ## treated as covered once its owner has any erasure: it cannot be shown
  ## to have started after it.
  if owner notin erasures:
    return false
  startedAt.isNone or startedAt.get < erasures[owner]

proc consentIntervals(path: string;
    intervals: var Table[int64, seq[(int64, Option[int64])]]): string =
  ## Each owner's consent intervals into ``intervals``. "" when read, else
  ## why not: taken for "nobody consented", a failed read would pass every
  ## consenting owner's rows by the cursor, never to ship.
  let outcome = runSqlite(path,
    "select owner_uid || '|' || opened_at_unix_millis || '|' || " &
    "coalesce(closed_at_unix_millis, '') from fleet_consent;")
  if not outcome.ok:
    return outcome.error.strip()
  for line in outcome.lines:
    let f = line.split('|')
    if f.len != 3:
      continue
    let owner = optInt(f[0])
    let opened = optInt(f[1])
    if owner.isNone or opened.isNone:
      continue
    intervals.mgetOrPut(owner.get, @[]).add((opened.get, optInt(f[2])))
  ""

proc consented(intervals: Table[int64, seq[(int64, Option[int64])]];
               owner: int64; startedAt: Option[int64]): bool =
  ## Consent is never retroactive: the row must have STARTED inside an
  ## interval (closed intervals are half-open, ``[opened, closed)``).
  if startedAt.isNone or not intervals.hasKey(owner):
    return false
  for (opened, closed) in intervals[owner]:
    if startedAt.get >= opened and
        (closed.isNone or startedAt.get < closed.get):
      return true
  false

proc createArtifactSchema*(path: string; detail: var string;
                           atVersion = spineSchemaVersion): bool =
  ## A fresh file with this store's spine schema and nothing else: the
  ## migration ladder run on an empty database, then every trigger and the
  ## daemon-owned tables dropped. The artifact is a file the hub parses
  ## against an exact allow-list, so it carries tables and their columns,
  ## never code. ``path`` may already exist EMPTY (the caller created it
  ## with its access restricted, ``exportSince``'s ``createFile``): SQLite
  ## takes an empty file as a new database and keeps the file's access.
  ##
  ## ``atVersion`` builds the schema an older store wrote, by running the
  ## ladder only that far: the fleet hub compares an artifact from a host
  ## not yet upgraded with the schema of ITS version.
  if atVersion < 1 or atVersion > spineSchemaVersion:
    detail = "no artifact schema at version " & $atVersion
    return false
  if symlinkExists(path):
    detail = "artifact path is a symbolic link: " & path
    return false
  var existing = 0'i64
  if fileExists(path):
    try: existing = getFileSize(path)
    except CatchableError: existing = -1
  if existing != 0:
    detail = "artifact already exists: " & path
    return false
  for version in 0 ..< int(atVersion):
    var prelude = ""
    if not migrationPrelude(path, int64(version) + 1, prelude):
      detail = "could not prepare schema step " & $(version + 1)
      return false
    let step = runSqlite(path, "begin immediate;\n" & prelude &
      migrations[version] & "\npragma user_version = " & $(version + 1) &
      ";\ncommit;")
    if not step.ok:
      detail = "schema step " & $(version + 1) & " failed: " &
        step.error.strip()
      return false
  let triggers = runSqlite(path,
    "select hex(name) from sqlite_master where type = 'trigger';")
  if not triggers.ok:
    detail = triggers.error.strip()
    return false
  var drops = ""
  for line in triggers.lines:
    drops.add("drop trigger " & quoteIdentifier(hexText(line)) & ";\n")
  for table in fleetTables:
    # From version 17 the consent tables travel; every other daemon-owned
    # table never does.
    if table in consentTables and atVersion >= consentTablesVersion:
      continue
    if table in benchTables and atVersion >= benchTablesVersion:
      continue
    drops.add("drop table if exists " & table & ";\n")
  drops.add("drop table if exists " & storeMetadataTable & ";\n")
  let dropped = runSqlite(path, drops)
  if not dropped.ok:
    detail = "could not trim the artifact schema: " & dropped.error.strip()
    return false
  true

proc fileDigest(path: string): string =
  try:
    "sha256:" & core_sha256.sha256Hex(readFile(path))
  except CatchableError:
    ""

proc copyScript(artifactPath: string; entries: seq[JournalEntry];
                extensionSql: Table[string, string];
                countPrunedAbove: int64): string =
  ## One script, one READ transaction on the store: the selected entries
  ## into a temporary table, then each journaled table's rows, the runs of
  ## the executions, the identity closure and the extension registry rows,
  ## copied into the attached artifact through primary keys. It ends by
  ## printing, per table, how many selected entries above
  ## ``countPrunedAbove`` found no row (pruned before export; an entry at
  ## or below it was counted by the export that first answered it), then
  ## how many event rows were copied.
  result = "pragma foreign_keys = off;\nattach database " &
    encodeText(artifactPath) & " as art;\nbegin;\n" &
    "create temp table sel (seq integer not null, table_name text not " &
    "null, host_id text not null, row_id text not null);\n"
  var i = 0
  while i < entries.len:
    var values: seq[string] = @[]
    for e in entries[i ..< min(i + sqlInsertChunk, entries.len)]:
      values.add("(" & $e.seq & ", " & encodeText(e.table) & ", " &
        encodeText(e.hostId) &
        ", " & encodeText(e.rowId) & ")")
    result.add("insert into temp.sel values " & values.join(", ") & ";\n")
    i += sqlInsertChunk
  # THE USERS ROWS: of every owner a copied run or execution names, since a
  # run or execution must name a row. The artifact's own owners' rows are
  # copied whole. A run copied as an execution's parent can name another
  # owner, whose identity this export has no consent to ship: that row
  # travels with no name, its first-seen time replaced by its earliest run
  # in the artifact, and its SID (if it is one) becomes a token, so all it
  # carries is what the run already holds.
  var owners = initOrderedSet[int64]()
  for e in entries:
    if e.owner.isSome:
      owners.incl(e.owner.get)
  result.add("create temp table owners (owner_uid integer primary key);\n")
  var ownerValues: seq[string] = @[]
  for owner in owners:
    ownerValues.add("(" & $owner & ")")
  if ownerValues.len > 0:
    result.add("insert into temp.owners values " & ownerValues.join(", ") &
      ";\n")
  var tables = initOrderedSet[string]()
  for e in entries:
    tables.incl(e.table)
  # Extension tables first get their shape in the artifact.
  for table in tables:
    if isExtensionTable(table) and extensionSql.hasKey(table):
      let ddl = extensionSql[table]
      let at = ddl.toLowerAscii.find("table")
      if at >= 0:
        result.add(ddl[0 ..< at + "table".len] & " art." &
          ddl[at + "table".len .. ^1].strip(leading = true) & ";\n")
  # Executions before their children, runs before their ends: the
  # artifact's own order does not matter to the hub (it orders inserts
  # itself), but a reader of the file sees the parent first.
  let order = @["runs", "executions", "run_ends", "execution_cpu_profiles",
                "execution_memory_profiles"]
  var copyOrder: seq[string] = @[]
  for t in order:
    if t in tables: copyOrder.add(t)
  if "benchmark_records" in tables:
    copyOrder.add("benchmark_records")
  for t in tables:
    if t notin copyOrder and isExtensionTable(t) and extensionSql.hasKey(t):
      copyOrder.add(t)
  for t in copyOrder:
    let key = keyColumn(t)
    result.add("insert or ignore into art." & t & " select x.* from main." &
      t & " x join temp.sel s on s.table_name = " & encodeText(t) &
      " and x.host_id = s.host_id and x." & key & " = s.row_id;\n")
  # A record's results travel with it.
  if "benchmark_records" in tables:
    result.add("insert or ignore into art.benchmark_results select x.* from " &
      "main.benchmark_results x join art.benchmark_records r on " &
      "r.host_id = x.host_id and r.record_id = x.record_id;\n")
  # The parent execution of every copied profile and extension row: the
  # journal may hold a child whose execution was journaled before it (and
  # already acknowledged) or never (it predates the journal). A child
  # shares its execution's owner and start, so the parent is as eligible.
  for t in copyOrder:
    if t notin ["executions", "runs", "run_ends", "benchmark_records"]:
      result.add("insert or ignore into art.executions select x.* from " &
        "main.executions x join art." & t & " c on c.host_id = x.host_id " &
        "and c.execution_id = x.execution_id;\n")
  # The runs of every copied execution and run end, and their closure.
  for t in ["executions", "run_ends"]:
    if t in tables:
      result.add("insert or ignore into art.runs select r.* from main.runs " &
        "r join art." & t & " c on c.host_id = r.host_id and c.run_id = " &
        "r.run_id;\n")
  result.add("""
insert or ignore into art.hosts select h.* from main.hosts h
  where h.host_id in (select host_id from temp.sel);
insert or ignore into art.users select u.* from main.users u
  where u.owner_uid in (select owner_uid from art.executions
                        union select owner_uid from art.runs
                        union select owner_uid from art.benchmark_records)
    and u.owner_uid in (select owner_uid from temp.owners);
insert or ignore into art.users (owner_uid, principal_kind, principal, name,
    first_seen_at_unix_millis, name_updated_at_unix_millis)
  select u.owner_uid, u.principal_kind, u.principal, null,
    (select min(r.started_at_unix_millis) from art.runs r
     where r.owner_uid = u.owner_uid), null from main.users u
  where u.owner_uid in (select owner_uid from art.executions
                        union select owner_uid from art.runs)
    and u.owner_uid not in (select owner_uid from temp.owners);
insert or ignore into art.host_hardware select hh.* from main.host_hardware hh
  where exists (select 1 from art.executions e where e.host_id = hh.host_id
                and e.hardware_id = hh.hardware_id)
     or exists (select 1 from art.benchmark_records b
                where b.host_id = hh.host_id
                and b.hardware_id = hh.hardware_id);
insert or ignore into art.hardware_identities select hi.* from
  main.hardware_identities hi
  where hi.hardware_id in (select hardware_id from art.host_hardware);
insert or ignore into art.tasks select t.* from main.tasks t
  where t.task_id in (select task_id from art.executions
                      union select task_id from art.benchmark_records);
insert or ignore into art.repositories select r.* from main.repositories r
  where r.repository_id in (select repository_id from art.tasks);
insert or ignore into art.projects select p.* from main.projects p
  where p.project_id in (select project_id from art.runs);
""")
  # Consent intervals and erasures, by their journal key: the row's current
  # state, so an interval journaled when it closed travels closed.
  for (t, timeColumn) in [("fleet_consent", "opened_at_unix_millis"),
                          ("fleet_erasure", "erased_before_unix_millis")]:
    if t in tables:
      result.add("insert or ignore into art." & t & " select x.* from main." &
        t & " x join temp.sel s on s.table_name = " & encodeText(t) &
        " and (x.owner_uid || '|' || x." & timeColumn & ") = s.row_id;\n")
  var extensionTables: seq[string] = @[]
  for t in copyOrder:
    if isExtensionTable(t):
      extensionTables.add(encodeText(t))
  if extensionTables.len > 0:
    result.add("insert or ignore into art.extension_registry select g.* " &
      "from main.extension_registry g where g.table_name in (" &
      extensionTables.join(", ") & ");\n")
  # The report: pruned per table, then the copied event rows.
  for t in tables:
    if t in consentTables:
      continue
    if t in copyOrder:
      let key = keyColumn(t)
      result.add("select 'pruned|' || hex(" & encodeText(t) & ") || '|' || " &
        "count(*) from temp.sel s where s.table_name = " & encodeText(t) &
        " and s.seq > " & $countPrunedAbove & " and not exists (select 1 " &
        "from main." & t & " x where x.host_id = s.host_id and x." & key &
        " = s.row_id);\n")
    else:
      # A journaled table this store no longer has: every entry is gone.
      result.add("select 'pruned|' || hex(" & encodeText(t) & ") || '|' || " &
        "count(*) from temp.sel s where s.table_name = " & encodeText(t) &
        " and s.seq > " & $countPrunedAbove & ";\n")
  var counts: seq[string] = @[]
  for t in copyOrder:
    counts.add("(select count(*) from art." & t & ")")
  # An artifact holding only an erasure still has to be sent.
  for t in consentTables:
    if t in tables:
      counts.add("(select count(*) from art." & t & ")")
  # Parenthesised: `||` binds tighter than `+`.
  result.add("select 'rows|' || (" & (if counts.len > 0: counts.join(" + ")
    else: "0") & ");\n")
  result.add("commit;\ndetach database art;\n")

proc extensionTableSql(path: string; ddl: var Table[string, string]): string =
  ## Each extension table's ``create table`` text, as the store holds it,
  ## into ``ddl``. "" when read, else why not: without it the copy skips
  ## every extension table, and the cursor would pass their rows.
  let outcome = runSqlite(path,
    "select hex(name) || '|' || hex(sql) from sqlite_master where type = " &
    "'table' and substr(name, 1, " & $extensionTablePrefix.len & ") = " &
    encodeText(extensionTablePrefix) & ";")
  if not outcome.ok:
    return outcome.error.strip()
  for line in outcome.lines:
    let f = line.split('|')
    if f.len == 2:
      let name = hexText(f[0])
      if isPlainIdentifier(name):
        ddl[name] = hexText(f[1])
  ""

type ArtifactFileCreator* = proc (path: string): string {.nimcall, gcsafe.}
  ## Creates ``path`` EMPTY with access for the exporting account only, ""
  ## on success or why not. The daemon passes its store-file creator, so
  ## an artifact is that narrow from its first instant on every platform
  ## (a Windows DACL is part of the create), not narrowed afterwards.

proc exportSince*(store: ObservationStore; owners: FleetOwners;
                  maxEntries: int; spoolDir: string;
                  nowUnixMillis: int64;
                  createFile: ArtifactFileCreator = nil): FleetExport =
  ## ``ExportSince``: the entries after the acknowledged cursor, up to
  ## ``maxEntries`` (``defaultExportEntries`` when 0 or less, and never
  ## more than ``maxExportEntries``), written as one artifact per consent
  ## class present. Never raises.
  ##
  ## NOT REENTRANT for one spool directory: it sweeps the ``.partial``
  ## files it finds there, so a caller that may run two at once (the
  ## daemon's connection workers) serializes them.
  result.ok = false
  let limit = if maxEntries > 0: min(maxEntries, maxExportEntries)
              else: defaultExportEntries
  let status = store.fleetStatus()
  if not status.ok:
    result.detail = "fleet state unreadable: " & status.detail
    return
  # AN EXPORT RESTS ON COMPLETE READS OR DOES NOT HAPPEN: every read below
  # that fails refuses it, so nothing is written and the cursor stays.
  if status.unshippedPrunedFailure.len > 0:
    result.detail = "could not read the unshipped-pruned counters: " &
      status.unshippedPrunedFailure
    return
  var entries: seq[JournalEntry] = @[]
  var detail = ""
  if not readEntries(store.path, status.ackedSeq, limit + 1, entries,
      detail):
    result.detail = "could not read the ship journal: " & detail
    return
  result.remaining = entries.len > limit
  if entries.len > limit:
    entries.setLen(limit)
  result.unshippedPrunedUnparsed = status.unshippedPrunedUnparsed
  if entries.len == 0:
    result.ok = true
    result.unshippedPruned = status.unshippedPruned
    return
  result.firstSeq = entries[0].seq
  result.lastSeq = entries[^1].seq

  # WHO IS ELIGIBLE: the service and agent class by `[fleet]`, a person by
  # an interval that contains the row's start. Everyone else's entries are
  # passed without a trace beyond the cursor.
  var candidates = initHashSet[int64]()
  for e in entries:
    if e.owner.isSome:
      candidates.incl(e.owner.get)
  var namedServices = initHashSet[int64]()
  var ownersFailure = ""
  let service = serviceOwners(store.path, owners, candidates, namedServices,
    ownersFailure)
  if ownersFailure.len > 0:
    result.detail = "could not read the owner names: " & ownersFailure
    return
  var intervals = initTable[int64, seq[(int64, Option[int64])]]()
  let consentFailure = consentIntervals(store.path, intervals)
  if consentFailure.len > 0:
    result.detail = "could not read the consent intervals: " & consentFailure
    return
  # An erasure is a condition on every owner, listed or consenting: a row
  # erased once never ships again, whatever the cursor or a backfill holds.
  # Nothing is written and the cursor stays when they cannot be read: the
  # shipper sees a failure and tries again (`erasures`).
  var erasedBefore = initTable[int64, int64]()
  let erasureFailure = erasures(store.path, erasedBefore)
  if erasureFailure.len > 0:
    result.detail = "could not read the fleet erasures: " & erasureFailure
    return
  var underErasedRuns = initHashSet[string]()
  if erasedBefore.len > 0 and entries.len > 0:
    let runFailure = erasedRunExecutions(store.path, entries[0].hostId,
      erasedBefore, underErasedRuns)
    if runFailure.len > 0:
      result.detail = "could not read the executions under an erased " &
        "run: " & runFailure
      return
  var byClass: array[ConsentClass, seq[JournalEntry]]
  for e in entries:
    if e.owner.isNone:
      continue
    if e.table in consentTables:
      # By the owner's class alone: an interval or an erasure is never
      # inside an interval nor after an erasure.
      byClass[(if e.owner.get in service: consentService
        else: consentPerson)].add(e)
      continue
    if erased(erasedBefore, e.owner.get, e.startedAt):
      continue
    if e.table notin ["runs", "run_ends", "benchmark_records"] and
        e.rowId in underErasedRuns:
      continue
    if e.owner.get in service:
      byClass[consentService].add(e)
    elif consented(intervals, e.owner.get, e.startedAt):
      byClass[consentPerson].add(e)

  try:
    # Restricting the spool is the CALLER's (the daemon's `store_files`),
    # which can prove it on every platform; a caller without one gets a
    # plain directory.
    createDir(spoolDir)
  except CatchableError as error:
    result.detail = "cannot prepare the spool directory " & spoolDir & ": " &
      error.msg
    return
  # A `.partial` file is an artifact an earlier export did not finish, so
  # possibly not yet redacted: it is never sent, and goes now.
  try:
    for kind, file in walkDir(spoolDir):
      # `.partial`, and SQLite's `.partial-journal` / `-wal` beside it.
      if kind == pcFile and partialSuffix in extractFilename(file):
        removeFile(file)
  except CatchableError as error:
    result.detail = "cannot clear the spool directory " & spoolDir & ": " &
      error.msg
    return

  # On any failure below, nothing this export wrote stays behind: the
  # shipper is told of no artifact, so it would never delete one.
  proc discardWritten(artifacts: var seq[FleetArtifact]; partial: string) =
    for artifact in artifacts:
      try: removeFile(artifact.path)
      except CatchableError: discard
    artifacts = @[]
    if partial.len > 0:
      try: removeFile(partial)
      except CatchableError: discard

  var extensionSql = initTable[string, string]()
  let ddlFailure = extensionTableSql(store.path, extensionSql)
  if ddlFailure.len > 0:
    result.detail = "could not read the extension tables' shape: " &
      ddlFailure
    return
  var pruned = initOrderedTable[string, int64]()
  for consentClass in ConsentClass:
    let selected = byClass[consentClass]
    if selected.len == 0:
      continue
    let finalPath = spoolDir / (selected[0].hostId & "-" &
      $result.firstSeq & "-" & $result.lastSeq & "-" & $consentClass &
      ".sqlite")
    let artifactPath = finalPath & partialSuffix
    var failure = ""
    if createFile != nil:
      failure = createFile(artifactPath)
      if failure.len > 0:
        result.detail = "could not create the artifact: " & failure
        discardWritten(result.artifacts, artifactPath)
        return
    if not createArtifactSchema(artifactPath, failure):
      result.detail = failure
      discardWritten(result.artifacts, artifactPath)
      return
    let copied = runSqlite(store.path, copyScript(artifactPath, selected,
      extensionSql, status.lastExportedSeq))
    if not copied.ok:
      result.detail = "could not copy the rows: " & copied.error.strip()
      discardWritten(result.artifacts, artifactPath)
      return
    var rows = 0'i64
    for line in copied.lines:
      let f = line.split('|')
      if f.len == 3 and f[0] == "pruned":
        let table = hexText(f[1])
        let count = optInt(f[2]).get(0)
        if count > 0:
          pruned[table] = pruned.getOrDefault(table) + count
      elif f.len == 2 and f[0] == "rows":
        rows = optInt(f[1]).get(0)
    if rows == 0:
      # Every selected row was pruned before export: nothing to send.
      try: removeFile(artifactPath)
      except CatchableError: discard
      continue
    # A person's benchmark record travels without the job's token, which
    # names the repository and the GitHub account that triggered the job,
    # and without the free text of its results: such a record is never
    # attested, and is history only (docs/database.md, "Benchmark records").
    if consentClass == consentPerson:
      let trimmed = runSqlite(artifactPath, "update benchmark_records set " &
        "oidc_jwt = null, oidc_jti = null;\nupdate benchmark_results set " &
        "extra = null;")
      if not trimmed.ok:
        result.detail = "could not trim the benchmark records: " &
          trimmed.error.strip()
        discardWritten(result.artifacts, artifactPath)
        return
    # The service class ships under `ci`, which keeps what the fleet's
    # dashboards group by and the service accounts' names; a person's rows
    # under `default`. The hub's floors hold each class to its policy.
    let policy = if consentClass == consentService: rpCi else: rpDefault
    var keepNames: seq[int64] = @[]
    var classOwners: seq[int64] = @[]
    for e in selected:
      if e.owner.isSome and e.owner.get notin classOwners:
        classOwners.add(e.owner.get)
      if consentClass == consentService and e.owner.isSome and
          e.owner.get in namedServices and e.owner.get notin keepNames:
        keepNames.add(e.owner.get)
    let report = redactArtifactInPlace(artifactPath, policy, [
      ("artifact.format", fleetArtifactFormat),
      ("artifact.consent_class", $consentClass),
      ("artifact.host_id", selected[0].hostId),
      ("artifact.first_seq", $result.firstSeq),
      ("artifact.last_seq", $result.lastSeq),
      ("artifact.created_at_unix_millis", $nowUnixMillis)],
      keepOwnerNames = keepNames, classOwners = classOwners)
    if report.outcome != xoExported:
      result.detail = "could not redact the artifact: " & report.detail
      discardWritten(result.artifacts, artifactPath)
      return
    # Redacted and compacted: only now under the name the shipper sends.
    try:
      moveFile(artifactPath, finalPath)
    except CatchableError as error:
      result.detail = "could not publish the artifact " & finalPath & ": " &
        error.msg
      discardWritten(result.artifacts, artifactPath)
      return
    var size = 0'i64
    try: size = getFileSize(finalPath)
    except CatchableError: discard
    result.artifacts.add(FleetArtifact(consentClass: consentClass,
      policy: policy, path: finalPath, sizeBytes: size,
      digest: fileDigest(finalPath), rows: rows))

  # THE COUNTERS AS OF THIS EXPORT, decided BEFORE the write: the ones read
  # at the start (`status`, whose failure already refused the export) plus
  # what this export counts. The export is the counters' only writer, and
  # two exports of one store never overlap: the daemon, their only caller,
  # runs each inside `fleetLock` (`handleFleetRequest`), which no other
  # export can pass until this one has written. So this is what the write
  # leaves, and nothing is read after it: a read that failed there would
  # leave the range recorded and its counts unsent.
  var totals = initTable[string, int64]()
  for (table, rows) in status.unshippedPruned:
    totals[table] = rows
  for table, rows in pruned:
    totals[table] = totals.getOrDefault(table, 0) + rows
  var totalTables: seq[string] = @[]
  for table in totals.keys:
    totalTables.add(table)
  totalTables.sort()
  for table in totalTables:
    result.unshippedPruned.add((table, totals[table]))

  # THE ONE WRITE: the range answered, and the pruned counts, in a short
  # transaction of its own after the read.
  var sql = "begin immediate;\ninsert into fleet_shipping (id) values (1) " &
    "on conflict (id) do nothing;\nupdate fleet_shipping set " &
    "last_exported_seq = max(last_exported_seq, " & $result.lastSeq &
    ") where id = 1;\n"
  var tables: seq[string] = @[]
  for table in pruned.keys:
    tables.add(table)
  tables.sort()
  for table in tables:
    sql.add("insert into fleet_unshipped_pruned (table_name, row_count) " &
      "values (" & encodeText(table) & ", " & $pruned[table] & ") on " &
      "conflict (table_name) do update set row_count = row_count + " &
      "excluded.row_count;\n")
  sql.add("commit;\n")
  if not store.runStatement(sql):
    result.detail = "could not record the export: " & store.lastError
    result.unshippedPruned = @[]
    discardWritten(result.artifacts, "")
    return
  result.ok = true
