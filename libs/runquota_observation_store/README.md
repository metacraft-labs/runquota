# runquota_observation_store

The durable record of program executions: the execution spine (`runs`,
`executions`), host identity and versioned hardware (`hosts`,
`host_profiles`), ambient host load (`ambient_samples`), and the registry
for product-owned extension tables (`extension_registry`).

Repository posture and state-boundary requirements: `../../docs/database.md`.

## Shape of the API

- `openObservationStore(path)` never raises. It returns a store whose
  `status` says whether capture is on, and whose `report` says why not.
  Callers check `captureEnabled` and carry on regardless — a build or a
  test run must never fail because observation is unavailable: observation degrades, it never
  fails.
- `openObservationStore` on an existing file runs `pragma quick_check` over
  all of it, which is seconds to minutes on a large store. A caller that
  must not wait for that holds `pendingObservationStore(path)` instead —
  status `verifying`, capture off, the file untouched — and replaces it
  with the real open's result when that returns (`runquotad` does this so
  its endpoint is not bound behind the check).
- Rows in `executions` are immutable. A `before update` trigger aborts any
  attempt, including one made with `sqlite3` directly, and there is no
  update entry point.
- A database whose `user_version` is newer than this build understands is
  REFUSED, not degraded. A daemon that writes into a schema it does not
  fully understand produces rows a newer reader cannot trust.
- `resolveHostIdentity(path)` returns this machine's `host_id`: 128 random
  bits minted once and kept in a per-user state file. Nothing about the
  machine is an input — not its name, not its address, not its hardware —
  because any *derivation* from the hostname merges the histories of two
  machines that share a name, and a hash of the hostname does so exactly
  as thoroughly as the name itself.
- `detectHardwareProfile(referencePath)` describes the machine in the
  descriptive columns of `host_profiles`; `ensureHostProfile` hashes them
  and reuses the current row when the hash is unchanged, or closes it and
  opens a successor at the same instant when it is not. Executions already
  written keep pointing at the profile that was current when they ran.
  Detection uses native macOS APIs, Linux `/proc` and `/sys`, and Windows
  system and storage APIs. Fields unavailable from the OS remain `unknown`;
  for example, a Windows virtual disk can report its NTFS filesystem without
  identifying its physical media as SSD or HDD. Unknown fields still take
  part in the profile hash and change the profile when detection changes.
- `declareExtension(store, declaration)` is how a product attaches its own
  facts. It creates the table from the declaration's forward-only ladder,
  migrates it when the client is newer, accepts an older client unchanged,
  and REFUSES a client declaring a version this database has no route to —
  the extension-level form of the refusal `openObservationStore` already
  makes for the spine. `insertExtensionRow` refuses that client's rows too,
  rather than writing them into a shape it was not built for.
  `pruneExecutions` cascades retention from the spine into every
  registered extension and into the merge quarantine, in one transaction,
  driven by `extension_registry` rather than by any list in RunQuota.
- `applyRetention(store, hostId, now, policy)` enforces the two bounds —
  age and row count, each optional and configurable — over executions and
  over `ambient_samples`. It never deletes `hosts` or `host_profiles`: a
  live machine's *current* hardware profile is as old as the last time its
  hardware changed, so an age bound applied to hardware would delete the
  row every surviving execution points at. `orphanReport` checks the whole
  store by outer join, so it can see an orphan the foreign keys could not
  have created. **Nothing calls `applyRetention` yet**: the daemon has no
  retention flag and no periodic pass.
- `mergeObservationStore` unions another store in: an append-only union
  with no conflict resolution, no clock anywhere on the path, extension
  rows whose schema this receiver does not know CARRIED into
  `carried_extension_rows` and marked unqueryable by a check constraint
  rather than dropped, and a source without the host and hardware
  dimension REFUSED before anything is written. `canonicalDump` renders a
  whole database so two of them can be compared for observable content
  rather than for bytes — which two logically identical SQLite files never
  share, because rowids are assigned in insertion order and `VACUUM`
  preserves them.
- **RunQuota never interprets an extension column**. Extension table
  names are composed from the `ext_` prefix and a registered
  `extension_id`, and the only column names RunQuota writes into a
  statement against one are the spine key it is joined by. Both are
  asserted by inspection over a discovered source set, with positive
  controls, in `tests/unit/t_observation_store_extension_boundary.nim`.
- `recordUser` / `userUpsertStatement` write a `users` row (schema
  version 6) and `readUsers` reads them. The daemon writes one per
  connecting principal, from peer credentials, queued on the writer ahead
  of every row that owner's leases produce (`enqueueUserRecord`); a rename
  refreshes the name and stamps `name_updated_at_unix_millis`, and a name
  that no longer resolves is kept. What `owner_uid` IS on each platform —
  the uid, or the SID's hash with bit 62 set — is defined in
  `runquota_core/owner_id`, and `docs/database.md` §"What the owner id is
  on each platform" explains it.
