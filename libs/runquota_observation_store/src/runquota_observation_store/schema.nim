## The observation-store migration ladder.
##
## Migrations are versioned and forward-only. ``migrations[i]`` takes a
## database at ``user_version == i`` to ``user_version == i + 1``. A shipped
## step MUST NOT be edited afterwards: databases in the field were built by
## the text as it was, and ``t_observation_store_migration`` pins step 1 with
## its own frozen copy of the DDL so that editing it here is caught.
##
## Schema ownership: RunQuota owns every table below. No client may alter a
## spine table; product-specific facts go in ``ext_<extension_id>`` tables
## registered in ``extension_registry``.

const
  spineSchemaVersion* = 19'i64
    ## The schema version this build understands. A database whose
    ## ``user_version`` exceeds it is REFUSED, never degraded (see
    ## ``openObservationStore``).

  cpuProfileTable* = "execution_cpu_profiles"
    ## One optional CPU profile per execution (schema version 7), keyed and
    ## pruned with it. A spine table, not an extension: RunQuota reads it.

  memoryProfileTable* = "execution_memory_profiles"
    ## One optional memory profile per execution (schema version 8), with
    ## the CPU profile's shape and rules. A spine table: sizing reads it.

  runEndsTable* = "run_ends"
    ## One row per run whose end the daemon saw (schema version 10): the
    ## losses of the run's observations it counted, written once when the
    ## run ends. A spine table: a run's verdict is its ``runs`` row read
    ## with this one (``runVerdictCompleteness``).

  storeMetadataTable* = "store_metadata"
    ## Facts about the store file itself (schema version 12), as key and
    ## value: what a migration could not carry over, counted where a
    ## later reader finds it rather than only printed once.

  v12ProjectIdsTable* = "v12_project_ids"
    ## A TEMPORARY table the migration to version 12 reads, filled by the
    ## store before the step runs (``migrationPrelude``): SQLite has no
    ## SHA-256, so the project ids, which are content addresses, are
    ## computed in Nim and handed to the SQL step.
  v12ValidProjectSql* = "length(cast(project as blob)) between 1 and 256"
    ## A ``runs.project`` that can become a ``projects`` row: within
    ## ``validProjectName``'s bounds (``runquota_core/identity_ids``). A
    ## version-11 store did not bound the name, so the migration leaves a
    ## run whose name is outside them with no project and counts it in
    ## ``store_metadata`` as ``v12_unrecorded_projects``, rather than fail
    ## on every open.

  carriedExtensionTable* = "carried_extension_rows"
    ## Quarantine for extension rows a merge could not place, named here
    ## because it is a SPINE table RunQuota owns outright — it is not an
    ## ``ext_`` table and no product declares it.

  spineTableNames* = [
    "hosts",
    "hardware_identities",
    "host_hardware",
    "repositories",
    "tasks",
    "projects",
    "runs",
    "executions",
    "ambient_samples",
    "extension_registry",
    carriedExtensionTable,
    "users",
    cpuProfileTable,
    memoryProfileTable,
    runEndsTable,
    storeMetadataTable
  ]

  migrationV1 = """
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

  migrationV2 = """
alter table runs add column dropped_observations integer not null default 0;
alter table executions
  add column dropped_observations integer not null default 0;
"""

  # Version 3 makes "unchanged hardware MUST NOT accumulate profile rows"
  # structural instead of merely tested. A host has at most one *current*
  # profile -- one row whose ``valid_to`` is still open -- so a second one
  # cannot be inserted even by a client reaching past this library into
  # ``sqlite3``. Superseded rows are unconstrained: a machine may have as
  # many closed profiles as it has had hardware.
  migrationV3 = """
create unique index host_profiles_current
  on host_profiles(host_id) where valid_to_unix_millis is null;
"""

  # Version 4 adds the owner of an execution. One host-wide daemon means
  # one store holding every user's executions, so a row has to say whose
  # it is -- otherwise a uid-scoped query cannot be written at all and
  # "queries are scoped to the calling uid by default" is unimplementable.
  #
  # NULLABLE ON PURPOSE, twice over. Rows written before this column
  # existed have no owner to backfill, and inventing one would attribute
  # somebody's history to whoever happens to be reading. And a transport
  # that cannot report peer credentials (Windows named pipes today) must
  # write NULL rather than 0, because 0 is root and a wrong owner is worse
  # than an absent one.
  #
  # The value comes from the peer credentials of the connection, never
  # from anything the client declares: a client-declared owner would let
  # any participant write rows attributed to another user, which is the
  # failure the per-user boundary exists to prevent.
  migrationV4 = """
alter table executions add column owner_uid integer;
"""

  # Version 5 is where a merge puts an extension row it must CARRY and
  # must not let anybody query. Three of its columns are
  # decisions rather than storage.
  #
  # `queryable` is pinned to zero by a CHECK CONSTRAINT rather than by a
  # default. "Marked unqueryable" has to survive a client reaching past
  # this library into `sqlite3`, and a default is only a suggestion about
  # rows nobody named a value for.
  #
  # `payload` is OPAQUE and stays opaque: it holds the source's own column
  # names and their values, rendered as bytes. RunQuota carries it and
  # never reads a column out of it, which is the opaque-extensions rule's non-interpretation
  # clause applied to a row whose schema RunQuota does not have.
  #
  # THERE IS NO TIMESTAMP, AND THE OMISSION IS THE REQUIREMENT. A
  # `carried_at` column would make merging two sources in one order
  # produce a different database from the other order, because whichever
  # source arrived first would be stamped earlier. Merge must be
  # order-independent; a clock in this table would be the one thing that
  # destroys it.
  #
  # The foreign key to `executions` is what puts these rows inside the
  # retention cascade: a carried row is a fact about an execution, and it
  # is pruned with its parent like every other extension row.
  migrationV5 = """
