# Database Posture

RunQuota maintains two kinds of durable state, with different maturity.

## Learned resource estimates

Estimates keyed by the opaque command stats id, used for admission and OOM
prevention. Held in memory on the hot path (O(1) lookup) and flushed
asynchronously to SQLite. This is scheduler metadata only and MUST NOT affect
cache identity.

## Observation store

RunQuota is the system of record for program-execution observations: one durable,
immutable row per executed process, with host and versioned hardware identity,
resource peaks, ambient host load, and product-specific facts in extension tables.

This document describes the schema, the extension mechanism, retention,
cross-host merge, redaction and the write path. Observations reach the
daemon over its socket today. A shared-memory ring that carries them off the
client's hot path is planned, with the socket kept as its fallback (see the socket write-path
and ring measurements below).

Both Reprobuild and the CodeTracer test runner are clients of this store; the
test runner reports each test process it runs.

Note the daemon boundary in `AGENTS.md`: `runquotad` is a lease authority and does
not monitor client process trees. Per-execution resource figures are therefore
**client-reported**, as they already are for learned estimates; the daemon samples
only host-wide totals and derives foreign load by difference.

The implementation lives in `libs/runquota_observation_store`. Capture is on
unless `runquotad --measurement capture=off` turns it off (see "Capture is on
by default" below); the socket write path's benchmark measures its overhead as the fallback's
cost and supplies the client-declared run boundaries the `runs` row is still
missing.

### What exists today

The execution spine (`runs`, `executions`), `hosts`, the identity tables
(`hardware_identities`, `host_hardware`, `repositories`, `tasks`,
`projects`; see "The identity chain" below), `ambient_samples` and
`extension_registry` are created, migrated, written and read. The daemon opens the store at startup — after binding its endpoint,
see "When the endpoint appears" — and reports on stdout whether capture is on.

**Domain extensions are live as a mechanism, with no extension yet using
it.** A product declares an extension — an id, an owner, a schema version
and a forward-only ladder — and RunQuota creates the `ext_<extension_id>`
table, migrates it when a newer client arrives, accepts an older client
unchanged, and refuses one declaring a version it has no route to rather
than writing that client's rows into a shape it was not built for.
Retention cascades from the spine into every registered extension in one
transaction, driven by `extension_registry` rather than by any list in
RunQuota. **An extension's version and the spine's move independently**:
neither migration touches the other's schema. The two extensions that will
really exist, `ext_test_execution` and `ext_repro_action`, belong to the test runner's
history reporter and to Reprobuild's action table;
the mechanism was deliberately built and gated against a synthetic
extension so that no one product's shape decided what it can express.

**A declaration is data, never SQL.** A ladder is a list of steps, and each
step is a list of five kinds of operation: create the table, add a column,
create an index, release a column, and create a *run-keyed* table. A column has a name, one of four types (`text`, `integer`,
`real`, `blob`), whether it is required, an optional default, an optional
list of allowed values, and whether it is *releasable*. RunQuota writes every
statement itself: the two key columns, the primary key on them and the
foreign key to `executions` are always its own, names that would need quoting
are refused rather than quoted, and defaults and allowed values are written
as literals RunQuota encodes. The composed statements run on a connection
that can attach no database, under a SQLite authorizer
([`sqlite3_set_authorizer`](https://www.sqlite.org/c3ref/set_authorizer.html))
that admits only the extension table's own DDL and the handful of built-in
functions SQLite's own `alter table` calls. SQLite does not show the authorizer
the functions in an added column's DEFAULT or CHECK, so the composed text is
also checked for any parenthesis outside RunQuota's own constructs, and for
`select`. A client that predates the data form and sends SQL text is answered
`refused-format`, and none of its text runs. A client talking to a daemon
that predates the data form sends that daemon the DDL its own copy of the
composer renders, so even an older daemon runs only RunQuota's composition.

**The registry keeps the ladder it was declared with.** `extension_registry`
records each extension's steps up to its registered version in the ladder's
canonical byte form (`ladder`, the same bytes the protocol carries) and the
SHA-256 of those bytes (`ladder_digest`, `sha256:` and 64 lowercase hex
digits). One extension id and version name one schema: a declaration whose
steps differ from the recorded ladder for the versions both cover is refused
`refused-ladder-conflict`, and nothing runs. That covers a second ladder for
the registered version, an older client's first steps, and a newer client
that rewrites a step instead of adding one. A releasable column is the owning
product's statement that the column carries no path, branch name or command
shape, so an export policy that redacts extension text may keep it.
RunQuota records the mark with the ladder and does not interpret the column.
A column is marked where it is declared, or **released** by a later step:
`releaseColumn(name)` marks a column an earlier step declared releasable
from that step's version on. A release composes no SQL, so the table and
every row it already holds stay as they are; the mark lives only in the
recorded ladder, and it covers the column's rows whenever they were
written, since the mark is about the column. A release is refused
`refused-format` when no earlier step declares the column, when it names a
key column, or when the column is already releasable (marked where it was
declared, or released before). It is protocol minor 32
(`LadderReleaseMinor`, operation kind 4): a daemon reads it only from a
client that announced that minor, and answers an older client's kind 4
`refused-format`; a client refuses a ladder with a release to an older
daemon itself, `refused-unstorable-version`, and sends nothing, so a
product that must run there declares the version before the release. The
store's schema does not change. A RunQuota that predates releases cannot
decode a recorded ladder holding one, and reads it as it reads any ladder
it cannot decode: nothing in it is releasable, and every declaration of
that extension conflicts with it.
**Run-keyed extensions.** A fact about a run that no execution carries -- a
build whose every action was a cache hit executes nothing -- goes in a
run-keyed table. `createRunTable(columns)` (operation kind 5, protocol minor
35, `RunExtensionMinor`) creates it as the first operation of step 0, in
place of `createTable`: RunQuota keys it on (`host_id`, `run_id`,
`row_index`) with a foreign key to `runs`, and reserves those names and
`execution_id` from its payload. A client records a row with
`recordRunExtensionRow(session, rowIndex, ...)` (one-way `RunExtensionRow`,
kind 71): the daemon writes it under the run its session registered, never
one the client names, and a second row at the same index is ignored. The
daemon queues at most 1,048,576 rows a run (`MaxRunExtensionRowsPerRun`) and
262,144 of any one extension (`MaxRunExtensionRowsPerRunExtension`), a
repeated index counted again; a row past either is refused, counted in
`extension_rows_refused` and `run_extension_rows_capped` (`runquota
observations`), and counted among the run's dropped observations in its
end record (`run_ends`). Reads
(`queryStats` of the extension's rows) answer `run_id` and `row_index`
first, scoped by the run's owner. Retention does not cascade into it, since
runs are never pruned; a merge carries it when the receiver has it and
refuses the merge, writing nothing, when it does not; and it is not
journaled for the fleet store yet, so its rows stay on the host. A client
sends neither the kind nor the row to an older daemon, and answers such a
declaration `refused-unstorable-version` itself.
An extension registered while ladders were SQL text has no recorded ladder,
and conflicts with nothing, until a data-form declaration records one: the
first declaration of its registered version, or the first that migrates it.
Either is accepted only when its steps up to the registered version compose
exactly the columns the table has, and is otherwise refused
`refused-ladder-conflict`.

**Attaching a row asks the database nothing.** Admitting a row needs two
facts from `extension_registry` — that the extension is registered, and
what schema version this database carries — and both were read out of the
store for every row, which through the `sqlite3` command line is a
subprocess spawn per observed execution, taken on the daemon thread under
the daemon-wide lock. Measured at 21 ms per row on an Apple M3 Max, or
1.4 seconds for a 64-action build. It was invisible from the outside
because `rqExtensionRow` is one-way: the spawn appeared in no round-trip
latency, and a build that sends its rows at the end — which is when a build
system knows its output sizes — showed it only as the next request on that
connection waiting behind the backlog. A declaration must precede any row
and reads the registry authoritatively, so that read now furnishes the
answer for every row that follows it (it runs on the declaring connection's
worker before the request takes the daemon-wide lock, and what it learned is
merged into the daemon's memory under the lock, the higher version winning); a row naming an extension this daemon
has not seen declared still falls through to the database and is still
refused. `extension_registry_reads` in the `observations` inspection
subject counts the reads that reach the database, which is what makes "one
per declaration" and "one per row" distinguishable from outside.

**Two writers run against that one store, not one.** Both are background
threads, and both exist so that nothing on the lease path waits for IO:

- The **observation writer** takes the execution spine. Recording is an
  in-memory append under an uncontended lock — one `runs` row per registered
  session, one immutable `executions` row per finished lease — and a drain
  thread batches them to SQLite. A full queue drops the row and counts it;
  losing an observation always beats perturbing the work being observed.
  Each loss is also charged to its run: the queue refusing a row, a batch
  rolled back, a `LeaseFinished` refused as contradictory, and a lease
  released or reclaimed while its execution was still running. One
  execution is charged once, however many of those happen to it. A `runs`
  row is not lost that way: every later execution of the run names it, and
  `executions`' foreign key to `runs` would refuse each one and its whole
  batch with it. A `runs` row the queue refuses is owed by the daemon and
  offered again ahead of the run's next row, and an execution whose run is
  still owed its row is not queued at all (it is counted dropped and charged
  to the run). A `runs` row rolled back with its batch goes back to the
  front of the writer's next pass, for up to five passes, and is then
  handed back to the daemon, which owes it again. It is counted dropped
  only when its run ends without it; `run_rows_owed` in
  `runquota observations --json` says how many runs are owed theirs now. A
  `runs` row is written when its
  session registers and never changes, so when the session ends the daemon
  writes the run's **end record** (`run_ends`, schema version 10): the
  count, and `degraded` when it is not 0. A run's verdict is the two rows
  read together (the drops summed, the worse completeness), and the export's
  `run_capture_completeness` / `run_dropped_observations` and sizing replay
  read it that way. `runquota observations --json` reports
  `run_ends_written` and `run_ends_lost`.
- The **ambient sampler** takes `ambient_samples`, on a fixed cadence rather
  than on an event. `--ambient-sample-interval-millis N` sets the cadence and
  `0` turns it off. **It writes only while at least one lease is live.** Fixed
  cadence means independent of execution *boundaries*, not independent of
  whether any work exists: a sample taken while nothing is leased can never be
  joined to an execution, so it is a row no query can reach, and without the
  gate a one-second cadence would write about 86k such rows per host per day
  through an idle night. Gating costs no information and bounds ambient growth
  by build activity, the same bound the spine already obeys. Bounded retention
  is scheduled by the daemon as well — see "Retention" below — so both
  tables are bounded in row count and in age, not only by how much work the
  host does.

Because there are two of them, every connection has a 5-second busy timeout:
under WAL a second writer is refused at once rather than queued, and that
refusal must read as "wait", not as a store that has stopped working.

**SQLite runs in the daemon's process.** The daemon used to run the `sqlite3`
command-line tool once per batch, per learned-estimate write and per
aggregate publication — about 170 processes for a 64-action build, and most
of what recording cost. It now calls the library itself
(`libs/runquota_core/src/runquota_core/sqlite_inproc.nim`), and no path of
the daemon starts a `sqlite3` process:

- The library is **loaded at start-up, not linked**: from the path recorded
  when the binary was built (the Nix package and dev shell record nixpkgs'
  `libsqlite3`), else the platform's usual name. `RUNQUOTA_SQLITE_LIBRARY`
  in the daemon's environment overrides both and is then the only candidate;
  it carries the trust of `LD_PRELOAD` and, like it, is ignored when the
  process runs set-user-ID, set-group-ID or with file capabilities. A
  candidate is accepted only if every function RunQuota calls resolves, its
  version is at least 3.27.0 (`VACUUM INTO`) and it was built thread-safe;
  otherwise the next one is tried.
  A library that cannot be loaded turns capture off with the reason on the
  startup line, and the daemon goes on granting leases — the same
  degradation a missing `sqlite3` tool used to cause.
- **Every value a client supplied is bound** to a prepared statement: rows,
  extension rows, learned estimates, and the stats key, owner and profile
  of a query. SQL text is only what RunQuota composes itself (schema,
  migrations, extension declarations, retention, merge, export).
- Bound statements run on **pooled connections**, each used by one thread
  at a time, put back only with no transaction open, and reopened when the
  file was removed, replaced or made unwritable; idle ones are evicted least
  recently used first. A batch is one `begin immediate`
  transaction, rolled back whole on any failure. SQL text runs on a
  connection of its own, closed after it, as the tool's run was.
- While the daemon runs, committed rows may still be in the `-wal` sidecar,
  because a pooled connection keeps the store open; the daemon closes its
  connections when it stops, which checkpoints them into the main file. Read
  a live store through the daemon, or copy it with `VACUUM INTO` (the backup
  path does), never by copying the main file alone.

The sampler reads **host-wide totals only**: `runquotad` is a lease authority
and does not inspect client process trees, so `self_*` is the arithmetic sum of
what clients report about their own live executions and `foreign_*` is the
residual, clamped at zero. Nothing feeds `self_*` in production yet — RQSP
carries no in-flight figures from a running client — so a live daemon currently
records everything it admitted as foreign, and the socket write path is where
that is wired up.

A tick that cannot support a measurement writes **no row** and is counted
instead: an unavailable reading, a pair of kernel counters that did not move, a
counter that went backwards, a sample whose millisecond was already taken, and
an interval over which no lease was live. Every tick lands in exactly one of
those buckets or produces a row, which the suite asserts as an identity.
A row of zeros would not read as "not measured", it would read as an idle
machine. Only macOS/arm64 has ever sampled; the Linux branch is written from
`/proc` and has never executed, and every other platform reports unavailable.

Host identity and the hardware dimension are live. The machine's `host_id` is
128 random bits kept in a **host-wide, daemon-owned** state file
(`--host-identity-file PATH`, defaulting to `/var/db/runquota/host-id` on macOS,
`C:\ProgramData\runquota\host-id` on Windows and `/var/lib/runquota/host-id`
elsewhere).
**That directory must already exist**, with the right owner and a mode (on
Windows, a DACL) nobody else can write: see "Provisioning the host-wide state
directory and the rendezvous" below. The daemon never creates it, verifies its
ownership and mode -- or owner and DACL -- on every start, and where it is
missing or untrustworthy capture is off — path and reason named.
`runquotad` is one daemon per host,
so the file that names the machine has to be as host-wide as the daemon that
owns it: a per-user file — which is what this was before, under
`XDG_STATE_HOME` — makes one machine present as several, and that is the
failure mode hardest to notice, because the aggregates still carry *a* hardware
dimension and simply never pool. `host_id` is not derived from the hostname, the
address, or anything else two machines can share, because a derived identity
silently merges the histories of unrelated machines. At startup the daemon
detects its hardware and hashes the descriptive columns; the hash is the
hardware's identity (see "The identity chain" below). Unchanged hardware
writes nothing. A change adds a hardware row and a (host, hardware) pair and
closes nothing, so already-written `executions` keep pointing at the hardware
that was current when they ran, and hardware that comes back returns to its
earlier id.

### The identity chain (schema version 12)

Hardware, a repository, a task and a project are each a row of their own,
written once and referenced by id from every event, so no event repeats an
identity's content:

```text
execution ──► task ──► repository
    ├──► host ──► host_hardware ──► hardware identity
    ├──► hardware identity  (the one current when it ran)
    ├──► run ──► host, project
    └──► owner (users)
```

| Table | Key | Content |
|-------|-----|---------|
| `hardware_identities` | `hardware_id` | the descriptive hardware columns; no host, no interval |
| `host_hardware` | (`host_id`, `hardware_id`) | `first_seen_at_unix_millis` |
| `repositories` | `repository_id` | `canonical_remote` (at most 512 bytes) |
| `tasks` | `task_id` | `repository_id`, `kind` (at most 32 bytes), `name` (at most 512 bytes) |
| `projects` | `project_id` | `name` (at most 256 bytes) |

**The ids are content addresses**, so any reporter computes them with no
round trip and sends only the id: `sha256:` and the SHA-256, in lowercase
hex, of a version tag on the first line followed by one field per line written
`name=<byte length>:<value>`, which no value can forge a boundary in.
`hardware_id` is the profile hash the store always kept (tag
`runquota-host-profile/1`), so two machines with identical hardware share it.
The others are `runquota-repository/1` over `canonical_remote`,
`runquota-task/1` over `repository_id`, `kind` and `name`, and
`runquota-project/1` over `name`. The encodings never change: a changed rule
is a new tag, which gives new ids rather than colliding with the old ones.
`libs/runquota_core/src/runquota_core/identity_ids.nim` holds them, and
`tests/unit/t_identity_ids.nim` pins them.

A repository's `canonical_remote` is the URL of the remote the client builds
from with the scheme, credentials, port and every trailing `/` and `.git`
removed, an SCP-style `git@host:owner/name` rewritten as `host/owner/name`
(`user@[::1]:path` as `[::1]/path`), and the host lowercased; the path is
lowercased only on `github.com`. Canonicalizing the result again changes
nothing, which is what the daemon checks of a declared remote. A host must be
a host name (letters, digits, `.`, `-`, `_`) or a bracketed IP literal, and a
remote with any other host counts as having none. `host:repo` and
`host:/repo` give the same id. A `file://` remote, a path or no remote gives `local:` and the
repository's root commit (the smallest by hash when there are several); a
shallow clone has no root and names the empty repository, whose
`canonical_remote` is `''`. A task outside any repository names the empty
repository too.

`executions` carries `hardware_id` (in place of the old per-host profile id)
and a nullable `task_id`; a non-NULL (`host_id`, `hardware_id`) must be a
`host_hardware` row. `runs` carries `project_id` in place of the project's
name. `ambient_samples` carries the daemon's `hardware_id`, and a daemon that
could not establish its hardware writes no samples. The daemon stamps the
host and hardware itself; a client supplies only the task and the project.
A row that names an identity is queued together with that identity's row, so
a row is never written without its identity and retention can never leave its
reference dangling. The identity row is inserted when new, and replaces a row
the store holds only as a redacted copy (one merged in from a `default`
export); otherwise the existing row stands. A project name or a task outside
the bounds (an empty name, one longer than the table holds, a remote that is
not canonical) is written as no project or no task, never as a refused
batch; the daemon already refuses one on the wire.

**Reads are per host and hardware.** Because identical machines share a
`hardware_id`, every estimate, ranking, sizing profile and published
aggregate groups by (`host_id`, `hardware_id`); nothing pools two hosts'
rows. `runquota profile` and `runquota sizing` write a profile as
`<host_id>/<hardware_id>`.

**Migrating to version 12** fills the hardware rows from the old profiles,
gives each execution its profile's hash (NULL when it had no profile, or when
its profile row was missing; that count is kept in `store_metadata` under
`v12_unresolved_hardware`), turns each run's project name into a `projects`
row (a name that is empty or longer than 256 bytes, which version 11 did not
bound, leaves the run with no project, counted under
`v12_unrecorded_projects`), keeps old ambient samples with a NULL `hardware_id`, and drops the old
profile table. `runs` and `executions` are rebuilt in place, as version 9
rebuilt `executions`; the rebuilt `runs` keeps its `owner_uid` and the
version-11 triggers on it. It is one transaction: a failure leaves
version 11.

Two detection notes. `swap_bytes` is recorded at whole-GiB granularity because
macOS has no configured swap size — the dynamic pager grows swap files on
demand, and a byte-exact figure would mint a fresh hardware profile every time
it did. Only macOS/arm64 has ever run the detector; the Linux branch is written
from `/proc` and `/sys` and has never executed, and there is no Windows branch
beyond what the Nim runtime already knows.

Columns the RQSP protocol does not carry — IO byte counts, and a run's
finish status — are stored as SQL `NULL`, which reads as "not declared". They
are deliberately not stored as zero: a zero is a measurement, and nobody made
it. CPU user and system time come from the launcher's wait for the tree's root
(the `LeaseFinished` totals block, protocol minor 4) and are `NULL` only for a
finish without it, such as one from an older client. Schema version 7 adds
`execution_cpu_profiles`: an optional CPU profile per execution (see the
book's observation store chapter, "CPU totals and profiles").

`executions.owner_uid` (schema version 4) says whose lease a row records. One
host-wide daemon means one store holding every user's executions, so a query
has to be able to say whose rows it is about. The value is taken by the daemon
from the connection's **peer credentials** and never from anything the client
declares — a client-declared owner would let any participant write rows
attributed to another user — and a Hello whose declared uid disagrees with the
peer credentials is refused rather than corrected, unless the Hello says the
client runs in another user namespace (a container's client on the host
daemon, whose uid is the container's own); its owner is then still the peer
credential. The daemon checks that claim against what the kernel shows of the
peer (`/proc/<pid>/status` `NSpid`, `/proc/<pid>/ns/user` where it may follow
it, and `/proc/<pid>/uid_map`) and refuses a
client that is itself the peer and claims namespaces it is not in. It is `NULL`, not `0`, where
the transport cannot report credentials: `0` is root, and a wrong owner is
worse than an absent one.

### When the endpoint appears

**The endpoint is bound before the store is opened, and leases are served
while it is checked.** Opening an existing store runs `pragma quick_check`
over the whole file (see "Corruption handling"), and the default store is
host-wide and grows for as long as the host builds: at 287–337 MB the check
measured 3–17 s warm and 148 s cold. `runquotad` used to do that before it
bound its endpoint, so for all of it the daemon had no socket and had printed
nothing, and a client that starts a daemon and waits a bounded time for it
reported it unreachable.

The degrade-never-fail rule already said the store is secondary to lease service — a store that fails
its check degrades to no capture and the daemon keeps serving leases — so
nothing about admission waits for the verdict. The order is now:

1. The rendezvous directory is verified and the endpoint bound; the first
   startup line (`runquotad listening …`) is printed and flushed.
2. The worker pool starts and connections are served. On Windows,
   `SERVICE_RUNNING` is reported here.
3. On a thread of its own, the store is opened — check, migrations, host
   identity, hardware profile — and the writer, ambient sampler and retention
   sweeper are started. Then the second and third startup lines are printed,
   with exactly the content they always had.

What this keeps: the check still runs, in full, on every start, and **nothing
is written into or read out of the store before it has passed**. Until then
the store's status is `verifying` (`store_status` in `runquota inspect
observations`, where `capture_enabled` is `false`; `store_report`
and `runquota status` say since when), which every store operation
refuses exactly as it refuses a degraded store. Sessions registered in that
window are served, and what they finish in it is not recorded; their run is
opened when the store is installed (below). Extension declarations in it are
answered `unavailable`, as they are by a daemon with capture off.

What a reader of the startup output should rely on: the **three lines are
unchanged in number, order and content**, and a reader that consumes all three
still learns the store's verdict from them. The socket existing now means "the
daemon serves leases", no longer also "the store has been checked"; a reader
that needs capture to be live must read the three lines (or ask
`runquota inspect observations`) rather than infer it from the socket.

Two consequences, stated rather than discovered:

- **The owner ledger is seeded when the store is installed.** A Hello answered
  during verification is judged against the owners seen by this daemon only;
  an owner-id collision with an owner recorded by an EARLIER daemon is refused
  from the moment the store is installed, not before.
- **An owner first seen during verification is recorded when the store is
  installed.** Its `users` row is queued then, ahead of any execution its
  still-open connection can finish (see "users" above).
- **A session registered during verification gets its run when the store is
  installed.** Its `runs` row is queued then, in registration order and dated
  from the registration, so every lease it finishes after that, a sub-lease's
  included, has a run to name and is recorded. A finish that still finds no
  run for its session while capture is on is counted in `dropped`, never lost
  without a count. Pinned by
  `tests/integration/t_session_registered_before_capture_is_recorded.nim`
  and `libs/runquota_daemon/tests/t_session_before_capture_gets_its_run.nim`.
- **A shutdown during verification waits for the check.** The check running
  on its thread is not interrupted; the daemon joins the thread before it
  stops the writer threads that thread starts.

`tests/integration/t_endpoint_serves_before_store_verification.nim` pins the
rest of this against a store whose check is held up by a real exclusive lock.

### What the owner id is on each platform

`libs/runquota_core/src/runquota_core/owner_id.nim` is the one definition,
used by the daemon (from the peer) and by the client (for its own Hello):

| Platform | Credential the daemon reads | `owner_uid` |
|---|---|---|
| Linux, macOS | the Unix socket's peer uid (`SO_PEERCRED`, `getpeereid`) | the uid, `0 … 2^32 − 1` |
| Windows | the named pipe's client pid → that process's token → the token user SID | `(be64(sha256(SID)[0..7]) & (2^62 − 1)) \| 2^62` |

**Windows ids are a hash of the SID string**, as `ConvertSidToStringSidW`
renders it (`S-1-5-21-…`). A hash needs no lookup and no domain rules, both
ends compute it from the SID alone, and it is the same for one account on every
host. Bit 62 is always set and bit 63 always clear, so every Windows id is a
positive 64-bit integer `≥ 2^62`, never `0`, and above every POSIX uid: rows
merged from a Linux store and a Windows store cannot mistake one platform's
owner for the other's. SHA-256 because it is the stable cryptographic hash
RunQuota already carries (`runquota_core/sha256`, tested against the FIPS 180-4
vectors); the id is persisted and merged, so the function can never change.
An operator can reproduce one with `sha256sum`: the first 16 hex digits of
`printf '%s' "$SID" | sha256sum`, top two bits cleared, bit 62 set. Until
this existed every Windows client was recorded as `0` — root — and the Hello
check compared `0` with `0`.

A named-pipe peer whose token cannot be read has **no** owner: it is
`peerIdentityUnavailable`, its rows carry `NULL`, and a scoped query answers
empty rather than widening. A client and a daemon on Windows have to be upgraded
together: a client from before this change declares `0` and is refused, with a
message saying why.

### `users`: who each owner is (schema version 6)

A uid is not something a reader maps to a person by eye, and a SID hash is not
even reversible, so each owner is recorded **once** in `users`, and
`executions.owner_uid` references it:

| Column | Notes |
|---|---|
| `owner_uid` | Primary key; the same integer `executions.owner_uid` holds |
| `principal_kind` | `uid` or `sid`; a check constraint pins `uid` to `0 … 2^32 − 1` with `principal` equal to its decimal, and `sid` to `≥ 2^62` |
| `principal` | What the id was derived from: the uid in decimal, or the SID string. Immutable |
| `name` | For display: the login name (`getpwuid_r`) or `DOMAIN\user` (`LookupAccountSidW`); `NULL` if it never resolved |
| `first_seen_at_unix_millis` | When the daemon first recorded this principal |
| `name_updated_at_unix_millis` | When `name` last took its current value; `NULL` exactly when `name` is |

The daemon writes the row **from peer credentials** — the principal is the one
the connection's credentials name, never anything the client sent — when a
principal first connects, queued on the observation writer ahead of every row
that principal's leases can produce. The name is resolved on the connection's
own worker **before** the daemon-wide lock, because resolution can block on
NSS/LDAP or a domain controller.

**An owner first seen while capture is off still gets its row.** A Hello
answered before capture is on — most often while the store is still being
verified (see "When the endpoint appears") — cannot write anything, but the
daemon remembers the principal and the name it resolved to. When the store is
installed it queues the row for every such owner, and it checks again ahead of
every execution it queues, so a connection opened before capture and used
after it does not have its executions refused by `executions_owner_is_a_user`.
A row the writer refused at the door is owed in the same way and queued again
ahead of that owner's next execution. A row that was queued and then rolled
back with its batch (a lock held past the busy timeout, a full disk) is not
lost with it: the writer puts it back at the front of its next pass, for up
to five passes, and only then counts it in `owner_records_lost` and hands the
owner back to the daemon, which owes it a row again.

**When `users` cannot be read.** The daemon reads `users` once, when it opens
the store, to seed the ledger it judges every Hello against. A read that fails
— a damaged page, an unreadable file, a lock held past the busy timeout, or a
row that does not decode — is not taken for an empty table. Until a read works:

- leases are granted as always; admission does not read `users`;
- a Hello is accepted and its owner remembered, but no `users` row is written,
  and every row that names an owner is dropped and counted in
  `owner_rows_dropped`, a known owner's included: without the table the daemon
  cannot tell a known owner from a different principal on its id;
- a Hello from a second principal on an id already seen is accepted too:
  without the table neither outranks the other, so the first to connect does
  not lock out the one the table names;
- what is scoped to an owner answers unavailable, with the reason: the stats
  subjects executions, extension rows and export, the sizing export, a fleet
  consent change, and a benchmark record (`runquota bench record`), which
  would write a row naming its owner. A distribution, a ranking, a sizing
  profile and a sizing replay are aggregates and are still answered;
- the daemon reads the table again, off its lock, at most once every 30
  seconds on a monotonic clock and one read at a time; a request may ask for
  a read but never makes one come sooner;
- the `observations` inspection subject shows `owner_table: "unread"`, the
  kind of failure in `owner_table_failure`, `owner_table_retries`, and
  `store_healthy: false`. Kinds and counts only: the database's own text,
  which can name the file, is in the daemon's log.

Once a read works, every owner remembered meanwhile is judged as at its Hello.
One whose id the table gives to a different principal, or, where the table
has no row for the id, any principal but the first seen on it, gets no row and
is counted in `owner_collisions_refused`. From its next request on, every
request it makes is refused, whatever its kind, on the connection it already
holds and at any later Hello, except ending a lease: the leases it already
holds run to their end, and nothing they finish is recorded. A request that
had already passed its check when the read refuses its principal is served:
what it stored is not undone (a growth change stored is applied, a
declaration prepared is answered, a benchmark row written stays), and only
an answer computed from a read (sizing, stats) is refused before it leaves.
Every other owner gets its row, and recording resumes. Rows dropped
meanwhile are not recovered.

**Renames.** The key is stable across a rename — a uid or a SID does not change
when an account's name does — but the stored name can go stale. When the name
the daemon resolves for a connecting principal differs from the stored one, the
name is replaced and `name_updated_at_unix_millis` stamped; `owner_uid` is
never touched. An account that no longer resolves (deleted, or its domain
unreachable) **keeps its last known name** rather than being overwritten with
`NULL`. The rule is in the upsert itself, not only in the daemon, so a tool or
a second daemon life writing the same row cannot erase a name either.

Three triggers make the rest structural rather than a property of the daemon:

- `executions_owner_is_a_user` refuses an execution whose `owner_uid` names no
  `users` row. It is a trigger rather than a foreign key because SQLite cannot
  add a constraint to an existing column, and rebuilding `executions` would
  rebuild the table every extension and the merge quarantine reference.
- `users_principal_is_immutable` aborts any write that would change a row's
  principal. A second principal under an existing id is a **hash collision** —
  vanishingly rare at 62 bits, about one in 10^13 for a thousand accounts — and
  two accounts sharing an id would share a scope, so it fails loudly. The daemon
  also refuses such a Hello outright, from a ledger it seeds from `users` at
  startup, and counts it as `owner_collisions_refused` in the `observations`
  inspection subject (beside `owners_known`, `owner_records`,
  `owner_records_written` and `owner_records_lost`, which are kept out of
  `queued` and `dropped` because an owner row is not an observation).
- `users_referenced_are_kept` refuses deleting an owner rows still reference.
  Retention never deletes `users`, for the reason it never deletes `hosts`.

**The migration.** Version 6 gives every owner already in `executions` a
`users` row (kind `uid`, no name; the daemon fills the name in the next time
that user connects), and sets to `NULL` the `owner_uid = 0` that every Windows
daemon before it recorded — identified by a host whose hardware profile says
`os = 'windows'`. That `0` was never a credential, and the SID it should have
been was never recorded, so "owner unknown" is the truth; a real uid 0 from a
POSIX host in the same store is left alone. It is the one migration that edits
`executions`, so it lifts the immutability trigger for that single statement
and re-creates it from the same text.

`runquota stats export` carries `owner_name` beside `owner_uid` on every row,
from `users`. It is the name as last refreshed, so a renamed account shows its
new name on its old rows — which is the point of keeping it in one place. The
header's `scope owner-uid N` line still shows the number: carrying a name
there would change the RQSP `StatsResponse` frame, and that is a protocol
change this one does not make.

## Provisioning the host-wide state directory and the rendezvous

`runquotad` needs two directories that **the install step creates and the
daemon never does**. It keeps this machine's `host_id` in the first and binds
its socket in the second:

| Platform | State directory | Owner | Mode |
|----------|-----------------|-------|------|
| macOS | `/var/db/runquota` | the account `runquotad` runs as | `0755` |
| Linux | `/var/lib/runquota` | the account `runquotad` runs as | `0755` |
| Windows | `C:\ProgramData\runquota` | the account `runquotad` runs as, SYSTEM, or Administrators | no mode: a DACL, see "On Windows: the owner and the DACL" |

| Platform | Rendezvous directory | Owner | Group | Mode |
|----------|----------------------|-------|-------|------|
| macOS | `/var/run/runquota` | the account `runquotad` runs as | `runquota` | `0750` |
| Linux | `/run/runquota` | the account `runquotad` runs as | `runquota` | `0750` |
| Windows | — (named pipes) | — | — | — |

The socket inside it is `runquotad.sock`, mode `0660`, group `runquota`.

**The rendezvous path contains nothing derived from the caller.** It is not
under `XDG_RUNTIME_DIR`, not `<tmp>/runquota-$UID`, and not anywhere else a
second user would compute differently — because a second user who computes a
different path does not fail to reach the daemon, they start a daemon of their
own, and two daemons then admit against their own view of one machine's budget.

**Membership in the `runquota` group is the admission control.** A user who is
in it can traverse the directory and connect to the socket; a user who is not
is refused by the kernel, before any RunQuota code runs — the directory's
missing search bit and the socket's own mode both bite, and on macOS the socket
mode alone is enough. Adding a user to the group is how an operator says "you
may participate in the managed-resource system on this host":

```sh
# Linux
sudo usermod -aG runquota alice
# macOS
sudo dseditgroup -o edit -a alice -t user runquota
```

### When the group does not exist: single-user mode

**A `runquota` group that cannot be resolved does not switch the group check
off.** The group *is* the admission boundary, so a daemon that merely skipped
the comparison would keep a `0750` directory reachable by whatever group it
happened to inherit — a boundary nobody chose and nothing verified.

Instead the endpoint degrades, visibly and to something smaller:

| | Group resolves | Group does not resolve |
|---|---|---|
| Rendezvous directory | `0750`, group `runquota` | `0700`, owner-only |
| Socket | `0660`, group `runquota` | `0600`, owner-only |
| Who may connect | the owner and every group member | the owner only |
| `runquotad` says | nothing extra | `single-user mode: …` on its listening line |

So a host-wide daemon on an unprovisioned host degrades **visibly to a per-user
one** rather than invisibly to no boundary at all. It still starts and still
serves leases: admission is the mission, and a missing group entry must not take
out a machine's build-capacity governor. Create the group and restart to serve
every member of it.

`RUNQUOTA_ENDPOINT_GROUP` overrides the group name, and accepts a numeric gid
for hosts whose group is real but not resolvable by name.

Both directories' **ownership and mode are verified on every daemon start and
every client attach**, and a squatted or wrong-moded one is refused rather than
used — path and mode named. (On Windows it is the state directory's owner and
DACL that are verified, on every daemon start; there is no rendezvous directory
to check.) Existence is not trust: a state directory owned by
the wrong uid lets any local user replace `host-id` and thereby fork this
machine's history or merge it with another machine's, and a rendezvous
directory owned by the wrong uid is a rendezvous point somebody else controls.

The paths are also written down once, machine-readably, in `nix/host-state.nix`,
and `tests/integration/t_host_identity_refusal.nim` asserts that file agrees
with `hostWideStateDir` and `hostWideEndpointDir` in the daemon's source.

**On a host where the directory is missing, capture is off.** The daemon still
starts and still serves leases — admission is the mission, and an advisory
subsystem must not take out a machine's build capacity — but it prints the path
and the reason on stdout and records nothing. It does **not** mint an identity
for the current process: an id nothing wrote down would be a different machine
on every invocation, no two rows would ever pool, and the aggregates would still
carry a hardware dimension, so nothing would look wrong. That failure has no
symptom at the point of use, which is why it is a refusal.

### Explicit private endpoints on POSIX

An invocation that owns its own temporary daemon can select
`RUNQUOTA_ENDPOINT_SCOPE=private`. Set it for **both** the daemon and its
clients, and give them the same absolute socket path (`runquotad --socket`
and `RUNQUOTA_SOCKET`). Create a unique private directory for the invocation.
The directory must belong to its effective uid with mode `0700`; the socket
is created and verified as `0600`. Installed `runquota` accounts, and the
host owner/group overrides, do not change this explicit private policy.
The listening line identifies the endpoint as private.

Absent this selection, or with `RUNQUOTA_ENDPOINT_SCOPE=host`, the existing
host policy applies. Unknown values are refused. Private selection cannot
use the implicit default endpoint or a path inside the canonical host
rendezvous directory. It refuses existing endpoint objects on bind, and wrong
owner, modes or symbolic links on attach. Shutdown removes only the socket
inode the listener created.

This capability does not discover services or authorize bypassing them. Use
the configured host service when one governs the invocation; a trust or access
refusal from that service must not trigger a competing private daemon. The
launcher owns the private daemon's lifetime and must stop it when the invocation
ends. Windows named-pipe discovery and daemon lifetime are unchanged.

### On Windows: the owner and the DACL

Windows has no mode bits to read -- the kernel checks an object's **owner** and
its **DACL** -- so the same invariant, *nobody but the daemon can replace what
lives in the state directory*, is stated on those. `runquotad` refuses the
state directory, and turns capture off exactly as the POSIX check does, unless
every rule below holds:

| Rule | What is refused | Why |
|------|-----------------|-----|
| It is a directory | a file, or a **reparse point** (junction, symlink): it is opened with `FILE_FLAG_OPEN_REPARSE_POINT` and never followed | a link's own ACL says nothing about the directory the daemon would write through it (the POSIX check uses `lstat` for the same reason) |
| Its **owner** is the account `runquotad` runs as, SYSTEM (`S-1-5-18`), or Administrators (`S-1-5-32-544`) | any other owner, named by account and SID | the owner of a Windows object can always rewrite its DACL, so a directory another account owns is one another account controls. SYSTEM and Administrators are accepted because they already control every file on the host; trusting them adds nobody who could not already replace `host-id` |
| It **has a DACL** | a NULL DACL | Windows reads a NULL DACL as "Everyone: full control" |
| No **allow ACE** grants a write right to anyone else | an ACE granting `WD`, `AD`, `WEA`, `WA`, `DC`, `D`, `WDAC`, `WO`, `GW` or `GA` to any principal other than the owner, the daemon's account, SYSTEM, Administrators, `OWNER RIGHTS` or `CREATOR OWNER` -- named by principal, scope and rights | the Windows form of "group- or world-writable". **Inherit-only ACEs count**: an ACE that applies only to children is exactly what would hand another user the `host-id` the daemon is about to create. `CREATOR OWNER` resolves, on each child, to that child's creator, and this rule is what restricts who may create one. `CREATOR GROUP` is refused: it resolves to the creator's primary *group*, whose members nobody vetted |
| Every allow ACE can be read | an ACE whose trustee this code cannot read | "could not tell who it grants" is not "grants nobody" |

Deny ACEs only ever remove access and are not consulted. Read and traverse
rights for other users are allowed: they are the Windows form of the `0755`
in the table above. There is no Windows form of the POSIX check's *exact*
mode -- a DACL has no single canonical value -- so the invariant is what is
enforced, for the default directory and for one named with
`--host-identity-file` alike. The check is `inspectDirectoryAcl` in
`runquota_ipc`; `tests/unit/t_host_state_directory_rules.nim` takes this table
one row at a time, and `tests/integration/t_host_state_directory_trust.nim`
asserts the refusals against a real daemon.

**Why a bare `mkdir` is not enough.** `C:\ProgramData` hands every directory
created under it `BUILTIN\Users:(CI)(WD,AD,WEA,WA)` -- any local user may add
files and subdirectories -- so `mkdir C:\ProgramData\runquota` on its own makes
a state directory in which another user can create `host-id` or
`observations.sqlite3` before the daemon does, and own it. The daemon refuses
that directory, and its refusal ends with the `icacls` line that repairs it,
with the daemon's own account already filled in.

### Under Nix

The flake ships the install step:

- `nixosModules.runquotad` — a systemd unit plus `StateDirectory=runquota`,
  `RuntimeDirectory=runquota` and two `systemd.tmpfiles` rules, so
  `/var/lib/runquota` and `/run/runquota` both exist with the right owner,
  group and mode from activation onwards. A third rule creates
  `/etc/runquota` (`root`, `0755`); `services.runquotad.hostConfig` renders
  the host budget file into it as a store link, and a changed budget reloads
  the unit (`ExecReload`, `runquota config reload`) instead of restarting it.
- `darwinModules.runquotad` — a `runquota` user and group (uid
  `services.runquotad.uid`, default `390`; gid `services.runquotad.gid`,
  default `502`; members from `services.runquotad.members`), and a launchd
  job that runs as root, `install -d`s `/var/db/runquota` and
  `/var/run/runquota` for that account at every start, then runs the daemon
  as the account through coreutils `chroot --userspec`. nix-darwin's
  `postActivation` step creates `/etc/runquota`, and asks a running daemon to
  reload when `hostConfig` (rendered the same way) changes.

Both modules are **evaluated** by `checks.module-eval` in `flake.nix`, which
puts each through its real module system — nix-darwin is reached transitively
via `inputs.nixos-modules.inputs.nix-darwin` — and asserts on the resulting
assembled activation script, launchd job and `serviceConfig`, accounts, tmpfiles rules and unit
`serviceConfig`. Run it with `nix build .#checks.<system>.module-eval`. Neither
module has been *activated* on a real host by this repository's tests;
evaluation is what is claimed, and it is claimed equally for both.

```nix
{
  imports = [ runquota.nixosModules.runquotad ];   # or darwinModules
  services.runquotad.enable = true;
}
```

### By hand

On a host not managed by Nix, run once, as the account `runquotad` will run as
(`$(id -u)` below is that account's uid — run this while logged in as it):

```sh
# macOS
sudo mkdir -p /var/db/runquota && sudo chown "$(id -u)" /var/db/runquota && sudo chmod 0755 /var/db/runquota
sudo mkdir -p /var/run/runquota && sudo chown "$(id -u)":runquota /var/run/runquota && sudo chmod 0750 /var/run/runquota

# Linux
sudo mkdir -p /var/lib/runquota && sudo chown "$(id -u)" /var/lib/runquota && sudo chmod 0755 /var/lib/runquota
sudo mkdir -p /run/runquota && sudo chown "$(id -u)":runquota /run/runquota && sudo chmod 0750 /run/runquota
```

On Windows there is only the state directory -- the endpoint is a named pipe,
which lives in the kernel object namespace and needs no directory. **The MSI
creates it** (2026-09-30): reprobuild's packaging layer gained a
`HostDirectory` (`repro_dsl_stdlib/packaging`), which the MSI producer renders
as a `CreateFolder` under `CommonAppDataFolder` with a `PermissionEx Sddl`
(`MsiLockPermissionsEx`, Windows Installer 5.0), and
`packaging/runquota_dist.nim` declares `C:\ProgramData\runquota` with
`WindowsStateDirSddl`:

```text
D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)
```

-- protected (nothing inherited from `C:\ProgramData`), full control for
SYSTEM and Administrators, read and traverse for every user: the same access
the command below gives, minus the operator's own account, which the service
(SYSTEM) does not need. The directory is owned by the installer's account
(SYSTEM or Administrators), which the check accepts, and it is `Permanent`:
an uninstall leaves it and its contents. `tests/unit/t_host_state_directory_rules`
applies that SDDL to a real directory and asserts the daemon's check accepts
it. The MSI writes no host budget file, there or anywhere; see "The host
budget file" below. The authoring is unit-tested in reprobuild's
`t_packaging_msi_authoring`. A sample package using it was built with the
pinned WiX 3.14, and its `MsiLockPermissionsEx`, `CreateFolder` and
`Component` rows were read back (Permanent).
RunQuota's own x64 and ARM64 MSI packages were built and qualified in release
rehearsal `37142894685` at `3138d5a`: actual tables, ICE validation,
administrative extraction and exact template bytes pass. This does not yet
qualify a complete service installation on an operator's machine.

On a host that got RunQuota some other way -- a hand-built binary, Scoop, which
installs unelevated and cannot create it -- create it once, from an elevated
`cmd.exe`, as the account `runquotad` will run as -- or, for the shipped
service, which runs as SYSTEM, from any elevated `cmd.exe`: the first two
grants already cover SYSTEM, and the third then only adds you:

```bat
mkdir "C:\ProgramData\runquota" && icacls "C:\ProgramData\runquota" /reset && icacls "C:\ProgramData\runquota" /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" "%USERDOMAIN%\%USERNAME%:(OI)(CI)F" "*S-1-5-32-545:(OI)(CI)RX"
```

`/inheritance:r` drops the `BUILTIN\Users` write ACE `C:\ProgramData` would
otherwise hand the directory; the grants then give full control to SYSTEM,
Administrators and the daemon's account, and read/traverse to every user --
the `0755` of the POSIX rows. `/reset`, first and on its own, drops every
*explicit* ACE: `/grant:r` replaces a principal's grant only for the same
inheritance flags, so an explicit `Users:(CI)(WD,AD,...)` would survive it. A
directory that already exists needs only the two `icacls` commands, which are
what the daemon's refusal prints. Tightening a directory does not vet what is
already in it: on a host where another user could write there, check the owner
of any `host-id` or `observations.sqlite3` it holds before trusting them.

`/run` (and `/var/run` on macOS) is cleared on boot, so the rendezvous
directory has to be re-created at every boot — which is what
`RuntimeDirectory=` does on NixOS and the launchd job's start step does on
nix-darwin, and
what an init script or a `tmpfiles.d` drop-in has to do elsewhere.

The daemon's own refusal message prints this command with the uid already
filled in, so an operator who hits it does not have to come back here.

`--host-identity-file PATH` overrides the location for a test or an unusual
host. It does not change the rule: the directory containing `PATH` must exist
before the daemon starts.

### The host budget file

The daemon's budget is read from `runquotad.toml`. It is configuration, not
state: on POSIX it lives in `/etc/runquota`, and on Windows in
`<Program Files>\runquota\etc`, never in the state directory, which a daemon's
account must be able to write.
A file that an account other than an administrator could change is ignored
(see the daemon guide, "The host file"):

| Platform | File | Directory owner, mode | Provisioned by |
|----------|------|-----------------------|----------------|
| Windows | `<Program Files>\runquota\etc\runquotad.toml` | Program Files' rights: administrators write, users read | the MSI makes the folder with the example; an administrator writes the file |
| Windows, earlier | `C:\ProgramData\runquota\runquotad.toml` | | NOT READ; the daemon and `runquota config show` say where the file belongs |
| Linux | `/etc/runquota/runquotad.toml` | `root`, `0755`; file `0644` | the deb/rpm/Arch package, as a conffile / `%config(noreplace)`; the NixOS module (`hostConfig`, or an empty directory) |
| macOS | `/etc/runquota/runquotad.toml` | `root:wheel`, `0755` | the nix-darwin module |

The file the POSIX packages seed, and the MSI's `runquotad.toml.example`,
is `packaging/etc/runquotad.toml`, byte for byte the daemon's
`HostConfigTemplate`, with every key commented out: installing it changes no
budget. The daemon reads the file and never writes or creates it. `runquota
config set` writes it -- atomically, validated by the daemon's reader, never
creating the directory -- and needs the rights its directory grants: an
elevated prompt on Windows, root elsewhere. The daemon's account only reads it,
and a budget is not a secret, so the file is world-readable.

## Capture is on by default

Capture is the `capture` measurement. Every measurement is held to a budget
(with all of them on, a build may take at most 1% more wall and CPU time than
with all of them off), and the overhead gate (`just bench-overhead-gate`)
measures capture against it. Capture is **on by default** all the same: its
readers need the history to already exist at the moment a question is
asked, and nobody can retroactively capture the week that would have
answered "did this test ever pass on this host". A cost the gate measures is
work to reduce, not a reason to turn it off. `runquotad --measurement
capture=off` turns it off.

A daemon started for a test or a benchmark therefore names its own host
state (`--host-identity-file` in a scratch directory) or turns capture off;
otherwise it records into the host's store.

With capture on, `runquotad` with no store flag records into
`<host state directory>/observations.sqlite3` — beside the host identity
file, in the same directory the install step above provisions. The two are
derived from one another rather than being two constants, so an operator who
relocates the host state with `--host-identity-file` relocates the store with
it and the two can never disagree.

Where, in precedence order:

| Setting | Effect |
|---|---|
| `--no-write-stats` | Capture off; `--measurement capture=on` beside it is refused (exit 2) rather than settled by argument order. Nothing is opened, no store file and no host identity file is created, and admission carries on untouched. Wins over `--observation-db`. |
| `--measurement capture=off` | Capture off; the startup report says so and names the switch. |
| `--observation-db PATH` | Capture into `PATH`. Naming a file does not turn capture back on once it is off. |
| neither | Capture into the host default beside the host identity file. |

The ambient sampler writes into the store, so with capture off no ambient
samples are taken either.

On a host where the state directory has not been provisioned, capture
degrades to off with a report naming the directory and the command that
creates it — the same degrade-never-fail degradation a corrupt store gets, and for the same
reason: an advisory subsystem may not take out a machine's build capacity.

`runquota observations --json` (RQSP inspection subject `observations`)
reports whether
capture is on, which store is open, how many in-flight client reports were
accepted and refused, and how many rows were dropped or failed to write.
A batch the store refused is counted in `write_failures`, and the reason
SQLite gave for the latest one is `last_write_error` (empty while
`write_failures` is 0); the first such failure is also printed on the
daemon's stdout, once.

## Reading it back

`runquotad` is the **only sanctioned reader**. No client may open the database
file directly; queries go over the socket as `StatsQuery`/`StatsResponse`
(`runquota_client.queryStats`), and never on the observation ring, which is a
one-way MPSC write path of the opposite shape.

Two consumers share one interface, differing in aggregation rather than in
mechanism: a **resource distribution** over a stats key, for admission, and
**rows and rankings**, for the human and agent surfaces.

Five rules shape every answer:

- **Host qualification.** Every response carries the host profile identity of
  the rows it summarises, and rows from two hardware profiles are never pooled
  into one set of figures. A caller wanting cross-host data asks for it
  explicitly and receives one distribution *per profile*.
- **Unknown is not zero.** A key with no history answers `unknown`; a key whose
  history happens to be all zeros answers `known`, with zeros. Callers treat
  unknown as "use the declared or default estimate".
- **Uid scoping.** Row and ranking queries are scoped to the calling uid, taken
  from peer credentials rather than from anything the caller declares. Widening
  to the whole host is explicit and available. The **estimate path is
  deliberately not uid-scoped**: the cost of a piece of work is a property of
  the work and the hardware, not of who ran it.
- **Client estimates are not second-guessed.** An estimate supplied with a lease
  request is used unmodified — never clamped against the daemon's learned table.
  The learned estimate is the fallback when none is supplied.
- **As of its own read.** A stats or sizing answer reads the store as of its
  own read, not as of the moment the question was asked. The daemon drains
  the observation writer when the question arrives and then reads outside
  its lock, so a row recorded between the question and the read may be in
  the answer, and a row recorded after the read is not.

The reader boundary is enforced by inspection rather than by review:
`tests/unit/t_observation_store_reader_boundary.nim` walks `libs/` and `apps/` —
a discovered set, not a list that can drift — and fails on any unsanctioned
module that opens the store or reaches SQLite, with positive controls in both
directions so that neither a scanner matching nothing nor one matching
everything can pass.

### Asking from the command line

`runquota stats` is the client surface over that interface. It is
`queryStats` calls and nothing else — no verb opens the database file,
which is why the inspection gate above covers `libs/runquota_cli_support`
like every other client-facing module.

| Verb | Answers |
|---|---|
| `stats capture [--json]` | is capture on, which store, what the daemon's counters say |
| `stats top [KEY]` | the costliest stats keys: total, count, max — ranked *within* a profile |
| `stats export [KEY]` | one JSON object per execution, with every recorded column |

Flags: `--limit N`, `--all-users` (widen to host scope), `--all-profiles`,
`--json`.

**`export` is the general answer and `top` is a shortcut.** An exported
row carries every column of `executions` plus the `runs` and
`hardware_identities` context that makes it readable on its own, so percentiles,
before-and-after comparisons, grade filtering and every question nobody
has anticipated are `jq` expressions over it. RunQuota deliberately ships
no query language, no filter grammar and no verb per question: those are
vocabularies a caller has to be taught, and `jq` is one they already know.

`export` writes **NDJSON to stdout and its status to stderr**, so
`runquota stats export | jq ...` is safe to write — *nothing* but JSON
objects ever reaches stdout, including on the refusal and error paths.
`--json` instead emits one document carrying the same rows plus the
metadata.

**An empty answer is never printed as an empty answer.** Every verb
reports a `status` — `ok`, `no-data`, `unknown-key`, `no-rows-in-scope`,
`capture-off`, `daemon-unreachable`, `denied` — and the exit code
separates the kinds: **0** rows returned, **3** the question has no
answer, **4** there is no working instrument. Scripting on the exit status
alone is therefore safe; treating 3 and 4 alike is how a broken store gets
read as a fast build. `no-rows-in-scope` costs one extra bounded round
trip, taken only when the first answer was empty.

Two limits worth knowing:

- **A full export row is ~1.6 KB**, and a response must fit the 1 MiB
  RQSP frame. `--limit` defaults to 250 (~390 KB) and is refused above
  600 (about the most that fits; with a commit, a branch, a workspace id and the
  memory figures in each row about 570 fit, by calculation, and an answer that
  is too large is refused) rather than clamped — a caller who
  asked for more and silently got less would draw conclusions from a
  window they did not choose. There is no time cursor on the wire, so
  `export` reaches the newest N rows; a deeper history needs a larger
  `--limit`, not a second call.
- **`cpu_user_millis`, `cpu_sys_millis`, `io_read_bytes` and
  `io_write_bytes` are never populated.** Both of the daemon's insert
  paths write NULL, because nothing in the lease-finish path measures
  them. They are exported as `null` rather than omitted, so their absence
  is a visible fact rather than a mystery.

### The memory figures

Schema version 19 adds six nullable columns to `executions`: `need_bytes`,
`need_covers_run`, `leaf_peak_bytes`, `leaf_swap_peak_bytes`,
`stated_memory_bytes` and `capture_reason`. Rows from before hold NULL in
all of them, which means "not recorded"; `need_covers_run` is there
exactly when `need_bytes` is. They are recorded and shown, and nothing is
sized, capped or admitted by them. RunQuota's launchers
send the need and the two peaks only with the `memory-need` measurement on,
which is off by default, and only for a tree in a cgroup of its own (Linux);
otherwise these stay NULL unless another client reports them. `leaf_swap_peak_bytes` is the swap the run's cgroup used at its
peak, which `leaf_peak_bytes` does not count; 0 is a measured zero. `need_bytes` is
the largest of several readings; with `need_covers_run` 0 the readings stopped
before the run ended. The largest need of a key is computed from
its rows, so it falls when retention removes the row that held it.

`stated_memory_bytes` is the size the caller stated for this one run: the
larger of the lease's memory (`--mem`) and its expected peak
(`--expect-mem`). For memory stated per slot it is that of the smallest width
asked for. It is NULL when nothing was stated: a launcher's marked default, a
client's own estimate (`runquota acquire` sends one for a key with a history,
even beside `--mem`), a sub-lease, and the memory of a client below protocol
minor 38, which cannot mark its default. It is not the size granted. It is
also not `declared_cap_bytes`, which `runquota expect-growth` sets for a
command's next runs and which raises their memory cap;
`stated_memory_bytes` is a record of one run and changes nothing.

**Before upgrading to version 19**, upgrade the fleet hub if there is one: it
refuses a store newer than itself. Then stop the daemon and copy the store. A
daemon of an older release refuses the migrated store, leaves it as it is and
records nothing, so that copy is the way back. The oldest release to go back
to is the one that wrote the copy: an even older one refuses it too.

## Retention, backup and merge

### Retention

Two bounds, both configurable and both optional, applied per host by
`applyRetention` in `libs/runquota_observation_store`:

| Bound | Meaning |
|---|---|
| `maxExecutionAgeMillis` | remove executions that started before `now − limit` |
| `maxExecutions` | keep only the newest N executions |
| `maxAmbientSampleAgeMillis`, `maxAmbientSamples` | the same two bounds for `ambient_samples` |

`none` means the bound does not apply, which is a different value from a
bound of zero — a limit of zero executions is a legitimate instruction to
keep none. The age bound runs first and the count bound second, so "the
newest N" is a statement about what is kept rather than about what happened
to be in the table when the pass started.

Every pass cascades from the spine into every registered extension table and
into `carried_extension_rows`, driven by `extension_registry` rather than by
any list in RunQuota. The doomed set is a value (`DoomedExecutions`) rather
than a timestamp, because a row-count bound cannot be expressed as one: which
rows are outside the newest N depends on how many others there are.

**Retention never deletes `hosts`, `users`, `hardware_identities`,
`host_hardware` or `projects`, and that is the requirement rather than an
omission.** A machine whose hardware last changed two years ago has a hardware
row first seen two years ago that every surviving execution points at, so an
age bound applied to hardware deletes exactly the row every survivor needs —
and hardware-qualified statistics go with it, because an execution whose
hardware cannot be resolved is a duration pooled across unknown hardware.
Runs are kept, so a project always stays referenced. **Tasks and
repositories grow with work** and are pruned once nothing references them:
after the executions, every task no execution names and then every
repository no task names, store-wide, in chunks of 512, each chunk one short
transaction that decides and deletes together, so a writer batch naming one
of them either commits first and is seen, or commits after and writes the
identity again. Only spine columns count as references; an identity named
only by an extension row is pruned. `orphanReport` checks the whole store by
outer join rather than by trusting foreign keys, so it can see a state the
library itself cannot create.

**Crash safety, precisely.** Each pass is one SQLite transaction, so a
process killed while one is open leaves the store as it was before that pass;
a run applying both bounds is two transactions, and a kill between them
leaves the store consistent and partially pruned. That is what
`tests/integration/t_observation_store_retention_crash.nim` asserts, with a
real `SIGKILL` to a real process group — the prune runs in a child that makes
itself a group leader so its `sqlite3` is killed with it — and the signal is
sent only once a second connection has been refused `begin immediate` *and*
the write-ahead log (truncated to zero beforehand) holds uncommitted pages.
Both conditions are printed, so where the signal landed is on the record.

### Scheduling

**`runquotad` runs the pass itself, on a cadence, without being asked.** A
sweeper thread in `retention.nim` applies the bounds above against its *own*
`ObservationStore` handle, opened from the path. That is not tidiness: every
request the daemon serves is handled under one daemon-wide lock, so a prune
reached from a request handler — or from anything else holding that lock —
stops the lease authority for as long as the delete runs. The sweeper takes
its own lock only to read its configuration and to publish its counters,
never across the pass, because a counter read that blocked would hold the
daemon lock just as surely as the pass would.

| Flag | Default | Meaning |
|---|---|---|
| `--retention-sweep-interval-millis` | `3600000` (one hour) | cadence; zero or negative turns retention off and leaves capture on |
| `--retention-max-deferred-sweeps` | `24` | how many consecutive ticks a live lease may defer a sweep |
| `--retention-max-execution-age-millis` | `7776000000` (90 days) | negative turns the bound off; zero keeps nothing |
| `--retention-max-executions` | `2000000` | |
| `--retention-max-ambient-sample-age-millis` | `1209600000` (14 days) | |
| `--retention-max-ambient-samples` | `2000000` | |

A cadence rather than an event, because the bounds are configured in days: a
pass an hour is two orders of magnitude finer than the thing it enforces, so
the exact moment never matters and a tick is far cheaper than a growth
estimate maintained on the write path.

**A sweep prefers an idle machine and will not wait forever for one.** A bulk
delete competes for the same disk as the work being observed, and the lease
authority already publishes its live-lease count for the ambient sampler, so
a tick over any interval in which a lease was live is deferred. Deferring
without limit is not a bound, though — and a machine that is never idle is
exactly the one whose store grows fastest — so after
`--retention-max-deferred-sweeps` consecutive deferrals a sweep runs anyway
and is counted separately as `forced`.

The pass is reported on the daemon's third startup line (appended to the
identity report, because the startup output is a fixed three lines consumed
by count) and under `observations.retention` in
`runquota inspect observations`: whether the sweeper is active, the interval,
sweeps started / finished / deferred / forced, failures, the rows each
category removed, the wall-clock instants the last pass started and finished,
and the reason the last failure gave. Retention is work nobody asks for, so
when it stops there is no request to fail and no client to tell; those
counters are the only thing that separates "the store is being bounded" from
"the store quietly stopped being bounded".

**What a pass still costs the write path, stated plainly.** *Recording* an
observation is an in-memory append and is never blocked by a prune — the
integration test takes a lease and records an in-flight report inside a real
pass and pins both against the instants the daemon stamped the pass with.
The *drain* is a different matter: the writer's batch waits on SQLite's
five-second busy timeout while a pass holds the write lock. **`LeaseFinished`
no longer waits for that**, and until recently it did: the published aggregate
table was refreshed on the completion path, which flushed the writer synchronously, so
a lease that finished mid-prune waited for the prune. Publication is now
deferred to a background thread, and the only threads that can wait on a
pass are that one, the writer's own drain thread, and a client that has asked
a `stats` or sizing question and is waiting for the answer anyway. **That
client waits alone**: its drain runs on its connection worker *before* the
request takes the daemon-wide lock, so other clients' leases are granted,
released and recorded while it waits. Until 2026-11-18 the drain ran inside
the locked request handler, which turned one reader's wait on a prune into a
stall of the whole lease authority; `t_observation_retention_scheduled` now pins that a
second client's lease is answered while a `stats` drain is still waiting on a
real pass's delete. A client declaring
an extension that needs its table created or migrated also waits on a pass,
and **no lease waits with it**: the declaration's `begin immediate` script runs
on its connection worker *before* the request takes the daemon-wide lock. The
declarations themselves are serialized by a lock of their own, so other
clients' declarations (even read-only ones) can queue behind it; under the
daemon-wide lock the handler only publishes the outcome and what the
declaration learned about the registry. Until 2026-11-19 it ran inside the locked handler, so one first
declaration during a pass stalled every lease grant, release and record on the
host; `tests/integration/t_extension_declaration_beside_a_prune.nim` pins that a
second client's lease is answered while such a declaration is still waiting on
a real pass's delete. The idle preference
is what keeps the overlap rare, and the busy timeout is what keeps it from
becoming a dropped observation.

Only the first half is pinned by a test.
`tests/integration/t_observation_retention_scheduled.nim` asserts that an
observation recorded inside a real pass survives and that nothing was
dropped — but that holds because the writer's 25 ms background drain wins the
race, not because of the timeout: rebuilding with `.timeout 0` leaves the arm
green. The timeout only does work for a pass longer than five seconds, which
is above the fixture's ceiling. When it *is* exhausted the writer drops the
whole batch and counts it, which is honest about completeness (every drop
counted) and is the trade the never-perturb rule asks for — losing an observation over perturbing the work — and nothing bounds how
long a `LeaseFinished` waits below that. The realistic way to reach it is the
first sweep over a store that accumulated before retention was scheduled.

**Failures degrade and are counted: observation never perturbs the work,
and the store degrades rather than fails.** A pass that cannot run —
a full disk, a store made read-only underneath the daemon, a file somebody
removed — increments `failures`, keeps its reason in `last_detail`, and
changes nothing else: the sweeper keeps its cadence, and the daemon keeps
granting leases. The handle is reopened on the next tick when it is no longer
usable, so a transient failure does not silence retention for the daemon's
whole life.

### Merge

`mergeObservationStore` / `mergeObservationStores` union a source database
into a destination. Every row is an immutable fact about a completed event,
so the merge is an append-only union with no conflict resolution: executions
dedup on (`host_id`, `execution_id`), runs on (`host_id`, `run_id`), and the
identity tables on their ids. Neither side needs a daemon —
the two-path entry point takes only file names.

- **A merge writes nothing that depends on when it ran.** There is no clock
  in the merge path, and `carried_extension_rows` has no `carried_at` column
  for that reason: whichever source arrived first would be stamped earlier,
  and "two sources in either order" would produce two different databases.
- **Extension rows the receiver does not know are carried, never dropped.**
  Two cases, both handled: an `extension_id` with no registry row, and a
  registered one whose version in the source is *newer* than the receiver
  carries. The second is the dangerous one — the columns line up well enough
  that a merge could insert the subset it recognises and lose the rest
  silently. Carried rows land in `carried_extension_rows` with the source's
  own column names and values as an opaque payload, and `queryable` is pinned
  to `0` by a check constraint rather than by a default, so no row can claim
  otherwise even if written past this library.
- **`extension_registry` is not merged.** Copying a source's registry row for
  an extension the receiver does not know would make the receiver claim to
  know it, which is the claim the quarantine exists to avoid.
- **A source without the host and hardware dimension is refused**, before
  anything is written: a missing spine table, a row naming a host that is not
  there, an execution with a NULL `hardware_id`, or one whose host and
  hardware are not a `host_hardware` pair.
- **Every identity row's id is recomputed from its content**, and a row whose
  id does not match refuses the merge (`refused-identities`) before anything
  is written, as does one id holding different content in each store. A row
  holding a redaction token anywhere in its content is weaker than one holding
  none: it is never checked against or compared with its content (though its
  id must still be `sha256:` and 64 lowercase hex digits), and a token-free row
  arriving for its id replaces it — the only change an identity row ever
  undergoes. A `strict` export, or any source holding an `hmac:` id in any
  letter case, is refused outright, since its ids join nowhere outside it.
  `host_hardware.first_seen_at` and `hosts.created_at` take the earlier of the
  two; `hosts.last_boot_id` is never taken from a source, and a host new to the
  receiver gets `''`. A source at a schema newer than this build
  understands is refused too, exactly as `openObservationStore` refuses one.
- **Owners merge as a lattice, and a collision is refused.** `users` rows are
  keyed by an id derived from the principal, so one account seen on two hosts
  arrives under one key with one principal and collapses to one row:
  `first_seen` takes the minimum, and the name is the greatest under one total
  order — a name over none, a readable name over a redaction token, a later
  `name_updated_at` over an earlier one, then the text. A key that arrives with
  a *different* principal is refused before anything is written, naming both
  principals (`refused-owners`), as is a source execution naming an owner with
  no `users` row on either side.
- **Two stores that recorded different ladders for one extension are
  refused** before anything is written (`refused-ladder-conflict`), naming
  each such extension with both stores' versions and digests. The ladders
  themselves are compared, never the digests a source stores, and they are
  compared on the versions both cover, so a store at version 2 of a ladder
  and one at version 1 of the same ladder merge.
- **A source older than this build is migrated on a private copy**, taken with
  `vacuum into` beside the destination and deleted afterwards. The source file
  is only read.

**The gate for this milestone asks for byte-identical databases and that is
not achievable for this schema.** Every spine table is an ordinary rowid
table, so SQLite assigns each inserted row an implicit rowid in *insertion*
order and two merges that insert the same facts in different orders place
them under different rowids on different pages; `VACUUM` repacks a database
but preserves rowids, so it does not launder the difference either. The
identity is therefore asserted over a **canonical form**
(`canonical.nim`): every table discovered from `sqlite_master`, every column
of every row rendered as its storage class plus the hex of its bytes, rows
and schema objects sorted, `user_version` included, digested with SHA-256.
`tests/unit/t_observation_store_merge.nim` measures the substitution rather
than asserting around it — it requires two logically identical databases to
differ in their *bytes*, before and after `VACUUM INTO`, while their digests
match — and puts the canonicalisation itself under positive controls: an
extra row, a changed cell, `NULL` against the empty string, an integer
against its own text, a moved `user_version`, a new index, and a table
nothing in RunQuota has heard of all change the digest. Only physical layout
does not.

Two destinations being compared are always **copies of one starting point**,
because `extension_registry` records when a registration was made and two
receivers built a millisecond apart differ before a merge has happened at
all.

### Backup

`backupTo` uses `VACUUM INTO`, which takes a read transaction: the store is
copyable while the daemon runs and the copy is a single file that opens
standalone.
`tests/integration/t_observation_store_backup_standalone.nim` takes the copy
with a real `runquotad` up and still writing, then stops it and deletes its
entire state directory — store, log, shared-memory index, identity file,
socket — before opening the copy, and asserts the copy holds the rows the
store held at the moment of the copy and *not* the ones written afterwards.

Its second test is the control that decides the first: on a store nobody else
has open, SQLite checkpoints the log when the last connection closes, so
`cp` produces a perfect copy and a backup implemented as `copyFile` would
pass every assertion. With a reader holding a snapshot — which is what a live
store has — the plain copy silently comes back with 5 of 25 executions and
the backup with 25.

### Export and redaction

`exportObservationStore(source, destination, policy)` writes a redacted copy for
handing across a trust boundary. It is the operation whose receiving end is
`merge`, so an artifact is a real observation store: openable, still immutable,
still mergeable.

**Redaction is applied at export and never at capture.** A local store is as
trusted as the machine it sits on, and redacting on the way in would destroy
detail its owner is entitled to and that no later query could recover. Nothing
in `redaction.nim` names the source as the target of a write; exporting a store
onto itself is refused rather than allowed to become the one in-place path.

The policies are `CLI/stats.md`'s `--redact=none|default|strict`:

| | `none` | `default` | `strict` |
|---|---|---|---|
| absolute paths, anywhere in any text cell | | ✓ | ✓ |
| relative, slash-bearing tokens | | | ✓ |
| `runs.git_branch`, `runs.workspace_id` | | ✓ | ✓ |
| `executions.command_stats_id` | | ✓ | ✓ |
| `users.name` | | ✓ | ✓ |
| `users.principal` when it is a SID (`principal_kind` is `sid`) | | ✓ | ✓ |
| `projects.name`, `runs.entry_point` | | ✓ | ✓ |
| `repositories.canonical_remote`, `tasks.name` | | ✓ | ✓ |
| repository, task and project ids, rekeyed as `hmac:` | | | ✓ |
| `carried_extension_rows.payload` | | ✓ | ✓ |
| `runs.git_commit`, `runs.profile` | | | ✓ |
| non-key text in `ext_*` tables | | ✓ | ✓ |

A repository, task or project id is the content address of a guessable
value, so it is not anonymous: anyone can hash candidate remotes and names and
compare. `default` keeps the ids, so a later merge can join a redacted export to
the rows it describes, and a `default` export must not be described as hiding
which repositories it covers. `strict` replaces every one of them, in its table
and in every column that references it, by `hmac:` and an HMAC-SHA-256 under a
key drawn for that export and then discarded, so they join within the export
and nowhere else; merge refuses such an export. The redaction tokens of the
remotes, task names, project names and entry points are keyed with the same
key, because an unkeyed token is itself a hash of a guessable value: it would
undo the keyed ids, and two `strict` exports would share it.

Two rules explain the shape of that table. Path redaction is **value-shaped**:
a path can appear in any text cell, including columns the specification says
are not paths, so it is applied to every table discovered from `sqlite_master`
rather than to a list of columns somebody expected paths in. Everything else is
**column-shaped**, and only for spine columns RunQuota owns and can classify.

Extensions are opaque to RunQuota, which forbids it from deciding that a
product's own column holds a branch name or a command line. That blindness
resolves to redaction: replacing a value wholesale without reading it is not
interpreting it, so both `default` and `strict` replace every non-key text
value of an `ext_*` table with an `extension` token. A path scan alone would
not do, because a branch name or a command line need not contain a separator.
The join keys (`host_id`, `execution_id`) are kept, and integers and reals are
untouched, as everywhere else.

`carried_extension_rows.payload` is redacted from `default` upward by the same
rule: it is a hex rendering of another machine's row, so even the path scanner
is structurally blind inside it, and blindness at a trust boundary resolves to
redaction rather than to "no paths were found".

Values become `[redacted:<category>:<16 hex of sha256>]`, which is stable, so a
receiver can still group by a path it cannot read and two exports of one store
are identical. It is therefore **not** a defence against an attacker who
guesses candidate paths and hashes them; that needs a keyed digest and the key
is the exporting organisation's business.

Never redacted: primary keys and both ends of every foreign key (a rewritten
key is a broken join, and the spine's ids are specified as opaque anyway), and
every integer and real — the durations and byte counts the artifact exists to
carry.

`users.principal` is redacted when it is a SID: a SID names a Windows account
and its domain, as a name does. A POSIX principal is the decimal uid, which
`owner_uid` already equals, so it is kept; redacting it would hide nothing.
Merge compares principals to refuse an owner-id collision (two accounts whose
ids collided), and a token carries no principal to compare, so merge treats a
redacted principal as the weaker side, in either order: it matches any
principal of the same owner id, and the real principal replaces it (schema
version 15 lets exactly that change through the store's immutability
trigger). Two real, different principals are still refused. One limit
remains: a Windows owner id is derived from the SID, and SIDs are
enumerable (a domain's SID and small relative ids), so someone who hashes
candidate SIDs can still find the account behind an owner id. The token
stops casual disclosure, not that.

The applied policy is recorded in an `export_manifest` table written into the
destination only. It records the format, the policy, the **set of categories
the policy activated** and a per-category count, so a reader can tell "this
policy does not redact branches" from "it does, and there were none". A store
with no manifest has never been exported, which is a third state and must not
read as either of the others.

**The tests hold on any `sqlite3` build, Apple's included.** Whether closing
the last connection checks the write-ahead log in and deletes it is the
build's choice and not SQLite's contract: Apple's `/usr/bin/sqlite3` keeps the
`-wal` file, and a build can skip the closing checkpoint altogether
([`SQLITE_FCNTL_PERSIST_WAL`](https://sqlite.org/c3ref/c_fcntl_begin_atomic_write.html#sqlitefcntlpersistwal),
[`SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE`](https://sqlite.org/c3ref/c_dbconfig_defensive.html#sqlitedbconfignockptonclose)).
A test that reuses a built store therefore copies a `backupTo` snapshot of it,
never the store's main file, and does not assert that a log is gone.
`tests/unit/t_observation_store_export.nim` builds its local store once per
run this way, and its last case rebuilds that template under a `sqlite3` that
keeps the log and leaves every row in it — the condition in which a copy of
the main file alone holds an empty store — and requires the template to equal
the built store row for row.

### Shipping to the fleet store

A host can ship its observations to an organisation's fleet store, so
questions that span machines ("which hosts run this test slowest") have one
place to be answered. The host half is in the observation store and the
daemon; the shipper that sends artifacts to the hub, and the hub, are
separate programs. Nothing ships unless the host file has a `[fleet]` table
(see the daemon chapter, *The host file*).

**The ship journal (schema version 14).** An insert trigger on `runs`,
`run_ends`, `executions`, `execution_cpu_profiles`,
`execution_memory_profiles` and every `ext_*` table writes one
`ship_journal` entry per inserted row, in the transaction that inserts it.
A trigger, rather than the writer, so that no insert path can miss an entry
and a batch that rolls back leaves neither rows nor entries. An entry names
the row by its merge key (`host_id` and `run_id` or `execution_id`), and
carries the owner and start time of the execution or run it belongs to,
which is what consent is decided by. Entries carry a `seq` that is never
reused (`autoincrement`), so a cursor over them cannot skip a row the way a
cursor over rowids could after a delete.

The triggers journal only rows whose `host_id` is the one in
`fleet_shipping.journal_host_id`. The daemon sets it to its own host id when
`[fleet]` is present and the `fleet-ship` measurement is on, and clears it
otherwise, so turning shipping on starts the journal from that moment and
rows merged in from another host's store are never shipped from this one:
that host ships its own. Identity rows (`hosts`, `users`, the identity
chain) are not journaled; they travel as the closure of the rows that
reference them. `ambient_samples` are not shipped yet: they are host-wide and
have no owner for the consent rule to place.

The five fleet tables (`ship_journal`, `fleet_shipping`, `fleet_consent`,
`fleet_erasure` (schema 17), `fleet_unshipped_pruned`) and the journal
triggers are the daemon's own. An
export, a merge and a fleet artifact never carry them.

**Export and acknowledgement.** The shipper asks the daemon, never the file:
`ExportSince` reads the entries after the acknowledged cursor (at most
50,000 per call by default), and keeps an entry when its owner is eligible:

- named by `[fleet] share-owners` or `agent-owners` (an account name, a
  decimal uid, or a glob over names with `*` and `?`): the **service**
  class;
- holding a `fleet_consent` interval that contains the row's start time:
  the **person** class. Consent is never retroactive; a row that started
  before the owner opted in, or after they opted out, stays on the host.

Everyone else's rows never leave the host, and the cursor passes them. And
in either class, a row that started before its owner's latest erasure
(`fleet_erasure`, below) is never exported again, whatever the listing, the
interval, the cursor or a backfill says. An export rests on complete reads
or does not happen: one that cannot read the erasures, the executions under
an erased run, the consent intervals, the owner names, the extension tables'
shape or the pruned-before-export counters is refused. It writes nothing,
the cursor stays, and the shipper tries again.

**Consent: `runquota fleet share on|off`.** Any owner may open or close
their own consent (`ShareConsent`, protocol minor 31). The daemon takes the
owner from the connection's peer credentials, never from the request.
`on` opens an interval from now. `off` closes it and records an erasure of
every row of that owner that started before now, shipped or not, in
`fleet_erasure`. An owner the host's `[fleet]` lists is refused, because
that owner ships by configuration and an interval would change nothing. To
stop such an owner shipping, remove them from the host's list; to erase
what was shipped, the fleet hub's operator erases it there. The answer
says whether the owner is sharing, since when, and whether an erasure is
pending.

**Consent and erasure at the hub.** From store schema 17, consent
intervals and erasures are journaled like rows. They travel in the next
artifact of their owner's class: a listed owner's in the service artifact,
anyone else's in the person artifact. A backfill sends them all again, and
an erasure is pending until the hub acknowledges its batch. The hub keeps
each interval's latest state. For each erasure it records a tombstone,
then deletes that owner's rows of that host that started before it. The
rows go from every table that holds them, children before parents, and a
run is kept while another owner's execution names it. The deletes reach
the daily rollup too. Every touched table is then compacted, so the rows
are gone from disk. Every later ingest drops a row a tombstone covers,
whichever host or backfill sends it, and `ingest_batches` counts both the
rows erased and the rows erased on arrival. The operator erases an owner
the host still lists, or one whose host is gone, with `runquota-hubd
owners forget <fleet-name> <owner-uid> --scratch DIR`. It runs under the
hub's writer lock and covers the name's former host ids too. The hub also
holds each artifact to its class's policy: from schema 17 a service
artifact must be under `ci` and a person's under `default`, and before 17
both are under `default`. Any other policy, `strict` and `none` included,
is refused as `refused-policy` (HTTP 422) and nothing of it is inserted.

Each class present becomes one artifact, `runquota.fleet-artifact.v1`: an
SQLite file built fresh from the migration ladder, holding the selected rows,
their runs, the identity rows they reference, the extension registry rows of
the extension tables they come from, and an `export_manifest` naming the
format, the class, the host and the range. It is copied from one read
transaction, so it holds committed rows only. Then it is redacted and
vacuumed, so no redacted value survives in a free page. A person's artifact
is redacted under `default` (the table in *Export and redaction*). The
service class's is redacted under `ci`, the fleet's policy: `default` less
what the fleet's dashboards group by. It keeps the command id, branch,
workspace, project name and entry point, repository remote and task name,
the extension columns their declaration marks `releasable` (where declared,
or by a later release in the ladder up to the registered version), and the names
of the owners `share-owners` lists (service accounts, whose login names no
person). An owner `agent-owners` lists keeps a redacted name, even when
`share-owners` lists them too, because an agent often runs under a
person's own login. The path scan still runs on every kept text, so a home
path inside a kept column is redacted where it stands. The manifest
records the policy and the class, which the hub holds each other to. The artifact is written
into `fleet-spool` beside the store, readable by the daemon's account only;
the answer gives each artifact's path, size and `sha256:` digest. An export
with no eligible entry writes no artifact and still answers the range it
passed.

`AckExport` moves the acknowledged cursor to a `seq` the shipper has
delivered. It is refused past the last range an export answered. A failed
send is acknowledged as a failure instead: the cursor stays, the failure is
counted, and the error (cut at 1 KiB) and the next attempt time are kept.
Until the ack, the next export answers the same range again, so a shipper
that dies mid-send re-sends rather than loses.

**Backfill.** The journal starts when shipping is turned on, so history from
before then, or a fleet store that lost what it held, is recovered with
`BackfillJournal`, the request behind the shipper's `--backfill-since`. The
daemon appends an entry for every row of its own host in the journaled
tables that started at or after the given instant and is still in the
store: runs first, then their end records and the executions, then the
profiles and extension rows, the same entries the triggers would have
written. It first reads which runs have the run itself or an execution
started since the instant, then journals them a batch of whole runs at a
time (at most about 20,000 such executions), each batch its own short
transaction that reaches its rows through the tables' indexes by run, so
the store's write lock is never held long enough for the daemon's writer
to give up on its own batches. A run and its executions share a batch,
so every parent is journaled before its children. An execution started
since the instant whose run started before it is journaled without the
run, which the export copies as its parent. A backfill that stops part
way has journaled whole batches, and running it again is harmless. It answers how many it appended and the earliest start the store
still holds, which is as far back as any backfill can reach once retention
has pruned. The entries take new `seq` values and ship through the ordinary
export, under the ordinary consent rule, so an owner named by `share-owners`
or `agent-owners` ships whatever its rows' start and anyone else only inside
a consent interval. Rows the hub already holds are sent again; its inserts
ignore a row it has, so a repeat costs transfer, not duplicates.

All three requests are refused (`permission denied`) from anyone but the
daemon's own account or a host administrator, because an artifact holds
every consenting owner's rows. A daemon without `[fleet]` answers
`unavailable`: "this host does not ship to the fleet store". They run
outside the daemon's request lock, because an export can take seconds and
may wait out a retention pass; nothing else on the host waits behind them.

**Retention and the journal.** A retention pass deletes the journal entries
at or below the acknowledged cursor, and never one above it. When a pass
deletes a row before it was exported, the export skips its entry and, if the
owner was eligible, counts it per table in `fleet_unshipped_pruned`, so a
hole in the fleet's history is visible rather than silent.

**Deferring while leased (schema version 16).** On a host whose `[fleet]
defer-while-leased` is `true` (a benchmark host), `ExportSince` exports
nothing while any lease is held, so shipping never competes with a
measurement. It refuses with `unavailable` and a message beginning
`fleet export deferred`, which a shipper treats as "not now", and records
in `fleet_shipping.deferring_since_unix_millis` when deferring began. Once
that is a day old it exports anyway, so an always-busy host still ships
daily, and counts each such export in `forced_after_deferral`. With
nothing pending there is nothing to defer: such an export is an ordinary
one, uncounted, and it ends the deferral, so rows written during the next
measurement start a deferral of their own. A successful `AckExport` that
leaves nothing pending clears the start too. The daemon decides this because
it holds the leases and the store, and the shipper keeps no state.

**Just after the daemon starts.** The daemon answers requests before its
store's open-time integrity check has finished (`store_status` is
`verifying`). In that window `ExportSince`, `AckExport` and
`BackfillJournal` refuse with `unavailable` and a message beginning
`fleet export not ready`. The shipper treats that as "not now" as well: it
exits 0 without recording a failure, and its next run asks again. "Capture
is off" is reserved for a daemon that has no store to export from.

**Reading it.** `runquota fleet status` prints whether `[fleet]` is
configured, whether the journal is on, the acknowledged and last exported
`seq`, the backlog, the shipper's failure count, next attempt and last
error, and the pruned counts; `--json` prints the `fleet` object of
`runquota observations --json`, with the shipper's configuration (paths,
never the token):

```json
{"configured": true, "fleet_ship": true,
 "hub": "https://runquota-hub.example.com",
 "token_file": "/run/secrets/runquota-fleet/token",
 "hub_ca_file": "/etc/runquota/fleet-hub-ca.pem",
 "defer_while_leased": false, "journal_on": true,
 "store": {"acked_seq": 120, "last_exported_seq": 140, "backlog": 31,
           "last_success_at_unix_millis": 1765180800000,
           "consecutive_failures": 0, "next_attempt_at_unix_millis": null,
           "last_error": null, "deferring_since_unix_millis": null,
           "forced_after_deferral": 0, "unshipped_pruned": {"executions": 2}}}
```

`store` is `null` while capture is off. When the pruned-before-export
counters cannot be read, `unshipped_pruned` is `null` and
`unshipped_pruned_error` says why: the counts are unknown, not zero, and no
export runs until they can be read. A counter row whose table name or count
cannot be parsed is left out of `unshipped_pruned` and counted in
`unshipped_pruned_unparsed`, so the counts shown are then a lower bound. The `fleet-ship` measurement (on by
default, `runquotad --measurement fleet-ship=off`) is the daemon-side switch
for the journal; it does nothing on a host without `[fleet]`.

### Benchmark records

A continuous benchmark records its results through the daemon, which knows
the hardware they were measured on, and the fleet store keeps them as the
history a new run is compared with.

**Recording (schema version 18).** `runquota bench record --suite NAME
[--direction smaller|bigger] [--mode measure|correctness] FILE.json` reads
the benchmark interchange file, a JSON array with one object per metric:

```json
[{"name": "wall", "unit": "ms", "value": 12.5, "samples": 10,
  "shape": "unimodal", "direction": "smaller",
  "extra": "alert-threshold=110%"}]
```

`name`, `unit`, `value`, `samples` (1 or more) and `shape` are required;
`direction`, `verdict`, `condition_gap` and `extra` are optional. An entry
without `direction` takes `--direction`; when neither gives one, or a
metric is named twice, or a field is missing or past its bound, the whole
file is refused, naming each problem. The suite is a task of kind `bench`
in the repository GitHub Actions names (`GITHUB_SERVER_URL`,
`GITHUB_REPOSITORY`), else the checkout's `origin`; the commit and ref come
from `GITHUB_SHA` and `GITHUB_REF`, else from the checkout.

The CLI sends it to the daemon (`RecordBenchmark`, protocol minor 32). The
daemon stamps the record with its host, its current hardware identity, the
caller (from the connection's peer credentials) and the time, and writes
one `benchmark_records` row and one `benchmark_results` row per metric in
one transaction. A daemon with capture off, or without a known host or
hardware identity, refuses the record: a benchmark without its hardware is
not a benchmark. Bounds: at most 1,024 results; a metric, unit, shape,
verdict or condition gap at most 256 bytes; `extra` at most 4 KiB.

**The token.** In GitHub Actions with `id-token: write`, the CLI requests
the job's OIDC token with the audience `runquota-hub/attest/<host_id>`,
naming the host whose daemon records it
(https://docs.github.com/en/actions/security-for-github-actions/security-hardening-your-deployments/about-security-hardening-with-openid-connect).
The daemon reads the token's claims, without verifying the signature,
which is the fleet hub's work, and refuses the record when the token has
expired, names another host's audience, has no `jti` or one the store
already holds, or when the caller is not a service account (an owner
`[fleet] share-owners` names and `agent-owners` does not). A token taken
from a job's log later is expired; one taken while it is live is good on
its own host only, and once. Without a token, any caller records
unattested history.

**Shipping.** The record is journaled and ships with its results in the
artifact of its owner's class, by the same consent and erasure as a run:
whole under `ci` for a service account, apart from the path scan; under
`default` for a person who consents, with the token, its `jti` and the
results' `extra` removed and the ref a token. A full export and a merge
never carry the benchmark tables; a backfill journals the records since its
date; retention keeps the tasks a record names.

**At the hub.** The hub verifies each record's token against GitHub's
published keys, which it fetches with `curl` and keeps across rotations,
with the `openssl` binary: the signature (RS256), the issuer, the audience
naming the record's own host (which the hub has bound to the shipping
credential), the organisation (`--github-owner-id`), a repository the
operator registered (`runquota-hubd bench repos add <github-repository-id>
<remote> --mainline REF --workflow REF`) whose chain id is the record's, the commit, a
self-hosted runner, the times, and that neither its `jti` nor its (run,
attempt, suite) attested another record. A record that fails is kept
unattested, with the reason. A record that is not an attested push leaves
the hub after 90 days. An owner's erasure removes their records and results
like their runs.

**Comparing.** A baseline is the median of the newest attested mainline
pushes of the suite. An attested mainline push is a token whose event is
`push`, whose `ref` is one of the repository's `--mainline` refs, and whose
`job_workflow_ref` (the file that defines the job) and `workflow_ref` (the
workflow the run started from) are both among its `--workflow` refs. For a
job in a reusable workflow these are the called file and its caller, and
both are listed; otherwise they are the same file. A repository cannot be
registered without at least one. A pull
request can change the workflow it runs, but not these claims. The
baseline counts the first attempt of each commit, from hosts the operator
approved in the caller's hardware class: `runquota-hubd bench
approve <fleet-name> <hardware-id>` prints the class the hardware projects
to (its architecture, CPU model, cores, RAM rounded up to a whole GiB,
disk class, virtualization and CPU share group, never the kernel or
OS version), and records it when run again with `--class <id>`.

```text
runquota bench compare --suite NAME [--baseline-runs 10]
                       [--threshold 120% | --threshold-from-extra] FILE.json
runquota bench history --suite NAME [--metric M] [--repository R] [--limit 50] [--json]
```

`compare` reads `GET /v1/bench/baseline` with the job's OIDC token
(audience `runquota-hub/read`, its own repository only) or a reader token
naming the repository, and exits 0 for no regression, 1 for a regression
past the threshold in a metric's direction (with a `::warning::` line in
GitHub Actions), 3 when no metric has three baseline results in the class,
4 when the comparison is unavailable (no token, no hub, no daemon), and 2
on a usage or input error. It prints a markdown comment beginning
`<!-- runquota-bench:<suite>:<runner os> -->`, which the workflow finds
and updates. `history` prints each approved class's records, newest first.

A busy hub refuses a benchmark read at once rather than queueing it, as it
does a stats read: it answers a few reads at a time, at most two for one
token and at most two OIDC-token reads in all, and answers the rest `503
refused-busy` with a `Retry-After`. `compare` and `history` wait that long and
ask again, for up to 30 seconds, then report the comparison as unavailable
(exit 4). A busy hub still accepts what hosts ship: reads never hold up
ingest.

## State-boundary requirements

Any persistent RunQuota state must document schema ownership, migrations, backup,
restore, corruption handling, and benchmarks before it becomes a stable boundary.
For the observation store, as implemented:

- **Schema ownership.** RunQuota owns every spine table. Extension tables are
  owned by the declaring product, must be named `ext_<extension_id>` (the
  schema enforces it), and RunQuota never reads their columns. That last
  clause is enforced by inspection rather than by review:
  `tests/unit/t_observation_store_extension_boundary.nim` walks `libs/` and
  `apps/` — a discovered set, not a list that can drift — and fails on any
  concrete extension table name or extension-owned column name in RunQuota
  source, with positive controls so that a scanner matching nothing cannot
  pass.
- **Migrations.** Versioned through SQLite's `user_version` and forward-only.
  Each step is a text constant that is never edited once shipped; a database
  built from the frozen version-1 DDL must migrate to exactly the schema a
  fresh database gets, which is asserted rather than assumed.
- **Backup and restore.** `backupTo` uses `VACUUM INTO`, which takes a read
  transaction: the store is copyable while the daemon runs and the copy opens
  standalone. Combining a restored copy with a live one is merge. Both are
  built and gated; see "Retention, backup and merge" above for what each one
  does and what it refuses.
- **Corruption handling.** Corruption is detected at open with
  `pragma quick_check`, reported verbatim, and never repaired. The store
  degrades to no capture and the daemon keeps serving leases. The check does
  not delay the endpoint: it runs after the endpoint is bound, and capture
  starts only once it has passed (see "When the endpoint appears").
- **Benchmarks.** Recording on the lease-finish path is an in-memory append:
  157–381 ns per row across seven repetitions on an aarch64 macOS host whose
  load average was 66–90 at the time. Nothing on that path opens a file, and
  the database write happens on a drain thread in batches.

  **Every figure in the paragraph below described a lease with NO STATS
  KEY**, and that is not the lease any shipped client takes. The benchmark
  built its requests with `resourceRequest(label, …)` — whose first
  parameter is the label — and never assigned `commandStatsId`, so it took
  an early return through the daemon's aggregate publication for the whole
  life of its first version. With a stats key set, on the same host and the same
  release build, the added latency was **53.6 ms**: publication ran
  synchronously on the completion path and cost three `sqlite3` subprocess
  spawns per finished action. Publication is now deferred to a background
  thread and the figure is **0.0012 ms with a stats key and 0.0012 ms
  without** — the two arms agree, which is the property worth having. The
  benchmark carries both arms now, so the contrast cannot be lost again.

  **The socket write path's per-execution added latency is 1.2–1.9 µs with
  optimised daemons, and 0.7–1.9 µs with unoptimised ones** (median).
  Measured by `just bench-observation-write-path` against a
  `runquotad --no-write-stats` control: two daemons of the same binary run
  at once, each round times one complete execution against each in
  alternating order, and the headline is the paired median difference over
  400 rounds after 20 discarded warm-up rounds.

  Both figures are recorded because the build mode moves the denominator
  more than it moves the effect, and quoting the wider band alone would
  attribute an unoptimised measurement to shipped code. With unoptimised
  daemons: 1.0, 1.9 and 0.7 µs over three runs against a 58–62 µs control,
  **1.2–3.1 %** of an execution. With `RUNQUOTA_BUILD_MODE=release`
  daemons: 1.9 and 1.2 µs against a 47–48 µs control, **2.5–4.1 %** — a
  higher share of a cheaper execution. Paired p95 was 11–20 µs. Host:
  aarch64 macOS, Apple M3 Max, 16 logical cores.

  Two limits on these numbers, stated because a benchmark figure whose
  provenance is not recorded is no better than an unattributed test result.
  The **harness binary itself was unoptimised in every run above**:
  `scripts/run-observation-write-benchmark.sh` compiles it with no build-mode plumbing,
  so `RUNQUOTA_BUILD_MODE` reaches the daemons under test and not the
  measuring code. And that script rebuilds the daemons only when the binary
  is absent, so on a warm tree the variable silently does nothing — the
  emitted JSON records no build-mode field.

  Which means the labels above are **weaker than they read**. The second
  pair was taken with `RUNQUOTA_BUILD_MODE=release` set, but nothing in the
  recipe confirms the daemons timed in that run were the optimised ones
  rather than whatever `build/bin` already held. Read "optimised daemons"
  as *what was asked for*, not as *what was verified*. Making it verifiable
  means plumbing the build mode into the harness and stamping it into the
  JSON, which moves the figures and so belongs with its own re-derived
  thresholds rather than in a documentation correction.

  Pairing rather than a before/after pair is not fussiness: the ambient-load sampler measured
  this machine's host-wide busy figure wandering between 56 % and 88 % over
  twenty consecutive one-second readings, which is larger than the effect
  being measured. The harness also refuses to report at all unless the
  capture arm recorded one row per execution and the control arm wrote no
  store, so a silently degraded store cannot produce a flattering figure.

  **This number does not decide the default.** The socket write path is the
  fallback path; the ring's own measurement carries the default-on decision.

Two rules apply to every persistent store here:

- A corrupt or unavailable store degrades to no capture. It MUST NOT fail a build
  or a test run.
- The daemon MUST refuse to open a database newer than it understands rather than
  degrade silently.

## JSON

JSON may be emitted for inspection output, diagnostics, or benchmark reports. It
MUST NOT define persistent or wire state.
