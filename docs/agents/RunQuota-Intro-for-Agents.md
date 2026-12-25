# RunQuota for Experienced Developers & AI Agents

RunQuota is the host-wide lease authority that builds and tests run under. A
daemon, **`runquotad`**, grants CPU, memory and I/O leases. Every process it
admits can leave one row in a durable **observation store**: how long it ran,
how it ended and what it used. You query that history with
**`runquota stats`**.

**Read this before you measure a baseline.** "How long does this test take?",
"did it pass before my change?" and "how much memory does this build need?"
may already be answered by rows the host recorded. Querying takes seconds.
Re-measuring takes as long as the work itself, and gives you a sample of one.

## Grepable Keywords

**`runquotad`** (the daemon, and the only reader of the store), the
**observation store** (`observations.sqlite3` in the host state directory),
the **stats key** (`command_stats_id`, the key that groups rows),
**`runquota stats capture | top | export | summary`**, **`capture=on|off`** (the daemon's
`--measurement` switch), **host profile** (the hardware a row was measured
on), and **`termination`** (`exited` / `signalled` / `timeout` /
`oom_killed` / `cap_exceeded` / `refused`).

## Three Checks Before You Trust an Answer

1. **Is the host recording?** Run `runquota stats capture`. Capture is **on
   by default**, but an operator can turn it off
   (`runquotad --measurement capture=off`), a daemon older than that default
   runs with it off, and a daemon that cannot create its host state directory
   runs without a store. With capture off, nothing was recorded, and nothing
   will be. That is an absent instrument, not an empty history. Turning it
   back on is the host operator's decision, not yours.
2. **Can your shell reach the daemon?** The host daemon's socket
   (`/run/runquota/runquotad.sock` on Linux) admits only the `runquota` group.
   A login session started before your user joined that group gets
   `EACCES`. Every `runquota` command then reports the daemon as
   unreachable, and `runquota run` runs your command **without a lease**,
   printing a warning. Start a new login session, or run the query under
   `sg runquota -c '…'`.
3. **Read the status, not the row count.** Every `stats` verb prints a
   `status`, and its exit code separates the two kinds of "nothing":

   | Exit | Status | Meaning |
   |---|---|---|
   | 0 | `ok` | Rows came back. |
   | 3 | `no-data`, `unknown-key`, `no-rows-in-scope` | Capture works, and nothing matches. `no-rows-in-scope` means rows exist outside your scope (see `--all-users` / `--all-profiles` below). |
   | 4 | `capture-off`, `daemon-unreachable`, `denied` | **The instrument is not working.** Do not conclude anything about the work. |

   A caller that treats 3 and 4 alike will read a broken instrument as
   "nothing is slow".

## Non-Interactive Use

- `runquota VERB [SUB-VERB] --help` prints that verb's flags, exit statuses
  and output fields on stdout and exits 0, without contacting the daemon.
  An unknown verb or sub-verb exits **2** with the refusal on stderr (under
  `--json`, `{"error": ...}` on stdout), so the exit status of
  `runquota VERB --help` tells a script whether this build has the verb.
- `runquota stats export [KEY]` writes **NDJSON on stdout**, one object per
  execution, newest first. The status goes to **stderr**. Pipe it straight
  into `jq`.
- Add `--json` to get one self-describing document instead: the rows, the
  status, the scope applied and any caveats.
- `--limit N` defaults to 250 and is **refused above 600**, not clamped.
  An answer over 1 MiB is refused too, with **exit 4** and no rows, so
  `jq -s` then sees empty input; 500 rows normally fit. There is no older page. To reach further back, export one `KEY` at a time.
- Scope defaults to **your own uid on this host's hardware profile**.
  `--all-users` widens it to every user, and `--all-profiles` to every
  hardware profile. Every answer prints the scope it applied.
- Do not open the database file. `runquotad` is the only sanctioned reader,
  and the store's files are private to the daemon's account. A direct read
  would also skip the uid scoping and hardware qualification the daemon
  applies.

## What a Row Holds

One row per executed process. The columns you will use most:

| Column | Question it answers |
|---|---|
| `command_stats_id` | What ran: the stats key. |
| `started_at_unix_millis`, `duration_millis` | When it ran, and for how long. |
| `exit_status`, `termination` | How it ended. **The daemon records an OOM kill or a timeout as such**, so never infer one from an exit status. |
| `attempt`, `retry_of` | Whether this run retried an earlier one. Retries are linked, not merged. |
| `peak_rss_bytes`, `max_processes`, `major_page_faults` | How much memory it needed, how many processes it fanned out to, and whether it was thrashing. |
| `leaf_peak_bytes`, `need_bytes`, `need_covers_run` | The peak with page cache, and the memory the run could not give back (its largest reading; with `need_covers_run` 0 the readings stopped before the end). `null` when not measured, never zero; `runquota run` measures them only with `memory-need` on (off by default; Linux). |
| `leaf_swap_peak_bytes` | The swap the run's cgroup used at its peak. `null` when not measured, as above. |
| `stated_memory_bytes` | The size the caller stated for this run: the larger of `--mem` and `--expect-mem`. `null` when none was stated. |
| `capture_reason` | Why `capture_completeness` is not `complete`, when a reason is stated. |
| `cpu_user_millis`, `cpu_sys_millis` | CPU time, when the client that launched it reported totals. Otherwise `null`. |
| `capture_completeness` | `complete` / `sampled` / `degraded`: whether the memory and CPU figures cover the whole tree. It does not grade the duration. |
| `run_tool`, `run_git_commit`, `run_git_branch`, `run_workspace_id` | Which invocation, and which commit of which checkout, the row came from. |
| `cpu_model`, `logical_cores`, `ram_bytes`, `os`, … | The hardware it was measured on. |

`io_read_bytes` and `io_write_bytes` are in every row, but nothing writes
them yet, so they are always `null`.

**Stats keys.** Reprobuild keys each action by the recipe's stats key. The
CodeTracer test runner keys each test by its test id, and gives an id longer
than 64 bytes a stable hashed suffix. `runquota run` defaults to
`run/<program>@<checkout>`, or takes `--stats-key`. Keys must match exactly,
so run `runquota stats top` to list the keys the store holds.

**What a row does not hold:** a test's verdict as its runner saw it (pass,
fail, skip, xfail). That lives in a runner-owned extension table. The daemon
can return extension rows, but the CLI has no flag that asks for them yet. For a test, judge success from `termination` and
`exit_status`.

## Recipes

Each recipe assumes `KEY` is a stats key from `runquota stats top`:

```sh
# Is this host recording at all? (exit 4 => stop: the instrument is off or unreachable)
runquota stats capture

# The costliest keys on this hardware (total, count and max per key)
runquota stats top --limit 30

# Baseline, outcomes and last pass/fail of one key, one line per hardware
# profile (add --json for the same figures as one document)
runquota stats summary KEY

# The last 20 runs of one key: when, how long, how they ended, at which commit
runquota stats export KEY --limit 20 \
  | jq -c '{t: .started_at_unix_millis, ms: .duration_millis,
            end: .termination, exit: .exit_status, commit: .run_git_commit}'

# The same baseline by hand: runs whose command ended by itself, without the
# leased `degraded` ones, whose leftovers were still running
runquota stats export KEY --limit 500 | jq -s '
  map(select(.termination == "exited" and
      (.capture_completeness != "degraded" or .lease_id == null))
      | .duration_millis) | sort
  | {n: length, p50: .[length/2|floor], p90: .[length*0.9|floor], max: .[-1]}'

# Flakiness: outcomes per commit. Mixed outcomes on one commit point to a flake.
runquota stats export KEY --limit 500 | jq -s '
  group_by(.run_git_commit)
  | map({commit: .[0].run_git_commit,
         ok: map(select(.termination == "exited" and .exit_status == 0)) | length,
         failed: map(select(.termination != "exited" or .exit_status != 0)) | length})'

# Largest recorded peak, to diagnose an OOM or as a first guess for a lease.
# A LOWER BOUND: a run whose command ended before its child processes were
# waited for (killed, or a `timeout` that fired) recorded only part of its tree.
runquota stats export KEY | jq -s 'map(.peak_rss_bytes // empty) | max'
```

**What is running right now:**

| Command | Answer |
|---|---|
| `runquota status [--json]` | Counters, the budget and what is reserved, plus one line per session group. |
| `runquota leases --json` | Every live lease, with its label and stats key. |
| `runquota sessions --json` | The registered client sessions. |
| `runquota pressure [--json]` | How long builds are waiting for capacity. |

## When to Query Instead of Re-Measuring

- **Before establishing a baseline**, query the recorded rows for the key.
  Re-measure only when the result is exit 4, there are too few
  `timed` rows on this hardware profile, or the work changed in a way
  that makes old rows irrelevant. If you do re-measure, run the work under
  RunQuota so that your measurement becomes a row for the next agent too.
- **Before calling a failure new**, export the key and look for earlier
  failures at earlier commits.
- **Before calling a failure an OOM or a timeout**, read `termination`.
- **When you report a number**, name its key, the hardware profile, how
  many rows it covers and their `capture_completeness`. Never pool rows
  from different hardware profiles into one figure.

## Further Reading

- [The `runquota` CLI](../book-isonim/content/usage_guide/cli.md): every
  verb and flag.
- [Reading the history](../book-isonim/content/usage_guide/stats.md): the
  `stats` verbs in full.
- [The observation store](../book-isonim/content/usage_guide/observations.md):
  capture, measurement switches, retention and extension tables.
- [`database.md`](../database.md): the schema, for implementers.