create table carried_extension_rows (
  extension_id text not null,
  schema_version integer not null,
  host_id text not null,
  execution_id text not null,
  payload text not null,
  queryable integer not null default 0 check (queryable = 0),
  primary key (extension_id, schema_version, host_id, execution_id),
  foreign key (host_id, execution_id)
    references executions(host_id, execution_id)
);

create index carried_extension_rows_by_execution
  on carried_extension_rows(host_id, execution_id);
"""

  # Version 6 says WHO an owner id is. `executions.owner_uid` holds an
  # integer; on POSIX it is the uid, and on Windows -- where the credential
  # is a SID and not an integer -- it is the SID's hash with bit 62 set
  # (`runquota_core/owner_id`). Neither is readable by a person, and the
  # Windows one is not even reversible, so the table below records, ONCE per
  # owner, the principal the id was derived from and a name to show for it.
  #
  # `owner_uid` IS THE KEY AND NEVER CHANGES. `principal` is its preimage --
  # the uid in decimal, or the SID string -- and is immutable too: a second
  # principal arriving under an existing id is a hash collision, and the
  # trigger below turns it into an abort rather than letting two users
  # silently share a scope. The check constraint pins each kind to its range,
  # so a Windows id and a POSIX uid cannot be confused in a store merged
  # from both.
  #
  # `name` IS FOR DIAGNOSTICS AND MAY GO STALE: accounts get renamed. The
  # daemon refreshes it when the name it resolves for a connecting principal
  # differs from the stored one, and stamps `name_updated_at_unix_millis`
  # when it does; a principal that no longer resolves (a deleted account)
  # keeps its last known name rather than being overwritten with NULL. NULL
  # means "never resolved", which is why the two columns are NULL together.
  #
  # THE REFERENCE FROM `executions` IS A TRIGGER, NOT A FOREIGN KEY, and
  # that is the cheaper of two correct choices: SQLite cannot add a
  # constraint to an existing column, and rebuilding `executions` would
  # rebuild the table every extension and the merge quarantine point at.
  # The trigger enforces the same thing for every row written from now on,
  # and the backfill below makes it true of every row already there.
  #
  # TWO PASSES OVER WHAT IS ALREADY THERE.
  #
  # 1. Rows a WINDOWS daemon wrote before this version carry `owner_uid = 0`,
  #    and that 0 was never a credential: the named-pipe peer never set it,
  #    so every Windows client was recorded as root. docs/database.md says a
  #    wrong owner is worse than an absent one, so those rows are set to
  #    NULL -- "the owner is unknown", which is the truth, since the SID was
  #    never recorded. A Windows host is one whose hardware profile says
  #    `os = 'windows'`; a real uid 0 from a POSIX host merged into the same
  #    store is left alone. This is the one migration that edits
  #    `executions`, so the immutability trigger is lifted for that single
  #    statement and re-created from the same text.
  # 2. Every remaining owner is a POSIX uid (no other id space existed), and
  #    gets a `users` row with no name. The daemon fills the name in the
  #    next time that user connects.
  migrationV6 = """
create table users (
  owner_uid integer primary key,
  principal_kind text not null check (principal_kind in ('uid', 'sid')),
  principal text not null,
  name text,
  first_seen_at_unix_millis integer not null,
  name_updated_at_unix_millis integer,
  check ((principal_kind = 'uid' and owner_uid between 0 and 4294967295
            and principal = cast(owner_uid as text))
      or (principal_kind = 'sid' and owner_uid >= 4611686018427387904)),
  check ((name is null) = (name_updated_at_unix_millis is null))
);

create trigger users_principal_is_immutable
before update of owner_uid, principal_kind, principal on users
when new.owner_uid is not old.owner_uid
  or new.principal_kind is not old.principal_kind
  or new.principal is not old.principal
begin
  select raise(abort,
    'runquota: owner id collision: users.principal is the key''s preimage and never changes (constraint)');
end;

create trigger users_referenced_are_kept
before delete on users
when exists (select 1 from executions where owner_uid = old.owner_uid)
begin
  select raise(abort,
    'runquota: users rows referenced by executions are never deleted (constraint)');
end;

drop trigger executions_immutable;

update executions set owner_uid = null
where owner_uid = 0
  and host_id in (select host_id from host_profiles where os = 'windows');

create trigger executions_immutable
before update on executions
begin
  select raise(abort,
    'runquota: executions rows are immutable after write (OS-3)');
end;

insert into users (owner_uid, principal_kind, principal, name,
                   first_seen_at_unix_millis, name_updated_at_unix_millis)
select owner_uid, 'uid', cast(owner_uid as text), null,
       min(started_at_unix_millis), null
from executions
where owner_uid between 0 and 4294967295
group by owner_uid;

create trigger executions_owner_is_a_user
before insert on executions
when new.owner_uid is not null
  and not exists (select 1 from users where owner_uid = new.owner_uid)
begin
  select raise(abort,
    'runquota: executions.owner_uid names no users row (constraint)');
