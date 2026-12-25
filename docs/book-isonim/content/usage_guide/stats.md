---
title: Reading the history
order: 3
---
# Reading the history — `runquota stats`

Four verbs over everything RunQuota has recorded:

```text
runquota stats capture [--json]
runquota stats top     [KEY] [--limit N] [--all-users] [--all-profiles] [--json]
runquota stats export  [KEY] [--limit N] [--all-users] [--all-profiles] [--json]
runquota stats summary KEY   [--limit N] [--all-users] [--all-profiles] [--json]
```

Every one of them goes **over the socket**. (`--fleet`, at the end of this
chapter, asks the fleet hub instead.) `runquotad` is the only sanctioned
reader of the store, so these commands ask it rather than opening the database
— which is what gets you uid scoping and hardware qualification for free
instead of silently skipping both.

## Why four and not thirteen

The obvious design is a verb per question: rank, rows, spread, compare. The
trouble is that the next question is always the one that is not there, and the
usual answers — a filter grammar, a query language — are things a caller has to
be *taught*.

`export` sidesteps the category. It emits one JSON object per recorded
execution, carrying every column the schema holds, and stops. Ranking,
percentiles, before-and-after, bimodality and every question nobody has thought
of yet are `jq` expressions over that, written by somebody who already knows
`jq`. **RunQuota ships facts; you do the analysis.**

`capture` stays because whether this host is recording at all is the one thing
that is not general knowledge. `top` stays because it answers the most common
question in one step.

`summary` was added on 2026-12-08, by decision, and it is the one exception to
"you do the analysis". Three questions are asked of a key every time someone
works on it: what is its baseline, is it flaky, and when did it last pass.
Each was a `jq` program every caller wrote again from the column list. So
`summary KEY` answers all three, one line per hardware profile. It is computed
by the CLI from the same rows `export` returns, so the daemon still does no
analysis. Anything else is still `export` and `jq`.

## An empty result must never look like a healthy one

The query layer returns nothing when capture is off — and on a host whose state
directory was never provisioned, "which of my tests are slowest" answers
*nothing*, which reads exactly like "no slow tests".

So every verb reports a **status** naming which kind of nothing it is, and the
exit code separates the kinds:

| Exit | Statuses | Meaning |
|---|---|---|
| **0** | `ok` | Rows came back. |
| **3** | `no-data`, `unknown-key`, `no-rows-in-scope` | **The question has no answer.** Capture is on; there is simply nothing matching. |
| **4** | `capture-off`, `daemon-unreachable`, `denied` | **The instrument is not working.** |

Three and four are different on purpose. *A caller that treats them alike will
conclude from a broken instrument that the system is fast.*

## `stats capture`

Whether this host is recording, and why not if it is not.

```console
$ runquota stats capture
runquota stats capture
capture: ON   status: ok
daemon detail: {...}
```

Caveats, when they apply, are printed as `! ` lines. The one you will see on a
daemon started with `--measurement capture=off`, or on an unprovisioned host:

```text
! capture is OFF on this daemon: nothing has been recorded and nothing will be.
  This is NOT an empty result — it is an absent instrument. It was turned off
  ('runquotad --measurement capture=off' or --no-write-stats), or the store
  would not open; the daemon's startup report says which.
```

## `stats top`

The heaviest keys, in one step.

```sh
runquota stats top                     # every key
runquota stats top build.compile       # one key
runquota stats top --limit 50          # default is 20
```

Columns are `total`, `n`, `max` and `key`, with durations in milliseconds.

**Rankings are never pooled across hardware profiles.** The same command on a
laptop and on a 64-core builder is not the same measurement, and a CLI that
flattened them would undo that at the last possible moment. So the output is
grouped by hardware profile, each group a separate answer, and when there is
more than one you are told so.

A ranking is `total`, `count` and `max` only, and it **sums across capture
grades**. For anything else — percentiles, before-and-after, the grade of each
row — use `export` and `jq`. The command says so itself rather than letting you
read a ranking as more than it is.

## `stats export`

Every recorded column, one JSON object per execution.

```sh
runquota stats export | jq -s 'group_by(.command_stats_id) | map({key: .[0].command_stats_id, p95: (map(.duration_millis) | sort | .[(length*0.95)|floor])})'
```

**NDJSON on stdout, status on stderr.** A status line mixed into the stream
would break the `jq` pipe that is the entire point of the verb; an exit code
and a stderr line break nothing and are visible to both a human and a script.
Pass `--json` if you would rather have one self-describing document, rows and
metadata together, on stdout.

