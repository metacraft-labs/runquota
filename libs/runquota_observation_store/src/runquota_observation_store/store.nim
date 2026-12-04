## The RunQuota observation store: one durable, immutable row per executed
## process, with the host and hardware dimension, ambient load, and a
## registry for product-owned extension tables.
##
## Repository posture: ``docs/database.md``.
##
## Two rules shape every entry point below.
##
## * **Degrade, never fail.** Nothing here raises. A missing
##   SQLite library, a corrupt file, an unwritable directory, or a database
##   written by a newer RunQuota all produce a store whose ``status`` is not
##   ``ssOpen`` and whose ``report`` says why. Callers check
##   ``captureEnabled`` and carry on; a build or a test run MUST NOT fail
##   because observation is unavailable.
## * **Immutable rows.** ``executions`` carries a ``before update``
##   trigger that aborts. There is deliberately no update entry point, and
##   the trigger holds even for a client using ``sqlite3`` directly.

import std/[options, os, strutils, tables]

import ./hardware, ./ids, ./schema, ./sqlite_cli, ./types

export types
export ids
export hardware
export schema.spineSchemaVersion, schema.spineTableNames,
  schema.cpuProfileTable, schema.memoryProfileTable, schema.runEndsTable

const libraryName* = "runquota_observation_store"

type
  ObservationStore* = ref object
    path*: string
    status*: StoreStatus
    report*: string
    schemaVersion*: int64
    lastError*: string
      ## The most recent rejected write. A rejected row is the caller's
      ## problem; it does not turn capture off.
    registryReads*: int64
      ## How many times the extension registry has been read FROM THE
      ## DATABASE, which means how many registry reads were made to
      ## answer "what does this store know about this extension".
      ##
      ## IT IS A COUNTER BECAUSE THE DEFECT IT BOUNDS IS INVISIBLE
      ## OTHERWISE. Reading the registry once per declaration is the design;
      ## reading it once per extension ROW is a database read per
      ## observed execution, and the two produce byte-identical stores. Only
      ## a count can tell them apart from outside the daemon, and the
      ## regression test asserts on this rather than on a stopwatch.
    knownExtensions*: Table[string, ExtensionRegistryRow]
      ## What THIS PROCESS has established about the registry, by reading
      ## it. Not a cache in front of the database in general: see
      ## `knownExtensionRegistryEntry` for the one question it answers and
      ## why answering it from memory is sound.

proc libraryInfo*(): LibraryInfo =
  LibraryInfo(name: libraryName)

proc captureEnabled*(store: ObservationStore): bool =
  not store.isNil and store.status == ssOpen

proc oneLine(text: string): string =
  ## Folds every embedded newline out of a report.
  ##
  ## ``report`` IS ONE LINE, ALWAYS, for the same reason ``HostIdentity``'s
  ## is: the daemon prints it as one of a FIXED number of startup lines and
  ## a reader consumes that output by count, so a report that is silently
  ## two lines leaves every reader of the next one blocked or misaligned.
  ##
  ## The sources that embed one are real and reached by the default
  ## configuration, not by an exotic one. ``OSError.msg`` on macOS is two
  ## lines -- the message and an "Additional info:" line -- and it is what
  ## an unprovisionable parent directory produces; ``sqlite3``'s stderr is
  ## multi-line whenever it reports more than one thing. Folding here
  ## rather than at each construction site is what makes the guarantee
  ## hold for the branches added later, too.
  var parts: seq[string] = @[]
  for line in text.splitLines:
    let trimmed = line.strip()
    if trimmed.len > 0:
      parts.add(trimmed)
  parts.join(" ")

proc degrade(store: ObservationStore; status: StoreStatus; report: string) =
  store.status = status
  store.report = oneLine(report)

# ---------------------------------------------------------------------------
# Opening, integrity, and migration
# ---------------------------------------------------------------------------

proc readUserVersion(path: string; version: var int64; detail: var string): bool =
  let outcome = runSqlite(path, "pragma user_version;")
  if not outcome.ok:
    detail = outcome.error.strip()
    return false
  let text = outcome.output.strip()
  try:
    version = parseBiggestInt(text)
    true
  except ValueError:
    detail = "unreadable user_version: " & text
    false

proc integrityDetail(path: string): string =
  ## Empty string means the database is intact. Anything else is the
  ## reason it is not, reported verbatim rather than repaired.
  let outcome = runSqlite(path, "pragma quick_check;")
  if not outcome.ok:
    let detail = outcome.error.strip()
    return if detail.len > 0: detail else: "quick_check failed"
  let text = outcome.output.strip()
  if text != "ok":
    return "quick_check reported: " & text
  ""

proc missingSpineTables(path: string): seq[string] =
  var quoted: seq[string] = @[]
  for name in spineTableNames:
    quoted.add(encodeText(name))
  let outcome = runSqlite(path,
    "select name from sqlite_master where type = 'table' and name in (" &
      quoted.join(", ") & ") order by name;")
  if not outcome.ok:
    return @spineTableNames
  var present: seq[string] = @[]
  for line in outcome.output.splitLines():
    if line.len > 0:
      present.add(line)
  for name in spineTableNames:
    if name notin present:
      result.add(name)

proc applyMigrations(store: ObservationStore; fromVersion: int64): bool =
  var current = fromVersion
  while current < spineSchemaVersion:
    let step = migrations[int(current)]
    let outcome = runSqlite(store.path,
      "begin immediate;\n" & step & "\npragma user_version = " &
        $(current + 1) & ";\ncommit;")
    if not outcome.ok:
      store.degrade(ssUnwritable,
        "runquota observation store " & store.path & ": migration to schema " &
          $(current + 1) & " failed: " & outcome.error.strip() &
          "; capture disabled")
      return false
    current += 1
  store.schemaVersion = current
  true