end;
"""

  # VERSION 7: CPU PROFILES. One optional row per execution, written in the
  # same statement batch as its execution and immutable like it. `samples`
  # is at most 256 little-endian u16 (CPU used per interval, milli-CPUs,
  # saturating), so the length check bounds the row whatever a client sends;
  # an execution without a profile has NO row, never a row of zeros.
  # Retention deletes these rows in the same transaction as their
  # executions (`pruneExecutions`), before the parents, so the foreign key
  # holds throughout.
  migrationV7 = """
create table execution_cpu_profiles (
  host_id text not null,
  execution_id text not null,
  interval_ms integer not null check (interval_ms > 0),
  samples blob not null
    check (length(samples) between 2 and 512 and length(samples) % 2 = 0),
  source text not null check (source in ('client-tree', 'client-self')),
  primary key (host_id, execution_id),
  foreign key (host_id, execution_id)
    references executions(host_id, execution_id)
);

create trigger execution_cpu_profiles_immutable
before update on execution_cpu_profiles
begin
  select raise(abort,
    'runquota: execution_cpu_profiles rows are immutable after write (OS-3)');
end;
"""

  # VERSION 8: SIZING DATA (what ``sizing_replay`` reads). Columns are ADDED, never rewritten: every
  # existing row reads NULL in them, which says "not recorded" -- a zero
  # request time or width would be a measurement nobody made -- and the
  # migration costs the same on a store of any size. ``executions`` keeps
  # its immutability trigger untouched: `alter table ... add column` is not
  # an update. ``after_execution_ids`` is a comma-separated list of
  # execution ids of the same run, '' for a declared empty list and NULL for
  # none declared. The memory profile mirrors the CPU profile of version 7:
  # MiB per interval, little-endian u16, at most 256 samples.
  migrationV8 = """
alter table runs add column project text;
alter table runs add column entry_point text;
alter table executions add column requested_at_unix_millis integer;
alter table executions add column cpu_granted_milli integer
  check (cpu_granted_milli is null or cpu_granted_milli >= 0);
alter table executions add column after_execution_ids text;

create index runs_by_project on runs(project);

create table execution_memory_profiles (
  host_id text not null,
  execution_id text not null,
  interval_ms integer not null check (interval_ms > 0),
  samples blob not null
    check (length(samples) between 2 and 512 and length(samples) % 2 = 0),
  source text not null check (source in ('client-tree', 'client-self')),
  primary key (host_id, execution_id),
  foreign key (host_id, execution_id)
    references executions(host_id, execution_id)
);

create trigger execution_memory_profiles_immutable
before update on execution_memory_profiles
begin
  select raise(abort,
    'runquota: execution_memory_profiles rows are immutable after write (OS-3)');
end;
"""

  # VERSION 9: THE `cap_exceeded` TERMINATION. A tree killed by the memory
  # cap its own grant carried is neither an `oom_killed` row (that word keeps
  # meaning killed for memory by something else: a host-wide OOM, an
  # ancestor's limit) nor a measurement of the command's need, and a reader
  # deciding what a command uses has to be able to leave it out by name.
  #
  # A CHECK CONSTRAINT CANNOT BE ALTERED IN SQLITE, so `executions` is
  # REBUILT, by the procedure the SQLite documentation gives for any change
  # `alter table` cannot make (https://www.sqlite.org/lang_altertable.html,
  # "Making Other Kinds Of Table Schema Changes"), with two departures that
  # this store's shape forces:
  #
  # * THE OLD TABLE IS NOT RENAMED AWAY AND THE NEW ONE INTO PLACE. A rename
  #   rewrites the `references executions(...)` clauses of the tables that
  #   point at it (the CPU and memory profiles, the merge quarantine and
  #   every product's `ext_` table), so they would follow the OLD table to
  #   its new name and be left pointing at a dropped one. Instead the rows
  #   are copied aside into a plain table, `executions` is dropped and
  #   created again under its own name, and the rows are copied back; the
  #   referencing tables never see a name change.
  # * FOREIGN KEYS ARE DEFERRED, NOT TURNED OFF. The step runs inside the
  #   migration's own transaction, where `pragma foreign_keys` is a no-op.
  #   `defer_foreign_keys` is honoured there and lapses at the commit: the
  #   drop's implicit delete leaves every profile and extension row an
  #   orphan for the length of the step, and the copy back re-parents each
  #   one, so the commit's check passes only if every row came back. A row
  #   lost on the way fails the commit and leaves the store at version 8.
  #   https://www.sqlite.org/pragma.html#pragma_defer_foreign_keys
  #
  # The columns are listed in the order the earlier steps gave them (version
  # 1's, then 2's, 4's and 8's additions), so a migrated store and a fresh
  # one have the same table, and the copy names every column on both sides
  # rather than relying on `select *`. Dropping the table drops its indexes
  # and triggers, so both indexes and both triggers (version 1's
  # immutability, version 6's owner reference) are created again from their
  # original text -- as version 6 did when it lifted the immutability
  # trigger for its one update. The `users` trigger that reads `executions`
  # names it only in its body, which is resolved when it fires.
  migrationV9 = """
pragma defer_foreign_keys = on;

create table executions_v8 as select * from executions;

