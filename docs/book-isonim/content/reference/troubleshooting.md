---
title: Troubleshooting
order: 2
---
# Troubleshooting

RunQuota's failures are written to name the thing that is wrong and the command
that fixes it. This page is a map from the message you got to the page that
explains it.

## The daemon exits immediately with status 3

```text
runquota endpoint directory /run/runquota: does not exist. It is created by
the RunQuota install step, never by the daemon; provision it with: ...
```

The rendezvous directory is missing. The message carries the exact command,
with the daemon's uid already filled in. See
[Provisioning a host](/getting_started/provisioning).

Status 3 is also what you get when the directory exists but is not trustworthy.
Those refusals name which check failed:

| Refusal | What it means |
|---|---|
| `refusing a path owned by uid <n> with mode <m>; this process runs as uid <n>` | Somebody else owns the rendezvous point, and *a rendezvous point another user owns is a rendezvous point another user controls*. |
| `refusing a path in group gid <n> ...; group membership is what the kernel admits callers by` | The directory's group is not the one admission is decided by. |
| `refusing mode <m>; it is group- or world-writable, so another user can replace what lives there` | The mode is too permissive. |
| `mode <m> is not a directory` | Something else is sitting at that path. |

The checks run in order — type, owner, group, mode — and on **every daemon
start and every client attach**, not once at install time.

## `runquota stats` says nothing at all

Look at the exit code first.

- **Exit 4** — the instrument is not working. Either capture is off (usually a
  host whose [state directory was never provisioned](/getting_started/provisioning)),
  or no daemon answered, or the daemon refused. Run `runquota stats capture` to
  find out which.
- **Exit 3** — the instrument is fine and there is genuinely nothing matching:
  an unknown key, an empty store, or no rows inside the scope you asked for.
  Try `--all-users` and `--all-profiles`.

The distinction is the whole point: *a caller that treats them alike will
conclude from a broken instrument that the system is fast.*

## The daemon starts but capture is off

`runquota status` prints a `warning:` line, and `runquota status --json` and
`runquota leases --json` carry it in `warnings`, when the daemon was asked to
record and records nothing: it cannot use its store, or could not write the
host's identity. In `runquota leases --json`, `warnings` is
present only when there is a warning; `runquota status --json` always has the
list. Leases are granted all the same. A store that a newer release has migrated
is refused and left as it is: go back to that release, or put back the copy made
before the upgrade.

While the daemon still checks its store after a start, `runquota status` prints
an `observation_store:` line that says since when. That is no warning; recording
starts once the check is done.

Capture is on by default, so a daemon that is not recording says why in its
startup lines. The common reason:

```text
runquota host identity /var/lib/runquota/host-id: cannot persist -- the
host-wide state directory /var/lib/runquota does not exist ...
```

This is not a broken daemon — leases are being granted normally. Only the
recording is off. [Provision the state directory](/getting_started/provisioning)
and restart.

Other reasons, all reported the same way and all leaving admission untouched:
no SQLite library could be loaded (see `RUNQUOTA_SQLITE_LIBRARY`); the store's parent directory cannot be
created; the database is corrupt (it is **left untouched**, not repaired); the
schema version is unreadable; the schema is newer than this build understands
(again, the file is not modified); a table is missing; or WAL cannot be
enabled.

And two that are not a problem at all:

```text
runquota observation store: capture off (--measurement capture=off; it is on
by default); no observations are recorded and no store file is opened
runquota observation store: capture disabled by --no-write-stats; no
observations are recorded and no store file is opened
```