proc pendingObservationStore*(path: string): ObservationStore =
  ## A store whose open has not happened yet: ``ssVerifying``, capture off.
  ## For a caller that runs ``openObservationStore`` somewhere it can afford
  ## to wait -- the daemon does it on a thread of its own, so that a large
  ## store's ``quick_check`` does not keep its endpoint unbound -- and needs
  ## something honest to hold in the meantime. Never touches ``path``.
  ObservationStore(path: path, status: ssVerifying,
    report: "runquota observation store " & path &
      ": verifying; capture starts once the store has been checked",
    schemaVersion: -1)

proc openObservationStore*(path: string; createParent = true): ObservationStore =
  ## Opens (creating if necessary) the store at ``path``. Never raises.
  ##
  ## ``createParent = false`` is for a store that lives in a PROVISIONED
  ## directory -- the daemon's default, beside the host identity in the
  ## host-wide state directory, which the install step creates and the daemon
  ## never does (`docs/database.md`). A missing parent then disables capture
  ## and says why, instead of being created by whoever started first. It
  ## used to be created regardless; on POSIX that failed for an unprivileged
  ## daemon and so looked like the rule was being kept, and on Windows, where
  ## `C:\ProgramData` lets any user create a subdirectory, the daemon made
  ## the host-wide state directory itself, with whatever ACL it inherited.
  result = ObservationStore(path: path, status: ssOpen, report: "",
                            schemaVersion: -1)
  if path.len == 0:
    result.degrade(ssDisabled,
      "runquota observation store: no path configured; capture disabled")
    return
  if not sqliteToolAvailable():
    result.degrade(ssNoSqliteTool,
      "runquota observation store " & path & ": " & sqliteLibraryReport() &
        "; capture disabled")
    return
  let parent = path.parentDir
  if parent.len > 0 and not dirExists(parent) and not createParent:
    result.degrade(ssUnwritable,
      "runquota observation store " & path & ": " & parent &
        " does not exist; it is created by the install step, never by the " &
        "daemon; capture disabled")
    return
  if parent.len > 0 and not dirExists(parent):
    try:
      createDir(parent)
    except CatchableError as error:
      result.degrade(ssUnwritable,
        "runquota observation store " & path & ": cannot create " & parent &
          ": " & error.msg & "; capture disabled")
      return

  let existed = fileExists(path)
  if existed:
    let detail = integrityDetail(path)
    if detail.len > 0:
      result.degrade(ssCorrupt,
        "runquota observation store " & path &
          ": database is corrupt and was left untouched (" & detail &
          "); capture disabled")
      return

  var version: int64
  var detail = ""
  if not readUserVersion(path, version, detail):
    result.degrade(ssCorrupt,
      "runquota observation store " & path &
        ": schema version is unreadable (" & detail &
        "); capture disabled")
    return

  if version > spineSchemaVersion:
    result.schemaVersion = version
    result.degrade(ssRefusedNewer,
      "runquota observation store " & path & ": refusing to open schema " &
        $version & ", this build understands at most " & $spineSchemaVersion &
        "; the database was not modified and capture is disabled")
    return

  if version < spineSchemaVersion:
    if not result.applyMigrations(version):
      return
  else:
    result.schemaVersion = version

  let missing = missingSpineTables(path)
  if missing.len > 0:
    result.degrade(ssCorrupt,
      "runquota observation store " & path & ": schema " &
        $result.schemaVersion & " is missing table(s) " & missing.join(", ") &
        "; capture disabled")
    return

  let walOutcome = runSqlite(path, "pragma journal_mode = wal;")
  if not walOutcome.ok:
    result.degrade(ssUnwritable,
      "runquota observation store " & path & ": cannot enable WAL (" &
        walOutcome.error.strip() & "); capture disabled")
    return
  result.report = "runquota observation store " & path & ": schema " &
    $result.schemaVersion & "; capture enabled"

proc backupTo*(store: ObservationStore; destination: string): bool =
  ## Copies a consistent snapshot while writers stay live. ``VACUUM INTO``
  ## takes a read transaction, so the copy is usable standalone and the
  ## daemon does not have to stop.
  if not store.captureEnabled:
    return false
  if fileExists(destination):
    return false
  runSqlite(store.path, "vacuum into " & encodeText(destination) & ";").ok

# ---------------------------------------------------------------------------
# Values. Every row value is BOUND to its statement, never spliced into SQL
# text: the rows are observations clients reported, and a value that never
# becomes SQL cannot be read as SQL.
# ---------------------------------------------------------------------------

proc optText(value: Option[string]): SqlValue =
  if value.isNone: sqlNull() else: sqlText(value.get)

proc optInt(value: Option[int64]): SqlValue =
  if value.isNone: sqlNull() else: sqlInt(value.get)

proc decodeOptText(field: string): Option[string] =
  if field.isNullField: none(string) else: some(decodeText(field))

proc decodeOptInt(field: string): Option[int64] =
  if field.isNullField: none(int64) else: some(parseBiggestInt(field))

# ---------------------------------------------------------------------------
# Statement builders. Column order is written once per table and reused by
# both the insert and the select, so the two cannot drift apart.
# ---------------------------------------------------------------------------

const
  hostColumns = ["host_id", "created_at_unix_millis", "last_boot_id"]

  hostProfileColumns = [
    "host_id", "profile_id", "profile_hash", "valid_from_unix_millis",
    "valid_to_unix_millis", "cpu_model", "physical_cores", "logical_cores",
    "ram_bytes", "swap_bytes", "disk_class", "fs_type", "arch", "os",
    "os_version", "kernel_version", "virtualization", "cpu_share_group"]

  runColumns = [
    "run_id", "host_id", "tool", "tool_version", "invocation_kind",
    "started_at_unix_millis", "finished_at_unix_millis", "exit_status",
    "workspace_id", "profile", "git_commit", "git_branch",
    "capture_completeness", "dropped_observations", "project", "entry_point"]

  executionColumns = [
    "execution_id", "host_id", "host_profile_id", "run_id",
    "command_stats_id", "lease_id", "started_at_unix_millis",
    "finished_at_unix_millis", "duration_millis", "exit_status",
    "termination", "attempt", "retry_of", "peak_rss_bytes",
    "cpu_user_millis", "cpu_sys_millis", "max_processes",
    "major_page_faults", "io_read_bytes", "io_write_bytes",
    "capture_completeness", "dropped_observations", "owner_uid",
    "requested_at_unix_millis", "cpu_granted_milli", "after_execution_ids"]

  ambientColumns = [
    "host_id", "sampled_at_unix_millis", "cpu_busy_pct",
    "mem_available_bytes", "swap_in_rate", "io_queue_depth", "load_avg_1m",
    "self_cpu_pct", "self_rss_bytes", "foreign_cpu_pct", "foreign_rss_bytes"]

  extensionColumns = [
    "extension_id", "schema_version", "owner", "table_name",
    "registered_at_unix_millis"]