drop table executions;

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
      ('exited', 'signalled', 'timeout', 'oom_killed', 'refused',
       'cap_exceeded')),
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
  dropped_observations integer not null default 0,
  owner_uid integer,
  requested_at_unix_millis integer,
  cpu_granted_milli integer
    check (cpu_granted_milli is null or cpu_granted_milli >= 0),
  after_execution_ids text,
  primary key (host_id, execution_id),
  foreign key (host_id, run_id) references runs(host_id, run_id),
  foreign key (host_id, host_profile_id)
    references host_profiles(host_id, profile_id)
);

insert into executions (execution_id, host_id, host_profile_id, run_id,
  command_stats_id, lease_id, started_at_unix_millis,
  finished_at_unix_millis, duration_millis, exit_status, termination,
  attempt, retry_of, peak_rss_bytes, cpu_user_millis, cpu_sys_millis,
  max_processes, major_page_faults, io_read_bytes, io_write_bytes,
  capture_completeness, dropped_observations, owner_uid,
  requested_at_unix_millis, cpu_granted_milli, after_execution_ids)
select execution_id, host_id, host_profile_id, run_id,
  command_stats_id, lease_id, started_at_unix_millis,
  finished_at_unix_millis, duration_millis, exit_status, termination,
  attempt, retry_of, peak_rss_bytes, cpu_user_millis, cpu_sys_millis,
  max_processes, major_page_faults, io_read_bytes, io_write_bytes,
  capture_completeness, dropped_observations, owner_uid,
  requested_at_unix_millis, cpu_granted_milli, after_execution_ids
from executions_v8;

drop table executions_v8;

create index executions_by_run on executions(host_id, run_id);
create index executions_by_command_stats_id on executions(command_stats_id);

create trigger executions_immutable
before update on executions
begin
  select raise(abort,
    'runquota: executions rows are immutable after write (OS-3)');
end;

create trigger executions_owner_is_a_user
before insert on executions
when new.owner_uid is not null
  and not exists (select 1 from users where owner_uid = new.owner_uid)
begin
  select raise(abort,
    'runquota: executions.owner_uid names no users row (constraint)');
end;
"""

  # Version 10 adds the END OF A RUN. A `runs` row is written when the run
  # begins -- its executions reference it, so it has to exist before the
  # first of them -- and is immutable after write, so a loss the daemon
  # suffers later in the run (an execution its writer queue had no room for,
  # a batch SQLite rolled back) had nowhere to go: the run read `complete`
  # with 0 drops whatever was lost. The daemon now counts those losses per
  # run and writes them here, once, when the run ends. A run's verdict is
  # the two rows read together: the drops summed, the completeness the worse
  # of the two. Immutable by trigger like `executions`; a run whose end the
  # daemon never saw has no row, and reads from `runs` alone.
  migrationV10 = """
create table run_ends (
  host_id text not null,
  run_id text not null,
  ended_at_unix_millis integer not null,
  capture_completeness text not null
    check (capture_completeness in ('complete', 'sampled', 'degraded')),
  dropped_observations integer not null
    check (dropped_observations >= 0),
  primary key (host_id, run_id),
  foreign key (host_id, run_id) references runs(host_id, run_id)
);

create trigger run_ends_immutable
before update on run_ends
begin
  select raise(abort,
    'runquota: run_ends rows are immutable after write');
end;
"""

  # VERSION 11: A RUN HAS AN OWNER. The owner of the session that registered
  # the run, recorded by the daemon from peer credentials like
  # `executions.owner_uid` and never declared by a client. Until now a run's
  # owner could only be inferred from its executions, so a run with none
  # (every action cached, admission refused, capture dropped its rows)
  # belonged to nobody: a query scoped to its owner could not find it, and
  # only a query over every user could count it.
  #
  # THE BACKFILL GIVES AN EXISTING RUN AN OWNER ONLY WHERE ITS EXECUTIONS
  # SETTLE IT: every one of them names an owner, and all name the same one.
  # A run with no executions, with one whose owner is unknown, or with two
  # owners keeps NULL, "the owner is unknown", because docs/database.md holds
  # a wrong owner worse than an absent one. `runs` has no immutability
  # trigger, so the update needs none lifted.
  #
  # THE REFERENCE TO `users` IS A TRIGGER, as `executions`' is (version 6),
  # and for the same reason: SQLite cannot add a constraint to an existing
  # column. Every owner the backfill copies already has a `users` row,
  # because version 6's trigger made it so for the executions it copies
  # from. The owner never changes once written, and a `users` row a run
  # names is kept like one an execution names, so `users_referenced_are_kept`
  # is re-created to cover both.
  migrationV11 = """
alter table runs add column owner_uid integer;

update runs set owner_uid = (
  select min(e.owner_uid) from executions e
  where e.host_id = runs.host_id and e.run_id = runs.run_id)
where exists (
    select 1 from executions e
    where e.host_id = runs.host_id and e.run_id = runs.run_id)
  and not exists (
    select 1 from executions e
    where e.host_id = runs.host_id and e.run_id = runs.run_id
      and e.owner_uid is null)
  and (select count(distinct e.owner_uid) from executions e
       where e.host_id = runs.host_id and e.run_id = runs.run_id) = 1;

create index runs_by_owner on runs(owner_uid);

create trigger runs_owner_is_a_user
before insert on runs
when new.owner_uid is not null
  and not exists (select 1 from users where owner_uid = new.owner_uid)
begin
  select raise(abort,
    'runquota: runs.owner_uid names no users row (constraint)');
end;

create trigger runs_owner_is_immutable
before update of owner_uid on runs
when new.owner_uid is not old.owner_uid
begin
  select raise(abort,
    'runquota: runs.owner_uid is recorded once and never changes (constraint)');
