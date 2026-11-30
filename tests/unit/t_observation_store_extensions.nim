## M12 gate, the behavioural half: a synthetic extension registers, writes
## rows, migrates its schema INDEPENDENTLY OF THE SPINE, and has its rows
## pruned when the parent execution is pruned. The refusal clause — a
## client declaring a version this database cannot store is refused rather
## than silently mis-stored — is asserted here too, together with its
## converse. The inspection clause is
## ``t_observation_store_extension_boundary``.
##
## The ladder is DATA (``runquota_core/extension_schema``), and RunQuota
## composes the DDL from it. So the refusals of a ladder are the rules of
## that form (``eoRefusedFormat``: a key column declared as payload, a
## second ``create table``, an added required column with no default), and
## a step that fails at run time is one whose composed DDL meets a table
## already there (``eoRefusedMigrationFailed``, rolled back whole).
##
## No mocks: real SQLite files, written by `sqlite3` and read back by the
## same code the daemon uses. The extension is SYNTHETIC on purpose. The
## two extensions that will really exist — the generic test-execution layer
## and Reprobuild's action layer — are M17 and M19, and building the
## mechanism against one of them would let that one product's shape decide
## what the mechanism can express. ``m12_probe`` exists only here.
##
## THE TRAP THIS FILE IS WRITTEN AROUND. "The extension migrates
## independently of the spine" is not shown by bumping both: a mechanism
## that migrated the two together would pass that. It is shown by the two
## arms of "an extension moves while the spine stands still" and "the spine
## moves while the extension stands still", and both are here, each
## asserting that the OTHER schema's version and DDL text are unchanged
## across the migration.

import std/[options, os, strutils, times, unittest]

import runquota_observation_store

proc scratchDir(name: string): string =
  result = getTempDir() / ("rq-m12-" & name & "-" &
    $getCurrentProcessId() & "-" & $epochTime())
  removeDir(result)
  createDir(result)

# ---------------------------------------------------------------------------
# The synthetic extension
# ---------------------------------------------------------------------------
#
# Version 1 is a `create table`; version 2 adds one column. That is the
# whole ladder, and it is deliberately the smallest thing that can move on
# its own: what is under test is the MECHANISM, and a richer schema would
# only give the assertions more to be about.

const
  probeId = "m12_probe"
  probeOwner = "runquota-m12"

# The ladder is DATA (`runquota_core/extension_schema`): RunQuota composes
# the `create table`, the spine key and the foreign key to `executions`, so
# a step lists only the payload columns.

proc probeV1Step(): ExtensionStep =
  ExtensionStep(operations: @[createTable([
    column("probe_label", ectText, required = true),
    column("probe_count", ectInteger, required = true)])])

proc probeV2Step(): ExtensionStep =
  ExtensionStep(operations: @[addColumn(column("probe_weight", ectReal))])

proc labelOnlyStep(): ExtensionStep =
  ## The ladder of ``m12_ghost`` and ``m12_guard``. For the ghost it is
  ## never run -- an absent table is the whole point of that fixture -- and
  ## it is spelled out anyway so the declaration refused against it is a
  ## real one a client could have made. ``m12_guard`` is a second extension
  ## used only to prove the prune is ONE transaction.
  ExtensionStep(operations: @[createTable([
    column("probe_label", ectText, required = true)])])

proc probeV1(): ExtensionDeclaration =
  ExtensionDeclaration(extensionId: probeId, owner: probeOwner,
    schemaVersion: 1, steps: @[probeV1Step()])

proc probeV2(): ExtensionDeclaration =
  ExtensionDeclaration(extensionId: probeId, owner: probeOwner,
    schemaVersion: 2, steps: @[probeV1Step(), probeV2Step()])

proc probeV3WithoutItsStep(): ExtensionDeclaration =
  ## A client that DECLARES version 3 and carries the ladder for two. This
  ## is what "an unknown-newer schema version" is at the extension layer: a
  ## version this database has no route to, because nobody gave it one.
  ExtensionDeclaration(extensionId: probeId, owner: probeOwner,
    schemaVersion: 3, steps: @[probeV1Step(), probeV2Step()])

proc guardV1(): ExtensionDeclaration =
  ExtensionDeclaration(extensionId: "m12_guard", owner: probeOwner,
    schemaVersion: 1, steps: @[labelOnlyStep()])