proc placeholders(count: int): string =
  for i in 0 ..< count:
    if i > 0:
      result.add(", ")
    result.add("?")

proc insertBound(table: string; columns: openArray[string];
                 values: openArray[SqlValue]; verb = "insert"): BoundStatement =
  bound(verb & " into " & table & " (" & columns.join(", ") & ") values (" &
    placeholders(values.len) & ")", values)

proc insertStatement(table: string; columns: openArray[string];
                     values: openArray[SqlValue]): string =
  ## The byte form (``encodeBound``) of one insert with bound values.
  encodeBound(insertBound(table, columns, values))

proc hostValues(row: HostRow): seq[SqlValue] =
  @[sqlText(row.hostId), sqlInt(row.createdAtUnixMillis),
    sqlText(row.lastBootId)]

proc hostProfileValues(row: HostProfileRow): seq[SqlValue] =
  @[sqlText(row.hostId), sqlText(row.profileId),
    sqlText(row.profileHash), sqlInt(row.validFromUnixMillis),
    optInt(row.validToUnixMillis), sqlText(row.cpuModel),
    sqlInt(row.physicalCores), sqlInt(row.logicalCores),
    sqlInt(row.ramBytes), sqlInt(row.swapBytes),
    sqlText($row.diskClass), sqlText(row.fsType), sqlText(row.arch),
    sqlText(row.os), sqlText(row.osVersion),
    sqlText(row.kernelVersion), sqlText(row.virtualization),
    sqlText(row.cpuShareGroup)]

proc runValues(row: RunRow): seq[SqlValue] =
  @[sqlText(row.runId), sqlText(row.hostId), sqlText(row.tool),
    sqlText(row.toolVersion), sqlText(row.invocationKind),
    sqlInt(row.startedAtUnixMillis),
    optInt(row.finishedAtUnixMillis), optInt(row.exitStatus),
    optText(row.workspaceId), optText(row.profile),
    optText(row.gitCommit), optText(row.gitBranch),
    sqlText($row.captureCompleteness), sqlInt(row.droppedObservations),
    optText(row.project), optText(row.entryPoint)]

proc afterText*(ids: Option[seq[string]]): Option[string] =
  ## ``executions.after_execution_ids``: comma-separated, '' for a declared
  ## empty list, NULL for none declared. Execution ids are opaque and never
  ## contain a comma (``ids.opaqueId``).
  if ids.isNone: none(string) else: some(ids.get.join(","))

proc parseAfterText*(text: Option[string]): Option[seq[string]] =
  if text.isNone:
    return none(seq[string])
  var ids: seq[string] = @[]
  for part in text.get.split(','):
    if part.len > 0:
      ids.add(part)
  some(ids)

proc executionValues(row: ExecutionRow): seq[SqlValue] =
  @[sqlText(row.executionId), sqlText(row.hostId),
    optText(row.hostProfileId), sqlText(row.runId),
    sqlText(row.commandStatsId), optInt(row.leaseId),
    sqlInt(row.startedAtUnixMillis), sqlInt(row.finishedAtUnixMillis),
    sqlInt(row.durationMillis), sqlInt(row.exitStatus),
    sqlText($row.termination), sqlInt(row.attempt),
    optText(row.retryOf), sqlInt(row.peakRssBytes),
    optInt(row.cpuUserMillis), optInt(row.cpuSysMillis),
    sqlInt(row.maxProcesses), sqlInt(row.majorPageFaults),
    optInt(row.ioReadBytes), optInt(row.ioWriteBytes),
    sqlText($row.captureCompleteness), sqlInt(row.droppedObservations),
    optInt(row.ownerUid), optInt(row.requestedAtUnixMillis),
    optInt(row.cpuGrantedMilli), optText(afterText(row.afterExecutionIds))]

proc ambientValues(row: AmbientSampleRow): seq[SqlValue] =
  @[sqlText(row.hostId), sqlInt(row.sampledAtUnixMillis),
    sqlFloat(row.cpuBusyPct), sqlInt(row.memAvailableBytes),
    sqlFloat(row.swapInRate), sqlFloat(row.ioQueueDepth),
    sqlFloat(row.loadAvg1m), sqlFloat(row.selfCpuPct),
    sqlInt(row.selfRssBytes), sqlFloat(row.foreignCpuPct),
    sqlInt(row.foreignRssBytes)]

proc extensionValues(row: ExtensionRegistryRow): seq[SqlValue] =
  @[sqlText(row.extensionId), sqlInt(row.schemaVersion),
    sqlText(row.owner), sqlText(row.tableName),
    sqlInt(row.registeredAtUnixMillis)]

proc isRejection(error: string): bool =
  ## A row the schema refused, as opposed to a store that has stopped
  ## working. The first is the caller's mistake and must not disable
  ## capture for everyone else; the second must.
  let lowered = error.toLowerAscii
  "constraint" in lowered or "datatype mismatch" in lowered