end;

drop trigger users_referenced_are_kept;

create trigger users_referenced_are_kept
before delete on users
when exists (select 1 from executions where owner_uid = old.owner_uid)
  or exists (select 1 from runs where owner_uid = old.owner_uid)
begin
  select raise(abort,
    'runquota: users rows referenced by executions or runs are never deleted (constraint)');
end;
"""


  # VERSION 12: THE IDENTITY CHAIN. A hardware identity, a repository, a
  # task and a project each become a row of their own, written once and
  # referenced by id from every event (docs/database.md, "The identity
  # chain"). The ids are content addresses (``runquota_core/identity_ids``):
  # ``hardware_id`` is the ``profile_hash`` the store already kept, so the
  # hardware rows come straight from ``host_profiles``; a project id is
  # computed in Nim and handed in through the temporary ``v12_project_ids``
  # table, because SQLite has no SHA-256.
  #
  # `runs` and `executions` are REBUILT by version 9's procedure (rows
  # copied aside, the table dropped and created again under its own name,
  # foreign keys deferred, so the tables that reference them never see a
  # rename): the minimum SQLite this store supports (3.27) has no
  # `drop column`, and both lose a column -- `runs.project` becomes
  # `runs.project_id`, `executions.host_profile_id` becomes
  # `executions.hardware_id` -- and `executions` gains `task_id` with its
  # foreign key, which `alter table` cannot add.
  #
  # TWO GUARDS turn a migration that would lose a fact into one that fails
  # and leaves the store at version 11. A run whose project has no id in
  # the handed-in table (one written after the store read the names)
  # fails the CHECK of the temporary `v12_guard` table; and every row
  # copied back must re-parent the profiles and extension rows that point
  # at it, or the deferred foreign keys fail the commit, as in version 9.
  #
  # AN EXECUTION WHOSE PROFILE ROW IS MISSING (a store that went through
  # the order-dependent merge of the closed-in-place profile can have
  # lost it) gets a NULL `hardware_id`, like one that never had a profile,
  # and the count is kept in `store_metadata` under
  # `v12_unresolved_hardware`. NULL is excluded from estimates and refused
  # by merge, so the migration does not launder it into a mergeable row.
  # Existing ambient samples keep a NULL `hardware_id`: inferring one from
  # validity intervals would trust exactly the intervals that record shows
  # can be wrong.
  #
  # The columns are listed in the order earlier steps gave them, with the
  # replaced column in its old place and `task_id` last, so a migrated
  # store and a fresh one have the same tables. Dropping `runs` drops what
  # version 11 hung on it -- `runs_by_owner` and the two owner triggers --
  # so the rebuild creates them again, verbatim; `users_referenced_are_kept`
  # is a trigger on `users` and survives.
  migrationV12 = """
pragma defer_foreign_keys = on;

create table hardware_identities (
  hardware_id text primary key,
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
  cpu_share_group text not null
);

insert into hardware_identities (hardware_id, cpu_model, physical_cores,
  logical_cores, ram_bytes, swap_bytes, disk_class, fs_type, arch, os,
  os_version, kernel_version, virtualization, cpu_share_group)
select profile_hash, cpu_model, physical_cores, logical_cores, ram_bytes,
  swap_bytes, disk_class, fs_type, arch, os, os_version, kernel_version,
  virtualization, cpu_share_group
from host_profiles
where rowid in (select min(rowid) from host_profiles group by profile_hash);

create table host_hardware (
  host_id text not null references hosts(host_id),
  hardware_id text not null references hardware_identities(hardware_id),
  first_seen_at_unix_millis integer not null,
  primary key (host_id, hardware_id)
);

insert into host_hardware (host_id, hardware_id, first_seen_at_unix_millis)
select host_id, profile_hash, min(valid_from_unix_millis)
from host_profiles
group by host_id, profile_hash;

create table repositories (
  repository_id text primary key,
  canonical_remote text not null
    check (length(cast(canonical_remote as blob)) <= 512)
);

create table tasks (
  task_id text primary key,
  repository_id text not null references repositories(repository_id),
  kind text not null check (length(cast(kind as blob)) <= 32),
  name text not null check (length(cast(name as blob)) <= 512)
);

create index tasks_by_repository on tasks(repository_id);

create table projects (
  project_id text primary key,
  name text not null check (length(cast(name as blob)) <= 256)
);

insert into projects (project_id, name)
select project_id, name from temp.v12_project_ids;

create table store_metadata (
  key text primary key,
  value integer not null
);

insert into store_metadata (key, value)
select 'v12_unresolved_hardware', count(*)
from executions e
where e.host_profile_id is not null
  and not exists (select 1 from host_profiles p
                  where p.host_id = e.host_id
                    and p.profile_id = e.host_profile_id);

create temp table v12_guard (
  unresolved_projects integer not null check (unresolved_projects = 0)
);

insert into store_metadata (key, value)
select 'v12_unrecorded_projects', count(*)
from runs
where project is not null
  and not (length(cast(project as blob)) between 1 and 256);

insert into temp.v12_guard
select count(*) from runs r
where r.project is not null
  and length(cast(r.project as blob)) between 1 and 256
  and not exists (select 1 from temp.v12_project_ids m
                  where m.name = r.project);

create table runs_v11 as select * from runs;

drop table runs;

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
  dropped_observations integer not null default 0,
  project_id text references projects(project_id),
  entry_point text,
  owner_uid integer,
  primary key (host_id, run_id)
);

