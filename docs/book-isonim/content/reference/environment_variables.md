---
title: Environment variables
order: 1
---
# Environment variables

Every variable RunQuota's binaries read. Anything not on this list is not read.

## Endpoint and rendezvous

| Variable | Read by | Meaning |
|---|---|---|
| `RUNQUOTA_SOCKET` | daemon and clients | Overrides the endpoint path for **both** sides. On Windows a `\\.\pipe\...` value is used as-is; any other path is mapped deterministically onto a pipe name. |
| `RUNQUOTA_ENDPOINT_GROUP` | daemon and clients | Overrides the rendezvous group name (default `runquota`). **A numeric gid is accepted**, for hosts whose group is real but not name-resolvable. If it does not resolve, the endpoint degrades visibly to single-user `0700`/`0600` rather than silently widening. |
| `RUNQUOTA_ENDPOINT_OWNER_UID` | daemon and clients | Overrides the uid the rendezvous is expected to be owned by. Falls back to a lookup of the user `runquota`, then to the current uid. |
| `RUNQUOTA_ENDPOINT_ATTESTED` | clients (set by `runquota endpoint attest`) | `[fd=<n>;]path=<socket path>;sockid=<st_dev>:<st_ino>`, the path percent-encoded outside `A-Z a-z 0-9 . _ - /`. Lets a client in a Linux user namespace that cannot name the daemon's account accept the attested socket; ignored everywhere else, and refused as a whole when malformed (an unknown or repeated key, a missing `path` or `sockid`, an `fd` of 0, 1 or 2). See [`runquota endpoint attest`](/usage_guide/cli#runquota-endpoint-attest). Not meant to be set by hand. |
| `RUNQUOTA_USER_ENDPOINT_DIR` | launchers of the per-user daemon (`runquota_ipc.userEndpoint`) | Names the directory of the per-user daemon outright, instead of `/run/user/<uid>/runquota` (Linux, when that runtime directory exists and is yours) or `/tmp/runquota-<uid>`. Must be absolute; a relative value is an error. An isolation knob for tests, and for running a second, separate per-user daemon. POSIX only. See [Running the daemon](/usage_guide/daemon#one-daemon-per-user-on-an-unprovisioned-host). |

## Daemon lifetime

| Variable | Read by | Meaning |
|---|---|---|
| `RUNQUOTA_ANSWER_TIMEOUT_MS` | `runquotad` | Milliseconds a client may leave an answer unread before the daemon closes its connection (default `60000`). Its sessions then end as those of any client that went away. An answer normally fits the socket's buffer, so only a client that stopped reading reaches this. Read once at start; a value that is not a positive whole number is ignored. No effect on Windows, whose pipe writes have no time limit. |
| `RUNQUOTA_EXIT_WITH_PARENT_PID` | `runquotad` | Optional expected owner pid, recorded by the caller before spawning. With `RUNQUOTA_EXIT_WITH_PARENT=1`, a different current parent triggers shutdown even if the owner died before daemon entry. Removed from the environment at start; an invalid or nonpositive supplied pid requests immediate shutdown; an explicit PID 1 is valid for a container entrypoint. POSIX only. |
| `RUNQUOTA_EXIT_WITH_PARENT` | `runquotad` | Exactly `1` makes the daemon stop — through its ordinary `SIGTERM` shutdown, exiting 0 — when the process that started it exits (detected as a change of `getppid()`, polled every 200 ms; a parent of 1 at start counts as gone only without an explicitly supplied owner). The daemon removes the variable from its own environment at start whatever its value, so nothing it spawns inherits it. POSIX only; ignored on Windows. For a caller that owns its daemon; `repro` does not set it for the per-user daemon it starts, which outlives every invocation. See [Running the daemon](/usage_guide/daemon#stopping-with-the-process-that-started-it). |
| `LISTEN_PID`, `LISTEN_FDS`, `LISTEN_FDNAMES` | `runquotad` | systemd socket activation ([`sd_listen_fds(3)`](https://www.freedesktop.org/software/systemd/man/latest/sd_listen_fds.html)). With `LISTEN_PID` equal to the daemon's pid and `LISTEN_FDS=1`, it serves the listening socket on descriptor 3 instead of binding one; with more, each descriptor is named in `LISTEN_FDNAMES` (`class-<class>` for a reservation class's socket, any other name for the shared one), and a hand-over that does not match the host file's classes is refused (exit 3). Removed from the environment at start. POSIX only. See [Running the daemon](/usage_guide/daemon#socket-activation-systemd). |

## The published aggregate table

| Variable | Meaning |
|---|---|
| `RUNQUOTA_STATS_TABLE` | Exactly the value `off` disables the table — on the publisher and on every reader. Any other value is ignored. Everything still works; estimate lookups go over the socket instead. |
| `RUNQUOTA_STATS_TABLE_PATH` | Overrides the segment path. |

## Session groups

Read by every RunQuota client when it registers a session. A launcher (an
agent session's starter) exports them; see
[Session group](/getting_started/concepts#session-group).

| Variable | Meaning |
|---|---|
| `RUNQUOTA_SESSION` | The session group to join, at most 128 bytes with no control characters (an invalid name is an error). Unset or empty: on Linux the systemd service the client runs in, else the user's `interactive` group. |
| `RUNQUOTA_SESSION_PRIORITY` | `urgent`, `high`, `normal` or `low`: the group's priority if this session creates it. Any other value is ignored. |
| `RUNQUOTA_SESSION_CACHE_TTL` | Whole seconds until the group's prompt cache expires: its cache deadline, if this session creates it. Any other value is ignored. |
| `RUNQUOTA_CLASS` | The reservation class of the session's group (1 to 64 letters, digits, `_` and `-`; anything else is an error). The client connects on the class's own socket, `class-<class>.sock` beside the daemon's endpoint, whose permissions decide who may claim the class; a refusal there is an error naming the socket and the class, never a fallback to the shared socket. See [Running the daemon](/usage_guide/daemon). |

The two attributes are starting values only: a session that joins an existing
group does not reset them.

## Client behaviour

| Variable | Default | Meaning |
|---|---|---|
| `RUNQUOTA_HANDSHAKE_TIMEOUT_MS` | `30000` | Milliseconds a client waits on a **control handshake** before giving up so it can fall back to standalone. `0` restores unbounded blocking. It never bounds the long-running grant stream — that one is supposed to wait. |
| `RUNQUOTA_STRICT` | unset | Any value other than empty or `0` makes a launcher (`run`, `acquire -- CMD`, `jobserver`) that cannot get a lease **refuse** instead of running its command unleased: it prints why, naming the endpoint and the error, does not start the command, and exits **1**. This covers every failure, a missing daemon included. Without it, a missing daemon is [standalone mode](/getting_started/concepts#standalone-mode) and an endpoint that exists but cannot be used is run through with a one-line warning. See [A command ran without a lease](/reference/troubleshooting#a-launcher-warns-cannot-use-the-runquota-daemon-at). |
| `RUNQUOTA_REPORT_STANDALONE` | unset | Any non-empty value makes a daemonless `runquota acquire` print its degradation to **stderr**. Off by default on purpose: a missing daemon is not an error, and a wrapper that complained about one on every host without it would be a wrapper nobody could adopt incrementally. |
| `RUNQUOTA_REPORT_ESTIMATE_SOURCE` | unset | Any non-empty value makes `acquire --stats-key` print which of the three [estimate](/getting_started/concepts#estimate) paths answered, and with what. |
| `RUNQUOTA_RUN_WIDTH`, `RUNQUOTA_RUN_STATS_KEY` | _set by `runquota run` and `runquota jobserver`_ | Exported to the command they start: the grant in whole slots and the stats key the lease carries. Not read by RunQuota itself. |
| `RUNQUOTA_PARENT_LEASE` | _set by `runquota acquire` and `runquota run`_ | The lease the command runs under, as `<lease id>@<run id>` (the daemon run that granted it, 16 hex digits); a bare id from an older launcher names no run and is refused, as is a value from another run. A `runquota run`, `runquota acquire` or `runquota jobserver` that finds it takes a sub-lease of that lease instead of a host lease; a value that names no running lease of the same user is ignored with a note. Removed, with `RUNQUOTA_PARENT_CPU_MILLI` and `RUNQUOTA_PARENT_MEMORY_BYTES`, from its command's environment by `runquota jobserver`, and by a `run` or `acquire` that joins a jobserver bridge (the bridge's width is out as tokens, so nothing below may take a sub-lease of it). See [Inside another lease or a jobserver bridge](/usage_guide/cli#inside-another-lease-or-a-jobserver-bridge). |
| `RUNQUOTA_PARENT_CPU_MILLI` | _set beside `RUNQUOTA_PARENT_LEASE`_ | The CPU, in thousandths of a slot, that the parent lease was granted. A nested `run`, `acquire` or `jobserver` lowers its minimum width to it instead of being refused for a minimum wider than its parent. A value that is not a positive whole number is ignored. Removed with `RUNQUOTA_PARENT_LEASE`: by `runquota jobserver` from its command's environment, and by a `run` or `acquire` that joins a jobserver bridge. |
| `RUNQUOTA_PARENT_MEMORY_BYTES` | _set beside `RUNQUOTA_PARENT_LEASE`_ | The memory, in bytes, that the parent lease was granted (0 when it holds none of its own, as a nested `run` without `--mem` does). Read only against a daemon older than protocol minor 27: a nested `run`, `acquire` or `jobserver` whose `--mem` is larger asks for this much instead, and says so in one line on stderr once the sub-lease is granted, rather than being refused. A daemon at minor 27 or later clamps the request itself, to what the parent has free, and the variable is not needed. A parent with 0 clamps every `--mem` below it to 0 either way, which turns memory gating off among those children. A value that is not a whole number is ignored, and the request is then sent as asked. Removed with `RUNQUOTA_PARENT_LEASE`: by `runquota jobserver` from its command's environment, and by a `run` or `acquire` that joins a jobserver bridge. |
| `RUNQUOTA_BRIDGE_LEASE` | _set by `runquota jobserver`_ | The bridge's own lease, spelled as `RUNQUOTA_PARENT_LEASE` is. A `run` or `acquire` that joins the bridge reports itself as a sub-lease of it of one thousandth of a slot and no memory, so its run is recorded under its stats key; without the variable, or when that sub-lease is refused, the command runs unreported. It never takes width from the bridge's lease, whose width is already out as tokens. |
| `RUNQUOTA_JOBSERVER_FIFO` | _set by `runquota jobserver`_ | The bridge's jobserver FIFO. A nested `runquota jobserver` that finds it, and finds `MAKEFLAGS` naming the same FIFO, joins that jobserver. |
| `RUNQUOTA_JOBSERVER_TREE` | _set by `runquota jobserver`_ | The FIFO paths of every `runquota jobserver` the command runs under, outermost first, separated by `:`, each path with `%` written `%25` and `:` written `%3A`. A nested `runquota jobserver` that takes a lease of its own appends its path rather than replacing the list. On macOS, a `jobserver` that does no job control (it shares its caller's process group, or its session has a controlling terminal and its own group was already orphaned when it started, as when it leads a session of its own on a terminal) ends, when its command exits, every process of the user started since the command, in its session, whose environment holds its own path in this list: a process whose parent has exited has been re-parented to `launchd`, and this is what still identifies it. A process started with an environment that lacks the variable (`env -i`) is not found that way. Exported on Linux too, where the bridge finds what its command left as their subreaper instead. Not meant to be set by hand. |
| `RUNQUOTA_CGROUP_ROOT` | unset: the host file's `[enforcement] cgroups` decides (on by default on Linux, wherever this host can place trees; off when the file says `"off"`), at `runquota.slice` below your `user@<uid>.service` cgroup | Linux: whether, and under which cgroup v2 directory, RunQuota's launchers (`run`, `acquire -- CMD`, `jobserver`) place the trees they start: each in a `cap-<pid>-<n>` leaf of its own below `<root>/group-<session group>/`, or below `<root>/reclaimed/` for a reclaimed grant (with the memory cap mode off and no `--cap`, in the `shared` leaf there when that leaf lies inside the systemd unit the run was started in); a launcher that places for memory only puts a memory-capped tree in `<root>/memory-capped/cap-<pid>-<n>`, where it writes no CPU setting. `off` turns placement off whatever the host file says; an absolute path inside `/sys/fs/cgroup` with no `.` or `..` component turns it on under that root. Either root is used only when no cgroup with a limit (other than the scope `RUNQUOTA_AGENT_SESSION_SCOPE` names) lies between the launcher and it; otherwise the trees are placed inside the deepest such cgroup, or not at all. See [Priority below admission](/usage_guide/cli#priority-below-admission). Read from the launcher's own environment. |
| `RUNQUOTA_AGENT_SESSION_SCOPE` | unset | Linux, with placement on: the unit name of an agent session's scope (for example `agent-session-1234.scope`), set by the agent harness that created it. A launcher running under a cgroup with a limit keeps its trees under that limit, placing them inside the limited cgroup (or, where it is not delegated, not at all), except for the cgroup whose directory name is exactly this value: the agent session's scope bounds the harness, and its builds are placed at the usual root. A name that only looks like an agent session's never counts. See [Priority below admission](/usage_guide/cli#priority-below-admission). Read from the launcher's own environment. |
| `RUNQUOTA_JOB_PRIORITY` | unset: the host file's `[enforcement] job-priority` decides (off unless it is `"on"`) | Windows: whether RunQuota's launchers (`run`, `acquire -- CMD`, `jobserver`) hold each tree they start to its session group's priority class below admission, through a Job Object priority-class limit: idle for a reclaimed grant, below-normal/normal/above-normal/high for low/normal/high/urgent. `off` turns it off whatever the host file says; `on` turns it on. A reclaimed tree keeps its unconditional below-normal class either way. See [Priority below admission](/usage_guide/cli#priority-below-admission). Read from the launcher's own environment. |
| `RUNQUOTA_QOS` | unset: the host file's `[enforcement] qos` decides (off unless it is `"on"`) | macOS: whether RunQuota's launchers (`run`, `acquire -- CMD`, `jobserver`) put a reclaimed grant's tree and a `low` group's tree under the background policy (`setpriority(PRIO_DARWIN_BG)`) below admission. `off` turns it off whatever the host file says; `on` turns it on. A reclaimed tree keeps its unconditional nice +10 either way. See [Priority below admission](/usage_guide/cli#priority-below-admission). Read from the launcher's own environment. |
| `RUNQUOTA_MEMORY_CAP` | unset: the host file's `[enforcement] memoryCap` decides (when the file does not set it: `kill` on Linux and macOS, off on Windows, narrowed for each launch: off on Linux without placement, `advisory` for a command id derived without `--stats-key` or below an unsafe systemd unit; see [Memory caps](/usage_guide/cli#memory-caps)) | The memory cap of the trees RunQuota's launchers (`run`, `acquire -- CMD`, `jobserver`) start, for this run: `off` lifts the cap (where the host file turns it on, the tree is still measured, so a successful run records its peak), `none` runs the tree with no cap and no measurement (as with `memoryCap = "off"`), a [size](/usage_guide/cli#sizes) is the run's cap (killing at it unless the host file says `advisory`), `advisory` or `kill` sets the mode with the grant's cap (in `kill` mode a learned or declared cap only warns, and the tree is killed past the memory that was free at the grant; see [Memory caps](/usage_guide/cli#memory-caps)). Any other value is refused before the launch. A launcher inside a leased tree (`RUNQUOTA_PARENT_LEASE` set) applies no cap. Where a cap applies in `kill` mode but the launcher could not put it in place (Linux without a cgroup root, a Windows tree outside its Job Object), the launcher prints `memory cap not enforced: <why>` and runs the command uncapped; an `advisory` cap asks for no enforcement, so nothing is printed for it. See [Memory caps](/usage_guide/cli#memory-caps). Read from the launcher's own environment. |
| `RUNQUOTA_MEASUREMENT` | the defaults | Measurement switches for the measurements the **launching client** takes, read from the launcher's own environment at every launch (never the child's). Of the client-side measurements only `profiles` (the CPU profile) is on by default; `profiles=off` turns it off, and `tree-sampling=on` turns on the sampled peak memory and process count: `NAME=on\|off[,NAME=on\|off...]`, applied left to right, `all=on\|off` for every name. The same syntax and names as `runquotad --measurement`; see [Measurement switches](/usage_guide/observations#measurement-switches). A value that does not parse is reported once on stderr and the defaults are used: a measurement switch never stops a build. |
| `RUNQUOTA_SQLITE_LIBRARY` | the path recorded at build time, then the platform's usual name | The SQLite library `runquotad` and the store tools load. When set it is the only library tried (ignored in a set-user-ID, set-group-ID or file-capability process, as `LD_PRELOAD` is); a library must be SQLite 3.27.0 or newer, built thread-safe. One that cannot be loaded turns capture off (the daemon still grants leases) and the reason is on the startup line. The Nix package and dev shell record nixpkgs' library at build time. |

## Platform

| Variable | Meaning |
|---|---|
| `RUNQUOTA_PROC_ROOT` | The Linux host backend's `/proc` root. A test affordance; default `/proc`. |
| `RUNQUOTA_CGROUP_FS_ROOT` | The cgroup v2 filesystem a daemon reads a placement leaf's `memory.current` from. A test affordance, honoured only with `RUNQUOTA_ENDPOINT_SCOPE=private`; default `/sys/fs/cgroup`. |
| `USERNAME` | Windows only. Sanitised into the named-pipe path `\\.\pipe\runquota-<token>`, falling back to `default`. |

## What is deliberately *not* read

`HOME`, `XDG_STATE_HOME`, `XDG_RUNTIME_DIR`, `TMPDIR` and `LOCALAPPDATA` are
**not** consulted when locating host state. The host identity is host-wide by
construction, and a per-user environment override would reintroduce, per user,
exactly the divergence that constant exists to remove.

## Build-time only

These are read by RunQuota's own build and test scripts, not by the shipped
binaries: `RUNQUOTA_BUILD_MODE` (`release` for an optimised build),
`RUNQUOTA_TEST_TIMEOUT`, `RUNQUOTA_TEST_KILL_GRACE`,
`RUNQUOTA_ALLOW_MISSING_SQLITE`, `SHM_LEASE_SRC`, `REPROBUILD_SRC`.