proc isContention*(error: string): bool =
  ## SQLite gave up waiting for another writer (``SQLITE_BUSY``, "database
  ## is locked", after the 5 s busy timeout) or hit a table lock. The store
  ## is healthy; somebody else -- above all a retention delete -- held the
  ## write lock for longer than the caller could wait. That is a transient
  ## condition of THIS statement, not a verdict on the file: the caller
  ## gets ``false`` and ``lastError`` and may retry, and capture stays on
  ## for everyone else (degrade-never-fail degrades a store that cannot be written, not
  ## one that was busy).
  "is locked" in error.toLowerAscii

proc execute(store: ObservationStore; sql: string): bool =
  ## Runs ``sql`` when capture is enabled. Never raises. A store that has
  ## stopped accepting writes degrades to no capture so the next caller
  ## stops paying for it.
  if not store.captureEnabled:
    return false
  let outcome = runSqlite(store.path, sql)
  if not outcome.ok:
    store.lastError = outcome.error.strip()
    if not isRejection(store.lastError) and
        not isContention(store.lastError):
      store.degrade(ssUnwritable,
        "runquota observation store " & store.path & ": write failed (" &
          store.lastError & "); capture disabled")
    return false
  true

proc executeDeclaration*(store: ObservationStore;
                         guarded, after, table: string): bool =
  ## Runs one extension declaration as one transaction: ``guarded`` -- the
  ## DDL RunQuota composed from the declaration's steps -- under the guard
  ## that admits only ``table``'s own DDL, then ``after`` (the shape gate,
  ## the registry write and the commit). Never raises.
  ##
  ## A FAILED DECLARATION NEVER DEGRADES THE STORE. It rolls back whole and
  ## is the declaring client's refusal; every other table stays readable
  ## and writable: one client's mistaken declaration must never stop the
  ## store answering for everyone else. ``lastError`` says why, for the
  ## outcome.
  if not store.captureEnabled:
    return false
  let outcome = runGuardedDeclaration(store.path, "begin immediate;\n",
    guarded, after, table)
  if not outcome.ok:
    store.lastError = outcome.error.strip()
    return false
  true

proc insertHost*(store: ObservationStore; row: HostRow): bool =
  store.execute(insertStatement("hosts", hostColumns, hostValues(row)))

proc insertHostProfile*(store: ObservationStore; row: HostProfileRow): bool =
  store.execute(insertStatement("host_profiles", hostProfileColumns,
    hostProfileValues(row)))

proc insertRun*(store: ObservationStore; row: RunRow): bool =
  store.execute(insertStatement("runs", runColumns, runValues(row)))

proc insertExecution*(store: ObservationStore; row: ExecutionRow): bool =
  store.execute(insertStatement("executions", executionColumns,
    executionValues(row)))

proc insertAmbientSample*(store: ObservationStore;
                          row: AmbientSampleRow): bool =
  store.execute(insertStatement("ambient_samples", ambientColumns,
    ambientValues(row)))

proc registerExtension*(store: ObservationStore;
                        row: ExtensionRegistryRow): bool =
  store.execute(insertStatement("extension_registry", extensionColumns,
    extensionValues(row)))

proc runInsertStatement*(row: RunRow): string =
  ## One run's insert, on its own, in the byte form of a bound statement
  ## (``sqlite_inproc.encodeBound``). ``insert or ignore`` because several
  ## executions share a run and the row may already exist.
  ##
  ## Exposed per-row because the background writer's queue holds BYTES rather
  ## than rows -- see the note at the head of ``writer.nim`` -- so the
  ## statement is composed on the thread that recorded the observation.
  encodeBound(insertBound("runs", runColumns, runValues(row),
    verb = "insert or ignore"))

