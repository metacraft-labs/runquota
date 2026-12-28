---
title: Running the daemon
order: 1
---
# Running the daemon

`runquotad` is the lease authority: **one per host, serving every user on it**.
Bounding load on a machine requires a single authority over that machine's
resources — per-user daemons would each admit work against their own view of a
budget they in fact share.

Before it will start, the host must be
[provisioned](/getting_started/provisioning).

## Starting it

```sh
runquotad                 # with the defaults
runquotad --cpu-milli 32000 --memory-bytes 68719476736
```

Under Nix, prefer the service: `services.runquotad.enable = true` on NixOS,
or the `runquotad` nix-darwin module on macOS. On Windows it runs as an SCM
service named `runquotad`.

`runquota daemon start [RUNQUOTAD_ARG...]` is the convenience path: it checks
whether a daemon is already answering, and only if not spawns a detached
`runquotad` with the flags you give it, then polls for readiness. Idempotent; the
budget it gets is the host file's (below) unless a flag overrides it, or the
defaults when there is none.

The daemon it starts **does not keep the caller's terminal or pipes**. Its
output goes to `--log-file`, by default the per-user
`%LOCALAPPDATA%\runquota\runquotad.log` on Windows and
`$XDG_STATE_HOME/runquota/runquotad.log` (else `~/.local/state/...`)
elsewhere, and the verb prints that path. So `runquota daemon start | tail`, a
`$(...)` or a CI step returns as soon as the daemon answers, instead of waiting
for it to exit. `runquotad --log-file PATH` does the same for a daemon you
start yourself.

## Configuring the budget

### The host file

One daemon serves the whole host, so its budget belongs to the host, not to
whichever shell started it. `runquotad` reads it at start from:

| OS | Path |
|---|---|
| Windows | `<Program Files>\runquota\etc\runquotad.toml` (Program Files from the system, never from an environment variable) |
| Linux, macOS | `/etc/runquota/runquotad.toml` |

```toml
schema = "runquota.host-config.v1"

[machine]
memory_bytes = 103_079_215_104   # 96 GiB
cpu_milli    = 16000

[pools]
compile = 8
fetch   = 2
```

Every key is optional; an absent one keeps the built-in default: **75% of
physical memory** and one core (`1000` milli-CPU) per logical processor. A
flag given on the command line overrides the file for that launch.

**Only an administrator may be able to change the file.** The file sets the
budget, the enforcement and the fleet hub of every daemon and client that
reads it, so a file another account could change is ignored: the built-in
defaults apply, and the reader says so in one line (`runquotad` on its
listening line at start and on every reload, `runquota config show`,
`runquota run`, the fleet commands). `runquota config set` refuses to write
into such a file. To use such a file again, REPLACE it: an administrator
writes a new file IN THE SAME FOLDER and renames it over the old one
(`runquota config set` writes this way). A file written elsewhere and moved
in keeps the rights it was given there. Changing the rights of the file that
is there is not enough: a program that opened it for writing before keeps
that access. On Windows a file an administrator makes there is, on client
editions, owned by that administrator's own account, and Program Files'
inherited CREATOR OWNER entry gives the account that made it full control;
neither is one of those below. `runquota config set` makes the file with
its own rights. A file made another way is given them by hand:

```bat
icacls <file> /reset
icacls <file> /setowner *S-1-5-32-544
icacls <file> /inheritance:r /grant:r *S-1-5-18:F *S-1-5-32-544:F *S-1-5-32-545:R
```

(`/reset` drops entries it brought from elsewhere; then owner
Administrators; full control for SYSTEM and Administrators, read for Users;
nothing inherited). Otherwise the file is ignored, and the line says
which account may change it. Administrators are root, or on Windows SYSTEM,
Administrators and TrustedInstaller. A file named on the reader's own
command line (`runquotad --host-config`, `runquota config --file`) may also
be its own account's: that account chose it, and gains nothing from a file
it could have written itself. Every other rule is the same. So a daemon
started as a CI account with its own `--host-config` reads a file that the
jobs of that account could change: they could already start that account's
daemon with any flags.

- **Linux and macOS.** The path is followed one name at a time, through
  every link, so the folder of each link and every folder of the final file
  are judged. The file must be a regular file owned by an administrator and
  not writable by its group or by others. Every folder and every link must
  be an administrator's, and no folder may be writable by its group or by
  others unless it is sticky and owned by root: that is the Nix store
  (`/nix/store`, `1775`), which a Nix-managed `/etc/runquota/runquotad.toml`
  links into. In a sticky folder nobody can replace an entry they do not
  own, and every entry on the path must be an administrator's.
- **Windows.** The file and every folder above it must each be owned by
  an administrator, none may be a junction or a symbolic link, and no DACL
  may grant another principal a right that changes it -- write, append,
  delete, change the DACL or the owner, add or delete an entry -- whether
  the grant applies to it or only to what is created below it. The drive
  root is not judged: on a stock installation it lets every user create a
  folder, but not replace or rename one an administrator made. The file is
  below Program Files, where only administrators may create anything, and
  not in the state folder `C:\ProgramData\runquota`, which a daemon's
  account must be able to write; a file left there by an earlier version is
  not read, and the daemon's listening line and `runquota config show` say
  so. The reader opens the file once, judges that open file, and reads it.
  The path is fixed: Program Files comes from the system, never from an
  environment variable, and an install into another folder does not move
  the file (it moves only the example). RunQuota on Windows is 64-bit only, so the daemon, the CLI and
  the MSI name the same Program Files folder.

**Upgrading on Windows from a version that read
`C:\ProgramData\runquota\runquotad.toml`.** That file is no longer read, and
it is not copied anywhere: after the upgrade the daemon runs on the built-in
defaults until an administrator puts the settings in
`<Program Files>\runquota\etc\runquotad.toml`. The daemon's listening line,
every reload, and `runquota config show` say so while the earlier file is
there.

A missing file at the host's own path is not refused: it is the empty file,
every key at its default. A file named with `runquotad --host-config PATH` must
exist: if it is missing, the daemon exits **2** with that path, and
`runquota config reload` is refused with that path and changes nothing, as for
a file that does not parse. It counts as named whenever the flag is given,
even with the host's own path. An empty file keeps every default.

