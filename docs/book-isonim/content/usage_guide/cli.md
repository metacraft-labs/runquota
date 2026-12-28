---
title: The runquota CLI
order: 2
---
# The `runquota` CLI

```text
usage:
  runquota --version
  runquota --help
  runquota VERB [SUB-VERB] --help
  runquota status [--json]
  runquota sessions --json
  runquota leases --json
  runquota leases release LEASE [--force]
  runquota topology --json
  runquota estimates --json
  runquota observations --json
  runquota explain SESSION_ID
  runquota daemon start|status
  runquota daemon stop [--wait] [--timeout SECONDS]
  runquota daemon pin [RUNQUOTAD | --clear]
  runquota session set GROUP [--priority LEVEL] [--cache-deadline TIME|none | --cache-ttl SECONDS]
  runquota config path
  runquota config show [--file PATH]
  runquota config set KEY VALUE [--file PATH] [--no-reload]
  runquota config unset KEY [--file PATH] [--no-reload]
  runquota config reload
  runquota stats-table [KEY]
  runquota stats capture [--json]
  runquota stats top [KEY] [--limit N] [--all-users] [--all-profiles] [--json]
  runquota stats export [KEY] [--limit N] [--all-users] [--all-profiles] [--json]
  runquota stats summary KEY [--limit N] [--all-users] [--all-profiles] [--json]
  runquota run [--width N|MIN:PREF] [--mem SIZE] [--stats-key KEY] [--expect-mem SIZE] [--state-dependent-peak] [--io-class CLASS] [--project P] [--entry-point E] [--adapter NAME|none|list] [--cap] [--lane NAME] [--time-limit DURATION] [--stop-grace SECONDS] [--label TEXT] [--verbose] -- COMMAND [ARG...]
  runquota jobserver [--width N|MIN:PREF] [--mem SIZE] [--expect-mem SIZE] [--stats-key KEY] [--verbose] -- COMMAND [ARG...]
  runquota acquire --cpu MILLI --mem SIZE [--label TEXT] [--machine ID] [--stats-key KEY] [--io-class CLASS] [--project P] [--entry-point E] [--benchmark] [--stop-grace SECONDS] [-- COMMAND [ARG...]]
  runquota endpoint attest [--fd] -- COMMAND [ARG...]
```

`runquota --version` and `runquotad --version` print the version and the
commit the program was built from, for example `runquota 0.1.3 (source
56f888b9abeb)`. Compare the commit, not only the version: hosts can run builds
from between two releases. It says `with uncommitted changes` when the
checkout had any. The commit is read from a file beside the program
(`runquotad.source-commit`), which also holds the program's digest. Without
that file, or when it belongs to another build of the program, the answer is
`source commit not recorded`. The commit is for people to read. Nothing in
RunQuota acts on it, and it proves nothing: whoever can write the file can
write any commit into it.

`runquota --help` (or `-h`) prints this usage on stdout and exits **0**.
`runquota VERB --help` and `runquota VERB SUB-VERB --help` print that verb's
own help on stdout and exit **0**: its synopsis, each flag with a one-line
meaning, its exit statuses and, for a verb that prints a table or JSON, its
columns or fields. `--help` may come anywhere after the verb, and the other
arguments are then ignored: nothing is connected to and nothing is changed.
After a bare `--` it belongs to the wrapped command (`runquota run -- make
--help` runs `make --help`).

Anything the CLI does not recognise is a usage error, and the exit is **2**,
as for a bad argument to any verb below:

- an unknown verb prints `runquota: unrecognised verb 'VERB'` and the usage
  on stderr and nothing on stdout, even when `--help` follows it; with
  `--json` among the arguments, stdout carries
  `{"error":"unrecognised verb 'VERB'"}`;
- an unknown sub-verb prints `runquota: unrecognised 'VERB' verb 'SUB-VERB'`
  and that verb's help on stderr;
- a known verb given arguments it does not take, and a bare `runquota` with
  no arguments, print the relevant usage on stderr.

So `runquota VERB --help` exiting 0 is the way for a script to learn whether
a verb exists in the installed build; do not grep the help text for it.

The `stats` verbs have a page of their own:
[Reading the history](/usage_guide/stats).

## Inspecting the daemon