Both are the operator's choice; see
[the observation store](/usage_guide/observations#capture-is-on).

## The socket is owner-only and colleagues cannot connect

```text
(single-user mode: no group "runquota" on this host, so the endpoint is
owner-only -- directory 0700, socket 0600; create the group and restart to
serve every member of it)
```

The host has no `runquota` group. The daemon degraded rather than failing, and
is serving exactly one user. Create the group, add the users, restart. If the
group exists but is not name-resolvable on this host, set
`RUNQUOTA_ENDPOINT_GROUP` to its numeric gid — see
[Environment variables](/reference/environment_variables).

## A command runs but nothing is coordinated or recorded

There is no daemon, and RunQuota let the work through anyway. That is
[standalone mode](/getting_started/concepts#standalone-mode) and it is
deliberate. Set `RUNQUOTA_REPORT_STANDALONE=1` to have `runquota acquire` tell
you each time it happens. `runquota run` tells you when you passed `--width`,
`--cap`, `--mem` or `--expect-mem`, and always with `--verbose`.

## A launcher warns "cannot use the RunQuota daemon at ..."

The endpoint exists, the launcher could not get a session from it, and the
command ran without a lease. The line names the socket and the error:

| Error | What it means |
|---|---|
| `EACCES (Permission denied)` / `EPERM` | This process does not carry the group that may connect to the socket. The usual cause is a process started before its user was added to the `runquota` group: group membership is fixed when a login session starts. Start a new login session (or `newgrp runquota`) and run it again. |
| `ECONNREFUSED (Connection refused)` | A socket file is there and nothing listens on it: the daemon is stopped, or exited and left its socket behind. Start it (`runquota daemon start`, or the host service). |
| `trust check (...)` | The socket or its directory failed the ownership, group or mode checks; the text says which ([above](#the-daemon-exits-immediately-with-status-3)). When it adds that this process is in a user namespace, nothing is wrong with the socket: a sandbox setting of a systemd user unit (`PrivateTmp`, `ProtectHome`, `PrivateNetwork` and others) hides the daemon's account. [Attest the socket](/usage_guide/cli#runquota-endpoint-attest) from outside the namespace, or remove the setting where its isolation is not needed. |
| `Hello refused (...)` | A daemon answered and refused this client; the text is the daemon's. |

Set `RUNQUOTA_STRICT=1` to make the launcher refuse instead (exit 1, the
command is not started), for example in CI, where work outside the budget is
worse than work that does not start.

## `runquota <something>` printed the usage text and exited 2

The CLI did not recognise the invocation, a
[usage error](/usage_guide/cli#the-runquota-cli). The most common cause is a
missing `--json` — `sessions`, `leases`, `topology` and `observations` all
require it and have no text renderer.

## Nothing is granted, and the startup line says LEASE FILE REFUSED

The daemon found a lease file it cannot read: a format version newer than it
knows, or a record that fails its checks. Requests queue with a reason naming
the file, and `runquota status --json` shows `lease_file` with `state:
"refused"`, `found_version` and `reason`. Such a file may describe processes
that still hold capacity, so the daemon grants nothing rather than guess.
Start a `runquotad` that reads that version, or, once no process leased under
it is still running, remove the file: the next admission decision then
grants, without a restart. See [Running leases across a
restart](/usage_guide/daemon#running-leases-across-a-restart).

## Nothing is granted, and the startup line says LEASE FILE UNAVAILABLE

The daemon could not create its lease file (`<socket>.leases`), usually
because the file system holding the endpoint is full or read-only.
`runquota status --json` shows `lease_file` with `state: "unavailable"` and
the system's error as `reason`, and queued requests name it. Free the space
or fix the directory: the next admission decision creates the file and
grants, without a restart.

A directory that does not exist at all is not this case. The daemon then runs
without a lease file and grants (`state: "off"`, with a `reason` naming the
directory). On Windows that is `C:\ProgramData\runquota` on an unprovisioned
host; [Provisioning a host](/getting_started/provisioning#provisioning-by-hand)
creates it.

## Lease counts look wrong after a client crashed

`runquota status` reports `supervisor_lost_leases`. A client that vanishes has
its session torn down: leases it had not started are released at once, but a
lease whose child was already running becomes `supervisor_lost` and keeps its
reservation for as long as that child runs, because the child may still be
using the memory it was admitted for. The daemon releases it at the next
admission decision after the child is gone (any `RequestLease`,
`OfferCandidates` or `GrantNext`, so a client waiting in the queue is enough to
trigger it).

On Linux the lease also waits for what the child left running. When the client
gave the command a cgroup of its own (a `cap-…` directory: `--cap`, or the
memory cap that `runquota run` applies wherever it can place the tree), it
registers that cgroup with the daemon as the lease's witness, and the lost
lease is kept until the cgroup is empty. So a server or a background job that
outlives its shell stays accounted for, also across a daemon restart. In
`runquota leases --json`, `witness` says:

- `path`: the cgroup; its `cgroup.procs` lists what is still running;
- `waiting_for`, for a lost lease: `child`, `witness`, `unreadable_witness`
  (the cgroup is there and what it holds cannot be read, so the lease is kept
  until a cgroup above it is empty too), or `nothing` (it is released at the
  next admission decision);
- `problem`: why a cgroup the client named is not used. The daemon accepts
  only one that belongs to the client's user and holds the child, which must
  run as that user, and holds neither the client, nor the daemon, nor another
  lease's tree. A command that has already changed its user when it is
  reported (`sudo`, `runuser`) therefore has no witness. Nor has one whose
  user the daemon cannot tell from others: a daemon in a user namespace sees
  every user without a mapping as the same id. When `/proc` is mounted with
  `hidepid`, a daemon outside the group of its `gid=` option cannot read whose
  process the child is, and `problem` says so; add the daemon's account to
  that group.

A process that leaves the cgroup, for example into a systemd unit or scope of
its own, is not waited for: the cgroup is all the daemon looks at.

Without a witness only the child itself is watched: placement off or refused,
the memory cap mode off (`RUNQUOTA_MEMORY_CAP=none` or `memoryCap = "off"`)
without `--cap`, macOS, Windows, a client in another pid namespace, a sub-lease, and a client
or a daemon from before the witness, also when such a daemon ran in between.
This concerns lost clients only: a client that is still there ends its lease
when its command ends, whatever the command left behind.

To see what a lost lease is waiting for, run `runquota leases --json`: each
lease carries `child_process_id` and `child_start_stamp`, the identity the
daemon recorded when the lease started running. The lease is released when that
pid no longer exists **or now belongs to a different process** (a different
start stamp), so a recycled pid does not keep it alive, and its witness, if it
has one, is empty or gone.
`runquota observations --json` counts the releases as `lost_leases_reaped`. A
lost lease that stays while nothing is running under its `child_process_id`
or in its witness is a bug.

There is no time limit, because the work may still be running. To get the
capacity back, end the processes listed in the witness's `cgroup.procs`. When
that is not possible, or the witness is unreadable, root or the account the
daemon runs as can end the lease:

```
runquota leases release LEASE_ID --force
```

Look at the processes first: whatever still runs is no longer accounted for
afterwards. That is why the daemon asks for `--force` while the cgroup holds a
process or cannot be read, and for a child whose start stamp it never read
(`child_start_stamp` is 0), since that pid may belong to another process by
now. It refuses with and without `--force` while the lease's client is there,
and while a child with a known start stamp runs: end that process, and the
lease goes with it. The daemon logs every such request, with who asked and
the answer.

A lease whose `foreign_pid_namespace` is `true` came from a client in another
pid namespace, such as a build in a container reaching the host daemon
through a forwarded socket. The child pid such a client reports is its own
namespace's and means nothing on the host, so `child_process_id` is then the
process at the daemon's end of the connection: the forwarder for a socket an
Incus proxy device forwards (one process per device, living as long as the
container), or the client itself for a socket mounted into the container. A
lost lease of that kind is released when that process exits.

## The CPU of the command's cgroup could not be read

```text
runquota run: the CPU of the command's cgroup could not be read, so processes it did not wait for may be missing from the recorded figures: cannot open /sys/fs/cgroup/.../cpu.stat: Permission denied
```

The command ran normally. RunQuota compares the CPU its cgroup used with the
CPU of the processes it waited for, to notice processes it left behind, and
here it could not. The run is recorded `complete`, and for this run that means
**not judged**, not that nothing is missing: its peak memory and CPU may be too
low. An unreadable file does not show that something is missing, so the run is
not recorded `degraded` either. This line is the only place the reason is
kept, so keep the log if you size a lease from such a run. `runquota acquire`
and `runquota jobserver` print it too, under their own names. A `runquota run`
or `runquota acquire` that joined a `runquota jobserver` prints nothing of its
own: its command is in the jobserver's cgroup, so look for the jobserver's
line. A program that
starts commands through the RunQuota library, without these launchers, prints
nothing unless it does so itself.

## The published stats table says entries are stale

```text
published stats table: /run/runquota/stats-table slots=256 ... (publisher not running; entries are stale)
```

The daemon exited and deliberately left the file behind — a table whose
publisher has gone is stale, not invalid. Start the daemon again. Nothing
depends on the table being present: it is
[a cache and never a second source of truth](/getting_started/concepts#published-aggregate-table).

## The daemon says it is not publishing the stats table

```text
runquotad listening /tmp/rq/u/runquotad.sock; published stats table: not publishing (cannot allocate 69632 bytes for /tmp/rq/u/stats-table.tmp.4711.123456: No space left on device (errno 28); socket remains authoritative)
```

The table is a file beside the socket, and the daemon could not create it.
The text in parentheses names the step, the file and the system's error. `No
space left on device` and `Disk quota exceeded` mean the file system that
holds the endpoint directory is full, or the daemon's user is over quota on
it; a `/tmp` with per-user quotas is the usual place to meet the second.

A daemon whose log file is on that same file system cannot write this line
to it either, and the log is empty: run `df` and `quota` on the endpoint
directory when a daemon is serving with an empty log.

The daemon serves leases all the same, and clients ask over the socket for
the estimates they would have read from the table. To get the table back,
free room on that file system, or move the endpoint to one that has it, and
start the daemon again.