An amount of memory (`memory_bytes`, `floor_bytes` and a class's
`memory-bytes`) is a number of bytes, or a [size](/usage_guide/cli#sizes) in
double quotes: `memory_bytes = "96GiB"`. A `runquotad` older than this
spelling refuses a file that uses it; a number is read by every version.

The admission order has a table of its own (see
[Admission control](/getting_started/concepts#admission-control)):

```toml
[admission]
order               = ["starvation", "fair-share", "arrival"]   # default: starvation, priority, cache-deadline, arrival
max-wait            = "90s"    # also "1500ms", "2m"; "0s" turns the bound off; default "120s"
share-between-users = "drf"    # or "none"; default "drf"
```

`order` takes the keys `starvation`, `priority`, `cache-deadline`,
`fair-share` and `arrival`. A key outside them, a key listed twice and an
empty list are refused like any other malformed line. `--admission-max-wait-millis`
overrides `max-wait` for that launch.

`small-jobs-pass = "on"` (default `"off"`) keeps a host busy while a large
request that has waited longer than `max-wait` collects its capacity. A request
behind it may then use capacity that would otherwise be kept for it, when it
is **small** (at most 4 CPUs and 8 GiB, no I/O slots, no pool) and **known to
be short**: the daemon remembers at least 3 successful runs of its stats key
that ended within 10 minutes, at that width or a narrower one and since the
last long one there, none of the key's last 16 runs took longer, whatever
their width or end, and none has been going for longer right now. A job that
states a time limit of at most 10 minutes (`runquota run --time-limit 10m --
CMD`), after which it is ended, is short the first time already. It gets its
minimum width. A request whose memory
grows with its width does not pass. Once the large request could start if only
the small jobs ended, no further one starts that it would have to wait for. So
small jobs delay it by at most about 10 minutes, unless one runs longer: that
can happen where one key stands for quick and for slow work, after 16 quick
runs. The record belongs to the stats key: give commands of
very different length keys of their own (`runquota run --stats-key`).

**Only while the disk is not the bottleneck.** No small job passes, whatever
its I/O class, unless the daemon has a reading of the host's I/O pressure and
it is below `io-pressure-low` (default 30). That needs the `io-pressure`
measurement, which is off by default: with it off, or unreadable, none
passes. `runquota status` says so under `admission_small_jobs_pass`: `on`, how
many such jobs are `running`, and in `disk_hold` why the disk stops them.

Four more keys turn on and tune **predictive admission**:

```toml
[admission]
predictive    = "off"   # "on": admit into the predicted tails of running leases
horizon       = "10s"   # how far ahead that CPU must be predicted free
pressure-high = "22"    # CPU pressure (percent) above which it, and widening, stop
pressure-low  = "14"    # ... and below which they resume
```

With `predictive = "on"`, a queued request whose minimum width does not fit
the granted widths can still be granted, at its minimum, when the running
leases' learned CPU curves say that much CPU will be free for the whole
horizon: a test run that saturated the host for a minute and now runs on one
core is predicted at one core, not at its grant. Such a grant is marked
**reclaimed**. Only launchers that run a reclaimed tree at a lower
scheduling weight ask for one (`runquota acquire -- COMMAND` and `runquota
run`, which start it at nice +10), memory, I/O slots and pools must still fit
exactly, and the curves exist only where the daemon captures observations
(`--measurement capture=on`) and the launching clients record CPU profiles
(`RUNQUOTA_MEASUREMENT=profiles=on`); without a curve a lease is predicted at
its granted width, so admission is unchanged. Measured CPU pressure corrects
the prediction: on Linux the *some* `avg10` of `/proc/pressure/cpu` (another
file of that format with `--cpu-pressure-file PATH`). Above `pressure-high`
no reclaimed grant is made and no resizable lease is widened, until it falls
below `pressure-low`; when the signal cannot be read, nothing is reclaimed
and widening is unaffected. `runquota status --json` reports all of it under
`admission_prediction`, where `last_reclaim_decision` gives the figures the
last request was judged by and, when the CPU was free but the request still
waits, what held it; `runquota leases --json` marks each reclaimed lease. The thresholds are percentages from 0 to 100, and `pressure-low` may
not be above `pressure-high`. The defaults aim to keep a host about 10% over
its processors: measured on a 32-CPU Linux host, *some* `avg10` read about
10 to 16 with 1.1 runnable threads per logical CPU and 21 to 25 with 1.3, so
the gate closes at about 1.3 and opens again below what 1.1 reads. On
Windows (the `\System\Processor Queue Length` counter) and macOS (the 1-minute
load average less the logical CPUs) the waiting threads per logical CPU are
scaled by 70, so the same defaults close at about 1.3 and stay open at 1.1.

The same gate holds back ordinary grants too, whether or not `predictive`
is on, because a host whose processors are already queued for gains nothing
from more leases. A used processor is used whoever uses it: pressure from
RunQuota's own leases (more threads than the widths they declared, or
oversubscription) closes the gate as outside work does. While the gate is
closed, a request that fits the budget is granted only while what RunQuota's
running leases hold is below `pressure-floor` (milli-CPU; by default a
quarter of the CPU budget, at least one slot), so outside work cannot shut
leased work out; above the floor its new grants wait too. A floor of the
whole CPU budget turns this off. Above the floor a request
waits, `runquota leases --json` says `waiting on CPU pressure`, and an
immediate request (`RequestLease`, the C
`rq_lease_request`) is refused with that reason. None waits for ever: each
held request counts from when the gate first held it in its current closure,
and one that has waited `pressure-max-hold` (default `10s`, one window of
`avg10`) is granted at its minimum, at most `pressure-hold-grants` per
interval for the whole host (by default one per eight CPU slots of the
budget, at least 2) and the first in admission order, so under pressure that
never lifts that many leases per interval still reach every waiter. The
lease row marks such a grant
(`gate_timer_grant`). Every grant under a closed gate is at the request's
minimum width. What a class is granted within its reservation is not held,
what it borrows beyond it is, and with no pressure reading nothing is held.
`admission_prediction` reports the floor, the bound, the grants per interval
(`pressure_hold_grants`), the requests the gate
held in the last pass (`gate_held`, `gate_held_leases`), how long the oldest
of them has waited, and how many the timer granted:

```toml
[admission]
pressure-floor = "4000"      # milli-CPU
pressure-max-hold = "10s"
pressure-hold-grants = "4"
```

A `runquotad` older than `pressure-hold-grants` refuses the file (it predates unknown-key
skipping): it does not start, and a reload is refused. Upgrade the
daemon before setting it.

The floor and the timer delay grants under pressure but never bound them,
and *some* `avg10` stops rising long before a host stops getting busier. So
one more limit sits above both: the **host-load ceiling**. While the host's
one-minute load is above `load-limit` (default `1.5`) times its online
logical processors, no new host lease is granted at all: not within the
pressure floor, not on the timer, not within a class's reservation, not
reclaimed, and no lease is widened. Sub-leases are still granted, since
their CPU is their parent's. A request it holds waits as any held request
does, with its `max-wait` and its place in the order unchanged, and its
diagnostic is `waiting on host load (<load1> > <limit>)`; an immediate
request is refused with that reason. There is no hysteresis: the one-minute
load is already an average, so grants resume as soon as it is at or below
the limit. The load is the first field of `/proc/loadavg` on Linux and of
`getloadavg(3)` on macOS. Windows has no load average, so the daemon keeps
one the way the Unix kernels do: the `\System\Processor Queue Length`
counter plus the busy logical processors (`\Processor(_Total)\% Processor
Time` x processors / 100), averaged with a 60-second time constant. A load
that cannot be read applies no ceiling. A host whose ordinary load sits
higher sets its own limit, and `"off"` removes the ceiling:

```toml
[admission]
load-limit = "3"             # x the logical processors, or "off"
```

`admission_prediction.load_limit` in `runquota status --json` reports where
the load is read, whether it could be, the last reading, the processors, the
limit and the load it stands for, whether the last pass held anything for
it, which requests it held, and how many passes it has held. A `runquotad`
older than `load-limit` refuses the file (it predates unknown-key
skipping), and so does a client:
clients read `[enforcement]` from the same file, and one that refuses it goes
on without cgroup placement. While a host still runs older clients, leave the
key out of the file and start the daemon with `--load-limit 3` (or
`--load-limit off`). The flag wins over the key, also after a reload. The
limit in force is `limit_x` in the status above; `runquota config show`
prints only what the file says. A `runquotad` older than the flag does not
start with it, so take it out before you go back to one.


A second gate watches the disk. CPU pressure says runnable threads wait for
a processor; I/O pressure says tasks wait for storage, and only the second
says that more CPU-bound work fits while more disk-bound work does not. The
I/O gate reads, on Linux, the *some* `avg10` of `/proc/pressure/io` (the
share of time at least one task waited on I/O, which work running beside it
does not hide); on macOS the requests
in flight on the busiest block-storage driver, 25 points per request; and
on Windows the busiest `\PhysicalDisk(*)` instance's `% Idle Time` (busy =
100 − idle). It
closes above `io-pressure-high` (default 60) and opens below
`io-pressure-low` (default 30). While it is closed, a request whose I/O
class is `io-heavy` or `exclusive-io` waits (`waiting on I/O pressure`),
and every other request is admitted as before, so idle processors keep
filling with work that does not need the disk. It has no floor, and it
shares `pressure-max-hold` and `pressure-hold-grants` with the CPU gate:
one timer per request, whichever gate held it, and at most
`pressure-hold-grants` requests let through per interval host-wide, by
either gate. Reading the signal is the `io-pressure` measurement, off by
default: start the daemon with `--measurement io-pressure=on` to use the
gate. `runquota status --json` reports it under `io_pressure`.

A request's I/O class is `normal` unless something says otherwise. A
client can declare one (`runquota run --io-class io-heavy`,
`runquota acquire --io-class ...`, or the C ABI with `RQ_IO_CLASS_DECLARED` OR-ed into `ioClass`), and a declared
`io-heavy` or `exclusive-io` class is also charged I/O slots (one, or all
of them). The daemon also learns the class from each command's finishes:
one whose I/O rate is above `io-heavy-rate` (default `64MiB/s`) is learned
`io-heavy`, and so is one whose tasks spend more than half their active
time (block-I/O wait plus CPU time) waiting on the disk. The rate comes
from the I/O totals every finish carries; the wait, and an I/O shape over
the run, come from the launcher's I/O series, the `io-series` measurement
(`RUNQUOTA_MEASUREMENT=io-series=on`, off by default), and the wait only
where the kernel counts it (`sysctl kernel.task_delayacct=1` on Linux).
Each figure is the 90th percentile of the command's last 16 runs, so a
command is learned `io-heavy` once at least two of its last ten were. A
learned class is applied to a request that arrives as `normal` and that
declares no class, and it is judged by the I/O gate only, never charged
an I/O slot. `runquota leases --json` shows each lease's effective
`io_class` and whether it was learned (`io_class_learned`), and
`runquota estimates --json` what each command has taught the daemon.

```toml
[admission]
io-pressure-high = "60"
io-pressure-low = "30"
io-heavy-rate = "64MiB/s"
```

A `runquotad` older than this table refuses the file (it predates unknown-key
skipping): it does not start, and a reload is refused with
the budget in force unchanged. Upgrade the daemon before adding the
table.

A third gate watches memory stalls, on Linux. A host can have plenty of
memory free and still stall on it (reclaim, thrashing, swap), and new work
only adds to that. The memory-pressure gate reads the *full* `avg10` of
`/proc/pressure/memory`: the share of time in which every task was stalled
on memory at once. It closes as soon as that rises above
`memory-pressure-high` (default 40), also moments after it opened, and
opens when it falls below `memory-pressure-low` (default 15), but only once
it has been closed for `memory-pressure-min-hold` (default 30 s). While it
is closed, no new top-level request is granted, whatever its size and
whether or not its class holds a reservation (`waiting on memory pressure
(full 80% > 40%)`); a sub-lease of a running lease is never held, and
releases go on. The queue keeps its order: once the gate has been closed
for `memory-pressure-max-hold` (default 300 s), the oldest waiting request
is granted if everything else admits it (`waiting on memory pressure (next
request in NNs)` until then), one per such window. A request that host
memory or a queued benchmark passes over is not the oldest for this: it
could not be granted, and the next one would wait behind it. For
`memory-pressure-min-hold` after it opens, it grants one new request per
`memory-pressure-open-step` (default 10 s), since the effect of new work
shows only seconds later (`waiting on memory pressure (opened NNs ago: one
grant per 10s)`). The starvation bound is unchanged beside it. Reading the
signal is the `memory-pressure` measurement, off by default: start the
daemon with `--measurement memory-pressure=on`; on macOS and Windows the
daemon refuses it (their memory signals are not PSI). Where the file is
absent or unreadable (an older kernel, PSI off at boot, a container that
hides it) the gate holds nothing and says so once in the log.
`runquota status` prints a `memory_pressure_gate:` line for it (`open`,
`closed` or `unavailable`) after the host memory line, and `runquota
status --json` a `memory_pressure_gate` member: `available`, `full_avg10`,
`closed`, `since_unix_millis`, `high`, `low`, or `null` when it is not
measured. `memory-pressure-high` must be at least 10 above
`memory-pressure-low`.

```toml
[admission]
memory-pressure-high = "40"
memory-pressure-low = "15"
memory-pressure-min-hold = "30s"
memory-pressure-max-hold = "300s"
memory-pressure-open-step = "10s"
```

A client that knows its own plan better than the curve does can say so. A
resizable lease's holder may declare the width it plans to use, phase by
phase, and that plan replaces the learned curve for the rest of its run (a
reclaimed lease stays at its charge). It may also give width back itself by
lowering its target: its charge falls as its workers finish, and the daemon
never narrows the lease below the lowered target or its grant, whichever is
lower (growing again is a request, and what it gains is lent). A holder that names a width at or above
its current target caps the width the daemon widens it to. `runquota leases
--json` shows each lease's `floor_milli` and declared `plan`.

**Classes, reservations and the oversubscription target.** A launcher
puts its sessions in a *class* by exporting `RUNQUOTA_CLASS` (for example
`ci`), and the host file can reserve capacity for a class and let CPU
grants overlap the budget:

```toml
[admission]
oversubscription = "0.1"     # CPU grants may sum to the budget x 1.1; default "0"

[reservation.ci]
cpu-milli    = 8000          # reserved CPU; absent: none
memory-bytes = 34359738368   # reserved memory; absent: none
lend         = true          # idle reserved CPU may be lent (default true)
```

Work outside a class is never granted a class's reserved memory, and
reserved memory is never lent. A class's idle reserved CPU is lent to other
work when `lend = true`; as soon as the class asks, its idle reservation is
held for it, and every CPU a finishing lease frees, up to the reservation,
goes to the class first. Running leases are never revoked. Each admission
pass serves the requests that fit their class's reservation before the
admission order runs, so a class gets its reserved capacity whatever else is
queued; beyond its reservation a class borrows like any other work, only
from capacity no other class's reservation protects. Lent CPU comes back
only as the borrowers' leases finish, so a class that must have its cores
the moment it asks should set `lend = false`. The admission order's
starvation bound still holds for other work, over the capacity the
reservations leave it. The reservations
together must fit the budget itself (the target does not make room for
them): a file that breaks this does not start the daemon, and a reload of
it is refused. The budget is the `local` machine's after the flags: a
`--machine local=CPU_MILLI,MEMORY_BYTES` flag sets both of its figures, and
the file's `[machine]` keys then size nothing. `oversubscription` is a fraction from `"0"` to `"1"`; memory
is never oversubscribed. `runquota status` shows each class's reservation,
what it holds and borrows, and what is held for it; `runquota pressure`
shows each class's queue time (see [Build-wait pressure](#build-wait-pressure)).

**Who may claim a class: its socket.** Every `[reservation.<class>]` table
gets its own daemon socket, `class-<class>.sock` beside the daemon's endpoint
(`/run/runquota/class-ci.sock` on a provisioned Linux host,
`/var/run/runquota/class-ci.sock` on macOS, the pipe
`\\.\pipe\runquota\class-ci` on Windows, and beside `--socket` or
`RUNQUOTA_SOCKET` when one is given). A client whose `RUNQUOTA_CLASS` names
the class connects there, and the operating system's access check on that
socket is what decides whether it may claim the class: `connect(2)` on a Unix
socket needs write permission on it. The table says who that is:

```toml
[reservation.ci]
cpu-milli    = 8000
socket-owner = "runquota"   # user name or decimal uid; default: the daemon's user
socket-group = "ci"         # group name or decimal gid; default: the daemon's primary group
socket-mode  = "0660"       # "0600" | "0660" | "0666"; default "0600"
```

- The default, `"0600"`, lets only the daemon's own account (and root) claim
  the class, so a host that declares a reservation and nothing else has
  capacity no other user can claim. `"0660"` lets the members of
  `socket-group` claim it, and `"0666"` every local user who can reach the
  rendezvous. No other mode is accepted: read and execute bits decide
  nothing for a socket.
- The socket is in the rendezvous directory, so a claimant must also be able
  to reach the daemon at all (on a provisioned Linux host, be in the
  `runquota` group). A class socket narrows who may claim; it never widens who
  reaches the daemon.
- The daemon's account must be able to apply what is declared: a daemon
  that is not root can give the socket only a group it is a member of, and
  cannot give it away to another owner. A start whose class socket cannot be
  created as declared fails (exit 2, naming the class, the socket and what is
  missing, for example that the daemon's account is not in group `ci`), and
  such a reload is refused with everything in force unchanged.
  The Nix modules give their own account that membership for every class
  whose `socketGroup` names a group (a decimal gid joins nothing): the NixOS
  module through `extraGroups`, unless socket activation applies the group,
  and the nix-darwin module as one of the group's `members`. nix-darwin
  writes the members only of a group listed in `users.knownGroups`, so such
  a group must be declared there with a gid, or the evaluation fails naming
  it. A daemon already running gains a group it newly joined when it next
  starts.
- The socket is created with exactly the declared owner, group and mode; it
  never appears at its path with a wider mode or another group, even for an
  instant.
- A table added on reload gets its socket, a table dropped loses it, and
  changed keys are applied to the existing socket. A connection accepted
  before the reload keeps its class: a reload revokes nothing.
- A class with no table has no socket and cannot be claimed. A table with
  only socket keys is a class with no reservation, claimable through its
  socket.
- On Windows the keys are `allowed-users` and `allowed-groups` (names or
  SIDs), the principals the class pipe's access list allows besides `SYSTEM`,
  Administrators and the daemon's account. A file read on Windows refuses the
  Linux and macOS keys and the reverse, naming the platform.
- `runquota config set reservation.ci.socket-group ci`,
  `reservation.ci.socket-mode 0660` and `reservation.ci.socket-owner runquota`
  write them (on Windows `reservation.ci.allowed-groups "CI Runners"`, with
  commas between several), and `unset` removes one. A mode outside the three,
  an unknown user or group, or the other platform's key is refused before
  anything is written.

On the class's socket a session gets the class whether or not it names it.
A session there that names *another* class is refused, and so is one that
would join an existing group of another class, or of no class. On the shared
socket a session that names a class is refused, with an error naming the
class's socket (or saying the host declares no such class), and so is one
that would join a group that has a class; everything else on the shared
socket is unchanged. The client never falls back from a class socket that
refuses it to the shared one: it stops with an error naming the socket and
the class, and a launcher (`runquota run`, `acquire`, `jobserver`) does not
run the command unleased instead. That holds for every way of failing to
reach the class -- an invalid class name, a socket nobody listens on, a
daemon that does not answer, and no daemon at all -- since the work asked for
a reservation. When the class's socket does not exist the
client asks the shared socket, and the daemon answers that the host declares
no such class: declare `[reservation.<class>]`, or unset `RUNQUOTA_CLASS`.
A daemon older than class sockets (protocol minor 12) keeps its earlier
behaviour, where any client may name any class. `runquota pressure report
--class C` reports into `C` from `C`'s socket. The per-user daemon (below)
gives every declared class a socket that only its user can reach and ignores
the socket keys: its directory is the user's alone.

The reader accepts exactly this shape: an optional `schema` string; the
tables `[machine]`, `[pools]`, `[admission]`, `[reservation.<class>]`,
`[memory]`, `[enforcement]`, `[benchmark]` and `[fleet]`, each with only its own keys
and each value in the form its key documents (an integer may put `_`
between digits, a string is plain double-quoted without escapes, an array
fits on one line); and `#` comments. Anything else
is refused with the file and line, and the daemon exits **2** without starting,
because a budget file that was half-read would look configured when it is not.
A missing file at the host's own path is not an error; a missing file that
`--host-config` names is (see above). The daemon never creates the file or its
directory. The installers create the directory and seed a file whose keys are
all commented out (see [provisioning](/getting_started/provisioning)).

A daemon that reprobuild starts for you reads the same file and **behaves
exactly as the service would**: reprobuild passes it no CPU, memory or pool
flag, so nothing it starts is pinned, and `runquota config set` reaches it.
The one exception is `REPROBUILD_RUNQUOTA_MEMORY_BYTES`, an explicit
per-invocation override that reprobuild passes as `--memory-bytes` and warns
about every time: it pins the memory budget for that daemon's life. (Until
2026-10-01 reprobuild also passed `--cpu-milli` = its own build parallelism
× 1000 and `--pool` flags; see *Pools a build declares* below for where the
pools went.)

On Windows the daemon reprobuild starts binds the same host-wide pipe as the
service and outlives the build, so `runquota config reload` from any shell
reaches it. On an unprovisioned Linux or macOS host reprobuild starts a daemon
private to one build, on a socket of its own (exported to the build as
`RUNQUOTA_SOCKET`), and stops it when the build ends; a change to the file is
in force from the next build.

#### Shipping to the fleet store: `[fleet]`

```toml
[fleet]
hub                = "https://runquota-hub.example.com"
token-file         = "/run/secrets/runquota-fleet/token"
hub-ca-file        = "/etc/runquota/fleet-hub-ca.pem"  # the hub's CA, the only one trusted
share-owners       = ["github-runner", "ci-*"]   # account names, uids or globs
agent-owners       = ["agent"]                   # accounts coding agents run under
defer-while-leased = false                       # true on benchmark hosts
```

The table's presence turns shipping on: from then the daemon journals this
host's observation rows for export (see [Shipping to the fleet
store](/usage_guide/observations#shipping-to-the-fleet-store)). Removing it
stops the journal; entries already in it stay until exported or until the
table returns. `share-owners` and `agent-owners` are arrays of account names,
decimal uids, or globs over names (`*` and `?` only); their rows ship.
Absent, nobody's do. `hub` must be an `https://` URL, or an `http://` one on
a loopback address (`127.0.0.1`, `[::1]`, `localhost`: a hub on this host, behind a
local TLS terminator or under test), never plain HTTP across a network.
`token-file` and `hub-ca-file` are absolute paths. All three are the
shipper's: the daemon contacts no hub and reads neither file, but a typo is
refused when the host file is read rather than at the first ship. The
shipper trusts only the certificate authority in `hub-ca-file`, never the
system's, so it refuses an `https://` hub without one. `defer-while-leased`
is `true` or `false` (default `false`): while any lease is held the daemon
defers exports, for at most a day, after which it exports anyway and counts
it. A reload re-reads the table; there is no `runquota config set` spelling
for it. Under Nix the module's `fleet` option set (`enable`, `hub`,
`tokenFile`, `hubCaFile`, `shareOwners`, `agentOwners`, `deferWhileLeased`)
renders it.