`--limit` defaults to **250** and is capped at **600** — a full row is about
1.6 KB on the current schema, and an answer has to fit into 1 MiB. 600 rows
fit only when they are short; with a git commit, a branch, a workspace id and
the memory figures in each row about 570 fit (calculated). An export that does not fit is refused with exit 4, and a smaller
`--limit` works. A larger value (or `0`, which on the wire means "no limit") is
refused with exit 2 and a message naming the 1–600 range, rather than silently
truncated. To reach further back than the newest 600 rows, export one `KEY` at
a time.

> The rows you get are the **newest** `--limit` rows and **there is no older
> page**: the protocol carries a row limit but no time cursor, so a deeper
> history needs a larger `--limit`, not a second call. The command tells you
> this when the limit binds.

## `stats summary`

One line per hardware profile for one stats key: how many runs, how long they
took, how much memory they used, how they ended, and when the key last passed
and last failed.

```sh
runquota stats summary build.compile
runquota stats summary build.compile --all-profiles --json
```

```text
profile 3f9c… — AMD EPYC 7543 — 64 logical cores — host 1a2b…: n 42 (40 complete, 39 timed) | p50 8120ms p90 9875ms max 11002ms | peak rss 1.4 GiB | ok 39, failed 2, oom_killed 1 | last pass 2026-12-08T09:12:44Z at 4c1d9e0a7b2f | last fail 2026-12-07T17:03:10Z oom_killed at 9e0f1a2b3c4d
```