proc malformed(steps: seq[ExtensionStep]; version = 1'i64):
    ExtensionDeclaration =
  ## A declaration of ``m12_malformed`` carrying ``steps``, for the ladders
  ## the declarative form refuses (``eoRefusedFormat``).
  ExtensionDeclaration(extensionId: "m12_malformed", owner: probeOwner,
    schemaVersion: version, steps: steps)

# ---------------------------------------------------------------------------
# Spine fixtures
# ---------------------------------------------------------------------------

proc seedSpine(store: ObservationStore; hostId: string) =
  doAssert store.insertHost(HostRow(hostId: hostId, createdAtUnixMillis: 1,
    lastBootId: "boot"))
  doAssert store.insertRun(RunRow(runId: "run-1", hostId: hostId, tool: "t",
    toolVersion: "v", invocationKind: "build", startedAtUnixMillis: 1,
    captureCompleteness: ccComplete))

proc execution(hostId, id: string; startedAt: int64): ExecutionRow =
  ExecutionRow(executionId: id, hostId: hostId, runId: "run-1",
    commandStatsId: "c", startedAtUnixMillis: startedAt,
    finishedAtUnixMillis: startedAt + 1, durationMillis: 1, exitStatus: 0,
    termination: tExited, attempt: 1, peakRssBytes: 0, maxProcesses: 1,
    majorPageFaults: 0, captureCompleteness: ccComplete)

proc probeRow(hostId, executionId, label: string; count: int64): ExtensionRow =
  ExtensionRow(hostId: hostId, executionId: executionId,
    columns: @["probe_label", "probe_count"],
    values: @[extText(label), extInt(count)])

proc tableSql(store: ObservationStore; name: string): string =
  ## The DDL SQLite recorded for a table, verbatim. Comparing this across a
  ## migration is what makes "the other schema did not move" a statement
  ## about the DDL rather than about a version number somebody could have
  ## bumped without touching anything.
  let rows = store.runQuery(
    "select " & selectText("sql") & " from sqlite_master where type = " &
      "'table' and name = " & encodeText(name) & ";")
  if rows.len != 1: "" else: decodeText(rows[0][0])

proc userVersion(path: string): int64 =
  let outcome = runSqlite(path, "pragma user_version;")
  doAssert outcome.ok, outcome.error
  parseBiggestInt(outcome.output.strip())

# The frozen version-1 spine, for the arm where the SPINE moves and the
# extension does not. It is a frozen copy for the same reason
# `t_observation_store_migration` keeps one: a database in the field was
# built by the text as it was, and a fixture that tracked the library would
# stop being evidence the moment the library changed.
const frozenSpineV1 = """
create table hosts (
  host_id text primary key,
  created_at_unix_millis integer not null,
  last_boot_id text not null
);

create table host_profiles (
  host_id text not null references hosts(host_id),
  profile_id text not null,
  profile_hash text not null,
  valid_from_unix_millis integer not null,
  valid_to_unix_millis integer,
  cpu_model text not null,
  physical_cores integer not null,
  logical_cores integer not null,
  ram_bytes integer not null,
  swap_bytes integer not null,
  disk_class text not null
    check (disk_class in ('nvme', 'ssd', 'hdd', 'network', 'unknown')),
  fs_type text not null,
  arch text not null,
  os text not null,
  os_version text not null,
  kernel_version text not null,
  virtualization text not null,
  cpu_share_group text not null,
  primary key (host_id, profile_id)
);

create table runs (
  run_id text not null,
  host_id text not null references hosts(host_id),
  tool text not null,
  tool_version text not null,
  invocation_kind text not null,
  started_at_unix_millis integer not null,
  finished_at_unix_millis integer,
  exit_status integer,
  workspace_id text,
  profile text,
  git_commit text,
  git_branch text,
  capture_completeness text not null
    check (capture_completeness in ('complete', 'sampled', 'degraded')),
  primary key (host_id, run_id)
);

create table executions (
  execution_id text not null,
  host_id text not null references hosts(host_id),
  host_profile_id text,
  run_id text not null,
  command_stats_id text not null
    check (length(cast(command_stats_id as blob)) <= 64),
  lease_id integer,
  started_at_unix_millis integer not null,
  finished_at_unix_millis integer not null,
  duration_millis integer not null,
  exit_status integer not null,
  termination text not null
    check (termination in
      ('exited', 'signalled', 'timeout', 'oom_killed', 'refused')),
  attempt integer not null,
  retry_of text,
  peak_rss_bytes integer not null,
  cpu_user_millis integer,
  cpu_sys_millis integer,
  max_processes integer not null,
  major_page_faults integer not null,
  io_read_bytes integer,
  io_write_bytes integer,
  capture_completeness text not null
    check (capture_completeness in ('complete', 'sampled', 'degraded')),
  primary key (host_id, execution_id),
  foreign key (host_id, run_id) references runs(host_id, run_id),
  foreign key (host_id, host_profile_id)
    references host_profiles(host_id, profile_id)
);

create trigger executions_immutable
before update on executions
begin
  select raise(abort,
    'runquota: executions rows are immutable after write (OS-3)');
end;

create index executions_by_run on executions(host_id, run_id);
create index executions_by_command_stats_id on executions(command_stats_id);

create table ambient_samples (
  host_id text not null references hosts(host_id),
  sampled_at_unix_millis integer not null,
  cpu_busy_pct real not null,
  mem_available_bytes integer not null,
  swap_in_rate real not null,
  io_queue_depth real not null,
  load_avg_1m real not null,
  self_cpu_pct real not null,
  self_rss_bytes integer not null,
  foreign_cpu_pct real not null check (foreign_cpu_pct >= 0),
  foreign_rss_bytes integer not null check (foreign_rss_bytes >= 0),
  primary key (host_id, sampled_at_unix_millis)
);

create table extension_registry (
  extension_id text primary key,
  schema_version integer not null,
  owner text not null,
  table_name text not null check (table_name = 'ext_' || extension_id),
  registered_at_unix_millis integer not null
);
"""

const frozenSpineV1Rows = """
insert into hosts values ('host-v1', 1000, 'boot-v1');
insert into runs values (
  'run-1', 'host-v1', 'repro-build', '0.0.1', 'build', 1000,
  2000, 0, 'ws', 'debug', 'abc123', 'dev', 'complete');
insert into executions values (
  'exec-old', 'host-v1', null, 'run-1', 'stats-v1', 7, 1100, 1900, 800, 0,
  'exited', 1, null, 4096, 10, 2, 3, 5, 64, 128, 'complete');
"""

suite "observation_store_extensions":

  test "a synthetic extension registers, writes rows, and reads them back":
    let dir = scratchDir("register")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "o.sqlite"
    let store = openObservationStore(path)
    check store.captureEnabled
    seedSpine(store, "host-a")
    check store.insertExecution(execution("host-a", "exec-a", 1000))
    check store.insertExecution(execution("host-a", "exec-b", 2000))

    check store.declareExtension(probeV1()) == eoCreated

    # The registry says what the database carries, and the table name obeys
    # the naming rule the registry's own check constraint enforces.
    let registry = store.readExtensionRegistry()
    check registry.len == 1
    check registry[0].extensionId == probeId
    check registry[0].schemaVersion == 1
    check registry[0].owner == probeOwner
    check registry[0].tableName == extensionTableName(probeId)
    check registry[0].tableName == "ext_m12_probe"
    check store.extensionTableExists("ext_m12_probe")

    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-a", "alpha", 3)) == ewWritten
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-b", "beta", 5)) == ewWritten
    check store.extensionRowCount(probeId) == 2

    let rows = store.readExtensionColumns(probeId,
      ["probe_label", "probe_count"])
    check rows.len == 2
    check rows[0] == @["alpha", "3"]
    check rows[1] == @["beta", "5"]

    # THE JOIN TO THE SPINE IS REAL. A row for an execution that does not
    # exist is refused by the foreign key, so an extension table cannot
    # accumulate facts about work the spine never recorded.
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-missing", "orphan", 1)) == ewRejected
    check "constraint" in store.lastError.toLowerAscii
    check store.extensionRowCount(probeId) == 2
    # ... and a rejected row is the caller's problem, not a broken store.
    check store.captureEnabled

    # Declaring the same version again changes nothing.
    check store.declareExtension(probeV1()) == eoUpToDate
    check store.readExtensionRegistry().len == 1

    # An identifier that is not a bare lowercase name is refused before any
    # SQL is built from it.
    var hostile = probeV1()
    hostile.extensionId = "m12 probe\"; drop table executions; --"
    check store.declareExtension(hostile) == eoRefusedIdentifier
    check store.readExecutions().len == 2

    # THE DECLARE PATH IS NOT WHERE THE REFUSAL MATTERS, AND ASSERTING IT
    # ONLY THERE IS WHAT LEFT THIS CHECK UNABLE TO FAIL FOR ITS OWN REASON.
    # `declareExtension` puts the composed table name into SQL only inside
    # `encodeText`, as a hex literal, so nothing a hostile id contains can
    # change the meaning of anything it reaches there -- and the assertion
    # above holds with the identifier rule deleted from every other entry
    # point. The statements that CONCATENATE a name are the count, the read
    # and the insert, so the same rule is asserted against those, with an
    # id and a column name that would not merely fail to parse but would
    # SILENTLY DO SOMETHING ELSE if they were admitted.
    let versionBefore = userVersion(path)
    check versionBefore == spineSchemaVersion

    # Concatenated after `select ... from `, this id closes the statement
    # and appends one of its own. The pragma it appends is not vandalism
    # for its own sake: a store whose `user_version` has moved reads as
    # unstorably-newer on the next open (`ssRefusedNewer`), so admitting
    # this id would turn a read into the permanent loss of the store.
    let injectingId =
      "m12_probe; pragma user_version = " & $(spineSchemaVersion + 40) & "; --"
    check store.extensionRowCount(injectingId) == -1
    check store.readExtensionColumns(injectingId, ["probe_label"]).len == 0
    # THE CONTROL, without which both refusals are satisfied by a store
    # that has simply stopped answering: the REGISTERED id still counts and
    # still reads.
    check store.extensionRowCount(probeId) == 2
    check store.readExtensionColumns(probeId, ["probe_label"]).len == 2
    # ... and the statement the hostile id would have appended did not run.
    check userVersion(path) == versionBefore

    # A PAYLOAD COLUMN NAME IS THE OTHER RAW INTERPOLATION, and it is the
    # half the composed-table-name rule cannot cover: column names go into
    # the insert verbatim. This one turns the caller's insert of a new row
    # into an upsert that REWRITES a row already there -- valid SQL, no
    # error, and a stored observation quietly replaced.
    check store.insertExtensionRow(probeV1(), ExtensionRow(
      hostId: "host-a", executionId: "exec-a",
      columns: @["probe_label, probe_count) values " &
        "('host-a', 'exec-a', 'pwned', 99) on conflict (host_id, " &
        "execution_id) do update set probe_label = 'pwned'; --"],
      values: @[extText("alpha")])) == ewRefusedRow
    check store.readExtensionColumns(probeId, ["probe_label"]) ==
      @[@["alpha"], @["beta"]]
    check userVersion(path) == versionBefore
    check store.captureEnabled

    # A LADDER THE DECLARATIVE FORM DOES NOT ALLOW is refused before
    # anything runs, and nothing of it survives: no table, no registry row.
    # (A table without the spine key and the foreign key -- what this
    # clause refused while the ladder was SQL -- can no longer be declared:
    # RunQuota composes both into every `create table`.) Three rules, each
    # on its own declaration so one cannot hide behind another:
    # * a payload column named after one of RunQuota's key columns, which
    #   would collide with the key the composer adds;
    check store.declareExtension(malformed(@[ExtensionStep(operations: @[
      createTable([column("host_id", ectText),
                   column("probe_label", ectText)])])])) == eoRefusedFormat
    # * a second `create table`, which would make the ladder's first step
    #   something other than the table's creation;
    check store.declareExtension(malformed(@[probeV1Step(),
      ExtensionStep(operations: @[createTable([
        column("probe_extra", ectText)])])], version = 2)) == eoRefusedFormat
    # * an added required column with no default, which SQLite itself
    #   refuses on a table that may already hold rows. Declared at version
    #   1 on purpose: the step that breaks the rule is ABOVE the version
    #   this declaration would run, and the whole ladder is still refused,
    #   so a store cannot accept a ladder today that it must refuse on the
    #   day a later declaration reaches the bad step.
    check store.declareExtension(malformed(@[probeV1Step(),
      ExtensionStep(operations: @[addColumn(
        column("probe_extra", ectText, required = true))])])) ==
      eoRefusedFormat
    check not store.extensionTableExists("ext_m12_malformed")
    check store.readExtensionRegistry().len == 1
    check store.captureEnabled
    # THE CONTROL for the last arm: the same ladder with a default on the
    # added column is a ladder RunQuota accepts, so the refusal above was
    # for the missing default and not for anything else in the ladder.
    check ladderProblem("m12_malformed", [probeV1Step(),
      ExtensionStep(operations: @[addColumn(
        column("probe_extra", ectText, required = true).withDefault(
          textLiteral("none")))])]) == ""

  test "a ladder step that fails to run is rolled back, not half-applied":
    # THE RUN-TIME FAILURE, which a declarative ladder can still meet: the
    # ladder passed every rule, and the DDL composed from it fails against
    # this store. The obstacle is an `ext_m12_clash` that something other
    # than a declaration created, so the composed `create table` fails with
    # "already exists". (While the ladder was SQL a client could also write
    # a step that simply did not parse; it can no longer.) The declaration
    # must be refused as a failed migration, leave no registry row, and
    # leave the store readable and writable -- the failure M20 saw was a
    # declaration failing inside `begin immediate` and every table then
    # reading as empty.
    let dir = scratchDir("clash")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "o.sqlite")
    check store.captureEnabled
    seedSpine(store, "host-a")
    check store.insertExecution(execution("host-a", "exec-a", 1000))
    check store.declareExtension(probeV1()) == eoCreated
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-a", "alpha", 3)) == ewWritten
    check store.runStatement("create table ext_m12_clash (blocker integer);")

    check store.declareExtension(ExtensionDeclaration(
      extensionId: "m12_clash", owner: probeOwner, schemaVersion: 1,
      steps: @[labelOnlyStep()])) == eoRefusedMigrationFailed
    check "already exists" in store.lastError

    # ROLLED BACK WHOLE: no registry row for the clash, and the obstacle
    # is the table it was before (the composed columns are not in it).
    check store.readExtensionRegistry().len == 1
    check "probe_label" notin store.tableSql("ext_m12_clash")
    # THE STORE STILL WORKS, for the spine and for the other extension.
    check store.captureEnabled
    check store.readExecutions().len == 1
    check store.readExtensionColumns(probeId, ["probe_label"]) == @[@["alpha"]]
    check store.insertExecution(execution("host-a", "exec-b", 2000))
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-b", "beta", 5)) == ewWritten

    # THE CONVERSE: with the obstacle gone the same declaration is created,
    # so the refusal above was the clash and not the ladder.
    check store.runStatement("drop table ext_m12_clash;")
    check store.declareExtension(ExtensionDeclaration(
      extensionId: "m12_clash", owner: probeOwner, schemaVersion: 1,
      steps: @[labelOnlyStep()])) == eoCreated
    check store.extensionTableExists("ext_m12_clash")

  test "a second owner cannot declare somebody else's extension":
    # THE OWNER WAS WRITE-ONCE AND NEVER READ AGAIN. It was recorded at
    # first registration and compared against nothing afterwards, so a
    # runner that had forked the shared extension constant instead of
    # importing it declared the same id under its own name, was accepted,
    # and wrote into the first product's table. M20 caught that class of
    # mistake with a SOURCE SCAN, which is evidence about one repository at
    # one moment rather than a property of the store.
    let dir = scratchDir("extowner")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "o.sqlite"
    let store = openObservationStore(path)
    check store.captureEnabled
    seedSpine(store, "host-a")
    check store.insertExecution(execution("host-a", "exec-a", 1000))

    check store.declareExtension(probeV1()) == eoCreated
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-a", "alpha", 3)) == ewWritten

    var forked = probeV1()
    forked.owner = probeOwner & "-fork"
    check store.declareExtension(forked) == eoRefusedOwner

    # A MIGRATION UNDER THE WRONG OWNER IS REFUSED TOO, which is the
    # dangerous one: an accepted version bump would rewrite the first
    # product's table shape on the strength of a second product's ladder.
    var forkedNewer = probeV2()
    forkedNewer.owner = probeOwner & "-fork"
    check store.declareExtension(forkedNewer) == eoRefusedOwner
    # THE LENGTH BEFORE THE SUBSCRIPT, and that ordering is the clause
    # rather than a style note. The failure this whole test exists to
    # exclude -- M20's, where a declaration that fails inside `begin
    # immediate` leaves EVERY table reading as empty -- makes this registry
    # read return nothing, and an unguarded `[0]` turns that into an
    # `IndexDefect` several clauses before the one written to report it.
    # The test is red either way; only this way does it say WHAT went
    # wrong.
    check store.readExtensionRegistry().len == 1
    check store.readExtensionRegistry()[0].schemaVersion == 1
    check "probe_weight" notin store.tableSql("ext_m12_probe")

    # AND AN EMPTY OWNER IS NOT A WILDCARD. Declaring with no owner at all
    # is the shape a client gets by forgetting the field, and matching
    # anything would make the check satisfiable by omission.
    var anonymous = probeV1()
    anonymous.owner = ""
    check store.declareExtension(anonymous) == eoRefusedOwner

    # THE REFUSALS LEFT EVERYTHING AS IT WAS. A declaration that fails must
    # roll back to the state before it, and the failure this repo has
    # already seen is a refused declaration leaving EVERY table reading as
    # empty -- so the spine and the extension are both read back here.
    check store.readExtensionRegistry().len == 1
    check store.readExtensionRegistry()[0].owner == probeOwner
    check store.readExtensionColumns(probeId, ["probe_label"]) == @[@["alpha"]]
    check store.readExecutions().len == 1
    check store.captureEnabled

    # THE CONVERSE, without which every clause above is satisfied by a
    # store that refuses every re-declaration: the RIGHT owner still
    # declares, and still migrates.
    check store.declareExtension(probeV1()) == eoUpToDate
    check store.declareExtension(probeV2()) == eoMigrated
    check store.readExtensionRegistry()[0].schemaVersion == 2
    check "probe_weight" in store.tableSql("ext_m12_probe")

  test "the extension migrates while the spine stands still":
    let dir = scratchDir("extmove")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "o.sqlite"
    let store = openObservationStore(path)
    check store.captureEnabled
    seedSpine(store, "host-a")
    check store.insertExecution(execution("host-a", "exec-a", 1000))
    check store.insertExecution(execution("host-a", "exec-b", 2000))
    check store.declareExtension(probeV1()) == eoCreated
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-a", "alpha", 3)) == ewWritten

    # Everything about the SPINE, recorded before the extension moves.
    let spineVersionBefore = userVersion(path)
    let executionsSqlBefore = store.tableSql("executions")
    let registrySqlBefore = store.tableSql("extension_registry")
    check spineVersionBefore == spineSchemaVersion
    check executionsSqlBefore.len > 0

    check store.declareExtension(probeV2()) == eoMigrated

    # THE EXTENSION MOVED.
    let registry = store.readExtensionRegistry()
    check registry.len == 1
    check registry[0].schemaVersion == 2
    check "probe_weight" in store.tableSql("ext_m12_probe")

    # THE SPINE DID NOT. Its version is unchanged and so is the recorded
    # DDL of its tables, so this is not a version number that stood still
    # while the schema underneath it moved.
    check userVersion(path) == spineVersionBefore
    check store.tableSql("executions") == executionsSqlBefore
    check store.tableSql("extension_registry") == registrySqlBefore

    # The row written under version 1 survives the migration, and the
    # column version 2 added reads as NULL rather than as a measured zero.
    let migrated = store.readExtensionColumns(probeId,
      ["probe_label", "probe_count", "probe_weight"])
    check migrated.len == 1
    check migrated[0] == @["alpha", "3", nullMarker]

    # A version-2 client writes the new column ...
    check store.insertExtensionRow(probeV2(), ExtensionRow(
      hostId: "host-a", executionId: "exec-b",
      columns: @["probe_label", "probe_count", "probe_weight"],
      values: @[extText("beta"), extInt(5), extReal(0.5)])) == ewWritten
    let both = store.readExtensionColumns(probeId,
      ["probe_label", "probe_weight"])
    check both.len == 2
    check both[0] == @["alpha", nullMarker]
    check both[1] == @["beta", "0.5"]

    # AND THE MARKER IS NOT MERELY "SOMETHING OTHER THAN A VALUE". What it
    # exists for is telling SQL NULL apart from a value that RENDERS AS
    # NOTHING -- and that direction had never been written down here: every
    # assertion above also holds for a decoder that answered the marker for
    # any column it could not make a value out of, because until now no
    # extension row in this file ever carried such a value.
    #
    # So the two hazards are stored and read back. `exec-c` carries the
    # EMPTY STRING, which is a value the client wrote. `exec-d` carries a
    # payload spelling the ROW AND COLUMN DELIMITERS and the marker
    # character itself -- RunQuota is a courier for these bytes and the
    # encoding is what stops a value from being read as structure.
    check store.insertExecution(execution("host-a", "exec-c", 3000))
    check store.insertExtensionRow(probeV2(), ExtensionRow(
      hostId: "host-a", executionId: "exec-c",
      columns: @["probe_label", "probe_count", "probe_weight"],
      values: @[extText(""), extInt(0), extNull()])) == ewWritten
    check store.insertExecution(execution("host-a", "exec-d", 4000))
    check store.insertExtensionRow(probeV2(), ExtensionRow(
      hostId: "host-a", executionId: "exec-d",
      columns: @["probe_label", "probe_count", "probe_weight"],
      values: @[extText("a|b\n" & nullMarker), extInt(0),
                extReal(0.5)])) == ewWritten

    let markers = store.readExtensionColumns(probeId,
      ["probe_label", "probe_weight"])
    check markers.len == 4
    # `exec-a`: a column that is genuinely NULL.
    check markers[0] == @["alpha", nullMarker]
    # `exec-c`: the empty string comes back as the empty string, and NOT as
    # a column that was never written.
    check markers[2] == @["", nullMarker]
    # `exec-d`: the delimiters and the marker survive as payload, and the
    # column AFTER them still reads -- so no value can pass itself off as
    # the end of a field or the end of a row.
    check markers[3] == @["a|b\n" & nullMarker, "0.5"]

  test "the spine migrates while the extension stands still":
    # The other arm, and the one that makes the pair discriminating: a
    # mechanism that moved the two schemas together would pass the arm
    # above and fail here.
    let dir = scratchDir("spinemove")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "o.sqlite"

    # A version-1 spine carrying an extension already at ITS version 2.
    let created = runSqlite(path,
      frozenSpineV1 & frozenSpineV1Rows &
      composeStep(probeId, probeV1Step()) &
      composeStep(probeId, probeV2Step()) &
      "insert into ext_m12_probe values ('host-v1', 'exec-old', 'alpha', " &
      "3, 0.25);\n" &
      "insert into extension_registry values ('m12_probe', 2, 'runquota-m12'," &
      " 'ext_m12_probe', 1000);\n" &
      "pragma user_version = 1;")
    check created.ok
    check userVersion(path) == 1

    let extensionSqlBefore = block:
      let outcome = runSqlite(path,
        "select " & selectText("sql") & " from sqlite_master where name = " &
          encodeText("ext_m12_probe") & ";")
      check outcome.ok
      decodeText(outcome.output.strip())
    check "probe_weight" in extensionSqlBefore

    let store = openObservationStore(path)
    check store.captureEnabled

    # THE SPINE MOVED, three versions in one open.
    check store.schemaVersion == spineSchemaVersion
    check userVersion(path) == spineSchemaVersion
    check spineSchemaVersion - 1 >= 3
    check "owner_uid" in store.tableSql("executions")

    # THE EXTENSION DID NOT. Same registered version, same DDL, same rows.
    let registry = store.readExtensionRegistry()
    check registry.len == 1
    check registry[0].extensionId == probeId
    check registry[0].schemaVersion == 2
    check store.tableSql("ext_m12_probe") == extensionSqlBefore
    let carried = store.readExtensionColumns(probeId,
      ["probe_label", "probe_count", "probe_weight"])
    check carried.len == 1
    check carried[0] == @["alpha", "3", "0.25"]

    # And the extension needed no migration of its own to be usable after
    # the spine took three steps.
    check store.declareExtension(probeV2()) == eoUpToDate
    check store.insertExecution(ExecutionRow(executionId: "exec-after",
      hostId: "host-v1", runId: "run-1", commandStatsId: "c",
      startedAtUnixMillis: 5000, finishedAtUnixMillis: 5001,
      durationMillis: 1, exitStatus: 0, termination: tExited, attempt: 1,
      peakRssBytes: 0, maxProcesses: 1, majorPageFaults: 0,
      captureCompleteness: ccComplete))
    check store.insertExtensionRow(probeV2(), ExtensionRow(
      hostId: "host-v1", executionId: "exec-after",
      columns: @["probe_label", "probe_count", "probe_weight"],
      values: @[extText("beta"), extInt(5), extReal(0.5)])) == ewWritten
    check store.extensionRowCount(probeId) == 2

  test "a client declaring a version this database cannot store is refused":
    let dir = scratchDir("refuse")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "o.sqlite")
    check store.captureEnabled
    seedSpine(store, "host-a")
    check store.insertExecution(execution("host-a", "exec-a", 1000))
    check store.insertExecution(execution("host-a", "exec-b", 2000))

    # A version this database has no route to is refused BEFORE anything
    # exists, so the refusal is not an artefact of an established table.
    check store.declareExtension(probeV3WithoutItsStep()) ==
      eoRefusedUnstorableVersion
    check store.readExtensionRegistry().len == 0
    check not store.extensionTableExists("ext_m12_probe")
    check store.captureEnabled

    check store.declareExtension(probeV1()) == eoCreated
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-a", "alpha", 3)) == ewWritten

    # And refused against an established table: the registry stays at 1 and
    # the table does not grow the column version 2 would have added.
    check store.declareExtension(probeV3WithoutItsStep()) ==
      eoRefusedUnstorableVersion
    check store.readExtensionRegistry()[0].schemaVersion == 1
    check "probe_weight" notin store.tableSql("ext_m12_probe")

    # REFUSED RATHER THAN SILENTLY MIS-STORED. The row a version-3 client
    # offers is shaped for a table this database does not have; writing it
    # would drop whatever version 3 added and leave a row that reads
    # afterwards as a complete observation. It is refused, and the table is
    # exactly as it was.
    check store.extensionRowCount(probeId) == 1
    check store.insertExtensionRow(probeV3WithoutItsStep(), ExtensionRow(
      hostId: "host-a", executionId: "exec-b",
      columns: @["probe_label", "probe_count"],
      values: @[extText("beta"), extInt(5)])) == ewRefusedUnstorableVersion
    check store.extensionRowCount(probeId) == 1
    check store.captureEnabled

    # A version-2 client, which DOES carry the step, is not refused: the
    # rule is about a version that cannot be stored, not about newness.
    check store.declareExtension(probeV2()) == eoMigrated
    check store.readExtensionRegistry()[0].schemaVersion == 2

    # THE CONVERSE, WITHOUT WHICH "REFUSE EVERYTHING" WOULD PASS THE CLAUSE
    # ABOVE. Equal is accepted and writes; OLDER is accepted and writes,
    # with the column it does not know left NULL.
    check store.declareExtension(probeV2()) == eoUpToDate
    check store.insertExtensionRow(probeV2(), ExtensionRow(
      hostId: "host-a", executionId: "exec-b",
      columns: @["probe_label", "probe_count", "probe_weight"],
      values: @[extText("beta"), extInt(5), extReal(1.5)])) == ewWritten

    check store.declareExtension(probeV1()) == eoAcceptedOlder
    check store.readExtensionRegistry()[0].schemaVersion == 2
    check "probe_weight" in store.tableSql("ext_m12_probe")
    check store.insertExecution(execution("host-a", "exec-c", 3000))
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-c", "gamma", 7)) == ewWritten

    let rows = store.readExtensionColumns(probeId,
      ["probe_label", "probe_weight"])
    check rows.len == 3
    check rows[0] == @["alpha", nullMarker]
    check rows[1] == @["beta", "1.5"]
    check rows[2] == @["gamma", nullMarker]

    # A version-3 client is STILL refused after the migration to 2, so the
    # refusal tracks what the database carries rather than a fixed number.
    check store.declareExtension(probeV3WithoutItsStep()) ==
      eoRefusedUnstorableVersion
    check store.insertExtensionRow(probeV3WithoutItsStep(),
      probeRow("host-a", "exec-c", "delta", 9)) == ewRefusedUnstorableVersion
    check store.extensionRowCount(probeId) == 3

  test "pruning an execution takes its extension rows with it":
    let dir = scratchDir("prune")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "o.sqlite")
    check store.captureEnabled
    seedSpine(store, "host-a")
    check store.insertExecution(execution("host-a", "exec-old-1", 1000))
    check store.insertExecution(execution("host-a", "exec-old-2", 2000))
    check store.insertExecution(execution("host-a", "exec-new", 9000))
    check store.declareExtension(probeV1()) == eoCreated

    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-old-1", "old-one", 1)) == ewWritten
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-old-2", "old-two", 2)) == ewWritten
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-new", "recent", 3)) == ewWritten

    # THE POSITIVE CONTROL, AND IT COMES FIRST. "The extension rows are
    # gone after the prune" is satisfied trivially by rows that were never
    # written, so the rows are asserted to EXIST before anything is pruned.
    check store.extensionRowCount(probeId) == 3
    # Ordered by the spine key, so `exec-new` sorts before `exec-old-*`.
    check store.readExtensionColumns(probeId, ["probe_label"]) ==
      @[@["recent"], @["old-one"], @["old-two"]]
    check store.readExecutions().len == 3

    # AND THE CASCADE IS NOT A NO-OP THE DATABASE WOULD HAVE DONE ANYWAY.
    # Deleting the parent while its extension row is still there is refused
    # by the foreign key, so the extension rows have to be removed by
    # RunQuota and cannot merely be found missing afterwards.
    check not store.runStatement(
      "delete from executions where execution_id = " &
        encodeText("exec-old-1") & ";")
    check "constraint" in store.lastError.toLowerAscii
    check store.readExecutions().len == 3
    check store.captureEnabled

    let outcome = store.pruneExecutionsBefore("host-a", 5000)
    check outcome.pruned
    check outcome.executionsRemoved == 2
    check outcome.extensionRowsRemoved == 2
    check outcome.extensionsCascaded == @[probeId]

    check store.readExecutions().len == 1
    check store.readExecutions()[0].executionId == "exec-new"
    check store.extensionRowCount(probeId) == 1
    check store.readExtensionColumns(probeId, ["probe_label"]) ==
      @[@["recent"]]
    # The rest of the spine is untouched: retention prunes executions, not
    # the hosts and runs they hang off.
    check store.readHosts().len == 1
    check store.readRuns().len == 1

  test "a registry row whose table is missing is refused, not worked around":
    # The registry is the only thing that says which extension tables
    # exist, so a row claiming a table that is not there is the one
    # inconsistency RunQuota cannot resolve by looking harder. BOTH places
    # that read the registry have to survive it, and they have to survive
    # it DIFFERENTLY:
    #
    # * `declareExtension` must REFUSE. Answering "up-to-date" would be a
    #   lie the client cannot detect, and its next write would land on a
    #   table that is not there -- which is not a constraint rejection, so
    #   it degrades the store and turns capture off FOR THE SPINE AND EVERY
    #   OTHER EXTENSION TOO.
    # * `pruneExecutionsBefore` must SKIP it and finish, which is the same
    #   reasoning read from the other end: one phantom row must not be able
    #   to stop retention for the whole host, and it is one statement in a
    #   single transaction away from doing exactly that.
    let dir = scratchDir("ghost")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "o.sqlite")
    check store.captureEnabled
    seedSpine(store, "host-a")
    check store.insertExecution(execution("host-a", "exec-old", 1000))
    check store.insertExecution(execution("host-a", "exec-new", 9000))
    check store.declareExtension(probeV1()) == eoCreated
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-old", "old-one", 1)) == ewWritten

    # A registry row for a table nobody created. The registry's own naming
    # check still applies to it, so this is a row the SCHEMA considers
    # perfectly well formed -- which is the point: nothing below the
    # registry can catch this.
    check store.runStatement(
      "insert into extension_registry values ('m12_ghost', 1, " &
        encodeText(probeOwner) & ", 'ext_m12_ghost', 1000);")
    check store.readExtensionRegistry().len == 2
    check not store.extensionTableExists("ext_m12_ghost")

    # REFUSED, and specifically not "up-to-date": the version the client
    # declares EQUALS the one the registry records, so every comparison
    # downstream of the missing-table check would have said yes.
    let ghost = ExtensionDeclaration(extensionId: "m12_ghost",
      owner: probeOwner, schemaVersion: 1, steps: @[labelOnlyStep()])
    check store.declareExtension(ghost) == eoRefusedShape
    check store.captureEnabled

    # And it is a refusal of THAT extension only -- the store is not now
    # broken for everyone, which is the OS-4 half of the clause.
    check store.declareExtension(probeV1()) == eoUpToDate
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-new", "recent", 2)) == ewWritten
    check store.extensionRowCount(probeId) == 2

    # RETENTION STILL RUNS, and the positive control comes first: the rows
    # the prune is about to remove are asserted to be there, so "they are
    # gone" cannot be satisfied by rows that never existed.
    check store.readExecutions().len == 2
    check store.extensionRowCount(probeId) == 2
    let outcome = store.pruneExecutionsBefore("host-a", 5000)
    check outcome.pruned
    check outcome.executionsRemoved == 1
    check outcome.extensionRowsRemoved == 1
    # `m12_ghost` sorts BEFORE `m12_probe`, so the phantom is the first
    # thing the cascade meets: it is skipped, and the real extension after
    # it is still reached.
    check outcome.extensionsCascaded == @[probeId]
    check store.readExecutions().len == 1
    check store.extensionRowCount(probeId) == 1
    check store.captureEnabled

  test "a prune that cannot finish removes nothing":
    # ONE TRANSACTION, asserted rather than described. A cascade that
    # removed the spine rows and then failed would leave extension rows
    # pointing at executions that no longer exist -- rows no query can
    # reach and no later pass would find, because the pass is driven by the
    # parent it just deleted.
    let dir = scratchDir("atomic")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "o.sqlite")
    check store.captureEnabled
    seedSpine(store, "host-a")
    check store.insertExecution(execution("host-a", "exec-old", 1000))
    check store.insertExecution(execution("host-a", "exec-new", 9000))
    check store.declareExtension(probeV1()) == eoCreated
    check store.declareExtension(guardV1()) == eoCreated
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-old", "old-one", 1)) == ewWritten
    check store.insertExtensionRow(guardV1(), ExtensionRow(
      hostId: "host-a", executionId: "exec-old",
      columns: @["probe_label"], values: @[extText("guard")])) == ewWritten

    # THE OBSTRUCTION MUST SIT ON THE EXTENSION THE CASCADE REACHES SECOND,
    # AND THAT IS THE WHOLE DIFFICULTY OF THIS TEST. The registry is read in
    # `extension_id` order, so `m12_guard` is cascaded before `m12_probe`,
    # and the batch runs under `sqlite3 -bail`. Obstruct the FIRST table and
    # the batch dies on its first statement with nothing yet done -- and
    # "nothing moved" then holds whether or not the pass is one transaction,
    # so the assertion would be about `-bail` rather than about atomicity.
    # Obstructing `m12_probe` means `m12_guard`'s rows are ALREADY DELETED
    # inside the open transaction when the failure lands, so the counts
    # below can only come back to 1 if that work was rolled back.
    #
    # The ordering is asserted rather than assumed, on the successful pass
    # below: if the registry ever stopped being read in that order this test
    # would go quietly vacuous again.
    #
    # A FOREIGN KEY violation rather than a `raise(abort)` on purpose: a
    # constraint failure is the caller's problem and leaves capture on,
    # which is what lets the same call be made again below. An abort is a
    # store that stopped working, and turns capture off for everyone.
    check store.runStatement("""
create table m12_probe_dependent (
  host_id text not null,
  execution_id text not null,
  foreign key (host_id, execution_id)
    references ext_m12_probe(host_id, execution_id)
);
insert into m12_probe_dependent values ('host-a', 'exec-old');
""")

    let outcome = store.pruneExecutionsBefore("host-a", 5000)
    check not outcome.pruned
    check outcome.executionsRemoved == 0
    check outcome.extensionRowsRemoved == 0

    # NOTHING MOVED. Not the spine, and not `m12_guard`, whose delete had
    # already run when the pass failed on `m12_probe`.
    check store.readExecutions().len == 2
    check store.extensionRowCount(probeId) == 1
    check store.extensionRowCount("m12_guard") == 1
    check store.captureEnabled

    # And with the obstruction gone the same call succeeds, so the arm
    # above failed for the reason it claims and not because the prune never
    # works.
    check store.runStatement("delete from m12_probe_dependent;")
    let second = store.pruneExecutionsBefore("host-a", 5000)
    check second.pruned
    check second.executionsRemoved == 1
    check second.extensionRowsRemoved == 2
    # The cascade order the arm above depends on, pinned.
    check second.extensionsCascaded == @["m12_guard", probeId]
    check store.readExecutions().len == 1
    check store.extensionRowCount(probeId) == 0
    check store.extensionRowCount("m12_guard") == 0

  test "a store that is not open refuses every extension operation":
    # OS-4 on this path too: the extension mechanism is capture, and
    # capture that cannot run must not fail anything.
    let dir = scratchDir("closed")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "o.sqlite"
    block:
      let store = openObservationStore(path)
      check store.captureEnabled
    check runSqlite(path,
      "pragma user_version = " & $(spineSchemaVersion + 1) & ";").ok

    let store = openObservationStore(path)
    check store.status == ssRefusedNewer
    check store.declareExtension(probeV1()) == eoUnavailable
    check store.insertExtensionRow(probeV1(),
      probeRow("host-a", "exec-a", "alpha", 1)) == ewUnavailable
    let outcome = store.pruneExecutionsBefore("host-a", 5000)
    check not outcome.pruned
    check outcome.detail == "store is not open"