**The shipper** is `runquota fleet ship`, a short-lived process a timer
starts every five minutes; it is not part of the daemon. The NixOS and
nix-darwin modules define that timer wherever `fleet` is enabled
(`services.runquotad.fleetShip.enable`, with `fleetShip.cpuAffinity` on
NixOS to keep it on a benchmark host's housekeeping CPUs): a systemd timer
with up to a minute of jitter, at `nice 19` and idle I/O, and a launchd
job under `taskpolicy -b`. On Windows the package installs
`runquota-fleet-ship-task.ps1`, which an administrator runs once to
register the equivalent scheduled task (as `SYSTEM`, the service's
account, at below-normal priority, running the `runquota.exe` installed
beside the service's binary; `-Remove` deletes it). The shipper sends
with `curl`, which the Nix modules put first on its `PATH`. Against an
`https` hub it trusts only `hub-ca-file`, and on macOS it refuses Apple's
`/usr/bin/curl`, which also trusts the system keychain. The shipper
reads the hub and its backoff from the daemon, sends what the journal
holds, and records a failure and the next attempt (five minutes, doubling
to an hour) for its next run; `--now` ignores that wait, and
`--backfill-since YYYY-MM-DD` first journals this host's history since
that day.

### Memory-heavy requests

The memory budget counts leases only. Memory used outside them (long-lived
services, agent sessions, compiles started without a lease) is invisible to
it, so a lease that fits the budget can still exhaust the host. On Linux and
macOS, with the default `--memory-pressure-source host`, a request whose
memory is at least `--memory-pressure-heavy-bytes` (512 MiB) is therefore
granted only when both hold, judged from one reading of the host per
admission pass:

1. **It fits.** The host's available memory is at least the request's memory
   plus `floor_bytes`. On Linux, available memory is `MemAvailable` from
   [`/proc/meminfo`](https://man7.org/linux/man-pages/man5/proc_meminfo.5.html),
   plus, on a ZFS host, what the ARC can give back, which the kernel does not
   count: the smaller of `size` minus `c_min` and the ARC's evictable buffers
   (`mru_evictable_data`, `mru_evictable_metadata`, `mfu_evictable_data`,
   `mfu_evictable_metadata` of `/proc/spl/kstat/zfs/arcstats`; a figure the
   module does not print counts as nothing). On macOS it is what `vm_stat`
   prints as `Pages free`, `File-backed pages` and `Pages purgeable` (from
   `host_statistics64(HOST_VM_INFO64)`; speculative pages are counted once,
   among the file-backed ones) times the kernel's page size: what the
   kernel can hand out without compressing or swapping.
2. **The host is not under pressure.** The share of memory in use (total minus
   available) is below `warning`. At or above it the level is *warning*, and
   above `critical` it is *critical*. Either level holds memory-heavy
   requests; the two differ only in what status and metrics report.

**Memory a new lease has reserved but not yet used counts as taken.** The
host's available memory still counts the part of a running lease's
reservation that its processes have not used yet. So rule 1 judges against the
available memory less, for every lease granted in the last 20 minutes, its
reserved memory minus what its process tree uses now (never less than zero).
Without this, two 12 GiB grants made a few minutes apart, before the first
build has grown, would both fit the same free memory.

- After 20 minutes the unused part no longer counts. A reservation covers a
  command's peak, and most commands stay below it most of the time: counted
  for every lease, a busy host would grant nothing more. *The limit of this:*
  a build that first needs its memory after 20 minutes, in a late link step
  for example, finds it taken if other jobs were granted meanwhile.
  The same holds for a command that starts its process late.
- A command that waits for a service unit (`systemd-run --wait`) counts whole
  for its 20 minutes: its work runs in the unit, where the daemon does not see
  what it uses. A lease held for such a unit can therefore keep other
  memory-heavy jobs waiting longer than needed, for at most that time.
- A lease's current use is read only from its own tree.
  - On Linux, when the tree is in a RunQuota placement leaf (a `cap-…` or
    `shared` cgroup below `runquota.slice/group-<name>` or
    `runquota.slice/reclaimed`), it is the leaf's `memory.current`. Each tree
    has a `cap-…` leaf of its own, unless its memory cap mode is off
    (`RUNQUOTA_MEMORY_CAP=none`, or `memoryCap = "off"` in the host file) and
    the leaf lies inside the systemd unit the run was started in. A
    `shared` leaf, which those trees and older launchers use, holds several,
    so the leases in it are judged together; when one of them is older than
    20 minutes, no more counts than the younger ones' own processes leave
    unused. Processes of the tree that run outside the leaf, for example in
    a `systemd-run --scope`, are added with their `VmRSS`.
  - Otherwise, on Linux, it is the sum of `VmRSS` over the child and its
    descendants
    ([proc_pid_status(5)](https://man7.org/linux/man-pages/man5/proc_pid_status.5.html)).
    The launcher's own cgroup is never read: it also holds work outside the
    lease.
  - On macOS it is the tree's resident memory.
- A lease that has not reported its process yet has used nothing.
- Leases of an earlier daemon run are not counted after a restart.
- Memory used outside leases, such as an agent session, is counted once,
  through the available memory.
- These figures are read only in a pass that reads the host for a
  memory-heavy grant.
- Shared pages and page cache can make a tree look larger than it is, so the
  rule errs towards granting.
- The reason names the deduction (`less 11.00 GiB reserved but not yet used
  by 1 lease`). Status `memory_pressure` reports `untouched_reserved_bytes`
  and `untouched_leases` from the last reading.

```toml
[memory]
floor_bytes = 2147483648   # memory that must stay available after the grant; default 2 GiB, 0 allowed
warning     = "90"         # percent of memory in use from which the level is warning; default "90"
critical    = "95"         # ... and above which it is critical; default "95"
```

`warning` may not be above `critical` (an absent one is its default). There
are no flags for these keys; `runquota config set memory.floor_bytes 4GiB`,
`memory.warning 85` and `memory.critical 97` write them, one at a time, and
a reload puts them in force; to raise `warning` above the current
`critical`, raise `critical` first. To make the rule never hold a request
while keeping its readings in status, set `floor_bytes = 0`, `warning =
"100"` and `critical = "100"`; to turn it off entirely, start the daemon with
`--memory-pressure-source unavailable`.

> **Linux behaviour changed.** Before this rule, no Linux daemon had a memory
> pressure source: a memory-heavy request was admitted on its reservation
> alone, whatever the host's state. A Linux host whose memory is mostly in
> use outside RunQuota now holds memory-heavy requests it used to grant, with
> the reason below; the figures say which rule held them.

A held request waits with the reason `waiting on host memory` and the
figures it was judged by (available, request, floor, the share in use and the
level), and is reconsidered at the daemon's next admission pass: when a
lease is offered, finished or released, or a waiting client asks for its
grant. It keeps its place in the queue order. Before the grants of each
pass, memory is set aside for queued memory-heavy requests that are starved
(`admission.max-wait`) and that the budget would grant, taken in admission
order: each only while the requests set aside so far, its own included, plus
one floor for all of them, is at most the available memory plus its curing
memory, and only when releasing that memory would bring the level below
warning. Curing memory is what leases give back that were already granted
when the request became starved, are still held, and have not yet cured for
a full `admission.max-wait`: a lease cures for at most one max-wait from the
first pass that sets memory aside on its strength (when the fit or the
level, counting the requests already set aside, would not allow the request
without that lease's memory), however many requests wait on it, so light work
is held behind it for at most that long (such a lease may itself be waiting
for light work, as `make` under a lease waits for its jobs). A lease younger
than 20 minutes gives back its reservation, an older one what its processes
use. A lighter request is held by
set-asides for at most one `admission.max-wait` in all, from the first pass
that held it, whichever leases and requests they were for; after that it is
judged against the reading alone, so leases granted while a set-aside stands
cannot chain the hold. The level test for a set-aside takes the requests
already set aside in the pass off the available memory, and a request is set
aside only if the level is then below warning with its curing memory
released. A request set aside is judged, when the pass reaches it, against
the requests set aside before it only, never those after it. Set-asides
bound how long light work is held; they promise the heavy request nothing
more: once its curing memory has cured, it waits like any other request, and
RunQuota does not guarantee it a grant while lighter work keeps arriving.
Every grant in that pass,
lighter requests included, is judged against what is left, so lighter
requests cannot keep taking the memory it waits for, and their reason names
the leases they wait behind. A request held by memory used outside RunQuota,
by leases granted after it starved, or by a level no release could lower,
sets nothing aside.
Grants within a class reservation are not held by a set-aside, and a request
that could enter only by predictive admission sets nothing aside. A
memory-heavy request whose memory plus the floor is more than the host's
total memory (the latest reading's, so it follows a resized VM) can never
fit, and is refused when it is offered, or while it waits once a reading
shows the total has shrunk below it, like a request larger than the budget;
both count as `budget` among the refusal reasons of `runquota status --json`.

The cost is one read of `/proc/meminfo` (and of `arcstats` on a ZFS host),
or one `host_statistics64` call, per admission pass in which the budget would
grant a memory-heavy request; lighter requests, and requests still waiting
for the budget, read nothing (unless memory is set aside in that pass, when
they are judged against the reading already taken). Within one pass the
reading is taken once, and the memory of every lease the pass already
granted is taken off it before the next request is judged, because none of
those commands has started yet.

`runquota status` shows `memory_pressure_available: true` and, under
`memory_pressure`, the source (`linux-proc-meminfo` or
`macos-host-statistics`), the floor and levels in force, how many readings
have been taken, and the last one (`last_sample`: total, available and the
kernel's own figure, the ZFS share, the share in use and its level); before
the first memory-heavy decision the level is `notSampled`. With
`--metrics-textfile`, the textfile carries the last reading as
`runquota_host_memory_available_bytes`, `runquota_host_memory_total_bytes`,
`runquota_host_memory_pressure_level` (0 low, 1 warning, 2 critical) and
`runquota_host_memory_sample_timestamp_seconds`, so an old reading can be
told from a current one. On Windows the host source stays the
`GlobalMemoryStatusEx` load reading, without the fit rule; the
`deterministic-file` and `unavailable` sources apply no fit rule.

A `runquotad` older than this table refuses the file (it predates unknown-key
skipping).

### Unknown keys and tables

A key or table this `runquotad` does not know is **named and skipped**, and
everything else in the file applies. It is named once, with its file and
line:

- on the daemon's listening line at start (`HOST FILE KEYS SKIPPED: ...`),
  and in its log on every reload;
- by `runquota status`, one `warning:` line each, and in `status --json` as
  `host_config_skipped` (a list of `{path, line, section, key}`; `key` is
  null for a whole table);
- by `runquota config show` after the keys it read, and by `runquota config
  reload` after its answer.

A line that does not parse, a known key with a value it refuses, and a wrong
`schema` still refuse the whole file. `runquota config set` still refuses a
key it does not know. A misspelled key is therefore skipped, not refused:
its default is used and the warning is the only sign, so a deployment should
read `host_config_skipped` after a reload and fail on a non-empty list. A
daemon without unknown-key skipping (release v0.1.3, and every build before this change;
they report the same version) refuses the whole file for any unknown key or
table.

### Changing it: `runquota config`

```sh
runquota config show                              # the file, the defaults, and what the daemon enforces
runquota config set machine.memory_bytes 96GiB    # also 512M, 64GB, or a byte count
runquota config set machine.cpu_milli 16000
runquota config set pools.compile 8
runquota config set admission.order starvation,fair-share,arrival
runquota config set admission.max-wait 90s
runquota config set admission.share-between-users none
runquota config set admission.predictive on
runquota config set admission.oversubscription 0.1
runquota config set reservation.ci.cpu-milli 8000
runquota config set reservation.ci.memory-bytes 32GiB
runquota config set reservation.ci.lend false
runquota config unset pools.compile               # back to the default
runquota config reload                            # after editing the file by hand
runquota config path
```

`set` and `unset` check the edited file with the daemon's own reader before
writing anything, write it atomically (beside it, then renamed over it), keep
every comment and every other line, and then ask the running daemon to
**reload** it. They need the rights the install step gave the directory: an
elevated prompt on Windows, root elsewhere. They never create the directory;
on an unprovisioned host they say so and write nothing. `--file PATH` edits
another file, and `--no-reload` skips the reload.

Two `set` or `unset` commands that overlap — two administrators, or two
scripts — are **applied one after the other**, each to the file the other
wrote, so neither edit is lost. Each holds an exclusive lock on `<file>.lock`,
beside the file, from before it reads the file until after it has renamed the
new one over it, and waits while another holds it. The reload is asked for
after the lock is given back. The lock file is created the first time and
left in place; it holds no data. (`--file PATH` locks `PATH.lock`.)

### Reloading under a running daemon

One daemon serves every workspace on the host, so restarting it to change a
budget would drop every build's session at once. Instead the daemon re-reads
its file when a client sends it `ReloadHostConfig` — which `runquota config
reload` does, and `set`/`unset` do after writing. It is a message over the
daemon's own endpoint, not a signal, so it works the same on Windows. The
request carries no values: the daemon reads the file it was started with,
which only administrators can write, so any client that may connect may ask.

What a new budget does to leases already in flight:

| Change | Granted leases | Queued leases |
|---|---|---|
| Grow | untouched | promoted now, if they fit; clients see the grant on their next poll |
| Shrink | **never revoked** — they keep running, and the granted total may exceed the new budget | admitted against the new budget, so nothing new starts until the total falls below it |
| Shrink below a queued lease's size | untouched | **denied** on its session's next poll, with the reason a fresh request of that size gets (`lease request exceeds machine memory budget: local (requested 12 GiB, budget 8 GiB)`) — waiting could never end |
| A pool removed from the file | untouched | denied, as above |

A reload also puts the file's `[admission]` keys in force: the reload's own
admission pass already orders the queue by them, queued requests keep the time
they have waited, and nothing granted is revoked.

A file that does not parse changes **nothing**: the reload is refused with the
file and line, the budget in force stays the last one that parsed, and
`runquota config reload` exits 1. A key a `runquotad` flag pinned for this
launch keeps the flag's value; the reload answer lists such keys, so an edit
that had no effect says so. `runquota topology --json` carries the budget in
force, the `pools`, and a `host_config` object naming the file it came from,
the number of reloads, and the keys the flags pin. The daemon logs one line
per reload (`runquotad: host configuration reloaded: ...`).

`runquotad --host-config PATH` names another file to read at start and on
every reload — for a test's private daemon, never for the host's.

### Pools a build declares

A client can tell the daemon which named pools its work uses and the capacity
it expects each to have, on its own session (`DeclarePools`). Reprobuild does
this for every build: the convention `compile` / `fetch` pools and every
recipe `buildPool(name, capacity)`. That is how a daemon reprobuild did not
start — the installed service, or one another build left running — learns
those pools.

A declaration is the **lowest** layer of a pool's cap:

1. a `--pool NAME=UNITS` flag (pins it);
2. the host file's `[pools]` entry;
3. what the open sessions of **the same user** declared — the smallest
   capacity, when several of that user's sessions declare one pool.

A pool that only sessions declare belongs to the user who declared it. The
daemon reads the user from the connection's peer credentials (the uid on
Linux and macOS, the account SID on Windows), never from anything the client
sends. Two users whose builds both use a pool called `compile` or `serial` get
two pools: one user's `compile = 1` does not throttle the other's compiles,
and one user's declaration cannot shrink a pool in which another user's lease
is waiting. One user's sessions share a pool, so a recipe's `serial = 1`
still means "never two at once" for all of that user's work, including work
that reprobuild runs on separate sessions.

A pool that the host file or a flag sizes is a single pool for every user on
the host. Name a resource that really is host-wide, such as a GPU, in the
host file (`runquota config set pools.gpu 1`): what users declare for that
name is then ignored. If the entry is removed (`unset`), each user's
declaration applies again, separately.

So `runquota config set pools.compile 4` overrides what builds declare, and
`runquota config unset pools.compile` hands the pool back to them. A
declaration leaves with its session; a pool nobody declares and nothing else
sizes is gone, and a queued lease in it is denied as on a reload. `runquota
config show` and `runquota topology --json` name each pool's source (`flag`,
`host-file`, `declared`). They list a declared pool once for each user that
declares it, with that user's figure, and `topology` gives the user's owner
id as `owner` (`null` for a connection that reported no credentials; all such
connections count as one user). A declared pool is its user's own record: you
see your own pools by name, and another user's only by their figure and
source (`"other_owner":true` in `topology`), after the named ones. A host
administrator (root or the daemon's account; on Windows LocalSystem, the
daemon's account or an elevated administrator) sees every pool by name. The
same holds for another user's lease in `leases --json` and `explain`: a pool
it demands is named only when the host file or a flag sizes it.

The host file's keys are bare TOML keys, so a pool whose name contains `.` or
`/` (`nim_pty.pty-serial`, `host/linker`) cannot be written there; such a pool
takes its declared capacity, which applies to each user separately, or a
flag, which makes it host-wide.

A daemon older than the message (RQSP minor 0) is never sent it, because it
would close the connection and every session on it; the client warns instead,
and that daemon admits only the pools its file and flags size.

### Flags

`runquotad --help` prints the full list. The ones that shape admission:

| Flag | Default | Meaning |
|---|---|---|
| `--cpu-milli N` | logical processors × 1000 | Host CPU budget; `1000` is one core. Pins the value against a reload. |
| `--memory-bytes SIZE` | 75% of physical memory | Host memory budget: bytes, or a [size](/usage_guide/cli#sizes) such as `96GiB`. Pins the value against a reload. |
| `--io-slots N` | `1` | Concurrent heavy-I/O slots. |
| `--machine ID=CPU_MILLI,MEMORY_BYTES[,IO_SLOTS[,CPU_SHARE_GROUP]]` | one implicit machine, `local` | A named capacity. Omitted I/O slots inherit `--io-slots`; an omitted share group defaults to the machine's own id. |
| `--cpu-share-group ID=CPU_MILLI` | derived | A CPU cap shared across machines. |
| `--pool NAME=UNITS` | none | An arbitrary named counter. Pins the value against a reload, and over what sessions declare. |
| `--socket PATH` | the rendezvous socket | Where to listen. A path you name here is created on demand; the host-wide one never is. |
| `--host-config PATH` | the host file above | The budget file read at start and on every reload. |
| `--admission-max-wait-millis N` | the host file's `admission.max-wait`, else `120000` | The starvation bound: a request queued this long is served before its user's other requests, and capacity is held for it. `0` turns the bound off. Pins the value against a reload. See [Admission control](/getting_started/concepts#admission-control). |
| `--idle-exit-after SECONDS` | never | Exit (0, through the orderly shutdown) once no client connection has been open for `SECONDS`, counted from start-up or from the moment the last connection closed. A positive whole number; anything else is a usage error (exit 2). See [Exiting when idle](#exiting-when-idle). |

Memory pressure:

| Flag | Default | Meaning |
|---|---|---|
| `--memory-pressure-source host\|deterministic-file\|unavailable` | `host` | Where the pressure reading comes from. On Linux and macOS `host` also applies the [memory-heavy fit rule](#memory-heavy-requests). |
| `--memory-pressure-file PATH` | — | The file `deterministic-file` reads. |
| `--memory-pressure-required` | off | Treat an unavailable reading as a refusal rather than a shrug. |
| `--memory-pressure-heavy-bytes SIZE` | 512 MiB | The threshold a request counts as heavy at: only a heavy request is checked against host memory, and only a heavy request reads it. |
| `--memory-psi-file PATH` | `/proc/pressure/memory` | Where the memory-pressure gate reads Linux PSI (its `full` line), with the `memory-pressure` measurement on. Another path is for tests. |

CPU pressure:

| Flag | Default | Meaning |
|---|---|---|
| `--cpu-pressure-file PATH` | `/proc/pressure/cpu` | Where the CPU pressure signal that corrects predictive admission and stops widening is read (a file in the kernel's PSI format). |
| `--load-limit N\|off` | the host file's `admission.load-limit`, else `1.5` | The host-load ceiling for this launch, as a multiple of the logical processors, or `off`. Wins over the file, also after a reload; the reload answer then names `admission.load-limit` as pinned. |
| `--load-file PATH` | `/proc/loadavg` | Where the host's one-minute load, which the host-load ceiling compares with `admission.load-limit`, is read: the first field of a file in `/proc/loadavg`'s format. On macOS and Windows the default means the platform's own reading; another path replaces it on every platform, for tests. |
| `--host-cpu-busy-file PATH` | the ambient sampler | Read the host's busy CPU share, which predictive admission takes background demand from, as one percentage (0-100) from this file. For tests: what other tenants of a shared host keep busy is neither controllable nor repeatable. An unreadable file means no reclaimed grants. |

Recording (see [the observation store](/usage_guide/observations)):

| Flag | Default | Meaning |
|---|---|---|
| `--observation-db PATH` | beside the host identity file | Where to record once capture is on. Naming a file does not turn capture on. |
| `--no-write-stats` | off | The older spelling of `--measurement capture=off`. Capture is on by default, so this is how a daemon runs without a store; it wins over `--observation-db` regardless of order. |
| `--estimate-db PATH` | — | The learned-estimate database. |
| `--ambient-sample-interval-millis N` | `1000` | Host-wide sampling cadence; `0` turns sampling off. |
| `--profile-uncontended-pct N` | `25` | The most of the host's CPU that everything other than a finished execution may have used over its run for the run to be folded into its command's learned duration and CPU curve. |
| `--measurement NAME=on\|off[,...]` | the defaults | Turns daemon-side measurements on or off by name, repeatable, applied after every other flag. Capture is on by default, and with it the ambient sampler, which writes into the store; `capture=off` turns both off and is `--no-write-stats`; `ambient-sampling=off` is an interval of `0`; `metrics-export=off` drops `--metrics-textfile`. An explicit `=on` against one of those older flags (or `metrics-export=on` with no `--metrics-textfile`), an unknown name, or a value other than `on`/`off` is a refusal (exit 2). See [Measurement switches](/usage_guide/observations#measurement-switches). |
| `--metrics-textfile PATH` | none | Write the [capacity figures](#exporting-capacity-figures-for-prometheus) to `PATH` in Prometheus text format. Naming a file is what turns the `metrics-export` measurement on. |
| `--metrics-interval-millis N` | `15000` | How often that file is rewritten. A positive number; anything else is a usage error (exit 2). |
| `--pressure-long-wait-millis N` | `300000` | A reported [build-wait](#build-wait-pressure) at least this long is counted as long. A positive number; anything else is a usage error (exit 2). |
| `--host-identity-file PATH` | `/var/lib/runquota/host-id` (`/var/db/...` on macOS) | Relocates the host state, and the store with it. |

Retention — four bounds, each with the **same unusual rule**:

| Flag | Default |
|---|---|
| `--retention-sweep-interval-millis N` | 1 h (`0` or negative turns retention off; capture is unaffected) |
| `--retention-max-deferred-sweeps N` | `24` |
| `--retention-max-execution-age-millis N` | 90 days |
| `--retention-max-executions N` | `2000000` |
| `--retention-max-ambient-sample-age-millis N` | 14 days |
| `--retention-max-ambient-samples N` | `2000000` |

> **A negative value turns the bound off, and zero does not.** Zero means *keep
> nothing*. This is the opposite of the convention most tools use and it is
> deliberate: "unbounded" and "keep none" are both things somebody wants, and
> collapsing them onto one value would make one of them unsayable.

Virtual machines (Linux; see [Virtual machines](/usage_guide/cli#runquota-vm-hold)):

| Flag | Default | Meaning |
|---|---|---|
| `--vm-link-vsock-port PORT` | none | On a host: accept links from the RunQuota daemons of registered virtual machines on this vsock port (21073 is the port a guest uses when it names none). Without it every registered VM is charged its full shape. A port that cannot be bound is reported in `runquota status --json` (`vm_link.error`); the daemon serves leases either way. |
| `--link-host vsock[:CID]:PORT` | none | In a virtual machine: report what this daemon's leases hold to the host daemon at that vsock address (CID 2, the host, by default), each time it changes. The host is told nothing else and never holds this daemon back. |
| `--link-sample-millis N` | `0` | With `--link-host`: also send the guest's busy CPU (from `/proc/stat`) and CPU pressure every `N` ms; the host then charges the larger of busy and granted. Off by default: no periodic measurement is on until it is shown to fit the measurement budget. |
| `--link-name NAME` | none | A name this guest gives itself on the link, shown by the host. Informational: the host identifies the VM by its vsock CID. |

An unrecognised flag is a refusal, not a warning: `unknown runquotad argument:
<arg>`, exit **2**.

## Exporting capacity figures for Prometheus

A capacity tool (a launch gate, a dashboard, a fleet balancer) can see how
much of a host's CPU builds hold and use, per host and per
[session group](/getting_started/concepts#session-group), and tell it from
other load. Nothing is sampled for this and nothing is asked of the build
tools: the figures come from the lease table, from the CPU totals each
launching client reads from its own `wait4` for the tree's root and sends
when the lease finishes, and from the ambient sampler.

`runquotad --metrics-textfile PATH` writes them in the Prometheus text
exposition format every 15 seconds (`--metrics-interval-millis`), for
[node-exporter's textfile collector](https://github.com/prometheus/node_exporter#textfile-collector):
point `PATH` into the collector's directory and give it a `.prom` name. The
file is written beside the target under a temporary name (`.<name>.<pid>.tmp`,
which the collector ignores) and renamed over it, so a scrape never reads half
a file. It is readable by everyone (mode 0644), because the collector usually
runs as another user. A write that fails leaves the previous file in place, and
is counted in `runquota status --json` (`capacity.textfile`) with its reason.
The file is left in place when the daemon stops; node-exporter's
`node_textfile_mtime_seconds` says how old it is. The writer runs on a thread
of its own and holds the daemon's lock only to copy the figures, so writing the
file never delays a lease.

| Metric | Type | Meaning |
|---|---|---|
| `runquota_host_cpu_budget_cpus` | gauge | The CPU budget the daemon admits against. |
| `runquota_host_cpu_granted_cpus` | gauge | CPU granted to leases now. |
| `runquota_host_memory_reserved_bytes` | gauge | Memory reserved by granted leases now. |
| `runquota_host_pending_requests` | gauge | Requests waiting in the queue. |
| `runquota_host_oldest_pending_wait_seconds` | gauge | How long the longest-waiting request has waited. |
| `runquota_host_cpu_used_seconds_total` | counter | CPU time (user + system) of finished lease trees, as their launchers reported it at exit. |
| `runquota_host_finished_leases_total{totals}` | counter | Finished leases, `totals="reported"` or `"missing"`. |
| `runquota_host_grants_total` | counter | Leases granted. |
| `runquota_host_wait_seconds_total` | counter | Time granted leases spent queued, summed. |
| `runquota_host_cpu_busy_ratio` | gauge | Share of the host's whole CPU capacity that was busy, from the ambient sampler's latest reading. |
| `runquota_host_cpu_foreign_ratio` | gauge | The busy share less what clients reported their running leases used. No client reports that today, so it equals the busy share. |
| `runquota_host_ambient_reading_timestamp_seconds` | gauge | When that reading was taken. |
| `runquota_host_memory_available_bytes` | gauge | Host memory available, as the [memory-heavy rule](#memory-heavy-requests)'s last reading read it. Present once a memory-heavy decision has taken a reading, on Linux and macOS. |
| `runquota_host_memory_total_bytes` | gauge | Host physical memory, from the same reading. |
| `runquota_host_memory_pressure_level` | gauge | The level from the same reading: 0 low, 1 warning, 2 critical. |
| `runquota_host_memory_sample_timestamp_seconds` | gauge | When that reading was taken, so an old one can be told from a current one. |
| `runquota_host_admission_passes_abandoned_total` | counter | Admission passes asked for while one was running that the daemon stopped running; normally 0. |
| `runquota_group_*` | as above | The same live figures and counters per session group, labelled `owner_uid` and `group`. |
| `runquota_host_pressure_{some,full}_avg{10,60,300}` | gauge | [Build-wait pressure](#build-wait-pressure): held-up time per second of wall time, decaying over 10, 60 or 300 s, summed over the invocations that report. |
| `runquota_host_pressure_{wall,some,full}_seconds_total` | counter | The wall time pressure reports covered, and the held-up time in it. |
| `runquota_host_pressure_wait_seconds{kind}` | histogram | Lengths of reported waits of at least a second, by `kind` (`queue`, `slowdown`, `class-queue`). |
| `runquota_host_pressure_long_waits_total{kind}` | counter | Reported waits at or over `--pressure-long-wait-millis`. |
| `runquota_group_pressure_*` | as above | The same per session group, for groups that have reported. |

A few rules make the figures safe to compute with:

- **Used CPU counts what was reported, never what was granted.** A finish
  without totals (a client older than them, or a launcher that could not reap
  its root) adds no CPU; it is counted under `totals="missing"`, so the share
  of work the counter does not cover is visible. A lease released without
  any finish (released early, or its session closed while it ran) is a grant
  and neither kind of finish.
- **Sub-leases are left out.** A sub-lease runs inside its parent lease's tree,
  whose launcher's totals already include it.
- **Counters only grow, and saturate** at 2^64 - 1 microseconds rather than
  wrap, whatever a client sends.
- **Idle groups drop out.** A group that has held nothing, queued nothing and
  finished nothing for an hour leaves the file and the status output; if it
  comes back, its counters start again from zero, which Prometheus's `rate()`
  reads as a counter reset. Host series never drop out. At most 1024 idle
  groups are kept.
- **Labels are escaped** as the format requires. `owner_uid` comes from the
  peer's credentials (`unknown` where the transport reports none). A group
  name that is not valid UTF-8 is shown with U+FFFD in `group` and its bytes in
  hex in an extra `group_hex` label, so two such names never merge.
- **The busy and foreign shares are present only while the ambient sampler
  runs** (it needs the observation store and a positive
  `--ambient-sample-interval-millis`). Build load is the rate of
  `runquota_host_cpu_used_seconds_total`, which lags by one lease, beside
  `runquota_host_cpu_granted_cpus`, which is live.

### Build-wait pressure

A build that waits for RunQuota, or whose commands run slower than they do
on an idle host, is *held up*. A launching client measures that over its own
wall time, in the manner of Linux PSI: *some* is the time in which at least
one of its ready or running commands was held up, *full* the time in which
all of them were. It sends what those grew by to the daemon, with the wall
time covered and each wait of a second or more, in a one-way
`PressureReport`; the daemon computes nothing itself. Reprobuild's engine,
`runquota run` and `runquota jobserver` report when the `pressure-reports`
measurement is on (`RUNQUOTA_MEASUREMENT=pressure-reports=on`; off by
default). A client that knows no expected duration for its commands
(`runquota run` never does) reports its queue waits only, and says so.

The daemon keeps, per host, per session group and per open session,
cumulative totals, averages decaying over 10, 60 and 300 s, and per wait
kind a histogram of lengths and a count of waits at or over
`--pressure-long-wait-millis` (default 300000, five minutes). Every figure
is clamped to what the reporting session could have measured (no more wall
time over all its reports than the session has existed, plus a second; no
wait longer than the session's life) and every counter saturates. A report is accepted only on
the connection that registered its session; a refused report is counted.
`runquota pressure` prints the figures and `runquota pressure --json`
serves them (see [the CLI](/usage_guide/cli#build-wait-pressure)).

With the `lease-cpu` measurement on (`--measurement lease-cpu=on`; Linux, off
by default) the daemon also reads each running lease's CPU time once a minute,
so that `runquota pressure` can say which leases hold memory without working.
No grant depends on it.

The export is the `metrics-export` measurement and is off unless a file is
named. `runquota status --json` carries the same figures as `capacity`,
whether or not a file is written (see
[the CLI](/usage_guide/cli#capacity-figures)).

## What it prints at startup: exactly three lines, always

```text
runquotad listening /run/runquota/runquotad.sock; <stats publisher report>
runquota observation store /var/lib/runquota/observations.sqlite3: schema 4; capture enabled
runquota observation store ...: host <id>; hardware profile <id>; <ambient>; <retention>; <identity>
```

That is a daemon with `--measurement capture=on`. With capture off (the
default) the second line says so and names the switch, and the third says
that no host identity or hardware profile was recorded.

1. where it is listening, plus any rendezvous degradation, the state of the
   published aggregate table and that of the lease file (`lease file: <path>
   slots=N recharged=K run=<id>`, or `LEASE FILE REFUSED: ...`);
2. the observation store — open, or the reason it is not;
3. the host identity and hardware profile.

**Three lines, unconditionally.** It used to be three when a store path was
given and one when it was not; a fixed count is what lets a supervisor read the
daemon's startup without guessing how much to read. Anything a message would
have embedded a newline into is folded onto one line to keep the count true.

Then it exits **3** without printing any of that if the rendezvous directory is
missing or untrustworthy — that check runs before anything else starts.

## Shutting it down

`runquotad` handles `SIGTERM`. Getting a blocking `accept` to notice a signal
is the whole difficulty: a flag the accept loop cannot see is a flag it will
never act on, and the kernel delivers the signal to an arbitrary thread. So the
daemon **dials its own socket** — a waker thread parked on a pipe wakes when
the handler writes to it and opens one connection, `accept` returns it, the
loop sees the flag and breaks into the shutdown path.

Shutdown then stops the connection queue, joins the workers, stops the
aggregate publisher, and stops the retention sweeper **before** the observation
writer, so a sweep in flight cannot outlive the writer it depends on.

The stats-table file is deliberately **left behind**. A table whose publisher
has exited is stale, not invalid, and a reader that finds it says so:
`(publisher not running; entries are stale)`. So is the lease file, for a
stronger reason: it is how the next daemon charges the leases still running
([Running leases across a restart](#running-leases-across-a-restart)).

### Stopping with the process that started it

A daemon started for **one** caller can be tied to it: start it with
`RUNQUOTA_EXIT_WITH_PARENT=1` in its environment (POSIX only; Windows ignores
the variable). The daemon records its parent at start, removes the variable
from its own environment so nothing it starts inherits it, and checks its
parent every 200 ms once `SIGTERM` is armed. When the parent has changed —
the parent died and the daemon was re-parented to init or a subreaper — it
sends itself `SIGTERM` and takes exactly the shutdown above, exiting 0. A
parent that is already init at start counts as gone when no explicit owner
was supplied.

Callers that need ownership guaranteed across startup also set
`RUNQUOTA_EXIT_WITH_PARENT_PID` to their own pid before spawning. The daemon
compares against that recorded owner, so a caller dying before daemon entry
cannot cause the daemon to adopt init or a subreaper as its owner. Both
variables are removed from the daemon's environment at entry.
An explicitly supplied PID 1 is valid, allowing the caller to be a container
entrypoint; the daemon stays alive while its observed parent is still 1.

It is the only way such a daemon stops when its caller is `SIGKILL`ed or
OOM-killed, since no handler in the caller runs then. Neither the installed
host-wide service nor the per-user daemon `repro` starts (next section) is
started with it: both are meant to outlive whoever started them.

### Exiting when idle

`runquotad --idle-exit-after SECONDS` makes a daemon end itself once no client
connection has been open for `SECONDS`, counted from start-up or from the
moment the last connection closed. The rule counts connections, not leases:
a client that merely holds a connection open, saying nothing, keeps the
daemon alive, and a lease whose client is gone while its child still runs
(`supervisor_lost`) has no connection, so the daemon can idle out under it.
That lease is not forgotten: it is in the daemon's lease file, and the next
daemon on the endpoint charges it until the child is gone ([Running leases
across a restart](#running-leases-across-a-restart)). When the
period passes the daemon prints

```text
runquotad: idle exit: no client connection for SECONDS s
```

stops admitting connections, frees its endpoint first and exits 0 through the
shutdown above. The decision and the admission of connections are one step,
so no connection is admitted after it and none admitted before it is cut off;
a client whose connection lands in that instant is closed unserved, exactly as
during a `SIGTERM` shutdown, and should start or find the next daemon.

Without the flag a daemon never idles out.

### Running leases across a restart

A process started under a lease keeps running when the daemon that leased it
crashes, is upgraded, idles out or retires. So the daemon records every
running lease in a **lease file** beside its endpoint, `<socket>.leases`
(`/run/runquota/runquotad.sock.leases`; on Windows beside the path the pipe
was derived from, or in the state directory for a pipe named outright). The
file is shared memory: writing a record costs a few stores, and it survives
the process that wrote it, but not a reboot -- which ends every lease anyway.

- A lease takes a slot when it is granted. When its client reports the child
  running, the daemon writes the child's pid and start time, and only then
  answers. A client whose report goes unanswered ends the child itself.
- A daemon that starts reads the file its predecessor left, and charges every
  recorded running lease against the budget as `supervisor_lost`. Each is
  released, as any lost lease is, once its process is gone. `runquota leases
  --json` shows them with `"recharged": true` and the lease and run they came
  from. No client can release them: they belong to no session of the new
  daemon.
- Sub-leases are recorded too, each naming its parent, so a restarted daemon
  rebuilds the tree: a recharged sub-lease is again a sub-lease of its
  recharged parent and charges nothing of its own to the host. Every
  sub-lease is recorded, reporting-only ones included. When a file's tree
  is broken -- a record names a parent that is not there, or records form a
  cycle -- its top (the record naming the missing parent, or the cycle's
  lowest id) is charged to the host as a lease of its own, at its recorded
  charge, and what is below it stays its sub-lease (`charged_as_host` in
  `runquota status --json`).
- A file recorded on another boot is discarded. A file an older `runquotad`
  wrote (record version 1) is read as before: its leases are recharged, and
  it holds no sub-leases.
- A record may carry additional **entries**, each of a numbered kind, for
  what only some leases have. They never decide whether a lease is charged. A
  daemon keeps an entry whose kind it does not know, so the next one still
  finds it. An entry that does not fit is left out whole, and a list of
  entries that cannot be right is not used; `lease_file.entries_missing` in
  `runquota status --json` then names the lease, to those who may see it, and
  says why. For the entries a record's slot is 1024 bytes instead of 512, so
  the file takes 4 MiB where it took 2 MiB. A `runquotad`
  from before entries reads such a file too, charges its leases, and drops the
  entries.
- A **virtual machine**'s lease carries its VM in an entry once the VM has
  started: name, shape, link kind, vsock CID and restart count. A restarted
  daemon rebuilds the VM from it, unlinked and so charged its full shape,
  and the guest links again by its CID. The entry is used only when it
  belongs to its lease: its shape is the record's charge, and the record
  names the VM's process, which still runs (the same process, by its start
  stamp). A start stamp the record lacks, or one the daemon cannot read now,
  means the process cannot be told from a later one given its id, so the
  entry is not used. For the same reason `VirtualMachineStarted` refuses a
  VM process whose start stamp the daemon cannot read. So on a host where
  it may not read other users' processes (a `/proc` mounted with
  `hidepid`, or a process Windows does not let it query), a VM is not
  started under it and is never rebuilt after a restart. A VM that was not
  rebuilt can be registered again at once: its name and CID are free. Its
  old lease stays charged while its process id exists, and an
  administrator can end it with `runquota leases release LEASE`. Of two
  entries with one vsock CID, or one name under one owner,
  the one whose process started last is used. Otherwise the lease is
  charged as recorded, no guest can link to it, and
  `lease_file.entries_missing` says why. The entry never changes what a lease
  is charged. A daemon without it -- an older `runquotad`, or an entry left
  out -- charges the VM as any lease at its recorded charge, the full shape,
  and its guest cannot link until the VM is registered again. A VM that was
  registered but never started has no entry: if its holder had been
  recorded as the lease's child, the lease comes back as a plain lease at
  its recorded charge, and otherwise it is released at load.
- A restored VM is registered: while its lease lasts, a new registration
  under the same name by the same owner is refused, and so is a start that
  reports its vsock CID for another VM. Its lease ends with the VM's
  process; to register the VM again, stop that process first. The next
  registration or start finds the lease ended, without waiting for an
  admission decision.
- A label longer than the room its record has left (after the lease's
  machine, class, named pools and entries) is shortened at a character
  boundary, never inside a character. A label in a file an older
  `runquotad` wrote may be cut inside a character, or hold bytes that are
  not UTF-8. The recharged lease shows each such byte as U+FFFD, so
  `runquota leases --json` stays valid UTF-8. A virtual machine's entry
  whose name is not UTF-8 is not used: the lease is charged as recorded,
  as for any entry that cannot be read (`lease_file.entries_missing`), so
  `runquota status --json` stays valid UTF-8 too.
- **A file the daemon cannot read stops every grant.** That is a format
  version newer than this `runquotad` knows, or a record that fails its
  checks. Requests queue, saying why. The startup line and `runquota status
  --json` (`lease_file`: `path`, `state: "refused"`, `found_version`,
  `reason`) name the file and the version found. Either start a `runquotad`
  that reads that version, or remove the file once no process leased under
  it is still running: the next admission decision grants again, without a
  restart.
- **A file the daemon cannot create stops every grant too.** A lease it could
  not record before answering would not be charged by the next daemon. This
  happens, for example, when the file system is full. `lease_file.state` is
  `unavailable`, with the system's error as `reason`. Every admission
  decision tries again, so the daemon grants as soon as the file can be
  created.
- **Where the file's directory does not exist at all, the daemon runs without
  a lease file** and grants as usual. On Windows this is the state directory
  `C:\ProgramData\runquota` on a host that was never provisioned, such as a
  CI runner that starts its own daemon on the host-wide pipe. The daemon
  does not create that directory: only the install step does, with the owner
  and ACL in [Provisioning a host](/getting_started/provisioning#provisioning-by-hand). Without
  the file, a restart does not charge leases still running, as before lease
  files existed. `lease_file.state` is `off`, and `reason` names the missing
  directory. Anything else standing in the way, such as a file where the
  directory should be, is the `unavailable` case above.
- A grant never takes the file's last free slot: it is kept so that a VM
  restarted in place can be recorded under its new process before its old
  record is freed.

The file is owner-only and nothing but the daemon reads it. Each daemon run
also takes a random **run identifier** (`run_id` in `runquota status --json`),
and `RUNQUOTA_PARENT_LEASE` names it beside the lease id, so a nested client
that outlives a restart is never given a lease of the new run that happens
to have the same number. What it names instead is the lease's origin, which
every record keeps across any number of restarts: a client whose parent was
recharged gets a sub-lease of the recharged lease, at any depth of nesting,
and only a parent that is gone sends it to the host.

### One daemon per user on an unprovisioned host

On a host with no RunQuota service installed, `repro` starts one daemon per
user, which every later invocation of that user adopts and which exits by
itself after a period with no client (`--idle-exit-after`). Its endpoint is
computed the same way by every process of the user, from the filesystem and
the effective uid:

1. `RUNQUOTA_USER_ENDPOINT_DIR`, when set;
2. on Linux, `/run/user/<uid>/runquota` when `/run/user/<uid>` is a real
   directory owned by the user with no group or other write permission;
3. otherwise `/tmp/runquota-<uid>`.

The socket is `runquotad.sock` in that directory, which is created `0700`
and must be owned by the user. One owned by anyone else is refused, never
replaced: remove it, or set `RUNQUOTA_USER_ENDPOINT_DIR`. The daemon and its
clients use the owner-only private policy (`RUNQUOTA_ENDPOINT_SCOPE=private`).

Two lock files sit beside the socket:

- `runquotad.sock.lock`, the **lifetime lock**. A daemon that binds a
  private endpoint takes an exclusive `flock` on it before it binds and holds
  it until it exits. A second daemon on the same endpoint is refused (exit 3,
  naming the lock). The lock, not the socket file, says whether a daemon is
  alive there: a daemon killed with `SIGKILL` leaves its socket behind, and
  the kernel releases its lock, so a launcher that finds the socket but a
  free lock knows the socket is stale.
- `runquotad.sock.start`, the **start lock**, held by a launcher while it
  adopts or starts a daemon, so that concurrent invocations never start two.
  The daemon never takes it.

One daemon per *user* is still not one per *host*: two users of an
unprovisioned host each get their own. Installing the service is what gives a
host a single authority.

#### Two builds of `runquotad` for one user

`repro` compares the running per-user daemon's image (a content digest of its
executable) with the `runquotad` it would start itself. When they differ, it
asks the running daemon to make way:

- **An idle daemon makes way.** It exits, and `repro` starts its own. An
  upgrade reaches the per-user daemon the first time it is idle.
- **A busy daemon is joined.** A daemon with another client connected answers
  that it is busy (`declined`). `repro` uses it for this build and prints a
  note. Nothing marks it for exit, so it keeps serving until it is idle.
- **A daemon that refuses the client is left alone.** If the running daemon
  refuses `repro`'s handshake (for example, it speaks another protocol
  version), `repro` starts its own daemon beside it on
  `runquotad-<first 12 hex digits of its digest>.sock` in the same directory,
  logging to the matching `.log` file, and says so. Until one of them idles
  out, the two daemons each admit work against the whole budget.

Sessions of one user that use different `runquotad` builds (two development
shells, for example) would otherwise keep replacing each other's daemon. Pin
one build for every session of the user:

```text
runquota daemon pin /path/to/runquotad   # every session of this user starts it
runquota daemon pin                      # prints the pinned path
runquota daemon pin --clear              # removes the pin
```

The pin is `runquotad.pin` in the per-user directory, owner-only. `repro`
reads it after `RUNQUOTAD_BIN` and before `PATH`. A pin whose file has gone is
an error that names the pin and both remedies, never a silent fallback.

### Socket activation (systemd)

A `runquotad` started by a systemd `.socket` unit serves the listening socket
systemd hands it on descriptor 3 instead of binding one: with `LISTEN_PID`
equal to its pid and `LISTEN_FDS=1`
([`sd_listen_fds(3)`](https://www.freedesktop.org/software/systemd/man/latest/sd_listen_fds.html)).
It removes the three `LISTEN_*` variables from its environment first, and
refuses (exit 3) a descriptor that is not a listening Unix stream socket, and
one bound at a path other than its configured endpoint (`--socket`, else the
default) -- its clients would be looking somewhere else. With class sockets
there is one descriptor more per declared class, each named `class-<class>`
in `LISTEN_FDNAMES` (the socket unit's `FileDescriptorName=`), and the
shared socket carries any other name. A declared class without a descriptor,
a descriptor for a class the host file does not declare, or a class socket
whose owner, group or mode differs from the file's declaration refuses the
start; and since the sockets are systemd's, a reload that would add, drop or
change one is refused, naming the module as the place to change it. It never removes the socket (systemd owns it), takes no
lifetime lock, and never dials its own socket to wake its accept loop, so it
leaves no queued connection behind that would make systemd start it again at
once. With `--idle-exit-after` it exits when idle and systemd starts it again
on the next connection, which systemd holds queued meanwhile.

The NixOS module turns this on with `services.runquotad.socketActivation =
true`, and `services.runquotad.idleExitAfter = SECONDS` adds the idle period
(it requires socket activation). It declares one socket unit, and so one
`ListenStream`, per `services.runquotad.hostConfig.reservations` entry, with
the class's `socketOwner`, `socketGroup` and `socketMode` as its
`SocketUser`, `SocketGroup` and `SocketMode`; a host file written with
`runquota config set` instead cannot declare them, so a socket-activated
daemon refuses one that declares a class. Since such a daemon refuses a reload
that changes a class socket, a switch that changes a class's `socketOwner`,
`socketGroup` or `socketMode` stops the daemon, which ends every lease on the
host; the next connection starts it again. While the daemon runs, the switch
restarts it together with all of its socket units, `runquotad.socket`
included. While it is idle, the module's `runquotad-class-sockets.service`
restarts only the class sockets that changed, because a NixOS switch never
restarts a changed socket unit by itself, nor a service that is not running.
Every other `hostConfig` change is still deployed as a reload. Rolling back to
a generation older than this mechanism does not apply a class socket change:
restart `runquotad.service` and its socket units by hand. The nix-darwin service keeps running
unconditionally.

## When things go wrong at runtime

A failed `accept` is counted (`connections_failed` in `runquota status`) and
printed **once**:

```text
runquota accept failed: <msg> (this is counted as connections_failed and not printed again)
```

After 64 consecutive failures the daemon gives up on the endpoint and says so
rather than spinning silently.