| Figure | How it is computed |
|---|---|
| `n` | Rows read for this profile, how many of them are `complete` captures, and how many are `timed`: the runs the durations are over. |
| `p50`, `p90`, `max` | Nearest-rank percentiles of `duration_millis` over the **timed** rows: the command ended by itself, with any exit status, and nothing it started was seen to keep running. See [below](#which-runs-count-for-the-durations). A profile with no such row reports no durations, and says so. |
| `peak rss` | The largest `peak_rss_bytes` over every row. |
| `with page cache` | The largest `leaf_peak_bytes`: the peak of the run's own cgroup, which counts the files it read and wrote. Said only where a row has it. |
| `need` | The largest `need_bytes`, and `n`, the number of rows behind it: memory the run's processes could not give back. It is the largest of several readings. Only rows read to the end of the run count (`need_covers_run` 1); in the others the readings stopped earlier. Said only where it was measured. |
| ended | `ok` (exited 0), `failed` (exited non-zero), then each other `termination` by name: `signalled`, `timeout`, `oom_killed`, `cap_exceeded`, `refused`. |
| `last pass`, `last fail` | The newest row that exited 0, and the newest that did not, with its start time, how it ended and its run's `run_git_commit`. A `refused` row never ran, so it is never the last failure. |

`KEY` is required: a summary over every key would pool unrelated work. The
figures are over the newest `--limit` rows of the key (default and maximum
600, the `export` ceiling, which it reads through), and the answer says so when
that window binds. If that many rows are too large for one answer, it reads
fewer and says how many. Profiles are never pooled, exactly as in `top`. Statuses and
exit codes are those of the other verbs. `--json` carries the same figures:
`runs`, `complete_runs`, `timed_runs`, `duration_millis` (`p50`, `p90`, `max`, or `null`),
`peak_rss_bytes`, `leaf_peak_bytes`, `need_bytes`, `need_runs`, `ended`, and
`last_pass` / `last_fail` (each `null` or `started_at_unix_millis`,
`git_commit`, `termination`, `exit_status`), per profile, plus `limit` and
`rows_read`.

The two memory figures `leaf_peak_bytes` and `need_bytes` are for reading
only: no reservation and no memory cap is taken from them. `null` means not
measured, never zero. Both fall again when retention removes the rows that
held them. RunQuota's own launchers send these two figures only with
[`memory-need`](/usage_guide/observations) on, which is off by default, and
only for a run in a cgroup of its own (Linux).

### Which runs count for the durations

A duration is left out when the run was cut short or did not end with its
command:

- the command was signalled, timed out, was killed for memory (`oom_killed`,
  `cap_exceeded`) or was cancelled (`refused`);
- the command exited, but processes it had started kept running and using CPU
  (the second case below).

A run without a daemon is recorded `degraded` as well, but its duration
counts. It is the difference of two readings of the system clock, so a clock
that was set during the run changes it.

The rule is applied when the rows are read, so it also holds for rows recorded
by older versions. Those did not look for processes left behind: such a run
from then says `complete` and counts.

**Leftovers that use little CPU are not noticed**, nor are any where the
command had no cgroup of its own (macOS, Windows, or Linux without a usable
cgroup), its [memory cap mode was off](/usage_guide/cli#memory-caps), or [its CPU could not be read](/reference/troubleshooting#the-cpu-of-the-command-s-cgroup-could-not-be-read). Such a run still counts, with the time until its command ended.

A command that exits with a status because one of *its* children was killed
has exited: `sh -c` returning 143 counts, and is under `failed`.

### Why a successful run is `degraded`

A run is recorded `degraded` when RunQuota knows that its `peak_rss_bytes`
covers only part of the command's processes. That says nothing about how the
command ended. There are two such cases:

- **The command died of a signal.** Its child processes were then usually not
  waited for, and their memory is not in the figure.
- **Processes the command did not wait for used CPU** (Linux, where RunQuota
  places the command in a cgroup of its own). The command can have exited 0: a
  build that starts a compiler server or another background helper and does not
  wait for it. A `timeout` that fires can cause it too, with exit status 124: it
  signals every process of its group but waits only for its own child, so a
  process the child had started may be collected by another process. RunQuota
  sees that the cgroup used more CPU than the command and the processes it
  waited for, by more than 100 ms and more than 5%.

Two things follow for such a run:

- Its `peak_rss_bytes` is a **lower bound**. Do not size a lease from it.
- `stats summary` leaves its duration out of `p50`, `p90` and `max` (see
  above). A command that leaves a busy helper behind every time therefore
  shows no durations there. `stats export` has them.

To get complete rows, let the command wait for what it starts, or start a
long-lived helper before the run, outside it. Processes left behind that used
little CPU are not noticed, and the row then says `complete`.

## Scope

| Flag | Default | With the flag |
|---|---|---|
| `--all-users` | your own uid only | every uid on the host: rankings over every user's rows; rows and exports of another user only for a host administrator (root or the daemon's own account; on Windows LocalSystem, the daemon's account or an elevated administrator) |
| `--all-profiles` | this host's hardware profile only | every hardware profile |

The uid comes from **peer credentials on the socket**, not from anything the
client claims. The scope actually applied is printed in the header of every
answer, so a narrowed result never looks like a whole one.

## Across the fleet: `--fleet`

```text
runquota stats --fleet top     [KEY] [--host NAME]… [--hardware ID]
                               [--repository R] [--pool hosts|all]
                               [--limit N] [--json]
runquota stats --fleet export  [KEY] [--host NAME]… [--hardware ID]
                               [--repository R] [--limit N] [--json]
runquota stats --fleet summary KEY   [--host NAME]… [--hardware ID]
                               [--repository R] [--pool hosts|all]
                               [--limit N] [--json]
```

Hosts that ship to the fleet store (see "Shipping to the fleet store" in the
observations chapter) can be read together through the fleet hub. The same
three verbs answer over every host's shipped rows. **The answers are built by
the same code as the local ones**: the hub replies with the message the local
daemon would send for the same question, so `sample_count`, the durations,
the export rows and the summary lines mean exactly what they mean locally.

- **Per host and hardware, unless you say otherwise.** Two hosts on identical
  hardware are still two answers. `--pool hosts` combines the hosts that share
  a hardware identity, and `--pool all` gives one figure per key. A pooled
  answer is labelled `POOLED`, and its JSON lists the host and hardware ids it
  combined. Export rows are never combined.
- **Filters.** `--host` takes a fleet name and may be repeated. `--hardware`
  takes a hardware id, and `--repository` a repository's canonical remote
  (`github.com/org/repo`). `--all-users` and `--all-profiles` have no meaning
  here: every shipped row is readable fleet-wide, because it was shipped by
  consent.
- **`--limit` is 1 to 600.** The defaults are 20 for `top` and 250 for
  `export`, as locally.
- **Hosts are shown by their fleet names** beside their ids. The JSON carries
  them under `fleet.hosts`.
- **`capture` has no fleet form.** `runquota fleet status` says whether this
  host ships.

**Where the hub and your token are.** The hub is `[fleet] hub` in the host
file, or `$RUNQUOTA_FLEET_HUB`. It must be an `https://` URL; plain `http://`
is accepted only on a loopback address. Your reader token is the one line in
`$XDG_CONFIG_HOME/runquota/fleet-reader-token`, by default
`~/.config/runquota/fleet-reader-token`. The hub's operator issues it with
`runquota-hubd readers add NAME`. The file must be readable by you alone
(`chmod 600`). A host's shipping token is not a reader token, and the hub
refuses it.

The hub is reached with the system's `curl`, so `runquota` itself links no TLS
library. The token is given to `curl` on its standard input, never on its
command line.

**Statuses are the local ones.** `hub-unreachable` (exit 4) means that no hub
answered, that no token is configured, or that the hub's answer could not be
read. `denied` (exit 4) means that the hub refused your token. Neither is ever
an empty result.

**A busy hub refuses at once, and `runquota` asks again.** The hub answers a
few reads at a time, and at most two of any one reader's at once. A read beyond
that is not queued: the hub answers it at once with HTTP 503 `refused-busy` and
a `Retry-After`. `runquota stats --fleet` waits that long and asks again, for
up to 30 seconds, and then reports the hub as `hub-unreachable`. A busy hub
still accepts what hosts ship: reads never hold up ingest.
