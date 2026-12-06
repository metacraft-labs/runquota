## `runquota nix-build-hook`: Nix daemon builds take RunQuota leases.
##
## A multi-user Nix installation builds in `nix-daemon`, outside the process
## tree of the user who asked for the build, so neither a lease nor a cgroup
## held by that user covers the build. This module plugs RunQuota into the one
## per-derivation extension point the daemon offers that can make a build
## WAIT: the build hook (`build-hook` in `nix.conf`,
## https://nix.dev/manual/nix/latest/command-ref/conf-file.html#conf-build-hook,
## the mechanism remote builders use,
## https://nix.dev/manual/nix/latest/advanced-topics/distributed-builds.html).
##
## THIS PROGRAM RUNS AS ROOT. In a multi-user installation the daemon, and
## so its build hook, runs as root, and the hook acts on data a local user
## controls: the user's environment and the derivations the user submitted.
## Every input is therefore bounded, every failure answers `# decline` (the
## build then runs as it would without the hook), and the only thing done on
## the user's behalf -- talking to `runquotad` -- is done by a separate
## process that has first become that user. See "SECURITY" below.
##
## HOW NIX DRIVES A BUILD HOOK (read from the Nix sources,
## `src/libstore/build/derivation-building-goal.cc` and
## `src/libstore/unix/build/hook-instance.cc`; the protocol is not part of
## the manual):
##
## * The daemon's per-connection worker starts the hook once per build
##   operation, in a session of its own, with its standard input a pipe from
##   the worker, standard output and error one pipe back to it, and the
##   verbosity as the last argument. It first writes every setting in force
##   for that connection, as `1, name, value` triples ended by `0` --
##   including `cores` and `max-jobs` as the CLIENT set them, since an
##   untrusted client may set both. The settings include credentials such as
##   `access-tokens`: this hook never keeps, logs or passes on any setting
##   but the four it uses (`readHookSettings`).
## * For each derivation that is ready to build, after it has taken the
##   derivation's output locks, the worker writes `"try"`, whether it would
##   build locally now (`amWilling`: fewer local builds than `max-jobs`), the
##   platform, the derivation path and the required features, and then reads
##   the hook's reply SYNCHRONOUSLY: a line `# accept`, `# decline`,
##   `# decline-permanently` or `# postpone`. A line beginning `@nix ` is a
##   structured log message, which the worker passes to the client. If the
##   hook dies before it replies the worker's read fails and so does the
##   BUILD, so the hook must answer every `try` it has read.
## * `# postpone` makes the worker drop the locks and try that derivation
##   again once `build-poll-interval` seconds have passed since it last woke
##   its waiting goals, without blocking anything else. `# decline` makes it
##   build the derivation itself, as if there were no hook (it takes the
##   locks again and waits for a local build slot if it has none).
##   `# decline-permanently` stops it asking this hook for the rest of the
##   build operation. (`# accept` would hand the build to the hook; the hook
##   could not build it locally, because the worker keeps holding the output
##   locks a local build needs.)
##
## WHAT THIS HOOK DOES WITH IT. Each derivation build gets one lease, in the
## session group of the user who requested it, for as many CPUs as the build
## will be given (`NIX_BUILD_CORES`: the connection's `cores`, or the
## machine's CPU count when that is 0, capped at the CPU count). While the
## lease is queued the hook answers `# postpone`; once it is granted it
## answers `# decline`, and the worker runs the build exactly as it would
## have without the hook. The hook never blocks the worker on the lease: a
## worker blocked in the hook stops draining its running builds' output, and
## a running build that cannot write cannot finish and return the capacity
## the blocked one is waiting for. Each `try` returns within
## `RequesterLookupMillis + ImmediateGrantMillis + ClaimConfirmMillis` plus
## the time to start a process and read the derivation.
##
## The lease is held by a separate HOLDER process per derivation
## (`runquota nix-build-hook --hold`), which:
##
## * runs as the requesting user: a root hook's holder drops to that user's
##   uid and gid, keeps no supplementary group but the endpoint's (when the
##   requester is a member of it) and checks that no privilege is left
##   before it connects, so the daemon reads the right
##   owner from peer credentials and the lease lands in that user's group,
##   never in root's;
## * gets only the RunQuota endpoint variables of the daemon's environment
##   and the requester's session variables, never the rest of either;
## * once its grant is claimed for a derivation, holds the lease for exactly
##   as long as the worker holds that derivation's output locks. The worker
##   takes them before asking the hook, keeps them for the whole build, and
##   releases them when the build ends, succeeds or fails, or when the
##   worker dies;
## * confirms a claim before it says anything to `runquotad`, and reports
##   the worker as the lease's child (starting, then running) only once its
##   watcher has seen the worker hold the build's lock. From then on a
##   holder that is killed leaves the reservation in place until the worker
##   is gone (the daemon's supervisor-lost policy); before then, as for a
##   holder the hook killed for confirming late, the lease is merely
##   granted and the daemon releases it with the connection;
## * stops with the hook while its grant is unclaimed, so no queued request
##   outlives the build operation that made it, and leaves the hook's
##   process group, which the worker kills when that operation ends, so a
##   claimed lease is still given back after it.
##
## THE HOLDER IS TWO PROCESSES, on Linux and darwin alike, because the
## release signal needs root: whether the worker still holds a lock is in
## the worker's own descriptors, which the kernel shows only to root or to
## a process with ptrace-read access (Linux: `/proc/<pid>/fd` and
## `/proc/<pid>/fdinfo`; darwin: `proc_pidfdinfo`). The process the hook
## starts keeps the hook's user and is the WATCHER (`watchHolder`); it forks
## the LEASE HOLDER, which drops to the requester and holds the lease as
## above. The watcher forwards the claim, probes the worker's descriptors
## every `ProbeMillis` (`lockProbe`: an open descriptor on the lock file
## through which a write `flock` is held), and decides by `releaseStep`:
## `ReleaseMisses` free probes in a row (the worker re-takes the locks
## microseconds after the `# decline`, so one free probe is not the end of
## the build), or `UnknownReleaseMillis` of probes that could not tell
## (after warning the client once), or the worker gone. It then closes the
## pipe to the lease holder, which gives the lease back. Before the claim
## the watcher watches the hook: when the hook's end of its standard input
## closes, it kills the queued lease holder; and a lease holder whose
## watcher is gone stops waiting for its grant (`requestLeaseWaiting`'s
## `cancelled`).
##
## THE REQUESTER. The worker serves one client connection. The hook is the
## worker's child; it finds the worker's accepted socket (the one that
## carries the daemon socket's name), asks the kernel for its peer and for
## the uid that created the peer socket (`sock_diag`, `UNIX_DIAG_PEER` and
## `UNIX_DIAG_UID`, https://man7.org/linux/man-pages/man7/sock_diag.7.html).
## That uid is the requester; the kernel set it when the client created its
## socket, and the client cannot choose it. The hook then looks for a
## process OF THAT UID that holds the peer end, pins it (a directory fd on
## `/proc/<pid>`, so a reused pid can never stand in for it), and reads
## `RUNQUOTA_SESSION`, `RUNQUOTA_SESSION_PRIORITY` and
## `RUNQUOTA_SESSION_CACHE_TTL` from its environment and its gid from its
## status. When no such process is found (a client in another PID
## namespace, a remote client through `nix-daemon --stdio`) the lease goes to
## the requester's `interactive` group; when the requester is unknown too,
## to the hook's own user. The RunQuota endpoint is the hook's own (the
## daemon's environment), never the client's.
##
## On darwin the same three steps use darwin's sources (`nix_hook_darwin`):
## the worker's accepted socket and its peer's pcb from the worker's
## descriptors (`proc_pidfdinfo`); the uid that created the peer socket
## from the kernel's list of local sockets (`net.local.stream.pcblist64`,
## `so_uid`); then a process of that uid holding a socket with that pcb,
## pinned by its start time read before the socket check and again after
## its environment is read (`KERN_PROCARGS2`), since darwin has no
## descriptor that pins a process.
##
## REMOTE BUILDERS. The hook takes the place of Nix's own remote-builder
## hook (`nix __build-remote`, the default `build-hook`), so it chains to
## it: a derivation this host CANNOT build locally goes to a child
## `nix __build-remote`, which decides whether and where to build it
## remotely, and the hook relays the whole conversation; every other
## derivation is admitted by a lease as above. Remote builds take no lease.
##
## * "Cannot build locally" is the worker's own rule (`localBuildResult` in
##   `DerivationBuildingGoal::tryToBuild`,
##   https://github.com/NixOS/nix/blob/2.35.2/src/libstore/build/derivation-building-goal.cc#L397-L435):
##   an `external-builders` entry for the platform makes it local;
##   otherwise `max-jobs = 0`, a platform that is neither `system` nor in
##   `extra-platforms` (unless the builder is `builtin:`), or a required
##   feature missing from the local store's `system-features` makes it
##   remote (`canBuildLocally`). The settings come from the preamble.
## * The child is started at the first such derivation, as the program Nix
##   itself would run (`getNixBin`, `src/nix/self-exe.cc`): `$NIX_BIN_DIR/nix`,
##   else the daemon's own executable (the worker's), else `nix` on `PATH`
##   (`remoteProgramFrom`). It gets the preamble verbatim, the hook's
##   environment, descriptors 4 and 5, and the hook's process group: what
##   Nix gives its hook (`src/libstore/unix/build/hook-instance.cc`).
## * A relayed `try` is answered by the child; the lines it writes before
##   its reply go to the worker unchanged. `# decline-permanently` is
##   answered `# decline` (passing it on would switch off the leases of the
##   local builds too). After `# accept` the hook passes on the machine line
##   and then copies bytes both ways until the child's output ends, and
##   exits with the child's status: the worker gives this hook to that build
##   and starts another for its later `try`s
##   (`DerivationBuildingGoal::buildWithHook`).
## * A child that dies, cannot be written to or misbehaves is killed and
##   reaped, that `try` is declined with a warning, and the next one starts a
##   new child. With no `builders` there is no child: such a derivation is
##   declined, as before.
##
## * At `# accept` the worker gives this hook to the remote build and starts
##   a new hook for its later `try`s. This hook keeps its pending holders
##   and hands them to that next hook (`offerHolders` / `adoptHolders`):
##   over a Unix socket file named after the worker, in a 0700 directory of
##   the daemon's user (`/run/runquota-nix-hook`, darwin
##   `/var/run/runquota-nix-hook`), after both
##   sides check that the peer runs as their own user and is a child of the
##   same worker, passing each holder's two pipe ends by SCM_RIGHTS. The
##   holders' requests stay queued in `runquotad` (the same lease rows). All
##   or nothing; when it cannot happen the holders are ended at the end of
##   the remote build, as before.
##
## WHEN THERE IS NO RUNQUOTAD, builds still run: the hook answers
## `# decline`, says once per build operation that the builds are unadmitted,
## and tries the daemon again after `UnavailableRetryMillis`.
##
## SECURITY, in one list (each item is a rule the code below keeps):
##
## * Settings other than `cores`, `max-jobs`, `build-poll-interval`,
##   `store` and the six that decide where a derivation is built (`system`,
##   `extra-platforms`, `system-features`, `experimental-features`,
##   `external-builders`, `builders`) are drained through a fixed scratch
##   buffer and never become a string; nothing this program writes (to the
##   worker, to a holder, to argv or to an environment) contains a setting.
##   The one exception is the remote-builder child, which gets the
##   preamble verbatim, as Nix would give it to its own hook: the bytes are
##   kept in memory only while `builders` is set, at most `PreambleLimit`,
##   and cleared when the hook exits.
## * Every length read from the worker is bounded; a string over its bound
##   is skipped, not allocated, so the stream never loses its place. A
##   stream that cannot be followed is answered `# decline-permanently`.
## * Every `try` is answered; an error deciding it answers `# decline`.
## * The environment read from a client process is that of a process whose
##   real uid is the kernel's owner of the client socket, read through a
##   pinned `/proc/<pid>` directory (darwin: a process whose start time is
##   the same before the socket check and after the read), bounded, and
##   only three variables are kept (the group name validated as a session
##   group name).
## * The privilege drop is setgroups, setgid, setuid, in that order, with
##   the group list of `holderGroupList`: the endpoint's group alone or none
##   on Linux; the gid first, then the endpoint's group, on darwin, where an
##   empty list means `{0}`. The endpoint's group is the one that owns the
##   directory of the hook's own endpoint, kept exactly when the requester
##   is a member of it (`endpointGroupFor`). Any failure stops the holder
##   before it connects; the result is checked (Linux: all four uids and
##   gids, exactly that group list, no capabilities; darwin: the real,
##   effective and saved ids and exactly that group list; and setuid(0)
##   refused); a root hook that knows the uid but not the gid drops to
##   `NoGroupGid`, never keeps root's group.
## * A holder closes every file descriptor it inherited past standard
##   input, output and error before it does anything else.
## * The watcher, which keeps the hook's credential, takes input only from
##   the hook (the `extend`, `claim` and `confirmed` lines, bounded) and
##   from the kernel; it writes nothing to the hook, opens nothing but the
##   worker's `/proc` entries (Linux) and takes no lock; its only effects
##   are lines to its own lease holder (`extend` before the claim, the
##   claim, `held`, warnings, how it decided), the end of that pipe, and
##   killing that child. A lease holder honours `extend` only within
##   `RelayExtensionMillis` past its unclaimed time (`waitForClaim`).
## * No file is written, and no path is created, but the holder handoff's
##   directory, socket and lock file (`handoffDirProblem`); the only
##   files read are `/proc` entries, the derivation (a regular file,
##   bounded) and a machines file `builders` names.
## * The holder handoff takes part only with a peer that the kernel says
##   runs as this process's user and whose parent is this hook's worker
##   (`handoffPeerProblem`); what it sends and adopts is each holder's
##   derivation path, event and buffered output (bounded) and its two pipe
##   ends. Only the daemon's user can enter the directory, so no other user
##   can take the name or connect (an abstract name, used until review, has
##   no permissions).
##
## PLATFORMS. The hook and its holder are POSIX code (process groups, `poll`
## on pipes, the privilege drop). The requester lookup and the release probe
## are Linux (`sock_diag`, `/proc`) and darwin (`libproc`, `sysctl`, see
## `nix_hook_darwin`). Elsewhere on POSIX the lookup reports the requester
## unknown and the release probe cannot tell (so a claimed lease goes back
## after `UnknownReleaseMillis`). Where there is no POSIX -- Windows, which
## has no `nix-daemon` build hook -- only the portable parts are compiled
## (the wire format, the settings, the derivation, `fdinfo` and
## `KERN_PROCARGS2` parsers, the session and credential checks), and the
## verb refuses, naming the platform, with a non-zero exit
## (`runNixBuildHook`).

import std/[algorithm, json, monotimes, os, osproc, streams, strtabs,
  strutils, tables, times, uri]

when defined(posix):
  import std/posix

when defined(macosx):
  import nix_hook_darwin

import runquota_client
from runquota_ipc import defaultEndpoint, rendezvousPolicy,
  endpointDirectoryTrust, rendezvousPrivate, trustOk
import runquota_core

const
  HookVerb* = "nix-build-hook"
  HoldFlag* = "--hold"
  ProbeMillis* = 100
    ## How often a holder's watcher looks at the worker's descriptors.
  UnknownReleaseMillis* = 30_000
    ## How long a claimed holder keeps a lease whose locks it cannot see
    ## (the worker's descriptors cannot be read) before it gives it back.
  TestClaimDelayEnvVar* = "RUNQUOTA_NIX_HOOK_TEST_CLAIM_DELAY_MILLIS"
    ## TEST-ONLY. In the hook's environment (the daemon's), how long its
    ## holders wait before confirming a claim (clamped to 5 s), so that a
    ## test can make a confirmation late. The hook warns the client on
    ## every build operation while a delay applies: a delay past
    ## `ClaimConfirmMillis` postpones every build.
  TestKillDelayEnvVar* = "RUNQUOTA_NIX_HOOK_TEST_KILL_DELAY_MILLIS"
    ## TEST-ONLY. In the hook's environment, how long the hook waits before
    ## it kills a holder whose confirmation was late (clamped to 5 s), so
    ## that a test can let that holder confirm, and its watcher see the
    ## lock held, before the kill. Warned about like the claim delay.
  TestHostCpusEnvVar* = "RUNQUOTA_NIX_HOOK_TEST_HOST_CPUS"
    ## TEST-ONLY. In the hook's environment (the daemon's), a positive
    ## integer taken as this host's CPU count (`hostCpuCount`), so that a
    ## test needing more queued holders than the host has CPUs (the hook
    ## keeps at most `min(max-jobs, CPUs)` of them) runs the same on a
    ## 3- or 4-CPU CI runner as on a large host. Anything else is ignored.
  UnknownReleaseEnvVar* = "RUNQUOTA_NIX_HOOK_UNKNOWN_RELEASE_MILLIS"
    ## TEST-ONLY. In the hook's environment (the daemon's), a shorter bound
    ## for its holders, so that a test can see the release without waiting
    ## 30 s; it can only shorten the bound, to no less than a second.
  ReleaseMisses* = 3
    ## Consecutive free probes before a holder decides the build has ended.
    ## The lease therefore outlives its build by at most
    ## `ProbeMillis * ReleaseMisses` (300 ms) plus one probe.
  ImmediateGrantMillis* = 250
    ## How long the hook waits, on the first try of a derivation, for its
    ## holder's first answer before it postpones. A free host then admits
    ## the build at once instead of one `build-poll-interval` later.
  ClaimConfirmMillis* = 250
    ## How long the hook waits for a holder to confirm a claim. A holder
    ## that does not (it gave its grant back and exited, or is wedged) is
    ## ended and the derivation is postponed, so a build never runs on a
    ## lease nobody holds.
  RequesterLookupMillis* = 200
    ## The bound on finding the client process (once per build operation).
    ## Past it the lease goes to the requester's `interactive` group.
  UnavailableRetryMillis* = 10_000
    ## After no daemon was reached, how long builds are declined unadmitted
    ## before the hook tries the daemon again.
  HolderGrantPollMillis* = 200
    ## How often a queued holder asks the daemon for its grant
    ## (`GrantNext`). A grant is used at the derivation's next `try`, which
    ## is at least a second away, so polling faster only loads the daemon.
  DefaultHookMemoryPerSlot* = 512'u64 * 1024'u64 * 1024'u64
    ## The memory reserved per CPU of a build lease (the jobserver's figure:
    ## Nix says nothing about a build's memory).
  NoGroupGid* = 65534
    ## The kernel's overflow gid (`nogroup`): what a root holder takes as its
    ## group when the requester's gid is unknown. It grants nothing. (macOS
    ## names no group 65534; a gid no group has grants nothing there too.)
  SettingNameLimit* = 256
  SettingValueLimit* = 4096
  ExternalBuildersLimit* = 64 * 1024
    ## Bound on the `external-builders` setting (JSON, a list of programs).
  PlatformLimit* = 256
    ## Bound on a platform name in a `try` (`x86_64-linux`).
  FeatureNameLimit* = 1024
    ## Bound on one required feature in a `try`.
  PreambleLimit* = 16 * 1024 * 1024
    ## Bound on the settings preamble kept for the remote-builder child; a
    ## larger one turns the chain off for that build operation.
  RemoteLineLimit* = 1024 * 1024
    ## Bound on one line from the remote-builder child; a longer one is
    ## misbehaviour (the child is killed and that `try` declined).
  RemoteDrainMillis* = 2000
    ## At the end of a build operation, how long the hook waits for an idle
    ## remote-builder child to exit after its input closes, before it kills
    ## it.
  OverBoundBuilders = "(over the bound)"
    ## What `builders` reads as when it is over its bound: still machines.
  MachinesFileLimit* = 1024 * 1024
    ## Bound on a machines file (`builders = @<file>`) read to see whether
    ## it names a machine; a larger one is taken to name one.
  MachinesDepthLimit* = 16
    ## Bound on `@file` nesting (Nix has none: a file that names itself
    ## recurses until Nix fails); deeper is taken to name a machine.
  RemoteExitWaitMillis* = 500
    ## After the child's output ends, how long the hook waits for it to
    ## exit before it kills it: the 500 ms Nix 2.35 gives its own hook
    ## between SIGTERM and SIGKILL (`HookInstance`, `pid.setKillTimeout`).
  RelayExtensionMillis* = 300_000
    ## How much longer than its unclaimed time a granted holder keeps its
    ## grant while the hook is busy relaying a `try` to the remote builder
    ## (it tells its holders `extend` every `ExtendTickMillis`). A bound, so
    ## a remote builder that never answers cannot pin a lease: 5 min covers
    ## two connection attempts that time out at the TCP level (Linux gives
    ## up a connect after about 127 s, `tcp_syn_retries` = 6, and ssh sets
    ## no ConnectTimeout by default), after which the grant goes back and
    ## the derivation queues again.
  ExtendTickMillis* = 1000
    ## How often the hook tells its granted holders `extend` while it waits
    ## on the remote builder. Below the shortest unclaimed time (3 s, at
    ## `build-poll-interval = 1`).
  RemoteHookArg* = "__build-remote"
    ## The argument that makes `nix` run its remote-builder hook
    ## (`src/nix/main.cc`).
  ChainSettings* = ["system", "extra-platforms", "system-features",
    "experimental-features", "external-builders", "builders"]
    ## The settings that decide whether a derivation can be built here
    ## (`canBuildLocally`) and whether there is a remote builder to ask.
  DrvPathLimit* = 4096
  FeatureCountLimit* = 1 shl 16
  DrvFileLimit* = 16 * 1024 * 1024
    ## Bound on a derivation file read for its outputs.
  EnvironLimit* = 4 * 1024 * 1024
    ## Bound on a client's `/proc/<pid>/environ` (Linux caps the strings
    ## passed to `execve` at a quarter of the stack limit; 4 MiB is far above
    ## any real environment).
  SessionValueLimit* = 64
    ## Bound on the priority and cache-TTL values taken from a client.
  ClaimLineLimit* = 1024 * 1024
    ## Bound on one `claim` line from the hook to a holder's watcher
    ## (a worker pid and one lock path per output, each path at most
    ## `DrvPathLimit` plus an output name).
  HolderLineLimit* = 4096
    ## Bound on one line from a holder to the hook.
  WatcherReapMillis* = 10_000
    ## How long a watcher waits for its lease holder to give its
    ## lease back and exit before it kills it.
  SessionVars* = [SessionGroupEnvVar, SessionPriorityEnvVar,
    SessionCacheTtlEnvVar]
  HolderEndpointVars* = ["RUNQUOTA_SOCKET", "RUNQUOTA_ENDPOINT_SCOPE",
    "RUNQUOTA_ENDPOINT_OWNER_UID", "RUNQUOTA_ENDPOINT_GROUP",
    "RUNQUOTA_HANDSHAKE_TIMEOUT_MS"]
    ## The only variables of the hook's (the daemon's) environment a holder
    ## gets: the ones `connectDefault` reads to find and trust the endpoint.

# ---------------------------------------------------------------------------
# The Nix serialisation the worker writes to the hook
# ---------------------------------------------------------------------------
#
# Nix's `Sink`/`Source` format (src/libutil/serialise.cc): an integer is a
# little-endian u64; a string is its length as an integer, its bytes, and
# zero padding to a multiple of eight; a list of strings is a count and the
# strings.

proc readWireU64*(input: Stream): uint64 =
  ## One integer. Raises `EOFError` at end of input.
  var buffer: array[8, uint8]
  if input.readData(addr buffer[0], 8) != 8:
    raise newException(EOFError, "end of the worker's input")
  for i in countdown(7, 0):
    result = (result shl 8) or uint64(buffer[i])