insert into runs (run_id, host_id, tool, tool_version, invocation_kind,
  started_at_unix_millis, finished_at_unix_millis, exit_status,
  workspace_id, profile, git_commit, git_branch, capture_completeness,
  dropped_observations, project_id, entry_point, owner_uid)
select r.run_id, r.host_id, r.tool, r.tool_version, r.invocation_kind,
  r.started_at_unix_millis, r.finished_at_unix_millis, r.exit_status,
  r.workspace_id, r.profile, r.git_commit, r.git_branch,
  r.capture_completeness, r.dropped_observations,
  (select m.project_id from temp.v12_project_ids m where m.name = r.project),
  r.entry_point, r.owner_uid
from runs_v11 r;

drop table runs_v11;

create index runs_by_project on runs(project_id);
create index runs_by_owner on runs(owner_uid);

create trigger runs_owner_is_a_user
before insert on runs
when new.owner_uid is not null
  and not exists (select 1 from users where owner_uid = new.owner_uid)
begin
  select raise(abort,
    'runquota: runs.owner_uid names no users row (constraint)');
end;

create trigger runs_owner_is_immutable
before update of owner_uid on runs
when new.owner_uid is not old.owner_uid
begin
  select raise(abort,
    'runquota: runs.owner_uid is recorded once and never changes (constraint)');
end;

create table executions_v11 as select * from executions;

drop table executions;

create table executions (
  execution_id text not null,
  host_id text not null references hosts(host_id),
  hardware_id text,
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
      ('exited', 'signalled', 'timeout', 'oom_killed', 'refused',
       'cap_exceeded')),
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
  dropped_observations integer not null default 0,
  owner_uid integer,
  requested_at_unix_millis integer,
  cpu_granted_milli integer
    check (cpu_granted_milli is null or cpu_granted_milli >= 0),
  after_execution_ids text,
  task_id text references tasks(task_id),
  primary key (host_id, execution_id),
  foreign key (host_id, run_id) references runs(host_id, run_id),
  foreign key (host_id, hardware_id)
    references host_hardware(host_id, hardware_id)
);

insert into executions (execution_id, host_id, hardware_id, run_id,
  command_stats_id, lease_id, started_at_unix_millis,
  finished_at_unix_millis, duration_millis, exit_status, termination,
  attempt, retry_of, peak_rss_bytes, cpu_user_millis, cpu_sys_millis,
  max_processes, major_page_faults, io_read_bytes, io_write_bytes,
  capture_completeness, dropped_observations, owner_uid,
  requested_at_unix_millis, cpu_granted_milli, after_execution_ids,
  task_id)
select e.execution_id, e.host_id,
  (select p.profile_hash from host_profiles p
   where p.host_id = e.host_id and p.profile_id = e.host_profile_id),
  e.run_id, e.command_stats_id, e.lease_id, e.started_at_unix_millis,
  e.finished_at_unix_millis, e.duration_millis, e.exit_status,
  e.termination, e.attempt, e.retry_of, e.peak_rss_bytes,
  e.cpu_user_millis, e.cpu_sys_millis, e.max_processes,
  e.major_page_faults, e.io_read_bytes, e.io_write_bytes,
  e.capture_completeness, e.dropped_observations, e.owner_uid,
  e.requested_at_unix_millis, e.cpu_granted_milli, e.after_execution_ids,
  null
from executions_v11 e;

drop table executions_v11;

create index executions_by_run on executions(host_id, run_id);
create index executions_by_command_stats_id on executions(command_stats_id);
create index executions_by_task on executions(task_id);

create trigger executions_immutable
before update on executions
begin
  select raise(abort,
    'runquota: executions rows are immutable after write (OS-3)');
end;

create trigger executions_owner_is_a_user
before insert on executions
when new.owner_uid is not null
  and not exists (select 1 from users where owner_uid = new.owner_uid)
begin
  select raise(abort,
    'runquota: executions.owner_uid names no users row (constraint)');
end;

alter table ambient_samples
  add column hardware_id text references hardware_identities(hardware_id);

drop table host_profiles;

drop table temp.v12_guard;
drop table temp.v12_project_ids;
"""

  # VERSION 13: THE REGISTRY KEEPS EACH EXTENSION'S LADDER. A declaration
  # is data (``runquota_ladder``), so the store can keep what was declared:
  # the steps up to the registered version in their one byte form, and the
  # SHA-256 of that form. The ladder is what an export policy reads a
  # column's RELEASABLE mark from; the digest is what lets a second
  # declaration of one id and version, or a merge, be told it names another
  # schema (``refused-ladder-conflict``). Both stay NULL for an extension
  # registered while ladders were SQL text, which recorded no ladder; the
  # next data-form declaration of it records one. The CHECK keeps the pair
  # together and the digest in the identity style.
  migrationV13 = """
alter table extension_registry add column ladder blob;
alter table extension_registry add column ladder_digest text
  check ((ladder_digest is null) = (ladder is null)
    and (ladder_digest is null or (length(ladder_digest) = 71
      and substr(ladder_digest, 1, 7) = 'sha256:')));
