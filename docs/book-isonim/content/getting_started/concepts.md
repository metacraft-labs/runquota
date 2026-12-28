---
title: Concepts
order: 1
---
# Concepts

The vocabulary RunQuota's flags, JSON output and error messages are written in.

## Lease

The unit of admission. A client asks for a lease before starting a piece of
work and releases it when the work is done. A request is answered with one of
three decisions:

| Decision | Meaning |
|---|---|
| **granted** | Start now. |
| **queued** | The budget cannot cover this yet; wait for a grant. |
| **denied** | This request cannot be admitted, with a reason. |

A lease then moves through **starting** → **running** → **finished**. The
running notification carries the child's process id and process-group id, so
the daemon knows what the lease is actually covering without ever touching
those processes itself.

A lease finishes with an **outcome**, and the outcomes are modelled so that
contradictory states cannot be expressed: *succeeded* carries no exit code,
*failed* carries a non-zero one, *crashed* carries a signal, *OOM-killed* and
*timed out* each carry the evidence for that claim, and there are also
*cancelled* and *launch-failed*. You cannot report "succeeded with a kill
signal".

## Session

A client registers a session — a name and a version — before it takes any
leases, and every lease is scoped to it. If a client vanishes, its session goes
with it and the daemon reclaims the leases it was holding. A lease whose child
was already running is held as `supervisor_lost` until that child is gone, and
on Linux until the command's own cgroup, where it has one, is empty
(`runquota status` counts these as `supervisor_lost_leases`), because an
orphaned child may still be using its reservation. That holds across a
daemon restart too: the daemon records every running lease in a lease file,
and the next daemon charges it the same way. Sessions are what make a
crashed build tool a recoverable event rather than a permanently leaked budget.

## Session group