- `startObservationWriter` runs the drain thread. Recording is an
  in-memory append under an uncontended lock: no blocking, no fsync, no
  failure path into the caller: observation never perturbs the work it
  observes. A full queue drops and counts.

This library is deliberately **not** a static helper: it is absent from
`libs/static_helpers.txt` because it uses `ref` types (`ObservationStore`)
and the GC'd `seq`/`string`/`Option` types the row model needs. The
`--mm:arc --app:staticlib` no-`ref` constraint applies to the client-side
helpers that get linked into other programs, not to daemon-side state.

## Why the `sqlite3` command-line tool

`runquota_persistence` already reaches SQLite through the CLI for learned
estimates, so this adds no new link dependency to the daemon. It also
matches the degrade-never-fail rule: a missing command-line tool is an ordinary catchable
condition that degrades to no capture, whereas a missing shared library
would abort at load time.

## Schema versions

| Version | Change |
|---------|--------|
| 1 | The spine as specified: `hosts`, `host_profiles`, `runs`, `executions`, `ambient_samples`, `extension_registry`, plus the `executions` immutability trigger. |
| 2 | `dropped_observations` on `runs` and `executions`. Honest completeness requires every dropped observation to be counted, and the specification's table lists gave the count no home. |
| 3 | `host_profiles_current`, a unique index on `host_id` where `valid_to` is NULL. "Unchanged hardware must not accumulate profile rows" becomes a database constraint rather than a property of this library's code, and holds against a client reaching past it into `sqlite3`. Superseded rows stay unconstrained. |
| 4 | `owner_uid` on `executions`, nullable. One host-wide daemon means one store holding every user's executions, so a row has to say whose it is; the value comes from the connection's peer credentials and never from anything a client declares. |
| 5 | `carried_extension_rows`, the merge quarantine for extension rows the receiver does not know: an opaque payload, `queryable` pinned to 0 by a check constraint, and no timestamp, because a clock would make merge order-dependent. |
| 6 | `users`: each owner recorded once — the principal its id was derived from (the uid, or on Windows the SID whose hash the id is) and a display name the daemon refreshes on rename and never erases. Triggers refuse an execution naming an owner with no row, a second principal under an existing id (a hash collision), and deleting a referenced owner. The migration backfills a row for every existing owner and sets to NULL the `owner_uid = 0` every pre-fix Windows daemon recorded. |
| 7 | `execution_cpu_profiles`: one optional CPU profile per execution. |
| 8 | Sizing data: `runs.project` / `entry_point`, `executions.requested_at_unix_millis` / `cpu_granted_milli` / `after_execution_ids`, and `execution_memory_profiles`. |
| 9 | The `cap_exceeded` termination (`executions` rebuilt to widen its check). |
| 10 | `run_ends`: one immutable row per run whose end the daemon saw, carrying the losses of the run's observations it counted (queue refusals, rolled-back batches, refused frames, leases never finished). A `runs` row is written at registration and never changes, so this is where a later loss goes; a run's verdict is the two rows read together. |
| 11 | `runs.owner_uid`: the owner of the session that registered the run, from peer credentials, so a run with no executions has an owner too; triggers refuse an owner with no `users` row and a changed owner. The backfill sets it only where a run's executions agree on one owner. |
| 12 | The identity chain: `hardware_identities`, `host_hardware`, `repositories`, `tasks` and `projects`, each under a content-address id, referenced by id from `executions` (`hardware_id`, `task_id`), `runs` (`project_id`) and `ambient_samples` (`hardware_id`); `store_metadata` keeps what the migration could not resolve. `host_profiles` is dropped. See `docs/database.md`, "The identity chain". |
| 19 | The memory figures of a run on `executions`, all nullable: `need_bytes` (what its processes could not give back), `need_covers_run` (0: `need_bytes` is a lower bound; there exactly when it is), `leaf_peak_bytes` (the peak of its own cgroup, page cache included) and `leaf_swap_peak_bytes` (that cgroup's swap peak); `stated_memory_bytes`, the size its caller stated for this run; and `capture_reason`, why a row is not `complete`. NULL is "not recorded", on every older row too. |

Migrations are forward-only and a shipped step is never edited afterwards:
`tests/unit/t_observation_store_migration.nim` builds a version-1 database
from its own frozen copy of the version-1 DDL, so the ladder is exercised
against an artifact that does not move when this library changes.

**Each extension carries its own version, on its own ladder.** The table
above is the SPINE's, and the two never move together: an extension
migrates while the spine stands still, and the spine migrates while every
extension stands still. Both directions are asserted in
`tests/unit/t_observation_store_extensions.nim`, because a mechanism that
bumped the two together would pass either arm alone.