"""

  # VERSION 14: THE SHIP JOURNAL (docs/database.md, "Shipping to the fleet
  # store"). Four daemon-owned tables: the journal of rows to ship, the
  # cursor and the shipper's backoff, the consent intervals and the count of
  # rows pruned before they were exported. None of them is shipped, merged
  # or exported. The INSERT TRIGGERS on the journaled spine tables write
  # each entry in the inserting statement's own transaction, whatever path
  # inserts the row; an extension table gets its trigger when it is created
  # (``fleet.ensureExtensionJournalTriggers``). They journal only rows of
  # the host ``fleet_shipping.journal_host_id`` names: with no row, or a
  # NULL, the journal is off, and rows merged in from another host's store
  # are never journaled. A child takes its execution's owner and start; a
  # run end its run's.
  migrationV14 = """
create table ship_journal (
  seq integer primary key autoincrement,
  table_name text not null,
  host_id text not null,
  row_id text not null,
  owner_uid integer,
  started_at_unix_millis integer
);

create table fleet_shipping (
  id integer primary key check (id = 1),
  journal_host_id text,
  acked_seq integer not null default 0,
  last_exported_seq integer not null default 0,
  last_success_at_unix_millis integer,
  consecutive_failures integer not null default 0,
  next_attempt_at_unix_millis integer,
  last_error text
);

create table fleet_consent (
  owner_uid integer not null,
  opened_at_unix_millis integer not null,
  closed_at_unix_millis integer,
  primary key (owner_uid, opened_at_unix_millis)
);

create table fleet_unshipped_pruned (
  table_name text primary key,
  row_count integer not null
);

create trigger runs__fleet_journal after insert on runs
when new.host_id = (select journal_host_id from fleet_shipping where id = 1)
begin
  insert into ship_journal (table_name, host_id, row_id, owner_uid,
    started_at_unix_millis)
  values ('runs', new.host_id, new.run_id, new.owner_uid,
    new.started_at_unix_millis);
end;

create trigger run_ends__fleet_journal after insert on run_ends
when new.host_id = (select journal_host_id from fleet_shipping where id = 1)
begin
  insert into ship_journal (table_name, host_id, row_id, owner_uid,
    started_at_unix_millis)
  select 'run_ends', new.host_id, new.run_id, r.owner_uid,
    r.started_at_unix_millis
  from runs r where r.host_id = new.host_id and r.run_id = new.run_id;
end;

create trigger executions__fleet_journal after insert on executions
when new.host_id = (select journal_host_id from fleet_shipping where id = 1)
begin
  insert into ship_journal (table_name, host_id, row_id, owner_uid,
    started_at_unix_millis)
  values ('executions', new.host_id, new.execution_id, new.owner_uid,
    new.started_at_unix_millis);
end;

create trigger execution_cpu_profiles__fleet_journal
after insert on execution_cpu_profiles
when new.host_id = (select journal_host_id from fleet_shipping where id = 1)
begin
  insert into ship_journal (table_name, host_id, row_id, owner_uid,
    started_at_unix_millis)
  select 'execution_cpu_profiles', new.host_id, new.execution_id,
    e.owner_uid, e.started_at_unix_millis
  from executions e
  where e.host_id = new.host_id and e.execution_id = new.execution_id;
end;

create trigger execution_memory_profiles__fleet_journal
after insert on execution_memory_profiles
when new.host_id = (select journal_host_id from fleet_shipping where id = 1)
begin
  insert into ship_journal (table_name, host_id, row_id, owner_uid,
    started_at_unix_millis)
  select 'execution_memory_profiles', new.host_id, new.execution_id,
    e.owner_uid, e.started_at_unix_millis
  from executions e
  where e.host_id = new.host_id and e.execution_id = new.execution_id;
end;
"""

  # SCHEMA VERSION 15: A REDACTED PRINCIPAL MAY BECOME THE REAL ONE. A
  # `default` export replaces a SID principal by a redaction token
  # (`redaction.rcOwnerPrincipal`), and merge treats the token as the
  # weaker side: merged into a store holding the token, the real principal
  # replaces it. The version-6 trigger refused every change of a principal,
  # so it is re-created to allow exactly that one change -- from a token to
  # a principal that is not a token -- and to refuse every other, as
  # before: a real principal never changes, and the owner id and the kind
  # never change at all.
  migrationV15 = """
drop trigger if exists users_principal_is_immutable;
create trigger users_principal_is_immutable
before update of owner_uid, principal_kind, principal on users
when new.owner_uid is not old.owner_uid
  or new.principal_kind is not old.principal_kind
  or (new.principal is not old.principal
      and not (substr(old.principal, 1, 10) = '[redacted:'
               and substr(new.principal, 1, 10) <> '[redacted:'))
begin
  select raise(abort,
    'runquota: owner id collision: users.principal is the key''s preimage and never changes (constraint)');
end;
"""

  # SCHEMA VERSION 16: THE SHIPPER'S DEFERRAL. A host whose `[fleet]
  # defer-while-leased` is true does not export while a lease is live, for
  # at most 24 hours; the daemon decides it inside ExportSince
  # (``fleet.deferExport``) and keeps here when deferring began (NULL: not
  # deferring) and how many exports it made anyway after 24 hours.
  # docs/database.md, "Shipping to the fleet store".
  migrationV16 = """
alter table fleet_shipping add column deferring_since_unix_millis integer;
alter table fleet_shipping add column forced_after_deferral integer not null
  default 0;
"""

  # SCHEMA VERSION 17: ERASURE. `runquota fleet share off` records that the
  # owner's rows that started before it are to be erased from the fleet
  # store and never exported again; export reads it as a condition on every
  # owner, listed or consenting. Daemon-owned, like the other fleet tables:
  # never exported, merged or shipped as a table of its own.
  # docs/database.md, "Shipping to the fleet store".
  migrationV17 = """