Every session belongs to a **session group**: everything started under one
agent session, or one user's terminal. A launcher names the group by exporting
`RUNQUOTA_SESSION` (an agent session's handle, `<host>:<window>`), and every
RunQuota client below it sends that name when it registers its session. A
client that names no group joins its user's `interactive` group, with one
exception on Linux: in a systemd service (`systemd-run`, a timer) the group is
the unit's name, such as `nightly-build.service`, because a service does not
inherit the environment of whoever started it. `RUNQUOTA_SESSION_PRIORITY` and
`RUNQUOTA_SESSION_CACHE_TTL`, if set there, apply to that group. Some desktops
run their terminals inside a service: those terminals share its group, unless
you set `RUNQUOTA_SESSION`. `runquota run` over ssh that
finds no group says so in one line. A client from before groups existed is
always in `interactive`.

A group name, and the name a client registers its session under, must be
valid UTF-8 with no control characters: the tools of the session's owner and
of the host's administrators read the session name in `runquota sessions
--json` and the group name in `runquota status --json`. The daemon refuses to
register a session with any other name; for a group name the client library
refuses it before it sends it.

A group carries two attributes that its launcher sets and may change while it
runs:

| Attribute | Values | Default |
|---|---|---|
| `priority` | `urgent`, `high`, `normal`, `low` | `normal`, the `interactive` group included |
| `cache_deadline` | a UTC time, or none | none |

The cache deadline is when the session's provider prompt cache expires if it
keeps waiting. The launcher passes the starting values as
`RUNQUOTA_SESSION_PRIORITY` and `RUNQUOTA_SESSION_CACHE_TTL` (seconds); the
first session of a group creates it with them, and later sessions join it
without resetting what the launcher has changed since. `runquota session set`
changes them. A group belongs to the user whose connection created it (the uid
the kernel reports, never one a client declares): only that user can change
its attributes, and two users who use the same name have two groups. A group
is forgotten when its last session closes.

## Resource vector

What a lease asks for:

| Field | Meaning |
|---|---|
| `machineId` | Which configured machine's budget to draw from (default `local`). |
| `cpu` | Milli-CPU: `1000` is one core's worth. |
| `memory` | Bytes the work is expected to need. |
| `hardMemoryLimit` | Bytes it must not exceed. |
| `ioClass` | `normal`, `heavy` or `exclusive`. |
| `processCount` | How many processes the work will run. |
| `namedPools` | Demands on arbitrary operator-defined counters. |

## Quota and budget

The budget is **configured on the daemon, not requested by clients**. It is set
with `--cpu-milli`, `--memory-bytes` and `--io-slots`, and can be subdivided:

- `--machine ID=CPU_MILLI,MEMORY_BYTES[,IO_SLOTS[,CPU_SHARE_GROUP]]` declares a
  named capacity; a host can have several.
- `--cpu-share-group ID=CPU_MILLI` caps CPU across a set of machines that share
  it.
- `--pool NAME=UNITS` declares an arbitrary named counter — a licence seat, a
  GPU, a test fixture that only exists once.

The host file (`runquotad.toml`) states the same budget without flags, and a
flag overrides it. A named pool can also be declared by the clients that use
it, under the file; see
[Pools a build declares](/usage_guide/daemon#pools-a-build-declares).

`runquota topology --json` prints the configured shape.

## Admission control

Deciding grant/queue/deny against those budgets — plus **host memory
pressure**, which the daemon reads from the OS (`--memory-pressure-source
host`), from a fixed file for reproducible tests (`deterministic-file`), or not
at all (`unavailable`). Pressure is reported as *low*, *warning*, *critical* or
*unavailable*. `--memory-pressure-required` makes an unavailable reading a
refusal rather than something to shrug at.

The budget counts leases only, so memory used outside them (services, editor
and agent sessions, unleased compiles) is invisible to it. On Linux and macOS
the host source therefore also checks a **memory-heavy** request (at least
`--memory-pressure-heavy-bytes`, 512 MiB by default) against the memory the
host actually has free: it is granted only when that is at least the request
plus a floor (2 GiB by default), and less than 90% of memory is in use. See
[Memory-heavy requests](/usage_guide/daemon#memory-heavy-requests).

When several sessions want more than is free, the daemon tries the queued
requests in this order:

1. **Between users,** the user whose granted leases hold the smallest share of
   the host (the larger of its CPU and memory share) goes first. A user can
   borrow what nobody else wants; nothing granted is taken back. Between users
   with equal shares, the one with a starved request (step 2) goes first. When
   both have one, the request that arrived first goes first, otherwise the
   group that became busy first: a user's group attributes rank only that
   user's own requests.
2. **Within one user, the starvation bound.** A request that has waited longer
   than the bound (`admission.max-wait` in the host file, or
   `--admission-max-wait-millis`; default two minutes, below the shortest
   prompt-cache lifetime) goes before that user's other requests, and the
   capacity that frees up is held for it rather than handed to a request
   behind it. Group priority still counts among such requests:
   - The request that capacity is being held for keeps its place until it is
     granted or leaves the queue.
   - An `urgent` group goes first. After three `urgent` requests have been
     granted past an older one, the next grant goes to the oldest request
     that can be granted, so every fourth grant is the oldest's.
   - Each other level counts as 30 more minutes of waiting, and the longest
     wait goes first. So a `high` group goes before a `normal` one that has
     waited up to 30 minutes longer, and never before one that has waited
     more than that.
3. **Then** the group with the higher priority goes first, then the one whose
   cache deadline is earliest (a group with none goes after every group with
   one), then the group that became busy first. Inside one group, a request's
   own priority class and then its arrival decide. The `interactive` group is
   the exception: it pools unrelated sessions, so each of its requests takes
   its place from its own arrival, as if it were a group of its own.

This is first come first served, not an equal split: a build that arrived
first may take the whole machine, and the next one waits for the slots it
frees. A request that does not fit is passed over for one behind it that does
(backfill), unless it is held under the starvation bound. No lease is ever
revoked.

Steps 2 and 3 are the default **order**, `[starvation, priority,
cache-deadline, arrival]`, and the host file can change it
(`admission.order`, see [the host file](/usage_guide/daemon#the-host-file)).
The keys are applied in turn, each only where the ones before it tie:

| Key | Goes first |
|---|---|
| `starvation` | a request that has waited past the bound; freed capacity is held for it |
| `priority` | the group with the higher priority; among starved requests as step 2 says |
| `cache-deadline` | the group with the earliest cache deadline; none goes last |
| `fair-share` | the group that has used the least CPU recently |
| `arrival` | the group that became busy first; in `interactive`, the request that arrived first |

Every order ends with `arrival`, listed or not. Leaving `starvation` out
removes the bound. `fair-share` divides the host equally between busy groups:
a group's recent CPU is what its granted leases held, with each moment
counting half as much a minute later, plus what the leases it holds now will
add if they keep running, so the slots one release frees are spread between
groups rather than handed to one. `order = ["starvation", "fair-share",
"arrival"]` asks for equal shares between sessions.

While the bound is on and `starvation` comes first, as by default, a group's
cache deadline decides only between requests that have waited less than the
bound. Its priority decides there too, and among starved requests as step 2
says. A high priority does not move a request ahead of a starved one before it
has waited past the bound itself. Without `priority` in `admission.order`, a
user's starved requests go strictly oldest first; listed before `starvation`,
it decides first and the bound orders only requests of equal priority.

`admission.share-between-users = "none"` drops the division by usage in
step 1. Group priorities and cache deadlines still rank only their own
user's requests: each user's requests are ordered by the whole list, and the
next user served is the one whose next request goes first by `starvation`,
`fair-share` and `arrival` alone. With `fair-share` listed, busy groups then
converge on equal shares across users, so a user with more busy groups takes
more of the host. Use it only where users trust each other's load, such as a
CI host.

## Estimate

How much memory a piece of work is expected to peak at, keyed by an opaque
**stats key** the caller chooses (`--stats-key`). Three places the answer can
come from, same answer, very different cost:

1. the published aggregate table in shared memory — no syscall at all;
2. a query over the socket;
3. nothing supplied, in which case the daemon falls back to its own **learned**
   table, built from what it has recorded.

A client-supplied estimate is used **exactly as given**. RunQuota does not
clamp it, second-guess it, or check it against the learned table — the client
knows things about this particular run that no aggregate does. (Zero is a
legitimate estimate, which is why "supplied" is tracked separately from the
value.)

An **expected peak** is your statement of what this run will use
(`runquota run --expect-mem SIZE`). Without an estimate, the daemon admits
the request at the larger of its reservation and the expected peak, even
when it has learned a figure for the stats key: a key can be shared by
unlike runs, and you know this one. The memory cap still comes from the
key's history, not from the expected peak or the admission figure: it is
computed from the key's corroborated peak, the second-largest peak of its
recent runs once three agree, so a run that passes it is warned. The expected peak is never a
memory cap and never changes the learned table. When it disagrees with the
key's corroborated peak, the second-largest peak of its recent runs, by
half again under it or three times over it, `runquota run` says so in one
line before the command starts.

The learned memory figure itself needs **corroboration**: it is 1.25 × the
second-largest peak of the command's last 8 runs that ran to their own end,
and exists once three are recorded, so a single run, however large, never
sets it. It is recomputed after every run, and falls when successful runs
shrink. A run that fails, crashes or is stopped never lowers it: such a run
may have ended before its real work. It can raise it, because memory it used
was really needed.
One out-of-memory kill is recorded and changes nothing; a second among the
last 8 runs doubles the figure.

A stats key is a hint, so it never fails a lease request. A key longer than 64
bytes is cut before the character that its 64th byte would split. A byte that
is not UTF-8 becomes U+FFFD. One consequence: two keys that differ only past
their 64th byte, or only in such bytes, become the same key and share one
estimate. A key that an older daemon stored with such bytes keeps its row,
which `runquota estimates --json` shows with U+FFFD; a request with the same
bytes now reaches the repaired key, which is learned anew.

## Published aggregate table

A host-wide shared-memory segment the daemon publishes at
`<rendezvous dir>/stats-table`, group-readable and daemon-written. It exists so
a client can look up an estimate without a round trip.

On Windows the endpoint is a named pipe and has no directory, so the table goes
beside the path the pipe was derived from: a daemon started with
`--socket D:\rq\ep\d.sock` (or reached through `RUNQUOTA_SOCKET` set to that
path) publishes `D:\rq\ep\stats-table`. The host-wide default pipe, and any
pipe named outright as `\\.\pipe\...`, has no published table: estimates go
over the pipe instead, unless `RUNQUOTA_STATS_TABLE_PATH` names one for the
daemon and its clients alike. "Group-readable" there means the file's DACL
grants its group read, and write to nobody but its owner and the machine's
administrators.

It is **a cache and never a second source of truth**. The socket can answer
anything the table can, no behaviour exists only while an entry is resident,
and the daemon never reads it back as authority. That is what makes it safe to
drop, resize or skip — set `RUNQUOTA_STATS_TABLE=off` and everything still
works, a little slower.

## Standalone mode

If no daemon is reachable, **a missing daemon is not an error**. The work runs,
uncoordinated; the observation is buffered and dropped when the short-lived
client exits. RunQuota reports this only if you ask
(`RUNQUOTA_REPORT_STANDALONE`), because a tool that wrapped every command in
RunQuota and failed loudly on a host without a daemon would be a tool nobody
could adopt incrementally.

One case is always said: `runquota run` with `--width`, `--cap`, `--mem` or
`--expect-mem`. You asked for a limit, and without a daemon there is none, so
one line on standard error says that the command runs without a lease. It
still runs, with its own exit status.

A daemon that is *there but cannot be used* is a different case and is always
reported. When the endpoint exists and refuses the client (no permission on
the socket, nothing listening on it, a failed ownership or mode check, or a
daemon that refuses the client's handshake) the launcher prints one warning
line naming the endpoint, the error and the usual remedy, then runs the
command unleased. Set `RUNQUOTA_STRICT=1` to have every launcher refuse
instead, in both cases: no lease, no run, exit 1.

`runquota stats` is the exception: it distinguishes "the question has no
answer" (exit 3) from "the instrument is not working" (exit 4) precisely so a
daemonless host is never mistaken for a fast one. See
[Reading the history](/usage_guide/stats).