proc wirePadding(length: uint64): int =
  int((8'u64 - length mod 8'u64) mod 8'u64)

proc drainWire(input: Stream; count: uint64) =
  ## Reads and discards `count` bytes through a fixed buffer, which is
  ## cleared afterwards: what is drained (a credential, say) never becomes a
  ## string and does not stay in memory.
  var scratch: array[4096, uint8]
  var remaining = count
  try:
    while remaining > 0'u64:
      let chunk = int(min(remaining, uint64(scratch.len)))
      if input.readData(addr scratch[0], chunk) != chunk:
        raise newException(EOFError, "end of the worker's input")
      remaining -= uint64(chunk)
  finally:
    zeroMem(addr scratch[0], scratch.len)

proc skipWireString*(input: Stream) =
  ## Skips one string, of any length, without keeping it.
  let length = input.readWireU64()
  input.drainWire(length)
  input.drainWire(uint64(wirePadding(length)))

proc readWireString*(input: Stream; value: var string; limit: int): bool =
  ## One string, into `value`, when it is at most `limit` bytes. A longer
  ## one is skipped (false, `value` empty): the stream stays in step and
  ## nothing of that size is allocated.
  let length = input.readWireU64()
  value = ""
  if length > uint64(limit):
    input.drainWire(length)
    input.drainWire(uint64(wirePadding(length)))
    return false
  value = newString(int(length))
  if length > 0 and input.readData(addr value[0], int(length)) != int(length):
    raise newException(EOFError, "end of the worker's input")
  input.drainWire(uint64(wirePadding(length)))
  true

proc wireU64*(value: uint64): string =
  ## The encoding of one integer (the tests write the worker's side).
  result = newString(8)
  for i in 0 ..< 8:
    result[i] = char((value shr (8 * i)) and 0xff)

proc wireString*(value: string): string =
  result = wireU64(uint64(value.len)) & value
  let padding = (8 - value.len mod 8) mod 8
  result.add(repeat('\0', padding))

proc wireStrings*(values: openArray[string]): string =
  result = wireU64(uint64(values.len))
  for value in values: result.add(wireString(value))

# ---------------------------------------------------------------------------
# Settings, widths and derivations
# ---------------------------------------------------------------------------

type
  HookSettings* = object
    ## The settings this hook reads from the worker's preamble; nothing else
    ## of the preamble is parsed (the raw preamble, kept only for the
    ## remote-builder child, is not part of this object).
    cores*: int            ## `cores`; 0 means every CPU.
    maxJobs*: int          ## `max-jobs`; 0 means no local builds.
    pollIntervalSecs*: int ## `build-poll-interval`, at least 1.
    store*: string         ## `store`, to find the real store directory.
    system*: string        ## `system`; "" when the preamble has none.
    extraPlatforms*: seq[string]       ## `extra-platforms`.
    systemFeatures*: seq[string]       ## `system-features`.
    systemFeaturesKnown*: bool         ## The preamble carried it.
    experimentalFeatures*: seq[string] ## `experimental-features`.
    externalBuilderSystems*: seq[string]
      ## Every platform an `external-builders` entry lists.
    builders*: string      ## `builders`, raw.
    hasMachines*: bool
      ## `builders` names at least one machine, as `nix __build-remote`
      ## reads it (`buildersHaveMachines`); set by the two-argument
      ## `readHookSettings`.
    platformUnknown*: bool
      ## `extra-platforms` or `external-builders` could not be read (over
      ## its bound, or not the JSON Nix writes): the platform is then not
      ## judged, and a derivation stays local as far as its platform goes.
    preambleTooLarge*: bool
      ## `builders` is set but the preamble was over `PreambleLimit`, so it
      ## was not kept and no remote builder can be started.

  DrvOutput* = object
    name*: string
    path*: string  ## Empty for an output whose path is not known yet.

  TryRequest* = object
    amWilling*: bool
    drvPath*: string   ## Empty when the worker sent one over `DrvPathLimit`.
    platform*: string  ## The derivation's platform (`drv->platform`).
    features*: seq[string]
      ## The derivation's required features (`getRequiredSystemFeatures`).
    relayable*: bool
      ## Every field was within its bound, so the request can be written to
      ## the remote-builder child exactly as the worker wrote it.

proc parseNixInt(value: string; fallback, low, high: int): int =
  ## A setting's integer, clamped to `low .. high`; anything that does not
  ## parse keeps the fallback. (Nix writes `max-jobs = auto` as the CPU
  ## count already.) The clamp is what keeps a client's `cores = 10^18` from
  ## overflowing the width arithmetic below.
  try: clamp(parseInt(value.strip()), low, high)
  except ValueError: fallback

const NixSeparators = {' ', '\t', '\n', '\r'}
  ## What Nix splits a set setting on (`tokenizeString`'s default,
  ## `src/libutil/include/nix/util/strings.hh`) and what its `trim` removes
  ## (`src/libutil/util.cc`): not `\v` or `\f`, which Nim's `Whitespace`
  ## includes.

proc nixTokens*(value: string): seq[string] =
  ## A set setting's members as Nix reads them (`BaseSetting<StringSet>::
  ## parse`, `tokenizeString`).
  for token in value.split(NixSeparators):
    if token.len > 0: result.add(token)

proc externalBuilderSystemsOf(value: string; systems: var seq[string]): bool =
  ## The platforms the `external-builders` setting lists: its value is the
  ## JSON the worker serialises, `[{"systems": [...], "program": ..., ...}]`
  ## (https://nix.dev/manual/nix/latest/command-ref/conf-file.html#conf-external-builders).
  ## False when it is not that shape (an empty value is Nix's default, no
  ## external builder).
  systems = @[]
  if value.strip().len == 0: return true
  try:
    let node = parseJson(value)
    if node.kind != JArray: return false
    for entry in node:
      if entry.kind != JObject: return false
      if entry.hasKey("systems"):
        if entry["systems"].kind != JArray: return false
        for system in entry["systems"]:
          if system.kind != JString: return false
          systems.add(system.getStr())
    true
  except CatchableError:
    false

proc readSettingsFrom(input: Stream): HookSettings =
  ## The preamble's settings. Only `cores`, `max-jobs`,
  ## `build-poll-interval`, `store` and `ChainSettings` are parsed; every
  ## other value (credentials among them) is drained without being stored.
  result = HookSettings(cores: 0, maxJobs: 1, pollIntervalSecs: 5)
  var name, value: string
  while input.readWireU64() != 0'u64:
    if not input.readWireString(name, SettingNameLimit) or
        (name notin ["cores", "max-jobs", "build-poll-interval", "store"] and
         name notin ChainSettings):
      input.skipWireString()
      continue
    let limit = if name == "external-builders": ExternalBuildersLimit
                else: SettingValueLimit
    if not input.readWireString(value, limit):
      # Over its bound. A `builders` that long is still a list of
      # machines; platforms that cannot be read are not judged
      # (`platformUnknown`); anything else is left at its default.
      case name
      of "builders": result.builders = OverBoundBuilders
      of "extra-platforms", "external-builders": result.platformUnknown = true
      else: discard
      continue
    case name
    of "cores": result.cores = parseNixInt(value, 0, 0, 1 shl 20)
    of "max-jobs": result.maxJobs = parseNixInt(value, 1, 0, 1 shl 20)
    of "build-poll-interval":
      result.pollIntervalSecs = parseNixInt(value, 5, 1, 3600)
    of "store": result.store = value
    of "system": result.system = value
    of "extra-platforms": result.extraPlatforms = nixTokens(value)
    of "system-features":
      result.systemFeatures = nixTokens(value)
      result.systemFeaturesKnown = true
    of "experimental-features":
      result.experimentalFeatures = nixTokens(value)
    of "external-builders":
      if not externalBuilderSystemsOf(value, result.externalBuilderSystems):
        result.platformUnknown = true
    of "builders": result.builders = value   # read as Nix reads it
    else: discard

proc readHookSettings*(input: Stream): HookSettings =
  ## Reads the preamble without keeping it (`readSettingsFrom`).
  readSettingsFrom(input)

# ---------------------------------------------------------------------------
# The preamble's bytes: a buffer that never frees an unzeroed copy
# ---------------------------------------------------------------------------

type
  SecretRelease* = proc (p: pointer; n: int) {.nimcall, raises: [], tags: [].}
    ## Gives a buffer's memory back (`dealloc`); injectable so a test can
    ## check that every byte was zeroed first.
  SecretBuffer* = ref object
    ## Bytes that carry credentials (the settings preamble: `access-tokens`,
    ## `netrc-file`, ...). Its memory is allocated by hand: growing copies
    ## into a new block and ZEROES the old one before giving it back, and
    ## `wipe` zeroes the last one, so no unzeroed copy is ever freed (a
    ## growing `string` would hand its old blocks back as they are).
    data: pointer
    cap: int
    used: int
    release: SecretRelease
    registered: bool

type
  SecretView = object
    ## What the signal-time wipe zeroes: one block, or two while the buffer
    ## grows (the old block and the new one the bytes are being copied
    ## into). Immutable once published (`publishSecret`).
    data: pointer
    cap: int
    data2: pointer
    cap2: int

var secretView {.global.}: ptr SecretView
  ## The registered buffer's block for the signal-time wipe, published as
  ## ONE pointer to an immutable `SecretView` with a release store and read
  ## with an acquire load, so a handler never sees a block paired with
  ## another block's size, whatever the compiler or CPU reorders.

proc publishSecret(data: pointer; cap: int; data2: pointer = nil;
                   cap2 = 0) =
  ## Replaces the published view. The old one is freed after the store: a
  ## signal handler runs on this thread, to completion, so none can be
  ## reading it then.
  var view: ptr SecretView = nil
  if data != nil or data2 != nil:
    view = cast[ptr SecretView](alloc0(sizeof(SecretView)))
    view.data = data
    view.cap = cap
    view.data2 = data2
    view.cap2 = cap2
  let old = atomicLoadN(addr secretView, ATOMIC_ACQUIRE)
  atomicStoreN(addr secretView, view, ATOMIC_RELEASE)
  if old != nil: dealloc(old)

proc defaultRelease(p: pointer; n: int) {.nimcall, raises: [], tags: [].} =
  dealloc(p)

proc newSecretBuffer*(release: SecretRelease = defaultRelease): SecretBuffer =
  SecretBuffer(release: release)

proc len*(buffer: SecretBuffer): int =
  if buffer == nil: 0 else: buffer.used

proc add*(buffer: SecretBuffer; bytes: pointer; count: int) =
  if count <= 0: return
  if buffer.used + count > buffer.cap:
    var cap = max(4096, buffer.cap * 2)
    while cap < buffer.used + count: cap *= 2
    let fresh = alloc0(cap)
    let old = buffer.data
    let oldCap = buffer.cap
    # While both blocks hold the bytes, the signal-time wipe zeroes both:
    # the view names the new block before anything is copied into it (the
    # fence keeps the copy from being moved above the publication), and
    # the old block is zeroed while it is still named, before the view
    # drops it.
    if buffer.registered:
      publishSecret(old, oldCap, fresh, cap)
      atomicSignalFence(ATOMIC_SEQ_CST)
    if buffer.used > 0: copyMem(fresh, old, buffer.used)
    buffer.data = fresh
    buffer.cap = cap
    if old != nil:
      zeroMem(old, oldCap)
    if buffer.registered:
      atomicSignalFence(ATOMIC_SEQ_CST)
      publishSecret(fresh, cap)
    if old != nil:
      buffer.release(old, oldCap)
  copyMem(cast[pointer](cast[int](buffer.data) + buffer.used), bytes, count)
  buffer.used += count

proc add*(buffer: SecretBuffer; text: string) =
  if text.len > 0: buffer.add(unsafeAddr text[0], text.len)

proc bytes*(buffer: SecretBuffer): pointer =
  ## The bytes, for writing them out; nil when empty.
  if buffer == nil: nil else: buffer.data

proc contents*(buffer: SecretBuffer): string =
  ## A copy of the bytes. For tests only: the hook never copies them.
  if buffer.len > 0:
    result = newString(buffer.used)
    copyMem(addr result[0], buffer.data, buffer.used)

proc wipe*(buffer: SecretBuffer) =
  ## Zeroes the bytes and gives the memory back.
  if buffer == nil: return
  # Zeroed while still published, so a SIGTERM in between finds nothing
  # left unzeroed; unpublished before the memory is given back.
  if buffer.data != nil:
    zeroMem(buffer.data, buffer.cap)
  if buffer.registered:
    publishSecret(nil, 0)
    buffer.registered = false
  if buffer.data != nil:
    buffer.release(buffer.data, buffer.cap)
  buffer.data = nil
  buffer.cap = 0
  buffer.used = 0

proc registerForSignals*(buffer: SecretBuffer) =
  ## Makes this the buffer `wipeRegisteredSecret` zeroes (one at a time).
  buffer.registered = true
  publishSecret(buffer.data, buffer.cap)

proc wipeRegisteredSecret*() =
  ## Zeroes the registered buffer in place: what the hook's SIGTERM handler
  ## does before the hook dies (`installSecretWipe`). Only a store loop, so
  ## it is safe in a signal handler.
  let view = atomicLoadN(addr secretView, ATOMIC_ACQUIRE)
  if view != nil:
    if view.data != nil:
      let data = cast[ptr UncheckedArray[uint8]](view.data)
      for i in 0 ..< view.cap:
        data[i] = 0
    if view.data2 != nil:
      let data = cast[ptr UncheckedArray[uint8]](view.data2)
      for i in 0 ..< view.cap2:
        data[i] = 0

type
  CaptureStream = ref object of Stream
    ## Reads through `inner` and keeps a copy of every byte read in
    ## `captured`, up to `limit` (past it, the copy is wiped and `overflow`
    ## set).
    inner: Stream
    captured: SecretBuffer
    limit: int
    overflow: bool

proc clearSecret*(text: var string) =
  ## Overwrites `text` before it is dropped. A string that still shares a
  ## literal's storage is made its own first (`prepareMutation`), so the
  ## literal is never written.
  if text.len > 0:
    prepareMutation(text)
    zeroMem(addr text[0], text.len)
  text = ""

proc captureReadData(s: Stream; buffer: pointer; bufLen: int): int {.
    nimcall, raises: [Defect, IOError, OSError], tags: [ReadIOEffect],
    gcsafe.} =
  let capture = CaptureStream(s)
  result = capture.inner.readData(buffer, bufLen)
  if result > 0 and not capture.overflow:
    if capture.captured.len + result > capture.limit:
      capture.overflow = true
      {.cast(gcsafe).}:
        capture.captured.wipe()
    else:
      {.cast(gcsafe).}:
        capture.captured.add(buffer, result)

proc buildersHaveMachines*(builders: string): bool

proc readHookSettings*(input: Stream; preamble: var SecretBuffer):
    HookSettings =
  ## Reads the preamble and, when `builders` names at least one machine as
  ## `nix __build-remote` reads it (`buildersHaveMachines`), keeps its bytes
  ## verbatim in `preamble` for the remote-builder child (the stream Nix
  ## writes to its own hook, `HookInstance::HookInstance`). `preamble` is
  ## empty otherwise, and when the preamble is over `PreambleLimit`
  ## (`preambleTooLarge` then says so).
  if preamble == nil: preamble = newSecretBuffer()
  preamble.wipe()
  let capture = CaptureStream(inner: input, limit: PreambleLimit,
    captured: newSecretBuffer(preamble.release))
  capture.readDataImpl = captureReadData
  # Covered by the signal-time wipe from its first byte (the hook installs
  # the SIGTERM handler before it reads the preamble).
  capture.captured.registerForSignals()
  try:
    result = readSettingsFrom(capture)
  except CatchableError:
    capture.captured.wipe()
    raise
  # `OverBoundBuilders` is itself an entry, so it names a machine.
  result.hasMachines = buildersHaveMachines(result.builders)
  if not result.hasMachines:
    capture.captured.wipe()
  elif capture.overflow:
    result.preambleTooLarge = true
  else:
    preamble = capture.captured

proc readTry*(input: Stream; request: var TryRequest): bool =
  ## The next request. False at end of input or on anything but `try`, which
  ## both mean the worker is done with the hook. Raises `ValueError` when
  ## the stream can no longer be followed (a feature list longer than
  ## `FeatureCountLimit`). A field over its bound is skipped and makes the
  ## request not `relayable`.
  var word: string
  try:
    if not input.readWireString(word, 16):
      return false
  except EOFError:
    return false
  if word != "try":
    return false
  request.relayable = true
  request.amWilling = input.readWireU64() != 0'u64
  if not input.readWireString(request.platform, PlatformLimit):
    request.relayable = false
  if not input.readWireString(request.drvPath, DrvPathLimit):
    request.drvPath = ""
    request.relayable = false
  let features = input.readWireU64()
  if features > uint64(FeatureCountLimit):
    raise newException(ValueError, "list of " & $features & " features")
  request.features = @[]
  var feature = ""
  for _ in 0'u64 ..< features:
    if input.readWireString(feature, FeatureNameLimit):
      request.features.add(feature)
    else:
      request.relayable = false
  true

proc tryWire*(request: TryRequest): string =
  ## A `try` in the worker's encoding (`tryBuildHook`: the word, whether it
  ## would build locally now, the platform, the derivation and the required
  ## features), as the hook relays it to the remote-builder child.
  wireString("try") & wireU64(if request.amWilling: 1 else: 0) &
    wireString(request.platform) & wireString(request.drvPath) &
    wireStrings(request.features)

proc hostCpuCount*(): int =
  ## What Nix gives a build when `cores = 0`
  ## (`Settings::getDefaultCores`: the CPUs this process may run on).
  ## `TestHostCpusEnvVar`, when set to a positive integer, stands in for
  ## the count (test-only).
  let forced = getEnv(TestHostCpusEnvVar)
  if forced.len > 0:
    try:
      let n = parseInt(forced)
      if n > 0: return n
    except ValueError:
      discard
  max(1, countProcessors())

proc leaseCpusFor*(cores, hostCpus: int): int =
  ## The lease width for a build: the `NIX_BUILD_CORES` the daemon will give
  ## it (https://nix.dev/manual/nix/latest/command-ref/conf-file.html#conf-cores),
  ## capped at the host's CPUs, which is all a build can use.
  let host = max(1, hostCpus)
  if cores <= 0 or cores > host: host else: cores

proc parseAtermString(text: string; pos: var int): string =
  ## One ATerm string literal starting at `pos` (a `"`), with Nix's escapes
  ## (`\"`, `\\`, `\n`, `\r`, `\t`).
  if pos >= text.len or text[pos] != '"':
    raise newException(ValueError, "expected a string at " & $pos)
  inc pos
  while pos < text.len:
    let c = text[pos]
    if c == '"':
      inc pos
      return
    if c == '\\':
      inc pos
      if pos >= text.len: break
      case text[pos]
      of 'n': result.add('\n')
      of 'r': result.add('\r')
      of 't': result.add('\t')
      else: result.add(text[pos])
    else:
      result.add(c)
    inc pos
  raise newException(ValueError, "unterminated string")

proc expectChar(text: string; pos: var int; c: char) =
  if pos >= text.len or text[pos] != c:
    raise newException(ValueError, "expected '" & $c & "' at " & $pos)
  inc pos

proc parseDrvOutputs*(text: string): seq[DrvOutput] =
  ## The outputs of a derivation in Nix's ATerm form
  ## (https://nix.dev/manual/nix/latest/protocols/derivation-aterm.html):
  ## `Derive([("out","/nix/store/…","",""),…],…` or the versioned
  ## `DrvWithVersion("xp-dyn-drv",[…],…`.
  var pos = 0
  if text.startsWith("Derive("):
    pos = "Derive(".len
  elif text.startsWith("DrvWithVersion("):
    pos = "DrvWithVersion(".len
    discard parseAtermString(text, pos)
    expectChar(text, pos, ',')
  else:
    raise newException(ValueError, "not a derivation")
  expectChar(text, pos, '[')
  while pos < text.len and text[pos] != ']':
    if text[pos] == ',': inc pos
    expectChar(text, pos, '(')
    var output = DrvOutput(name: parseAtermString(text, pos))
    expectChar(text, pos, ',')
    output.path = parseAtermString(text, pos)
    expectChar(text, pos, ',')
    discard parseAtermString(text, pos)
    expectChar(text, pos, ',')
    discard parseAtermString(text, pos)
    expectChar(text, pos, ')')
    result.add(output)
  expectChar(text, pos, ']')

proc storeUriParam(store, key: string): string =
  ## A `key=value` parameter of a store URI (`local?root=/x`), or "".
  let query = store.find('?')
  if query < 0: return ""
  for part in store[query + 1 .. ^1].split('&'):
    let eq = part.find('=')
    if eq > 0 and part[0 ..< eq] == key:
      return decodeUrl(part[eq + 1 .. ^1])
  ""

proc realStorePath*(logicalPath, store: string): string =
  ## Where a store path is on disk (`LocalFSStore::toRealPath`): under
  ## `real=` when the store names one, under `root=` + the store directory
  ## when it is a chroot store, and the logical path otherwise.
  let real = storeUriParam(store, "real")
  if real.len > 0:
    return real / extractFilename(logicalPath)
  let root = storeUriParam(store, "root")
  if root.len > 0:
    return root & logicalPath
  logicalPath

proc outputLockPaths*(drvPath: string; outputs: openArray[DrvOutput];
                      store: string): seq[string] =
  ## The files the worker locks before it builds a derivation
  ## (`DerivationBuildingGoal::tryToBuild`'s `lockFiles` and
  ## `PathLocks::lockPaths`, which adds `.lock`): `<real output>.lock` for
  ## an output whose path is known, `<real drv>.<output>.lock` otherwise.
  for output in outputs:
    if output.path.len > 0:
      result.add(realStorePath(output.path, store) & ".lock")
    else:
      result.add(realStorePath(drvPath, store) & "." & output.name & ".lock")

# ---------------------------------------------------------------------------
# Remote builders: can this host build a derivation?
# ---------------------------------------------------------------------------

proc skipAterm(text: string; pos: var int; depth = 0) =
  ## Skips one ATerm value at `pos`: a string, a list `[...]` or a tuple
  ## `(...)` of values. Nesting is bounded, so a hostile file cannot
  ## exhaust the stack.
  if depth > 64:
    raise newException(ValueError, "nested too deeply")
  if pos >= text.len:
    raise newException(ValueError, "unexpected end")
  case text[pos]
  of '"':
    discard parseAtermString(text, pos)
  of '[', '(':
    let close = if text[pos] == '[': ']' else: ')'
    inc pos
    var first = true
    while pos < text.len and text[pos] != close:
      if not first: expectChar(text, pos, ',')
      first = false
      skipAterm(text, pos, depth + 1)
    expectChar(text, pos, close)
  else:
    raise newException(ValueError, "unexpected '" & $text[pos] & "' at " &
      $pos)

proc drvBuilder*(text: string): string =
  ## The builder of a derivation in Nix's ATerm form
  ## (https://nix.dev/manual/nix/latest/protocols/derivation-aterm.html):
  ## the fifth field of `Derive(outputs, inputDrvs, inputSrcs, platform,
  ## builder, args, env)`, or of the fields after the version string of
  ## `DrvWithVersion(...)`. Raises `ValueError` on anything else.
  var pos = 0
  if text.startsWith("Derive("):
    pos = "Derive(".len
  elif text.startsWith("DrvWithVersion("):
    pos = "DrvWithVersion(".len
    discard parseAtermString(text, pos)
    expectChar(text, pos, ',')
  else:
    raise newException(ValueError, "not a derivation")
  for _ in 0 ..< 4:        # outputs, input derivations, sources, platform
    skipAterm(text, pos)
    expectChar(text, pos, ',')
  parseAtermString(text, pos)

proc localStoreFeatures*(settings: HookSettings):
    tuple[known: bool, features: seq[string]] =
  ## The local store's system features, as the worker sees them
  ## (`worker.store.config.systemFeatures`): the store URI's own
  ## `system-features` parameter when it names one; else the
  ## `system-features` setting plus `ca-derivations` and `recursive-nix`
  ## when those experimental features are on
  ## (`Store::Config::getDefaultSystemFeatures`, `src/libstore/store-api.cc`).
  ## Not known when the preamble carried neither.
  let fromUri = storeUriParam(settings.store, "system-features")
  if fromUri.len > 0:
    return (true, nixTokens(fromUri))
  if not settings.systemFeaturesKnown:
    return (false, @[])
  result = (true, settings.systemFeatures)
  for (experimental, feature) in [("ca-derivations", "ca-derivations"),
      ("recursive-nix", "recursive-nix"),
      # Added in Nix 2.36.0 (`drvFeatureBuilderRpcV0`, commit 55eea4554):
      # absent from 2.34, 2.35 and Determinate 3.21.9, whose workers never
      # have it, so judging it present here only keeps such a derivation
      # local on those, where it then fails as without RunQuota.
      ("dynamic-derivations", "builder-rpc-v0")]:
    if experimental in settings.experimentalFeatures and
        feature notin result.features:
      result.features.add(feature)

proc canBuildLocally*(settings: HookSettings; platform: string;
                      features: openArray[string];
                      builder: proc (): string): bool =
  ## Whether the worker could build this derivation itself, by its own rule
  ## (`localBuildResult` in `DerivationBuildingGoal::tryToBuild`,
  ## https://github.com/NixOS/nix/blob/2.35.2/src/libstore/build/derivation-building-goal.cc#L397-L435;
  ## the same in Nix 2.34 and Determinate Nix 3.21.9):
  ##
  ## * an external builder for the platform: yes, whatever else holds
  ##   (`findExternalDerivationBuilderIfSupported`);
  ## * `max-jobs = 0`: no;
  ## * a platform that is neither `system` nor in `extra-platforms`: no,
  ##   unless its builder begins `builtin:` (`isBuiltin`). `builder` reads
  ##   it from the derivation, and is called only in that case; when it
  ##   raises, the derivation is kept local (never offloaded on a guess);
  ## * a required feature missing from `localStoreFeatures`: no.
  ##
  ## A setting the preamble did not carry is not judged.
  if platform in settings.externalBuilderSystems:
    return true
  if settings.maxJobs <= 0:
    return false
  if not settings.platformUnknown and settings.system.len > 0 and
      platform != settings.system and
      platform notin settings.extraPlatforms:
    var program = ""
    try:
      program = builder()
    except CatchableError:
      return true
    if not program.startsWith("builtin:"):
      return false
  let local = localStoreFeatures(settings)
  if local.known:
    for feature in features:
      if feature notin local.features:
        return false
  true


type
  LookupClock* = proc (): MonoTime {.closure, gcsafe.}
    ## The requester lookup's clock (`getMonoTime` when nil). A test that
    ## needs the budget to run out hands it a clock that has moved past the
    ## deadline, so the verdict does not depend on how fast this host walks
    ## its processes.
  LookupStep* = proc () {.closure, gcsafe.}
    ## Called before each process the lookup examines: a test's injected
    ## delay, to prove a case does not depend on the walk's speed.

proc defaultLookupClock(): MonoTime = getMonoTime()

when defined(posix):
  proc usableProgram(path: string): bool =
    ## A regular file this process may execute. `/proc/<pid>/exe` of a
    ## process whose executable was deleted reads `<path> (deleted)`.
    if path.len == 0 or path.endsWith(" (deleted)"):
      return false
    var info: Stat
    stat(path.cstring, info) == 0 and S_ISREG(info.st_mode) and
      access(path.cstring, X_OK) == 0

  proc remoteProgramFrom*(nixBinDir, workerExe, onPath: string): string =
    ## The program to run as `nix __build-remote`: the one Nix runs as its
    ## own default `build-hook` (`getNixBin`, `src/nix/self-exe.cc`, made the
    ## default in `src/nix/main.cc`). `$NIX_BIN_DIR/nix` when `NIX_BIN_DIR`
    ## is set (unconditionally, as Nix does: "" when it is not usable);
    ## else the daemon's own executable (`workerExe`, see
    ## `workerExecutable`); else `nix` on `PATH` (`onPath`). "" when none is
    ## a regular executable file.
    if nixBinDir.len > 0:
      let path = nixBinDir / "nix"
      return (if usableProgram(path): path else: "")
    if usableProgram(workerExe): return workerExe
    if usableProgram(onPath): return onPath
    ""

  when defined(macosx):
    proc procPidPath(pid: cint; buffer: pointer; size: uint32): cint {.
      importc: "proc_pidpath", header: "<libproc.h>".}

  proc workerExecutable*(pid: int): string =
    ## The executable of process `pid` (the worker: a fork of `nix-daemon`,
    ## so the daemon's own executable). Linux: the `/proc/<pid>/exe` link;
    ## darwin: `proc_pidpath` (`libproc.h`). "" when it cannot be read.
    when defined(linux):
      try: expandSymlink("/proc" / $pid / "exe")
      except OSError: ""
    elif defined(macosx):
      var buffer = newString(4096)   # PROC_PIDPATHINFO_MAXSIZE
      let n = procPidPath(cint(pid), addr buffer[0], uint32(buffer.len))
      if n <= 0: "" else: buffer[0 ..< n]
    else:
      ""

when defined(posix):
  proc readRegularFile*(path: string; limit: int): string =
    ## A regular file of at most `limit` bytes. Anything else (a FIFO that
    ## would block, a device, a larger file) raises `IOError`.
    let fd = posix.open(path.cstring, O_RDONLY or O_CLOEXEC or O_NONBLOCK)
    if fd < 0:
      raise newException(IOError, "cannot open " & path & ": " &
        osErrorMsg(osLastError()))
    defer: discard posix.close(fd)
    var info: Stat
    if fstat(fd, info) != 0 or not S_ISREG(info.st_mode):
      raise newException(IOError, path & " is not a regular file")
    if info.st_size > Off(limit):
      raise newException(IOError, path & " is larger than " & $limit & " bytes")
    result = newString(int(info.st_size))
    var got = 0
    while got < result.len:
      let n = posix.read(fd, addr result[got], result.len - got)
      if n <= 0: break
      got += n
    result.setLen(got)

proc expandsToMachines(builders: string; depth: int): bool =
  ## Whether `builders` names at least one machine, read as
  ## `expandBuilderLines` reads it (`src/libstore/machines.cc`, the same in
  ## Nix 2.34.0, 2.35.2 and Determinate 3.21.9): newline-separated lines, a
  ## `#` and what follows it dropped, `;`-separated entries, each trimmed;
  ## an empty entry is skipped; `@<path>` is that file's contents, read the
  ## same way, and a file that does not exist is skipped. A file that
  ## cannot be read for another reason (Nix would fail on it), is over
  ## `MachinesFileLimit`, or nests past `MachinesDepthLimit` is taken to
  ## name a machine: the child is then started and says what is wrong.
  for rawLine in builders.split('\n'):
    var line = rawLine
    let hash = line.find('#')
    if hash >= 0: line.setLen(hash)
    for rawEntry in line.split(';'):
      let entry = rawEntry.strip(chars = NixSeparators)
      if entry.len == 0: continue
      if entry[0] != '@': return true
      if depth >= MachinesDepthLimit: return true
      let path = entry[1 .. ^1].strip(chars = NixSeparators)
      when defined(posix):
        var info: Stat
        if stat(path.cstring, info) != 0:
          if osLastError() == OSErrorCode(ENOENT): continue
          return true
        try:
          if expandsToMachines(readRegularFile(path, MachinesFileLimit),
              depth + 1):
            return true
        except IOError:
          return true
      else:
        return true
  false

proc buildersHaveMachines*(builders: string): bool =
  ## Whether `nix __build-remote` would find a machine in `builders`
  ## (`Machine::parseConfig`; with none it answers `# decline-permanently`
  ## before it reads a `try`, `machines.empty()` in `build-remote.cc`).
  ## Nix's default `builders` is `@<conf dir>/machines`, which names none
  ## while that file does not exist.
  expandsToMachines(builders, 0)

# ---------------------------------------------------------------------------
# Lock probes: does the worker still hold a build's lock?
# ---------------------------------------------------------------------------
#
# Both platforms answer from the WORKER'S OWN DESCRIPTORS, never from a
# host-wide list: the worker keeps a lock file open exactly as long as it
# holds Nix's lock on it (`PathLocks`, `src/libstore/unix/pathlocks.cc`: the
# descriptor is kept only once its `flock` succeeded, and closing it is the
# release). Reading another uid's descriptors needs root (darwin) or
# ptrace-read access (Linux), which is why the probe runs in the holder's
# root watcher. A probe answers 1 held, 0 free, -1 not known.

proc fdinfoHoldsWriteFlock*(fdinfo: string): bool =
  ## Whether a Linux `/proc/<pid>/fdinfo/<fd>` lists a write `flock` held
  ## through that open file: a line `lock:\t<id>: FLOCK  ADVISORY  WRITE
  ## <pid> <maj>:<min>:<ino> 0 EOF`. The kernel lists, under `lock:`, the
  ## locks owned by that open file description (`show_fd_locks` in
  ## `fs/locks.c`; https://man7.org/linux/man-pages/man5/proc_pid_fdinfo.5.html),
  ## so a blocked waiter does not appear and each read is one snapshot of
  ## one file's locks, taken under that inode's lock.
  for line in fdinfo.splitLines():
    if not line.startsWith("lock:"): continue
    let fields = line["lock:".len .. ^1].splitWhitespace()
    # <id>: <kind> <class> <type> ...; a waiter would carry `->` at [1].
    if fields.len >= 4 and fields[1] == "FLOCK" and fields[3] == "WRITE":
      return true
  false

when defined(posix):
  proc lockFileIds(paths: openArray[string]): seq[(uint64, uint64)] =
    ## The (device, inode) of each lock file now at its path; a path that
    ## does not exist (Nix unlinks a lock file when it is done) has none.
    for path in paths:
      var info: Stat
      if stat(path.cstring, info) == 0:
        result.add((uint64(cast[uint32](info.st_dev)), uint64(info.st_ino)))

  when defined(macosx):
    proc lockProbe*(paths: openArray[string]; pid: int): int =
      ## Darwin: whether `pid` holds Nix's lock on one of `paths`: 1 held,
      ## 0 free, -1 its descriptors could not all be read. The kernel's
      ## list of `pid`'s descriptors says which files it has open and
      ## whether a `flock` was taken through each (`fileLockProbe`).
      let files = lockFileIds(paths)
      if files.len == 0: return 0
      fileLockProbe(pid, files)

  elif defined(linux):
    proc openatC(dirfd: cint; path: cstring; flags: cint): cint {.
      importc: "openat", header: "<fcntl.h>", varargs.}
    proc readlinkatC(dirfd: cint; path: cstring; buf: cstring;
                     size: csize_t): int {.
      importc: "readlinkat", header: "<unistd.h>".}
    proc fstatatC(dirfd: cint; path: cstring; st: var Stat; flags: cint): cint {.
      importc: "fstatat", header: "<sys/stat.h>".}
    proc fdopendirC(fd: cint): ptr DIR {.
      importc: "fdopendir", header: "<dirent.h>".}
    var ODirectoryC {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint

    type
      LockFileRef* = object
        ## A build lock file as a probe compares it: the paths a descriptor
        ## link may name (the path given, and its directory's real path
        ## joined with its name).
        path*: string
        names*: seq[string]

      ProbeOps* = object
        ## The one injectable step of the probe: `fstatat` through a
        ## descriptor link, so a test can make the descriptor be reused
        ## between the two looks (`lockProbeIn`).
        statAt*: proc (dir: cint; name: string; info: var Stat): cint

    proc systemProbeOps*(): ProbeOps =
      ProbeOps(statAt: proc (dir: cint; name: string; info: var Stat): cint =
        fstatatC(dir, name.cstring, info, 0))

    proc lockFileRefs*(paths: openArray[string]): seq[LockFileRef] =
      ## The names a descriptor link can show for each lock path: the path
      ## itself, and the real path of its directory joined with its name
      ## (the kernel's link is the canonical path; the directory is
      ## resolved, not the file, so a lock file absent at this moment still
      ## resolves through a symlinked store). An unlinked file's link ends
      ## in ` (deleted)` and is not matched: the lock file now at the path
      ## is another file, and Nix's lock on the old one is not the build's.
      for path in paths:
        var file = LockFileRef(path: path, names: @[path])
        try:
          let real = expandFilename(parentDir(path)) / extractFilename(path)
          if real != path: file.names.add(real)
        except OSError:
          discard
        result.add(file)

    proc openWorkerDir*(procRoot: string; pid: int): cint =
      ## THE WORKER, PINNED: a directory descriptor on `<procRoot>/<pid>`
      ## (`/proc/<pid>`), opened at the claim. Every probe reads through it
      ## (`openat`, `readlinkat`, `fstatat`), so a process that later gets
      ## the worker's pid is never read: once the worker is reaped its
      ## entries answer `ESRCH` (gone); while it is a zombie, `EACCES`
      ## (not known -- its exit is the pidfd's to report). -1 when it cannot
      ## be opened.
      cint(posix.open((procRoot / $pid).cstring,
        O_RDONLY or O_CLOEXEC or ODirectoryC))

    proc gone(error: OSErrorCode): bool =
      ## Closed since the listing, or the worker gone: nothing to read.
      error == OSErrorCode(ENOENT) or error == OSErrorCode(EBADF) or
        error == OSErrorCode(ESRCH)

    proc lockProbeIn*(worker: cint; files: openArray[LockFileRef];
                      ops = systemProbeOps()): int =
      ## Linux: whether the pinned worker (`openWorkerDir`) holds Nix's lock
      ## on one of `files`. For each descriptor in its `fd` directory:
      ##
      ## 1. `readlinkat` the link -- a ptrace-read check only, no access to
      ##    the file's filesystem, so a hung NFS or FUSE mount cannot stall
      ##    the probe -- and keep it only when it names a lock file
      ##    (`LockFileRef.names`);
      ## 2. `fstatat` it and keep it only when it has the device and inode
      ##    of the lock file now at its path;
      ## 3. read its `fdinfo` (`fdinfoHoldsWriteFlock`);
      ## 4. `fstatat` it again: the same device and inode, or the number
      ##    was reused by another file between the looks and the descriptor
      ##    does not count (the lock line's own inode is not compared: on
      ##    overlayfs it is the lower file's).
      ##
      ## 1 held; 0 free (no lock file left, none held, or the worker gone);
      ## -1 not known. Only `ENOENT`, `EBADF` or `ESRCH` mean closed or
      ## gone; any other error (`EACCES` from an LSM that denies root's
      ## ptrace-read while the listing works) is not known, never free.
      var ids: seq[(uint64, uint64)] = @[]
      var unknown = false
      for file in files:
        var info: Stat
        if stat(file.path.cstring, info) == 0:
          ids.add((uint64(cast[uint32](info.st_dev)), uint64(info.st_ino)))
        elif osLastError() notin [OSErrorCode(ENOENT), OSErrorCode(ENOTDIR)]:
          # Not proof that the file was unlinked (an LSM, a hung mount).
          unknown = true
      if ids.len == 0: return (if unknown: -1 else: 0)
      if worker < 0: return -1
      let fdDir = openatC(worker, "fd", O_RDONLY or O_CLOEXEC or ODirectoryC)
      if fdDir < 0:
        return if gone(osLastError()): 0 else: -1
      let listing = fdopendirC(fdDir)
      if listing == nil:
        discard posix.close(fdDir)
        return -1
      defer: discard closedir(listing)
      var names: seq[string] = @[]
      while true:
        # readdir(3) answers nil both at the end and on an error; only
        # errno tells them apart.
        errno = 0
        let entry = readdir(listing)
        if entry == nil:
          if errno != 0:
            unknown = true
          break
        let name = $cast[cstring](addr entry.d_name[0])
        if name.len > 0 and name[0] != '.': names.add(name)
      var link = newString(4096)
      for name in names:
        let n = readlinkatC(fdDir, name.cstring, link.cstring,
          csize_t(link.len))
        if n < 0:
          if not gone(osLastError()): unknown = true
          continue
        let target = link[0 ..< n]
        var named = false
        for file in files:
          if target in file.names: named = true
        if not named: continue
        var before, after: Stat
        if ops.statAt(fdDir, name, before) != 0:
          if not gone(osLastError()): unknown = true
          continue
        let id = (uint64(cast[uint32](before.st_dev)), uint64(before.st_ino))
        if id notin ids: continue
        let info = openatC(worker, ("fdinfo/" & name).cstring,
          O_RDONLY or O_CLOEXEC)
        if info < 0:
          if not gone(osLastError()): unknown = true
          continue
        var text = newString(8192)
        let got = posix.read(info, addr text[0], text.len)
        let readError = osLastError()
        discard posix.close(info)
        if got < 0:
          if not gone(readError): unknown = true
          continue
        text.setLen(got)
        if ops.statAt(fdDir, name, after) != 0:
          if not gone(osLastError()): unknown = true
          continue
        if after.st_dev != before.st_dev or after.st_ino != before.st_ino:
          continue   # the number now names another file
        if fdinfoHoldsWriteFlock(text):
          return 1
      if unknown: -1 else: 0

    proc lockProbeAt*(procRoot: string; paths: openArray[string];
                      pid: int): int =
      ## `lockProbeIn` on `<procRoot>/<pid>`, pinned for this probe only.
      let worker = openWorkerDir(procRoot, pid)
      if worker < 0:
        return if gone(osLastError()): 0 else: -1
      defer: discard posix.close(worker)
      lockProbeIn(worker, lockFileRefs(paths))

    proc lockProbe*(paths: openArray[string]; pid: int): int =
      lockProbeAt("/proc", paths, pid)

  else:
    proc lockProbe*(paths: openArray[string]; pid: int): int =
      ## Elsewhere: not known.
      -1

  proc procStartTimeOf*(pid: int; error: var OSErrorCode): string =
    ## Field 22 of `/proc/<pid>/stat`, the process's start time in clock
    ## ticks since boot (https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html),
    ## read after the `)` that ends the command name. "" with `error` set
    ## when it cannot be read: `ENOENT`/`ESRCH` when the process is gone,
    ## another code (`EACCES` under `hidepid=1`) when it is not readable.
    error = OSErrorCode(0)
    let fd = posix.open(("/proc" / $pid / "stat").cstring, O_RDONLY or O_CLOEXEC)
    if fd < 0:
      error = osLastError()
      return ""
    defer: discard posix.close(fd)
    var stat = newString(4096)
    let n = posix.read(fd, addr stat[0], stat.len)
    if n <= 0:
      error = if n < 0: osLastError() else: OSErrorCode(ESRCH)
      return ""
    stat.setLen(n)
    let close = stat.rfind(')')
    if close < 0 or close + 2 > stat.len:
      error = OSErrorCode(EINVAL)
      return ""
    let fields = stat[close + 2 .. ^1].splitWhitespace()
    # Fields after the name start at field 3 (state); field 22 is [19].
    if fields.len >= 20: fields[19]
    else:
      error = OSErrorCode(EINVAL)
      ""

  proc procStartTime*(pid: int): string =
    ## `procStartTimeOf` without the error: "" when it cannot be read.
    var error: OSErrorCode
    procStartTimeOf(pid, error)

  proc startTimeVerdict*(started, now: string; error: OSErrorCode): int =
    ## Whether a worker pinned at `started` is gone, from a later read
    ## (`now`, `error`): 1 gone (another start time: the pid was reused;
    ## or `ENOENT`/`ESRCH`), 0 there, -1 not known (any other error, such
    ## as `EACCES` under `hidepid=1`, which is not proof of an exit).
    if error == OSErrorCode(0):
      if started.len == 0 or now == started: 0 else: 1
    elif error == OSErrorCode(ENOENT) or error == OSErrorCode(ESRCH): 1
    else: -1

  when defined(linux):
    {.emit: """
#include <unistd.h>
#include <sys/syscall.h>
#ifndef SYS_pidfd_open
#define SYS_pidfd_open 434
#endif
static long rq_pidfd_open(int pid) {
  return syscall(SYS_pidfd_open, pid, 0);
}
""".}
    proc rqPidfdOpen(pid: cint): clong {.importc: "rq_pidfd_open", nodecl.}

    type
      WorkerWatch* = object
        ## How a watcher knows its worker has exited: a pidfd when the
        ## kernel gives one (`pidfd_open(2)`, Linux >= 5.3; readable once the
        ## process exits, whatever `/proc` lets anyone see, and close-on-exec
        ## by default), else the start-time pin.
        pid*: int
        pidfd*: cint
        started*: string

    var pidfdDisabledForTests* = false
      ## Set by tests only, to exercise the start-time pin.

    proc watchWorker*(pid: int): WorkerWatch =
      result = WorkerWatch(pid: pid, pidfd: cint(-1))
      let fd = if pidfdDisabledForTests: -1'i64
               else: int64(rqPidfdOpen(cint(pid)))
      if fd >= 0:
        result.pidfd = cint(fd)
      else:
        result.started = procStartTime(pid)

    proc workerGone*(watch: WorkerWatch): int =
      ## 1 gone, 0 there, -1 not known (`startTimeVerdict`).
      if watch.pidfd >= 0:
        var fds = [TPollfd(fd: watch.pidfd, events: POLLIN)]
        let ready = poll(addr fds[0], Tnfds(1), 0)
        if ready > 0 and (fds[0].revents and (POLLIN or POLLHUP)) != 0:
          return 1
        return 0
      var error: OSErrorCode
      let now = procStartTimeOf(watch.pid, error)
      startTimeVerdict(watch.started, now, error)

    proc close*(watch: var WorkerWatch) =
      if watch.pidfd >= 0:
        discard posix.close(watch.pidfd)
        watch.pidfd = -1

  proc anyLockHeldBy*(paths: openArray[string]; pid: int): bool =
    ## Whether the process `pid` holds Nix's lock on one of `paths` (a
    ## `flock(2)` on the file now at that path). Never takes, tests or
    ## opens the lock itself: a probe that took it, even for an instant,
    ## could make the worker's own non-blocking `flock` fail.
    lockProbe(paths, pid) == 1

# ---------------------------------------------------------------------------
# The requester
# ---------------------------------------------------------------------------

type
  Requester* = object
    ## Who asked the daemon for this build, as far as the hook can tell.
    uid*: int          ## -1 when unknown.
    gid*: int          ## -1 when unknown.
    pid*: int          ## 0 when the client process was not found.
    group*: string     ## `RUNQUOTA_SESSION` of the client, or "".
    priority*: string
    cacheTtl*: string
    how*: string       ## How it was found, for the log.

proc parseEnviron*(data: string): Table[string, string] =
  ## `/proc/<pid>/environ`: NUL-separated `NAME=value` entries.
  for entry in data.split('\0'):
    let eq = entry.find('=')
    if eq > 0:
      result[entry[0 ..< eq]] = entry[eq + 1 .. ^1]

proc parseProcArgs2*(data: string): tuple[argv, env: seq[string]] =
  ## Darwin's `KERN_PROCARGS2` block: `argc` as a native 32-bit integer,
  ## the executable path, NUL padding, then `argc` NUL-terminated arguments
  ## and the environment strings, ended by an empty string (anything after
  ## it -- the `apple[]` strings -- is not environment). This is the layout
  ## `exec_copyout_strings` writes (XNU `bsd/kern/kern_exec.c`) and
  ## `sysctl_procargsx` returns; `ps -E` reads it the same way. Malformed
  ## or truncated input yields what could be read.
  if data.len < 4:
    return
  var argc = 0
  for i in countdown(3, 0):
    argc = (argc shl 8) or int(uint8(data[i]))
  if argc < 0 or argc > data.len:
    return
  var pos = 4
  # The executable path, then its NUL padding.
  while pos < data.len and data[pos] != '\0': inc pos
  while pos < data.len and data[pos] == '\0': inc pos
  proc next(data: string; pos: var int): string =
    let start = pos
    while pos < data.len and data[pos] != '\0': inc pos
    result = data[start ..< pos]
    if pos < data.len: inc pos   # the NUL
  while result.argv.len < argc and pos < data.len:
    result.argv.add(next(data, pos))
  while pos < data.len:
    let entry = next(data, pos)
    if entry.len == 0: break
    result.env.add(entry)

proc sessionFromEnviron*(requester: var Requester; data: string) =
  ## The session variables of a client's environment, validated: a group
  ## that is not a valid session group name is dropped (with its priority
  ## and TTL), and so is an over-long priority or TTL, so a client cannot
  ## make its builds' leases fail -- and so run unadmitted -- by naming a
  ## group the daemon would refuse.
  let env = parseEnviron(data)
  let group = env.getOrDefault(SessionGroupEnvVar)
  if group.len == 0:
    return
  let problem = sessionGroupNameProblem(group)
  if problem.len > 0:
    requester.how.add("; its " & SessionGroupEnvVar & " is ignored (" &
      problem & ")")
    return
  requester.group = group
  let priority = env.getOrDefault(SessionPriorityEnvVar)
  if priority.len <= SessionValueLimit: requester.priority = priority
  let ttl = env.getOrDefault(SessionCacheTtlEnvVar)
  if ttl.len <= SessionValueLimit: requester.cacheTtl = ttl

proc parseStatusIds*(status: string; uid, gid: var int): bool =
  ## The real uid and gid from `/proc/<pid>/status`.
  var found = 0
  for line in status.splitLines():
    if line.startsWith("Uid:") or line.startsWith("Gid:"):
      let fields = line.splitWhitespace()
      if fields.len >= 2:
        try:
          let value = parseInt(fields[1])
          if line.startsWith("Uid:"): uid = value else: gid = value
          inc found
        except ValueError:
          discard
  found == 2

proc socketInode*(link: string): uint64 =
  ## The inode of a `socket:[N]` fd link, or 0.
  if link.startsWith("socket:[") and link.endsWith("]"):
    try:
      return parseBiggestUInt(link["socket:[".len ..< link.len - 1])
    except ValueError:
      discard
  0

when defined(linux):
  var
    ODirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
    MsgDontWait {.importc: "MSG_DONTWAIT", header: "<sys/socket.h>".}: cint

  proc openatCall(dirfd: cint; path: cstring; flags: cint): cint {.
    importc: "openat", header: "<fcntl.h>", varargs.}
  proc readlinkatCall(dirfd: cint; path: cstring; buf: cstring;
                      size: csize_t): int {.
    importc: "readlinkat", header: "<unistd.h>".}
  proc fdopendirCall(fd: cint): ptr DIR {.
    importc: "fdopendir", header: "<dirent.h>".}

  proc readBoundedAt(dirFd: cint; name: string; limit: int): string =
    ## A `/proc/<pid>` entry read through the pinned directory `dirFd`, at
    ## most `limit` bytes. Raises `IOError` once the process is gone.
    let fd = openatCall(dirFd, name.cstring, O_RDONLY or O_CLOEXEC)
    if fd < 0:
      raise newException(IOError, "cannot open " & name & ": " &
        osErrorMsg(osLastError()))
    defer: discard posix.close(fd)
    var chunk = newString(65536)
    while result.len < limit:
      let n = posix.read(fd, addr chunk[0], min(chunk.len, limit - result.len))
      if n < 0:
        raise newException(IOError, "cannot read " & name & ": " &
          osErrorMsg(osLastError()))
      if n == 0: break
      result.add(chunk[0 ..< n])

  proc holdsSocketAt(dirFd: cint; wanted: string): bool =
    ## Whether the pinned process has an fd on the socket `wanted`
    ## (`socket:[N]`).
    let fdDir = openatCall(dirFd, "fd", O_RDONLY or O_CLOEXEC or ODirectory)
    if fdDir < 0:
      return false
    let dir = fdopendirCall(fdDir)
    if dir == nil:
      discard posix.close(fdDir)
      return false
    defer: discard closedir(dir)
    var link = newString(64)
    while true:
      let entry = readdir(dir)
      if entry == nil: break
      let name = $cast[cstring](addr entry.d_name[0])
      if name.len == 0 or name[0] == '.': continue
      let n = readlinkatCall(fdDir, name.cstring, link.cstring,
        csize_t(link.len))
      if n == wanted.len and link[0 ..< n] == wanted:
        return true
    false

  proc requesterAt(dirFd: cint; pid, uid: int): Requester =
    ## The client process pinned by `dirFd`, already known to hold the
    ## client end and to be owned by `uid`. Its environment is read only
    ## when its real uid is `uid` as well.
    result = Requester(uid: uid, gid: -1, pid: pid,
      how: "client pid " & $pid)
    try:
      var realUid, realGid = -1
      if not parseStatusIds(readBoundedAt(dirFd, "status", 65536),
          realUid, realGid) or realUid != uid:
        result.how.add(" does not run as uid " & $uid &
          "; its environment is not read")
        return
      result.gid = realGid
      result.sessionFromEnviron(readBoundedAt(dirFd, "environ", EnvironLimit))
    except IOError, OSError:
      result.how.add("; it exited before its environment was read")

  type
    UnixSocketInfo = object
      found: bool
      name: string
      peer: uint64
      uid: int

  proc netlinkU32(buffer: var string; value: uint32) =
    for i in 0 ..< 4: buffer.add(char((value shr (8 * i)) and 0xff))

  proc netlinkU16(buffer: var string; value: uint16) =
    for i in 0 ..< 2: buffer.add(char((value shr (8 * i)) and 0xff))

  proc readU32(data: string; at: int): uint32 =
    for i in countdown(3, 0):
      result = (result shl 8) or uint32(uint8(data[at + i]))

  proc readU16(data: string; at: int): uint16 =
    uint16(uint8(data[at])) or (uint16(uint8(data[at + 1])) shl 8)

  proc unixSocketInfo(inode: uint64): UnixSocketInfo =
    ## One AF_UNIX socket's bound name, peer inode and owner uid (the uid
    ## that created it), from the kernel (`sock_diag(7)`, an exact
    ## `SOCK_DIAG_BY_FAMILY` request). Never blocks: the kernel answers
    ## within `sendto`, and the read does not wait.
    const
      AfNetlink = cint(16)
      NetlinkSockDiag = cint(4)
      SockDiagByFamily = 20'u16
      NlmFRequest = 1'u16
      NlmsgError = 2'u16
      ShowName = 0x1'u32
      ShowPeer = 0x4'u32
      ShowUid = 0x40'u32
      AttrName = 0'u16
      AttrPeer = 2'u16
      AttrUid = 7'u16
      HeaderLen = 16 + 16   # nlmsghdr + unix_diag_msg
    result.uid = -1
    if inode == 0 or inode > uint64(high(uint32)):
      return
    let fd = socket(AfNetlink, SOCK_DGRAM or SOCK_CLOEXEC, NetlinkSockDiag)
    if cint(fd) < 0:
      return
    defer: discard posix.close(cint(fd))
    var request = ""
    request.netlinkU32(16 + 24)              # nlmsg_len
    request.netlinkU16(SockDiagByFamily)     # nlmsg_type
    request.netlinkU16(NlmFRequest)          # nlmsg_flags
    request.netlinkU32(1)                    # nlmsg_seq
    request.netlinkU32(0)                    # nlmsg_pid
    request.add(char(AF_UNIX))               # sdiag_family
    request.add('\0')                        # sdiag_protocol
    request.netlinkU16(0)                    # pad
    request.netlinkU32(0xffffffff'u32)       # udiag_states: all
    request.netlinkU32(uint32(inode))        # udiag_ino
    request.netlinkU32(ShowName or ShowPeer or ShowUid)
    request.netlinkU32(0xffffffff'u32)       # cookie: none
    request.netlinkU32(0xffffffff'u32)
    var kernel: Sockaddr_storage
    zeroMem(addr kernel, sizeof(kernel))
    cast[ptr uint16](addr kernel)[] = uint16(AfNetlink)
    if sendto(fd, addr request[0], request.len, 0,
        cast[ptr SockAddr](addr kernel), SockLen(12)) != request.len:
      return
    var reply = newString(8192)
    let got = recv(fd, addr reply[0], reply.len, MsgDontWait)
    if got < HeaderLen:
      return
    reply.setLen(got)
    let messageLen = int(readU32(reply, 0))
    let messageType = readU16(reply, 4)
    if messageType == NlmsgError or messageType != SockDiagByFamily or
        messageLen > got or messageLen < HeaderLen:
      return
    if uint64(readU32(reply, 16 + 4)) != inode:
      return
    result.found = true
    var at = HeaderLen
    while at + 4 <= messageLen:
      let attrLen = int(readU16(reply, at))
      let attrType = readU16(reply, at + 2)
      if attrLen < 4 or at + attrLen > messageLen: break
      let payload = reply[at + 4 ..< at + attrLen]
      case attrType
      of AttrName: result.name = payload.strip(leading = false, chars = {'\0'})
      of AttrPeer:
        if payload.len >= 4: result.peer = uint64(readU32(payload, 0))
      of AttrUid:
        if payload.len >= 4: result.uid = int(readU32(payload, 0))
      else: discard
      at += (attrLen + 3) and not 3

  proc socketInodesOf(pid: int): seq[uint64] =
    try:
      for kind, path in walkDir("/proc" / $pid / "fd"):
        try:
          let inode = socketInode(expandSymlink(path))
          if inode != 0: result.add(inode)
        except OSError:
          discard
    except OSError:
      discard

  proc findRequester*(workerPid: int;
                      budgetMillis = RequesterLookupMillis;
                      clock: LookupClock = nil;
                      beforeStep: LookupStep = nil): Requester =
    ## The client of the daemon worker `workerPid` (see the module header).
    ## Returns within about `budgetMillis`; a negative budget has no
    ## deadline. `clock` and `beforeStep` are the tests' handles on time
    ## (see `LookupClock`).
    let now: LookupClock = if clock.isNil: LookupClock(defaultLookupClock) else: clock
    let deadline = now() + initDuration(milliseconds = max(0, budgetMillis))
    result = Requester(uid: -1, gid: -1, how: "the client was not found")
    var accepted: seq[UnixSocketInfo] = @[]
    # ONE SOCKET, HOWEVER MANY DESCRIPTORS NAME IT. From Nix 2.36.0 the
    # worker is the daemon re-executed in `--stdio` mode with the accepted
    # connection on both its stdin and its stdout
    # (https://github.com/NixOS/nix/pull/16659), so its descriptors name the
    # one connection twice. Counted per descriptor, that was "2 named client
    # connections", and every lease went to an unknown requester.
    var seen: seq[uint64] = @[]
    for inode in socketInodesOf(workerPid):
      if inode in seen: continue
      seen.add(inode)
      let info = unixSocketInfo(inode)
      # The accepted connection carries the listening socket's name, a
      # filesystem path; the worker's other sockets (to a helper, or one an
      # LD_PRELOAD library opened on an abstract name) carry none, or an
      # abstract one (a leading NUL).
      if info.found and info.name.startsWith("/") and info.peer != 0:
        accepted.add(info)
    if accepted.len > 1:
      # More than one listening name: keep the daemon's own socket.
      let daemonSocket = getEnv("NIX_DAEMON_SOCKET_PATH",
        "/nix/var/nix/daemon-socket/socket")
      var named: seq[UnixSocketInfo] = @[]
      for info in accepted:
        if info.name == daemonSocket: named.add(info)
      accepted = named
    if accepted.len != 1:
      result.how = "the worker has " & $accepted.len &
        " named client connections"
      return
    # THE REQUESTER IS THE KERNEL'S OWNER OF THE CLIENT'S SOCKET: the uid
    # that created it (`sock_init_data`, net/core/sock.c). The worker's end
    # says nothing about the client (the kernel creates it for the
    # connection, owned by the network namespace's root), so it is the
    # peer that is asked. A client in another network namespace is not
    # found here (sock_diag looks in the hook's own).
    let clientEnd = unixSocketInfo(accepted[0].peer)
    if not clientEnd.found or clientEnd.uid < 0:
      result.how = "the client end of the connection was not found"
      return
    result.uid = clientEnd.uid
    let wanted = "socket:[" & $accepted[0].peer & "]"
    let me = getCurrentProcessId()
    # /proc lists pids in ascending order, so the first holder found is
    # the lowest pid: the client before any child it forked.
    for kind, dir in walkDir("/proc"):
      if not beforeStep.isNil: beforeStep()
      if budgetMillis >= 0 and now() > deadline:
        result.how = "no client process found within " & $budgetMillis &
          " ms"
        return
      let name = extractFilename(dir)
      if name.len == 0 or not name[0].isDigit: continue
      var pid = 0
      try: pid = parseInt(name)
      except ValueError: continue
      if pid == workerPid or pid == me: continue
      # PINNED: every later read goes through this directory fd, which
      # refers to this process and no other; if it exits, the reads fail
      # rather than reach a process that reused its pid.
      let dirFd = posix.open(dir.cstring,
        O_RDONLY or O_CLOEXEC or ODirectory)
      if dirFd < 0: continue
      try:
        var info: Stat
        if fstat(dirFd, info) != 0 or int(info.st_uid) != result.uid:
          continue
        if not holdsSocketAt(dirFd, wanted):
          continue
        return requesterAt(dirFd, pid, result.uid)
      finally:
        discard posix.close(dirFd)
    result.how = "no process of uid " & $result.uid &
      " holds the client end (another PID namespace?)"
elif defined(macosx):
  proc requesterOfProcess(pid: int; before: ProcessIdentity;
                          uid: int): Requester =
    ## The client process `pid`, seen as `before` and since found holding
    ## the client end. Its environment and gid are kept only when it runs
    ## as `uid` and is STILL THE SAME PROCESS after the read: darwin has no
    ## descriptor that pins a process, so the pin is its start time read
    ## before the socket check and again after the environment (a pid is
    ## reused only once its process is gone, and the new one starts later).
    result = Requester(uid: uid, gid: -1, pid: pid,
      how: "client pid " & $pid)
    if before.ruid != uid:
      result.how.add(" does not run as uid " & $uid &
        "; its environment is not read")
      return
    var environ = ""
    try:
      environ = parseProcArgs2(procArgs(pid, EnvironLimit)).env.join("\0")
    except IOError:
      result.how.add("; its environment could not be read")
      return
    var after: ProcessIdentity
    if not processIdentity(pid, after) or not sameProcess(before, after) or
        after.ruid != uid:
      result.how.add("; it exited before its environment was read")
      return
    result.gid = before.rgid
    result.sessionFromEnviron(environ)

  proc findRequester*(workerPid: int;
                      budgetMillis = RequesterLookupMillis;
                      clock: LookupClock = nil;
                      beforeStep: LookupStep = nil): Requester =
    ## The client of the daemon worker `workerPid` on darwin (see the
    ## module header): the worker's accepted socket from its descriptors,
    ## the uid that created the client's end from the kernel's socket list,
    ## then a process of that uid holding the client's end. Returns within
    ## about `budgetMillis`; a negative budget has no deadline.
    let now: LookupClock = if clock.isNil: LookupClock(defaultLookupClock) else: clock
    let deadline = now() + initDuration(milliseconds = max(0, budgetMillis))
    result = Requester(uid: -1, gid: -1, how: "the client was not found")
    var accepted: seq[UnixSocketEnd] = @[]
    # One socket however many of the worker's descriptors name it: a Nix
    # 2.36.0 worker holds its connection on stdin and stdout (see the Linux
    # lookup above).
    var seenPcbs: seq[uint64] = @[]
    for socket in unixSocketsOf(workerPid):
      if socket.pcb in seenPcbs: continue
      seenPcbs.add(socket.pcb)
      # The accepted connection carries the listening socket's path (XNU
      # copies it, `unp_connect`); a listening socket the worker inherited
      # carries it too but has no peer.
      if socket.path.startsWith("/") and socket.conn != 0:
        accepted.add(socket)
    if accepted.len > 1:
      let daemonSocket = getEnv("NIX_DAEMON_SOCKET_PATH",
        "/nix/var/nix/daemon-socket/socket")
      var named: seq[UnixSocketEnd] = @[]
      for socket in accepted:
        if socket.path == daemonSocket: named.add(socket)
      accepted = named
    if accepted.len != 1:
      result.how = "the worker has " & $accepted.len &
        " named client connections"
      return
    # THE REQUESTER IS THE KERNEL'S OWNER OF THE CLIENT'S SOCKET: the uid of
    # the credential that created it, which the client cannot choose.
    let clientEnd = accepted[0].conn
    var uid = -1
    case socketOwner(clientEnd, accepted[0].pcb, uid)
    of 1:
      # The connection is still the one the owner was read for: a client
      # end that closed and was replaced at the same address in between
      # would show a different peer here.
      var still = false
      for socket in unixSocketsOf(workerPid):
        if socket.pcb == accepted[0].pcb and socket.conn == clientEnd:
          still = true
      if not still:
        result.how = "the client connection changed during the lookup"
        return
      result.uid = uid
    of 0:
      result.how = "the client end of the connection was not found"
      return
    else:
      result.how = "the kernel's list of local sockets could not be read"
      return
    let me = getCurrentProcessId()
    # Ascending, so the first holder found is the lowest pid: the client
    # before any child it forked (pids wrap, so this is a preference only).
    for pid in allPids():
      if not beforeStep.isNil: beforeStep()
      if budgetMillis >= 0 and now() > deadline:
        result.how = "no client process found within " & $budgetMillis &
          " ms"
        return
      if pid == workerPid or pid == me: continue
      var before: ProcessIdentity
      if not processIdentity(pid, before) or before.uid != result.uid:
        continue
      if not holdsSocket(pid, clientEnd):
        continue
      return requesterOfProcess(pid, before, result.uid)
    result.how = "no process of uid " & $result.uid & " holds the client end"
else:
  proc findRequester*(workerPid: int;
                      budgetMillis = RequesterLookupMillis;
                      clock: LookupClock = nil;
                      beforeStep: LookupStep = nil): Requester =
    Requester(uid: -1, gid: -1,
      how: "requester lookup is Linux and darwin only")

# ---------------------------------------------------------------------------
# Messages to the client
# ---------------------------------------------------------------------------

proc nixLogLine*(message: string; level = 1): string =
  ## A structured log message the worker forwards to the client
  ## (`handleJSONLogMessage`, the `@nix` prefix of Nix's internal JSON log
  ## format; level 1 is a warning, 0 an error). JSON keeps it on one line,
  ## so nothing in `message` can pose as a `# ` reply.
  "@nix " & $(%*{"action": "msg", "level": level, "msg": message})

# ---------------------------------------------------------------------------
# The privilege drop
# ---------------------------------------------------------------------------

type
  PrivilegeDropError* = object of CatchableError

  CredentialOps* = object
    ## The system calls of the privilege drop, injectable so the order, the
    ## failure paths and the checks can be tested without root.
    euid*: proc (): int
    setGroups*: proc (groups: seq[int]): cint
      ## `setgroups(2)` with exactly `groups` (`holderGroupList`).
    setGid*: proc (gid: int): cint     ## setgid(2): real, effective, saved
    setUid*: proc (uid: int): cint     ## setuid(2): real, effective, saved
    status*: proc (): string
      ## The kernel's view of this process's credential: `/proc/self/status`
      ## on Linux, `darwinCredentialStatus` on darwin.

when defined(macosx):
  proc darwinCredentialStatus*(): string =
    ## This process's credential as the kernel holds it (`KERN_PROC_PID`),
    ## in the shape of the `/proc/self/status` lines it stands in for:
    ## `Uid:` real, effective, saved; `Gid:` the same; `Groups:` the
    ## kernel's group list. Darwin has no filesystem ids and no capability
    ## sets. Raises `OSError` when the kernel does not answer.
    var credential: SelfCredential
    if not selfCredential(credential):
      raise newException(OSError,
        "the kernel did not report this process's credential")
    result = "Uid:\t" & $credential.ruid & "\t" & $credential.euid & "\t" &
      $credential.svuid & "\nGid:\t" & $credential.rgid & "\t" &
      $credential.egid & "\t" & $credential.svgid & "\nGroups:\t"
    for i, group in credential.groups:
      if i > 0: result.add(' ')
      result.add($group)
    result.add('\n')

when defined(posix):
  proc setgroupsCall(size: csize_t; list: ptr Gid): cint {.
    importc: "setgroups", header: "<grp.h>".}

  proc systemCredentialOps*(): CredentialOps =
    CredentialOps(
      euid: proc (): int = int(geteuid()),
      setGroups: proc (groups: seq[int]): cint =
        var list = newSeq[Gid](groups.len)
        for i, group in groups: list[i] = Gid(group)
        if list.len == 0: setgroupsCall(0, nil)
        else: setgroupsCall(csize_t(list.len), addr list[0]),
      setGid: proc (gid: int): cint = setgid(Gid(gid)),
      setUid: proc (uid: int): cint = setuid(Uid(uid)),
      status: proc (): string =
        when defined(macosx): darwinCredentialStatus()
        else: readFile("/proc/self/status"))

proc holderGroupList*(gid, endpointGroup: int; darwin: bool): seq[int] =
  ## The group list a dropped holder gets (Build-Engine § Nix daemon builds
  ## under leases, "The endpoint's group"): the endpoint's group when there
  ## is one (`endpointGroup >= 0`; see `endpointGroupFor`), and on darwin
  ## the requester's gid first. Linux: empty, or the endpoint's group
  ## alone. Darwin: `[gid]` or `[gid, endpoint group]`, because XNU turns an
  ## empty list into `{0}` -- the group `wheel` (`setgroups_internal`,
  ## `bsd/kern/kern_prot.c`: `if (ngrp < 1) { ngrp = 1; newgroups[0] = 0;
  ## }`) -- and keeps the effective gid as the list's first entry. On darwin
  ## `setgroups` also opts the process out of directory-service group
  ## resolution (`CRF_NOMEMBERD`, `kauth_cred_model_setgroups` in
  ## `bsd/kern/kern_credential.c`), which `setuid` then leaves off.
  if darwin: result.add(gid)
  if endpointGroup >= 0 and endpointGroup != gid:
    result.add(endpointGroup)

proc sameGroups(fields: seq[string]; want: seq[int]): bool =
  ## Whether a status line's groups are exactly `want`, as sets (Linux
  ## lists them sorted, darwin in the order they were set).
  if fields.len != want.len: return false
  for group in want:
    if $group notin fields: return false
  true

proc darwinCredentialProblem*(status: string; uid, gid: int;
                              endpointGroup = -1): string =
  ## What in a `darwinCredentialStatus` shows a drop to `uid`/`gid`
  ## incomplete, or "": the real, effective and saved uids and gids are
  ## the target and the group list is exactly `holderGroupList` (the
  ## effective gid first, then the endpoint's group when there is one).
  var seen: seq[string] = @[]
  for line in status.splitLines():
    let colon = line.find(':')
    if colon <= 0: continue
    let key = line[0 ..< colon]
    let fields = line[colon + 1 .. ^1].splitWhitespace()
    case key
    of "Uid", "Gid":
      let want = if key == "Uid": uid else: gid
      if fields.len != 3: return key & " has " & $fields.len & " fields"
      for field in fields:
        if field != $want: return key & " is " & fields.join(" ")
      seen.add(key)
    of "Groups":
      let want = holderGroupList(gid, endpointGroup, darwin = true)
      if fields.len == 0 or fields[0] != $gid or not sameGroups(fields, want):
        return "supplementary groups " & fields.join(" ")
      seen.add(key)
    else: discard
  for key in ["Uid", "Gid", "Groups"]:
    if key notin seen: return key & " is missing"
  ""

proc linuxCredentialProblem*(status: string; uid, gid: int;
                             endpointGroup = -1): string =
  ## What in `/proc/self/status` shows a drop to `uid`/`gid` incomplete, or
  ## "": every one of the real, effective, saved and filesystem uids and
  ## gids is the target, the supplementary groups are exactly
  ## `holderGroupList` (none, or the endpoint's group), and the permitted,
  ## effective and ambient capability sets are empty.
  var seen: seq[string] = @[]
  for line in status.splitLines():
    let colon = line.find(':')
    if colon <= 0: continue
    let key = line[0 ..< colon]
    let fields = line[colon + 1 .. ^1].splitWhitespace()
    case key
    of "Uid", "Gid":
      let want = if key == "Uid": uid else: gid
      if fields.len != 4: return key & " has " & $fields.len & " fields"
      for field in fields:
        if field != $want: return key & " is " & fields.join(" ")
      seen.add(key)
    of "Groups":
      if not sameGroups(fields, holderGroupList(gid, endpointGroup,
          darwin = false)):
        return "supplementary groups " & fields.join(" ")
      seen.add(key)
    of "CapPrm", "CapEff", "CapAmb":
      if fields.len != 1: return key & " is malformed"
      try:
        if fromHex[uint64](fields[0]) != 0'u64:
          return key & " is " & fields[0]
      except ValueError:
        return key & " is malformed"
      seen.add(key)
    else: discard
  for key in ["Uid", "Gid", "Groups", "CapPrm", "CapEff", "CapAmb"]:
    if key notin seen: return key & " is missing"
  ""

proc credentialProblem*(status: string; uid, gid: int;
                        endpointGroup = -1): string =
  ## The platform's check of `CredentialOps.status` after a drop: Linux's
  ## (`linuxCredentialProblem`) everywhere but darwin.
  when defined(macosx):
    darwinCredentialProblem(status, uid, gid, endpointGroup)
  else:
    linuxCredentialProblem(status, uid, gid, endpointGroup)

proc dropPrivilegesWith*(ops: CredentialOps; uid, gid: int;
                         endpointGroup = -1): string =
  ## Become `uid`/`gid` when running as root and the requester is someone
  ## else, keeping `endpointGroup` (-1: none) as the only supplementary
  ## group (`holderGroupList`). Returns what happened, for the log. Raises
  ## `PrivilegeDropError` -- and the caller must then not connect -- when
  ## any step fails or the result is not exactly the target: groups are
  ## set before the gid changes and the gid before the uid (after
  ## `setuid` there is no right left to do either).
  if ops.euid() != 0 or uid < 0 or uid == 0:
    return ""
  if gid < 0:
    raise newException(PrivilegeDropError,
      "the requester's group is unknown")
  if ops.setGroups(holderGroupList(gid, endpointGroup,
      darwin = defined(macosx))) != 0:
    raise newException(PrivilegeDropError, "setgroups: " &
      osErrorMsg(osLastError()))
  if ops.setGid(gid) != 0:
    raise newException(PrivilegeDropError, "setgid: " &
      osErrorMsg(osLastError()))
  if ops.setUid(uid) != 0:
    raise newException(PrivilegeDropError, "setuid: " &
      osErrorMsg(osLastError()))
  if ops.setUid(0) == 0:
    raise newException(PrivilegeDropError, "root could be regained")
  let problem = credentialProblem(ops.status(), uid, gid, endpointGroup)
  if problem.len > 0:
    raise newException(PrivilegeDropError, "after the drop: " & problem)
  "as uid " & $uid & " gid " & $gid &
    (if endpointGroup >= 0 and endpointGroup != gid:
       " and the endpoint's group " & $endpointGroup else: "")

# ---------------------------------------------------------------------------
# The endpoint's group
# ---------------------------------------------------------------------------

type
  GroupOps* = object
    ## The account and filesystem lookups behind `endpointGroupFor`,
    ## injectable so that membership, non-membership and every failure can
    ## be tested without a second account or root.
    directoryGroup*: proc (dir: string; gid: var int): string
      ## The group that owns `dir` (`stat`), or why it cannot be read.
    account*: proc (uid: int; name: var string; primaryGid: var int): bool
      ## The account of `uid` (`getpwuid`): its name and its primary gid;
      ## false when there is none.
    groupsOf*: proc (name: string; baseGid: int; groups: var seq[int]): bool
      ## Every group of account `name`, `baseGid` included
      ## (`getgrouplist`); false when the database cannot answer.

proc endpointGroupFor*(ops: GroupOps; endpointPath: string;
                       privateScope: bool; uid, gid: int;
                       configuredGroup: int):
    tuple[group: int, diagnostic: string] =
  ## The group a holder dropped to `uid`/`gid` keeps besides `gid`: the
  ## group that owns the directory of `endpointPath` -- the endpoint the
  ## hook itself would connect to, never one a client names -- exactly when
  ## the requester is a member of it by the account database. -1 when
  ## there is none, with `diagnostic` saying why when that is not simply
  ## "no group needed" (Build-Engine § Nix daemon builds under leases, "The
  ## endpoint's group"). A private endpoint is owned by the daemon's user
  ## and adds no group. The directory's group must also be the group the
  ## endpoint policy is configured with (`configuredGroup`, the gid of
  ## `RUNQUOTA_ENDPOINT_GROUP`; -1 when there is none), and is never gid 0:
  ## a misconfigured endpoint path (its parent `/run`, `/` or `/tmp`) must
  ## not hand a holder the root group. Membership is the account's primary
  ## group or a group that lists it (`getgrouplist`).
  result = (-1, "")
  if uid <= 0 or privateScope or endpointPath.len == 0:
    return
  let dir = parentDir(endpointPath)
  var owner = -1
  let problem = ops.directoryGroup(dir, owner)
  if problem.len > 0 or owner < 0:
    result.diagnostic = "the endpoint directory " & dir &
      " cannot be read (" & problem & "); the holder keeps its gid alone"
    return
  if owner == gid:
    return                      # its own gid already admits it
  if owner == 0 or owner != configuredGroup:
    result.diagnostic = "the endpoint directory " & dir & " belongs to " &
      "group " & $owner & ", not to the endpoint's configured group (" &
      $configuredGroup & "); the holder keeps its gid alone"
    return
  var name = ""
  var primary = -1
  if not ops.account(uid, name, primary) or name.len == 0:
    result.diagnostic = "uid " & $uid & " has no account name; the " &
      "holder keeps its gid alone"
    return
  var groups: seq[int] = @[]
  if not ops.groupsOf(name, gid, groups):
    result.diagnostic = "the groups of " & name & " cannot be read; the " &
      "holder keeps its gid alone"
    return
  if owner notin groups and owner != primary:
    result.diagnostic = name & " is not a member of group " & $owner &
      ", which owns " & dir & "; its holder cannot reach the endpoint"
    return
  result.group = owner

when defined(posix):
  when defined(macosx):
    proc getgrouplistCall(user: cstring; group: cint; groups: ptr cint;
                          ngroups: var cint): cint {.
      importc: "getgrouplist", header: "<unistd.h>".}
  else:
    proc getgrouplistCall(user: cstring; group: Gid; groups: ptr Gid;
                          ngroups: var cint): cint {.
      importc: "getgrouplist", header: "<grp.h>".}

  proc systemGroupOps*(): GroupOps =
    GroupOps(
      directoryGroup: proc (dir: string; gid: var int): string =
        # lstat: a symbolic link is not the endpoint's directory.
        var info: Stat
        if lstat(dir.cstring, info) != 0:
          return osErrorMsg(osLastError())
        if not S_ISDIR(info.st_mode):
          return "not a directory"
        gid = int(info.st_gid)
        "",
      account: proc (uid: int; name: var string; primaryGid: var int): bool =
        let entry = getpwuid(Uid(uid))
        if entry == nil or entry.pw_name == nil: return false
        name = $entry.pw_name
        primaryGid = int(entry.pw_gid)
        true,
      groupsOf: proc (name: string; baseGid: int; groups: var seq[int]): bool =
        var room = 64
        while room <= 65536:
          var count = cint(room)
          when defined(macosx):
            var list = newSeq[cint](room)
            let rc = getgrouplistCall(name.cstring,
              cast[cint](uint32(baseGid)), addr list[0], count)
          else:
            var list = newSeq[Gid](room)
            let rc = getgrouplistCall(name.cstring, Gid(baseGid),
              addr list[0], count)
          if rc >= 0:
            groups.setLen(0)
            for i in 0 ..< min(int(count), room):
              # darwin passes gids as int: -2 (nobody) is 4294967294.
              groups.add(int(cast[uint32](list[i])))
            return true
          room *= 4
        false)

# ---------------------------------------------------------------------------
# The holder
# ---------------------------------------------------------------------------

type
  HoldOptions* = object
    label*: string
    cpuMilli*: uint32
    memoryBytes*: uint64
    uid*, gid*: int
    endpointGroup*: int    ## -1: none (`endpointGroupFor`).
    unclaimedMillis*: int
    testClaimDelayMillis*: int
      ## Test-only (`TestClaimDelayEnvVar`): delay before confirming.
    unknownReleaseMillis*: int
      ## How long unknown probes may last (`UnknownReleaseMillis`, or less
      ## when the hook's test-only `UnknownReleaseEnvVar` says so).

proc parseHoldArgs*(args: openArray[string]; options: var HoldOptions): bool =
  options = HoldOptions(uid: -1, gid: -1, endpointGroup: -1,
    unclaimedMillis: 10_000, unknownReleaseMillis: UnknownReleaseMillis)
  var i = 0
  try:
    while i < args.len:
      if i + 1 >= args.len: return false
      let value = args[i + 1]
      case args[i]
      of "--label": options.label = value
      of "--cpu-milli":
        let milli = parseBiggestUInt(value)
        if milli > uint64(high(uint32)): return false
        options.cpuMilli = uint32(milli)
      of "--memory-bytes": options.memoryBytes = uint64(parseBiggestUInt(value))
      of "--uid":
        options.uid = parseInt(value)
        if options.uid > int(high(uint32)): return false
      of "--gid":
        options.gid = parseInt(value)
        if options.gid > int(high(uint32)): return false
      of "--endpoint-group":
        options.endpointGroup = parseInt(value)
        if options.endpointGroup < 0 or
            options.endpointGroup > int(high(uint32)):
          return false
      of "--test-claim-delay-millis":
        options.testClaimDelayMillis = clamp(parseInt(value), 0, 5000)
      of "--unknown-release-millis":
        # Only ever shorter than the default, and never below a second.
        options.unknownReleaseMillis = clamp(parseInt(value), 1000,
          UnknownReleaseMillis)
      of "--unclaimed-millis":
        options.unclaimedMillis = clamp(parseInt(value), 0, 3_600_000)
      else: return false
      i += 2
  except ValueError:
    return false
  options.cpuMilli > 0

when defined(posix):
  type
    LineReader* = object
      ## Lines from a descriptor, read without stdio buffering, so that
      ## `poll` on the descriptor says whether a line can be had.
      fd*: cint
      limit*: int       ## A longer line is an error (-1), not an allocation.
      buffer: string

  proc readLine*(reader: var LineReader; waitMillis: int;
                 line: var string): int =
    ## The next line: 1 read, 0 nothing within `waitMillis` (negative:
    ## wait forever), -1 end of input or a line over `limit`.
    let deadline = getMonoTime() + initDuration(milliseconds = max(0,
      waitMillis))
    while true:
      let nl = reader.buffer.find('\n')
      if nl >= 0:
        line = reader.buffer[0 ..< nl]
        reader.buffer = reader.buffer[nl + 1 .. ^1]
        return 1
      if reader.buffer.len > reader.limit:
        return -1
      var timeout = -1
      if waitMillis >= 0:
        timeout = max(0, int((deadline - getMonoTime()).inMilliseconds))
      var fds = [TPollfd(fd: reader.fd, events: POLLIN)]
      let ready = poll(addr fds[0], Tnfds(1), cint(timeout))
      if ready > 0:
        var chunk = newString(4096)
        let got = posix.read(reader.fd, addr chunk[0], chunk.len)
        if got < 0 and osLastError() == OSErrorCode(EINTR):
          continue
        if got <= 0:
          return -1
        reader.buffer.add(chunk[0 ..< got])
      elif ready < 0 and osLastError() != OSErrorCode(EINTR):
        return -1
      elif waitMillis >= 0 and getMonoTime() >= deadline:
        return 0

  when true:
    proc watcherGone(): bool {.nimcall, gcsafe.} =
      ## A lease holder's test, while its request is queued, of
      ## whether its watcher is still there: nothing is written on the pipe
      ## from the watcher before the claim, and a claim comes only after the
      ## grant, so standard input readable (data or end of file) means the
      ## watcher's end closed.
      var fds = [TPollfd(fd: 0, events: POLLIN)]
      poll(addr fds[0], Tnfds(1), 0) > 0 and
        (fds[0].revents and (POLLIN or POLLHUP or POLLERR)) != 0

  proc emit(line: string): bool =
    ## One line to the hook; false once the hook is gone.
    try:
      stdout.write(line & "\n")
      stdout.flushFile()
      true
    except IOError:
      false

  proc getdtablesizeCall(): cint {.importc: "getdtablesize",
    header: "<unistd.h>".}

  when defined(linux):
    {.emit: """
#include <unistd.h>
#include <sys/syscall.h>
#ifndef SYS_close_range
#define SYS_close_range 436
#endif
static int rq_close_range(unsigned first, unsigned last, unsigned flags) {
  return (int)syscall(SYS_close_range, first, last, flags);
}
""".}
    proc closeRangeC(first, last, flags: cuint): cint {.
      importc: "rq_close_range", nodecl.}

  type
    CloseRangeOp* = proc (first, last: cuint): cint {.nimcall.}
      ## `close_range(first, last, 0)`; injectable so a test can make it
      ## fail. nil: the system call.
    FdListOp* = proc (fds: var seq[cint]): bool {.nimcall.}
      ## Lists this process's open descriptors; false when it cannot.
      ## Injectable so a test can make the listing fail. nil: the system's
      ## (`listOpenFds`).

  when defined(linux):
    proc closeRangeForTests*(first, last: cuint): cint =
      closeRangeC(first, last, 0)

  proc listOpenFds(fds: var seq[cint]): bool {.nimcall.} =
    ## This process's open descriptors, from the kernel: `/proc/self/fd` on
    ## Linux (https://man7.org/linux/man-pages/man5/proc_pid_fd.5.html),
    ## `proc_pidinfo(PROC_PIDLISTFDS)` on darwin (`listFds`). The whole list
    ## is taken before anything is closed. False when it cannot be had.
    fds.setLen(0)
    when defined(macosx):
      var listed = false
      for entry in listFds(getCurrentProcessId(), listed):
        fds.add(cint(entry.fd))
      listed
    elif defined(linux):
      proc dirfdC(dir: ptr DIR): cint {.importc: "dirfd",
        header: "<dirent.h>".}
      let dir = opendir("/proc/self/fd")
      if dir == nil: return false
      let own = dirfdC(dir)
      while true:
        errno = 0
        let entry = readdir(dir)
        if entry == nil:
          let failed = errno != 0
          discard closedir(dir)
          return not failed
        let name = $cast[cstring](addr entry.d_name[0])
        if name.len == 0 or name[0] == '.': continue
        try:
          let fd = cint(parseInt(name))
          if fd != own: fds.add(fd)
        except ValueError:
          discard
    else:
      false

  when defined(macosx):
    proc sysctlbynameC(name: cstring; oldp: pointer; oldlenp: ptr csize_t;
                       newp: pointer; newlen: csize_t): cint {.
      importc: "sysctlbyname", header: "<sys/sysctl.h>".}

  var RlimInfinity {.importc: "RLIM_INFINITY", header: "<sys/resource.h>".}:
    typeof(RLimit().rlim_max)

  proc descriptorCeiling*(): int =
    ## One past the highest descriptor this process can have: the smaller
    ## of the HARD `RLIMIT_NOFILE` (descriptors opened under a higher soft
    ## limit survive its lowering, so the soft one is not enough) and the
    ## kernel's own per-process ceiling, `fs.nr_open` on Linux,
    ## `kern.maxfilesperproc` on darwin (a darwin hard limit may be set
    ## above it); whichever of the two can be read; 2^20 when neither can.
    ## (NixOS and launchd raise the limit to about 2^20, so the old fixed
    ## 65536 left descriptors open.) Used only when the open descriptors
    ## cannot be listed. RESIDUAL: a descriptor opened while the kernel's
    ## ceiling was higher, after which root lowered it (`fs.nr_open`,
    ## `kern.maxfilesperproc`), lies above this bound and stays open; no
    ## call tells the highest open descriptor without the listing that
    ## already failed.
    var kernel = -1
    when defined(linux):
      try: kernel = parseInt(readFile("/proc/sys/fs/nr_open").strip())
      except CatchableError: discard
    elif defined(macosx):
      var value: cint
      var size = csize_t(sizeof(value))
      if sysctlbynameC("kern.maxfilesperproc", addr value, addr size, nil,
          0) == 0 and value > 0:
        kernel = int(value)
    var limit: RLimit
    if getrlimit(RLIMIT_NOFILE, limit) == 0 and
        limit.rlim_max != RlimInfinity:
      let hard = int(limit.rlim_max)
      return (if kernel > 0: min(hard, kernel) else: hard)
    if kernel > 0: kernel else: 1 shl 20

  proc closeAllFdsBut*(keep: openArray[cint]; closeRange: CloseRangeOp = nil;
                       listFdsOp: FdListOp = nil) =
    ## In the forked child, before `exec`: closes EVERY descriptor past
    ## standard error that is not in `keep` (ascending). On Linux first by
    ## `close_range(2)` over the gaps between the kept ones. If any of those
    ## calls fails (a kernel before 5.9, a seccomp filter), or on darwin,
    ## the open descriptors are listed and each closed; if they cannot be
    ## listed, every number from 3 up to `descriptorCeiling` is closed. (The
    ## hook is single-threaded, so the allocation the listing needs is safe
    ## after `fork`.)
    when defined(linux):
      var ranged = true
      var first = cint(3)
      for fd in keep:
        if fd >= first:
          if fd > first:
            let rc = if closeRange != nil: closeRange(cuint(first), cuint(fd - 1))
                     else: closeRangeC(cuint(first), cuint(fd - 1), 0)
            if rc != 0:
              ranged = false
              break
          first = fd + 1
      if ranged:
        let rc = if closeRange != nil: closeRange(cuint(first), high(cuint))
                 else: closeRangeC(cuint(first), high(cuint), 0)
        if rc == 0: return
    var open: seq[cint] = @[]
    let listed = if listFdsOp != nil: listFdsOp(open) else: listOpenFds(open)
    if listed:
      for fd in open:
        if fd > 2 and fd notin keep: discard posix.close(fd)
      return
    let top = descriptorCeiling()
    for fd in 3 ..< top:
      if cint(fd) notin keep: discard posix.close(cint(fd))

  proc closeInheritedFds*(closeRange: CloseRangeOp = nil;
                          listFdsOp: FdListOp = nil) =
    ## Closes every descriptor past standard input, output and error. The
    ## hook inherits the worker's descriptors (the builder-output pipe on 4
    ## and 5 among them) and its other holders' pipes; none of them is this
    ## holder's to keep, and a holder that runs as a user must not carry
    ## root's. The same routine as the remote-builder child's
    ## (`closeAllFdsBut` with nothing kept): `close_range`, else the listed
    ## descriptors, else every number up to `descriptorCeiling`, never the
    ## old fixed 65536. `closeRange` and `listFdsOp` are test seams.
    closeAllFdsBut([], closeRange, listFdsOp)

  when defined(linux):
    proc prctlCall(option: cint; arg2: culong): cint {.
      varargs, importc: "prctl", header: "<sys/prctl.h>".}

    const PrSetNoNewPrivs = cint(38)

  type
    HeldUntil = proc (worker: int; locks: seq[string];
                      input: ref LineReader;
                      markHeld: proc () {.closure.}): string {.closure.}
      ## Returns when the claimed build is over and the lease must go back,
      ## with how that was decided (`probeUntilFree`), for the hook's log.
      ## `input` is the reader the claim came from: whatever followed the
      ## claim in the same read is in its buffer, not on the descriptor.
      ## `markHeld` marks the lease as the build's; it is called once the
      ## worker has been seen holding the build's lock (`held`).

  type
    ReleaseState* = object
      ## Where a claimed holder stands between probes (`releaseStep`).
      freeRun*: int            ## Free probes in a row.
      firstFreeMillis*: int64  ## When the first of them was taken.
      unknownSince*: int64     ## When unknown probes began; -1: none.
      warnedUnknown*: bool     ## The client was told it cannot be seen.
      unknownBoundMillis*: int ## How long unknown probes may last.

    ReleaseStep* = enum
      rsHold            ## Keep the lease; probe again.
      rsWarnUnknown     ## Keep it, and tell the client once that the
                        ## build's locks cannot be seen.
      rsReleaseFree     ## `ReleaseMisses` free probes in a row: give it back.
      rsReleaseUnknown  ## `UnknownReleaseMillis` of unknown probes in a
                        ## row: give it back, and tell the client.

  proc initReleaseState*(unknownBoundMillis = UnknownReleaseMillis):
      ReleaseState =
    ReleaseState(unknownSince: -1, unknownBoundMillis: unknownBoundMillis)

  proc releaseStep*(state: var ReleaseState; probe: int;
                    nowMillis: int64): ReleaseStep =
    ## One probe's verdict (`probe`: 1 held, 0 free, -1 not known) at
    ## `nowMillis`. A free probe counts towards `ReleaseMisses`; a held one
    ## resets the count; an unknown one does not count and also resets it,
    ## so the three free probes are always consecutive readable ones. The
    ## first unknown probe after the claim tells the client, once; after
    ## `UnknownReleaseMillis` of unknown probes in a row the lease goes back,
    ## so a host whose locks cannot be read loses admission for the build
    ## instead of holding a lease nobody can release.
    case probe
    of 1:
      state.freeRun = 0
      state.unknownSince = -1
      rsHold
    of 0:
      if state.freeRun == 0: state.firstFreeMillis = nowMillis
      inc state.freeRun
      state.unknownSince = -1
      if state.freeRun >= ReleaseMisses: rsReleaseFree else: rsHold
    else:
      state.freeRun = 0
      if state.unknownSince < 0: state.unknownSince = nowMillis
      if nowMillis - state.unknownSince >= state.unknownBoundMillis:
        rsReleaseUnknown
      elif not state.warnedUnknown:
        state.warnedUnknown = true
        rsWarnUnknown
      else:
        rsHold

  type
    HeldGate* = object
      ## When the watcher tells its lease holder `held` (which then marks
      ## the lease as the build's): once a probe has seen the worker hold
      ## the build's lock AND the hook has written `confirmed`. The hook
      ## writes that only after reading the holder's `claimed` within
      ## `ClaimConfirmMillis`, and kills the holder instead when it gives
      ## up, so a kill and a mark exclude each other.
      lockSeen*: bool   ## A probe saw the worker hold the lock.
      confirmed*: bool  ## The hook wrote `confirmed`.
      hookDone*: bool   ## The hook's one line after the claim was read
                        ## (or its end): nothing more is read from it.
      said*: bool       ## `held` was already said.

  proc sayHeld*(gate: var HeldGate): bool =
    ## True exactly once: the first time both conditions hold.
    if gate.lockSeen and gate.confirmed and not gate.said:
      gate.said = true
      true
    else:
      false

  proc hearConfirmed*(reader: var LineReader; gate: var HeldGate) =
    ## Reads, without waiting, the one line the hook writes after the claim
    ## (from `reader`, the reader the claim came from: a line sent with the
    ## claim is in its buffer). `confirmed` sets `gate.confirmed`; any other
    ## line, or the hook's end, ends the listening. Nothing else is ever
    ## read from the hook.
    if gate.confirmed or gate.hookDone: return
    var said = ""
    case reader.readLine(0, said)
    of 1:
      if said == "confirmed": gate.confirmed = true
      gate.hookDone = true
    of -1: gate.hookDone = true
    else: discard

  proc writeAll(fd: cint; bytes: pointer; count: int): bool =
    ## The `count` bytes at `bytes` to `fd`, across short writes and EINTR;
    ## false when the reader is gone.
    var sent = 0
    while sent < count:
      let n = posix.write(fd, cast[pointer](cast[int](bytes) + sent),
        count - sent)
      if n > 0:
        sent += n
      elif n < 0 and osLastError() == OSErrorCode(EINTR):
        continue
      else:
        return false
    true

  proc onTermWipe(sig: cint) {.noconv.} =
    ## SIGTERM: zero the preamble, then die by SIGTERM as before.
    wipeRegisteredSecret()
    signal(SIGTERM, SIG_DFL)
    discard kill(getpid(), SIGTERM)

  proc installSecretWipe*() =
    ## Installs `onTermWipe` for SIGTERM. The forked remote-builder child
    ## resets SIGTERM to its default before `exec`.
    signal(SIGTERM, onTermWipe)

  proc writeAll(fd: cint; text: string): bool =
    ## The whole of `text` to `fd`, across short writes and EINTR; false
    ## when the reader is gone.
    var sent = 0
    while sent < text.len:
      let n = posix.write(fd, unsafeAddr text[sent], text.len - sent)
      if n > 0:
        sent += n
      elif n < 0 and osLastError() == OSErrorCode(EINTR):
        continue
      else:
        return false
    true

  proc writeWithoutBlocking(fd: cint; text: string): bool =
    ## All of `text` (at most `PIPE_BUF` bytes, so a pipe takes it whole or
    ## not at all) to `fd` if it fits now; false, writing nothing, when the
    ## pipe is full or the reader is gone.
    let flags = fcntl(fd, F_GETFL)
    if flags < 0: return false
    discard fcntl(fd, F_SETFL, flags or O_NONBLOCK)
    var n = -1
    while true:
      n = posix.write(fd, unsafeAddr text[0], text.len)
      if n < 0 and osLastError() == OSErrorCode(EINTR): continue
      break
    discard fcntl(fd, F_SETFL, flags)
    n == text.len

  proc monoMillis(): int64 =
    getMonoTime().ticks div 1_000_000

  proc probeUntilFree*(probe: proc (): int; workerGone: proc (): int;
                       warn: proc (message: string);
                       stop: proc (): bool = nil;
                       onHeld: proc () = nil;
                       unknownBoundMillis = UnknownReleaseMillis;
                       clock: proc (): int64 = monoMillis;
                       pause: proc (millis: int) = nil): string =
    ## Probes every `ProbeMillis` until `releaseStep` says to give the lease
    ## back, or the worker is gone (`workerGone`: 1 gone, 0 there, -1 not
    ## known, which is not gone), or `stop` says so. `warn` tells the
    ## client (through the hook). `onHeld` is called once, at the first
    ## probe that sees the lock held. Returns the decision: `free <probes> <ms>`
    ## (the free probes and the milliseconds from the first of them -- what
    ## a test can hold the holder to without the daemon's or the observer's
    ## latency), `unknown <ms>`, `gone` or `stopped`. `clock` and `pause`
    ## are injectable so that the decision can be driven by a script.
    var state = initReleaseState(unknownBoundMillis)
    var seenHeld = false
    while true:
      if pause != nil: pause(ProbeMillis) else: sleep(ProbeMillis)
      if stop != nil and stop(): return "stopped"
      if workerGone() == 1: return "gone"
      let now = clock()
      let seen = probe()
      if seen == 1 and not seenHeld:
        seenHeld = true
        if onHeld != nil: onHeld()
      case state.releaseStep(seen, now)
      of rsHold: discard
      of rsWarnUnknown:
        warn("cannot see the build's locks (the worker's descriptors " &
          "cannot be read); its lease is held until they can be seen, at " &
          "most " & $(unknownBoundMillis div 1000) & " s")
      of rsReleaseFree:
        return "free " & $state.freeRun & " " & $(now - state.firstFreeMillis)
      of rsReleaseUnknown:
        warn("still cannot see the build's locks after " &
          $(unknownBoundMillis div 1000) & " s; its lease is given back " &
          "and the build runs unadmitted")
        return "unknown " & $(now - state.unknownSince)

  proc waitForClaim*(readLine: proc (waitMillis: int; line: var string): int;
                     unclaimedMillis, extensionMillis: int;
                     clock: proc (): int64 = monoMillis):
      tuple[answer: int, line: string] =
    ## A granted lease holder's wait for its claim. The grant is kept
    ## `unclaimedMillis`; each `extend` (which the hook sends, through the
    ## watcher, while it waits on the remote builder) starts that time
    ## again, but never past `extensionMillis` after the first deadline, so
    ## a hook stuck on a remote builder cannot pin the lease. Returns
    ## `readLine`'s answer for the first other line (1 with the line, -1 at
    ## the end of input), or 0 once the time is up. `readLine` and `clock`
    ## are injectable so the bound can be tested without waiting.
    let start = clock()
    let ceiling = start + int64(unclaimedMillis + extensionMillis)
    var deadline = start + int64(unclaimedMillis)
    while true:
      let left = int(deadline - clock())
      if left <= 0:
        return (0, "")
      var line = ""
      let answer = readLine(left, line)
      if answer == 1 and line == "extend":
        deadline = min(clock() + int64(unclaimedMillis), ceiling)
        continue
      return (answer, line)

  proc holdLease(options: HoldOptions; clientVersion: string;
                 cancelled: proc (): bool {.nimcall, gcsafe.};
                 onClaim: proc () {.closure.};
                 heldUntil: HeldUntil): int =
    ## The lease holder proper, already running as the requester: one lease
    ## for one derivation build. Speaks to the hook in lines on standard
    ## input and output: it writes `granted <milli>`, `unavailable <why>` or
    ## `refused <why>`; the hook writes `claim <worker pid> <lock path>...`
    ## (tab separated), which the holder confirms with `claimed`. Before the
    ## claim, while granted, it also accepts `extend` (forwarded by the
    ## watcher while the hook waits on the remote builder), which restarts
    ## its unclaimed time within `RelayExtensionMillis` (`waitForClaim`).
    ## While the request is queued, `cancelled` (when given) is asked every
    ## poll.
    var client: RunQuotaClient
    try:
      client = connectDefault()
    except CatchableError as failure:
      discard emit("unavailable no RunQuota daemon reached (" &
        failure.msg.replace('\n', ' ') & ")")
      return 0
    defer: client.close()
    var session: RunQuotaSession
    var lease: RunQuotaLease
    try:
      session = client.registerSession("nix-daemon build", clientVersion)
      # THIS HOLDER STANDS IN FOR THE BUILD IN THE LEASE FILE from the grant
      # on (`withRequesterRecord`): the worker builds as soon as the claim is
      # confirmed, which is before the lease is marked as the build's, and a
      # daemon lost in between must leave the next one charging the lease
      # while this holder -- which lives as long as the build -- lives. The
      # daemon serving this request is unaffected: the lease stays granted
      # and goes with this connection, so a holder the hook kills still
      # leaves nothing tied to the worker.
      let request = resourceRequest(options.label, milliCpu(options.cpuMilli),
        bytes(options.memoryBytes)).withRequesterRecord()
      lease = session.requestLeaseWaiting(request,
        pollMillis = HolderGrantPollMillis, cancelled = cancelled)
    except CatchableError as failure:
      if cancelled != nil and cancelled():
        # Nobody is waiting for this lease any more; the daemon drops the
        # queued request when the connection closes.
        return 0
      discard emit("refused " & failure.msg.replace('\n', ' '))
      return 1
    let input = new(LineReader)
    input[] = LineReader(fd: 0, limit: ClaimLineLimit)
    var line = ""
    var answer = -1
    if emit("granted " & $lease.resources.cpu.value):
      let waited = waitForClaim(
        proc (waitMillis: int; got: var string): int =
          input[].readLine(waitMillis, got),
        options.unclaimedMillis, RelayExtensionMillis)
      answer = waited.answer
      line = waited.line
    if answer != 1 or not line.startsWith("claim "):
      # Never claimed: the derivation was built by someone else, the worker
      # went away, or it is still waiting for a local build slot. Give the
      # capacity back; the next try asks again.
      try:
        lease.release()
        session.closeSession()
      except CatchableError:
        discard
      return 0
    let fields = line["claim ".len .. ^1].split('\t')
    var worker = 0
    try: worker = parseInt(fields[0])
    except ValueError: return 1
    let locks = fields[1 .. ^1]
    if onClaim != nil: onClaim()
    if options.testClaimDelayMillis > 0:
      sleep(options.testClaimDelayMillis)
    # Confirmed BEFORE anything is said to runquotad: a slow daemon must not
    # make the confirmation late (`ClaimConfirmMillis`) and postpone builds.
    discard emit("claimed")
    # Marked as the build's only once the watcher says `held`: it has seen
    # the worker hold the build's lock and the hook has confirmed the claim
    # to it (`HeldGate`). Until then the lease is merely granted: a holder
    # the hook gave up on (a late confirmation) and killed leaves nothing
    # tied to the worker, and the daemon releases the lease with the
    # connection. Each step is tried a second time if the first fails,
    # which covers a call that fails once; it is not a guarantee: a daemon
    # that keeps failing leaves the lease unmarked, and the only cost is
    # that a holder that dies does not keep it for the worker (the build
    # itself still runs and the lease is still given back by the probes).
    var marked = false
    let markHeld = proc () =
      if marked: return
      marked = true
      for attempt in 0 .. 1:
        try:
          lease.markStarting()
          break
        except CatchableError:
          discard
      for attempt in 0 .. 1:
        try:
          # The worker stands in for the build: if this holder dies, the
          # daemon keeps the reservation until the worker is gone.
          lease.markRunning(childProcessId = uint64(worker))
          break
        except CatchableError:
          discard
    let how = heldUntil(worker, locks, input, markHeld)
    try:
      lease.release()
      session.closeSession()
    except CatchableError:
      discard
    # For the hook's talkative log (`-v`): how the release was decided.
    discard emit("released " & how)
    0

  proc childExited(child: Pid): bool =
    ## Whether the watcher's lease holder has exited (it is reaped then).
    var status: cint
    let reaped = waitpid(child, status, WNOHANG)
    reaped == child or (reaped < 0 and osLastError() != OSErrorCode(EINTR))

  proc reapWithin(child: Pid; millis: int) =
    ## Waits for the lease holder to exit, and kills it (its own child, by
    ## a pid that cannot be reused before it is reaped) if it has not
    ## within `millis`.
    let deadline = getMonoTime() + initDuration(milliseconds = millis)
    while getMonoTime() < deadline:
      if childExited(child): return
      sleep(20)
    discard kill(child, SIGKILL)
    var status: cint
    discard waitpid(child, status, 0)

  proc watchHolder(child: Pid; toChild: cint;
                   unknownBoundMillis: int): int =
    ## THE WATCHER, on Linux and darwin. It keeps the hook's credential
    ## (root, under a multi-user daemon) because only root -- with
    ## ptrace-read access, on Linux -- can read the descriptors of the root
    ## worker, and a requester cannot limit it (`prlimit` needs the same
    ## uid). It does nothing a user could steer: its only input is the
    ## hook's `extend`, `claim` and `confirmed` lines (the hook is root too)
    ## and the kernel's view of the worker. Its only output is the pipe to
    ## its own lease holder: each `extend` it forwards before the claim (the
    ## lease holder bounds them), the claim it forwards, `held` once a probe has seen the worker hold the
    ## build's lock and the hook has confirmed the claim (`HeldGate`; the
    ## lease holder then marks the lease as the build's),
    ## `warn` lines for the client (it cannot see the build's locks), a
    ## `release` line saying how it decided, and the end of the pipe, after
    ## which the lease holder gives the lease back. It
    ## writes nothing to the hook, opens nothing but the worker's `/proc`
    ## entries (Linux) and takes no lock.
    ##
    ## * Before the claim it watches the hook: the hook's end of standard
    ##   input closing means the hook is gone, and the queued lease holder
    ##   is killed (this replaces `PR_SET_PDEATHSIG`).
    ## * It forwards the claim to the lease holder, reads the one line the
    ##   hook writes after it (`confirmed`, only when the confirmation came
    ##   in time) and from then on ignores the hook, which the worker kills
    ##   when its build operation ends while the build it claimed may still
    ##   be running.
    ## * It probes every `ProbeMillis` whether the worker still holds a
    ##   `flock` on one of the build's output locks (`lockProbe`), and
    ##   decides by `releaseStep`: three free probes, or
    ##   `unknownBoundMillis` of probes that could not tell, or the worker
    ##   gone (a pidfd on Linux, else the start-time pin; on darwin the
    ##   start time from `libproc`).
    # Standard output and error are the pipe to the hook, and they belong
    # to the lease holder: the hook reads the end of that pipe as the
    # holder's exit, which must not wait for this process.
    let devNull = posix.open("/dev/null", O_RDWR)
    if devNull >= 0:
      discard dup2(devNull, 1)
      discard dup2(devNull, 2)
      discard posix.close(devNull)
    var fromHook = LineReader(fd: 0, limit: ClaimLineLimit)
    var line = ""
    while true:
      if childExited(child):
        return 0
      let got = fromHook.readLine(ProbeMillis, line)
      if got < 0:
        # The hook is gone before it claimed this lease.
        discard kill(child, SIGKILL)
        var status: cint
        discard waitpid(child, status, 0)
        return 0
      if got == 1 and line.startsWith("claim "):
        break
      if got == 1 and line == "extend":
        # The hook is relaying to the remote builder: the lease holder's
        # unclaimed time starts again (bounded there). Written without
        # blocking, and dropped when the pipe is full: the lease holder
        # runs as the requester, who can stop it, and a stopped lease
        # holder must not stop this watcher (nor, through its full input,
        # the hook).
        discard writeWithoutBlocking(toChild, "extend\n")
    let fields = line["claim ".len .. ^1].split('\t')
    var worker = 0
    try: worker = parseInt(fields[0])
    except ValueError: worker = 0
    # A lease holder that is gone is seen by `childExited`, which ends the
    # watch.
    discard writeAll(toChild, line & "\n")
    var gate = HeldGate()
    let tellHeld = proc () =
      if gate.sayHeld(): discard writeAll(toChild, "held\n")

    let locks = fields[1 .. ^1]
    when defined(macosx):
      var identity: ProcessIdentity
      let known = worker > 0 and processIdentity(worker, identity)
      let workerGone = proc (): int =
        var now: ProcessIdentity
        if not processIdentity(worker, now) or
            not sameProcess(now, identity): 1 else: 0
      let probe = proc (): int = lockProbe(locks, worker)
    elif defined(linux):
      var watch = watchWorker(worker)
      defer: watch.close()
      # The worker's /proc directory, pinned at the claim: every probe
      # reads through it, so a reused pid is never read.
      let workerDir = openWorkerDir("/proc", worker)
      defer:
        if workerDir >= 0: discard posix.close(workerDir)
      let refs = lockFileRefs(locks)
      let known = worker > 0 and watch.workerGone() != 1
      let workerGone = proc (): int = watch.workerGone()
      let probe = proc (): int = lockProbeIn(workerDir, refs)
    else:
      # No way to see the worker or its locks here: every probe is
      # unknown, so the lease goes back after the unknown bound.
      let known = worker > 0
      let workerGone = proc (): int = -1
      let probe = proc (): int = -1
    let how = if not known: "gone" else: probeUntilFree(
      probe = probe,
      workerGone = workerGone,
      unknownBoundMillis = unknownBoundMillis,
      # The watcher writes nothing to the hook: its lease holder passes
      # the warning on.
      warn = proc (message: string) =
        discard writeAll(toChild, "warn " & message & "\n"),
      # It gave up (its grant was already gone) or was killed. Before each
      # probe, the hook's `confirmed`, until it has come or cannot.
      stop = proc (): bool =
        if childExited(child): return true
        fromHook.hearConfirmed(gate)
        tellHeld()
        false,
      onHeld = proc () =
        gate.lockSeen = true
        tellHeld())
    if how == "stopped":
      return 0
    # How the release was decided, then the end of the pipe: the lease
    # holder gives the lease back and reports it.
    discard writeAll(toChild, "release " & how & "\n")
    discard posix.close(toChild)
    reapWithin(child, WatcherReapMillis)
    0

  proc runHolder*(args: seq[string]; clientVersion: string): int =
    ## `runquota nix-build-hook --hold ...`: TWO PROCESSES. The
    ## process the hook starts stays as the hook's user and becomes the
    ## watcher (`watchHolder`); its child drops to the requester and holds
    ## the lease (`holdLease`). The child talks to the hook directly on
    ## standard output; its standard input is a pipe from the watcher,
    ## which forwards the claim and closes the pipe when the build is over.
    closeInheritedFds()
    var options: HoldOptions
    if not parseHoldArgs(args, options):
      discard emit("refused bad holder arguments")
      return 2
    # A write to a pipe whose reader is gone is an error to handle, not a
    # signal that kills the process.
    signal(SIGPIPE, SIG_IGN)
    # Out of the hook's process group, both processes: the worker kills
    # that group when its build operation ends, and a claimed lease must
    # still be given back after that.
    discard setsid()
    var toChild: array[2, cint]
    if pipe(toChild) != 0:
      discard emit("refused cannot create the holder's pipe: " &
        osErrorMsg(osLastError()))
      return 1
    let child = fork()
    if child < 0:
      discard emit("refused cannot fork the holder: " &
        osErrorMsg(osLastError()))
      return 1
    if child == 0:
      # The lease holder.
      discard posix.close(toChild[1])
      discard dup2(toChild[0], 0)
      discard posix.close(toChild[0])
      # THE FORKED CHILD NEVER RETURNS into the caller's code: whatever
      # happens, it ends here with `exitnow` (no exit handlers of the
      # process it was forked from run).
      var code = 1
      try:
        try:
          discard dropPrivilegesWith(systemCredentialOps(), options.uid,
            options.gid, options.endpointGroup)
        except CatchableError as failure:
          discard emit("refused cannot act as the requester: " &
            failure.msg)
          exitnow(1)
        when defined(linux):
          # Nothing the lease holder could exec may gain privileges again
          # (darwin has no equivalent; it execs nothing).
          if prctlCall(PrSetNoNewPrivs, culong(1), culong(0), culong(0),
              culong(0)) != 0:
            discard emit("refused cannot set no_new_privs: " &
              osErrorMsg(osLastError()))
            exitnow(1)
        code = holdLease(options, clientVersion,
          cancelled = watcherGone,
          onClaim = nil,
          heldUntil = proc (worker: int; locks: seq[string];
                            input: ref LineReader;
                            markHeld: proc () {.closure.}): string =
            # Until the watcher closes the pipe (or dies), keeping how
            # the watcher decided and passing its warnings to the hook.
            # The same reader as the claim's: a watcher that decides at
            # once writes its release right behind the claim.
            result = "watcher gone"
            var line = ""
            while input[].readLine(-1, line) >= 0:
              if line.startsWith("release "):
                result = line["release ".len .. ^1]
              elif line == "held":
                markHeld()
              elif line.startsWith("warn "):
                discard emit(line))
      except CatchableError, Defect:
        code = 1
      exitnow(cint(code))
    discard posix.close(toChild[0])
    watchHolder(child, toChild[1], options.unknownReleaseMillis)

# ---------------------------------------------------------------------------
# The hook
# ---------------------------------------------------------------------------

proc holderEnv*(requester: Requester): StringTableRef =
  ## A holder's environment: the RunQuota endpoint variables of the hook's
  ## own environment (the daemon's) and the requester's session variables.
  ## NOTHING ELSE of either is passed on: the daemon's environment may hold
  ## credentials (`NIX_CONFIG` with `access-tokens`, a token for a private
  ## cache), and a holder runs as the requesting user.
  result = newStringTable(modeCaseSensitive)
  for key in HolderEndpointVars:
    if existsEnv(key): result[key] = getEnv(key)
  if requester.group.len > 0:
    result[SessionGroupEnvVar] = requester.group
    if requester.priority.len > 0:
      result[SessionPriorityEnvVar] = requester.priority
    if requester.cacheTtl.len > 0:
      result[SessionCacheTtlEnvVar] = requester.cacheTtl

when defined(posix):
  type
    Holder = ref object
      ## One derivation's holder, as the hook sees it: the write end of its
      ## watcher's standard input and the read end of its output. A holder
      ## this hook started also has its `Process` (it is this hook's child);
      ## one adopted from the previous hook at a remote build's `# accept`
      ## (`adoptHolders`) has only the two descriptors, and is ended by
      ## closing them, never by a signal to a pid.
      process: Process     ## nil for an adopted holder.
      input: cint          ## Its watcher's standard input (write end).
      output: LineReader   ## What the holder writes.
      event: string        ## The first event line, once read.
      dead: bool           ## Its output ended.
      adopted: bool
      drvPath: string      ## The derivation it holds a lease for.

    RemoteChild = object
      ## The remote-builder child (`nix __build-remote`), while one runs.
      pid: Pid             ## 0: none.
      input: cint          ## Its standard input (the hook writes); -1.
      output: LineReader   ## Its standard output and error, one pipe.

    HookState = object
      settings: HookSettings
      requester: Requester
      requesterKnown: bool
      endpointGroup: int   ## The holders' extra group, -1: none.
      workerPid: int
      pending: Table[string, Holder]
      claimed: seq[Holder]
      unavailableUntil: MonoTime
      warned: bool
      testKillDelayMillis: int  ## `TestKillDelayEnvVar`, 0: none.
      preamble: SecretBuffer
        ## Verbatim, for the remote-builder child; empty when there is no
        ## remote builder to ask.
      verbosity: string    ## The verbosity the worker gave the hook.
      chainOff: bool       ## No derivation goes to a remote builder any more
                           ## (it said `# decline-permanently`, or none can
                           ## be started).
      remote: RemoteChild
      builderFds: array[2, bool]
        ## Whether descriptors 4 and 5 (the worker's builder-output pipe)
        ## were open when the hook started.
      warnedRefusedPeer: bool
        ## A refused handoff peer was reported (once per hook).
      workerStart: string
        ## The worker's start time, which with its pid names the handoff
        ## socket and pins the worker in the peer checks (`handoffName`).
      workerUnique: uint64
        ## darwin: the worker's unique id (this hook's parent's, read at
        ## start), which a peer's parent must be; 0 when unknown.
      lastExtend: MonoTime
        ## When granted holders were last told `extend` (`readRemoteLine`).
      local: Table[string, bool]
        ## `canBuildLocally` per derivation, which does not change within a
        ## build operation.

  proc nextLine(holder: Holder; waitMillis: int; line: var string): int =
    ## The holder's next line: 1 read, 0 nothing within `waitMillis`, -1 the
    ## holder closed its output (or wrote something that is not a line).
    result = holder.output.readLine(waitMillis, line)
    if result < 0: holder.dead = true

  proc readEvent(holder: Holder; waitMillis: int): bool =
    ## Reads what the holder has written; true once its first event is in.
    if holder.event.len > 0: return true
    var line = ""
    case holder.nextLine(waitMillis, line)
    of 1: holder.event = (if line.len > 0: line else: "exited")
    of -1: holder.event = "exited"
    else: return false
    if holder.event.startsWith("granted "):
      # Talkative (`-v`): the moment the hook knows of the grant, which is
      # when a try can claim it. The daemon grants earlier, and the holder
      # passes the grant on only at its next poll, so this line, not the
      # daemon's view, says that the next willing try finds a lease. (A
      # holder adopted with its event already read was said by the hook
      # that read it.)
      try:
        stderr.write(nixLogLine("runquota: the holder for " &
          holder.drvPath & ": " & holder.event, level = 4) & "\n")
      except IOError:
        discard
    true

  proc testDelayMillis(name: string): int =
    ## A test-only delay from the hook's environment, clamped to [0, 5 s];
    ## 0 when unset or not a number.
    try: clamp(parseInt(getEnv(name).strip()), 0, 5000)
    except ValueError: 0

  proc spawnHolder(state: HookState; drvPath: string): Holder =
    let cpus = leaseCpusFor(state.settings.cores, hostCpuCount())
    let unclaimed = 2 * state.settings.pollIntervalSecs * 1000 + 1000
    var args = @[HookVerb, HoldFlag,
      "--label", "nix " & extractFilename(drvPath),
      "--cpu-milli", $(cpus * 1000),
      "--memory-bytes", $(DefaultHookMemoryPerSlot * uint64(cpus)),
      "--unclaimed-millis", $unclaimed]
    # Test-only: a late confirmation (`TestClaimDelayEnvVar`), from the
    # hook's own environment (the daemon's, which a client cannot set); the
    # holder clamps it to 5 s.
    let delay = testDelayMillis(TestClaimDelayEnvVar)
    if delay > 0:
      args.add(["--test-claim-delay-millis", $delay])
    # Test-only: a shorter bound on unknown probes, from the same
    # environment; the holder clamps it to [1 s, `UnknownReleaseMillis`].
    let shorter = getEnv(UnknownReleaseEnvVar)
    if shorter.len > 0:
      # A value that is not a number is ignored: a holder refuses arguments
      # it cannot parse, and every build would then run unadmitted.
      try:
        args.add(["--unknown-release-millis", $parseInt(shorter.strip())])
      except ValueError:
        discard
    if state.requester.uid >= 0:
      args.add(["--uid", $state.requester.uid])
      args.add(["--gid", $(if state.requester.gid >= 0: state.requester.gid
                           else: NoGroupGid)])
      if state.endpointGroup >= 0:
        args.add(["--endpoint-group", $state.endpointGroup])
    let process = startProcess(getAppFilename(), args = args,
      env = holderEnv(state.requester), options = {poStdErrToStdOut})
    Holder(process: process, input: cint(process.inputHandle),
      output: LineReader(fd: cint(process.outputHandle),
        limit: HolderLineLimit), drvPath: drvPath)

  proc closeHandles(holder: Holder) =
    ## Lets go of the holder without ending it: closes this hook's ends
    ## (and, for its own child, forgets the process without waiting).
    try:
      if holder.process != nil:
        holder.process.close()
      else:
        if holder.input >= 0: discard posix.close(holder.input)
        if holder.output.fd >= 0: discard posix.close(holder.output.fd)
    except CatchableError:
      discard
    holder.input = -1
    holder.output.fd = -1

  proc alive(holder: Holder): bool =
    ## Whether the holder still runs: for this hook's own child, whether it
    ## has exited; for an adopted one (not this hook's child), whether its
    ## output has not ended.
    if holder.process != nil:
      try: holder.process.running
      except CatchableError: false
    else:
      not holder.dead

  proc send(holder: Holder; line: string): bool =
    ## One line to the holder's watcher, unbuffered.
    holder.input >= 0 and writeAll(holder.input, line & "\n")

  proc endHolder(holder: Holder) =
    ## Ends a holder this hook started (its own child, by its pid, which
    ## cannot be reused before it is waited for). SIGKILL, so a stopped
    ## holder cannot hold the worker here.
    ##
    ## The process is the watcher, and the lease holder is its
    ## child, running as the requester, who can stop it (same uid) so that
    ## it never notices its watcher die. The watcher made itself a process
    ## group leader (`setsid`) before it forked, so the group is killed
    ## first -- while the watcher is unreaped its pid, and so that group
    ## id, can belong to no one else -- then the watcher by pid, in case it
    ## had not yet called `setsid`. (A lease holder forked in the instant
    ## between the two is not killed here; it stops waiting when it sees
    ## its watcher's pipe close, unless its requester stopped it.)
    ##
    ## An adopted holder is not this hook's child, so it gets no signal:
    ## its two descriptors are closed, and its watcher, which sees its
    ## input end before a claim, SIGKILLs its lease holder (`watchHolder`).
    if holder.process == nil:
      holder.closeHandles()
      return
    try:
      block:
        let pid = Pid(holder.process.processID)
        discard kill(-pid, SIGKILL)
      if holder.process.running:
        holder.process.kill()
        discard holder.process.waitForExit(2000)
      holder.process.close()
    except CatchableError:
      discard

  proc claim(holder: Holder; workerPid: int; locks: seq[string]): bool =
    ## Hands a granted holder its build; true once it has confirmed. A holder
    ## that already gave its grant back (its unclaimed time ran out) never
    ## confirms, and the build is not run on its lease.
    if not holder.send("claim " & $workerPid & "\t" & locks.join("\t")):
      return false
    var line = ""
    if holder.nextLine(ClaimConfirmMillis, line) != 1 or line != "claimed":
      return false
    # In time: only now may the watcher let the lease be marked as the
    # build's (`HeldGate`). A hook that gives up never writes this, and
    # kills the holder instead. If it cannot be written the lease is merely
    # never marked, and the build still runs on it.
    discard holder.send("confirmed")
    true

  proc reapClaimed(state: var HookState) =
    ## Forgets the claimed holders that have exited, passing on what each
    ## said about its release to the client's talkative log (`-v`).
    var kept: seq[Holder] = @[]
    for holder in state.claimed:
      # What it has said since: a warning for the client (it cannot see
      # the build's locks), or how it gave its lease back.
      var line = ""
      var got = 0
      while true:
        got = holder.output.readLine(0, line)
        if got != 1: break
        if line.startsWith("released "):
          stderr.write(nixLogLine("runquota: a lease was given back (" &
            line["released ".len .. ^1] & ")", level = 4) & "\n")
        elif line.startsWith("warn "):
          stderr.write(nixLogLine("runquota: " & line["warn ".len .. ^1],
            level = 1) & "\n")
      if got < 0: holder.dead = true
      if holder.alive: kept.add(holder)
      else: holder.closeHandles()
    state.claimed = kept

  proc warn(state: var HookState; message: string) =
    if not state.warned:
      stderr.write(nixLogLine("runquota: " & message) & "\n")
      state.warned = true

  proc decide*(state: var HookState; request: TryRequest): string =
    ## The reply to one `try`.
    state.reapClaimed()
    if state.settings.maxJobs <= 0:
      # `max-jobs = 0`: this worker never builds locally, so no lease would
      # ever be used. Declining lets Nix say so instead of postponing forever.
      return "decline"
    if request.drvPath.len == 0:
      return "decline"
    if getMonoTime() < state.unavailableUntil:
      return "decline"
    if not state.requesterKnown:
      state.requester = findRequester(state.workerPid)
      state.requesterKnown = true
      # The group the holders keep so they can reach the endpoint this hook
      # would connect to (its own endpoint, from the daemon's environment;
      # never one the client names). Only a root hook drops privileges.
      var groupNote = ""
      if geteuid() == 0 and state.requester.uid > 0:
        # The endpoint and its policy as the holder will see them (it gets
        # this process's endpoint variables): a directory the policy does
        # not trust (owner, group, mode; `endpointDirectoryTrust`) gives no
        # group, and neither does a scope the policy refuses.
        try:
          let endpoint = defaultEndpoint()
          let policy = rendezvousPolicy()
          let trust = endpointDirectoryTrust(endpoint, policy)
          if policy.scope != rendezvousPrivate and trust.reason != trustOk:
            groupNote = "the endpoint directory is not trusted (" &
              trust.message & "); the holders keep their gid alone"
          else:
            let found = endpointGroupFor(systemGroupOps(), endpoint.path,
              policy.scope == rendezvousPrivate, state.requester.uid,
              if state.requester.gid >= 0: state.requester.gid
              else: NoGroupGid,
              int(policy.groupGid))
            state.endpointGroup = found.group
            groupNote = found.diagnostic
            if found.group >= 0:
              groupNote = "keeping the endpoint's group " & $found.group
        except CatchableError as failure:
          groupNote = "the endpoint policy is invalid (" & failure.msg &
            "); the holders keep their gid alone"
      # Talkative (`-v`): who the leases are for, and how that was found.
      stderr.write(nixLogLine("runquota: leases for uid " &
        $state.requester.uid & " in group '" &
        (if state.requester.group.len > 0: state.requester.group
         else: "interactive") & "' (" & state.requester.how &
        (if groupNote.len > 0: "; " & groupNote else: "") & ")",
        level = 4) & "\n")

    var holder = state.pending.getOrDefault(request.drvPath)
    if holder != nil and holder.adopted and holder.readEvent(0) and
        holder.event == "exited":
      # An adopted holder that died without a word (the hook that started
      # it ended it after all): not a refusal, just no holder; ask again.
      state.pending.del(request.drvPath)
      holder.closeHandles()
      holder = nil
    if holder == nil:
      let cap = max(1, min(state.settings.maxJobs, hostCpuCount()))
      if not request.amWilling or state.pending.len >= cap:
        return "postpone"
      try:
        holder = state.spawnHolder(request.drvPath)
      except CatchableError as failure:
        state.warn("cannot start the lease holder (" & failure.msg &
          "); building unadmitted")
        return "decline"
      state.pending[request.drvPath] = holder
      discard holder.readEvent(ImmediateGrantMillis)
    elif not holder.readEvent(0):
      return "postpone"
    if holder.event.len == 0:
      return "postpone"
    if holder.event.startsWith("granted "):
      if not request.amWilling:
        return "postpone"
      var locks: seq[string] = @[]
      try:
        locks = outputLockPaths(request.drvPath,
          parseDrvOutputs(readRegularFile(realStorePath(request.drvPath,
            state.settings.store), DrvFileLimit)), state.settings.store)
      except CatchableError as failure:
        state.warn("cannot read " & request.drvPath & " (" & failure.msg &
          "); building it unadmitted")
      state.pending.del(request.drvPath)
      if locks.len == 0:
        holder.endHolder()
        return "decline"
      if not holder.claim(state.workerPid, locks):
        # Its grant is gone, or it confirmed late; ask again on the next
        # try. Killing a late holder leaves nothing behind: its lease is
        # marked as the build's only once the hook has written `confirmed`
        # to its watcher, which a hook that gives up never does, so the
        # lease is merely granted and the daemon releases it with the
        # connection.
        try:
          if holder.alive:
            try:
              stderr.write(nixLogLine("runquota: the holder for " &
                request.drvPath & ": confirmation late, postponed",
                level = 4) & "\n")
            except IOError:
              discard
            if state.testKillDelayMillis > 0:
              sleep(state.testKillDelayMillis)
        finally:
          # Whatever happened above: it is in neither `pending` nor
          # `claimed` any more, so nothing else would end it.
          holder.endHolder()
        return "postpone"
      state.claimed.add(holder)
      return "decline"
    # `unavailable`, `refused`, or the holder exited without a word.
    state.pending.del(request.drvPath)
    holder.endHolder()
    if holder.event.startsWith("unavailable"):
      state.unavailableUntil = getMonoTime() +
        initDuration(milliseconds = UnavailableRetryMillis)
      state.warn(holder.event["unavailable".len .. ^1].strip() &
        "; nix-daemon builds run unadmitted")
    else:
      state.warn("no lease for " & request.drvPath & " (" & holder.event &
        "); building it unadmitted")
    "decline"

  proc reply(answer: string): bool =
    try:
      stderr.write("# " & answer & "\n")
      stderr.flushFile()
      true
    except IOError:
      false

  # -------------------------------------------------------------------------
  # Remote builders: the `nix __build-remote` child
  # -------------------------------------------------------------------------

  type
    FdInputStream = ref object of Stream
      ## The worker's requests, read straight from descriptor 0 with no
      ## buffering: after a remote build's `# accept` the hook copies the
      ## rest of that descriptor to the child as bytes, and nothing may be
      ## left behind in a buffer.
      fd: cint

  proc fdReadData(s: Stream; buffer: pointer; bufLen: int): int {.
      nimcall, raises: [Defect, IOError, OSError], tags: [ReadIOEffect],
      gcsafe.} =
    let stream = FdInputStream(s)
    while result < bufLen:
      let n = posix.read(stream.fd, cast[pointer](cast[int](buffer) + result),
        bufLen - result)
      if n > 0:
        result += n
      elif n < 0 and errno == EINTR:
        continue
      else:
        break

  proc newFdInputStream(fd: cint): FdInputStream =
    result = FdInputStream(fd: fd)
    result.readDataImpl = fdReadData

  proc chainWarn(message: string) =
    ## A warning to the client about the remote builder. Unlike `warn`, not
    ## once per build operation: each says what happened to one derivation.
    try:
      stderr.write(nixLogLine("runquota: " & message) & "\n")
      stderr.flushFile()
    except IOError:
      discard

  proc statusText(status: cint): string =
    if WIFEXITED(status): "exited with status " & $WEXITSTATUS(status)
    elif WIFSIGNALED(status): "was killed by signal " & $WTERMSIG(status)
    else: "ended (wait status " & $status & ")"

  proc exitCodeOf(status: cint): int =
    ## The hook's own exit code for a child's wait status: its exit code, or
    ## 128 plus the signal that killed it.
    if WIFEXITED(status): int(WEXITSTATUS(status))
    elif WIFSIGNALED(status): 128 + int(WTERMSIG(status))
    else: 1

  proc setCloseOnExec(fd: cint) =
    discard fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) or FD_CLOEXEC)

  proc closeRemoteFds(remote: var RemoteChild) =
    if remote.input >= 0:
      discard posix.close(remote.input)
      remote.input = -1
    if remote.output.fd >= 0:
      discard posix.close(remote.output.fd)
      remote.output.fd = -1
    remote.output.buffer = ""

  proc killRemote(state: var HookState): cint =
    ## Kills and reaps the child (its own child, by a pid that cannot be
    ## reused before it is reaped); its wait status.
    if state.remote.pid <= 0: return 0
    discard kill(state.remote.pid, SIGKILL)
    discard waitpid(state.remote.pid, result, 0)
    state.remote.pid = 0
    state.remote.closeRemoteFds()

  proc reapRemoteIfExited(state: var HookState) =
    ## Forgets a child that has exited since it last answered (it is
    ## reaped): the next relayed `try` starts a new one.
    if state.remote.pid <= 0: return
    var status: cint
    if waitpid(state.remote.pid, status, WNOHANG) == state.remote.pid:
      state.remote.pid = 0
      state.remote.closeRemoteFds()

  proc startRemote(state: var HookState): string =
    ## Starts the remote-builder child and writes it the preamble; "" when
    ## it runs, else why it could not be started. See the module header and
    ## Build-Engine § Nix daemon builds under leases, "Remote builders":
    ## the program Nix would run as its own hook, `__build-remote` and the
    ## verbosity, the hook's environment, standard input from the hook,
    ## standard output and error to it, descriptors 4 and 5 as the hook has
    ## them and nothing else, default signal dispositions, an empty signal
    ## mask, and the hook's process group (so the worker's kill of that
    ## group reaches it, as it reaches Nix's own hook).
    # The worker's executable, taken only while the worker is still this
    # process's parent, checked before AND after the read: a worker that
    # exited between the two may have had its pid reused by another
    # process, whose executable must not be run.
    var workerExe = ""
    if int(getppid()) == state.workerPid:
      workerExe = workerExecutable(state.workerPid)
      if int(getppid()) != state.workerPid: workerExe = ""
    let program = remoteProgramFrom(getEnv("NIX_BIN_DIR"), workerExe,
      # As Nix's own last resort, the name looked up on PATH, not resolved
      # through links (`nix` is often a link into the store).
      findExe("nix", followSymlinks = false))
    if program.len == 0:
      return "no `nix` to run as the remote builder (NIX_BIN_DIR, the " &
        "daemon's executable '" & workerExe & "' and PATH were tried)"
    var toChild, fromChild, failure: array[2, cint]
    if pipe(toChild) != 0:
      return "cannot create a pipe: " & osErrorMsg(osLastError())
    if pipe(fromChild) != 0:
      let error = osErrorMsg(osLastError())
      discard posix.close(toChild[0]); discard posix.close(toChild[1])
      return "cannot create a pipe: " & error
    if pipe(failure) != 0:
      let error = osErrorMsg(osLastError())
      for fd in [toChild[0], toChild[1], fromChild[0], fromChild[1]]:
        discard posix.close(fd)
      return "cannot create a pipe: " & error
    for fd in [toChild[1], fromChild[0], failure[0], failure[1]]:
      setCloseOnExec(fd)
    # Everything the child needs is built before the fork: after it, the
    # child only makes system calls.
    var env: seq[string] = @[]
    for key, value in envPairs(): env.add(key & "=" & value)
    let argv = allocCStringArray([program, RemoteHookArg, state.verbosity])
    let envp = allocCStringArray(env)
    var keep: seq[cint] = @[]
    if state.builderFds[0]: keep.add(4)
    if state.builderFds[1]: keep.add(5)
    keep.add(failure[1])
    var sorted = keep
    sorted.sort()
    let pid = fork()
    if pid == 0:
      # The child. It allocates (the descriptor list in `closeAllFdsBut`),
      # which is safe here only because the hook is single-threaded: no
      # other thread can hold the allocator's lock across the fork. Beyond
      # that, only system calls, and no Nim exception escapes.
      discard dup2(toChild[0], 0)
      discard dup2(fromChild[1], 1)
      discard dup2(fromChild[1], 2)
      closeAllFdsBut(sorted)
      for sig in [SIGPIPE, SIGTERM, SIGINT, SIGHUP]:
        signal(sig, SIG_DFL)
      var none, old: Sigset
      discard sigemptyset(none)
      discard sigprocmask(SIG_SETMASK, none, old)
      discard execve(argv[0], argv, envp)
      var code = cint(errno)
      discard posix.write(failure[1], addr code, sizeof(code))
      exitnow(127)
    deallocCStringArray(argv)
    deallocCStringArray(envp)
    discard posix.close(toChild[0])
    discard posix.close(fromChild[1])
    discard posix.close(failure[1])
    if pid < 0:
      let error = osErrorMsg(osLastError())
      for fd in [toChild[1], fromChild[0], failure[0]]:
        discard posix.close(fd)
      return "cannot fork: " & error
    # The child closes its end of `failure` by `exec` (close-on-exec), or
    # writes `errno` there when `exec` fails.
    var code: cint
    var got = 0
    while true:
      got = posix.read(failure[0], addr code, sizeof(code))
      if got < 0 and errno == EINTR: continue
      break
    discard posix.close(failure[0])
    if got == sizeof(code):
      var status: cint
      discard waitpid(pid, status, 0)
      discard posix.close(toChild[1])
      discard posix.close(fromChild[0])
      return "cannot run " & program & ": " & osErrorMsg(OSErrorCode(code))
    state.remote = RemoteChild(pid: pid, input: toChild[1],
      output: LineReader(fd: fromChild[0], limit: RemoteLineLimit))
    # If it cannot be written the child has already gone; the relay that
    # follows sees that and says so.
    discard writeAll(toChild[1], state.preamble.bytes, state.preamble.len)
    ""

  type
    RelayOutcome = enum
      roAnswer     ## `answer` is the reply to write (`# postpone`).
      roAccepted   ## The child accepted; the machine line is in `answer`.
      roLocal      ## The child did not take it (it declined, or died or
                   ## misbehaved before it answered, or none could be
                   ## started): the derivation takes the LOCAL path,
                   ## `decide`, so that nothing reaches the worker as a
                   ## local build without a lease.

  const RemoteName = "the remote builder (nix " & RemoteHookArg & ")"

  proc extendGranted(state: var HookState) =
    ## Tells every granted, unclaimed holder of this hook to keep its grant
    ## a while longer: the worker cannot claim it while it waits on the
    ## remote builder (Build-Engine § Nix daemon builds under leases,
    ## "Remote builders", the relay's bound on grants).
    for _, holder in state.pending:
      if holder.readEvent(0) and holder.event.startsWith("granted "):
        discard holder.send("extend")

  proc readRemoteLine(state: var HookState; line: var string): int =
    ## The child's next line, with no bound of its own, telling the granted
    ## holders `extend` whenever `ExtendTickMillis` have passed since the
    ## last time, however often the child writes: a child that logs every
    ## half second must not starve the keep-alive.
    while true:
      let now = getMonoTime()
      if (now - state.lastExtend).inMilliseconds >= ExtendTickMillis:
        state.extendGranted()
        state.lastExtend = now
      let left = ExtendTickMillis -
        int((getMonoTime() - state.lastExtend).inMilliseconds)
      result = state.remote.output.readLine(max(1, left), line)
      if result != 0: return

  proc relayTry(state: var HookState; request: TryRequest;
                answer: var string): RelayOutcome =
    ## One `try` the hook judges it cannot build locally, relayed to the
    ## child. The hook and the worker can disagree about what is local (the
    ## worker's store features are fixed when it opens its store, and a
    ## trusted client's `--option system-features` changes only the
    ## preamble's), so a derivation the child does not take is never
    ## answered `# decline` straight away: it takes the local path.
    answer = "decline"
    if state.chainOff:
      return roLocal
    state.reapRemoteIfExited()
    if state.remote.pid <= 0:
      let problem = state.startRemote()
      if problem.len > 0:
        state.chainOff = true
        chainWarn(problem & "; derivations this host cannot build take " &
          "the local path")
        return roLocal
    let drv = request.drvPath
    if not writeAll(state.remote.input, tryWire(request)):
      let status = state.killRemote()
      chainWarn(RemoteName & " " & statusText(status) &
        " before it was asked about " & drv & ", which takes the local path")
      return roLocal
    var line = ""
    while true:
      if state.readRemoteLine(line) != 1:
        let tooLong = state.remote.output.buffer.len > RemoteLineLimit
        let status = state.killRemote()
        chainWarn(RemoteName & " " &
          (if tooLong: "wrote a line longer than " & $RemoteLineLimit &
             " bytes and " & statusText(status) & " (killed)"
           else: statusText(status)) &
          " before it answered about " & drv & ", which takes the local path")
        return roLocal
      if not line.startsWith("# "):
        # A structured log message or a plain line: the worker's to read,
        # unchanged and in order (`tryBuildHook` handles both).
        try:
          stderr.write(line & "\n")
          stderr.flushFile()
        except IOError:
          discard
        continue
      let word = line[2 .. ^1]
      case word
      of "postpone":
        answer = word
        return roAnswer
      of "decline":
        return roLocal
      of "decline-permanently":
        # Not passed on: the worker would stop asking this hook anything,
        # and its local builds would run without leases.
        state.chainOff = true
        try:
          stderr.write(nixLogLine("runquota: " & RemoteName & " declined " &
            "permanently; derivations this host cannot build take the " &
            "local path for the rest of this build operation", level = 4) &
            "\n")
        except IOError:
          discard
        return roLocal
      of "accept":
        var machine = ""
        if state.readRemoteLine(machine) != 1:
          let status = state.killRemote()
          chainWarn(RemoteName & " accepted " & drv & " but " &
            statusText(status) & " before naming the machine; it takes " &
            "the local path")
          return roLocal
        answer = machine
        return roAccepted
      else:
        let status = state.killRemote()
        chainWarn(RemoteName & " answered '" & word & "', which is not a " &
          "build-hook reply; it was killed (" & statusText(status) & ") and " &
          drv & " takes the local path")
        return roLocal

  proc waitRemoteBounded(state: var HookState): cint =
    ## The child's wait status once its output has ended: it is given
    ## `RemoteExitWaitMillis` to exit, then killed (SIGKILL) and reaped.
    ## Nix bounds its wait for its own hook the same way: `Pid::kill` sends
    ## the kill signal and, past the kill timeout (500 ms in Nix 2.35's
    ## `HookInstance`), SIGKILL
    ## (https://github.com/NixOS/nix/blob/2.35.2/src/libutil/unix/processes.cc#L75-L115).
    let deadline = getMonoTime() +
      initDuration(milliseconds = RemoteExitWaitMillis)
    while getMonoTime() < deadline:
      let reaped = waitpid(state.remote.pid, result, WNOHANG)
      if reaped == state.remote.pid:
        state.remote.pid = 0
        state.remote.closeRemoteFds()
        return
      if reaped < 0 and errno != EINTR:
        break
      sleep(10)
    result = state.killRemote()

  # -------------------------------------------------------------------------
  # The holder handoff: queued holders survive a remote build's `# accept`
  # -------------------------------------------------------------------------
  #
  # At `# accept` the worker gives this hook to the remote build and starts
  # a NEW hook for its later `try`s (`std::move(worker.hook)` in
  # `buildWithHook`). This hook keeps its pending holders and offers them to
  # the next hook over a Unix socket FILE in a directory only the daemon's
  # user can enter (root's `/run/runquota-nix-hook` on Linux,
  # `/var/run/runquota-nix-hook` on darwin; mode 0700), named after the
  # worker (pid and start time); the next hook connects right after the
  # preamble. Each side checks that its peer runs as this process's own
  # user and is a child of the same worker. The holders' two pipe ends cross
  # with SCM_RIGHTS, so their requests stay queued in `runquotad`: the same
  # lease rows, the same queue positions, the same starvation clocks. The
  # handoff is all or nothing. (Linux used an abstract name until review:
  # one has no permissions, so any local user could take it first.)

  {.emit: """
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <stddef.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#ifdef __APPLE__
#include <sys/ucred.h>
#endif

static socklen_t rq_ho_addr(struct sockaddr_un *a, const char *path,
                            int len) {
  memset(a, 0, sizeof *a);
  a->sun_family = AF_UNIX;
  if (len + 1 > (int)sizeof(a->sun_path)) return 0;
  memcpy(a->sun_path, path, (size_t)len);
  return (socklen_t)(offsetof(struct sockaddr_un, sun_path) + len + 1);
}

static int rq_ho_socket(void) {
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return -errno;
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  return fd;
}

/* A listening socket at `path`, non-blocking; -errno. */
static int rq_ho_listen(const char *path, int len) {
  struct sockaddr_un a;
  socklen_t alen = rq_ho_addr(&a, path, len);
  if (alen == 0) return -ENAMETOOLONG;
  int fd = rq_ho_socket();
  if (fd < 0) return fd;
  if (bind(fd, (struct sockaddr *)&a, alen) != 0 || listen(fd, 4) != 0) {
    int e = errno; close(fd); return -e;
  }
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
  return fd;
}

/* A NON-BLOCKING connection to `path`: a listener whose backlog is full
   (EAGAIN) or a connection that would wait (EINPROGRESS) is given up at
   once, so no listener can hold the hook. The socket stays non-blocking;
   the reads on it wait through poll(2) under the handoff's deadline, and
   its one write (`ok`, two bytes) is to an empty send buffer. */
static int rq_ho_connect(const char *path, int len) {
  struct sockaddr_un a;
  socklen_t alen = rq_ho_addr(&a, path, len);
  if (alen == 0) return -ENAMETOOLONG;
  int fd = rq_ho_socket();
  if (fd < 0) return fd;
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
  if (connect(fd, (struct sockaddr *)&a, alen) != 0) {
    int e = errno; close(fd); return -e;
  }
  return fd;
}

/* An accepted connection, non-blocking: every send on it waits through
   poll(2) under the handoff's deadline (`sendHolders`). */
static int rq_ho_accept(int lfd) {
  int fd = accept(lfd, NULL, NULL);
  if (fd < 0) return -errno;
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
  return fd;
}

/* The peer's pid and uid, from the kernel: SO_PEERCRED on Linux,
   LOCAL_PEERCRED and LOCAL_PEERPID on darwin. 0, or -errno. */
/* The peer's pid and uid. *uid is set (and *pid is -1) when only the pid
   cannot be read: darwin answers LOCAL_PEERPID with ENOTCONN once the peer
   has closed its end, while LOCAL_PEERCRED still answers (measured on m3,
   2026-11-29). */
static int rq_ho_peer(int fd, int *pid, int *uid) {
#ifdef __APPLE__
  struct xucred cred; socklen_t clen = sizeof cred;
  *pid = -1; *uid = -1;
  if (getsockopt(fd, 0 /* SOL_LOCAL */, LOCAL_PEERCRED, &cred, &clen) != 0)
    return -errno;
  if (cred.cr_version != XUCRED_VERSION) return -EPROTO;
  *uid = (int)cred.cr_uid;
  pid_t p = 0; socklen_t plen = sizeof p;
  if (getsockopt(fd, 0 /* SOL_LOCAL */, LOCAL_PEERPID, &p, &plen) != 0)
    return -errno;
  *pid = (int)p;
  return 0;
#else
  struct ucred cred; socklen_t clen = sizeof cred;
  *pid = -1; *uid = -1;
  if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &clen) != 0)
    return -errno;
  *pid = (int)cred.pid; *uid = (int)cred.uid;
  return 0;
#endif
}

/* The peer's pidfd, or -errno. SO_PEERPIDFD (Linux 6.5+, socket(7))
   refers to the very process that connected, so it cannot be confused with
   a later process given the same pid. The kernel installs it close-on-exec
   (`pidfd_prepare` -> `__pidfd_prepare`, `get_unused_fd_flags(O_CLOEXEC)`,
   kernel/fork.c). A reaped peer: before Linux 6.16, -EINVAL (it has no
   task any more: `pidfd_prepare`'s `pid_has_task` check; measured on Linux
   6.12, 2026-11-29); from 6.16 a stale pidfd (PIDFD_STALE) that already
   polls readable, so `pidfdExited` decides. -ESRCH is accepted as "gone"
   as defence only. -ENOPROTOOPT where the kernel lacks the option, and on
   darwin, which has no pidfds; anything else (-EMFILE, -ENFILE, -EPERM from a
   seccomp filter, -ENODATA with no peer pid recorded) says nothing about
   the peer. See net/core/sock.c, `sk_getsockopt`, case SO_PEERPIDFD:
   https://github.com/torvalds/linux/blob/v6.12/net/core/sock.c */
static int rq_ho_peer_pidfd(int fd) {
#if defined(__linux__)
#ifndef SO_PEERPIDFD
#define SO_PEERPIDFD 77
#endif
  int pidfd = -1; socklen_t len = sizeof pidfd;
  if (getsockopt(fd, SOL_SOCKET, SO_PEERPIDFD, &pidfd, &len) != 0)
    return -errno;
  return pidfd;
#else
  (void)fd;
  return -ENOPROTOOPT;
#endif
}

/* One record: `len` bytes and up to two descriptors, in one sendmsg so the
   descriptors travel with the record's first byte. */
static int rq_ho_send(int fd, const void *buf, int len, const int *fds,
                      int nfds) {
  struct msghdr m; struct iovec v;
  char control[CMSG_SPACE(2 * sizeof(int))];
  memset(&m, 0, sizeof m); memset(control, 0, sizeof control);
  v.iov_base = (void *)buf; v.iov_len = (size_t)len;
  m.msg_iov = &v; m.msg_iovlen = 1;
  if (nfds > 0) {
    m.msg_control = control;
    m.msg_controllen = CMSG_SPACE((size_t)nfds * sizeof(int));
    struct cmsghdr *c = CMSG_FIRSTHDR(&m);
    c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN((size_t)nfds * sizeof(int));
    memcpy(CMSG_DATA(c), fds, (size_t)nfds * sizeof(int));
  }
  ssize_t n;
  do { n = sendmsg(fd, &m, 0); } while (n < 0 && errno == EINTR);
  return n < 0 ? -errno : (int)n;
}

/* Reads up to `len` bytes and the descriptors that came with them (made
   close-on-exec). Returns the bytes read, or -errno: -EMSGSIZE when the
   ancillary data was cut (MSG_CTRUNC) or held more than `maxfds`, with
   every descriptor received closed. *nfds is the count kept. The control
   buffer has room for 64 descriptors, far more than a record may carry,
   because darwin installs every descriptor sent even when the buffer
   cannot show them (a message cut short leaks what it cannot show); 64
   leaves a sender that sends more than that the only way to leak. */
static int rq_ho_recv(int fd, void *buf, int len, int *fds, int maxfds,
                      int *nfds) {
  struct msghdr m; struct iovec v;
  char control[CMSG_SPACE(64 * sizeof(int))];
  memset(&m, 0, sizeof m);
  v.iov_base = buf; v.iov_len = (size_t)len;
  m.msg_iov = &v; m.msg_iovlen = 1;
  m.msg_control = control; m.msg_controllen = sizeof control;
  ssize_t n;
  do { n = recvmsg(fd, &m, 0); } while (n < 0 && errno == EINTR);
  *nfds = 0;
  if (n < 0) return -errno;
  int overflow = (m.msg_flags & MSG_CTRUNC) != 0;
  for (struct cmsghdr *c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c)) {
    if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS) continue;
    int count = (int)((c->cmsg_len - CMSG_LEN(0)) / sizeof(int));
    if (count < 0) count = 0;
    /* A cut message's header may claim more descriptors than reached the
       buffer (darwin): read only what is in it, never past it. */
    int *got = (int *)CMSG_DATA(c);
    char *end = control + m.msg_controllen;
    int room = (int)((end - (char *)got) / (int)sizeof(int));
    if (count > room) { count = room < 0 ? 0 : room; overflow = 1; }
    for (int i = 0; i < count; i++) {
      fcntl(got[i], F_SETFD, FD_CLOEXEC);
      if (*nfds < maxfds) fds[(*nfds)++] = got[i];
      else { close(got[i]); overflow = 1; }
    }
  }
  if (overflow) {
    for (int i = 0; i < *nfds; i++) close(fds[i]);
    *nfds = 0;
    return -EMSGSIZE;
  }
  return (int)n;
}

/* Whether `fd` is a pipe (or FIFO): a holder's ends never are anything
   else. */
static int rq_ho_is_pipe(int fd) {
  struct stat st;
  return fstat(fd, &st) == 0 && S_ISFIFO(st.st_mode);
}

#if defined(__linux__)
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <linux/sock_diag.h>
#include <linux/unix_diag.h>
/* RQ_HO_NO_UNIX_DIAG: this kernel has no unix_diag. */
#define RQ_HO_NO_UNIX_DIAG (-1000000LL)
/* One unix_diag query (NETLINK_SOCK_DIAG, UDIAG_SHOW_PEER for the inode of
   the socket `fd`; see sock_diag(7)): the peer's inode, 0 when no process
   holds the peer any more (the kernel reports an orphaned peer's inode as
   0, `sock_i_ino` of a socket with no file) or there is no peer, or the
   kernel's -errno as it came. RQ_HO_NO_UNIX_DIAG only when there is no
   NETLINK_SOCK_DIAG at all. An empty or unrecognised reply is -EPROTO
   (refused, never read as "nobody holds it"). Waits at most 1 s. */
static long long rq_ho_unix_diag_query(int fd) {
  struct stat st;
  if (fstat(fd, &st) != 0) return -errno;
  int nl = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC, NETLINK_SOCK_DIAG);
  if (nl < 0) {
    int e = errno;
    return (e == EPROTONOSUPPORT || e == EAFNOSUPPORT) ? RQ_HO_NO_UNIX_DIAG
                                                       : -e;
  }
  struct timeval tv = { 1, 0 };
  setsockopt(nl, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
  struct { struct nlmsghdr nlh; struct unix_diag_req r; } req;
  memset(&req, 0, sizeof req);
  req.nlh.nlmsg_len = sizeof req;
  req.nlh.nlmsg_type = SOCK_DIAG_BY_FAMILY;
  req.nlh.nlmsg_flags = NLM_F_REQUEST;
  req.r.sdiag_family = AF_UNIX;
  req.r.udiag_states = ~0U;
  req.r.udiag_ino = (unsigned)st.st_ino;
  req.r.udiag_show = UDIAG_SHOW_PEER;
  req.r.udiag_cookie[0] = req.r.udiag_cookie[1] = ~0U;   /* no cookie */
  struct sockaddr_nl sa; memset(&sa, 0, sizeof sa); sa.nl_family = AF_NETLINK;
  if (sendto(nl, &req, sizeof req, 0, (struct sockaddr *)&sa, sizeof sa) < 0) {
    int e = errno; close(nl); return -e;
  }
  long long result = -EPROTO;   /* nothing recognised: refused */
  char buf[8192];
  ssize_t n = recv(nl, buf, sizeof buf, 0);
  if (n < 0) { int e = errno; close(nl); return -e; }
  struct nlmsghdr *h = (struct nlmsghdr *)buf;
  for (; NLMSG_OK(h, (size_t)n); h = NLMSG_NEXT(h, n)) {
    if (h->nlmsg_type == NLMSG_ERROR) {
      struct nlmsgerr *err = (struct nlmsgerr *)NLMSG_DATA(h);
      result = err->error < 0 ? err->error : -EPROTO;
      break;
    }
    if (h->nlmsg_type != SOCK_DIAG_BY_FAMILY) continue;
    struct unix_diag_msg *m = (struct unix_diag_msg *)NLMSG_DATA(h);
    if (m->udiag_ino != (unsigned)st.st_ino) continue;
    result = 0;   /* found; no peer attribute: nobody holds a peer */
    int len = (int)(h->nlmsg_len - NLMSG_LENGTH(sizeof *m));
    struct rtattr *a = (struct rtattr *)(m + 1);
    for (; RTA_OK(a, len); a = RTA_NEXT(a, len))
      if (a->rta_type == UNIX_DIAG_PEER &&
          RTA_PAYLOAD(a) >= sizeof(unsigned))
        result = *(unsigned *)RTA_DATA(a);
    break;
  }
  close(nl);
  return result;
}

/* The inode of the socket at the other end of the Unix connection `fd`,
   as `rq_ho_unix_diag_query` gives it, or RQ_HO_NO_UNIX_DIAG when this
   kernel has no unix_diag. -ENOENT for the connection is ambiguous: the
   family's handler may be missing (sock_diag answers -ENOENT then,
   net/core/sock_diag.c), or the socket may live in another network
   namespace (an accepted socket is made in the CONNECTOR's namespace,
   `unix_stream_connect`, and unix_diag sees only the asking socket's
   namespace). So the kernel is asked once more about a socket pair made
   here and now in this process's own namespace: only if that is not
   found either is unix_diag absent; otherwise the connection's -ENOENT
   stands, and the peer is refused. */
static long long rq_ho_unix_peer_ino(int fd) {
  long long r = rq_ho_unix_diag_query(fd);
  if (r != -ENOENT && r != -EOPNOTSUPP) return r;
  int pair[2];
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair) != 0)
    return -errno;
  long long own = rq_ho_unix_diag_query(pair[0]);
  close(pair[0]); close(pair[1]);
  /* Test-only (RUNQUOTA_NIX_HOOK_TEST_UNIX_DIAG_PROBE_FAILS, the daemon's
     environment): the probe fails for a reason that says nothing. */
  const char *fail = getenv("RUNQUOTA_NIX_HOOK_TEST_UNIX_DIAG_PROBE_FAILS");
  if (fail && *fail) own = -ENOBUFS;
  if (own == -ENOENT || own == -EOPNOTSUPP || own == RQ_HO_NO_UNIX_DIAG)
    return RQ_HO_NO_UNIX_DIAG;
  /* The probe itself failed (no descriptor, no buffer, no answer in 1 s):
     nothing is known about unix_diag, so that error is the answer, not
     the connection's ENOENT, which would read as another namespace. */
  if (own < 0) return own;
  return r;
}

/* 1 when process `pid` has a descriptor on the socket with inode `ino`
   (a `socket:[ino]` link in /proc/<pid>/fd), 0 when it has none, -errno
   when its descriptors cannot be listed (it is gone, or not ours). */
static int rq_ho_holds_ino(int pid, unsigned long long ino) {
  char dir[64], path[128], link[64], want[64];
  snprintf(dir, sizeof dir, "/proc/%d/fd", pid);
  snprintf(want, sizeof want, "socket:[%llu]", ino);
  DIR *d = opendir(dir);
  if (!d) return -errno;
  int found = 0;
  struct dirent *e;
  while (!found && (e = readdir(d)) != NULL) {
    if (e->d_name[0] == '.') continue;
    snprintf(path, sizeof path, "%s/%s", dir, e->d_name);
    ssize_t n = readlink(path, link, sizeof link - 1);
    if (n <= 0) continue;
    link[n] = 0;
    if (strcmp(link, want) == 0) found = 1;
  }
  closedir(d);
  return found;
}
#endif

#ifdef __APPLE__
#include <stdint.h>
#include <stdlib.h>
#include <libproc.h>
#include <sys/proc_info.h>
/* PROC_PIDUNIQIDENTIFIERINFO (17) and its result: XNU's private
   bsd/sys/proc_info_private.h (56 bytes, asserted there). A process's
   unique id is never reused within a boot; p_puniqueid is its parent's at
   fork. */
struct rq_ho_uniq {
  uint8_t uuid[16]; uint64_t uniqueid; uint64_t puniqueid;
  int32_t idversion; uint32_t reserve2; uint64_t reserve3, reserve4;
};
_Static_assert(sizeof(struct rq_ho_uniq) == 56, "proc_uniqidentifierinfo");

/* The unique id of `pid` and of its parent; -errno when it cannot be read
   (the process is gone). */
static int rq_ho_uniq(int pid, unsigned long long *self,
                      unsigned long long *parent) {
  struct rq_ho_uniq u; memset(&u, 0, sizeof u);
  int n = proc_pidinfo(pid, 17, 0, &u, sizeof u);
  if (n != (int)sizeof u) return errno ? -errno : -ESRCH;
  *self = u.uniqueid; *parent = u.puniqueid;
  return 0;
}

/* The kernel's (address-permuted) name for the socket at the other end of
   this process's Unix connection `fd`: PROC_PIDFDSOCKETINFO's
   unsi_conn_pcb; 0 when it cannot be read. */
static unsigned long long rq_ho_peer_pcb(int fd) {
  struct socket_fdinfo si;
  int n = proc_pidfdinfo(getpid(), fd, PROC_PIDFDSOCKETINFO, &si, sizeof si);
  if (n != (int)sizeof si || si.psi.soi_kind != SOCKINFO_UN) return 0;
  return si.psi.soi_proto.pri_un.unsi_conn_pcb;
}

/* 1 when process `pid` has a descriptor on the Unix socket named `pcb`
   (PROC_PIDLISTFDS, then PROC_PIDFDSOCKETINFO per socket), 0 when none,
   -errno when its descriptors cannot be listed. */
static int rq_ho_holds_pcb(int pid, unsigned long long pcb) {
  int size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
  if (size <= 0) return errno ? -errno : -ESRCH;
  size += 64 * (int)sizeof(struct proc_fdinfo);   /* room to grow */
  struct proc_fdinfo *fds = malloc((size_t)size);
  if (!fds) return -ENOMEM;
  size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, size);
  if (size <= 0) { int e = errno ? -errno : -ESRCH; free(fds); return e; }
  int found = 0;
  for (int i = 0; !found && i < size / (int)sizeof *fds; i++) {
    if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
    struct socket_fdinfo si;
    int n = proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &si,
                           sizeof si);
    if (n == (int)sizeof si && si.psi.soi_kind == SOCKINFO_UN &&
        si.psi.soi_pcb == pcb)
      found = 1;
  }
  free(fds);
  return found;
}
#endif
""".}
  proc rqHoListen(path: cstring; len: cint): cint {.
    importc: "rq_ho_listen", nodecl.}
  proc rqHoConnect(path: cstring; len: cint): cint {.
    importc: "rq_ho_connect", nodecl.}
  proc rqHoAccept(fd: cint): cint {.importc: "rq_ho_accept", nodecl.}
  proc rqHoPeer(fd: cint; pid, uid: var cint): cint {.
    importc: "rq_ho_peer", nodecl.}
  proc rqHoPeerPidfd(fd: cint): cint {.importc: "rq_ho_peer_pidfd", nodecl.}
  when defined(linux):
    proc rqHoUnixPeerIno(fd: cint): clonglong {.
      importc: "rq_ho_unix_peer_ino", nodecl.}
    const NoUnixDiag = -1000000'i64   # RQ_HO_NO_UNIX_DIAG
    proc rqHoHoldsIno(pid: cint; ino: culonglong): cint {.
      importc: "rq_ho_holds_ino", nodecl.}
  when defined(macosx):
    proc rqHoUniq(pid: cint; self, parent: var culonglong): cint {.
      importc: "rq_ho_uniq", nodecl.}
    proc rqHoPeerPcb(fd: cint): culonglong {.
      importc: "rq_ho_peer_pcb", nodecl.}
    proc rqHoHoldsPcb(pid: cint; pcb: culonglong): cint {.
      importc: "rq_ho_holds_pcb", nodecl.}
  proc rqHoSend(fd: cint; buf: pointer; len: cint; fds: ptr cint;
                nfds: cint): cint {.importc: "rq_ho_send", nodecl.}
  proc rqHoRecv(fd: cint; buf: pointer; len: cint; fds: ptr cint;
                maxfds: cint; nfds: var cint): cint {.
    importc: "rq_ho_recv", nodecl.}
  proc rqHoIsPipe(fd: cint): cint {.importc: "rq_ho_is_pipe", nodecl.}
  proc flockHo(fd: cint; operation: cint): cint {.
    importc: "flock", header: "<sys/file.h>".}

  const
    HandoffConnectMillis* = 50
      ## Added to `HandoffMillis` for the next hook's whole receipt (the
      ## connection itself never waits: `rq_ho_connect` is non-blocking).
    HandoffMillis* = 1000
      ## The bound on a whole handoff, on each side: the next hook's receipt
      ## of every holder, and the previous hook's wait for its `ok`.
    HandoffRecordLimit = 2 * DrvPathLimit + 2 * HolderLineLimit + 64
      ## Bound on one holder's record: its derivation, its event and what
      ## its reader had buffered.
    HandoffHolderLimit* = 1024
      ## Bound on the holders of one handoff (a hook has at most
      ## `min(max-jobs, CPUs)` pending); more is refused, not adopted.
    RelayBufferLimit* = 1024 * 1024
      ## After `# accept`, the most of the remote builder's output the hook
      ## buffers while the worker does not read it (the worker may be
      ## blocked in the next hook, which waits on this one); past it the
      ## hook stops reading the remote builder, which then waits, and keeps
      ## serving the handoff. Nothing is dropped.
    TestHandoffDieAfterEnvVar* = "RUNQUOTA_NIX_HOOK_TEST_HANDOFF_DIE_AFTER"
      ## TEST-ONLY. In the hook's environment (the daemon's), the number of
      ## holders the previous hook sends before it exits, mid-handoff, so a
      ## test can see the next hook refuse an incomplete one.
    TestHandoffSndbufEnvVar* = "RUNQUOTA_NIX_HOOK_TEST_HANDOFF_SNDBUF"
      ## TEST-ONLY. In the hook's environment: the send buffer (SO_SNDBUF,
      ## bytes) of the accepting hook's handoff connection, so a test can
      ## fill it with a few records and see the sends give up at their
      ## deadline. Linux raises 1 to its floor (4608 bytes); darwin refuses
      ## 1 (EMSGSIZE), so its tests use 512.
    TestNoPidFallbackEnvVar* = "RUNQUOTA_NIX_HOOK_TEST_NO_PID_FALLBACK"
      ## TEST-ONLY. In the daemon's environment, inherited by the hook (any
      ## non-empty value): the accepting hook never falls back to its
      ## peer's pid to learn whether the peer has exited, so a test sees
      ## the pidfd path decide alone (a peer whose pidfd cannot be had then
      ## counts as running).
    TestNoUnixDiagEnvVar* = "RUNQUOTA_NIX_HOOK_TEST_NO_UNIX_DIAG"
      ## TEST-ONLY. In the daemon's environment, inherited by the hook (any
      ## non-empty value): the hook acts as on a Linux kernel built without
      ## unix_diag (CONFIG_UNIX_DIAG), so a test sees what it does then.
    TestUnixDiagProbeFailsEnvVar* =
      "RUNQUOTA_NIX_HOOK_TEST_UNIX_DIAG_PROBE_FAILS"
      ## TEST-ONLY. In the daemon's environment, inherited by the hook (any
      ## non-empty value): the hook's question about a socket pair of its
      ## own (`rq_ho_unix_peer_ino`) fails with ENOBUFS, so a test sees a
      ## failed probe refuse as "could not be identified".
    TestNoPidfdEnvVar* = "RUNQUOTA_NIX_HOOK_TEST_NO_PIDFD"
      ## TEST-ONLY. In the daemon's environment, inherited by the hook (any
      ## non-empty value): the hook acts as on a Linux kernel without
      ## SO_PEERPIDFD (below 6.5), so a test exercises the pid-based
      ## identification on a host whose kernel has it.
    TestHandoffIgnoreOkEnvVar* = "RUNQUOTA_NIX_HOOK_TEST_HANDOFF_IGNORE_OK"
      ## TEST-ONLY. In the hook's environment: the previous hook treats a
      ## handoff as failed even after the next hook's `ok`, so a test can
      ## see that it then only closes its ends and never kills a holder
      ## the next hook may own.

  proc workerStartOf*(pid: int): string =
    ## The start time of process `pid`, as a string (Linux: field 22 of
    ## `/proc/<pid>/stat`; darwin: `PROC_PIDTBSDINFO`'s seconds and
    ## microseconds); "" when it cannot be read.
    when defined(macosx):
      var identity: ProcessIdentity
      if processIdentity(pid, identity):
        $identity.startSec & "." & $identity.startUsec
      else: ""
    else:
      procStartTime(pid)

  proc parentOf*(pid: int): int =
    ## The parent of process `pid` (Linux: field 4 of `/proc/<pid>/stat`;
    ## darwin: `PROC_PIDTBSDINFO`); -1 when it cannot be read.
    when defined(macosx):
      var identity: ProcessIdentity
      if processIdentity(pid, identity): identity.ppid else: -1
    else:
      try:
        let stat = readFile("/proc" / $pid / "stat")
        let close = stat.rfind(')')
        if close < 0: return -1
        let fields = stat[close + 2 .. ^1].splitWhitespace()
        if fields.len >= 2: parseInt(fields[1]) else: -1
      except CatchableError:
        -1

  proc handoffDir*(): string =
    ## The directory of handoff sockets: root's
    ## `/run/runquota-nix-hook` (Linux) or `/var/run/runquota-nix-hook`
    ## (darwin) for a root hook; for an unprivileged daemon (the tests), a
    ## directory of that user under its temporary directory.
    if geteuid() == 0:
      when defined(macosx): "/var/run/runquota-nix-hook"
      else: "/run/runquota-nix-hook"
    else: getTempDir() / ("runquota-nix-hook-" & $geteuid())

  proc handoffDirProblem*(dir: string; create: bool): string =
    ## Why `dir` cannot hold handoff sockets, or "": it must be a directory
    ## (not a link) owned by this process's user with no access for group
    ## or others, so no other user can bind, replace or connect to a
    ## socket in it. Created 0700 when `create` and it is missing.
    if create:
      discard mkdir(dir.cstring, 0o700)
    var info: Stat
    if lstat(dir.cstring, info) != 0:
      return "cannot read " & dir & ": " & osErrorMsg(osLastError())
    if not S_ISDIR(info.st_mode): return dir & " is not a directory"
    if int(info.st_uid) != int(geteuid()):
      return dir & " belongs to uid " & $info.st_uid
    if (int(info.st_mode) and 0o077) != 0:
      return dir & " is open to others (mode " &
        toOct(int(info.st_mode) and 0o777, 3) & ")"
    ""

  proc handoffName*(workerPid: int; workerStart: string;
                    dir = ""): string =
    ## The socket's path for this worker: `<pid>-<start time>.sock` in
    ## `dir` (`handoffDir` when empty). One name per worker.
    (if dir.len > 0: dir else: handoffDir()) /
      ($workerPid & "-" & workerStart & ".sock")

  proc removeStaleHandoffs*(dir: string;
      startOf: proc (pid: int): string {.nimcall.} = workerStartOf) =
    ## Removes the sockets and lock files in `dir` whose worker is gone:
    ## `<pid>-<start>.sock` / `.lock` where the process `pid` does not
    ## exist or started at another time. A hook killed while listening
    ## leaves its socket file behind; this is what removes it, and it is
    ## also what removes lock files (a hook never removes its own: see
    ## `closeHandoff`). `startOf` reads a process's start time ("" when it
    ## cannot); a test seam, so a live process whose start cannot be read
    ## can be arranged.
    try:
      for kind, path in walkDir(dir):
        if kind == pcDir: continue
        let name = extractFilename(path)
        var stem = name
        if stem.endsWith(".lock"): stem.setLen(stem.len - 5)
        if stem.endsWith(".sock"): stem.setLen(stem.len - 5)
        else: continue
        let dash = stem.find('-')
        if dash <= 0: continue
        var pid = 0
        try: pid = parseInt(stem[0 ..< dash])
        except ValueError: continue
        if pid <= 0: continue
        # Only a worker PROVEN gone: no such process (ESRCH), or one whose
        # start time is read and differs (the pid was reused). A failed
        # read proves nothing, and removes nothing.
        let gone =
          if kill(Pid(pid), 0) != 0 and errno == ESRCH: true
          else:
            let start = startOf(pid)
            start.len > 0 and start != stem[dash + 1 .. ^1]
        if gone:
          discard posix.unlink(path.cstring)
    except OSError:
      discard

  proc handoffPeerProblem*(peerPid, peerUid, peerParent: int;
                           peerParentStart: string; myPid, myUid,
                           workerPid: int; workerStart: string): string =
    ## Why a handoff peer is refused, or "": it must run as this process's
    ## own user (root under a multi-user daemon; the daemon's user in the
    ## unprivileged tests), be another process, and be a child of the same
    ## worker (its parent's pid AND start time are the worker's).
    if peerUid != myUid: return "runs as uid " & $peerUid
    if peerPid <= 0 or peerPid == myPid: return "is not another process"
    if workerStart.len == 0: return "the worker's start time is unknown"
    if peerParent != workerPid or peerParentStart != workerStart:
      return "is not a child of this hook's worker"
    ""

  var MsgDontWaitHo {.importc: "MSG_DONTWAIT", header: "<sys/socket.h>".}:
    cint

  proc pidfdExited(pidfd: cint): bool =
    ## The process of `pidfd` has exited: a pidfd polls readable once its
    ## process has exited, reaped or not (pidfd_open(2)).
    var pfd = [TPollfd(fd: pidfd, events: POLLIN)]
    poll(addr pfd[0], Tnfds(1), 0) > 0 and (pfd[0].revents and POLLIN) != 0

  proc processExited(pid: int): bool =
    ## Without a pidfd: no process `pid` (ESRCH), or, on Linux, one that has
    ## exited and is not yet reaped (a zombie, state Z or X in
    ## `/proc/<pid>/stat`, proc(5)), which still answers kill(pid, 0).
    if kill(Pid(pid), 0) != 0 and errno == ESRCH: return true
    when defined(linux):
      try:
        let stat = readFile("/proc" / $pid / "stat")
        let close = stat.rfind(')')
        if close >= 0 and close + 2 < stat.len:
          return stat[close + 2] in {'Z', 'X'}
      except CatchableError:
        return false
    false

  proc peerHungUp(fd: cint): bool =
    ## The peer has closed its end: nothing left to read and end of file.
    var c: char
    let n = recv(SocketHandle(fd), addr c, 1, MSG_PEEK or MsgDontWaitHo)
    n == 0

  const ExitedButHeld = "has exited, and the connection it opened is " &
    "still held by another process"

  proc peerEndProblem(state: HookState; fd: cint; pid: int;
                      hasPidfd: bool; parent: var int;
                      parentStart: var string): string =
    ## Whether process `pid` is the one at the other end of THIS connection
    ## (it holds the socket there), read so that a later process given the
    ## same pid cannot pass for it; "" when it is, with its parent (and,
    ## on Linux, the parent's start time) read meanwhile. The reason it is
    ## not, otherwise.
    ##
    ## darwin: LOCAL_PEERPID names the last process to use the peer socket,
    ## not its connector, and LOCAL_PEERTOKEN is looked up at the call
    ## (XNU `uipc_usrreq.c`), so neither pins a process. The process must
    ## hold the peer socket (its PROC_PIDFDSOCKETINFO pcb is this
    ## connection's `unsi_conn_pcb`), keep one unique id across the check
    ## (PROC_PIDUNIQIDENTIFIERINFO; unique ids are not reused within a
    ## boot), and `parent` is then its parent's unique id compared by the
    ## caller with the worker's (see `checkPeer`).
    ##
    ## Linux: with a pidfd the process is pinned already; it must also
    ## hold the peer socket (its inode from unix_diag, matched against
    ## `/proc/<pid>/fd`). Without a pidfd (below Linux 6.5, or an error
    ## taking it) it must hold it before and after its parent is read,
    ## with one start time throughout. Exempt: a peer socket nobody holds
    ## any more (unix_diag reports inode 0; the caller sends nothing on a
    ## hung-up connection), and, with a pidfd, a kernel without unix_diag.
    ## Without a pidfd and without unix_diag the peer cannot be identified;
    ## any other unix_diag failure, or descriptors that cannot be read,
    ## "could not be identified". Holding pins WHICH process is judged; it
    ## does not make the connection that process's alone (a child of the
    ## worker that forks and keeps its copy shares it with its child).
    parent = -1
    parentStart = ""
    when defined(macosx):
      let pcb = rqHoPeerPcb(fd)
      if pcb == 0: return "cannot be identified (its socket cannot be read)"
      var u1, p1, u2, p2: culonglong
      if rqHoUniq(cint(pid), u1, p1) != 0:
        return "exited while it was being identified"
      let holds = rqHoHoldsPcb(cint(pid), pcb)
      if holds == -EACCES or holds == -EPERM:
        return "could not be identified (its descriptors cannot be read)"
      if holds < 0 or rqHoUniq(cint(pid), u2, p2) != 0 or u2 != u1:
        return "exited while it was being identified"
      if holds == 0:
        return "does not hold the other end of this connection"
      parent = 0
      parentStart = $uint64(p1)
      ""
    else:
      let ino = if getEnv(TestNoUnixDiagEnvVar).len > 0: NoUnixDiag
                else: int64(rqHoUnixPeerIno(fd))   # test-only: no unix_diag
      if ino == 0 or (ino == NoUnixDiag and hasPidfd):
        # Nobody holds the peer socket any more (nothing sent on this
        # connection can reach anyone, and the caller sends nothing on a
        # connection that has hung up), or this kernel cannot name it and
        # the pidfd pins the process: the parent decides.
        parent = parentOf(pid)
        parentStart = if parent > 0: workerStartOf(parent) else: ""
        return ""
      if ino == NoUnixDiag:
        return "cannot be identified (no unix_diag to name its socket)"
      if ino == -ENOENT:
        # unix_diag is present (`rq_ho_unix_peer_ino`), yet it does not see
        # this connection: the socket lives in another network namespace.
        return "could not be identified (its socket is in another " &
          "network namespace)"
      if ino < 0:
        return "could not be identified (its socket cannot be named: " &
          osErrorMsg(OSErrorCode(-ino)) & ")"
      let start1 = workerStartOf(pid)
      let holds1 = rqHoHoldsIno(cint(pid), culonglong(ino))
      parent = parentOf(pid)
      parentStart = if parent > 0: workerStartOf(parent) else: ""
      let holds2 = rqHoHoldsIno(cint(pid), culonglong(ino))
      let start2 = workerStartOf(pid)
      if holds1 == -EACCES or holds2 == -EACCES:
        return "could not be identified (its descriptors cannot be read)"
      if holds1 < 0 or holds2 < 0 or start1.len == 0 or start1 != start2:
        return "exited while it was being identified"
      if holds1 == 0 or holds2 == 0:
        return "does not hold the other end of this connection"
      ""

  proc checkPeer(state: HookState; fd: cint; gone: var bool;
                 requireEnd = true): string =
    ## Why the peer on `fd` is not this worker's next hook, or "". `gone`
    ## is set (with a reason) for a peer that has LEFT before it could be
    ## identified: its uid is this hook's own, it has closed its end, and
    ## either its pid is no longer reported (darwin answers LOCAL_PEERPID,
    ## LOCAL_PEEREPID and LOCAL_PEERTOKEN with ENOTCONN once the peer has
    ## closed, measured on m3) or its process has exited (Linux keeps the
    ## pid: with SO_PEERPIDFD, Linux 6.5+, the peer's own process has
    ## exited, reaped or not; elsewhere no process has that pid, or it is a
    ## zombie).
    ## Both platforms decide such a peer the same way: it is taken as the
    ## worker's next hook that gave up, never refused as a stranger. A
    ## peer known to have exited whose connection is still open (a child
    ## it forked holds it) is refused as having "exited while it was being
    ## identified": its pid may name another process by now. Any other
    ## peer is checked in full: with `requireEnd`, the process must hold
    ## the other end of this very connection, read so that no later
    ## process given its pid passes for it (`peerEndProblem`), and it must
    ## be a child of the worker (darwin: by unique id; Linux: by pid and
    ## start time, the pid pinned by the pidfd or by the held socket).
    ## Without `requireEnd` (the next hook's first look, before the
    ## previous hook has accepted: no process holds that end yet) only the
    ## uid, the pid and the parent are checked; the next hook checks in
    ## full before it says `ok`. Only the daemon's user can connect at all
    ## (the directory).
    var pid, uid: cint
    gone = false
    let rc = rqHoPeer(fd, pid, uid)
    let mine = uid >= 0 and int(uid) == int(geteuid())
    if rc != 0:
      if mine and pid < 0 and peerHungUp(fd):
        gone = true
        return "has left before it could be identified"
      return "its credentials cannot be read: " &
        osErrorMsg(OSErrorCode(-rc))
    # The peer's process, where the kernel can name it exactly (Linux 6.5+:
    # SO_PEERPIDFD); otherwise only its pid, which a later process may have
    # been given.
    let pidfd = if getEnv(TestNoPidfdEnvVar).len > 0: cint(-ENOPROTOOPT)
                else: rqHoPeerPidfd(fd)   # test-only: as below Linux 6.5
    defer:
      if pidfd >= 0: discard posix.close(pidfd)
    # Only these errors say the peer is gone (no task left to name); any
    # other (no such option, no descriptor to spare, a filter) says nothing,
    # and the pid-based check decides (`rq_ho_peer_pidfd`).
    let reaped = pidfd == -EINVAL or pidfd == -ESRCH
    proc exited(): bool =
      if pidfd >= 0: pidfdExited(pidfd)
      elif reaped: true
      elif getEnv(TestNoPidFallbackEnvVar).len > 0: false   # test-only
      else: processExited(int(pid))
    if mine and int(pid) != getCurrentProcessId() and exited() and
        peerHungUp(fd):
      gone = true
      return "has exited before it could be identified"
    if exited():
      # Exited (reaped, or its pidfd polls readable), but its connection is
      # still open: a child it forked holds it. Its pid may already name
      # another process, which must not be judged in its place; refused,
      # and the listener kept.
      return (if peerHungUp(fd): "has exited before it could be identified"
              else: ExitedButHeld)
    var parent = -1
    var parentStart = ""
    if requireEnd:
      let problem = state.peerEndProblem(fd, int(pid), pidfd >= 0, parent,
        parentStart)
      if problem.len > 0: return problem
    else:
      parent = parentOf(int(pid))
      parentStart = if parent > 0: workerStartOf(parent) else: ""
    # Read through the pid: still the peer only if the peer is still
    # running now (a running process keeps its pid).
    if pidfd >= 0 and pidfdExited(pidfd):
      if mine and peerHungUp(fd):
        gone = true
        return "has exited before it could be identified"
      return "exited while it was being identified"
    when defined(macosx):
      if parent == 0:
        # By unique id: `parentStart` holds the parent's (see
        # `peerEndProblem`).
        let basic = handoffPeerProblem(int(pid), int(uid), state.workerPid,
          state.workerStart, getCurrentProcessId(), int(geteuid()),
          state.workerPid, state.workerStart)
        if basic.len > 0: return basic
        if state.workerUnique == 0 or
            parentStart != $state.workerUnique:
          return "is not a child of this hook's worker"
        return ""
    handoffPeerProblem(int(pid), int(uid), parent, parentStart,
      getCurrentProcessId(), int(geteuid()), state.workerPid,
      state.workerStart)

  proc u32(value: int): string =
    result = newString(4)
    for i in 0 ..< 4: result[i] = char((value shr (8 * i)) and 0xff)

  proc readFull(fd: cint; buf: var string; count: int;
                deadline: MonoTime): bool =
    ## Exactly `count` bytes into `buf`, by `deadline`.
    buf.setLen(count)
    var got = 0
    while got < count:
      let left = int((deadline - getMonoTime()).inMilliseconds)
      if left <= 0: return false
      var fds = [TPollfd(fd: fd, events: POLLIN)]
      if poll(addr fds[0], Tnfds(1), cint(left)) <= 0: continue
      let n = posix.read(fd, addr buf[got], count - got)
      if n <= 0:
        if n < 0 and (errno == EINTR or errno == EAGAIN): continue
        return false
      got += n
    true

  type
    HandoffListener = object
      ## The previous hook's listening socket: its descriptor, the lock
      ## that says a hook of this worker is listening, and the identity of
      ## the socket file it bound (so it unlinks its own file only).
      fd: cint
      lockFd: cint
      path: string
      dev, ino: uint64

  proc noListener(): HandoffListener =
    HandoffListener(fd: -1, lockFd: -1)

  proc sendBounded(conn: cint; record: string; fds: openArray[cint];
                   deadline: MonoTime): bool =
    ## One record on the non-blocking connection, by `deadline`: the
    ## descriptors ride with its first byte (`rq_ho_send`), and what a
    ## short send leaves is sent on, waiting through poll(2).
    var sent = 0
    var first = true
    while sent < record.len:
      let left = int((deadline - getMonoTime()).inMilliseconds)
      if left <= 0: return false
      var pfd = [TPollfd(fd: conn, events: POLLOUT)]
      if poll(addr pfd[0], Tnfds(1), cint(left)) <= 0: continue
      var n: cint
      if first:
        n = rqHoSend(conn, unsafeAddr record[0], cint(record.len),
          (if fds.len > 0: unsafeAddr fds[0] else: nil), cint(fds.len))
      else:
        n = cint(posix.send(SocketHandle(conn), unsafeAddr record[sent],
          record.len - sent, 0))
        if n < 0: n = -cint(errno)
      if n == -EAGAIN or n == -EINTR: continue
      if n <= 0: return false
      first = false
      sent += int(n)
    true

  proc sendHolders(state: var HookState; conn: cint; sent: var int): bool =
    ## The previous hook's side, once the peer is checked: one record per
    ## pending holder (its derivation, event and buffered output, with its
    ## two descriptors), an empty record, then the next hook's `ok` within
    ## `HandoffMillis`. True when the holders are the next hook's. `sent`
    ## counts the records sent, so a failure after the first is known.
    var dieAfter = -1
    try:
      let text = getEnv(TestHandoffDieAfterEnvVar).strip()
      if text.len > 0: dieAfter = parseInt(text)
    except ValueError:
      discard
    let deadline = getMonoTime() + initDuration(milliseconds = HandoffMillis)
    for drv, holder in state.pending:
      if holder.input < 0 or holder.output.fd < 0: return false
      let payload = drv & "\0" & holder.event & "\0" & holder.output.buffer
      if payload.len > HandoffRecordLimit: return false
      if not sendBounded(conn, u32(payload.len) & payload,
          [holder.input, holder.output.fd], deadline):
        return false
      inc sent
      if dieAfter >= 0 and sent >= dieAfter:
        exitnow(9)   # test-only: die mid-handoff
    if not sendBounded(conn, u32(0), [], deadline): return false
    var ok = ""
    let acknowledged = readFull(conn, ok, 2, deadline) and ok == "ok"
    acknowledged and getEnv(TestHandoffIgnoreOkEnvVar).len == 0

  proc letGo(state: var HookState; handedOff: var seq[Process]) =
    ## Closes this hook's ends of every pending holder WITHOUT ending it:
    ## the next hook may own it. A holder nobody owns any more dies when
    ## its watcher sees its input end. Its own children are kept to reap.
    for _, holder in state.pending:
      if holder.process != nil:
        handedOff.add(holder.process)
        try:
          discard posix.close(cint(holder.process.inputHandle))
          discard posix.close(cint(holder.process.outputHandle))
        except CatchableError:
          discard
        holder.input = -1
        holder.output.fd = -1
      else:
        holder.closeHandles()
    state.pending.clear()

  proc closeHandoff(listener: var HandoffListener)

  proc testHandoffSndbuf(): int =
    ## `TestHandoffSndbufEnvVar` as a send-buffer size, or 0 when it is
    ## unset or not a number in 1 .. high(cint) (then ignored and warned
    ## about: a conversion past cint would raise a Defect mid-relay).
    try:
      let value = parseInt(getEnv(TestHandoffSndbufEnvVar).strip())
      if value >= 1 and value <= int(high(cint)): value else: 0
    except ValueError:
      0

  var ONoFollowHo {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

  proc offerHolders(state: var HookState; listener: var HandoffListener;
                    handedOff: var seq[Process]; notes: var seq[string]) =
    ## One connection on the handoff socket. A peer that fails the checks
    ## is refused (warned once per hook) and the socket kept for the real
    ## next hook. A peer that passes them gets this hook's ONE attempt: the
    ## hook stops listening and releases the lock first (so a newer hook of
    ## the worker can listen at once, and a dead connection cannot keep
    ## this one listening), then sends. Afterwards the pending holders are
    ## no longer offered to anyone: handed off; or sent part-way, then let
    ## go without being ended (the next hook may own them); or, when not
    ## one was sent, ended at once. A peer that has left before it could be
    ## identified (`checkPeer`) is taken as the next hook that gave up: it
    ## is sent nothing, the attempt is spent, and the holders are ended at
    ## once, with a note in the build log.
    let conn = rqHoAccept(listener.fd)
    if conn < 0: return
    defer: discard posix.close(conn)
    # TEST-ONLY: a small send buffer, so a peer that does not read fills
    # it after a few records (see `TestHandoffSndbufEnvVar`).
    let sndbuf = testHandoffSndbuf()
    if sndbuf > 0:
      var size = cint(sndbuf)
      discard setsockopt(SocketHandle(conn), SOL_SOCKET, SO_SNDBUF,
        addr size, SockLen(sizeof(size)))
    var gone = false
    let problem = state.checkPeer(conn, gone)
    if gone:
      # Into the relay's stream, at a line boundary (`relayAccepted`).
      notes.add(nixLogLine("runquota: the process that connected to the " &
        "holder handoff socket " & problem & "; taken as this worker's " &
        "next hook that gave up: this hook's queued holders are ended " &
        "(their derivations request again)") & "\n")
    if problem.len > 0 and not gone:
      if not state.warnedRefusedPeer:
        state.warnedRefusedPeer = true
        # Into the relay's stream, at a line boundary (`relayAccepted`).
        notes.add(nixLogLine("runquota: a process that " & problem &
          " connected to the holder handoff socket; refused (further " &
          "refusals by this hook are not reported)") & "\n")
      return
    closeHandoff(listener)
    var sent = 0
    # A peer already gone is sent nothing (it cannot be checked), and
    # neither is a connection that has hung up: a peer that shut down only
    # its writing (shutdown(2) SHUT_WR) still receives data and descriptors,
    # and an honest next hook that gave up would fail the sends anyway. The
    # attempt is spent all the same, and the holders are ended below.
    let handed = not gone and not peerHungUp(conn) and
      state.sendHolders(conn, sent)
    if handed or sent > 0:
      state.letGo(handedOff)
    else:
      for _, holder in state.pending: holder.endHolder()
      state.pending.clear()

  proc adoptHolders(state: var HookState) =
    ## The next hook's side, right after the preamble: the previous hook's
    ## pending holders, if a previous hook of this worker offers them. All
    ## or nothing: a handoff that does not complete within its bound adopts
    ## nothing (the descriptors received are closed; the previous hook then
    ## lets them go too, and their watchers end them). Checked: the peer,
    ## each record's two descriptors (pipes, and exactly two, with no
    ## ancillary data cut), and the number of records.
    if state.workerStart.len == 0: return
    let name = handoffName(state.workerPid, state.workerStart)
    if handoffDirProblem(parentDir(name), create = false).len > 0: return
    let conn = rqHoConnect(name.cstring, cint(name.len))
    if conn < 0: return
    defer: discard posix.close(conn)
    var departed = false   # unused: the next hook refuses any listener
                           # it cannot identify, departed or not
    let problem = state.checkPeer(conn, departed, requireEnd = false)
    if problem.len > 0:
      chainWarn("the process on the holder handoff socket " & problem &
        "; no holders adopted")
      return
    let deadline = getMonoTime() +
      initDuration(milliseconds = HandoffConnectMillis + HandoffMillis)
    var received: seq[Holder] = @[]
    var drvs: seq[string] = @[]
    var complete = false
    block receiving:
      while true:
        let left = int((deadline - getMonoTime()).inMilliseconds)
        if left <= 0: break receiving
        var pfd = [TPollfd(fd: conn, events: POLLIN)]
        if poll(addr pfd[0], Tnfds(1), cint(left)) <= 0: continue
        var header = newString(4)
        var fds: array[64, cint]
        var nfds: cint = 0
        let n = rqHoRecv(conn, addr header[0], 4, addr fds[0], 64, nfds)
        if n < 0 and -n == EAGAIN: continue
        proc closeReceived() =
          for i in 0 ..< int(nfds): discard posix.close(fds[i])
        let got = max(0, int(n))
        if n <= 0 or (nfds != 0 and nfds != 2):
          closeReceived()
          break receiving
        if got < 4:
          var rest = ""
          if not readFull(conn, rest, 4 - got, deadline):
            closeReceived()
            break receiving
          header = header[0 ..< got] & rest
        var length = 0
        for i in countdown(3, 0): length = (length shl 8) or int(uint8(header[i]))
        if length == 0:
          closeReceived()
          complete = nfds == 0
          break receiving
        var payload = ""
        if nfds != 2 or length > HandoffRecordLimit or
            received.len >= HandoffHolderLimit or
            rqHoIsPipe(fds[0]) == 0 or rqHoIsPipe(fds[1]) == 0 or
            not readFull(conn, payload, length, deadline):
          closeReceived()
          break receiving
        let parts = payload.split('\0', maxsplit = 2)
        if parts.len != 3 or parts[0].len == 0 or parts[0] in drvs:
          closeReceived()
          break receiving
        drvs.add(parts[0])
        received.add(Holder(input: fds[0], adopted: true, event: parts[1],
          drvPath: parts[0],
          output: LineReader(fd: fds[1], limit: HolderLineLimit,
            buffer: parts[2])))
    # `ok` only while the bound holds: a late `ok` could reach a previous
    # hook that has given up (it then lets go of the holders without ending
    # them, so they would still be ours; but we do not count on that).
    if complete and getMonoTime() < deadline:
      # In full now that the previous hook has accepted: the process
      # holding the other end of this connection must be a child of the
      # worker (`checkPeer`).
      let problem = if peerHungUp(conn): "has closed the connection"
                    else: state.checkPeer(conn, departed)
      if problem.len > 0:
        chainWarn("the process on the holder handoff socket " & problem &
          "; no holders adopted")
        complete = false
    if complete and getMonoTime() < deadline:
      complete = writeAll(conn, "ok")
    else:
      complete = false
    if not complete:
      for holder in received: holder.closeHandles()
      return
    for i, holder in received:
      state.pending[drvs[i]] = holder
    try:
      stderr.write(nixLogLine("runquota: adopted " & $received.len &
        " queued holder(s) from the hook of the previous remote build",
        level = 4) & "\n")
    except IOError:
      discard

  proc openHandoff(state: var HookState): HandoffListener =
    ## The previous hook's listening socket, or one whose `fd` is -1: no
    ## holders; the directory fails `handoffDirProblem` (warned); or an
    ## older hook of this worker is still listening (it holds the lock:
    ## one listener per worker; its holders are offered, this hook's are
    ## ended at once by `relayAccepted`). An older hook releases the lock
    ## the moment a checked peer connects, before sending, so a newer hook
    ## is refused only while the older one still waits for its next hook.
    ## Stale files of gone workers
    ## are removed first, and a stale socket at this worker's name (its
    ## lock free) is replaced.
    result = noListener()
    if state.pending.len == 0 or state.workerStart.len == 0: return
    let name = handoffName(state.workerPid, state.workerStart)
    let dir = parentDir(name)
    let problem = handoffDirProblem(dir, create = true)
    if problem.len > 0:
      chainWarn("holder handoff disabled: " & problem)
      return
    removeStaleHandoffs(dir)
    let lock = posix.open((name & ".lock").cstring,
      O_RDWR or O_CREAT or O_CLOEXEC or ONoFollowHo, 0o600)
    if lock < 0:
      chainWarn("holder handoff disabled: cannot open its lock (" &
        osErrorMsg(osLastError()) & ")")
      return
    if flockHo(lock, 2 or 4) != 0:   # LOCK_EX | LOCK_NB: an older hook
      discard posix.close(lock)
      try:
        stderr.write(nixLogLine("runquota: an older hook of this worker " &
          "still offers its holders; this hook's queued holders are ended",
          level = 4) & "\n")
      except IOError:
        discard
      return
    discard posix.unlink(name.cstring)   # stale: no hook holds the lock
    let fd = rqHoListen(name.cstring, cint(name.len))
    if fd < 0:
      discard posix.close(lock)
      chainWarn("holder handoff disabled: cannot listen on its socket (" &
        osErrorMsg(OSErrorCode(-fd)) & ")")
      return
    # The socket file itself is the user's alone too (the directory is what
    # keeps others out; this is a second wall).
    discard chmod(name.cstring, 0o600)
    var info: Stat
    if stat(name.cstring, info) != 0:
      discard posix.close(fd)
      discard posix.close(lock)
      return
    result = HandoffListener(fd: fd, lockFd: lock, path: name,
      dev: uint64(cast[uint32](info.st_dev)), ino: uint64(info.st_ino))

  proc closeHandoff(listener: var HandoffListener) =
    ## Stops listening, once (a second call does nothing): unlinks the
    ## socket file only if it is still the one this hook bound (same device
    ## and inode), then releases the lock. The lock FILE stays: a hook that
    ## unlinked it would race a newer hook that has just opened it (the
    ## newer one would lock an unlinked file while a third locks a new one);
    ## `removeStaleHandoffs` removes it once the worker is gone.
    if listener.fd < 0: return
    discard posix.close(listener.fd)
    listener.fd = -1
    var info: Stat
    if stat(listener.path.cstring, info) == 0 and
        uint64(cast[uint32](info.st_dev)) == listener.dev and
        uint64(info.st_ino) == listener.ino:
      discard posix.unlink(listener.path.cstring)
    if listener.lockFd >= 0:
      discard posix.close(listener.lockFd)
      listener.lockFd = -1

  proc relayAccepted(state: var HookState; machine: string): cint =
    ## After the child's `# accept`: the rest of the conversation, as bytes,
    ## until the child's output ends; the child's wait status. The worker
    ## hands this hook to the build (`buildWithHook`) and starts another for
    ## its later `try`s, so this hook's pending holders are offered to that
    ## hook (`offerHolders`) while the build runs, and ended at its end if
    ## no next hook took them. Its claimed holders give their leases back
    ## on their own; they are no longer read.
    ##
    ## What the child writes goes to the worker through a buffer of at most
    ## `RelayBufferLimit`, written without blocking: the worker may be
    ## blocked in its next hook, which waits on this one, so this hook must
    ## keep serving the handoff. When the buffer is full the child is not
    ## read (it waits); nothing is dropped.
    var listener = state.openHandoff()
    var handedOff: seq[Process] = @[]
    if listener.fd < 0:
      # No handoff for this hook: its queued holders will never be claimed
      # (the worker's later `try`s go to a new hook), so they are ended now,
      # not at the end of the remote build; their derivations request again.
      for _, holder in state.pending: holder.endHolder()
      state.pending.clear()
    defer:
      closeHandoff(listener)
      for _, holder in state.pending:
        holder.endHolder()   # never offered to anyone, or not taken
      state.pending.clear()
      for process in handedOff:
        var status: cint
        discard waitpid(Pid(process.processID), status, WNOHANG)
    for holder in state.claimed:
      holder.closeHandles()
    state.claimed = @[]
    if not reply("accept"):
      return state.killRemote()
    try:
      stderr.write(machine & "\n")
      stderr.flushFile()
    except IOError:
      return state.killRemote()
    let flags = fcntl(2, F_GETFL)
    discard fcntl(2, F_SETFL, flags or O_NONBLOCK)
    defer: discard fcntl(2, F_SETFL, flags)
    # Whatever the child wrote after the machine line is already in the
    # reader's buffer. The hook's own lines (`notes`) join the stream only
    # where the child's output is at the start of a line, so neither cuts
    # into the other.
    var pendingOut = state.remote.output.buffer
    state.remote.output.buffer = ""
    var atLineStart = pendingOut.len == 0 or pendingOut[^1] == '\n'
    var notes: seq[string] = @[]
    var workerOpen = true
    var childOpen = true
    var chunk = newString(65536)
    while childOpen or pendingOut.len > 0:
      let readChild = childOpen and pendingOut.len < RelayBufferLimit
      var fds = [TPollfd(fd: (if readChild: state.remote.output.fd
                              else: cint(-1)), events: POLLIN),
                 TPollfd(fd: listener.fd, events: POLLIN),
                 TPollfd(fd: (if workerOpen: cint(0) else: cint(-1)),
                   events: POLLIN),
                 TPollfd(fd: (if pendingOut.len > 0: cint(2) else: cint(-1)),
                   events: POLLOUT)]
      # Waking every second reaps the handed-off watchers as they exit.
      let ready = poll(addr fds[0], Tnfds(4), 1000)
      for process in handedOff:
        var status: cint
        discard waitpid(Pid(process.processID), status, WNOHANG)
      if ready < 0:
        if errno == EINTR: continue
        break
      if listener.fd >= 0 and (fds[1].revents and POLLIN) != 0:
        state.offerHolders(listener, handedOff, notes)
      if notes.len > 0 and atLineStart:
        for note in notes: pendingOut.add(note)
        notes = @[]
      if (fds[3].revents and (POLLOUT or POLLERR or POLLHUP)) != 0:
        let n = posix.write(2, addr pendingOut[0], pendingOut.len)
        if n > 0:
          pendingOut = pendingOut[n .. ^1]
        elif n < 0 and errno notin [EAGAIN, EINTR]:
          pendingOut = ""   # the worker is gone: nothing reads it
      if workerOpen and (fds[2].revents and (POLLIN or POLLHUP or
          POLLERR)) != 0:
        let n = posix.read(0, addr chunk[0], chunk.len)
        if n > 0:
          if not writeAll(state.remote.input, chunk[0 ..< n]):
            # The child no longer reads; what it says next still comes.
            workerOpen = false
        elif n < 0 and errno == EINTR:
          discard
        else:
          workerOpen = false
        if not workerOpen and state.remote.input >= 0:
          discard posix.close(state.remote.input)
          state.remote.input = -1
      if readChild and (fds[0].revents and (POLLIN or POLLHUP or
          POLLERR)) != 0:
        let n = posix.read(state.remote.output.fd, addr chunk[0], chunk.len)
        if n > 0:
          pendingOut.add(chunk[0 ..< n])
          atLineStart = chunk[n - 1] == '\n'
        elif n < 0 and errno == EINTR:
          discard
        else:
          childOpen = false
    state.waitRemoteBounded()

  proc exitLike(status: cint): int =
    ## Ends this hook as the child ended: the same exit code, or death by
    ## the same signal (so the worker reports a killed remote build as
    ## killed). Returns only when the signal did not end the process.
    if WIFSIGNALED(status):
      let sig = WTERMSIG(status)
      signal(sig, SIG_DFL)
      var unblock, old: Sigset
      discard sigemptyset(unblock)
      discard sigaddset(unblock, sig)
      discard sigprocmask(SIG_UNBLOCK, unblock, old)
      discard kill(getpid(), sig)
    exitCodeOf(status)

  proc stopRemote(state: var HookState) =
    ## At the end of a build operation: the idle child's input closes, so it
    ## exits (`build-remote` returns at the end of its input); what it still
    ## writes goes to the worker. One that has not exited within
    ## `RemoteDrainMillis` is killed.
    if state.remote.pid <= 0: return
    if state.remote.input >= 0:
      discard posix.close(state.remote.input)
      state.remote.input = -1
    let deadline = getMonoTime() + initDuration(milliseconds = RemoteDrainMillis)
    var line = ""
    while getMonoTime() < deadline:
      let left = int((deadline - getMonoTime()).inMilliseconds)
      let got = state.remote.output.readLine(max(0, left), line)
      if got == 1:
        try: stderr.write(line & "\n")
        except IOError: discard
      elif got < 0:
        break
    discard state.killRemote()

  proc buildsLocally(state: var HookState; request: TryRequest): bool =
    ## `canBuildLocally` for this request, once per derivation. The builder
    ## is read from the derivation only when the platform does not match.
    if request.drvPath.len == 0:
      return true   # declined by `decide`, as before
    if request.drvPath in state.local:
      return state.local[request.drvPath]
    let settings = state.settings
    let drvPath = request.drvPath
    result = canBuildLocally(settings, request.platform, request.features,
      proc (): string =
        drvBuilder(readRegularFile(realStorePath(drvPath, settings.store),
          DrvFileLimit)))
    state.local[request.drvPath] = result

  proc answerRemote(state: var HookState; request: TryRequest;
                    machine: var string): RelayOutcome =
    ## The reply to a `try` for a derivation this host judges it cannot
    ## build: the child's, or the local path (`roLocal`) when there is no
    ## child to ask.
    machine = "decline"
    if state.preamble.len == 0 or not request.relayable:
      if state.settings.preambleTooLarge and not state.chainOff:
        state.chainOff = true
        chainWarn("the settings preamble is larger than " &
          $PreambleLimit & " bytes, so no remote builder is started; " &
          "derivations this host cannot build take the local path")
      return roLocal
    state.relayTry(request, machine)

  proc runNixBuildHook*(args: seq[string]; clientVersion: string): int =
    ## The `nix-build-hook` verb: `build-hook = <runquota> nix-build-hook` in
    ## `nix.conf` (Nix appends the verbosity), or `--hold` for a holder.
    if args.len >= 1 and args[0] == HoldFlag:
      return runHolder(args[1 .. ^1], clientVersion)
    let input = newFdInputStream(0)
    var state = HookState(workerPid: int(getppid()), endpointGroup: -1,
      remote: RemoteChild(input: -1, output: LineReader(fd: -1)))
    # Nix appends its verbosity as the last argument (`HookInstance`); the
    # remote-builder child gets the same.
    state.verbosity = "0"
    if args.len > 0 and args[^1].len > 0 and args[^1].allCharsInSet(Digits):
      state.verbosity = args[^1]
    # Whether the worker's builder-output pipe is here, before this process
    # opens anything that could take descriptor 4 or 5.
    state.builderFds = [fcntl(4, F_GETFD) >= 0, fcntl(5, F_GETFD) >= 0]
    # The preamble's bytes are zeroed on every exit: at the end of the
    # build operation, after a remote build, and on SIGTERM, which Nix 2.35
    # and later send to the hook's group before SIGKILL; the handler is in
    # place before the first byte is captured. SIGKILL (Nix 2.34's only
    # signal, and 2.35's after 500 ms) cannot be caught.
    installSecretWipe()
    try:
      state.settings = readHookSettings(input, state.preamble)
    except CatchableError:
      # The worker went away before its first `try`: nothing to answer.
      return 0
    # The previous hook of this worker, if it is relaying a remote build,
    # offers its queued holders now (`adoptHolders`). Tried whatever this
    # operation's `builders` says: the previous hook's operation may have
    # named machines while this one does not (a trusted client's
    # `--builders ''`). Where no hook listens, the socket file is missing,
    # or (a listener that was killed) left until its worker is gone, which
    # refuses the connection (ECONNREFUSED): either way the attempt ends
    # at once, at no cost and without a word.
    state.workerStart = workerStartOf(state.workerPid)
    when defined(macosx):
      # The worker's unique id: this hook's parent's, as XNU recorded it at
      # fork (PROC_PIDUNIQIDENTIFIERINFO); kept only while the worker is
      # still this hook's parent.
      var me, parentUnique: culonglong
      if rqHoUniq(cint(getCurrentProcessId()), me, parentUnique) == 0 and
          getppid() == Pid(state.workerPid):
        state.workerUnique = uint64(parentUnique)
    state.adoptHolders()
    state.testKillDelayMillis = testDelayMillis(TestKillDelayEnvVar)
    # Every build operation says so when a test-only delay applies: a claim
    # delay past `ClaimConfirmMillis` postpones every build, which must not
    # pass for a busy host, and a test relies on seeing that each applied.
    let claimDelay = testDelayMillis(TestClaimDelayEnvVar)
    var notices: seq[string] = @[]
    if claimDelay > 0:
      notices.add("the test-only " & TestClaimDelayEnvVar & " (" &
        $claimDelay & " ms) is set in the build hook's environment: " &
        "holders confirm their claims that late, and a build whose " &
        "confirmation comes after " & $ClaimConfirmMillis &
        " ms is postponed")
    if state.testKillDelayMillis > 0:
      notices.add("the test-only " & TestKillDelayEnvVar & " (" &
        $state.testKillDelayMillis & " ms) is set in the build hook's " &
        "environment: the hook waits that long before it ends a holder " &
        "whose confirmation was late, and each such try takes that much " &
        "longer")
    if getEnv(TestHandoffIgnoreOkEnvVar).len > 0:
      notices.add("the test-only " & TestHandoffIgnoreOkEnvVar & " is set " &
        "in the build hook's environment: a hook handing its holders on " &
        "treats every handoff as failed")
    if getEnv(TestHandoffSndbufEnvVar).len > 0:
      notices.add(if testHandoffSndbuf() > 0:
        "the test-only " & TestHandoffSndbufEnvVar & " is set in the " &
        "build hook's environment: a hook handing its holders on uses " &
        "that small a send buffer"
      else:
        "the test-only " & TestHandoffSndbufEnvVar & " is set in the " &
        "build hook's environment to " & getEnv(TestHandoffSndbufEnvVar) &
        ", not a size from 1 to " & $high(cint) & "; ignored")
    if getEnv(TestNoPidfdEnvVar).len > 0:
      notices.add("the test-only " & TestNoPidfdEnvVar & " is set in the " &
        "build hook's environment: a hook handing its holders on acts as " &
        "on a kernel without SO_PEERPIDFD")
    if getEnv(TestUnixDiagProbeFailsEnvVar).len > 0:
      notices.add("the test-only " & TestUnixDiagProbeFailsEnvVar & " is " &
        "set in the build hook's environment: a hook handing its holders " &
        "on fails its unix_diag probe")
    if getEnv(TestNoUnixDiagEnvVar).len > 0:
      notices.add("the test-only " & TestNoUnixDiagEnvVar & " is set in " &
        "the build hook's environment: a hook handing its holders on acts " &
        "as on a kernel without unix_diag")
    if getEnv(TestNoPidFallbackEnvVar).len > 0:
      notices.add("the test-only " & TestNoPidFallbackEnvVar & " is set " &
        "in the build hook's environment: a hook handing its holders on " &
        "learns whether its peer has exited only from the peer's pidfd")
    if getEnv(TestHandoffDieAfterEnvVar).len > 0:
      notices.add("the test-only " & TestHandoffDieAfterEnvVar & " is set " &
        "in the build hook's environment: a hook handing its queued " &
        "holders to the next one exits part-way through")
    for notice in notices:
      try:
        stderr.write(nixLogLine("runquota: " & notice, level = 1) & "\n")
      except IOError:
        discard
    var request: TryRequest
    while true:
      var more = false
      try:
        more = readTry(input, request)
      except EOFError:
        break
      except CatchableError as failure:
        # The stream cannot be followed any more. Stop being asked, so the
        # rest of this build operation runs without the hook rather than on
        # a misread request.
        state.warn("build hook stopped (" & failure.msg &
          "); building unadmitted")
        discard reply("decline-permanently")
        break
      if not more: break
      var answer = "decline"
      var outcome = roAnswer
      try:
        if state.buildsLocally(request):
          answer = state.decide(request)
        else:
          # Not a local build: Nix's own remote-builder hook decides, and
          # a remote build takes no lease. What it does not take goes the
          # local path, a lease first (Build-Engine § Nix daemon builds
          # under leases, "Remote builders").
          outcome = state.answerRemote(request, answer)
          if outcome == roLocal:
            answer = state.decide(request)
            outcome = roAnswer
          elif outcome == roAnswer and answer == "postpone" and
              request.amWilling:
            # The child postpones a derivation that holds a local lease
            # (granted or queued, from a try that took the local path). With
            # a free local slot (`amWilling`), `build-remote` postpones only
            # when a machine for it exists but is busy and this host cannot
            # build it (`canBuildLocally = amWilling && couldBuildLocally`,
            # `rightType && !canBuildLocally`, `build-remote.cc`), so a
            # local build would fail: the postpone is passed on and the
            # lease given back now. Without a free slot it postpones every
            # derivation it has a machine type for, whether or not this host
            # could build it, so the lease is kept, as `decide` keeps a
            # grant while the worker is busy.
            let holder = state.pending.getOrDefault(request.drvPath)
            if holder != nil:
              state.pending.del(request.drvPath)
              holder.endHolder()
      except CatchableError, Defect:
        # EVERY `try` IS ANSWERED. An error here must not leave the worker
        # reading a reply that never comes (the build would fail); declining
        # runs the build as it would run without the hook.
        state.warn("build hook error (" & getCurrentExceptionMsg() &
          "); building unadmitted")
        answer = "decline"
        outcome = roAnswer
      if outcome == roAccepted:
        # The rest of this hook's life is that remote build's.
        let status = state.relayAccepted(answer)
        state.preamble.wipe()
        return exitLike(status)
      if not reply(answer): break
    # The worker is done with this hook: no queued request outlives it.
    for _, holder in state.pending:
      holder.endHolder()
    state.reapClaimed()
    state.stopRemote()
    state.preamble.wipe()
    0

else:
  proc unsupportedPlatformMessage*(): string =
    ## What the verb says where the hook cannot run.
    const platform = when defined(windows): "Windows" else: hostOS
    "runquota " & HookVerb & ": not supported on " & platform &
      ": the nix-daemon build hook runs on POSIX hosts only"

  proc runNixBuildHook*(args: seq[string]; clientVersion: string): int =
    ## The `nix-build-hook` verb where the hook cannot run (see PLATFORMS in
    ## the module header). It refuses, naming the platform, and exits 1: a
    ## hook that answered without admitting anything would let builds run
    ## unadmitted while looking installed.
    stderr.writeLine(unsupportedPlatformMessage())
    1