create table fleet_erasure (
  owner_uid                 integer not null,
  erased_before_unix_millis integer not null,
  requested_at_unix_millis  integer not null,
  primary key (owner_uid, erased_before_unix_millis)
);

create trigger fleet_consent__fleet_journal after insert on fleet_consent
when (select journal_host_id from fleet_shipping where id = 1) is not null
begin
  insert into ship_journal (table_name, host_id, row_id, owner_uid,
    started_at_unix_millis)
  values ('fleet_consent',
    (select journal_host_id from fleet_shipping where id = 1),
    new.owner_uid || '|' || new.opened_at_unix_millis, new.owner_uid,
    new.opened_at_unix_millis);
end;

create trigger fleet_consent_closed__fleet_journal
after update of closed_at_unix_millis on fleet_consent
when (select journal_host_id from fleet_shipping where id = 1) is not null
  and new.closed_at_unix_millis is not null
begin
  insert into ship_journal (table_name, host_id, row_id, owner_uid,
    started_at_unix_millis)
  values ('fleet_consent',
    (select journal_host_id from fleet_shipping where id = 1),
    new.owner_uid || '|' || new.opened_at_unix_millis, new.owner_uid,
    new.opened_at_unix_millis);
end;

create trigger fleet_erasure__fleet_journal after insert on fleet_erasure
when (select journal_host_id from fleet_shipping where id = 1) is not null
begin
  insert into ship_journal (table_name, host_id, row_id, owner_uid,
    started_at_unix_millis)
  values ('fleet_erasure',
    (select journal_host_id from fleet_shipping where id = 1),
    new.owner_uid || '|' || new.erased_before_unix_millis, new.owner_uid,
    new.erased_before_unix_millis);
end;
"""

  # SCHEMA VERSION 18: BENCHMARK RECORDS. A `runquota bench record` call
  # writes one record (the suite, the claimed commit and ref, the job's
  # OIDC token, stamped by the daemon with host, hardware, caller and
  # time) and one result per metric. Daemon-owned like the fleet tables:
  # never part of a full export or a merge; the record is journaled, and
  # its results travel with it in the artifact of its owner's class.
  # docs/database.md, "Benchmark records".
  migrationV18 = """
create table benchmark_records (
  host_id                 text not null references hosts(host_id),
  record_id               text not null,
  hardware_id             text not null
                            references hardware_identities(hardware_id),
  owner_uid               integer not null,
  task_id                 text not null references tasks(task_id),
  run_id                  text,
  git_commit              text,
  git_ref                 text,
  mode                    text not null
                            check (mode in ('measure', 'correctness')),
  recorded_at_unix_millis integer not null,
  oidc_jwt                text,
  oidc_jti                text unique,
  primary key (host_id, record_id)
);

create table benchmark_results (
  host_id       text not null,
  record_id     text not null,
  metric        text not null,
  unit          text not null,
  value         real not null,
  direction     text not null check (direction in ('smaller', 'bigger')),
  samples       integer not null check (samples > 0),
  shape         text not null,
  verdict       text,
  condition_gap text,
  extra         text,
  primary key (host_id, record_id, metric),
  foreign key (host_id, record_id)
    references benchmark_records(host_id, record_id)
);

create trigger benchmark_records__fleet_journal
after insert on benchmark_records
when new.host_id = (select journal_host_id from fleet_shipping where id = 1)
begin
  insert into ship_journal (table_name, host_id, row_id, owner_uid,
    started_at_unix_millis)
  values ('benchmark_records', new.host_id, new.record_id, new.owner_uid,
    new.recorded_at_unix_millis);
end;
"""

  # WHAT A RUN'S TREE COULD NOT GIVE BACK, ITS CGROUP'S PEAKS (memory with
  # page cache, and swap), AND THE SIZE ITS CALLER STATED. All are NULL on
  # every row from before, which reads as "not recorded": nothing is computed
  # for those. `need_covers_run` is 0 when `need_bytes` is only a lower
  # bound, and there exactly when it is. `stated_memory_bytes` is NULL when
  # nothing was stated, so a 0 would be a contradiction.
  # `capture_reason` has no CHECK list: SQLite cannot widen one without
  # rebuilding the table.
  migrationV19 = """
alter table executions add column need_bytes integer
  check (need_bytes >= 0);
alter table executions add column need_covers_run integer
  check (need_covers_run in (0, 1)
    and (need_covers_run is null) = (need_bytes is null));
alter table executions add column leaf_peak_bytes integer
  check (leaf_peak_bytes >= 0);
alter table executions add column leaf_swap_peak_bytes integer
  check (leaf_swap_peak_bytes >= 0);
alter table executions add column stated_memory_bytes integer
  check (stated_memory_bytes > 0);
alter table executions add column capture_reason text;
"""

  migrations* = [migrationV1, migrationV2, migrationV3, migrationV4,
                 migrationV5, migrationV6, migrationV7, migrationV8,
                 migrationV9, migrationV10, migrationV11, migrationV12,
                 migrationV13, migrationV14, migrationV15, migrationV16,
                 migrationV17, migrationV18, migrationV19]
    ## Index ``i`` migrates ``user_version`` ``i`` to ``i + 1``.

static:
  doAssert migrations.len == int(spineSchemaVersion)