proc runEndInsertStatement*(hostId, runId: string; endedAtUnixMillis: int64;
                            droppedObservations: int64): string =
  ## The run's END RECORD (``run_ends``, schema 10) in the byte form: the
  ## losses of the run's observations the daemon counted, written once,
  ## when the run ends. ``degraded`` when anything was lost, ``complete``
  ## otherwise -- the daemon has no other verdict to give.
  ##
  ## WRITTEN ONLY BESIDE AN EXISTING ``runs`` ROW. A run whose own row was
  ## refused at a full queue, or rolled back with its batch, has nothing to
  ## end and nothing a reader could find it by; the foreign key would abort
  ## the transaction and take every other run's end record with it. The
  ## ``where exists`` makes that run's end a no-op instead. ``or ignore``
  ## because the record is written once and a second one changes nothing.
  let dropped = max(0'i64, droppedObservations)
  let completeness = if dropped > 0: ccDegraded else: ccComplete
  encodeBound(bound("insert or ignore into " & runEndsTable &
    " (host_id, run_id, ended_at_unix_millis, capture_completeness," &
    " dropped_observations) select ?, ?, ?, ?, ? where exists (select 1" &
    " from runs where host_id = ? and run_id = ?)",
    sqlText(hostId), sqlText(runId), sqlInt(endedAtUnixMillis),
    sqlText($completeness), sqlInt(dropped), sqlText(hostId), sqlText(runId)))

proc runVerdictJoin*(runAlias, endAlias: string): string =
  ## The join that brings a run's end record beside its ``runs`` row. LEFT,
  ## because a run whose end the daemon never saw has none and is still a
  ## run.
  " left join " & runEndsTable & " " & endAlias & " on " & endAlias &
    ".host_id = " & runAlias & ".host_id and " & endAlias & ".run_id = " &
    runAlias & ".run_id"

proc runVerdictCompleteness*(runAlias, endAlias: string): string =
  ## A RUN'S VERDICT IS ITS ``runs`` ROW AND ITS ``run_ends`` ROW READ
  ## TOGETHER, and every reader that reports or filters on it reads it
  ## through here. The ``runs`` row was
  ## written when the run began and is immutable, so on its own it says
  ## only what was known then. The worse of the two wins: ``degraded`` over
  ## ``sampled`` over ``complete``. A missing end record compares as NULL
  ## and never wins.
  "(case when " & endAlias & ".capture_completeness = 'degraded' or " &
    runAlias & ".capture_completeness = 'degraded' then 'degraded' when " &
    endAlias & ".capture_completeness = 'sampled' or " & runAlias &
    ".capture_completeness = 'sampled' then 'sampled' else " & runAlias &
    ".capture_completeness end)"

proc runVerdictDropped*(runAlias, endAlias: string): string =
  ## The drops behind ``runVerdictCompleteness``: the two rows' counts
  ## summed. They never count the same loss twice -- the ``runs`` row's is
  ## what was known when it was written, the end record's what the daemon
  ## lost afterwards.
  "(" & runAlias & ".dropped_observations + coalesce(" & endAlias &
    ".dropped_observations, 0))"

proc cpuProfileBytes*(samples: openArray[uint16]): string =
  ## The ``samples`` column: little-endian u16, as the blob's bytes.
  for value in samples:
    result.add(char(value and 0xff'u16))
    result.add(char(value shr 8))

proc executionInsertStatement*(row: ExecutionRow): string =
  ## One execution's insert, and its CPU profile's when it has one, in the
  ## byte form. Same reason as ``runInsertStatement``.
  ##
  ## THE PROFILE TRAVELS IN THE SAME QUEUE ENTRY, so the writer queues,
  ## counts and commits the pair as one observation: a profile can never
  ## reach the store without its execution, and its foreign key is
  ## satisfied by the statement before it.
  result = insertStatement("executions", executionColumns, executionValues(row))
  if row.cpuProfileIntervalMillis > 0 and row.cpuProfileSamples.len > 0:
    result.add(insertStatement(cpuProfileTable,
      ["host_id", "execution_id", "interval_ms", "samples", "source"],
      [sqlText(row.hostId), sqlText(row.executionId),
       sqlInt(row.cpuProfileIntervalMillis),
       sqlBlob(cpuProfileBytes(row.cpuProfileSamples)),
       sqlText("client-tree")]))
  # THE MEMORY PROFILE IN THE SAME ENTRY, for the same reason (schema 8).
  if row.memoryProfileIntervalMillis > 0 and row.memoryProfileSamples.len > 0:
    result.add(insertStatement(memoryProfileTable,
      ["host_id", "execution_id", "interval_ms", "samples", "source"],
      [sqlText(row.hostId), sqlText(row.executionId),
       sqlInt(row.memoryProfileIntervalMillis),
       sqlBlob(cpuProfileBytes(row.memoryProfileSamples)),
       sqlText("client-tree")]))

proc batchStatement*(runs: openArray[RunRow];
                     executions: openArray[ExecutionRow];
                     extensionInserts: openArray[string] = []): string =
  ## A drained queue's statements, in the byte form, which ``runSqlite``
  ## runs as ONE transaction. ``insert or ignore`` for runs because several
  ## executions share a run and the row may already exist.
  ##
  ## EXTENSION INSERTS COME LAST, AND THE ORDER IS LOAD-BEARING. An
  ## extension row carries a foreign key to ``executions`` and
  ## ``foreign_keys`` is on, so an insert placed before its parent's would
  ## abort the whole transaction — taking the parent execution with it.
  ## The parent is either already committed by an earlier batch or is in
  ## this one above these lines; there is no third case, because a row is
  ## only admitted after the lease that produced it finished.
  ##
  ## The statements are opaque here (see ``enqueueExtensionInsert``); this
  ## procedure appends them and does not read them. The byte form
  ## concatenates, so appending is all that joining them takes.
  for row in runs:
    result.add(runInsertStatement(row))
  for row in executions:
    result.add(executionInsertStatement(row))
  for statement in extensionInserts:
    result.add(statement)

proc appendBatchAt*(path: string; runs: openArray[RunRow];
                    executions: openArray[ExecutionRow];
                    extensionInserts: openArray[string] = []): SqliteOutcome =
  ## Path-addressed batch append, for the background writer: it must not
  ## touch the ``ObservationStore`` ref owned by the daemon thread.
  if runs.len == 0 and executions.len == 0 and extensionInserts.len == 0:
    return SqliteOutcome(ok: true, exitCode: 0, output: "", error: "")
  runSqlite(path, batchStatement(runs, executions, extensionInserts))

proc appendStatementsAt*(path: string;
                         statements: openArray[string]): SqliteOutcome =
  ## Path-addressed batch append for statements the caller composed itself,
  ## each in the byte form of bound statements. One transaction, on a
  ## pooled connection, with no SQLite process involved.
  ##
  ## ``appendBatchAt`` above is the same thing for callers that still hold
  ## rows. The background writer does not: its queue is process-owned storage
  ## that holds BYTES, for the ownership reason set out at the head of
  ## ``writer.nim``, and the ORDER of the statements it hands over is already
  ## the order ``batchStatement`` would have put them in -- runs, then
  ## executions, then extension rows, which is load-bearing because an
  ## extension row carries a foreign key to its execution.
  ##
  ## A statement that is SQL text rather than the byte form is refused, and
  ## the batch with it: the batch must be one transaction, and text runs on
  ## a connection of its own.
  if statements.len == 0:
    return SqliteOutcome(ok: true, exitCode: 0, output: "", error: "")
  var decoded: seq[BoundStatement] = @[]
  for statement in statements:
    if not statement.isBound or not decodeBound(statement, decoded):
      return SqliteOutcome(ok: false, exitCode: 1, output: "",
        error: "a queued statement is not a bound statement")
  let outcome = runBound(path, decoded)
  SqliteOutcome(ok: outcome.ok, exitCode: (if outcome.ok: 0 else: 1),
    output: outcome.output, error: outcome.error)

proc ambientInsertStatement*(row: AmbientSampleRow): string =
  ## Compose on the sampling thread before copying bytes to the writer queue.
  insertStatement("ambient_samples", ambientColumns, ambientValues(row))

proc ambientBatchStatement*(rows: openArray[AmbientSampleRow]): string =
  ## One transaction's worth of ambient samples, in the byte form.
  for row in rows:
    result.add(ambientInsertStatement(row))

proc appendAmbientSamplesAt*(path: string;
                             rows: openArray[AmbientSampleRow]): SqliteOutcome =
  ## Path-addressed batch append, for the ambient sampler thread: like the
  ## observation writer, it must not touch the ``ObservationStore`` ref
  ## owned by the daemon thread.
  if rows.len == 0:
    return SqliteOutcome(ok: true, exitCode: 0, output: "", error: "")
  runSqlite(path, ambientBatchStatement(rows))

proc appendBatch*(store: ObservationStore; runs: openArray[RunRow];
                  executions: openArray[ExecutionRow]): bool =
  if not store.captureEnabled:
    return false
  if runs.len == 0 and executions.len == 0:
    return true
  store.execute(batchStatement(runs, executions))

# ---------------------------------------------------------------------------
# Readers. Used by the round-trip gate and by clients reading history.
# ---------------------------------------------------------------------------

proc query(store: ObservationStore; sql: string;
           params: openArray[SqlValue] = []): seq[seq[string]] =
  if store.isNil or store.status notin {ssOpen}:
    return @[]
  # ONE STATEMENT READS ON A POOLED CONNECTION, with or without bound
  # values: that is every typed reader here, and the aggregate publisher
  # reads through them once per dirty key. A multi-statement script (a
  # caller's own ``begin; ...; commit``) runs as a script, on a connection
  # of its own.
  let outcome =
    if params.len > 0 or sql.count(';') <= 1:
      querySqlite(store.path, sql, params)
    else: runSqlite(store.path, sql)
  if not outcome.ok:
    return @[]
  splitRows(outcome.output)

proc readHosts*(store: ObservationStore): seq[HostRow] =
  let sql = "select " & selectText("host_id") & " || '|' || " &
    selectInt("created_at_unix_millis") & " || '|' || " &
    selectText("last_boot_id") & " from hosts order by host_id;"
  for row in store.query(sql):
    result.add(HostRow(
      hostId: decodeText(row[0]),
      createdAtUnixMillis: parseBiggestInt(row[1]),
      lastBootId: decodeText(row[2])))

proc readHostProfiles*(store: ObservationStore): seq[HostProfileRow] =
  let sql = "select " & [
    selectText("host_id"), selectText("profile_id"),
    selectText("profile_hash"), selectInt("valid_from_unix_millis"),
    selectInt("valid_to_unix_millis"), selectText("cpu_model"),
    selectInt("physical_cores"), selectInt("logical_cores"),
    selectInt("ram_bytes"), selectInt("swap_bytes"), selectText("disk_class"),
    selectText("fs_type"), selectText("arch"), selectText("os"),
    selectText("os_version"), selectText("kernel_version"),
    selectText("virtualization"), selectText("cpu_share_group")
  ].join(" || '|' || ") & " from host_profiles order by host_id, profile_id;"
  for row in store.query(sql):
    result.add(HostProfileRow(
      hostId: decodeText(row[0]),
      profileId: decodeText(row[1]),
      profileHash: decodeText(row[2]),
      validFromUnixMillis: parseBiggestInt(row[3]),
      validToUnixMillis: decodeOptInt(row[4]),
      cpuModel: decodeText(row[5]),
      physicalCores: parseBiggestInt(row[6]),
      logicalCores: parseBiggestInt(row[7]),
      ramBytes: parseBiggestInt(row[8]),
      swapBytes: parseBiggestInt(row[9]),
      diskClass: parseEnum[DiskClass](decodeText(row[10])),
      fsType: decodeText(row[11]),
      arch: decodeText(row[12]),
      os: decodeText(row[13]),
      osVersion: decodeText(row[14]),
      kernelVersion: decodeText(row[15]),
      virtualization: decodeText(row[16]),
      cpuShareGroup: decodeText(row[17])))

proc readRuns*(store: ObservationStore): seq[RunRow] =
  let sql = "select " & [
    selectText("run_id"), selectText("host_id"), selectText("tool"),
    selectText("tool_version"), selectText("invocation_kind"),
    selectInt("started_at_unix_millis"),
    selectInt("finished_at_unix_millis"), selectInt("exit_status"),
    selectText("workspace_id"), selectText("profile"),
    selectText("git_commit"), selectText("git_branch"),
    selectText("capture_completeness"), selectInt("dropped_observations"),
    selectText("project"), selectText("entry_point")
  ].join(" || '|' || ") & " from runs order by host_id, run_id;"
  for row in store.query(sql):
    result.add(RunRow(
      runId: decodeText(row[0]),
      hostId: decodeText(row[1]),
      tool: decodeText(row[2]),
      toolVersion: decodeText(row[3]),
      invocationKind: decodeText(row[4]),
      startedAtUnixMillis: parseBiggestInt(row[5]),
      finishedAtUnixMillis: decodeOptInt(row[6]),
      exitStatus: decodeOptInt(row[7]),
      workspaceId: decodeOptText(row[8]),
      profile: decodeOptText(row[9]),
      gitCommit: decodeOptText(row[10]),
      gitBranch: decodeOptText(row[11]),
      captureCompleteness: parseEnum[CaptureCompleteness](decodeText(row[12])),
      droppedObservations: parseBiggestInt(row[13]),
      project: decodeOptText(row[14]),
      entryPoint: decodeOptText(row[15])))

proc readExecutions*(store: ObservationStore): seq[ExecutionRow] =
  let sql = "select " & [
    selectText("execution_id"), selectText("host_id"),
    selectText("host_profile_id"), selectText("run_id"),
    selectText("command_stats_id"), selectInt("lease_id"),
    selectInt("started_at_unix_millis"),
    selectInt("finished_at_unix_millis"), selectInt("duration_millis"),
    selectInt("exit_status"), selectText("termination"),
    selectInt("attempt"), selectText("retry_of"),
    selectInt("peak_rss_bytes"), selectInt("cpu_user_millis"),
    selectInt("cpu_sys_millis"), selectInt("max_processes"),
    selectInt("major_page_faults"), selectInt("io_read_bytes"),
    selectInt("io_write_bytes"), selectText("capture_completeness"),
    selectInt("dropped_observations"), selectInt("owner_uid"),
    selectInt("requested_at_unix_millis"), selectInt("cpu_granted_milli"),
    selectText("after_execution_ids")
  ].join(" || '|' || ") & " from executions order by host_id, execution_id;"
  for row in store.query(sql):
    result.add(ExecutionRow(
      executionId: decodeText(row[0]),
      hostId: decodeText(row[1]),
      hostProfileId: decodeOptText(row[2]),
      runId: decodeText(row[3]),
      commandStatsId: decodeText(row[4]),
      leaseId: decodeOptInt(row[5]),
      startedAtUnixMillis: parseBiggestInt(row[6]),
      finishedAtUnixMillis: parseBiggestInt(row[7]),
      durationMillis: parseBiggestInt(row[8]),
      exitStatus: parseBiggestInt(row[9]),
      termination: parseEnum[Termination](decodeText(row[10])),
      attempt: parseBiggestInt(row[11]),
      retryOf: decodeOptText(row[12]),
      peakRssBytes: parseBiggestInt(row[13]),
      cpuUserMillis: decodeOptInt(row[14]),
      cpuSysMillis: decodeOptInt(row[15]),
      maxProcesses: parseBiggestInt(row[16]),
      majorPageFaults: parseBiggestInt(row[17]),
      ioReadBytes: decodeOptInt(row[18]),
      ioWriteBytes: decodeOptInt(row[19]),
      captureCompleteness: parseEnum[CaptureCompleteness](decodeText(row[20])),
      droppedObservations: parseBiggestInt(row[21]),
      ownerUid: decodeOptInt(row[22]),
      requestedAtUnixMillis: decodeOptInt(row[23]),
      cpuGrantedMilli: decodeOptInt(row[24]),
      afterExecutionIds: parseAfterText(decodeOptText(row[25]))))

proc readCpuProfiles*(store: ObservationStore): seq[CpuProfileRow] =
  ## Every stored CPU profile, decoded. For tests and inspection; admission
  ## never reads this table.
  let sql = "select " & [
    selectText("host_id"), selectText("execution_id"),
    selectInt("interval_ms"), "hex(samples)", selectText("source")
  ].join(" || '|' || ") & " from " & cpuProfileTable &
    " order by host_id, execution_id;"
  for row in store.query(sql):
    var samples: seq[uint16] = @[]
    let hex = row[3]
    var i = 0
    while i + 3 < hex.len:
      let lo = uint16(parseHexInt(hex[i .. i + 1]))
      let hi = uint16(parseHexInt(hex[i + 2 .. i + 3]))
      samples.add(lo or (hi shl 8))
      i += 4
    result.add(CpuProfileRow(hostId: decodeText(row[0]),
      executionId: decodeText(row[1]), intervalMillis: parseBiggestInt(row[2]),
      samples: samples, source: decodeText(row[4])))

proc decodeU16Hex*(hex: string): seq[uint16] =
  ## A ``samples`` blob read back as ``hex(samples)``.
  var i = 0
  while i + 3 < hex.len:
    let lo = uint16(parseHexInt(hex[i .. i + 1]))
    let hi = uint16(parseHexInt(hex[i + 2 .. i + 3]))
    result.add(lo or (hi shl 8))
    i += 4

proc readMemoryProfiles*(store: ObservationStore): seq[CpuProfileRow] =
  ## Every stored memory profile, decoded (MiB per interval), in the CPU
  ## profile's row type. For tests and inspection.
  let sql = "select " & [
    selectText("host_id"), selectText("execution_id"),
    selectInt("interval_ms"), "hex(samples)", selectText("source")
  ].join(" || '|' || ") & " from " & memoryProfileTable &
    " order by host_id, execution_id;"
  for row in store.query(sql):
    result.add(CpuProfileRow(hostId: decodeText(row[0]),
      executionId: decodeText(row[1]), intervalMillis: parseBiggestInt(row[2]),
      samples: decodeU16Hex(row[3]), source: decodeText(row[4])))

proc readAmbientSamples*(store: ObservationStore): seq[AmbientSampleRow] =
  let sql = "select " & [
    selectText("host_id"), selectInt("sampled_at_unix_millis"),
    selectFloat("cpu_busy_pct"), selectInt("mem_available_bytes"),
    selectFloat("swap_in_rate"), selectFloat("io_queue_depth"),
    selectFloat("load_avg_1m"), selectFloat("self_cpu_pct"),
    selectInt("self_rss_bytes"), selectFloat("foreign_cpu_pct"),
    selectInt("foreign_rss_bytes")
  ].join(" || '|' || ") &
    " from ambient_samples order by host_id, sampled_at_unix_millis;"
  for row in store.query(sql):
    result.add(AmbientSampleRow(
      hostId: decodeText(row[0]),
      sampledAtUnixMillis: parseBiggestInt(row[1]),
      cpuBusyPct: parseFloat(row[2]),
      memAvailableBytes: parseBiggestInt(row[3]),
      swapInRate: parseFloat(row[4]),
      ioQueueDepth: parseFloat(row[5]),
      loadAvg1m: parseFloat(row[6]),
      selfCpuPct: parseFloat(row[7]),
      selfRssBytes: parseBiggestInt(row[8]),
      foreignCpuPct: parseFloat(row[9]),
      foreignRssBytes: parseBiggestInt(row[10])))

proc runStatement*(store: ObservationStore; sql: string): bool =
  ## Runs ``sql`` through the same degrade-never-fail path every spine
  ## write uses. It exists for the extension mechanism (``extensions.nim``),
  ## whose statements are built from a schema the DECLARING PRODUCT owns
  ## and which therefore cannot be spelled out here: RunQuota manages
  ## extension tables and MUST NOT interpret their columns.
  store.execute(sql)

proc runQuery*(store: ObservationStore; sql: string;
               params: openArray[SqlValue] = []): seq[seq[string]] =
  ## The read half of ``runStatement``, with the same reason to exist.
  ## ``params`` are bound to the statement's ``?`` placeholders; a value a
  ## client supplied is passed there, never written into ``sql``.
  store.query(sql, params)

proc readExtensionRegistry*(store: ObservationStore):
    seq[ExtensionRegistryRow] =
  ## The registry, read from the database. ALWAYS a database read, and
  ## counted as one.
  inc store.registryReads
  let sql = "select " & [
    selectText("extension_id"), selectInt("schema_version"),
    selectText("owner"), selectText("table_name"),
    selectInt("registered_at_unix_millis")
  ].join(" || '|' || ") & " from extension_registry order by extension_id;"
  for row in store.query(sql):
    result.add(ExtensionRegistryRow(
      extensionId: decodeText(row[0]),
      schemaVersion: parseBiggestInt(row[1]),
      owner: decodeText(row[2]),
      tableName: decodeText(row[3]),
      registeredAtUnixMillis: parseBiggestInt(row[4])))

# ---------------------------------------------------------------------------
# Host identity and versioned hardware profiles
# ---------------------------------------------------------------------------

proc ensureHostRow*(store: ObservationStore; hostId, lastBootId: string): bool =
  ## Records ``hostId`` as a host of this store, refreshing its boot id.
  ##
  ## The id comes from the machine (``identity.resolveHostIdentity``), not
  ## from the store: a database is a file that gets copied, merged and
  ## thrown away, and a machine that took its identity from whichever
  ## database it happened to open would answer to a different name in each
  ## one. This is the original schema's placeholder's replacement, and the reason the
  ## placeholder was wrong for a merged database.
  ##
  ## ``last_boot_id`` is updated in place rather than appended, because
  ## ``hosts`` records the machine and not its restarts; ``executions`` is
  ## the immutable table, and this is not it.
  if not store.captureEnabled or hostId.len == 0:
    return false
  store.execute(encodeBound(bound(
    "insert into hosts (host_id, created_at_unix_millis, last_boot_id) " &
    "values (?, ?, ?) " &
    "on conflict(host_id) do update set last_boot_id = excluded.last_boot_id",
    sqlText(hostId), sqlInt(unixMillisNow()), sqlText(lastBootId))))

proc currentHostProfile*(store: ObservationStore;
                         hostId: string): Option[HostProfileRow] =
  ## The profile that is current for ``hostId`` — the one row whose
  ## ``valid_to`` is still open. Schema version 3 makes "one" a constraint
  ## rather than a hope (``host_profiles_current``).
  for row in store.readHostProfiles():
    if row.hostId == hostId and row.validToUnixMillis.isNone:
      return some(row)
  none(HostProfileRow)

proc hostProfileRow(hostId, profileId: string; hardware: HardwareProfile;
                    validFrom: int64): HostProfileRow =
  HostProfileRow(
    hostId: hostId,
    profileId: profileId,
    profileHash: profileHash(hardware),
    validFromUnixMillis: validFrom,
    validToUnixMillis: none(int64),
    cpuModel: hardware.cpuModel,
    physicalCores: hardware.physicalCores,
    logicalCores: hardware.logicalCores,
    ramBytes: hardware.ramBytes,
    swapBytes: hardware.swapBytes,
    diskClass: hardware.diskClass,
    fsType: hardware.fsType,
    arch: hardware.arch,
    os: hardware.os,
    osVersion: hardware.osVersion,
    kernelVersion: hardware.kernelVersion,
    virtualization: hardware.virtualization,
    cpuShareGroup: hardware.cpuShareGroup)

proc ensureHostProfile*(store: ObservationStore; hostId: string;
                        hardware: HardwareProfile;
                        atUnixMillis = 0'i64): string =
  ## Returns the ``profile_id`` of the profile current for ``hostId``,
  ## opening a new one only if the hardware really changed.
  ##
  ## Unchanged hardware reuses the existing row: the descriptive columns
  ## are hashed and the hash compared, so a restart, a hundred restarts,
  ## or a second daemon on the same store all land on the same row. A
  ## table that grew a row per start would have to be disambiguated by
  ## every join that reads it.
  ##
  ## A change closes the old row at ``now`` and opens the new one at the
  ## same instant, so the two intervals are contiguous and neither
  ## overlaps: an execution has exactly one profile at any time it could
  ## have run. **Existing ``executions`` rows are not touched and MUST NOT
  ## be** — they reference the profile that was current when they ran, and
  ## a machine that gained RAM must not retroactively turn every past
  ## duration into a measurement of hardware that did not exist yet.
  ##
  ## Returns the empty string if the profile could not be established, in
  ## which case the caller writes NULL and says so; capture stays on.
  if not store.captureEnabled or hostId.len == 0:
    return ""
  let now = if atUnixMillis > 0: atUnixMillis else: unixMillisNow()
  let hash = profileHash(hardware)

  let current = store.currentHostProfile(hostId)
  if current.isSome:
    if current.get.profileHash == hash:
      return current.get.profileId
    # `valid_to` may not precede `valid_from`: two daemon starts inside one
    # millisecond would otherwise write an interval that runs backwards.
    let closedAt = max(now, current.get.validFromUnixMillis)
    let successor = hostProfileRow(hostId, opaqueId("profile-"), hardware,
      closedAt)
    # One transaction: a closed profile with no successor would leave the
    # host with no current hardware at all, and an open successor beside an
    # open predecessor is refused by `host_profiles_current` anyway.
    if not store.execute(
        encodeBound(bound("update host_profiles set valid_to_unix_millis = " &
          "? where host_id = ? and valid_to_unix_millis is null",
          sqlInt(closedAt), sqlText(hostId))) &
        insertStatement("host_profiles", hostProfileColumns,
          hostProfileValues(successor))):
      # No rollback is issued here: bound statements run as one transaction
      # that `runBound` itself rolls back on any failure.
      return ""
    return successor.profileId

  let first = hostProfileRow(hostId, opaqueId("profile-"), hardware, now)
  if not store.insertHostProfile(first):
    return ""
  first.profileId