| Command | What it tells you |
|---|---|
| `runquota status [--json]` | Live counters: sessions, leases, `supervisor_lost_leases`, finished and granted totals, the host id and the refusal and wait totals ([below](#admission-counters-budget-and-host-identity)), the memory-pressure reading, the starvation bound, and one row per [session group](/getting_started/concepts#session-group) with its counters (below). `--json` also carries the capacity figures (below). Both end with what is enforced below admission on this host ([below](#priority-below-admission)). |
| `runquota sessions --json` | The registered sessions. |
| `runquota leases --json` | Every lease the daemon is tracking. |
| `runquota leases release LEASE [--force]` | Ends a lost lease that waits for a cgroup which never empties or cannot be read ([when to use it](/reference/troubleshooting#lease-counts-look-wrong-after-a-client-crashed)). Only root or the daemon's own account may do it, and only with `--force` while the cgroup holds a process or cannot be read, or while nobody can tell whether the command itself still runs. |
| `runquota topology --json` | The configured machines and CPU share groups — the budget, as the daemon sees it. |
| `runquota estimates --json` | What the daemon has learned per command stats key: memory, the CPU shape, and the I/O rate, I/O-wait share, I/O shape and the learned I/O class (`learned_io_class`). |
| `runquota observations --json` | The recording subsystem: whether capture is on, which store is open, and every counter about what has been accepted, refused, queued or dropped. |
| `runquota explain SESSION_ID` | The leases belonging to one session. |
| `runquota pressure [--group G] [--json]` | [Build-wait pressure](#build-wait-pressure) per host, session group and open session. |
| `runquota pressure report [--class CLASS]` | A pool's reporting session: reads `class-queue <started-unix-millis> <length-millis>` lines on stdin and reports each as a wait of the class's queue (see [Build-wait pressure](#build-wait-pressure)). |
| `runquota profile [--project P] [--json]` | [Resource profiles](#resource-profiles-and-sizing) per project, entry point and host profile. |
| `runquota sizing --project P --cpus N[,N...] [--json]` | How much memory N dedicated CPUs need for a project: its recorded runs [replayed](#resource-profiles-and-sizing) at N CPUs. |
| `runquota daemon status` | Same as `status`. |

> **`--json` is mandatory** on `sessions`, `leases`, `topology` and
> `observations`. Without it the invocation is a
> [usage error](#the-runquota-cli). These four have no text renderer; the JSON
> *is* the answer.

### Session group counters

`runquota status` prints one `session_group:` line per open group, and
`status --json` carries the same as `session_groups`. These are inspection
output: read them, do not parse them into anything that persists.

| Field | Meaning |
|---|---|
| `name`, `owner_uid` | The group, and the user it belongs to. |
| `priority`, `cache_deadline_unix_millis` | Its attributes now (`null`: no deadline). |
| `sessions` | Open sessions in it. |
| `queued_leases`, `active_leases` | Its requests waiting, and its leases holding capacity. |
| `held_cpu_milli`, `held_memory_bytes` | What its granted leases reserve now. |
| `grants_total` | Leases granted to it since it was created. |
| `granted_cpu_milli_seconds` | The CPU its released leases reserved, times how long they held it. |
| `wait_total_millis`, `wait_max_millis` | How long its granted requests had waited: in total, and the longest. |
| `oldest_queued_wait_millis` | How long its oldest waiting request has waited so far. |

The figures are reservations, not measurements: the daemon does not watch
process trees.

### Capacity figures

`status --json` also carries `capacity`: the figures
`runquotad --metrics-textfile` exports for Prometheus (see
[the daemon](/usage_guide/daemon#exporting-capacity-figures-for-prometheus)),
in the daemon's own integer units, whether or not a file is written. Unlike
`session_groups`, a group stays here after its last session closes, until it
has been idle for an hour.

| Field | Meaning |
|---|---|
| `cpu_budget_milli` | The host's CPU budget. |
| `host`, `groups[]` | The figures below for the whole host, and for each session group (with `owner_uid` and `name`). |
| `cpu_granted_milli`, `memory_reserved_bytes` | What granted leases hold now. |
| `pending_requests`, `oldest_pending_wait_millis` | Requests waiting, and the longest wait so far. |
| `cpu_used_micros` | CPU (user + system) finished leases' launchers reported; finishes without totals add nothing. |
| `finished_with_totals`, `finished_without_totals` | Finished leases, by whether they reported totals. |
| `grants`, `wait_millis` | Leases granted, and the time they had spent queued. |
| `cpu_busy_pct`, `cpu_foreign_pct`, `ambient_reading_unix_millis` | (`host` only) The ambient sampler's latest reading, or `null` while it has none. |
| `textfile` | `null` without `--metrics-textfile`; otherwise its `path`, `interval_millis`, `writes`, `failures` and `last_error` (`null` after a successful write). |

### Admission counters, budget and host identity

`runquota status` prints `host_id:`, `total_rejected:` and
`total_wait_micros:` right after `total_finished:` (`host_id: none` when the
daemon has none). `status --json` carries these members beside the counters
above, so one call gives a capacity tool refusal rates, admission delay and
occupancy. Every counter counts from daemon start and saturates rather than
wraps.

| Field | Meaning |
|---|---|
| `host_id` | The daemon's observation host id, the one every observation row carries; `null` while it has none (capture off, the identity refused, or the store still being verified). |
| `hardware_id` | The hardware identity the daemon detected at start, as a `sha256:` id: the hash of the machine's description (CPU model, cores, memory, swap rounded to a GiB, disk class, file system, architecture, OS and kernel versions, virtualization, and the configured CPU share group). Two machines share it only when every one of those is the same. `null` whenever `host_id` is, and also when the daemon could not record its host profile. |
| `total_rejected` | Lease requests refused since start: `RequestLease`, each entry of a batch request, `RequestSubLease` and VM registrations, whether refused at once or after queueing. A refused resize is not counted. |
| `rejected` | The same count by reason, adding up to `total_rejected`: `budget` (can never fit the host, a pool, a class or the parent lease, including a queued memory-heavy request whose memory plus the floor a later reading shows to exceed the host's total memory), `wait_limit` (queued and then dropped: a benchmark past `[benchmark] max-queue-wait`, a sub-lease whose parent ended, a `RequestLease`, which never waits, on a host with no room now), `refused` (a policy refusal: a benchmark the session may not take, a session another connection registered, another owner's parent lease), `invalid` (an unreadable request or malformed arguments). |
| `admission_passes_abandoned` | Admission passes asked for while a pass was running that the daemon stopped running after eight in a row; the next event ran one. An internal defect's signature: normally 0. Also `runquota_host_admission_passes_abandoned_total` in the metrics file. |
| `total_wait_micros` | The monotonic time the grants in `total_granted` (sub-leases included) spent queued, summed. `Δtotal_wait_micros / Δtotal_granted` between two scrapes is the mean admission delay. |
| `lease_wait_histogram` | The same waits as a cumulative Prometheus-style histogram: `le_micros` (1 ms to 10 min), `buckets[i]` (waits at most `le_micros[i]`), `count` (= `total_granted`) and `sum_micros` (= `total_wait_micros`). |
| `budget` | What the daemon enforces now, after any reload: `cpu_milli`, `memory_bytes`, `io_slots` and `pools` (the host-wide pools, name to units; pools a session declared are per owner and listed by `topology --json`, by name only to their owner or a host administrator: anybody else sees another owner's pool as `{"other_owner":true}` with its units and source). |
| `reserved` | What granted host leases hold of it now, in the same shape (CPU at each lease's current charge). Sub-leases are part of their parent and are not added again. |
| `run_id` | This daemon run's random identifier (16 hex digits). `RUNQUOTA_PARENT_LEASE` carries it, and a reference from another run is refused. |
| `lease_file` | The file that carries running leases to the next daemon: `path`, `state` (`open`, `refused`, `unavailable` or `off`), `format_version` and `record_version` this build writes, `found_version` (the version of the file found at start), `reason`, `slots`, `slots_used`, `recharged` (leases charged from the previous run), `released_at_load`, `charged_as_host` (the tops of broken sub-lease trees in the file found at start -- a record naming a missing parent, or a cycle's lowest id -- charged as host leases), `discarded`, `unrecorded` (grants, sub-leases among them, that found no slot) and `entries_missing` (leases of an earlier daemon whose record lacks an additional entry: `affected`, how many, and `leases`, the first 16 of those the caller may see with their `lease_id`, the `kinds_left_out` for want of room and the `problem`, which says why: an entry left out, entries that cannot be right, or a virtual machine's entry that does not belong to its lease (unreadable, a shape that is not the record's charge, a record that names no VM process, a VM process that is gone or whose id another process now has, or a vsock CID or name another restored VM holds); an entry never lowers a charge, so each is charged as without it). See [Running leases across a restart](/usage_guide/daemon#running-leases-across-a-restart). |

## `runquota session set`

Changes a session group's attributes while it runs — how a launcher keeps
them current.

```sh
runquota session set myhost:3 --priority urgent --cache-ttl 240
runquota session set myhost:3 --cache-deadline none
```

| Flag | Meaning |
|---|---|
| `--priority LEVEL` | `urgent`, `high`, `normal` or `low`. Among requests that have waited past `admission.max-wait` it counts in a limited way: `urgent` goes first, every other level is worth 30 minutes of waiting ([admission](/getting_started/concepts#admission-control)). |
| `--cache-deadline TIME` | A UTC time, `YYYY-MM-DDTHH:MM:SSZ`; `none` clears the deadline. |
| `--cache-ttl SECONDS` | The deadline as seconds from now. Give this or `--cache-deadline`, not both. |

Only the group's owner may change it, and only while one of its sessions is
open. Exit **0** when changed (it prints the attributes now in force), **1**
when the daemon refuses — another user's group, or no open session names it —
or cannot be reached, **2** on bad arguments.

## `runquota config`

Reads and changes the host budget file, `runquotad.toml`, and asks the running
daemon to reload it. `KEY` is `machine.memory_bytes` (the value may be a
[size](#sizes): `96GiB`, `512M`, `64GB`), `machine.cpu_milli` or `pools.NAME`.

| Command | What it does | Exit |
|---|---|---|
| `config path` | Prints the file's path. | 0 |
| `config show` | The file's keys, the built-in default for each unset one on this host, and the budget the running daemon enforces, where it came from, which keys its flags pin, and for each pool whether a flag, the file or the open sessions' declarations size it. | 0; 1 if the file does not parse |
| `config set KEY VALUE` | Checks the edit with the daemon's reader, writes the file atomically, reloads the daemon. | 0; 1 if refused or the reload failed |
| `config unset KEY` | The same, removing the key. | as `set` |
| `config reload` | Asks the daemon to re-read its file. | 0; 1 if the file does not parse |

With no daemon answering, `set` and `unset` still write the file and say the
next daemon to start will read it. Unrecognised arguments exit **2**. See
[Running the daemon](/usage_guide/daemon#reloading-under-a-running-daemon) for
what a reload does to leases.

## `runquota stats-table [KEY]`

Reads the [published aggregate table](/getting_started/concepts#published-aggregate-table)
straight out of shared memory — no round trip, no syscall. It always reports
the table's own state first:

```text
published stats table: /run/runquota/stats-table slots=256 hits=12 misses=3 retries=0 torn=0
```

or `published stats table: not attached (socket fallback)`. With a `KEY`, one
of four answers:

```text
<key>: <bytes> bytes over <n> samples (<knowledge>)
<key>: not resident (ask over the socket)
<key>: torn under a concurrent publisher (ask over the socket)
<key>: no table attached (ask over the socket)
```

The last three are not failures. The table is a cache; every one of them means
"the socket knows, this page does not".

## Sizes

Every option that takes an amount of memory (`--mem`, `--expect-mem`,
`expect-growth --to`, `vm hold --memory-bytes`) and the variable
`RUNQUOTA_MEMORY_CAP` read it the same way:

| Written | Means |
|---|---|
| `67108864` | bytes |
| `64M`, `64MiB` | 64 × 1024 × 1024 bytes; likewise `K`/`KiB`, `G`/`GiB`, `T`/`TiB` |
| `64MB` | 64 × 1000 × 1000 bytes; likewise `KB`, `GB`, `TB` |

Letter case does not matter: `2gib` is `2GiB`, and `39g` is `39G`. The number
is whole and above 0, with no space before the unit. Anything else is refused
with exit status 2, before the command runs, by a message that lists these
forms.

`runquotad`'s own flags, the host budget file and `runquota config set` read
these forms too. They also keep everything they took before: a plain number of
bytes, `0` where it is allowed, `_` between digits and a space before the unit.

## `runquota acquire`

Take a lease, optionally run a command under it, and release it.

```sh
runquota acquire --cpu 4000 --mem 2gib -- cargo build --release
```

| Flag | Default | Notes |
|---|---|---|
| `--cpu MILLI` | `1000` | Milli-CPU: `1000` is one logical CPU, so `--cpu 2` reserves 0.002 of a CPU, not two. |
| `--mem SIZE` | 128 MiB | Memory the lease declares, as a [size](#sizes). A lease from the host asks for the larger of this and the largest peak recorded for the `--stats-key`. |
| `--label TEXT` | `debug` | Shows up in `runquota leases`. Any text that is valid UTF-8: the daemon refuses a lease whose label is not, as it would make `runquota leases --json` unreadable for strict readers. |
| `--machine ID` | `local` | Which configured machine to draw from. |
| `--stats-key KEY` | none | Keys the [estimate](/getting_started/concepts#estimate) lookup and the recorded row. Without `--mem`, a lease from the host is sized by the estimate alone when there is one. |
| `--benchmark` | off | Marks the lease as a benchmark and waits for a grant rather than giving up if queued. |
| `--stop-grace SECONDS` | `RUNQUOTA_STOP_GRACE`, else 5 | **Linux:** how long the COMMAND may take to end once `acquire` is stopped (SIGTERM or SIGHUP, not Ctrl-C) or killed, before its cgroup is ended with everything still in it: 0 to 3600 seconds, whole or decimal. Only for a COMMAND in a cgroup of its own outside the caller's unit, with [placement](#priority-below-admission) on; elsewhere it has no effect (see *Stopping `acquire`* below). A bad value exits 2; a `RUNQUOTA_STOP_GRACE` that is not one is reported, and 5 applies. |
| `-- COMMAND [ARG...]` | none | Everything after `--` is the command. |

Started inside another lease or a jobserver bridge, `acquire` takes its share
from that instead of asking the host: see [nesting under
`run`](#inside-another-lease-or-a-jobserver-bridge).

**Exit codes.** With a command, you get the child's exit code, or `128 +
signal` if it was killed — `acquire` is transparent, so it can sit inside an
existing pipeline without changing its meaning. Without a command it takes the
lease, prints `lease <id> granted` / `lease <id> released`, and returns 0. A
bad flag returns **2**.

**Stopping `acquire` stops your command.** SIGTERM and SIGHUP are passed on to
the command, and SIGINT (Ctrl-C) to the command's process group. `acquire`
then waits for the command to end, gives the lease back and exits with the
command's status. SIGTERM and SIGHUP go to the command alone.

**On Linux, a command in a cgroup of its own has a time limit.** That needs
[placement](#priority-below-admission) on, a cgroup outside the caller's own
unit, and a kernel with `cgroup.kill` or `cgroup.freeze`. A SIGTERM or SIGHUP
then starts the stop grace (`--stop-grace`, else `RUNQUOTA_STOP_GRACE`, else 5
seconds). What still runs in that cgroup when it is over, the command and
anything it left behind, is ended with the cgroup, and `acquire` says so on
stderr. Everywhere else
there is no time limit: after Ctrl-C, on other systems, for a command in a
shared cgroup or inside the caller's unit, inside another lease's tree, joined
to a jobserver bridge, or with no daemon, a command that ignores the signal
runs on under its lease, and processes it leaves behind run on, no longer
covered by the lease.

A signal that `acquire` was started with ignored, as under `nohup`, stays
ignored, and starts no stop grace. A signal that arrives while the request
still waits ends `acquire`, and nothing is run.

An `acquire` that joined a `runquota jobserver` leaves its command in its own
process group. A terminal's Ctrl-C then reaches both, so `acquire` does not
send it a second time; SIGTERM and SIGHUP are passed on as above.

SIGKILL cannot be passed on, and SIGQUIT (Ctrl-\) is not. The command then runs
on without `acquire`, and the daemon holds its lease until the command has
ended. On Linux, a command in a cgroup of its own is ended with its cgroup once
the stop grace has passed after `acquire` is gone.

**A daemon lost while the command runs does not change its result.** If the
daemon stops after your command has started, the command runs to its end,
`acquire` prints everything it wrote and exits with its status, and says once
on stderr `runquota acquire: the daemon was lost after the command ran
(<reason>); ...`. What is lost with the daemon is the record of the run, which
RunQuota learns sizes from.

**With no daemon, it still runs your command.** No lease, no recording, no
estimate — see [standalone mode](/getting_started/concepts#standalone-mode).
Set `RUNQUOTA_REPORT_STANDALONE` to any non-empty value to have that printed to
stderr, and `RUNQUOTA_REPORT_ESTIMATE_SOURCE` to see which of the three
estimate paths answered.

**An endpoint that exists but cannot be used is not "no daemon".** When the
socket refuses the connection (`EACCES`: this process lacks the group that may
connect), nothing listens on it (`ECONNREFUSED`), it fails the ownership or
mode checks, or the daemon refuses the handshake, `acquire`, `run` and
`jobserver` print one `warning:` line naming the socket and the error before
they run the command unleased. With `RUNQUOTA_STRICT=1` they refuse instead,
for a missing daemon too: the command is not started and the exit status is
**1**.

## `runquota run`

Run a command under a CPU lease, and tell the command how wide it may be.
Build and test tools that have no RunQuota client of their own (`nim`, `go`,
`cargo nextest`, `nix`, Playwright, the JavaScript package managers) keep doing
their own parallelism; `run` takes a lease of N slots and passes N to the tool
in the form it understands, so the tool's fan-out stays inside what the host
granted.

```sh
runquota run --width 3 -- nim c --parallelBuild:8 app.nim   # runs with --parallelBuild:3
runquota run --width 2:8 -- go test ./...                   # go test -p N, N from 2 to 8
runquota run -- nix build .#package                         # --max-jobs 1 --cores N
runquota run --adapter list
```

| Flag | Default | Notes |
|---|---|---|
| `--width N` / `--width MIN:PREF` | `1:` host CPUs, at most 8 | `N` alone is a fixed width. With a range, the daemon grants the widest width in `MIN..PREF` that is free, at least `MIN`, and the command waits while not even `MIN` is free. Against a daemon too old to grant ranges, `run` asks for `PREF` slots and, if refused, retries at half, down to `MIN`. `MIN:` keeps the default `PREF`, `:PREF` keeps `MIN` at 1. A fixed width the budget cannot grant fails with exit 1 and the command does not run. Without `PREF`, the daemon may replace the default with the command's learned width (below). |
| `--mem SIZE` | 128 MiB | Memory the lease declares, as a [size](#sizes). It is a floor: a larger figure learned for the stats key raises it, so a script can keep it. `--mem` is the lease's reservation and `--expect-mem` the run's expected peak: the run is admitted at the larger of the two. Inside another lease, none of its own unless given (see [nesting](#inside-another-lease-or-a-jobserver-bridge)). |
| `--stats-key KEY` | `run/<program>@<project>` | Keys the recorded row and the [estimate](/getting_started/concepts#estimate) lookup. The default is the program's base name plus the name of the nearest enclosing git checkout of the working directory (or of the directory itself). |
| `--state-dependent-peak` | off | The command's peak memory depends on state the command does not name, such as cargo's target directory or an incremental compiler's cache, so a run that found nothing to do says nothing about the next one. The daemon then never caps the command from its history: its [memory cap](#memory-caps) is the memory free when it starts, or a size declared with `runquota expect-growth` when that is larger, however many runs are recorded. Admission and what the daemon learns are unchanged: a run that succeeds with nothing to do still lowers the figure the next request is admitted at, so pass `--expect-mem` as well to state the size of this run. `runquota leases --json` shows it on the lease (`state_dependent_peak`). A daemon too old to read it is not sent it, and `run` says `runquota run: --state-dependent-peak not sent: the daemon predates it, and may cap the command from its history` on stderr before the command starts. Under a parent lease or inside a jobserver bridge it is not sent: the lease is then a sub-lease, which has no cap of its own. |
| `--expect-mem SIZE` | none | The memory you expect the command to peak at (a [size](#sizes)), whether or not the daemon has measured the command. The command is admitted at the larger of SIZE and the memory the lease declares (`--mem`, 128 MiB by default), even when the daemon has learned a figure for the stats key: your statement about this run wins over a figure learned from earlier runs, which on a shared key may have been unlike it. The memory cap still comes from the key's history, not from SIZE and not from the admission figure: it is computed from the key's corroborated peak *P*, the second-largest peak of its recent runs once three agree (see [memory caps](#memory-caps)), so a run that passes it is warned. When the stats key has a corroborated peak *P* (see [memory caps](#memory-caps)) that disagrees with SIZE, `run` prints one line on stderr, and admission is unchanged: `runquota run: under-declared: ...`, before the command starts, when *P* is more than 1.5 × SIZE and at least 512 MiB more (admitting the command at SIZE overcommits the host), and `runquota run: over-declared: ...`, when the command has ended, when SIZE is more than 3 × *P* and at least 2 GiB more (the declaration holds that memory back from other work; not said of a [command that only waited](#commands-that-only-wait)). Both say how many runs *P* rests on, and when the run it came from finished and how it ended (`from a run that failed with exit status 1 at 2026-12-24T20:11:03Z`), so you can judge whether to believe it. Neither is printed for a key with fewer than three runs, or by a daemon that predates this release. SIZE is never a memory cap, never changes what the daemon learns, and is not capped at the machine's budget: a SIZE no machine can hold is refused (exit 1) with the amounts. `runquota leases --json` shows it on the lease (`expected_memory_bytes`) and whether it decided the lease's memory (`expected_memory_applied`). A daemon too old to read it is not sent it, and `run` says `runquota run: --expect-mem not sent: the daemon predates expected-peak hints` on stderr before the command starts. With no daemon it has nothing to size. Under a parent lease or inside a jobserver bridge it is not sent either: the lease is then a sub-lease drawing on memory its parent (or the bridge) was already charged, so the peak has nothing to size, and with `--verbose` `run` says so on stderr instead of saying it was sent (see [nesting](#inside-another-lease-or-a-jobserver-bridge)). |
| `--io-class CLASS` | learned, else `normal` | `normal`, `io-heavy` or `exclusive-io`. A declared class is used in place of the one the daemon learned for the command, and `io-heavy` or `exclusive-io` is also charged I/O slots (one, or all of them). Absent, the daemon applies the class it learned. Any other word exits 2. |
| `--project P` | `RUNQUOTA_PROJECT` | The project the run works for, recorded with it (see [resource profiles](#resource-profiles-and-sizing)). Given, it replaces the variable. |
| `--entry-point E` | `RUNQUOTA_ENTRY_POINT` | The entry point the run is (`build`, `test`, a CI job name), recorded with it as `--project` is. |
| `--adapter NAME` | detected | `nim`, `go`, `nextest`, `nix`, `pnpm`, `yarn`, `playwright`, `npm`; `none` leaves the command line alone and only holds the lease; `list` prints the table and exits. |
| `--lane NAME` | none | Run the step in [session group](/getting_started/concepts#session-group) `NAME`, its lane, in place of a `RUNQUOTA_SESSION` it inherited, and give the command `RUNQUOTA_SESSION=NAME`, so the RunQuota clients it starts join the same lane. The group's priority is set as for any group: from `RUNQUOTA_SESSION_PRIORITY` when this step creates it, and with [`runquota session set NAME --priority`](#runquota-session-set) at any time. Use it for a step started as its own service unit (`systemd-run --user`), which inherits none of its launcher's environment and would otherwise be in a group named after the unit. A name that is not a valid group name (empty, over 128 bytes, or with control characters) exits 2 before the command starts. |
| `--time-limit DURATION` | none | End the command when it has run this long: `90s`, `10m`, `2h`, at most `7d`. The time counts from the command's start; waiting for the lease does not count. The command gets SIGTERM and, after the stop grace, its cgroup is ended with everything in it (Windows: its Job Object, at once). Where it has no cgroup of its own (other systems, inside another lease, in a jobserver bridge, with no daemon), only the command itself is killed, and what it started may outlive it. The exit status is 124, whatever the command exits with, and the run is not recorded as a success. The limit is also stated to the daemon (a stop grace over a minute is added to it): with [`small-jobs-pass`](/usage_guide/daemon) on, a small job with a limit of at most 10 minutes may start past a large request that waits. A value that is not a duration exits 2. |
| `--stop-grace SECONDS` | `RUNQUOTA_STOP_GRACE`, else 5 | **Linux:** how long the step may take to end once `run` is stopped (SIGTERM, or SIGHUP unless `run` was started under `nohup`; not Ctrl-C) or killed, before its cgroup is ended with everything still in it: 0 to 3600 seconds, whole or decimal. Only for a step in a cgroup of its own outside the caller's unit, with [placement](#priority-below-admission) on; elsewhere it has no effect: on other systems, inside another lease's tree, joined to a jobserver bridge, or with no daemon. A bad value exits 2; a `RUNQUOTA_STOP_GRACE` that is not one is reported, and 5 applies. |
| `--label TEXT` | `run <program>` | Names this one run (a job id, a ticket) on its lease, where `runquota leases` shows it. It is **never part of the stats key**: runs with different labels and one `--stats-key` are recorded and learned as one command, so put a run's id here, not into the key. Letters, digits and `. _ : / @ -`, 1 to 80 bytes; anything else exits 2 before anything starts. |
| `--verbose`, `-v` | off | Print the chosen width, the expected peak sent (with `--expect-mem`), what the adapter did and the final command line to stderr. |
| `--cap` | off | Hold the command's whole process tree to the granted width. **Linux:** a cgroup of its own whose `cpu.max` is the grant, when [placement](#priority-below-admission) is on. **Windows:** a Job Object whose CPU-rate control is capped at the granted width, so however many threads or processes the command spawns it cannot use more CPU than the lease bought. Where neither can be done (Linux with placement off or unavailable, inside another lease's tree, or inside a `runquota jobserver` bridge's tree) the command still runs, uncapped, and `run` warns `--cap not enforced: <why>` on stderr. **With `RUNQUOTA_STRICT` set** that is a refusal instead: `run` exits 1 before the command starts, gives the lease back, and names the way out. In a systemd unit that is `-p Delegate=yes` together with `RUNQUOTA_CGROUP_ROOT` set to your user manager's `runquota.slice` (the line prints the path), since a default placement never takes the caller's own limited unit. **macOS** has no hard CPU cap for a process tree: there `--cap` is a stated platform limit, said on stderr, and the command runs, also under `RUNQUOTA_STRICT`. |
| `-- COMMAND [ARG...]` | required | Everything after `--` is the command. Its own flags are never read by `run`. |

The command also gets two environment variables whatever the adapter:
`RUNQUOTA_RUN_WIDTH` (the grant in slots, for scripts and tools no adapter
covers) and `RUNQUOTA_RUN_STATS_KEY`. A `RUNQUOTA_SESSION` group exported by a
launcher is joined, as for every other client. In a systemd service without one,
the group is the unit's name, and the command gets it as `RUNQUOTA_SESSION`.

### The learned width

Without `PREF`, `run` tells the daemon that its preferred width is only the
default, and the daemon may use the command's learned width instead. The
daemon learns it from the CPU profile each run sends when it finishes. A run
sends one only when the `profiles` measurement is on
(`RUNQUOTA_MEASUREMENT=profiles=on`), so without that switch nothing is
learned and the default stays.

- For each run that succeeds, the daemon records the largest CPU sample of
  the profile (the run's peak), the width the run was granted, and the user
  who ran it. It keeps each user's last 16 runs of each stats key, and keeps
  them across restarts. A run that fails or is interrupted teaches nothing.
- Your requests use only your own runs. Another user's runs of the same
  command never change your width.
- After 3 runs, the learned width is the 90th-percentile peak in whole
  slots. A part of a slot is not counted when it is 0.1 of a CPU or less,
  since the command's own shell and launcher use that much.
- A command whose width reaches it as a flag (`-j N`) can never use more than
  it was granted. So a narrow grant does not, on its own, make the learned
  width narrow. The learned width replaces the default only when a recorded
  run was granted more than the learned width and did not use the extra:
  its peak, counted in slots the same way, was no higher than the learned
  width. Otherwise `run` is granted up to the larger of the default and the
  learned width.
  - A single-threaded command first run at the default drops to one slot.
  - A command that used more than it was granted asks for what it used.
  - A command that fills every width it gets keeps the default.
- Only a run that had CPU free beyond what it was granted counts as leaving
  room unused. A run that shared a busy host may have peaked low because the
  CPU was taken. At every sample taken during the run, the host's CPUs minus
  the load that was not the run's own must have been at least its grant plus
  one CPU. So on a 4-CPU host a run granted 4 never shows room, and with one
  CPU busy elsewhere neither does a run granted 3. The daemon judges each run
  from its own samples of the host's CPU use, and a run longer than about an
  hour on its last hour. It takes the samples only while capture and ambient
  sampling are both on (`--measurement capture=on`, with a nonzero
  `--ambient-sample-interval-millis`, 1000 ms by default), so a run is
  judged only when it lasts longer than one sampling interval. With capture
  off, no run is judged, and the learned width never narrows a run below the
  default. The same holds for a command whose runs all finish within one
  interval.
- When none of the recorded runs left room unused, the next run asks for the
  default again. That run checks the learned width against a wider grant.
- Runs of different sizes under one stats key (incremental and full builds,
  say) are learned together, at the 90th percentile. Give them different
  `--stats-key` values if the wide runs are rare.

An explicit `PREF` is never replaced. `runquota leases --json` shows
`preferred_width_learned` and the width that was sent, when the learned
width changed it. `runquota estimates --json` shows each command's
`learned_width` for your runs, with the runs it was learned from and
whether each one had CPU free beyond its grant (`free_above_grant`).

### Inside another lease or a jobserver bridge

A build often runs `runquota run` or `runquota acquire` for steps of its own
while it is itself running under one. Asking the host for a second lease
there would count the same work twice, and when the outer command holds the
whole budget it would wait for ever behind its own parent. So a nested
`run` or `acquire` takes its width from whatever it runs under.

**Under a lease.** `run` and `acquire -- CMD` give the command they start
`RUNQUOTA_PARENT_LEASE` (their lease), `RUNQUOTA_PARENT_CPU_MILLI` (the CPU
it was granted) and `RUNQUOTA_PARENT_MEMORY_BYTES` (the memory it was
granted). A `run` or `acquire` started with them takes a *sub-lease*
of that parent instead of a host lease: its width comes out of the parent's
grant and never from the host's budget. (`jobserver` removes all three from
its command's environment, because its width is already out as tokens, and
names its lease in `RUNQUOTA_BRIDGE_LEASE` instead; see below.)

- It holds no memory of its own unless `--mem` is given, which is then held
  against the parent's memory.
- Its minimum width is lowered to the parent's grant, so `--width 4` under a
  2-slot parent runs at width 2 rather than being refused.
- Its memory is lowered to what the parent has **free** (its memory not held
  by its other sub-leases), 0 included, so it never waits for memory: only
  for width. `acquire --mem 2gib` inside a plain `runquota run` (which
  declares 128 MiB) runs with 128 MiB when nothing else holds the parent's
  memory, rather than being refused, and says so on stderr in one line, for
  example `runquota acquire: --mem 2.0 GiB is more than parent lease 7@...
  has free; granted 128.0 MiB`. Three such steps started together under
  `runquota run --width 4` all run at once: the first is granted 128 MiB and
  the others 0. A lease's memory is what admission reserved for it, not a
  limit the child is held to, and the host already admitted the parent; a
  plain `run`'s 128 MiB, a figure nobody chose, must not make its children
  take turns. A request within the parent's free memory is granted exactly,
  with no notice. The notice names the memory granted, and is printed only
  once the sub-lease is granted: when the parent turns out to be unusable
  (see below), the client takes an ordinary lease with the `--mem` it was
  given, and says nothing about a clamp.
- A daemon older than protocol minor 27 cannot clamp to the free memory.
  There the client lowers `--mem` to the parent's whole memory itself, from
  `RUNQUOTA_PARENT_MEMORY_BYTES`, and says `... holds (128.0 MiB); granted
  128.0 MiB`; siblings each holding all of it then run one at a time.
- A parent that holds no memory of its own (a nested `run` or `acquire`
  started without `--mem`, which exports `RUNQUOTA_PARENT_MEMORY_BYTES=0`)
  has none free, so every `--mem` below it is lowered to 0. Its children then
  reserve no memory at all, so memory gating is off among them: any number
  of them can hold their sub-leases at once, whatever they declared, and
  only the parent's width limits them. The memory they use comes out of
  whatever reservation lies above the parent.
- A request the parent can never hold (with a daemon older than minor 27,
  more memory than the parent has when `RUNQUOTA_PARENT_MEMORY_BYTES` is
  absent; or a minimum wider than the parent when
  `RUNQUOTA_PARENT_CPU_MILLI` is absent) exits **1** at once without running
  the command.
- A `RUNQUOTA_PARENT_LEASE` naming a lease that has ended, another user's,
  or one granted by another run of the daemon (it was restarted since, or
  the value names no run) is said on stderr, and the client takes an
  ordinary lease.
- Against a daemon too old to grant sub-leases (protocol minor below 5),
  `run`, `acquire` and `jobserver` exit **1** without running the command
  and say `the daemon speaks protocol minor N, which predates sub-leases`
  and `upgrade runquotad to protocol minor 5 or later`. An ordinary lease
  there would wait behind the reservation the parent already holds.
- **A build engine inside a lease** (`runquota run --width 4 --mem 8GiB --
  repro build`) asks for one *sized* sub-lease per action, and the memory you
  give the outer command then limits how many of them run together:
  - An action holds the larger of the memory it declares and the memory the
    daemon has learned its command to need. It waits until the parent has
    that much free. With neither figure it holds none and waits only for
    width. The figure is fixed when the action asks for its sub-lease: what
    the daemon learns while the action waits or runs counts from the next
    request on.
  - An action expected to need more than the whole parent has is neither
    refused nor sent to the host: it takes all of the parent's memory and
    runs beside no other action that holds memory. The build says so once,
    with both figures. Give the outer command more memory to avoid it.
  - This applies only when somebody chose the parent's memory: you gave
    `--mem` or `--expect-mem`, or the daemon raised it to what it has learned
    of the command. Under a plain `runquota run --width 4 -- repro build`
    actions hold no memory and only the width limits them.
  - **A restart of the daemon ends this for leases that are already
    running.** The daemon keeps charging such a lease to the host, but it no
    longer knows whether somebody chose its memory. Actions started under it
    after the restart hold no memory, whatever `--mem` it was given: only the
    lease's CPU still limits them, and more of them may run at once than its
    memory allows. A command started after
    the restart is limited as usual.
  - So size the outer command for the actions that should run together, not
    for the largest one alone.
  - While the first waiting action waits only for memory, a later one that
    holds none may start before it, as long as it leaves the first one's
    minimum width free.
  - It needs a client and a daemon at protocol minor 38. With an older one of
    either, actions hold no memory. `runquota leases --json` shows for each
    lease whether it is sized (`memory_sized`), the figure it is judged by
    (`sized_memory_bytes`) and whether its own memory is a figure somebody
    chose (`memory_is_figure`).
- `--expect-mem` is not sent for a sub-lease: its memory is the parent's,
  which the host already charged. With `--verbose`, `run` says
  `--expect-mem not sent: the lease is a sub-lease of parent lease ...`.

**Inside a jobserver bridge.** A [`runquota jobserver`](#runquota-jobserver)
hands its whole width out as jobserver tokens, and its command finds them
through `MAKEFLAGS`. A `run` or `acquire` started in that command's tree
joins the bridge instead of asking the host:

- It holds one implicit token, as every jobserver client does, so it can
  always start.
- It takes more tokens only when it passes the width to its command
  explicitly, through an [adapter](#adapters) (`nim c --parallelBuild:N`,
  `go test -p N`, ...): then it takes what is free, up to `PREF`, within a
  tenth of a second, and never waits longer for more. `cargo nextest` is the
  exception: cargo is itself a jobserver client and finds the bridge through
  `CARGO_MAKEFLAGS`, so `run` takes no tokens for it and leaves
  `--build-jobs` as written. nextest's test runner is not a jobserver client,
  so `run` still bounds it: `-j` is added, or an explicit
  `-j`/`--test-threads` capped, at the bridge's width, since the tests run
  once the build has given the bridge's tokens back.
- Otherwise it runs at **width 1** and leaves the bridge's tokens to its
  command. make, cargo and ninja find the bridge through `MAKEFLAGS` and take
  the tokens themselves, so `runquota run -- make` inside a 4-wide bridge
  still runs four jobs.
- The tokens it took go back when the command ends, fails or cannot start,
  and when `run` is sent a signal that would end it (it passes the signal to
  the command first). A client killed with `SIGKILL` loses them.
- A sub-make with a `-jN` of its own starts a jobserver nearer than the
  bridge's. A client under it runs at width 1 and does not ask the host
  either; a nested `runquota jobserver` there runs its command on its
  implicit token, with `MAKEFLAGS` still naming the sub-make's jobserver.
- Variables whose `RUNQUOTA_JOBSERVER_FIFO` names a path that no longer
  exists are not a bridge to join, so leftover variables never skip
  admission. With `RUNQUOTA_BRIDGE_LEASE` also set the bridge may still be
  running, its FIFO only hidden from this process (a private `/tmp`): `run`,
  `acquire` and `jobserver` then ask for a sub-lease of the bridge's lease
  of exactly the implicit token a visible bridge would give them -- one
  slot, no memory, whatever `--width`, `--cpu` or `--mem` say -- and run at
  width 1. They ask the host only if the daemon says that lease has ended,
  and say so naming `RUNQUOTA_BRIDGE_LEASE`. A bridge's lease too small to
  hold one slot (under `acquire --cpu 500`, say) gives them width 1 on their
  implicit token, with one line on stderr, and the host is not asked. A path that exists but
  is not a FIFO gives width 1 and one line on stderr, and is never written.
- It appears in `runquota leases` as a sub-lease of the bridge's lease of
  one thousandth of a slot and no memory, which the bridge names to its command
  in `RUNQUOTA_BRIDGE_LEASE`. That records the run under its stats key and
  takes nothing from the host's budget.
- `--expect-mem` is not sent: the bridge's lease already holds the memory
  its tree uses. With `--verbose`, `run` says `--expect-mem not sent: the
  command joins a jobserver bridge ...`. The bridge's tokens are not a lease
  of the host, so a daemon too old to grant sub-leases does not stop a
  client here; its run is just not reported.

> **Scripts that size themselves from `RUNQUOTA_RUN_WIDTH` run serially
> inside a bridge.** A command no adapter recognises gets width 1 there,
> because the bridge's tokens stay with its own jobserver clients. Give such
> a command an adapter, or run it outside the bridge.

`acquire` passes its command no width, so inside a bridge it always holds
only its implicit token. `--mem` is ignored there, with a notice, because the
bridge's lease holds the memory. `acquire --benchmark`, and `acquire` without
a command, still ask the host, inside a lease or a bridge.

### Commands that only wait

RunQuota measures the processes it started and their descendants. Some
commands only ask another process to do the work and wait for it:
`systemd-run --wait CMD` has the service manager start `CMD`, and the client
of a build daemon has the daemon build. Then `run` can see only the small
client.

A command that ran for at least 10 seconds, used less than 1% of one CPU and
peaked below 128 MiB is taken for such a client. Nothing is learned from it,
and `run` says so on stderr:

```text
runquota run: this command only waited (874 s, 0.1 s of CPU): its work ran in processes RunQuota did not start, such as a service unit, so nothing was learned for KEY. To have it measured, start the step inside with 'runquota run' and the same stats key.
```

To have the work measured, start it inside the unit with `runquota run` and
the same `--stats-key`, and pass the [parent lease's
variables](#inside-another-lease-or-a-jobserver-bridge) into the unit, so that
the inner run takes its share of the outer lease rather than a second one.
With `systemd-run --scope CMD`, `CMD` is still a descendant and is measured,
but by its largest single process: for a step of many processes, start it inside
the scope the same way.

A shorter wait, or a command that does part of its work itself, is not
recognised: what is learned from it is too small. Give `--expect-mem` for
such a step.

### Adapters

Each adapter recognises a command from the program's base name and its first
positional word, and inserts its flag right after that word, so the flag lands
before any `--` that passes the rest of the line on.

| Adapter | Recognises | Passes the grant as |
|---|---|---|
| `nim` | `nim c`, `cc`, `cpp`, `objc`, `js`, `r`, `compile*` | `--parallelBuild:N` |
| `go` | `go build`, `install`, `test`, `vet` | `-p N` |
| `nextest` | `cargo [+toolchain] nextest run` | `--build-jobs N -j N`: the build of the test binaries runs at most N jobs, then at most N tests run at once |
| `playwright` | `playwright test`, also behind `npx`, `pnpm`, `yarn`, `npm`, `bunx`, `bun` | `--workers=N` |
| `nix` | `nix [flags] build`, `nix-build` | `--max-jobs 1 --cores N` |
| `pnpm` | `pnpm` with `-r`, `--recursive`, `--filter`, or a script-running or install command | `--workspace-concurrency=N` |
| `yarn` | `yarn workspaces foreach` (Yarn 2 and later) | `--jobs N` |
| `npm` | any `npm` command | nothing: npm has no workspace concurrency setting, so the command is passed through |

**A width flag you already wrote is kept, and capped.** A value from 1 up to the
grant stays exactly as written. A larger value, `0`, a negative number, or
anything that is not a plain integer (`50%`, `auto`, `num-cpus`) becomes the
grant, because none of those can be shown to fit. For `cargo nextest run`,
`--build-jobs` and `-j` (or `--test-threads`, `--jobs`) are kept or capped
each on its own. For `nix`, `--max-jobs` and `--cores` share the grant so
that jobs times cores never exceeds it: with
`--max-jobs M` the cores per build are the grant divided by M. A command that
no adapter recognises is run unchanged; the lease is still held for its
duration.

**Exit codes.** The command's exit code, or `128 + signal` if it was killed.
`124` when it was ended at its `--time-limit`.
**2** for bad arguments; **1** when the daemon refused or lost
the lease so the command never ran; **127** when the command could not be
started. The lease is released when the command ends, whatever its status.
A command started in the background by a script (`runquota run ... &`)
inherits SIGINT ignored and keeps it, exactly as it would without `run`:
Ctrl-C does not end it, SIGTERM does.
A daemon lost after the command started changes none of this: the command
runs to its end, `run` exits with its status, and says once on stderr
`runquota run: the daemon was lost after the command ran (<reason>); ...`.

**With no daemon, it still runs your command**, unchanged and unbounded, as
`acquire` does, with the same warning when the endpoint exists but cannot be
used and the same refusal under `RUNQUOTA_STRICT`.

The command's standard streams are the terminal's: its output is not captured
and replayed, unlike `acquire`.

## Priority below admission

Admission decides how much CPU a command is granted; it cannot stop a tool
that ignores its grant and starts a process per core. On Linux, RunQuota's
launchers (`run`, `acquire -- CMD`, `jobserver`) therefore start each command's
process tree inside a cgroup v2 directory of its
[session group](/getting_started/concepts#session-group), so such a tool
competes for CPU at its group's priority:

| Directory (below the root) | `cpu.weight` | What runs there |
|---|---|---|
| `group-<name>/cap-<pid>-<n>` | low 25, normal 100, high 400, urgent 1600 | one tree; `cpu.max` at its grant with `run --cap` |
| `group-<name>/shared` | the same | the group's trees whose [memory cap mode is off](#memory-caps), together |
| `reclaimed/cap-<pid>-<n>`, `reclaimed/shared` | 1 | the same for a reclaimed grant (also at nice +10) |
| `memory-capped/cap-<pid>-<n>` | not written (the kernel's default) | one memory-capped tree of a launcher that places its trees for memory only, such as a build tool whose own CPU policy must not change; it gets no `cpu.max` either |

**Placement is on by default on Linux** wherever the host can place trees
under `runquota.slice`: a cgroup v2 hierarchy and a subtree systemd delegates
to you. Where it cannot (a container without systemd, a system service, or a
`runquota` started inside a cgroup with a limit, such as a `systemd-run
--scope -p MemoryMax=...`), the default placement is simply off, and nothing
is printed about it. Placing trees inside such a limited cgroup moves your
own processes into a child of it, so only a host file that sets
`cgroups = "on"`, or `RUNQUOTA_CGROUP_ROOT`, does that. A `--cap` is then not
enforced, and `run` says so: give the unit the limit itself (`systemd-run
--user -p CPUQuota=400% ... runquota run --width 4 -- ...`), or start it with
`-p Delegate=yes` **and** set `RUNQUOTA_CGROUP_ROOT` to your
`runquota.slice`; delegation alone is not enough there. A host file that
cannot be read leaves placement off. A host turns it
off, or on explicitly, in its host file, which every user's `runquota`
reads at each launch:

```toml
[enforcement]
cgroups = "off"
```

(`runquota config set enforcement.cgroups off`). A host file that sets
`cgroups = "on"` asks for placement, and a launch that cannot place then
says why in `runquota status` and with `--verbose`.
`RUNQUOTA_CGROUP_ROOT=off` turns it off for one user or shell, and
`RUNQUOTA_CGROUP_ROOT=<path>` turns it on under another root
([environment variables](/reference/environment_variables)).
The default root is `runquota.slice` below your own `user@<uid>.service`
cgroup, the subtree systemd delegates to you with the `cpu` controller.
`<name>` is the group name with every byte outside `[A-Za-z0-9_:@-]` written
as `%XX`. The command is created in its directory (`clone3` with
`CLONE_INTO_CGROUP`), so nothing it starts escapes and it never has to move
there; under `LD_PRELOAD` it is forked as usual and writes itself into its
directory before it runs. The last tree out of a directory removes it.
`runquota session set --priority` also changes the weight of the group's
directory when it exists. A launcher that itself runs inside a leased tree
leaves its command where the outer launcher put it.

**A limit you put around a build keeps its trees.** The default root sits
directly in your `user@<uid>.service`, beside the cgroup your shell runs in.
When the launcher runs under a cgroup with a limit of its own — for example a
build started with `systemd-run --user --scope -p MemoryMax=8G repro build` —
moving its trees to the default root would take them out from under that
limit. So with placement on, the launcher reads the limits on its own cgroup
and on each ancestor that the default root (or `RUNQUOTA_CGROUP_ROOT`) does
not share: a `memory.max`, `memory.high` or `memory.swap.max` other than
`max`, a `cpu.max` with a quota, or a `pids.max` below the task limit systemd
puts on every unit by default (15% of the kernel's process limit; a host that
lowers systemd's `DefaultTasksMax=` makes every unit look limited, which
costs one question to systemd per scope). The deepest limited one then holds the trees:
they are placed under `<that cgroup>/runquota`, so its limit and their own
caps both apply. For that the cgroup must be delegated: start the scope with
`-p Delegate=yes`. Only a service or a scope can be delegated (a slice
cannot); a plain cgroup a delegated unit created inside itself counts as
that unit's. The launcher looks for the `user.delegate` (or
`trusted.delegate`) extended attribute systemd writes on a delegated unit's
cgroup. Where it is missing (a user's own service manager may not write
it), the launcher asks the manager that owns the unit once, with a short
timeout (`systemctl --user show -p Delegate --value <unit>` for a unit of
your user manager, `systemctl show ...` for one of the system manager), and
records the answer, yes or no, in its own `user.runquota.delegated`
attribute, so later launches do not ask again. The first launch moves the
processes already in the scope into a `caller` sub-cgroup and enables the
controllers below the scope. Without delegation the trees are not placed: they run in
the scope, under its limit, at the fallback nice described below, and the
reason names the scope, its limit, systemd's answer and `-p Delegate=yes`.
None of this happens for a launcher that is not under a limited cgroup.
`runquota status` neither asks about delegation nor writes anything: it
reports a scope whose delegation no launch has asked about yet as not yet
determined. (It still runs `systemctl show -p Delegate -p OOMPolicy` for the
units above the cgroup root, to report them as described below.)

The one limited cgroup trees leave on purpose is an agent session's scope,
whose job is to bound the agent harness, not the builds it starts:
the harness names it in `RUNQUOTA_AGENT_SESSION_SCOPE`
([environment variables](/reference/environment_variables)). Only that exact
cgroup name counts; a scope that merely looks like an agent session's is a
limit like any other.

With placement off, nothing below admission changes except that a
reclaimed tree runs at nice +10, and `--cap` runs uncapped with a note on
stderr. Where placement is on but unavailable (another OS, no delegated
`cpu` controller, a process outside its user manager), nothing fails either:
a reclaimed tree runs at nice +10, a `low` group's tree at nice +5, others
unchanged. `runquota status` says which, one
line per mechanism, and `status --json` carries the same as `enforcement`:

```text
enforcement_os: linux placement=on cgroup_root=/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/runquota.slice
enforcement: priority enforced (cgroup v2 cpu.weight of .../group-<group> ...)
enforcement: reclaimed enforced (cgroup v2 cpu.weight 1 of .../reclaimed, and nice +10)
enforcement: width-cap enforced (cgroup v2 cpu.max of the tree's own leaf (runquota run --cap))
enforcement: memory-cap admission-only (admission (memory reservation)) gap: ...
memory_cap_unit: user@1000.service delegate=yes oom_policy=continue
```

With placement on, `memory_cap_unit` names the systemd unit that encloses
the cgroup root and its `Delegate=` and `OOMPolicy=`, read with `systemctl
show`. systemd applies a unit's `OOMPolicy=` to an out-of-memory kill
anywhere below it, so a unit without `Delegate=yes`, or with `OOMPolicy=stop`
or `kill`, could be stopped whole because one task passed its memory cap;
`runquota status` then adds a `memory_cap_unsafe:` line saying why. Where
the host file does not set `memoryCap`, a launch checks this itself and
caps in `advisory` mode instead of `kill` on such a host. It keeps the
answer for ten minutes as a `user.runquota.memory-cap-unit` attribute on
the unit's cgroup (or, where that cgroup cannot carry one, in a file in
the user's runtime directory), so a launch normally reads one attribute
and does not run `systemctl`. A root with no systemd unit above it, such
as one in a container without systemd, gets `advisory` too: nothing says
a kill there is safe. `runquota status` reports the host's mode, without
`RUNQUOTA_MEMORY_CAP`. A host file that sets `memoryCap = "kill"` is applied as
written, so on such a host set `memoryCap = "off"` or `"advisory"`, or keep
placement off, until the unit is repaired.

The record is the client's: it describes the host and user of the `runquota`
process that prints it, because the cgroups are the launcher's, not the
daemon's.

**On Windows** there are no cgroups; the equivalent is a process priority
class, forced on a whole tree by a Job Object limit. A reclaimed grant's tree
always runs at `BELOW_NORMAL_PRIORITY_CLASS` (the base, like nice +10). The
switchable layer holds each tree to the class of its group's priority — idle
for reclaimed, below-normal/normal/above-normal/high for
low/normal/high/urgent — when the host turns it on:

```toml
[enforcement]
job-priority = "on"
```

(`runquota config set enforcement.job-priority on`). `RUNQUOTA_JOB_PRIORITY=off`
turns it off for one user or shell and `=on` turns it on. Off by default, like
cgroup placement, until an overhead gate passes it. The idle, below-normal,
normal and above-normal classes (reclaimed, low, normal, high) all take with no
privilege; only the urgent tier's `HIGH_PRIORITY_CLASS` needs
`SeIncreaseBasePriorityPrivilege` enabled, which the Job Object path requires
and an ordinary launcher does not hold, so an urgent group's tree is held at
normal. Because of that `runquota status` reports priority as `degraded` on
Windows with the switch on, naming the urgent-tier gap, with
`enforcement_os: windows`.

**On macOS** there are no cgroups and no CPU cap. A launcher that keeps
`fork` and `execve` (so that preload libraries' fork handlers still run) can
put a tree under the *background policy* (`setpriority(PRIO_DARWIN_BG)`, what
`taskpolicy -b` does), which the scheduler honours and every process of the
tree inherits. Nothing between the default and background can be set that way,
and a plain `nice` did not change the CPU share of an exec'd tree in
measurement, so macOS has two levels: a reclaimed grant's tree and a `low`
group's tree run in the background, everything else is unchanged (`high` and
`urgent` do not rise above `normal`). The switch is off by default:

```toml
[enforcement]
qos = "on"
```

(`runquota config set enforcement.qos on`). `RUNQUOTA_QOS=off` turns it off for
one user or shell and `=on` turns it on. `runquota status` reports `priority`
as `degraded` and `reclaimed` as `enforced` with the switch on, and says what
is missing; with it off `priority` is `admission-only` and `reclaimed` is
`degraded` (its nice +10, which does not schedule an exec'd tree on macOS).

## Memory caps

Admission reserves memory for a command before it starts; a **memory cap**
stops a tree that grows far past what the command has used before, and kills
only that tree. `runquotad` computes each host lease's cap at the grant and
returns it with the grant; the launcher (`run`, `acquire -- CMD`,
`jobserver`) enforces it with the platform's own mechanism. The cap is:

| The command has | Cap |
|---|---|
| a corroborated peak *P* (below) | the factor × *P* (2 by default) but at least 1 GiB, or a declared size when that is larger, never above the machine's budget |
| only a declared size | that size or the free budget, whichever is larger, never above the budget |
| neither | the memory the budget had left when the lease was granted |

**No figure rests on a single run.** The daemon keeps, for each command, the
peaks of its last 8 runs that ran to their own end: succeeded, failed by
their exit status, crashed, or ran on past a warning. A run that was stopped
(killed for memory, refused an allocation at a cap, timed out) is not a peak
of the command and is not kept there. The command's **corroborated peak**
*P* is the second-largest of those peaks, and exists once there are three:
it takes two runs at a level to set it, so one outlier never does. With 8
peaks *P* is about the 88th percentile; with 3, the middle one.

**Only a successful run lowers a figure.** A run that fails or crashes may
have ended before its real work, so its peak is kept only when it is above
*P*: it can raise the figures and never lowers them. A run that was stopped
for another reason, such as a timeout, does not count among the last 8 runs.

- The cap is computed from *P*, as in the table. A command with fewer than
  three such runs has no learned cap.
- The memory admission reserves for the command, when the request supplies
  neither an estimate nor an expected peak, is 1.25 × *P*, recomputed after
  every run. It falls when the command's successful runs get smaller, and a command
  with no *P* is admitted at its request, as a new one is.
- One out-of-memory kill, or one kill at the memory free when the run
  started (below), is recorded and changes nothing: the host may have been
  short for reasons of its own. When two of the command's last 8 runs ended
  that way, admission reserves at least twice the larger of the killed
  peak and the memory the killed lease held, until enough successful runs
  have followed that the kills are no longer among the last 8.

The largest successful peak *M* is still recorded and shown by
`runquota expect-growth`; it no longer sets the cap. `runquota estimates
--json` shows each command's `corroborated_peak_bytes`, its `peak_window`
(oldest first) and its `recent_finishes`. A command learned before this
release keeps its admission figure until its next successful run, which recomputes it,
and has no learned cap until three runs are recorded.

A run that exceeds its cap is reported: the launcher prints what the cap
was, the peak, and both ways to say the growth is expected. A run that
exceeds a cap computed from the free budget is told it is not a regression.

**A run with no learned cap waits for room.** Its cap is the memory not
promised to other work when its lease is granted, so a lease granted into
almost no room would be killed at once. It is granted only once that much is
free: 1 GiB (a sixteenth of the budget on a machine under 16 GiB), or the
largest peak recorded for the command, a killed run's included.
`--expect-mem` replaces both: your figure decides alone. The queue reason
says `waiting for memory room`, names the figure, and names that way out in
the waiting command's words: `runquota run --expect-mem SIZE`, `runquota
jobserver --expect-mem SIZE`, or, for another launcher, to state the
expected peak with the request. A run that stated one is not told to. The wait for a recorded
peak ends: it is never more than the budget less what is reserved for other
classes, and after two `admission.max-wait` (4 minutes by default) the run
starts with the room there is, from that 1 GiB up. That room is then its
cap. Only time in which nothing but the room is missing counts, so a run that
waited an hour for CPU still waits for its room.

**A learned or declared cap warns; it does not kill.** One command id often
covers runs of different sizes, such as every provider compile on a host or
every `nix develop -c ...` in a repository, so a run can legitimately need
several times the peak recorded for it so far. In `kill` mode, a tree that
passes its learned or declared cap is therefore not stopped. It ends
normally, and the launcher prints `memory cap passed (warning)` with the same
details and remedies. The tree is killed only when it passes the memory that
was free when its lease was granted, which is memory promised to other work.
That figure is never below the cap. Such a kill is reported as
`stopped at the memory free when it started`, and names the cap it passed
first. A cap computed from the free budget, and a size given in
`RUNQUOTA_MEMORY_CAP`, still kill at the cap. This needs a daemon from this
release or later: an older daemon does not send the free-memory figure, so
the launcher kills only past the machine's whole budget.

**A command whose peak depends on state it does not name** gets no cap from
its history. An incremental tool is the case: `cargo build` with a kept
target directory peaks at about 25 MiB when everything is fresh and at well
over 1 GiB when it compiles, with the same command line, so a cap learned from
the fresh runs would kill the next one that compiles. Say so with
`runquota run --state-dependent-peak` (or, from the client library,
`withStateDependentPeak` on the request): such a command is capped as one with
no recorded peak, by the memory free when it starts or a declared size
when that is larger, however many runs are recorded. Its runs are still
recorded, and still raise *M*, which `runquota expect-growth` shows. Reprobuild marks its cargo actions
this way itself. `runquota leases --json` shows the mark on the lease
(`state_dependent_peak`).

The cap is **on by default on Linux and macOS**, and **off by default on
Windows**. When the host file does not choose a mode, each launch narrows
the default for safety:

- On Linux the cap needs [placement](#priority-below-admission), because it
  is a cgroup. Placement is on by default too, so the default cap is
  enforced wherever the host can place trees. Where placement is off (the
  host file or `RUNQUOTA_CGROUP_ROOT=off` turns it off, or the host cannot
  place), the default cap is off, and nothing is printed about it.
- A command id that `runquota run` or `runquota jobserver` derived from the
  program name (`run/<program>@<project>`, used when there is no
  `--stats-key`) is shared by every command with that program in the
  project, such as `make help` and `make all`. A cap learned from one would
  wrongly stop the other, so with a derived id the default cap is
  `advisory`: measured and reported, never killed. `runquota acquire --
  CMD` without `--stats-key` is treated the same way. Give `--stats-key`
  for a cap that kills.
- On Linux, where a kill below the enclosing systemd unit is unsafe (see
  `memory_cap_unsafe` above), the default cap is `advisory`.
- Otherwise it is `kill`.

A mode the host file names is applied as written. A host chooses the mode
in its host file:

```toml
[enforcement]
memoryCap = "kill"       # "advisory": measure and report, kill nothing; "off": no cap
memoryCapFactor = 2      # at least 1.5
```

(`runquota config set enforcement.memoryCap off`,
`runquota config set enforcement.memoryCapFactor 2.5`). For one run,
`RUNQUOTA_MEMORY_CAP` overrides it ([environment variables](/reference/environment_variables)):
`off` lifts the cap (the tree is still measured, so a successful run records
its new peak), `none` runs without the cap at all (nothing is measured, as
with `memoryCap = "off"`), a size such as `8G` is that run's cap, and
`advisory` or `kill` sets the mode.

On Linux, a placed run without the cap at all (`none` for the run, or
`memoryCap = "off"` in the host file) also gives up three things: an
out-of-memory kill ends only the process the kernel picks, not the whole
process tree, and the run is not reported as ended by it; a run whose command
ends before its children do, because it was killed for example, records only
the memory and CPU of what the command had already waited for; and, unless the
run has `--cap`, the lease of a lost launcher is held only until the command
itself ends, not until everything it started has ended.

**How each platform enforces it.** On **Linux** the tree gets a cgroup of its
own (with [placement](#priority-below-admission) on) whose `memory.max` is the
cap; the kernel kills the whole tree, and only it, when it passes the cap. On
**macOS** the launcher reads the tree's memory footprint every 100 ms and, in
`kill` mode, stops and kills the tree itself; a peak shorter than a reading
can pass unseen. On **Windows** the tree's Job Object carries a commit limit
at the cap and the launcher terminates the job when it reaches it; commit is
not resident memory, so the same cap is stricter there. Where a cap applies
in `kill` mode and the launcher could not put it in place (Linux without a
cgroup root, a tree outside its Job Object), it says so on stderr as the
command starts — `memory cap not enforced: <why>` — and the command runs
uncapped. An `advisory` cap asks for no enforcement, so the launcher prints
nothing about it, whether the host file, `RUNQUOTA_MEMORY_CAP=advisory` or
the narrowed default chose it.


## `runquota expect-growth`

```bash
runquota expect-growth <command-id> --to 8G   # its next caps are at least 8 GiB (never above the budget)
runquota expect-growth <command-id>            # print its cap figures; changes nothing
runquota expect-growth <command-id> --reset    # remove the declaration
```

The persistent form of `RUNQUOTA_MEMORY_CAP=<size>`: the daemon records the
declared size with the declaring user's uid and the time, and every launcher
that runs that command id is granted a cap of at least that size, clamped to
the machine's memory budget. A declaration only ever raises a cap: where the
cap would be larger without it (a command with no recorded peak gets the free
budget), the declaration changes nothing. Only the user who made a
declaration, or root, may replace or reset it. A daemon holds at most 4096
declarations, and a user other than root at most 256 of them, so one user
cannot use up the table for the others; a declaration past either limit is
refused with a message naming it (replacing your own declaration takes no new
place, and a reset frees one). `--json` prints the figures as
JSON. SIZE is a [size](#sizes); a
declaration below 1 MiB is refused. Exit status 1 when the daemon refuses or
cannot be reached, 2 on bad arguments.

## `runquota jobserver`

Run a command that speaks the GNU make jobserver protocol under one lease, and
serve it a jobserver whose tokens are the lease's slots. GNU make 4.4, cargo
and rustc, ninja 1.13 and GCC's `-flto=jobserver` ask the jobserver before
each job beyond their first, so their parallelism follows the lease without
any flag being rewritten.

```sh
runquota jobserver --width 4 -- cargo build --release   # at most 4 rustc at once
runquota jobserver -- make                               # make with no -j follows the jobserver
runquota jobserver --width 2:8 --mem 6GiB -- ninja -C build
```

**N slots serve N − 1 tokens.** A jobserver client holds one implicit token
for itself and takes a token only for each further job, so a 4-slot lease
puts 3 tokens in the jobserver and the command runs at most 4 jobs. The
jobserver is a named FIFO (`--jobserver-auth=fifo:PATH`, the GNU make 4.4
form) in a fresh private directory, removed when the command ends.

| Flag | Default | Notes |
|---|---|---|
| `--width N` / `--width MIN:PREF` | `1:` host CPUs, at most 8 | As for `run`. |
| `--mem SIZE` | 512 MiB per slot; inside a parent, the parent's reservation | The memory reserved on the lease, as a [size](#sizes). Tokens carry only CPU, so memory is reserved here. It is a reservation: a figure learned under the stats key raises it, explicit or not (after two memory kills that figure is twice the killed run's peak); state `--expect-mem` to decide yourself. The default is fitted to the width: a `MIN:PREF` range is admitted when the minimum's memory fits, and is granted no wider than the memory budget has room for at 512 MiB a slot, so `--width 1:32` on a host with 2 GiB to give runs at 4 slots rather than being refused. An explicit `--mem` is one total for the whole lease. |
| `--expect-mem SIZE` | none | As for `run`: the peak you expect the command to reach. A host lease is admitted at the larger of `--mem` and SIZE, whatever figure the daemon learned for the stats key. It is not sent for a sub-lease, whose memory the parent was already charged, nor to a daemon that predates it; `jobserver` says so on stderr. |
| `--stats-key KEY` | `run/<program>@<project>` | As for `run`. |
| `--verbose`, `-v` | off | Print the lease, the tokens served and returned, and any width flag removed. |

The command gets `MAKEFLAGS` and `CARGO_MAKEFLAGS` (the inherited `MAKEFLAGS`
words, minus any job count or jobserver, followed by
` -jN --jobserver-auth=fifo:PATH`), `RUNQUOTA_JOBSERVER_FIFO`,
`RUNQUOTA_JOBSERVER_TREE`, `RUNQUOTA_RUN_WIDTH` and `RUNQUOTA_RUN_STATS_KEY`.
`RUNQUOTA_JOBSERVER_TREE` lists the FIFO of every `jobserver` the command runs
under, a nested one included; on macOS it is how `jobserver` recognises what
the command left running once those processes have been re-parented (see
[the variable](/reference/environment_variables)). It is exported on Linux
too.

**An explicit width overrides a jobserver** in make and ninja: `make -j8` or
`ninja -j8` would run 8 jobs whatever the jobserver holds. For a command whose
program is `make`, `gmake` or `ninja`, `jobserver` removes `-j`, `-jN`,
`-j N`, `--jobs` and `--jobs=N` from the command line.

**Nesting.** `runquota acquire` and `runquota run` give the command they start
`RUNQUOTA_PARENT_LEASE`, naming their lease and the daemon run that granted
it (`<lease id>@<run id>`). A `runquota jobserver` started
with it takes a *sub-lease* of that parent: its slots come out of the
parent's grant and never from the host's budget, so a nested build cannot
wait on the host behind its own parent. The daemon fits the sub-lease's width
to what the parent's other sub-leases leave and queues it while not even the
minimum fits. A parent that is unknown, has ended, belongs to another user or
was granted by another run of the daemon (it was restarted since, or the value
names no run) makes `jobserver` fall back to an ordinary lease (and say so). A
daemon too old to grant sub-leases (protocol minor below 5) makes it exit 1
without running the command and name the upgrade, since an ordinary lease
would wait behind the parent's own reservation. A minimum wider
than the parent is lowered to the parent's grant when the parent named it in
`RUNQUOTA_PARENT_CPU_MILLI`, and refused when it did not. An explicit `--mem`
above the parent's memory is lowered to it, with a one-line notice, when the
parent named it in `RUNQUOTA_PARENT_MEMORY_BYTES`, and refused when it did
not. Inside a bridge, the
jobserver is the nesting mechanism: the command does not get
`RUNQUOTA_PARENT_LEASE`, a `runquota jobserver` started inside it joins the
existing jobserver and takes no lease of its own, as a recursive make does,
and a `runquota run` or `acquire` joins it as [`run`
describes](#inside-another-lease-or-a-jobserver-bridge). A sub-lease keeps its granted width for the command's
lifetime.

**The width moves while the command runs.** An ordinary (not nested) lease is
asked for as a range and declared resizable. When slots are free and nothing
waits for them, the daemon widens it, up to `PREF`, and `jobserver` puts the
extra tokens into the FIFO at once. When other work waits, the daemon narrows
it back towards the width it was first granted: `jobserver` keeps the tokens
the command hands back until it is down to the new width. No token is taken
from a running job and no process is signalled, so a narrowing completes only
as jobs finish; slots return to the host as each token comes back. A tool that
picks a returned token up again straight away competes with `jobserver` for
it, so narrowing a build that keeps every token busy can take longer than one
job. `jobserver` reports the width it holds to the daemon every 100 ms and
follows the answer. `MAKEFLAGS`' `-jN` and `RUNQUOTA_RUN_WIDTH` give the width
at start.

**Job control.** When `jobserver` is a job of its own (an interactive shell
started it, or a supervisor gave it a process group of its own), it runs the
command in a process group of its own and acts for it the way a shell acts for
a job: it hands the command the terminal when it has it, passes ^Z and
background reads on as a stopped job, and forwards SIGINT, SIGTERM, SIGHUP and
SIGQUIT to the command's group. Otherwise (inside a script or a `make`, or when
its session has a controlling terminal and its own group is already orphaned
when it starts, as when it leads a session of its own on a terminal,
`ssh -t host runquota jobserver -- ...`) the command
stays in `jobserver`'s group, where the terminal treats the two exactly as it
would treat the command alone.

**What the command leaves is ended** (SIGTERM, then SIGKILL after two seconds)
when it exits, since it would otherwise keep running after the lease is
released. With job control that is whatever is left in the command's group, and
a process meant to outlive the build leaves the group, as daemons do. Without
it, every process the command started that is still running in the same
session is ended; a process meant to outlive the build starts a session of its
own (`setsid`). So under `ssh -t host runquota jobserver -- bash -i`, a
background job of that shell that is still running when the shell exits is
ended. Then the lease is finished, with the command's CPU totals, and released,
which returns every slot to the host (or to the parent) whatever the tokens'
fate.

**Exit codes and the no-daemon case** are as for `run`. Linux and macOS only
for now.

### Build-wait pressure

`runquota pressure` prints, for the host, every session group that has
reported and every open session that has (with `--group G`, only the groups
named `G` and their sessions), the *some* and *full* averages over 10, 60 and 300 seconds and their
totals, the wall time the reports covered, and the waits of a second or more
by kind with how many were long. `--json` prints the daemon's answer as it
sent it; `runquota status --json` carries the same as `pressure`. An average
is held-up time per second of wall time, summed over the invocations of a
group or the host: 1.0 is one invocation held up all the time, or two held
up half of it. It exits 0 when the daemon answered, 1 when no daemon could be
reached or it predates pressure reports, 2 on bad arguments. See
[the daemon](/usage_guide/daemon#build-wait-pressure) for what is reported
and how it is clamped.

It also prints each **class**: the pressure its sessions reported and its
lease queue time as the daemon measured it. A pool that runs jobs in a
class (a CI runner pool, a VM pool) reports how long each job waited for a
slot through `runquota pressure report --class CLASS`, which it starts once
and keeps: it prints `ready <session>`, then reads one line per finished
wait, `class-queue <started-unix-millis> <length-millis>`, and answers
`reported <length>`, `skipped` (under a second) or `refused` (a line it
cannot read). The daemon trusts no wait longer than the reporting session
has existed, which is why it is one long-lived session and not one per job.

**Who holds memory without using it.** Without `--group`, on Linux, the answer
ends with one line per running lease, the largest unused memory first: what
it holds, what it uses now, its CPU time in the last ten minutes at most, its
age, and one word. `--json` carries the same as `lease_use`; a figure that
could not be read is `null`. The report ends no lease, and no grant depends on
it. The words, of which the first that holds is printed:

| Word | Means |
|---|---|
| `frozen` | The lease's cgroup is frozen. |
| `stopped` | Every process of it is stopped (SIGSTOP, Ctrl-Z). |
| `unknown` | A figure could not be read or is off, or it used almost no CPU time while work of it may run where the report does not look. |
| `not visible` | Under 128 MiB (without page cache) and under 1 % of one CPU for at least a minute. It may only wait for work done elsewhere, such as a systemd unit. |
| `idle` | More memory than that, and under 1 % of one CPU for at least five minutes, with all its processes in the cgroup of its lease. |
| `new` | Read for too short a time to say. |
| `working` | Anything else. |

**Ask the owner before you continue or end any of them.** A frozen or stopped
command may hold its lease on purpose. An idle one may wait for a GPU, the
network or a server.

`idle` is only said of a lease that has a cgroup of its own. Work can leave a
process tree or a cgroup, for example through a nested lease, a daemon or
`systemd-run --scope`. Where that is seen, the lease is `unknown`, or `working`
when the rest of it works, and `cpu_whole` is `false`. It is looked for once a
minute, so work that a systemd unit did in between can be missed.

The CPU time is the `lease-cpu` measurement, off by default: start the daemon
with `--measurement lease-cpu=on`. Without it the report still shows the
memory and the age. The age of a lease from before a daemon restart is not
known. A lease with a cgroup of its own is read there, any other
through its command's process tree. A lease of a client in a container that
has its own process ids is `unknown` unless it has such a cgroup. Of another
user's lease only its id and figures are shown.

## `runquota vm hold`

```text
runquota vm hold --name NAME --cpu-milli N --memory-bytes N [--machine ID]
                 (--pid PID [--vsock-cid CID] | --started-from-stdin)
                 [--restart-grace SECONDS -- PROBE [ARGS...]]
```

Holds a virtual machine's shape on the host daemon for as long as the VM
runs (Linux). A VM provider runs it *before* starting the VM: it registers
the VM (CPU = its vCPUs, memory = its RAM) in the session group
`RUNQUOTA_SESSION` names, waits like any lease until the host grants it, and
prints `granted <lease-id>`. The provider starts the VM and writes one line,
`<pid> [<vsock-cid>]` -- the VM's host process and the CID its guest daemon
will link from -- and the command prints `started`, detaches its standard
streams, waits for that process to exit (a pidfd: nothing polls), releases
the registration and exits 0. `--pid` gives the same on the command line for
a VM that already runs. Exit 1 when no daemon answers or it refuses, 2 on bad
arguments.

While the VM is registered the host holds its whole memory, and counts its
vCPUs at their full count until a RunQuota daemon in the guest links to the
host daemon over vsock (`runquotad --link-host` in the guest,
`--vm-link-vsock-port` on the host); then at what the guest's own leases
hold, so host builds use the vCPUs an idle VM leaves free and the guest gets
them back as soon as it takes a lease. Nothing is revoked: a running host
lease keeps its grant, and the host admits less until it ends.
`runquota status` prints a `virtual_machine` line per VM, with its charge and
`link=linked` or `link=unlinked`; an unlinked VM carries a `capability=` gap.
A report of the VM's process that the daemon refused, while it stands, adds
`unreported_process=PID` and `unreported_problem="..."` (in `status --json`,
`unreported_process` with `process_id` and `problem`). Only the VM's owner and
an administrator see it; the next accepted report clears it. A refused vsock
CID stands only for a moment: the command reports the process again without
a link, which is accepted.

A VM restarted in place runs on in a new process (an Incus VM does on a
guest reboot). With `--restart-grace SECONDS -- PROBE...`, when the watched
process exits the command runs the provider's `PROBE` (every 500 ms, each
run bounded to 10 s) for up to `SECONDS`: on exit 0 the probe prints
`<pid> [<vsock-cid>]` while the VM runs, `0` while it exists but does not
run, and nothing once it no longer exists. A new process is reported to the
daemon, which watches it from then on, and the registration is kept; nothing
printed, or the grace running out, releases it. A probe that fails is asked
again within the grace, but a probe that fails for the WHOLE grace releases
the registration although the VM may still run: choose `SECONDS` longer than
the VM's manager needs to start the VM (or to answer at all). Stdin ending
before a pid arrived asks the probe the same way, since the provider may
have started the VM and ended before reporting it; without a probe it
releases at once. A report of the VM's process that the daemon refuses, the
first or one after a restart, keeps the registration, at its full shape,
until that process has exited (the command watches it), and the command then
exits 1. The daemon's output names each VM a holder releases, with the last
process it reported (`runquotad: virtual machine NAME (lease N) released by
its holder; ...`).

A SIGTERM or SIGINT ends the command *without* releasing: the daemon then
keeps the reservation exactly as long as the VM process lives, because that
process is the lease's watched child -- across a restart of the daemon too,
through its lease file. Neither RunQuota nor this command ever
stops the VM.

## `runquota endpoint attest`

```text
runquota endpoint attest [--fd] -- COMMAND [ARG...]
```

For whatever creates a Linux **user namespace** (a sandbox, a container)
whose clients must reach the host daemon. Inside a user namespace that maps
neither the daemon's account nor its group, every account the namespace does
not map reads as the kernel's overflow id (65534 by default;
[user_namespaces(7)](https://man7.org/linux/man-pages/man7/user_namespaces.7.html)),
the endpoint's owner included, so a client's ordinary owner check refuses
the endpoint. Put the verb in front of the command that creates the
namespace, outside it:

```sh
runquota endpoint attest --fd -- unshare --user -- runquota run -- make
```

It checks the endpoint as a client would, sets
`RUNQUOTA_ENDPOINT_ATTESTED` (the socket's path and its `st_dev:st_ino`) and
executes COMMAND in its place, the way `systemd-socket-activate(1)` does.
With `--fd` it also opens the socket file itself (`O_PATH`, numbered 3 or
more) and leaves it open for COMMAND, adding `fd=<n>` to the variable. It
never passes on a descriptor of a directory. Every other descriptor and
variable reaches COMMAND unchanged, except a `RUNQUOTA_ENDPOINT_ATTESTED`
already set, which is replaced, or removed when the endpoint is refused.

- **A refused endpoint still runs COMMAND.** The verb writes one line,
  `runquota endpoint attest: not attesting <path>: <reason>; running the
  command without an attestation`, opens nothing, sets nothing, and runs
  COMMAND. Its clients then warn and run unleased, or refuse under
  `RUNQUOTA_STRICT`, as without the verb.
- **Exit status:** COMMAND's own; otherwise **127** when COMMAND is not
  found, **126** when it cannot run, **2** for a usage error (no `--` or no
  command).
- **Without `--fd`**, for a creator that cannot keep a descriptor open
  across its launch, the variable carries the path and the inode only.

A client inside the namespace accepts an endpoint its ordinary check
refused for the owner or the group only when all of these hold; anywhere
else the variable is ignored and the ordinary check decides:

- it runs in a user namespace other than the initial one (a namespace with
  no map written counts), and the namespace maps neither the configured
  owner nor the configured group;
- the variable is well formed and names this client's own endpoint, byte
  for byte;
- `/proc/self/fd` is procfs;
- the socket it can reach (the inherited descriptor, or the path opened
  without following links) is a socket with the endpoint's mode, owned by
  an owner and a group the namespace does not map, still linked, and has
  the attested `st_dev:st_ino`. The connect goes through that descriptor
  (`/proc/self/fd/<n>`), so the object checked is the object connected to.

With a descriptor, the path is never resolved, so a namespace that exposes
no socket path at all is served too. Under `--verbose` or
`RUNQUOTA_STRICT` a launcher says when it relied on an attestation:
`trusting <socket> by the attestation from outside this user namespace
(socket <dev>:<ino>, via inherited descriptor <n> | via path)`.

**After a daemon restart** the daemon has a new socket, so every client
attested before it is refused, with
`the RunQuota socket <path> was recreated after this sandbox was attested
(attested inode <i>, now <j> | now unlinked); relaunch the sandbox so its
launcher attests the new socket.` It keeps refusing (or, without
`RUNQUOTA_STRICT`, warning and running unleased) until the namespace is
created again under the verb. Schedule a daemon restart on a host with such
namespaces as a restart of them.

**Launchers pass the descriptor on.** `runquota run`, `acquire -- CMD` and
`jobserver` close every descriptor above 2 in the command they start except
the attested one: kept only when it is open, is a socket, was opened
`O_PATH` (as the verb opens it, so it can name the socket but neither accept
nor carry traffic), and has the attested `st_dev:st_ino`. Anything else,
including a listening or connected socket, is closed, and on a platform
without `O_PATH` nothing is kept.

**A private endpoint in such a namespace.** Under
`RUNQUOTA_ENDPOINT_SCOPE=private` the owner is the process's own uid. A
client whose own uid is unmapped (the overflow uid, in a namespace that does
not map it) does not trust an endpoint by an owner match, since every
account the namespace does not map reads as that uid; such an endpoint is
accepted only through an attestation.

## Resource profiles and sizing

These read the observation store, so they answer only on a host whose daemon
captures (`runquotad --measurement capture=on`); otherwise they say
`capture-off` and exit 4. Exit codes are those of `runquota stats`: 0 an
answer, 3 no run of the project in scope, 4 no instrument, 2 bad arguments.
Rows are your own unless you pass `--all-users`, and they come from this
host's current hardware profile unless you pass `--host-profile all`.

A session says which project it works for and through which entry point
(`build`, `test`, a CI job name) from `RUNQUOTA_PROJECT` and
`RUNQUOTA_ENTRY_POINT`, or from `--project` and `--entry-point` on
`runquota run`, `runquota acquire` and `runquota jobserver`. With
`RUNQUOTA_MEASUREMENT=sizing-data=on` the launching client also sends the
tree's memory over time (so a job's peak is the sum of its processes, not
its largest one), the bytes it read and wrote, and, for a build engine that
knows its graph, which earlier jobs each one waited for. That measurement is
off by default. On Linux the bytes include the descendants the root
waited for; on macOS they are the root process's own, because the kernel
keeps no reaped-children share for storage IO, so a tree whose root only
forks reads low there, and memory is resident size, which leaves out
pages the compressor holds (a floor under pressure). `runquota profile`,
`sizing` and `status`, in text and in `--json` (a `measurement` object, with
the same keys on every OS), and the header of the sizing export say which
applies: a `measurement:` line per quantity with its coverage (`full`,
`partial` or `none`) and its gap. The record describes the host the daemon
runs on, not the host that recorded stored rows.

```sh
runquota profile --project myproject
runquota sizing --project myproject --cpus 4,8,16 --quantile 0.99
runquota observations export --format sizing --project myproject > sizing.ndjson
node scripts/sizing-replay.mjs --cpus 4,8,16 sizing.ndjson
```

`profile` prints, per entry point, the quantile and maximum of each job's
peak memory, duration, mean CPU, granted width and write rate. `sizing`
replays every complete run of the project with N CPU tokens: a job becomes
ready when the jobs it declared it waited for have finished (or at its
recorded offset, shifted by how late the jobs that finished before it now
finish), starts when its width fits, runs longer when it ran wider than N
allows, and holds its recorded memory over time (or its peak throughout,
which overestimates and is said). For each N it prints the quantile over
runs of the peak concurrent memory, the maximum and the makespan, plus the
baseline: other processes' memory (foreign RSS) sampled while the runs ran.
Runs still open or with incomplete capture are left out and counted, and
every gap in the data (no memory profile, no recorded width or request time)
is named in a note. The host's `[machine] write_bytes_per_sec`, when the host
file sets it, is shown beside the replayed write rate; it is not enforced.

`observations export --format sizing` writes the records the replay reads as
NDJSON (redacted by `--redact default|strict|none`, default `default`, which
replaces command shapes, paths, and project and entry point names with
tokens; ids, times and figures are never redacted), and
`scripts/sizing-replay.mjs` replays them offline to the same figures.

Each answer is bounded, because the daemon computes it while it is also
admitting work: it reads at most the newest 1000 runs and 50,000 executions
in scope (and says `read_truncated` when there were more), takes at most 16
values of `--cpus`, and replays runs newest first within a fixed work budget
(roughly the executions of a run squared, per N); runs the budget does not
reach are counted under `over_budget` and named in a note. The offline
script has no budget, so replaying an export gives the figures of every run
it carries.

