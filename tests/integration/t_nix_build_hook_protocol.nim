## `runquota nix-build-hook` against its own protocol, with this test as the
## nix-daemon worker: it starts the shipped hook, writes the settings
## preamble and `try` requests in Nix's wire format, holds the derivations'
## output locks itself, and reads the replies. A real private `runquotad`
## admits the leases.
##
## WHAT IS UNDER TEST, and why it needs no nix-daemon: the properties below
## are about what the hook does with its input, which a real worker cannot
## be made to send (an over-long setting, a list that cannot be followed) or
## cannot be made to send at a chosen moment (a `try` after a holder gave its
## grant back). `t_nix_daemon_builds_within_budget` covers a real daemon.
##
## * `secrets_never_leave_the_hook` -- the preamble carries credentials
##   (`access-tokens`, `netrc-file`) and the hook's own environment carries
##   a token, a `NIX_CONFIG` and a session group; none of them appears in
##   anything the hook writes, nor in a holder's command line or
##   environment, which holds only the RunQuota endpoint variables. The
##   lease is held while the worker (this test) holds the output lock and
##   given back when it lets go, and the holder then exits. Mutations that
##   fail it: a holder environment copied from the hook's (the holder then
##   carries `GITHUB_TOKEN` and `NIX_CONFIG`); a hook that never takes a
##   lease.
## * `every_try_is_answered_in_bound` -- an over-long derivation path, a
##   derivation that cannot be read, a worker with no build slot, and
##   finally a request that cannot be parsed are
##   each answered (`# decline`, `# postpone`, `# decline-permanently`) within
##   `ReplyBoundMillis`, and when the hook stops, the holder it had queued
##   stops with it. Mutation that fails it: a hook that stops without
##   answering a request it cannot parse.
## * `max_jobs_zero_is_declined_not_postponed` -- with `max-jobs = 0` no
##   local build will ever happen, so the hook declines at once and starts
##   no holder. Mutation that fails it: a hook that postpones (forever).
## * `a_grant_given_back_is_not_built_on` -- a holder whose grant was not
##   claimed in time gives it back and exits; the next `try` must not
##   `# decline` (the build would run on a lease nobody holds) but postpone,
##   and the one after gets a fresh lease. Mutation that fails it: claiming
##   without the holder's confirmation.
##
## A STARVED HOST. Every answer is timed by this process, and a process the
## host's scheduler does not run sees an answer late even when the hook was
## prompt. So the wait records evidence, not only elapsed time: a `poll`
## slice of `WaitSliceMillis` that times out proves the answer was absent
## at the slice's start plus its length (its timeout cannot fire early,
## whenever the process gets to return), and so does a read that empties
## the pipe without it (`HookWait`). An answer seen within
## `ReplyBoundMillis` is in bound; one known absent past the bound is late,
## however loaded the host; only one seen late but last known absent inside
## the bound has its bound skipped, with both moments printed. That excuses
## the observer's delay and nothing else. The wait runs until the answer is
## known to be twice the bound late (near 3 s on an idle host), never past
## `StarvedWaitLimitMillis`. An answer must come, and be the right one, on
## every host. The suite "waiting for the hook on a starved host" checks
## these rules deterministically. Mutations that fail it: judging no answer
## as starvation; taking a slice's return as evidence of absence; skipping
## a bound the evidence shows was missed.
##
## NO MOCKS but one. The hook, its holders and the daemon are the shipped
## binaries; the worker is this process, writing exactly what Nix's
## `HookInstance` and `DerivationBuildingGoal::tryBuildHook` write.
##
## THE FAKE REMOTE BUILDER, JUSTIFIED. The remote-builder cases (suite "the
## remote-builder chain") need the hook's child, `nix __build-remote`, to
## answer `# postpone`, `# decline-permanently`, something that is not a
## reply, or to die after reading a `try` or while idle, at a chosen
## moment, and to record exactly what it received (the preamble byte for
## byte, the `try`, the input paths, its argv, process group and open
## descriptors). The real one does none of that on demand. So the child is
## this binary, which the hook runs because it is the worker's executable
## (or `$NIX_BIN_DIR/nix`, a link to it) and which then speaks the protocol
## as `src/nix/build-remote/build-remote.cc` does (`fakeRemoteBuilder`).
## The real `nix __build-remote`, with a real remote store, is covered by
## `t_nix_daemon_builds_within_budget` ("remote_and_local_builds_together").
##
## * `a_foreign_derivation_is_built_by_the_remote_builder_without_a_lease`
##   -- a derivation for a platform this host does not build is relayed
##   with its features and accepted; the hook passes on the machine line,
##   the remote builder's messages, the rest of the conversation and its
##   exit status; no lease is taken, the queued holder of a local
##   derivation is ended at the accept and the claimed one is kept; the
##   remote builder got the preamble byte for byte, ran as the worker's
##   executable with the hook's verbosity, in the hook's process group,
##   with descriptors 0, 1, 2, 4 and 5 only, and its descriptor 4 reached
##   the worker's builder log. Mutations that fail it: a hook that declines
##   what it cannot build (before chaining); one that relays to a child
##   started without the preamble, or that passes it the hook's other
##   descriptors.
## * `nix_bin_dir_names_the_remote_builder_when_set` -- `$NIX_BIN_DIR/nix`
##   comes first, as for Nix's own default hook.
## * `a_local_derivation_takes_a_lease_and_the_remote_builder_is_not_started`
##   -- by `system`, `extra-platforms` and `system-features`; nothing is
##   started. Mutation that fails it: relaying every derivation.
## * `without_builders_a_foreign_derivation_is_declined_and_nothing_started`.
## * `the_remote_builders_answers_are_relayed_but_decline_permanently_is_not`
##   -- `# postpone` and `# decline` pass, with the lines before them;
##   `# decline-permanently` becomes `# decline`, no later derivation is
##   relayed, and a local one is still leased. Mutation that fails it:
##   passing `# decline-permanently` on.
## * `a_remote_builder_that_dies_or_misbehaves_is_declined_and_replaced` --
##   one that dies after reading a `try`, and one that answers something
##   that is not a reply and then hangs, are each answered `# decline` at
##   once with a warning, and the next `try` starts a new one; one that
##   exits while idle is replaced silently. Mutations that fail it: waiting
##   for a reply that never comes; not restarting.
## * `a_failed_remote_build_fails_the_hook_with_its_status` -- the hook
##   exits with the remote builder's status (3).
##
## Review round 1 (suite "the remote-builder chain, review round 1"):
##
## * `a_relayed_derivation_the_child_does_not_take_is_leased_locally` -- a
##   `# decline`, a `# decline-permanently`, a death before the reply and a
##   reply that is not one each make the derivation take the local path: a
##   lease, then `# decline`. Mutation that fails it (and the next four
##   cases): answering `# decline` without the local path.
## * `without_machines_a_foreign_derivation_takes_the_local_path_and_nothing_starts`
##   -- `builders` empty, `@<file>` with no file (Nix's default shape), and
##   a file of comments only: no child, the local path.
## * `a_line_over_the_bound_is_misbehaviour` -- a line past
##   `RemoteLineLimit` is answered at once, through the local path.
## * `a_child_killed_after_accept_kills_the_hook_with_the_same_signal`.
## * `a_child_that_closes_its_output_but_lingers_is_not_waited_for` -- the
##   hook ends within a bound, not after the child's 30 s.
## * `no_program_and_an_exec_failure_take_the_local_path` -- reported once.
## * `an_oversize_preamble_starts_no_child_and_takes_the_local_path`.
## * `the_childs_signals_are_reset_as_nix_resets_its_hooks` -- the hook is
##   started with SIGTERM ignored and SIGHUP and SIGINT blocked; the child,
##   a C probe (a Nim child would reset SIGPIPE itself, so it cannot report
##   what it inherited), finds all four signals at their default and
##   unblocked. Mutation that fails it: not resetting them before `exec`.
## * `a_worker_gone_before_the_child_starts_is_not_read` -- with the
##   worker (a shell) gone, the child is `nix` on PATH, by the name found
##   there. THE WINDOW BETWEEN THE TWO `getppid` CHECKS (before and after
##   reading the worker's executable) IS NOT TESTED: it needs the worker's
##   pid reused by another process within microseconds, which a test
##   cannot arrange; the check after the read is reviewed, not tested.
##
## Review round 2 (suite "the remote-builder chain, review round 2"):
##
## * `a_slow_relay_does_not_cost_a_granted_local_lease` -- a granted,
##   unclaimed holder outlives a remote builder that answers after 5 s
##   (past its 3 s unclaimed time): the hook sends it `extend` while it
##   waits, and the next try claims it. Fails at b1b0ad9 and when the
##   holder ignores `extend`.
## * `a_postpone_for_a_derivation_already_leased_builds_it_locally` -- the
##   child postpones a derivation whose local lease is granted: the local
##   path claims it. Fails at b1b0ad9 and without that branch.
## * `output_written_with_the_machine_line_is_relayed` -- log lines in the
##   same write as `# accept` and the machine line are not lost. Fails when
##   the reader's buffer after the machine line is dropped (mutant I4).
## * `an_idle_child_is_stopped_and_heard_at_the_end` -- at the end of the
##   build operation the idle child's last words reach the worker. Fails
##   without `stopRemote` (mutant I10).
##
## Review round 3:
##
## * `a_chatty_slow_relay_does_not_cost_a_granted_local_lease` -- the same
##   slow answer, with the child logging every 500 ms: the keep-alive is
##   sent by time, not only on a quiet read. Fails at a3fcef9 and when
##   `extend` is sent only on a read timeout.
## * `a_remote_postpone_gives_back_a_granted_local_lease` (replaces round
##   2's `a_postpone_for_a_derivation_already_leased_builds_it_locally`,
##   whose rule was reversed) -- a first child dies (the derivation takes
##   the local path, its holder is granted later), a second child
##   postpones it: `# postpone` is passed on and the lease given back
##   within 1 s, not at the end of its unclaimed time. Models what the real
##   `build-remote` can do (one child never declines and then postpones).
##   Fails at a3fcef9 and when the holder is not ended.
##
## Review round 4: `an_unwilling_remote_postpone_keeps_a_granted_lease`
## (the reviewer's case: a postpone while the worker has no free slot keeps
## the lease; fails at 64e14c8) and `a_stopped_lease_holder_does_not_stop_
## its_watcher` (30 000 `extend`s into a holder whose lease holder is
## stopped; fails when the watcher's forward blocks).
##
## The holder handoff (suites "the holder handoff" and "..., review round
## 5"), with two or three hooks of one worker (this test), the socket a
## file in a 0700 directory under the hooks' temporary directory on both
## platforms: a queued holder adopted by the next hook with the same lease
## row and later claimed; impostors of the same user (this binary, started
## so that its parent is not the worker) refused, warned about once, while
## the real next hook still adopts; a listener with a full backlog at the
## name, which must not hold the hook; ANOTHER USER, which can neither
## connect nor bind (Linux: a subordinate uid in an unprivileged user
## namespace; darwin: `sudo -n -u nobody`; both prerequisites); no next
## hook; a previous hook that dies mid-handoff (test-only knob
## `RUNQUOTA_NIX_HOOK_TEST_HANDOFF_DIE_AFTER`); two overlapping remote
## builds (the first hook must remove only its own socket); a chatty
## remote build while the worker reads nothing; an adopted holder that
## dies (asked for again, never built unadmitted); a previous hook that
## misses the `ok` (test-only knob `RUNQUOTA_NIX_HOOK_TEST_HANDOFF_IGNORE_
## OK`: it must let go without killing); stale files of gone workers
## removed and a live worker's kept; malformed handoffs from a child of the
## worker (sockets for pipes, six descriptors, too many records) refused
## with nothing left open; and, on darwin, a directory open to others.
## Mutations that fail them, each: the handoff switched off; the peer
## checks skipped; a partial handoff adopted; the directory created 0777
## without the mode check; a blocking connection; an unlink by name, twice;
## a blocking relay write; the adopted-holder-died branch removed; a
## warning per refusal; a partial handoff ended with signals; no pipe
## check; no record limit; no stale removal; lock files taken for stale
## sockets. NOT separately falsifiable: the `MSG_CTRUNC` check (a cut
## record also has the wrong descriptor count, which refuses it first) and
## skipping the handoff on hosts with no machines (it only saves a
## connection attempt). A wrong uid's refusal by the peer checks is
## unit-tested (`handoffPeerProblem`); another user never reaches them.
##
## NOT TESTED, BY CONSTRUCTION: that the hook installs its SIGTERM handler
## (`installSecretWipe`, mutant I8) and that it wipes the preamble right
## before it ends as the child did (mutant I16). Both act only inside the
## dying hook process, whose memory no test can read after it is gone; the
## injected release seam (`SecretBuffer`) observes a buffer in the test's
## own process, not the hook's. The wipe routine itself, the buffer's
## zeroing on growth and on `wipe`, and a wipe during the preamble's read
## are unit-tested in `t_nix_hook`.
##
## * `a_queued_holder_dies_with_a_killed_hook` -- the worker kills the hook
##   while one holder is claimed and one queued: the queued one dies and
##   its request leaves the daemon's queue, the claimed one stays until the
##   worker lets go. Mutation that fails it: a watcher that ignores its
##   hook's pipe closing.
## * `a_stopped_queued_holder_is_still_ended_with_its_hook` -- a queued
##   lease holder its requester stopped (SIGSTOP) is still ended when the
##   hook stops, and its request leaves the queue. Mutation that fails it:
##   a hook that kills the watcher but not its process group.
## * In `every_try_is_answered_in_bound` the queue is empty once the hook
##   has stopped; a lease holder that does not notice its watcher
##   was killed stays queued, and fails it.
## * `a_holder_releases_within_its_probes_of_the_lock_going_free` -- once
##   the worker (this test) lets go of a claimed build's lock, the holder
##   ends and the daemon shows no lease within `ReleaseBoundMillis`; and by
##   the holder's own account, which the hook passes to the client's
##   talkative log, it released once, after exactly three free probes,
##   within `HolderDecisionBoundMillis` of the first. Mutations that fail
##   it: a watcher that never sees the lock go free; `ReleaseMisses = 6`
##   (it reports six probes).
## * `a_holder_that_cannot_see_the_locks_warns_then_gives_the_lease_back`
##   (Linux) -- the worker (this process) makes itself non-dumpable, so the
##   watcher, this user's in an unprivileged test, cannot read its `fd` and
##   `fdinfo`: the client is told once, through the hook's next try, and
##   the lease goes back after the bound with a second warning, though the
##   lock is still held. TEST-ONLY KNOB, JUSTIFIED: the hook's environment
##   variable `UnknownReleaseEnvVar` shortens the bound from 30 s to 2 s
##   (the holder clamps it to [1 s, 30 s], and only the daemon's own
##   environment, which no client sets, can carry it). Mutations that fail
##   it: no warning; an unknown probe counted as held forever.
## * `a_holder_whose_hook_is_gone_still_gives_the_lease_back` (Linux) -- the
##   same after the worker killed the hook: the lease holder's warning goes
##   to a pipe nobody reads, and it must survive that (SIGPIPE ignored) to
##   give its lease back. The Nim runtime already ignores SIGPIPE at start
##   (`system/excpt.nim`, unless built `-d:nimLegacySigpipeHandler`); the
##   holder's own `signal(SIGPIPE, SIG_IGN)` keeps that true whatever the
##   build. Mutation that fails it: the holder setting SIGPIPE to SIG_DFL.
## * `a_late_claim_confirmation_leaves_no_lease` and
##   `a_very_late_claim_confirmation_leaves_no_lease` -- holders that
##   confirm a claim 600 ms or 3 s late (the test-only hook variable
##   `RUNQUOTA_NIX_HOOK_TEST_CLAIM_DELAY_MILLIS`, which only the daemon's
##   environment can carry, clamped to 5 s; the hook warns the client
##   while it is set) are killed by the hook and the build postponed; no
##   lease is ever starting, running or supervisor-lost, and none is left
##   once the hook stops. Positive control: the hook's talkative
##   "confirmation late, postponed" line, at least twice. Mutation that
##   fails them: a holder marking its lease as the build's before its
##   watcher saw the lock held (the killed holder then leaves a
##   supervisor-lost lease).
## * `a_late_holder_killed_after_it_confirmed_leaves_no_lease` -- the hook
##   kills a late holder 900 ms after giving up on it
##   (`RUNQUOTA_NIX_HOOK_TEST_KILL_DELAY_MILLIS`, test-only, clamped to
##   5 s; the hook's warning that it applies it is asserted), after the
##   holder confirmed and its watcher saw the lock held:
##   still no lease, because the watcher says `held` only once the hook has
##   written it `confirmed`, which a hook that gives up never does.
##   Mutation that fails it: a watcher that says `held` without
##   `confirmed`.
## * `a_lease_is_marked_the_builds_only_once_its_lock_is_seen` (Linux) --
##   while the worker cannot be looked at, a claimed lease stays granted;
##   it becomes running once a probe sees the lock held.
## * `a_stopped_runquotad_does_not_hold_up_a_claim` -- with the daemon
##   stopped (SIGSTOP to the daemon this test started; resumed after), a
##   granted holder still confirms its claim and the build is declined.
##   The daemon is stopped only once the hook has said it read the
##   holder's grant (`requireHookGrant`), never on the daemon's own view,
##   which comes up to a holder poll earlier. Mutation that fails it:
##   confirming after the daemon calls.
## * `a_hook_with_a_bad_test_knob_still_admits` -- a test-only bound that
##   is not a number is ignored by the hook, not passed on to holders that
##   would refuse it. Mutation that fails it: the hook passing it as is.
##
## ISOLATION. A private `runquotad` on a socket in a fresh 0700 scratch
## directory. Only the hook and the daemon this test started are signalled,
## by their `Process`; holders are the hook's children, noted after each of
## its answers, and are only observed (read-only: `/proc` on Linux, `libproc`
## and `KERN_PROCARGS2` on darwin, `tests/support/process_listing`; whether
## one is left is asked of its process group), never signalled but for the
## one SIGSTOP of the stopped-holder case. The scratch
## directory is removed at the end.
##
## Linux and darwin, like the hook's requester lookup and release probe. A
## holder is two processes, the watcher the hook starts and the lease
## holder it forks; the secrets case checks both, and the cases that end
## with no holder left look for either.

when defined(linux) or defined(macosx):
  import std/[json, monotimes, os, osproc, posix, streams, strtabs, strutils,
    times,
    unittest]

  import daemon_binary
  import private_daemon_fixture
  import process_listing
  import fake_remote_builder
  import runquota_cli_support/nix_hook
  when not defined(linux):
    import class_socket_accounts

  const
    SettingSecret = "github.com=rqtest-setting-secret-4f1c"
    EnvSecret = "rqtest-env-secret-9b2e"
    ReplyBoundMillis = 1500
      ## The hook's own bound is under a second (`RequesterLookupMillis +
      ## ImmediateGrantMillis + ClaimConfirmMillis` plus a process start);
      ## the margin is for a loaded host.
    SpecFreeProbes = 3
      ## The required number of consecutive free probes before a release. A
      ## literal, not the module's `ReleaseMisses`: a holder built with
      ## another number is what the exact check below must catch.
    HolderDecisionBoundMillis = 600
      ## The holder's own account of how long its free probes took, from the
      ## first to the decision: two probe intervals. Reading the worker's
      ## own descriptors costs ~0.1 ms whatever the host's locks, so it
      ## measured 200-203 ms both on a quiet host and beside 3200 locks
      ## dropped and retaken in bulk by 8 processes plus 8 CPU-bound ones
      ## (a Linux workstation, 2026-11-28). The slack beyond that is for a CI runner
      ## whose scheduler delays the watcher's 100 ms sleeps; the exact probe
      ## count (`SpecFreeProbes`) is what catches a holder built with more.
    ReleaseBoundMillis = 1000
      ## From the lock going free to the daemon showing no lease: the
      ## holder's probes, its release round trip and the status query's
      ## start. 228-319 ms under the churn load above.
    LockEx = cint(2)
    LockUn = cint(8)

  proc flockCall(fd: cint; operation: cint): cint {.
    importc: "flock", header: "<sys/file.h>".}

  # The fake remote builder (see the header): `tests/support/
  # fake_remote_builder.nim`. This binary is it when run as
  # `<program> __build-remote <verbosity>`.
  runFakeRemoteBuilderIfAsked()

  # THE IMPOSTORS of the handoff cases: this binary, in one of these modes
  # (`<path>` is a handoff socket's path):
  # * `handoff-connect <path>`: started so that its parent is NOT the worker
  #   (the test); connects and reports how many bytes it was sent;
  # * `handoff-squat-full <path>`: takes the name with a listener whose
  #   backlog it fills itself (listen(0) and one connection), then waits;
  # * `handoff-probe <path> <dir>`: run as ANOTHER user; tries to connect to
  #   `<path>` and to bind a new socket in `<dir>`, and prints both errnos;
  # * `handoff-serve-bad <path> <variant>`: a child of the worker (so it
  #   passes the peer checks) that offers malformed holders: `sockets`
  #   (socket pairs instead of pipes), `sixfds` (six descriptors in one
  #   record) or `many` (more records than `HandoffHolderLimit`); it writes
  #   the inodes of the pipes it sent to `<path>.sent`.
  # THE IMPOSTORS ADDRESS THE HANDOFF SOCKET AS THE HOOK DOES: with the
  # platform's own `struct sockaddr_un`, refusing a path that does not fit
  # it -- the same check as the hook's `rq_ho_addr`
  # (`runquota_cli_support/nix_hook`). Nim's `posix.Sockaddr_un` is not that
  # struct everywhere: on macOS its `sun_path` holds 92 bytes where the
  # system's holds 104, so a handoff name the hook bound without trouble
  # (on GitHub's macOS runner, 93 bytes or more under the scratch root)
  # overflowed it with an IndexDefect in every impostor, and nine handoff
  # cases failed for a reason that was the test's own.
  {.emit: """
#include <sys/socket.h>
#include <sys/un.h>
#include <stddef.h>
#include <string.h>

static socklen_t rq_test_unix_addr(struct sockaddr_storage *out,
                                   const char *path, int len) {
  struct sockaddr_un *a = (struct sockaddr_un *)out;
  memset(out, 0, sizeof *out);
  a->sun_family = AF_UNIX;
  if (len + 1 > (int)sizeof(a->sun_path)) return 0;
  memcpy(a->sun_path, path, (size_t)len);
  return (socklen_t)(offsetof(struct sockaddr_un, sun_path) + len + 1);
}
""".}
  proc rqTestUnixAddr(output: var Sockaddr_storage; path: cstring;
                      len: cint): SockLen {.
    importc: "rq_test_unix_addr", nodecl.}

  proc fitsUnixAddress(path: string): bool =
    ## Whether `path` fits this platform's `sockaddr_un`.
    var address: Sockaddr_storage
    rqTestUnixAddr(address, path.cstring, cint(path.len)) != 0

  proc impostorAddress(path: string; address: var Sockaddr_storage): SockLen =
    ## `path` as a Unix socket address. A path that does not fit is refused,
    ## by name, as the hook refuses it (it would not be the hook's socket).
    result = rqTestUnixAddr(address, path.cstring, cint(path.len))
    if result == 0:
      echo "impostor: the socket path does not fit sockaddr_un (" & $path.len &
        " bytes): " & path
      quit(2)

  proc sendRecord(fd: cint; payload: string; fds: openArray[cint]) =
    ## A handoff record as the hook sends one, with `fds` attached.
    var record = newString(4)
    for i in 0 ..< 4: record[i] = char((payload.len shr (8 * i)) and 0xff)
    record.add(payload)
    var iov = IOVec(iov_base: addr record[0], iov_len: csize_t(record.len))
    var control = newString(256)
    var message: Tmsghdr
    message.msg_iov = addr iov
    message.msg_iovlen = 1
    if fds.len > 0:
      message.msg_control = addr control[0]
      message.msg_controllen = SockLen(CMSG_SPACE(csize_t(fds.len *
        sizeof(cint))))
      let header = CMSG_FIRSTHDR(addr message)
      header.cmsg_level = SOL_SOCKET
      header.cmsg_type = SCM_RIGHTS
      header.cmsg_len = SockLen(CMSG_LEN(csize_t(fds.len * sizeof(cint))))
      copyMem(CMSG_DATA(header), unsafeAddr fds[0], fds.len * sizeof(cint))
    discard sendmsg(SocketHandle(fd), addr message, 0)

  if paramCount() >= 3 and paramStr(1) == "zombie-parent":
    # Starts this binary as a `handoff-connect-close` peer, writes its pid
    # to the file named by the third argument, and never waits for it, so
    # once it exits it stays a zombie until this process ends. SIGCHLD at
    # its default (a parent that ignores it would have its children reaped
    # by the kernel).
    # With a fourth argument "fork" the peer is a `handoff-connect-fork`
    # one instead: it forks a child that keeps the connection, and exits.
    closeInheritedFds()
    signal(SIGCHLD, SIG_DFL)
    let mode = if paramCount() >= 4 and paramStr(4) == "fork":
                 "handoff-connect-fork" else: "handoff-connect-close"
    let child = fork()
    if child == 0:
      let args = allocCStringArray([getAppFilename(), mode, paramStr(2)])
      discard execv(getAppFilename().cstring, args)
      exitnow(127)
    writeFile(paramStr(3), $child)
    while true: sleep(1000)

  if paramCount() >= 2 and paramStr(1) in ["handoff-connect",
      "handoff-squat-full", "handoff-probe", "handoff-serve-bad",
      "handoff-hold", "handoff-connect-close", "handoff-connect-fork"]:
    # Nothing of the test's: its pipes (the shell's output, a hook's
    # input) must not stay open in a process the test does not wait for.
    closeInheritedFds()
    var address: Sockaddr_storage
    let length = impostorAddress(paramStr(2), address)
    case paramStr(1)
    of "handoff-connect":
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      if connect(fd, cast[ptr SockAddr](addr address), length) != 0:
        echo "connect failed"
        quit(2)
      var buffer = newString(64)
      let got = posix.recv(fd, addr buffer[0], buffer.len, 0)
      echo "received ", got, " bytes"
      quit(0)
    of "handoff-hold":
      # A peer that passes the checks (the test starts it: a child of the
      # worker) and does not read for 8 s; then it reads what came.
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      if connect(fd, cast[ptr SockAddr](addr address), length) != 0:
        quit(2)
      writeFile(paramStr(2) & ".held", "connected")
      sleep(8_000)
      discard fcntl(fd.cint, F_SETFL, fcntl(fd.cint, F_GETFL) or O_NONBLOCK)
      var buffer = newString(65536)
      while posix.recv(fd, addr buffer[0], buffer.len, 0) > 0: discard
      quit(0)
    of "handoff-connect-fork":
      # Connects, forks a child that keeps the connection open (and says
      # whether anything came on it), writes the child's pid, and then:
      # exits (no third argument); with "handover", closes its own copy
      # and stays (the connector no longer holds the connection, its child
      # does); with "child-sends", stays holding its copy while the child
      # sends one byte first (darwin then reports the child as the peer).
      # It leads a process group of its own, so a test can kill the child
      # with it whatever happens.
      discard setpgid(0, 0)
      let mode = if paramCount() >= 3: paramStr(3) else: ""
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      if connect(fd, cast[ptr SockAddr](addr address), length) != 0:
        echo "connect failed"
        quit(2)
      let child = fork()
      if child == 0:
        if mode == "child-sends":
          discard posix.send(fd, cstring("x"), 1, 0)
        var buffer = newString(64)
        if mode == "handover-shut":
          discard posix.shutdown(SocketHandle(fd), SHUT_WR)
        if mode in ["handover", "handover-shut"]:
          # It does not touch the connection until the hook has decided:
          # on darwin any use (recv, poll) makes it the process
          # LOCAL_PEERPID names (XNU `so_update_last_owner_locked`, from
          # `soreceive` and `sopoll`), and the case wants the connector
          # named. Then it looks, without waiting, for what came.
          sleep(4000)
          discard fcntl(fd.cint, F_SETFL, fcntl(fd.cint, F_GETFL) or O_NONBLOCK)
          let got = posix.recv(fd, addr buffer[0], buffer.len, 0)
          if got > 0: writeFile(paramStr(2) & ".forked-got", $got)
          writeFile(paramStr(2) & ".forked-checked", "")
        else:
          let got = posix.recv(fd, addr buffer[0], buffer.len, 0)
          if got > 0: writeFile(paramStr(2) & ".forked-got", $got)
        while true: sleep(1000)
      echo "child ", child
      if mode in ["handover", "handover-shut"]:
        discard posix.close(fd)
      if mode in ["handover", "handover-shut", "child-sends"]:
        writeFile(paramStr(2) & ".forker-ready", $child)
        while true: sleep(1000)
      quit(0)
    of "handoff-connect-close":
      # Connects and closes at once; then exits, or with a third argument
      # "linger" stays running (so its parent can still be read).
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      if connect(fd, cast[ptr SockAddr](addr address), length) != 0:
        echo "connect failed"
        quit(2)
      discard posix.close(fd)
      echo "closed"
      if paramCount() >= 3 and paramStr(3) == "linger":
        while true: sleep(1000)
      quit(0)
    of "handoff-squat-full":
      createDir(parentDir(paramStr(2)))
      setFilePermissions(parentDir(paramStr(2)),
        {fpUserRead, fpUserWrite, fpUserExec})
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      if bindSocket(fd, cast[ptr SockAddr](addr address), length) != 0 or
          listen(fd, 0) != 0:
        echo "bind failed"
        quit(2)
      # Fill the backlog of 0 with one connection of its own, never
      # accepted (Linux keeps one pending connection beyond the backlog).
      for _ in 0 ..< 4:
        let c = socket(AF_UNIX, SOCK_STREAM, 0)
        discard fcntl(c.cint, F_SETFL, fcntl(c.cint, F_GETFL) or O_NONBLOCK)
        discard connect(c, cast[ptr SockAddr](addr address), length)
      echo "squatting"
      while true: sleep(1000)
    of "handoff-probe":
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      let connected = connect(fd, cast[ptr SockAddr](addr address), length)
      let connectErr = if connected == 0: 0 else: int(errno)
      var other: Sockaddr_storage
      let otherLength = impostorAddress(paramStr(3) / "squat.sock", other)
      let fd2 = socket(AF_UNIX, SOCK_STREAM, 0)
      let bound = bindSocket(fd2, cast[ptr SockAddr](addr other), otherLength)
      let bindErr = if bound == 0: 0 else: int(errno)
      echo "connect=", connectErr, " bind=", bindErr
      quit(0)
    else:
      let variant = paramStr(3)
      createDir(parentDir(paramStr(2)))
      setFilePermissions(parentDir(paramStr(2)),
        {fpUserRead, fpUserWrite, fpUserExec})
      discard posix.unlink(paramStr(2).cstring)
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      if bindSocket(fd, cast[ptr SockAddr](addr address), length) != 0 or
          listen(fd, 4) != 0:
        echo "bind failed"
        quit(2)
      echo "serving"
      let conn = accept(fd, nil, nil).cint
      if variant == "halfclose":
        # It (a child of the worker) accepts, sends one well-formed record
        # and the end, then shuts down its writing and stays, holding the
        # connection; an `ok` that comes is written to `<name>.ok`.
        var pair: array[2, cint]
        doAssert pipe(pair) == 0
        sendRecord(conn, "/nix/store/x-q.drv\0\0", pair)
        sendRecord(conn, "", [])
        discard posix.shutdown(SocketHandle(conn), SHUT_WR)
        var ok = newString(2)
        var pfd = [TPollfd(fd: conn, events: POLLIN)]
        if poll(addr pfd[0], Tnfds(1), 4000) > 0 and
            posix.recv(SocketHandle(conn), addr ok[0], 2, 0) == 2:
          writeFile(paramStr(2) & ".ok", ok)
        while true: sleep(1000)
      if variant == "handover":
        # It (a child of the worker) accepts, hands the connection to a
        # child R and closes its own copy; R sends one well-formed record
        # and the end, and waits for the `ok` (written to `<name>.ok`).
        let child = fork()
        if child == 0:
          var pair: array[2, cint]
          doAssert pipe(pair) == 0
          sendRecord(conn, "/nix/store/x-h.drv\0\0", pair)
          sendRecord(conn, "", [])
          var ok = newString(2)
          var pfd = [TPollfd(fd: conn, events: POLLIN)]
          if poll(addr pfd[0], Tnfds(1), 4000) > 0 and
              posix.recv(SocketHandle(conn), addr ok[0], 2, 0) == 2:
            writeFile(paramStr(2) & ".ok", ok)
          while true: sleep(1000)
        discard posix.close(conn)
        writeFile(paramStr(2) & ".handed", $child)
        while true: sleep(1000)
      # Every descriptor it sends is one end of a fresh pipe (or socket
      # pair), and it keeps ONLY the other end: a sent read end, or socket,
      # that someone still holds makes a write to the kept end succeed; a
      # sent write end still held keeps the kept read end from reaching end
      # of file. Once its sent copies are closed, `leaked` counts what the
      # hook kept.
      var sentEnds: seq[cint] = @[]
      var probes: seq[(cint, bool)] = @[] # (kept end, kept is a writer)
      proc ends(n: int; sockets = false): seq[cint] =
        for k in 0 ..< n:
          var pair: array[2, cint]
          if sockets:
            doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0
            result.add(pair[0])
            probes.add((pair[1], true))
          else:
            doAssert pipe(pair) == 0
            if k mod 2 == 0:
              result.add(pair[0]) # send the read end
              probes.add((pair[1], true)) # keep the writer
            else:
              result.add(pair[1]) # send the write end
              probes.add((pair[0], false)) # keep the reader
        for e in result: sentEnds.add(e)
      case variant
      of "sockets":
        sendRecord(conn, "/nix/store/x-s.drv\0\0", ends(2, sockets = true))
      of "sixfds":
        # More descriptors than a record may carry (darwin installs them
        # all even when the receiver's buffer cannot show them).
        sendRecord(conn, "/nix/store/x-t.drv\0\0", ends(6))
      of "duplicate":
        # Two records for one derivation: the second is refused, and the
        # first one's descriptors must not be kept either.
        sendRecord(conn, "/nix/store/x-d.drv\0\0", ends(2))
        sendRecord(conn, "/nix/store/x-d.drv\0\0", ends(2))
      of "endfds":
        # A good record, then an end record that carries descriptors: not
        # an end, so nothing is adopted.
        sendRecord(conn, "/nix/store/x-e.drv\0\0", ends(2))
        sendRecord(conn, "", ends(2))
      else:
        # One pair of ends in every record (the kernel duplicates them per
        # message), one record more than the limit.
        let pair = ends(2)
        for i in 0 .. HandoffHolderLimit:
          sendRecord(conn, "/nix/store/x-" & $i & ".drv\0\0", pair)
      if variant != "endfds":
        sendRecord(conn, "", [])
      for e in sentEnds: discard posix.close(e)
      var leaked = -1
      for _ in 0 ..< 100:
        leaked = 0
        for (kept, isWriter) in probes:
          discard fcntl(kept, F_SETFL, fcntl(kept, F_GETFL) or O_NONBLOCK)
          if isWriter:
            if posix.write(kept, cstring("x"), 1) == 1: inc leaked
          else:
            var c: char
            if posix.read(kept, addr c, 1) < 0 and errno == EAGAIN:
              inc leaked
        if leaked == 0: break
        sleep(100)
      writeFile(paramStr(2) & ".leak", $leaked)
      while true: sleep(1000)

  type
    HookRun = object
      process: Process
      started: bool
      buffer: string
      transcript: seq[string] ## Every line the hook wrote.

    Fixture = object
      root: string
      rqSocket: string
      rqDaemon: Process
      rqStarted: bool
      hook: HookRun
      hookEnv: StringTableRef ## Exactly what the hook was started with.
      holders: HolderWatch
        ## The holders every hook of this fixture has started.
      lockFds: seq[cint]
      findings: seq[string]
        ## What the helpers below found wrong, collected for `finish`, which
        ## checks it in the test case itself. std/unittest's `check` fails a
        ## case only when it runs in the case's own scope: in a proc it
        ## prints "Check failed" while the case still reports [OK].

  proc startDaemon(fixture: var Fixture; cpus: int) =
    fixture.root = scratchDir("rqhook")
    fixture.rqSocket = fixture.root / "rq.sock"
    fixture.rqDaemon = startProcess(daemonPath(),
      env = privateEnv(fixture.rqSocket),
      args = daemonArgs(fixture.root, fixture.rqSocket,
        ["--cpu-milli", $(cpus * 1000),
         "--memory-bytes", $(64'u64 * 1024 * 1024 * 1024)]),
      options = {poStdErrToStdOut})
    fixture.rqStarted = true
    prerequisite awaitSocket(fixture.rqDaemon, fixture.rqSocket),
      startupContext(fixture.rqDaemon, "the private runquotad did not bind")
    createDir(fixture.root / "store")

  proc startHook(fixture: var Fixture; unknownBoundMillis = 0;
                 unknownBoundText = ""; claimDelayMillis = 0;
                 killDelayMillis = 0;
                 extraEnv: openArray[(string, string)] = [];
                 builderLog = "") =
    ## The hook, with an environment that carries secrets and a session
    ## group of its own, as a daemon's might -- and nothing else of this
    ## process's, so that whatever a holder carries beyond the endpoint
    ## variables could only have come from the hook. (An inherited
    ## `LD_PRELOAD` tracer would otherwise re-inject itself into the
    ## holder's environment at exec time, whatever the hook passed.)
    var env = newStringTable(modeCaseSensitive)
    env["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
    env["RUNQUOTA_SOCKET"] = fixture.rqSocket
    env["GITHUB_TOKEN"] = EnvSecret
    env["NIX_CONFIG"] = "access-tokens = github.com=" & EnvSecret
    env["RUNQUOTA_SESSION"] = "hook-env-group"
    if unknownBoundMillis > 0:
      # The test-only shorter bound on unknown probes (see the header).
      env[UnknownReleaseEnvVar] = $unknownBoundMillis
    elif unknownBoundText.len > 0:
      env[UnknownReleaseEnvVar] = unknownBoundText
    if claimDelayMillis > 0:
      # Test-only: holders confirm a claim this late (see the header).
      env["RUNQUOTA_NIX_HOOK_TEST_CLAIM_DELAY_MILLIS"] = $claimDelayMillis
    if killDelayMillis > 0:
      # Test-only: the hook waits this long before it kills a holder whose
      # confirmation was late (see the header).
      env["RUNQUOTA_NIX_HOOK_TEST_KILL_DELAY_MILLIS"] = $killDelayMillis
    for (key, value) in extraEnv: env[key] = value
    fixture.hookEnv = env
    if builderLog.len == 0:
      fixture.hook.process = startProcess(cliPath(), args = [HookVerb, "0"],
        env = env, options = {poStdErrToStdOut})
    else:
      # As Nix starts its hook (`HookInstance`): descriptor 4 is the
      # builder-output pipe's write side and 5 its read side. Here 4 is a
      # file the test reads afterwards and 5 is `/dev/null`. `exec`, so the
      # hook is the process this test started and the test is its parent,
      # as the worker is.
      env["RQTEST_BUILDER_LOG"] = builderLog
      fixture.hook.process = startProcess("/bin/sh", args = ["-c",
        "exec \"$0\" \"$@\" 4>>\"$RQTEST_BUILDER_LOG\" 5</dev/null",
        cliPath(), HookVerb, "0"], env = env, options = {poStdErrToStdOut})
    fixture.hook.started = true

  proc stop(fixture: var Fixture) =
    ## Never raises: it runs from `defer`.
    for fd in fixture.lockFds:
      discard posix.close(fd)
    fixture.lockFds = @[]
    if fixture.hook.started:
      try:
        if fixture.hook.process.running:
          fixture.hook.process.kill()
          discard fixture.hook.process.waitForExit(10_000)
        fixture.hook.process.close()
      except CatchableError:
        discard
      fixture.hook.started = false
    if fixture.rqStarted: stopOwned(fixture.rqDaemon)
    fixture.rqStarted = false
    if fixture.root.len > 0: removeDir(fixture.root)

  proc noteUnless(fixture: var Fixture; ok: bool; finding: string) =
    ## Records `finding` unless `ok`, for `finish` to check in the case.
    if not ok: fixture.findings.add(finding)

  template finish(fixture: untyped) =
    ## `stop`, then the findings of every helper the case called
    ## (`Fixture.findings`), checked here, in the case's own scope, so a
    ## finding fails the case that made it. Used where `stop` was, in the
    ## case's `defer`.
    fixture.stop()
    if fixture.findings.len > 0:
      checkpoint "what the fixture's helpers found: " &
        fixture.findings.join("; ")
    check fixture.findings.len == 0

  proc send(fixture: var Fixture; data: string) =
    fixture.hook.process.inputStream.write(data)
    fixture.hook.process.inputStream.flush()

  proc preamble(store: string; cores, maxJobs: int): string =
    result = wireU64(1) & wireString("access-tokens") &
      wireString(SettingSecret) &
      wireU64(1) & wireString("netrc-file") &
      wireString("/run/secrets/" & EnvSecret) &
      wireU64(1) & wireString("extra-big") &
      wireString(repeat('z', 2 * 1024 * 1024)) &
      wireU64(1) & wireString("cores") & wireString($cores) &
      wireU64(1) & wireString("max-jobs") & wireString($maxJobs) &
      wireU64(1) & wireString("build-poll-interval") & wireString("1") &
      wireU64(1) & wireString("store") & wireString(store) &
      wireU64(0)

  proc tryRequest(drvPath: string; willing: bool;
                  platform = "x86_64-linux";
                  features: openArray[string] = []): string =
    wireString("try") & wireU64(if willing: 1 else: 0) &
      wireString(platform) & wireString(drvPath) & wireStrings(features)

  const
    WaitSliceMillis = 50
      ## The longest single `poll` while waiting for the hook. A slice that
      ## times out is evidence: its timeout cannot fire early, so when it
      ## reports nothing to read, the answer was not there `WaitSliceMillis`
      ## after the slice began (`HookWait`).
    StarvedWaitLimitMillis = 30_000
      ## However long the host keeps this process from running, the hook's
      ## answer is awaited no longer than this. Far beyond the hook's own
      ## bound, so a hook that hangs still fails, only later.

  type HookWait = object
    ## What a wait for the hook has proved about when its answer came, in
    ## ms after the wait began.
    notYetAt: int
      ## The latest moment the answer is known NOT to have been there. A
      ## process the scheduler stopped sees the answer late; this moment is
      ## not moved by that delay, only by what the process observed.

  proc sliceTimedOut(wait: var HookWait; startedAt, sliceMillis,
                     returnedAt: int) =
    ## A `poll` slice begun at `startedAt` returned at `returnedAt` with
    ## nothing to read. Its readiness check ran no earlier than its timeout,
    ## so the answer was not there at `startedAt + sliceMillis`. Not at
    ## `returnedAt`: the process may have been stopped between that check
    ## and its return, and the answer may have come meanwhile.
    discard returnedAt # Kept so the rule is explicit and a mutant can break it.
    wait.notYetAt = max(wait.notYetAt, startedAt + sliceMillis)

  proc readWithoutAnswer(wait: var HookWait; readStartedAt: int;
                         drained: bool) =
    ## A read begun at `readStartedAt` emptied the pipe (`drained`) without
    ## completing the answer, so the answer was not there when it began.
    ## A read that may have left bytes behind proves nothing.
    if drained:
      wait.notYetAt = max(wait.notYetAt, readStartedAt)

  proc sliceFor(startedAt: int): int =
    ## The timeout of a slice begun at `startedAt`: `WaitSliceMillis`, but
    ## the slice that would cross the bound ends just past it instead. On a
    ## host that runs this process, a slice then always ends at
    ## `ReplyBoundMillis + 1` with nothing to read when the answer is late,
    ## so a late answer is known late and fails; it is never left inside the
    ## slice that straddled the bound and skipped.
    if startedAt <= ReplyBoundMillis and
        startedAt + WaitSliceMillis > ReplyBoundMillis:
      ReplyBoundMillis + 1 - startedAt
    else:
      WaitSliceMillis

  proc keepWaiting(wait: HookWait; waitedMillis: int): bool =
    ## Whether to go on waiting: until the answer is known to be more than
    ## twice the bound late, never past `StarvedWaitLimitMillis`. On a host
    ## that starves nothing the evidence keeps pace with the clock, so this
    ## ends near 3 s, as the fixed wait did.
    wait.notYetAt <= 2 * ReplyBoundMillis and
      waitedMillis < StarvedWaitLimitMillis

  type ReplyVerdict = object
    ## The verdict on one answer from the hook.
    answered: bool
      ## An answer came at all. Judged on every host: no starvation explains
      ## a hook that does not answer.
    inBound: bool
      ## It was seen within `ReplyBoundMillis`.
    boundSkipped: string
      ## Why the bound is not judged, or "" when it is.

  proc judgeReply(reply: string; elapsedMillis, notYetAt: int): ReplyVerdict =
    ## The answer came somewhere in `(notYetAt, elapsedMillis]`. Seen within
    ## the bound: in bound. Known absent past the bound: late, whatever the
    ## host did. Otherwise this process saw it late without being able to
    ## tell whether it was: the bound is skipped, naming both moments. This
    ## excuses only the observer's own delay. A hook that the host starved
    ## and answered late is still late.
    result.answered = reply.len > 0
    result.inBound = elapsedMillis <= ReplyBoundMillis
    if result.answered and not result.inBound and
        notYetAt <= ReplyBoundMillis:
      result.boundSkipped = "this test saw the answer at " &
        $elapsedMillis & " ms but last saw it absent at " & $notYetAt &
        " ms, inside the " & $ReplyBoundMillis & " ms bound; the host " &
        "did not run this process in between, so when it came is not known"

  proc replyFindings(reply: string; elapsed, notYetAt: int):
      tuple[failures: seq[string]; skipped: string] =
    ## What is wrong with one answer, and why its bound was skipped ("" when
    ## it was judged). An answer must come on every host; it must come
    ## within the bound unless this process could not see when it came
    ## (`judgeReply`).
    let verdict = judgeReply(reply, elapsed, notYetAt)
    result.skipped = verdict.boundSkipped
    if not verdict.answered:
      result.failures.add("no answer in " & $elapsed &
        " ms (last seen absent at " & $notYetAt & " ms)")
    elif result.skipped.len == 0 and not verdict.inBound:
      result.failures.add("'" & reply & "' seen at " & $elapsed &
        " ms (last seen absent at " & $notYetAt & " ms)")

  proc waitHookLine(fixture: var Fixture; replyOnly: bool;
                    elapsed, notYetAt: var int): string =
    ## The hook's next line (`replyOnly`: its next `# ` reply; every other
    ## line goes to the transcript), with when it was seen and the last
    ## moment it is known to have been absent (`HookWait`). "" at the end
    ## of its output or once `keepWaiting` says stop.
    let started = getMonoTime()
    proc sinceStart(): int = int((getMonoTime() - started).inMilliseconds)
    let fd = cint(fixture.hook.process.outputHandle)
    var wait: HookWait
    elapsed = 0
    notYetAt = 0
    while true:
      let nl = fixture.hook.buffer.find('\n')
      if nl >= 0:
        let line = fixture.hook.buffer[0 ..< nl]
        fixture.hook.buffer = fixture.hook.buffer[nl + 1 .. ^1]
        fixture.hook.transcript.add(line)
        if not replyOnly or line.startsWith("# "):
          elapsed = sinceStart()
          notYetAt = wait.notYetAt
          # After the moment is taken: this is not the hook's time.
          fixture.holders.noteHolders(fixture.hook.process.processID)
          return (if replyOnly: line[2 .. ^1] else: line)
        continue
      elapsed = sinceStart()
      notYetAt = wait.notYetAt
      if not keepWaiting(wait, elapsed): return ""
      var fds = [TPollfd(fd: fd, events: POLLIN)]
      let sliceStarted = sinceStart()
      let slice = sliceFor(sliceStarted)
      let ready = poll(addr fds[0], Tnfds(1), cint(slice))
      if ready == 0:
        wait.sliceTimedOut(sliceStarted, slice, sinceStart())
      if ready <= 0: continue
      var chunk = newString(4096)
      let readStarted = sinceStart()
      let got = posix.read(fd, addr chunk[0], chunk.len)
      if got <= 0: return ""
      fixture.hook.buffer.add(chunk[0 ..< got])
      # Whether what was read holds the answer, or might: for a reply, any
      # line beginning `# `, even one not yet ended. Only an under-claim:
      # the answer is the completed line, so a partial one is not yet it.
      let mightHoldIt =
        if replyOnly: "\n# " in "\n" & fixture.hook.buffer
        else: fixture.hook.buffer.find('\n') >= 0
      if not mightHoldIt:
        wait.readWithoutAnswer(readStarted, drained = got < chunk.len)

  proc nextReply(fixture: var Fixture; elapsed, notYetAt: var int): string =
    ## The hook's next `# ` reply (`waitHookLine`).
    fixture.waitHookLine(replyOnly = true, elapsed, notYetAt)

  proc nextReply(fixture: var Fixture; elapsed: var int): string =
    var notYetAt = 0
    fixture.nextReply(elapsed, notYetAt)

  proc noteReply(fixture: var Fixture; reply: string; elapsed,
      notYetAt: int) =
    ## `replyFindings`, recorded in `Fixture.findings` for `finish` to check
    ## in the case (a `check` here would not fail it).
    let findings = replyFindings(reply, elapsed, notYetAt)
    if findings.skipped.len > 0:
      echo "SKIPPED the reply-time bound for '", reply, "': ",
        findings.skipped
    for failure in findings.failures:
      fixture.findings.add("the hook's answer '" & reply & "': " & failure)

  proc ask(fixture: var Fixture; drvPath: string; willing: bool;
           platform = "x86_64-linux";
           features: openArray[string] = []): string =
    ## One `try`, answered within the bound (`noteReply`; the case's
    ## `finish` checks it).
    fixture.send(tryRequest(drvPath, willing, platform, features))
    var elapsed = 0
    var notYetAt = 0
    result = fixture.nextReply(elapsed, notYetAt)
    fixture.noteReply(result, elapsed, notYetAt)

  proc transcriptHas(fixture: Fixture; text: string): bool =
    for line in fixture.hook.transcript:
      if text in line: return true
    false

  proc hookGrantWait(fixture: var Fixture; drvPath: string): string =
    ## Asks about `drvPath` with no free slot (`willing = false`, so nothing
    ## is claimed) until the hook says it has read its holder's grant. ""
    ## once it has; otherwise why not: an answer other than `postpone`, or
    ## no such line within its own bound of 20 tries 200 ms apart (about
    ## 4 s, longer on a loaded host since each try takes its time too).
    ##
    ## The daemon's own view (`granted`, `queued`) is not enough before a
    ## willing try that must claim: the daemon grants at once, but the
    ## holder passes the grant on only at its next poll of the daemon
    ## (`HolderGrantPollMillis`), and a try that comes before the hook has
    ## read it finds nothing to claim and is postponed. On a loaded host
    ## that gap outlasts any fixed sleep.
    ##
    ## It returns its finding instead of checking it: a `check` in a proc
    ## does not fail the enclosing test (`requireHookGrant` does).
    let said = "the holder for " & drvPath & ": granted "
    for _ in 0 ..< 20:
      let answer = fixture.ask(drvPath, willing = false)
      if answer != "postpone":
        return "an unwilling try of " & drvPath & " was answered '" &
          answer & "', not 'postpone'"
      if fixture.transcriptHas(said): return ""
      sleep(200)
    "the hook never said it read the grant for " & drvPath

  template requireHookGrant(fixture: untyped; drvPath: string) =
    ## Fails the test that uses it, by name, unless the hook says it has
    ## read `drvPath`'s grant (`hookGrantWait`).
    let grantWait = fixture.hookGrantWait(drvPath)
    if grantWait.len > 0: checkpoint(grantWait)
    require grantWait.len == 0

  proc claimFailure(fixture: var Fixture; drvPath: string): string =
    ## A willing try of a derivation whose grant the hook has read: "" when
    ## it is claimed (`# decline`), otherwise the answer and which of the
    ## two causes it was, a confirmation that missed `ClaimConfirmMillis`
    ## (the hook says so) or no grant left to claim.
    let answer = fixture.ask(drvPath, willing = true)
    if answer == "decline": return ""
    "answered '" & answer & "': " &
      (if fixture.transcriptHas("the holder for " & drvPath &
            ": confirmation late"):
        "the hook reported a late confirmation of the claim"
      else:
        "the hook reported no late confirmation: it had no grant to claim")

  template checkClaimed(fixture: untyped; drvPath: string) =
    ## Fails the test that uses it, by name and with the cause, unless a
    ## willing try of `drvPath` is claimed (`claimFailure`). A template:
    ## a `check` in a proc does not fail the enclosing test.
    let claimFailed = fixture.claimFailure(drvPath)
    if claimFailed.len > 0: checkpoint(claimFailed)
    check claimFailed.len == 0

  proc writeDrv(fixture: var Fixture; tag: string): tuple[drv, lock: string] =
    ## A derivation in the hook's `real=` store, and its output's lock file
    ## (which Nix would create; this test, the worker, takes it).
    let drv = "/nix/store/" & repeat('d', 32) & "-" & tag & ".drv"
    let output = "/nix/store/" & repeat('o', 32) & "-" & tag
    writeFile(fixture.root / "store" / extractFilename(drv),
      "Derive([(\"out\",\"" & output & "\",\"\",\"\")],[],[]," &
      "\"x86_64-linux\",\"/bin/sh\",[],[])")
    let lock = fixture.root / "store" / extractFilename(output) & ".lock"
    writeFile(lock, "")
    (drv, lock)

  proc takeLock(fixture: var Fixture; path: string): cint =
    result = posix.open(path.cstring, O_RDWR or O_CLOEXEC)
    prerequisite result >= 0 and flockCall(result, LockEx) == 0,
      "cannot lock " & path
    fixture.lockFds.add(result)

  proc dropLock(fixture: var Fixture; fd: cint) =
    discard flockCall(fd, LockUn)
    discard posix.close(fd)
    var kept: seq[cint] = @[]
    for held in fixture.lockFds:
      if held != fd: kept.add(held)
    fixture.lockFds = kept

  proc granted(fixture: Fixture): int =
    let (code, text) = cli(privateEnv(fixture.rqSocket))
    prerequisite code == 0, "runquota status failed: " & text
    parseJson(text)["capacity"]["host"]["cpu_granted_milli"].getInt()

  proc grantedBecomes(fixture: Fixture; milli: int): bool =
    for _ in 0 ..< 50:
      if fixture.granted() == milli: return true
      sleep(100)
    false

  proc queued(fixture: Fixture): int =
    ## Lease requests the daemon holds in its queue.
    let (code, text) = cli(privateEnv(fixture.rqSocket), ["leases", "--json"])
    prerequisite code == 0, "runquota leases failed: " & text
    for lease in parseJson(text)["leases"]:
      if lease["state"].getStr() == "queued": inc result

  proc claimedLeases(fixture: Fixture): seq[string] =
    ## The leases a holder has marked as its build's (`starting`,
    ## `running`) or that the daemon keeps for a holder that died with
    ## one (`supervisor_lost`); a lease merely granted is not among them.
    let (code, text) = cli(privateEnv(fixture.rqSocket), ["leases", "--json"])
    prerequisite code == 0, "runquota leases failed: " & text
    for lease in parseJson(text)["leases"]:
      let state = lease["state"].getStr()
      if state in ["starting", "running", "supervisor_lost"]:
        result.add(lease["label"].getStr() & " " & state)

  proc queuedBecomesZero(fixture: Fixture): bool =
    ## A queued request whose holder is gone leaves the queue when its
    ## connection closes; one that waits on for nothing does not.
    for _ in 0 ..< 20:
      if fixture.queued() == 0: return true
      sleep(100)
    false

  proc childrenGone(pid: int): bool =
    for _ in 0 ..< 50:
      if childrenOf(pid).len == 0: return true
      sleep(100)
    false

  proc injectedByExec(fixture: Fixture): seq[string] =
    ## The variables the host's exec layer added to the hook beyond the
    ## environment this test gave it (an `LD_PRELOAD` command tracer adds
    ## itself to every process it sees started, whatever its environment).
    ## The same layer adds them to the holder; they are not the hook's to
    ## remove, and the secret check still covers their values.
    for entry in processEnviron(fixture.hook.process.processID):
      let eq = entry.find('=')
      if eq > 0 and not fixture.hookEnv.hasKey(entry[0 ..< eq]):
        result.add(entry[0 ..< eq])

  proc holdsNoSecret(text: string): bool =
    SettingSecret notin text and EnvSecret notin text and
      "rqtest-setting-secret" notin text

  suite "waiting for the hook on a starved host":
    test "only the reply-time bound gives way, and only to the observer's delay":
      # Evidence of absence. A slice that timed out proves the answer was
      # absent at its start plus its length, not at its return: a process
      # stopped after the check returns late.
      var wait: HookWait
      wait.sliceTimedOut(100, WaitSliceMillis, 150)
      check wait.notYetAt == 150
      wait.sliceTimedOut(150, WaitSliceMillis, 1400)
      check wait.notYetAt == 200
      # A read that emptied the pipe without the answer proves its absence
      # at the read's start; one that may have left bytes proves nothing.
      wait.readWithoutAnswer(900, drained = false)
      check wait.notYetAt == 200
      wait.readWithoutAnswer(900, drained = true)
      check wait.notYetAt == 900
      # Evidence never moves backwards.
      wait.sliceTimedOut(300, WaitSliceMillis, 350)
      check wait.notYetAt == 900
      # The wait: until the answer is known twice the bound late, never past
      # the hard limit.
      check keepWaiting(HookWait(notYetAt: 2 * ReplyBoundMillis), 2500)
      check not keepWaiting(HookWait(notYetAt: 2 * ReplyBoundMillis + 1),
        2600)
      check keepWaiting(HookWait(notYetAt: 0), 2 * ReplyBoundMillis + 5000)
      check not keepWaiting(HookWait(notYetAt: 0), StarvedWaitLimitMillis)
      # The slice that would cross the bound ends just past it.
      check sliceFor(0) == WaitSliceMillis
      check sliceFor(ReplyBoundMillis - WaitSliceMillis) == WaitSliceMillis
      check sliceFor(ReplyBoundMillis - 20) == 21
      check sliceFor(ReplyBoundMillis) == 1
      check sliceFor(ReplyBoundMillis + 1) == WaitSliceMillis
      # Seen within the bound, the bound included: in bound.
      check replyFindings("decline", 1200, 1150) ==
        (failures: newSeq[string](), skipped: "")
      check replyFindings("decline", ReplyBoundMillis, 1450) ==
        (failures: newSeq[string](), skipped: "")
      # A slow hook on a host that starved nothing: the evidence keeps pace,
      # so it is known absent past the bound, and it fails.
      check replyFindings("decline", 2400, 2350) ==
        (failures: @["'decline' seen at 2400 ms (last seen absent at " &
          "2350 ms)"], skipped: "")
      # The same slow hook while this process was stopped from 200 to
      # 1150 ms: it ran again before the answer came, so the evidence is
      # past the bound, and it still fails.
      check replyFindings("decline", 2407, 2357).failures.len == 1
      check replyFindings("decline", 2407, 2357).skipped == ""
      # A prompt hook (answer at 1000 ms) while this process was stopped
      # from 900 to 2100 ms: last known absent at 880 ms, inside the bound.
      # When it came is not known, so the bound is skipped, naming both.
      check replyFindings("decline", 2118, 880) ==
        (failures: newSeq[string](), skipped: "this test saw the answer " &
          "at 2118 ms but last saw it absent at 880 ms, inside the 1500 " &
          "ms bound; the host did not run this process in between, so " &
          "when it came is not known")
      # The edge: absent at exactly the bound is not yet late; one ms past
      # it is.
      check replyFindings("decline", 2000, ReplyBoundMillis).skipped.len > 0
      check replyFindings("decline", 2000, ReplyBoundMillis + 1).failures ==
        @["'decline' seen at 2000 ms (last seen absent at 1501 ms)"]
      # No answer at all is a failure however long the host stopped this
      # process, and its bound is never reported as skipped.
      check replyFindings("", StarvedWaitLimitMillis, 100) ==
        (failures: @["no answer in 30000 ms (last seen absent at 100 ms)"],
          skipped: "")
      check replyFindings("", 3050, 3001).failures ==
        @["no answer in 3050 ms (last seen absent at 3001 ms)"]

    test "the wait itself gathers the evidence, on a real pipe":
      # The rules above are only as good as the evidence the wait feeds
      # them, so this drives `waitHookLine` itself, on a shell that answers
      # like the hook. A late answer: on a host that runs this process the
      # evidence reaches past the bound and it fails. If the host stopped
      # this process across the bound it may be skipped instead, but some
      # evidence is always gathered first.
      var late: Fixture
      late.hook.process = startProcess("/bin/sh",
        args = ["-c", "sleep 1.8; echo '# decline'"])
      defer: late.hook.process.close()
      var elapsed, notYetAt = 0
      let lateReply = late.nextReply(elapsed, notYetAt)
      let lateFindings = replyFindings(lateReply, elapsed, notYetAt)
      checkpoint "late: seen at " & $elapsed & " ms, absent at " &
        $notYetAt & " ms, " & $lateFindings
      check lateReply == "decline"
      check notYetAt > 0
      if lateFindings.skipped.len > 0:
        echo "SKIPPED the late-answer check: ", lateFindings.skipped
      else:
        check lateFindings.failures.len == 1
      discard late.hook.process.waitForExit(5000)
      # A prompt answer, after a line that is not one: it passes (or, on a
      # host that stopped this process, is skipped; it never fails).
      var prompt: Fixture
      prompt.hook.process = startProcess("/bin/sh",
        args = ["-c", "echo '@nix log'; sleep 0.3; echo '# postpone'"])
      defer: prompt.hook.process.close()
      let promptReply = prompt.nextReply(elapsed, notYetAt)
      check promptReply == "postpone"
      check replyFindings(promptReply, elapsed, notYetAt).failures.len == 0
      check prompt.hook.transcript == @["@nix log", "# postpone"]
      discard prompt.hook.process.waitForExit(5000)

  suite "the build hook's protocol":
    test "secrets_never_leave_the_hook":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 4)
      fixture.startHook()
      let store = "local?real=" & fixture.root / "store"
      fixture.send(preamble(store, cores = 2, maxJobs = 4))
      let (drv, lock) = fixture.writeDrv("s")
      let lockFd = fixture.takeLock(lock)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(drv, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == 2000
      # The holder: one child of the hook, the watcher; the lease is held by
      # ITS child. Both are checked.
      let holders = childrenOf(fixture.hook.process.processID)
      check holders.len == 1
      var holderProcesses = holders
      for pid in holders:
        let leaseHolders = childrenOf(pid)
        check leaseHolders.len == 1
        holderProcesses.add(leaseHolders)
      when defined(linux):
        # The lease holder (the watcher's child) runs with no_new_privs.
        for pid in holderProcesses[1 .. ^1]:
          let status = readFile("/proc" / $pid / "status")
          check "NoNewPrivs:\t1" in status
      for pid in holderProcesses:
        let argv = processArgv(pid)
        check argv.len > 0
        check holdsNoSecret(argv.join("\0"))
        let environ = processEnviron(pid).join("\0")
        check holdsNoSecret(environ)
        let ambient = injectedByExec(fixture)
        for entry in processEnviron(pid):
          let key = entry[0 ..< max(0, entry.find('='))]
          let allowed = key in HolderEndpointVars or key in SessionVars or
            key in ambient
          check allowed
          if not allowed: checkpoint("the holder got " & key)
        # The daemon's own group is not the requester's.
        check "hook-env-group" notin environ
      # The worker lets go: the lease is given back and the holder exits.
      fixture.dropLock(lockFd)
      check fixture.grantedBecomes(0)
      check childrenGone(fixture.hook.process.processID)
      check noHoldersLeft(fixture.holders)
      # End of the build operation: the hook exits on its own.
      fixture.hook.process.inputStream.close()
      check fixture.hook.process.waitForExit(5000) == 0
      var elapsed = 0
      discard fixture.nextReply(elapsed) # drain what is left
      for line in fixture.hook.transcript:
        check holdsNoSecret(line)
        check line.startsWith("# ") or line.startsWith("@nix ")

    test "every_try_is_answered_in_bound":
      # THE BUDGET IS ONE BUILD'S WIDTH, ON EVERY HOST. The hook caps a
      # lease at the host's CPUs (`leaseCpusFor`, the cores a build can use),
      # so on a host with fewer than 4 CPUs (GitHub's 3-CPU macOS runner) a
      # `cores = 4` build leased 3000 milli-CPU of a 4000 budget and "takes
      # the whole budget" did not hold. Budget and cores are both this
      # width, so one build takes exactly the whole budget wherever it runs,
      # and every grant below is that width.
      let width = min(4, hostCpuCount())
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = width)
      fixture.startHook()
      let store = "local?real=" & fixture.root / "store"
      fixture.send(preamble(store, cores = width, maxJobs = 4))
      # A derivation path over the bound: declined, unread.
      check fixture.ask("/nix/store/" & repeat('p', 8192) & ".drv",
        willing = true) == "decline"
      # A derivation the hook cannot read: granted, then declined unadmitted.
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask("/nix/store/" & repeat('m', 32) & "-gone.drv",
          willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.grantedBecomes(0)
      # A worker with no free slot: postponed, no holder started.
      check fixture.ask("/nix/store/" & repeat('n', 32) & "-busy.drv",
        willing = false) == "postpone"
      # One build takes the whole budget; a second one queues.
      let (first, firstLock) = fixture.writeDrv("a")
      let firstFd = fixture.takeLock(firstLock)
      for _ in 0 ..< 10:
        answer = fixture.ask(first, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == width * 1000
      let (second, _) = fixture.writeDrv("b")
      check fixture.ask(second, willing = true) == "postpone"
      check childrenOf(fixture.hook.process.processID).len == 2
      # A request that cannot be followed: the hook stops being asked.
      fixture.send(wireString("try") & wireU64(1) & wireString("s") &
        wireString(second) & wireU64(1'u64 shl 40))
      var elapsed = 0
      var notYetAt = 0
      let last = fixture.nextReply(elapsed, notYetAt)
      check last == "decline-permanently"
      fixture.noteReply(last, elapsed, notYetAt)
      check fixture.hook.process.waitForExit(5000) == 0
      # Its queued holder stopped with it, and its request left the queue
      # (the hook killed the watcher's group, and the lease holder saw
      # its watcher gone); the claimed one holds on while the worker
      # builds, and lets go when the worker does.
      check fixture.queuedBecomesZero()
      check fixture.granted() == width * 1000
      fixture.dropLock(firstFd)
      check fixture.grantedBecomes(0)
      # Neither holder is left: the queued one stopped with the hook (its
      # watcher's group was killed), the claimed one when the worker let go.
      check noHoldersLeft(fixture.holders)
      for line in fixture.hook.transcript:
        check holdsNoSecret(line)

    test "max_jobs_zero_is_declined_not_postponed":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 4)
      fixture.startHook()
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 1, maxJobs = 0))
      let (drv, _) = fixture.writeDrv("z")
      check fixture.ask(drv, willing = false) == "decline"
      check childrenOf(fixture.hook.process.processID).len == 0

    test "a_grant_given_back_is_not_built_on":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook()
      let store = "local?real=" & fixture.root / "store"
      fixture.send(preamble(store, cores = 2, maxJobs = 4))
      # A takes the budget; B queues behind it.
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(a, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      let (b, lockOfB) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      # A ends: B's holder is granted, but the worker has no slot for it
      # until the holder's unclaimed time (2 x poll interval + 1 s) is over.
      fixture.dropLock(aFd)
      let deadline = getMonoTime() + initDuration(milliseconds = 4500)
      while getMonoTime() < deadline:
        check fixture.ask(b, willing = false) == "postpone"
        sleep(300)
      check fixture.grantedBecomes(0)
      # The grant is gone: B must not be declined (it would build on no
      # lease), and the next try leases afresh.
      let bFd = fixture.takeLock(lockOfB)
      check fixture.ask(b, willing = true) == "postpone"
      for _ in 0 ..< 10:
        answer = fixture.ask(b, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == 2000
      fixture.dropLock(bFd)
      check fixture.grantedBecomes(0)

    test "a_queued_holder_dies_with_a_killed_hook":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook()
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      # A is claimed and holds the budget; B's holder is queued behind it.
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(a, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.queued() == 1
      let withB = holdersLeft(fixture.holders)
      # The worker kills the hook (as it does when its build operation
      # ends); the hook cannot end its holders itself. B's holder dies with
      # it (the watcher sees the hook's
      # pipe close and kills its lease holder), and B's request leaves the
      # queue. A's claimed holder outlives the hook.
      fixture.hook.process.kill()
      discard fixture.hook.process.waitForExit(5000)
      check fixture.queuedBecomesZero()
      check fixture.granted() == 2000
      var remaining = -1
      for _ in 0 ..< 20:
        remaining = holdersLeft(fixture.holders)
        if remaining == 2: break
        sleep(100)
      check withB > 2
      # A's holder alone: a watcher and its lease holder.
      check remaining == 2
      fixture.dropLock(aFd)
      check fixture.grantedBecomes(0)
      check noHoldersLeft(fixture.holders)

    test "a_stopped_queued_holder_is_still_ended_with_its_hook":
      # The requester can stop its own lease holder (same uid). A stopped
      # holder notices nothing, so the hook itself must end it:
      # that holder is the watcher's child, and killing the watcher alone
      # would leave its request queued for good. THE ONE SIGNAL THIS FILE
      # SENDS TO A PROCESS IT DID NOT START: SIGSTOP to a holder of its own
      # hook, as the requester could; the hook then SIGKILLs it.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook()
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(a, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      let before = childrenOf(fixture.hook.process.processID)
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.queued() == 1
      var queuedHolder = 0
      for pid in childrenOf(fixture.hook.process.processID):
        if pid notin before: queuedHolder = pid
      require queuedHolder > 0
      # The process holding B's request: the watcher's child.
      var leaseHolder = queuedHolder
      for _ in 0 ..< 20:
        let kids = childrenOf(queuedHolder)
        if kids.len == 1:
          leaseHolder = kids[0]
          break
        sleep(50)
      require leaseHolder != queuedHolder
      require kill(Pid(leaseHolder), SIGSTOP) == 0
      # The hook stops being asked; it ends its queued holder on the way out.
      fixture.send(wireString("try") & wireU64(1) & wireString("s") &
        wireString(b) & wireU64(1'u64 shl 40))
      var elapsed = 0
      check fixture.nextReply(elapsed) == "decline-permanently"
      check fixture.hook.process.waitForExit(5000) == 0
      check fixture.queuedBecomesZero()
      fixture.dropLock(aFd)
      check fixture.grantedBecomes(0)
      check noHoldersLeft(fixture.holders)

    when defined(linux):
      proc setDumpable(on: bool) =
        ## This process is the worker. Not dumpable, its /proc/<pid>/fd and
        ## fdinfo belong to root, and the watcher -- this user's, in an
        ## unprivileged test -- cannot read them: the probe cannot tell.
        proc prctlCall(option: cint; arg2: culong): cint {.
          varargs, importc: "prctl", header: "<sys/prctl.h>".}
        doAssert prctlCall(cint(4), culong(if on: 1 else: 0)) == 0

      proc claimOne(fixture: var Fixture; tag: string): cint =
        let (drv, lock) = fixture.writeDrv(tag)
        result = fixture.takeLock(lock)
        var answer = ""
        for _ in 0 ..< 10:
          answer = fixture.ask(drv, willing = true)
          if answer != "postpone": break
          sleep(200)
        fixture.noteUnless(answer == "decline", "claimOne(" & tag &
          "): answered '" & answer & "', not 'decline'")
        let granted = fixture.granted()
        fixture.noteUnless(granted == 2000, "claimOne(" & tag & "): " &
          $granted & " granted, not 2000")

      test "a_holder_that_cannot_see_the_locks_warns_then_gives_the_lease_back":
        var fixture: Fixture
        defer:
          setDumpable(true)
          fixture.finish()
        fixture.startDaemon(cpus = 2)
        fixture.startHook(unknownBoundMillis = 2000)
        fixture.send(preamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        discard fixture.claimOne("u")
        # The build goes on (its lock stays held), but its locks can no
        # longer be seen: the client is told, through the hook's next try.
        setDumpable(false)
        sleep(800)
        let (other, _) = fixture.writeDrv("v")
        check fixture.ask(other, willing = false) == "postpone"
        check fixture.granted() == 2000
        var warned = false
        for line in fixture.hook.transcript:
          if "cannot see the build's locks" in line: warned = true
        check warned
        # After the bound (2 s here, 30 s in production) the lease goes back
        # although the lock is still held, with a second warning.
        check fixture.grantedBecomes(0)
        check fixture.ask(other, willing = false) == "postpone"
        var gaveBack = false
        for line in fixture.hook.transcript:
          if "given back" in line and "unadmitted" in line: gaveBack = true
        check gaveBack
        setDumpable(true)
        check noHoldersLeft(fixture.holders)

      test "a_holder_whose_hook_is_gone_still_gives_the_lease_back":
        # The worker kills the hook at the end of its build operation; a
        # claimed holder's warnings then go to a pipe nobody reads. It must
        # survive that write (SIGPIPE ignored) to give its lease back: a
        # holder killed by SIGPIPE leaves its lease to the supervisor-lost
        # policy, held until the worker (this test) exits.
        var fixture: Fixture
        defer:
          setDumpable(true)
          fixture.finish()
        fixture.startDaemon(cpus = 2)
        fixture.startHook(unknownBoundMillis = 2000)
        fixture.send(preamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        discard fixture.claimOne("w")
        fixture.hook.process.kill()
        discard fixture.hook.process.waitForExit(5000)
        setDumpable(false)
        check fixture.grantedBecomes(0)
        setDumpable(true)
        check noHoldersLeft(fixture.holders)

    template lateClaims(delayMillis, tries: int; killDelay = 0) =
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(claimDelayMillis = delayMillis,
        killDelayMillis = killDelay)
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (drv, lock) = fixture.writeDrv("l")
      discard fixture.takeLock(lock)
      # Every holder confirms `delayMillis` late, past `ClaimConfirmMillis`:
      # every try is postponed, and the hook kills each late holder.
      var answers: seq[string] = @[]
      for _ in 0 ..< tries:
        answers.add(fixture.ask(drv, willing = true))
        sleep(300)
      check "decline" notin answers
      check "postpone" in answers
      # The client is told that the test-only delay is set.
      var warned = false
      var killWarned = false
      var late = 0
      for line in fixture.hook.transcript:
        if "RUNQUOTA_NIX_HOOK_TEST_CLAIM_DELAY_MILLIS" in line: warned = true
        if "RUNQUOTA_NIX_HOOK_TEST_KILL_DELAY_MILLIS" in line:
          killWarned = true
        if "confirmation late, postponed" in line: inc late
      check warned
      # The kill delay is the point of the case that sets it: the hook
      # says it applied it (a misspelt or ignored knob would otherwise
      # leave a test of nothing).
      check killWarned == (killDelay > 0)
      # Positive control: the hook did claim, more than once, and each time
      # gave up on a holder that was still there and killed it (a hook that
      # never claimed would pass every check below).
      checkpoint("late confirmations: " & $late)
      check late >= 2
      # No killed holder's lease was ever tied to the worker: none is
      # starting, running or supervisor-lost, and once the hook has stopped
      # asking, none is left at all.
      check fixture.claimedLeases().len == 0
      fixture.hook.process.inputStream.close()
      discard fixture.hook.process.waitForExit(5000)
      check fixture.grantedBecomes(0)
      check fixture.queuedBecomesZero()
      let left = fixture.claimedLeases()
      checkpoint("leases left: " & $left)
      check left.len == 0

    test "a_late_claim_confirmation_leaves_no_lease":
      lateClaims(600, 6)

    test "a_very_late_claim_confirmation_leaves_no_lease":
      # The review's case: holders 3 s late, 14 tries.
      lateClaims(3000, 14)

    test "a_late_holder_killed_after_it_confirmed_leaves_no_lease":
      # The second review's case: the hook kills a late holder 900 ms
      # after giving up on it (250 ms), by when the holder has confirmed
      # (600 ms; 550 ms of margin for a loaded host, while the try is
      # still answered within `ReplyBoundMillis`) and its watcher has long
      # seen the lock held. The hook never told the watcher `confirmed`, so the
      # lease was never marked.
      lateClaims(600, 6, killDelay = 900)

    when defined(linux):
      test "a_lease_is_marked_the_builds_only_once_its_lock_is_seen":
        # The worker (this test) cannot be looked at (not dumpable), so the
        # watcher's probes cannot tell: the lease, claimed and confirmed,
        # stays granted -- not tied to the worker -- until a probe sees the
        # worker hold the build's lock.
        var fixture: Fixture
        defer:
          setDumpable(true)
          fixture.finish()
        fixture.startDaemon(cpus = 2)
        fixture.startHook()
        fixture.send(preamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (drv, lock) = fixture.writeDrv("h")
        setDumpable(false)
        var answer = ""
        for _ in 0 ..< 10:
          answer = fixture.ask(drv, willing = true)
          if answer != "postpone": break
          sleep(200)
        check answer == "decline"
        sleep(500)
        check fixture.granted() == 2000
        check fixture.claimedLeases().len == 0
        # The worker takes the lock and can be looked at again: the lease
        # becomes the build's.
        let fd = fixture.takeLock(lock)
        setDumpable(true)
        var marked: seq[string] = @[]
        for _ in 0 ..< 30:
          marked = fixture.claimedLeases()
          if marked.len > 0: break
          sleep(100)
        check marked.len == 1 and marked[0].endsWith(" running")
        fixture.dropLock(fd)
        check fixture.grantedBecomes(0)

    when defined(linux):
      proc crashAndRestartDaemon(fixture: var Fixture) =
        ## SIGKILL the private daemon -- a crash, no orderly shutdown -- and
        ## start another on the same endpoint. The dead daemon's socket file
        ## is moved aside (a new daemon refuses a name that is taken); its
        ## lease file is left exactly as the dead one left it.
        discard kill(Pid(fixture.rqDaemon.processID), SIGKILL)
        discard fixture.rqDaemon.waitForExit(10_000)
        fixture.rqDaemon.close()
        fixture.rqStarted = false
        if fileExists(fixture.rqSocket) or symlinkExists(fixture.rqSocket) or
            isSocket(fixture.rqSocket):
          moveFile(fixture.rqSocket, fixture.root / "stale.sock")
        fixture.rqDaemon = startProcess(daemonPath(),
          env = privateEnv(fixture.rqSocket),
          args = daemonArgs(fixture.root, fixture.rqSocket,
            ["--cpu-milli", "2000",
             "--memory-bytes", $(64'u64 * 1024 * 1024 * 1024)]),
          options = {poStdErrToStdOut})
        fixture.rqStarted = true
        prerequisite awaitSocket(fixture.rqDaemon, fixture.rqSocket),
          startupContext(fixture.rqDaemon, "the restarted runquotad did not bind")

      proc rechargedHolder(fixture: Fixture): int =
        ## The pid the restarted daemon charges a recharged lease for, or 0.
        let (code, text) = cli(privateEnv(fixture.rqSocket),
          ["leases", "--json"])
        prerequisite code == 0, "runquota leases failed: " & text
        for lease in parseJson(text)["leases"]:
          if lease["recharged"].getBool():
            return lease["child_process_id"].getInt()

      proc wholeBudgetRequest(fixture: Fixture): Process =
        var env = privateEnv(fixture.rqSocket)
        env.del("RUNQUOTA_PARENT_LEASE")
        startProcess(cliPath(), env = env, args = ["acquire", "--cpu",
          "2000", "--mem", "1GiB", "--label", "after-restart", "--", "true"],
          options = {poStdErrToStdOut})

      proc claimedButNotMarked(fixture: var Fixture) =
        ## A build claimed and confirmed whose lease is not yet the build's:
        ## the worker (this test) cannot be looked at, so no probe sees it
        ## hold the lock (as in the case above).
        fixture.startDaemon(cpus = 2)
        fixture.startHook()
        fixture.send(preamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (drv, _) = fixture.writeDrv("r")
        setDumpable(false)
        var answer = ""
        for _ in 0 ..< 10:
          answer = fixture.ask(drv, willing = true)
          if answer != "postpone": break
          sleep(200)
        prerequisite answer == "decline", "the build was not claimed: " &
          answer
        sleep(500)
        prerequisite fixture.granted() == 2000 and
          fixture.claimedLeases().len == 0,
          "the lease was not granted-and-unmarked"

      test "a_daemon_lost_between_the_claim_and_the_mark_leaves_the_holder_charged":
        # The holder asked for its own identity to be recorded from the grant
        # on (`withRequesterRecord`). The daemon is killed after the claim
        # and before the lease is marked as the build's; the next daemon on
        # the endpoint charges the lease for as long as the holder lives,
        # and grants once it is gone.
        var fixture: Fixture
        var holder = 0
        defer:
          setDumpable(true)
          if holder > 0: discard kill(Pid(holder), SIGKILL)
          fixture.finish()
        fixture.claimedButNotMarked()
        fixture.crashAndRestartDaemon()
        holder = fixture.rechargedHolder()
        check holder > 0 and kill(Pid(holder), 0) == 0
        let request = fixture.wholeBudgetRequest()
        defer:
          if request.running: request.kill()
          request.close()
        sleep(3000)
        check request.running
        discard kill(Pid(holder), SIGKILL)
        discard request.waitForExit(30_000)
        check not request.running
        check request.peekExitCode() == 0

      test "control: a holder gone before the restart leaves nothing charged":
        var fixture: Fixture
        defer:
          setDumpable(true)
          fixture.finish()
        fixture.claimedButNotMarked()
        # The hook (and with it its watcher and holder) goes first.
        if fixture.hook.process.running:
          fixture.hook.process.kill()
          discard fixture.hook.process.waitForExit(10_000)
        for _ in 0 ..< 100:
          if fixture.granted() == 0 or fixture.claimedLeases().len > 0: break
          sleep(100)
        fixture.crashAndRestartDaemon()
        let request = fixture.wholeBudgetRequest()
        defer:
          if request.running: request.kill()
          request.close()
        discard request.waitForExit(30_000)
        check not request.running
        check request.peekExitCode() == 0

    test "a_stopped_runquotad_does_not_hold_up_a_claim":
      # A holder confirms its claim before it says anything to runquotad, so
      # a daemon that does not answer (stopped here, SIGSTOP to the daemon
      # this test started) cannot make the confirmation late and postpone
      # the build.
      var fixture: Fixture
      var stopped = false
      defer:
        if stopped: discard kill(Pid(fixture.rqDaemon.processID), SIGCONT)
        fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook()
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      # A takes the budget; B's holder queues behind it.
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(a, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      let (b, lockOfB) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      # A ends; B's holder is granted, and the hook reads that without
      # claiming (the worker has no slot: willing = false). Waited for in
      # the hook's own words, not the daemon's: the daemon grants before
      # the holder passes the grant on, and a daemon stopped in between
      # would leave the hook nothing to claim.
      fixture.dropLock(aFd)
      fixture.requireHookGrant(b)
      check fixture.granted() == 2000 and fixture.queued() == 0
      # The daemon stops answering; the claim must still be confirmed.
      require kill(Pid(fixture.rqDaemon.processID), SIGSTOP) == 0
      stopped = true
      let bFd = fixture.takeLock(lockOfB)
      fixture.checkClaimed(b)
      discard kill(Pid(fixture.rqDaemon.processID), SIGCONT)
      stopped = false
      fixture.dropLock(bFd)
      check fixture.grantedBecomes(0)

    test "a_hook_with_a_bad_test_knob_still_admits":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(unknownBoundText = "two seconds")
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (drv, lock) = fixture.writeDrv("k")
      let fd = fixture.takeLock(lock)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(drv, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == 2000
      fixture.dropLock(fd)
      check fixture.grantedBecomes(0)

    test "a_holder_releases_within_its_probes_of_the_lock_going_free":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook()
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (drv, lock) = fixture.writeDrv("r")
      let fd = fixture.takeLock(lock)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(drv, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == 2000
      # The holder: the hook's one child (the watcher, which
      # exits once its lease holder has given the lease back).
      let holders = childrenOf(fixture.hook.process.processID)
      check holders.len == 1
      let holder = if holders.len > 0: holders[0] else: 0
      # The build runs a while: the lease stays while the lock is held.
      sleep(1000)
      check fixture.granted() == 2000
      check processLive(holder)
      # The build ends (the worker lets go of the lock).
      let freed = getMonoTime()
      fixture.dropLock(fd)
      var holderMillis = -1
      while int((getMonoTime() - freed).inMilliseconds) < 10_000:
        if not processLive(holder):
          holderMillis = int((getMonoTime() - freed).inMilliseconds)
          break
        sleep(5)
      echo "holder ended ", holderMillis, " ms after its build"
      check holderMillis >= 0 and holderMillis <= ReleaseBoundMillis
      # And the daemon shows the lease gone: loosely, since every status
      # query starts the CLI.
      var gone = -1
      while int((getMonoTime() - freed).inMilliseconds) < 10_000:
        let asked = getMonoTime()
        if fixture.granted() == 0:
          gone = int((asked - freed).inMilliseconds)
          break
        sleep(10)
      echo "lease ended ", gone, " ms after its build"
      check gone >= 0
      check gone <= ReleaseBoundMillis
      # PRECISELY, from the holder's own account, which the hook passes to
      # the client's talkative log once the holder has exited: it gave the
      # lease back once, after exactly the spec's three free probes
      # (`SpecFreeProbes`, a literal: a holder built with more probes is
      # what this must catch), within `HolderDecisionBoundMillis` of the
      # first of them -- no daemon or observer latency in that figure.
      fixture.hook.process.inputStream.close()
      check fixture.hook.process.waitForExit(5000) == 0
      var elapsed = 0
      discard fixture.nextReply(elapsed) # drain what is left
      var reports: seq[string] = @[]
      for line in fixture.hook.transcript:
        let at = line.find("a lease was given back (")
        if at >= 0:
          reports.add(line[at + "a lease was given back (".len ..
            line.find(')', at) - 1])
      echo "holder reports: ", reports
      check reports.len == 1
      if reports.len == 1:
        let fields = reports[0].splitWhitespace()
        check fields.len == 3 and fields[0] == "free"
        if fields.len == 3:
          check fields[1] == $SpecFreeProbes
          check parseInt(fields[2]) <= HolderDecisionBoundMillis
      check noHoldersLeft(fixture.holders)

  # -------------------------------------------------------------------------
  # The remote-builder chain, with the fake remote builder above.
  # -------------------------------------------------------------------------

  const
    LocalSystem = "x86_64-linux"
      ## The preamble's `system`, a string: the host's own does not matter,
      ## the hook judges the platform the worker sends against it.
    ForeignSystem = "rq-foreign-system"

  proc remotePreamble(store: string; cores, maxJobs: int;
                      builders = "ssh-ng://rq-fake " & ForeignSystem): string =
    ## `preamble` plus what decides where a derivation is built. The
    ## settings are in the worker's order (sorted by name, as
    ## `globalConfig.getSettings` fills a `std::map`).
    wireU64(1) & wireString("access-tokens") & wireString(SettingSecret) &
      wireU64(1) & wireString("builders") & wireString(builders) &
      wireU64(1) & wireString("build-poll-interval") & wireString("1") &
      wireU64(1) & wireString("cores") & wireString($cores) &
      wireU64(1) & wireString("experimental-features") &
      wireString("nix-command") &
      wireU64(1) & wireString("extra-big") &
      wireString(repeat('z', 2 * 1024 * 1024)) &
      wireU64(1) & wireString("extra-platforms") & wireString("i686-linux") &
      wireU64(1) & wireString("max-jobs") & wireString($maxJobs) &
      wireU64(1) & wireString("netrc-file") &
      wireString("/run/secrets/" & EnvSecret) &
      wireU64(1) & wireString("store") & wireString(store) &
      wireU64(1) & wireString("system") & wireString(LocalSystem) &
      wireU64(1) & wireString("system-features") &
      wireString("benchmark big-parallel") &
      wireU64(0)

  proc fakeEnv(fixture: Fixture; actions: string):
      seq[(string, string)] =
    ## The fake's log and plan, and the hooks' temporary directory: the
    ## fixture's own, so the handoff directory under it is this case's and
    ## nothing left on the host (another run's directory) changes it.
    @[(FakeLogVar, fixture.root / "remote.log"), (FakeActionsVar, actions),
      ("TMPDIR", fixture.root)]

  proc remoteLog(fixture: Fixture): seq[string] =
    if fileExists(fixture.root / "remote.log"):
      for line in lines(fixture.root / "remote.log"): result.add(line)

  proc remoteStarts(fixture: Fixture): seq[string] =
    for line in fixture.remoteLog():
      if line.startsWith("start "): result.add(line)

  proc remoteTries(fixture: Fixture): seq[string] =
    for line in fixture.remoteLog():
      if line.startsWith("try "): result.add(line)

  proc field(line, name: string): string =
    for part in line.splitWhitespace():
      if part.startsWith(name & "="): return part[name.len + 1 .. ^1]
    ""

  proc nextLine(fixture: var Fixture): string =
    ## The hook's next line of any kind ("" at the end or after the wait
    ## `waitHookLine` allows).
    var elapsed = 0
    var notYetAt = 0
    fixture.waitHookLine(replyOnly = false, elapsed, notYetAt)

  proc drainToEnd(fixture: var Fixture) =
    ## Everything the hook writes until it closes its output.
    while fixture.nextLine().len > 0 or fixture.hook.buffer.len > 0:
      discard

  proc leaseLabels(fixture: Fixture): seq[string] =
    let (code, text) = cli(privateEnv(fixture.rqSocket), ["leases", "--json"])
    prerequisite code == 0, "runquota leases failed: " & text
    for lease in parseJson(text)["leases"]:
      result.add(lease["label"].getStr())

  proc leaseLocal(fixture: var Fixture; drv: string): string =
    ## Asks until a local derivation is admitted (or not).
    for _ in 0 ..< 10:
      result = fixture.ask(drv, willing = true)
      if result != "postpone": return
      sleep(200)

  proc settle(fixture: var Fixture; drv: string; platform = LocalSystem;
              features: openArray[string] = []): string =
    ## Asks until the hook stops postponing: a derivation answered by the
    ## local path takes a lease first (`decide`).
    for _ in 0 ..< 10:
      result = fixture.ask(drv, willing = true, platform, features)
      if result != "postpone": return
      sleep(200)

  suite "the remote-builder chain":
    test "a_foreign_derivation_is_built_by_the_remote_builder_without_a_lease":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("accept"),
        builderLog = fixture.root / "builder.log")
      # Read now: once the hook has exited it has no process group.
      let hookGroup = getpgid(Pid(fixture.hook.process.processID))
      let store = "local?real=" & fixture.root / "store"
      let sent = remotePreamble(store, cores = 2, maxJobs = 4)
      fixture.send(sent)
      # A local derivation takes the whole budget and is claimed; a second
      # one queues behind it. Both are this hook's holders when the remote
      # builder starts.
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      check fixture.leaseLocal(a) == "decline"
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.queued() == 1
      check fixture.remoteStarts().len == 0 # nothing asked it yet
      # A derivation for a platform this host does not build: relayed with
      # its features, and accepted by the remote builder.
      let (f, _) = fixture.writeDrv("f")
      check fixture.ask(f, willing = true, platform = ForeignSystem,
        features = ["big-parallel", "rq-f2"]) == "accept"
      check fixture.nextLine() == FakeMachine
      # The remote builder's structured message came before the reply.
      check fixture.transcriptHas("rq-fake-remote: connecting for " & f)
      # It took no lease. The queued holder is kept while the remote build
      # runs, offered to the worker's next hook (the holder handoff); the
      # claimed one holds on.
      sleep(300)
      check fixture.queued() == 1
      check fixture.granted() == 2000
      for label in fixture.leaseLabels():
        check "-f.drv" notin label
      # The rest of the conversation: the input paths and wanted outputs,
      # then the worker's end closes; the hook relays the builder's last
      # message and exits with its status.
      fixture.send(wireStrings(["/nix/store/" & repeat('i', 32) & "-in"]) &
        wireStrings(["out"]))
      fixture.hook.process.inputStream.close()
      fixture.drainToEnd()
      check fixture.hook.process.waitForExit(5000) == 0
      check fixture.transcriptHas("rq-fake-remote: built " & f)
      # No next hook came before the remote build ended: the queued holder
      # was ended with it (its derivation would queue again).
      check fixture.queuedBecomesZero()
      check readFile(fixture.root / "builder.log") ==
        "rq-fake-builder-output " & f & "\n"
      # What the remote builder received: the whole preamble, byte for
      # byte (credentials included: it is the program Nix would have given
      # them to), the try as the worker sent it, and the conversation.
      check readFile(fixture.root / "remote.log.preamble.0") == sent
      let starts = fixture.remoteStarts()
      check starts.len == 1
      if starts.len == 1:
        let start = starts[0]
        # The program is the worker's own executable (this test stands in
        # for the worker), with the verbosity the worker gave the hook.
        check sameFile(start.field("argv0"), getAppFilename())
        check start.field("verbosity") == "0"
        check start.field("ppid") == $fixture.hook.process.processID
        check start.field("pgrp") == $hookGroup
        # Standard streams and the builder pipe, nothing else: not the
        # holders' pipes, which the hook had open when it started it.
        check start.field("fds") == "0,1,2,4,5"
      check fixture.remoteTries() ==
        @["try 1 " & ForeignSystem & " " & f & " big-parallel,rq-f2"]
      check ("accepted inputs=/nix/store/" & repeat('i', 32) &
        "-in outputs=out") in fixture.remoteLog()
      check "stdin closed after 0 more bytes" in fixture.remoteLog()
      # The local build lets go as usual.
      fixture.dropLock(aFd)
      check fixture.grantedBecomes(0)
      check noHoldersLeft(fixture.holders)

    test "nix_bin_dir_names_the_remote_builder_when_set":
      # Nix's own default hook is `$NIX_BIN_DIR/nix` when the daemon's
      # environment sets it (`getNixBin`).
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      createDir(fixture.root / "bin")
      createSymlink(getAppFilename(), fixture.root / "bin" / "nix")
      fixture.startHook(extraEnv = fixture.fakeEnv("decline") &
        @[("NIX_BIN_DIR", fixture.root / "bin")])
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (f, _) = fixture.writeDrv("f")
      check fixture.settle(f, platform = ForeignSystem) == "decline"
      let starts = fixture.remoteStarts()
      check starts.len == 1
      if starts.len == 1:
        check starts[0].field("argv0") == fixture.root / "bin" / "nix"

    test "a_local_derivation_takes_a_lease_and_the_remote_builder_is_not_started":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("accept"))
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      # Local by the platform (`system`, and `extra-platforms`), with
      # features the local store has: leased, never relayed.
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      check fixture.leaseLocal(a) == "decline"
      check fixture.granted() == 2000
      fixture.dropLock(aFd)
      check fixture.grantedBecomes(0)
      let (c, lockOfC) = fixture.writeDrv("c")
      let cFd = fixture.takeLock(lockOfC)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(c, willing = true, platform = "i686-linux",
          features = ["benchmark"])
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == 2000
      fixture.dropLock(cFd)
      check fixture.grantedBecomes(0)
      fixture.hook.process.inputStream.close()
      check fixture.hook.process.waitForExit(5000) == 0
      check fixture.remoteLog().len == 0

    test "without_machines_a_foreign_derivation_takes_the_local_path_and_nothing_starts":
      # `builders` empty, Nix's default `@<conf>/machines` naming a file
      # that does not exist, and one that holds only comments and blank
      # entries: `nix __build-remote` would find no machine and answer
      # `# decline-permanently` (`expandBuilderLines`, `machines.empty()`),
      # so none is started. The derivation takes the local path: a lease,
      # then `# decline` (the worker reports that it cannot build it).
      for builders in ["", "@" & "MISSING", "@" & "EMPTY"]:
        var fixture: Fixture
        defer: fixture.finish()
        fixture.startDaemon(cpus = 8)
        writeFile(fixture.root / "empty-machines",
          "# no machines\n\n ; \n# ssh-ng://commented-out x86_64-linux\n")
        let named = builders.replace("MISSING",
          fixture.root / "conf" / "machines").replace("EMPTY",
          fixture.root / "empty-machines")
        fixture.startHook(extraEnv = fixture.fakeEnv("accept"))
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4, builders = named))
        let (f, lockOfF) = fixture.writeDrv("f")
        let fFd = fixture.takeLock(lockOfF)
        check fixture.settle(f, platform = ForeignSystem) == "decline"
        check fixture.granted() == 2000
        fixture.dropLock(fFd)
        check fixture.grantedBecomes(0)
        # A missing feature makes it foreign too; still nothing to relay to.
        check fixture.settle(f, features = ["rq-remote-only"]) == "decline"
        check fixture.remoteLog().len == 0
        if fixture.remoteLog().len != 0: checkpoint("builders = " & named)

    test "the_remote_builders_answers_are_relayed_but_decline_permanently_is_not":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 8)
      fixture.startHook(extraEnv = fixture.fakeEnv(
        "postpone,plain-decline,decline-permanently"))
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (f, _) = fixture.writeDrv("f")
      # Foreign by a feature the local store lacks.
      check fixture.ask(f, willing = true, features = ["rq-remote-only"]) ==
        "postpone"
      check fixture.transcriptHas("rq-fake-remote: postpone " & f)
      check fixture.settle(f, features = ["rq-remote-only"]) == "decline"
      check ("rq-fake-remote plain line for " & f) in fixture.hook.transcript
      # Not passed on: the worker would stop asking the hook, and local
      # builds would run without leases.
      check fixture.settle(f, features = ["rq-remote-only"]) == "decline"
      # And the rest of the build operation asks no remote builder ...
      check fixture.settle(f, platform = ForeignSystem) == "decline"
      check fixture.remoteTries().len == 3
      check fixture.remoteStarts().len == 1
      # ... while a local derivation still takes a lease.
      check fixture.grantedBecomes(0)
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      check fixture.leaseLocal(a) == "decline"
      check fixture.granted() == 2000
      fixture.dropLock(aFd)
      check fixture.grantedBecomes(0)

    test "a_remote_builder_that_dies_or_misbehaves_is_declined_and_replaced":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 8)
      fixture.startHook(extraEnv = fixture.fakeEnv(
        "die;bad;decline-exit;decline"))
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (f, _) = fixture.writeDrv("f")
      # Dies after reading the try: declined (Nix would fail the build),
      # with a warning naming its exit.
      check fixture.settle(f, platform = ForeignSystem) == "decline"
      check fixture.transcriptHas("exited with status 7")
      # The next one answers something that is not a reply and would hang:
      # killed at once, declined, warned about.
      check fixture.settle(f, platform = ForeignSystem) == "decline"
      check fixture.transcriptHas("not a build-hook reply")
      # A third answers and exits while idle; the next try finds it gone
      # and starts a fourth, which answers it: no warning for that one.
      check fixture.settle(f, platform = ForeignSystem) == "decline"
      sleep(500)
      let warnings = fixture.hook.transcript.len
      check fixture.settle(f, platform = ForeignSystem) == "decline"
      check fixture.remoteStarts().len == 4
      check fixture.remoteTries().len == 4
      var warnedAgain = false
      for line in fixture.hook.transcript[warnings .. ^1]:
        if "remote builder" in line and "status" in line: warnedAgain = true
      check not warnedAgain
      # The killed one is gone, not left behind.
      check "exiting idle" in fixture.remoteLog()
      fixture.hook.process.inputStream.close()
      check fixture.hook.process.waitForExit(5000) == 0
      check childrenGone(fixture.hook.process.processID)

    test "a_failed_remote_build_fails_the_hook_with_its_status":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("accept-fail"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (f, _) = fixture.writeDrv("f")
      check fixture.ask(f, willing = true, platform = ForeignSystem) ==
        "accept"
      check fixture.nextLine() == FakeMachine
      fixture.send(wireStrings([]) & wireStrings(["out"]))
      fixture.hook.process.inputStream.close()
      fixture.drainToEnd()
      # The worker reads the hook's status as the remote build's.
      check fixture.hook.process.waitForExit(5000) == 3

  # -------------------------------------------------------------------------
  # Review round 1 (2026-11-29): the local fallback, signals, bounds, the
  # program, and the hook's own exit.
  # -------------------------------------------------------------------------

  const
    SignalProbeSource = """
/* A non-Nim program, so that what it reports is what it inherited (a Nim
   program resets SIGPIPE itself at start). Two modes:
     launch PROGRAM ARGS...  ignore SIGTERM, block SIGHUP and SIGINT, exec;
     __build-remote V        report, into $RQTEST_PROBE_LOG, whether SIGPIPE,
                             SIGTERM, SIGINT and SIGHUP are ignored or
                             blocked, then exit 3 without a reply. */
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
  if (argc >= 3 && strcmp(argv[1], "launch") == 0) {
    signal(SIGTERM, SIG_IGN);
    sigset_t set; sigemptyset(&set);
    sigaddset(&set, SIGHUP); sigaddset(&set, SIGINT);
    sigprocmask(SIG_BLOCK, &set, NULL);
    execv(argv[2], argv + 2);
    return 127;
  }
  int sigs[4] = {SIGPIPE, SIGTERM, SIGINT, SIGHUP};
  const char *names[4] = {"PIPE", "TERM", "INT", "HUP"};
  sigset_t mask; sigprocmask(SIG_BLOCK, NULL, &mask);
  FILE *log = fopen(getenv("RQTEST_PROBE_LOG"), "w");
  if (!log) return 4;
  for (int i = 0; i < 4; i++) {
    struct sigaction old; sigaction(sigs[i], NULL, &old);
    fprintf(log, "%s ignored=%d blocked=%d\n", names[i],
      old.sa_handler == SIG_IGN, sigismember(&mask, sigs[i]));
  }
  fclose(log);
  return 3;
}
"""

  proc rawWait(pid: int; millis: int; status: var cint): bool =
    ## Waits for this test's child `pid` without Nim's `Process`, so that
    ## a death by a signal can be told from an exit code; false when it is
    ## still running after `millis`.
    let deadline = getMonoTime() + initDuration(milliseconds = millis)
    while getMonoTime() < deadline:
      if waitpid(Pid(pid), status, WNOHANG) == Pid(pid): return true
      sleep(20)
    false

  proc acceptForeign(fixture: var Fixture): string =
    ## A foreign derivation relayed and accepted; its path.
    let (f, _) = fixture.writeDrv("f")
    let answer = fixture.ask(f, willing = true, platform = ForeignSystem)
    fixture.noteUnless(answer == "accept", "acceptForeign: answered '" &
      answer & "', not 'accept'")
    let machine = fixture.nextLine()
    fixture.noteUnless(machine == FakeMachine, "acceptForeign: the machine " &
      "line was '" & machine & "', not '" & FakeMachine & "'")
    f

  suite "the remote-builder chain, review round 1":
    test "a_relayed_derivation_the_child_does_not_take_is_leased_locally":
      # The hook and the worker can disagree about what is local (the
      # worker's store features are fixed when it opens its store, so a
      # trusted `--option system-features` makes them differ). So nothing
      # the child declines, or fails to answer, reaches the worker as a
      # `# decline` without a lease: it takes the local path (`decide`).
      for plan in ["decline", "decline-permanently", "die", "bad"]:
        var fixture: Fixture
        defer: fixture.finish()
        fixture.startDaemon(cpus = 8)
        fixture.startHook(extraEnv = fixture.fakeEnv(plan))
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (f, lockOfF) = fixture.writeDrv("f")
        let fFd = fixture.takeLock(lockOfF)
        check fixture.settle(f, platform = ForeignSystem) == "decline"
        check fixture.granted() == 2000
        check fixture.remoteTries().len >= 1
        if fixture.granted() != 2000: checkpoint("plan " & plan)
        fixture.dropLock(fFd)
        check fixture.grantedBecomes(0)

    test "a_line_over_the_bound_is_misbehaviour":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 8)
      fixture.startHook(extraEnv = fixture.fakeEnv("longline"))
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (f, lockOfF) = fixture.writeDrv("f")
      let fFd = fixture.takeLock(lockOfF)
      let started = getMonoTime()
      check fixture.settle(f, platform = ForeignSystem) == "decline"
      # Not after the child's 30 s sleep: at the bound.
      check (getMonoTime() - started).inMilliseconds < 10_000
      check fixture.transcriptHas("longer than " & $RemoteLineLimit)
      check fixture.granted() == 2000
      fixture.dropLock(fFd)

    test "a_child_killed_after_accept_kills_the_hook_with_the_same_signal":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("accept-killed"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      discard fixture.acceptForeign()
      fixture.send(wireStrings([]) & wireStrings(["out"]))
      fixture.hook.process.inputStream.close()
      var status: cint
      check rawWait(fixture.hook.process.processID, 10_000, status)
      # The worker sees the build killed, as it would see its own hook.
      check WIFSIGNALED(status)
      if WIFSIGNALED(status): check WTERMSIG(status) == SIGKILL
      else: checkpoint("the hook " & (if WIFEXITED(status): "exited " &
        $WEXITSTATUS(status) else: "ended " & $status))

    test "a_child_that_closes_its_output_but_lingers_is_not_waited_for":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("accept-linger"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      discard fixture.acceptForeign()
      fixture.send(wireStrings([]) & wireStrings(["out"]))
      fixture.hook.process.inputStream.close()
      var status: cint
      # A bounded wait (as Nix's `Pid::kill` bounds its own), then a kill:
      # well under the child's 30 s.
      check rawWait(fixture.hook.process.processID, 5_000, status)
      check "lingering" in fixture.remoteLog()
      check "lingered to the end" notin fixture.remoteLog()

    test "no_program_and_an_exec_failure_take_the_local_path":
      for broken in ["missing", "not-a-program"]:
        var fixture: Fixture
        defer: fixture.finish()
        fixture.startDaemon(cpus = 8)
        createDir(fixture.root / "bin")
        if broken == "not-a-program":
          # Executable, but no `#!` and not a binary: `execve` fails
          # (ENOEXEC).
          writeFile(fixture.root / "bin" / "nix", "not a program\n")
          setFilePermissions(fixture.root / "bin" / "nix",
            {fpUserRead, fpUserExec})
        fixture.startHook(extraEnv = fixture.fakeEnv("accept") &
          @[("NIX_BIN_DIR", fixture.root / "bin")])
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (f, lockOfF) = fixture.writeDrv("f")
        let fFd = fixture.takeLock(lockOfF)
        check fixture.settle(f, platform = ForeignSystem) == "decline"
        check fixture.granted() == 2000
        check fixture.transcriptHas(if broken == "missing": "no `nix`"
                                    else: "cannot run")
        fixture.dropLock(fFd)
        check fixture.grantedBecomes(0)
        # Reported once; the next foreign derivation takes the local path
        # without another attempt.
        let warnings = fixture.hook.transcript.len
        let (g, _) = fixture.writeDrv("g")
        check fixture.settle(g, platform = ForeignSystem) == "decline"
        for line in fixture.hook.transcript[warnings .. ^1]:
          check "no `nix`" notin line and "cannot run" notin line
        check fixture.remoteLog().len == 0

    test "an_oversize_preamble_starts_no_child_and_takes_the_local_path":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 8)
      fixture.startHook(extraEnv = fixture.fakeEnv("accept"))
      # The usual preamble plus one setting that takes it over the bound.
      var big = remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4)
      big.setLen(big.len - 8) # the terminating 0
      big.add(wireU64(1) & wireString("zz-oversize") &
        wireString(repeat('o', PreambleLimit)) & wireU64(0))
      fixture.send(big)
      let (f, lockOfF) = fixture.writeDrv("f")
      let fFd = fixture.takeLock(lockOfF)
      check fixture.settle(f, platform = ForeignSystem) == "decline"
      check fixture.transcriptHas("larger than " & $PreambleLimit)
      check fixture.granted() == 2000
      check fixture.remoteLog().len == 0
      fixture.dropLock(fFd)

    test "the_childs_signals_are_reset_as_nix_resets_its_hooks":
      # The hook is started with SIGTERM ignored and SIGHUP and SIGINT
      # blocked (by the probe in `launch` mode), and SIGPIPE ignored by the
      # Nim runtime; the child, the same probe, must find none of that.
      let cc = findExe("cc")
      prerequisite cc.len > 0, "cc is not on PATH (a prerequisite)"
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 8)
      writeFile(fixture.root / "probe.c", SignalProbeSource)
      let (built, code) = execCmdEx(quoteShell(cc) & " -o " &
        quoteShell(fixture.root / "probe") & " " &
        quoteShell(fixture.root / "probe.c"))
      prerequisite code == 0, "cannot build the probe: " & built
      createDir(fixture.root / "bin")
      createSymlink(fixture.root / "probe", fixture.root / "bin" / "nix")
      var env = newStringTable(modeCaseSensitive)
      env["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
      env["RUNQUOTA_SOCKET"] = fixture.rqSocket
      env["NIX_BIN_DIR"] = fixture.root / "bin"
      env["RQTEST_PROBE_LOG"] = fixture.root / "probe.log"
      fixture.hookEnv = env
      fixture.hook.process = startProcess(fixture.root / "probe",
        args = ["launch", cliPath(), HookVerb, "0"], env = env,
        options = {poStdErrToStdOut})
      fixture.hook.started = true
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (f, _) = fixture.writeDrv("f")
      discard fixture.settle(f, platform = ForeignSystem)
      prerequisite fileExists(fixture.root / "probe.log"),
        "the probe did not run"
      let report = readFile(fixture.root / "probe.log")
      echo report
      for name in ["PIPE", "TERM", "INT", "HUP"]:
        check (name & " ignored=0 blocked=0") in report

    test "a_worker_gone_before_the_child_starts_is_not_read":
      # The hook names the daemon's executable from its worker, its parent,
      # only while `getppid()` still names it: a worker that has exited
      # (the hook is then a child of init or a subreaper) has no
      # executable to take, and a process that reused its pid is not it.
      # Here the "worker" is a shell that starts the hook and exits; the
      # child must then be `nix` on PATH, not the shell.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 8)
      createDir(fixture.root / "pathbin")
      createSymlink(getAppFilename(), fixture.root / "pathbin" / "nix")
      var env = newStringTable(modeCaseSensitive)
      env["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
      env["RUNQUOTA_SOCKET"] = fixture.rqSocket
      env[FakeLogVar] = fixture.root / "remote.log"
      env[FakeActionsVar] = "decline"
      env["PATH"] = fixture.root / "pathbin" & ":" & getEnv("PATH")
      fixture.hookEnv = env
      # `exec 3<&0`: a background job's standard input would otherwise be
      # /dev/null. The shell sleeps while the hook starts (so the hook's
      # worker is the shell), then exits.
      fixture.hook.process = startProcess("/bin/sh", args = ["-c",
        "exec 3<&0; \"$0\" \"$@\" <&3 & sleep 1; exit 0",
        cliPath(), HookVerb, "0"], env = env, options = {poStdErrToStdOut})
      fixture.hook.started = true
      discard fixture.hook.process.waitForExit(5000)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (f, _) = fixture.writeDrv("f")
      check fixture.settle(f, platform = ForeignSystem) == "decline"
      let starts = fixture.remoteStarts()
      check starts.len == 1
      if starts.len == 1:
        check starts[0].field("argv0") == fixture.root / "pathbin" / "nix"

  suite "the remote-builder chain, review round 2":
    test "a_slow_relay_does_not_cost_a_granted_local_lease":
      # A local derivation's holder is granted while the worker has no free
      # slot; then the worker asks about a foreign one and the remote
      # builder takes 5 s to answer, past the holder's unclaimed time
      # (2 x build-poll-interval + 1 s = 3 s). The hook keeps the grant
      # alive while it waits on the child, so the next try claims it.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("slow-postpone") &
        @[("RQTEST_FAKE_SLOW_MILLIS", "5000")])
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      # a holds the budget, so b's holder queues; a ends and b's holder is
      # granted, unclaimed (its countdown starts).
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      check fixture.settle(a) == "decline"
      let (b, lockOfB) = fixture.writeDrv("b")
      let bFd = fixture.takeLock(lockOfB)
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.queued() == 1
      fixture.dropLock(aFd)
      check fixture.queuedBecomesZero()
      check fixture.granted() == 2000
      # The daemon has granted it; the holder learns of it at its next poll
      # (`HolderGrantPollMillis`, 200 ms) and only then says `granted`.
      # Waiting for the hook to say it read the grant makes the case's
      # precondition explicit (the relay starts with a grant the hook
      # knows of); the keep-alive reads the holder's event itself, so this
      # is not a race the fixed sleep lost.
      fixture.requireHookGrant(b)
      let (f, _) = fixture.writeDrv("f")
      fixture.send(tryRequest(f, true, ForeignSystem))
      var elapsed = 0
      # Twice ReplyBoundMillis is the helper's limit; this reply is slow.
      var answer = ""
      let deadline = getMonoTime() + initDuration(milliseconds = 15_000)
      while answer.len == 0 and getMonoTime() < deadline:
        answer = fixture.nextReply(elapsed)
      check answer == "postpone"
      # The grant is still there, and claimed at once.
      check fixture.granted() == 2000
      fixture.checkClaimed(b)
      check fixture.granted() == 2000
      fixture.dropLock(bFd)
      check fixture.grantedBecomes(0)

    test "a_chatty_slow_relay_does_not_cost_a_granted_local_lease":
      # As `a_slow_relay_does_not_cost_a_granted_local_lease`, but the
      # remote builder logs every 500 ms while it takes 5 s: a keep-alive
      # sent only when a read times out would never be sent.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("chatty-slow-postpone") &
        @[("RQTEST_FAKE_SLOW_MILLIS", "5000")])
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      check fixture.settle(a) == "decline"
      let (b, lockOfB) = fixture.writeDrv("b")
      let bFd = fixture.takeLock(lockOfB)
      check fixture.ask(b, willing = true) == "postpone"
      fixture.dropLock(aFd)
      check fixture.queuedBecomesZero()
      check fixture.granted() == 2000
      fixture.requireHookGrant(b)
      let (f, _) = fixture.writeDrv("f")
      fixture.send(tryRequest(f, true, ForeignSystem))
      var elapsed = 0
      var answer = ""
      let deadline = getMonoTime() + initDuration(milliseconds = 15_000)
      while answer.len == 0 and getMonoTime() < deadline:
        answer = fixture.nextReply(elapsed)
      check answer == "postpone"
      check fixture.transcriptHas("rq-fake-remote: still connecting")
      check fixture.granted() == 2000
      fixture.checkClaimed(b)
      fixture.dropLock(bFd)
      check fixture.grantedBecomes(0)

    test "a_remote_postpone_gives_back_a_granted_local_lease":
      # `build-remote` answers `# postpone` only when a machine for the
      # derivation exists but is busy and this host cannot build it
      # (`build-remote.cc`), and one child never declines and then
      # postpones. A derivation can hold a granted local lease at that
      # moment only after an earlier child died (its try then took the
      # local path). The postpone wins: the lease is given back at once and
      # `# postpone` passed on (a local build of it would fail).
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("die;postpone"))
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      # A local derivation holds the whole budget, so f's holder queues.
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      check fixture.settle(a) == "decline"
      let (f, lockOfF) = fixture.writeDrv("f")
      let fFd = fixture.takeLock(lockOfF)
      # The first child dies on f's try: the local path, a queued holder.
      check fixture.ask(f, willing = true, platform = ForeignSystem) ==
        "postpone"
      check fixture.queued() == 1
      fixture.dropLock(aFd)
      check fixture.queuedBecomesZero()
      check fixture.granted() == 2000
      sleep(3 * HolderGrantPollMillis)
      # The second child postpones f: passed on, and f's grant goes back.
      check fixture.ask(f, willing = true, platform = ForeignSystem) ==
        "postpone"
      check fixture.remoteStarts().len == 2
      check fixture.remoteTries().len == 2
      # Given back now, not at the end of its unclaimed time (3 s from the
      # grant, at least 2 s from here): within 1 s.
      var back = false
      let until = getMonoTime() + initDuration(milliseconds = 1000)
      while getMonoTime() < until:
        if fixture.granted() == 0:
          back = true
          break
        sleep(50)
      check back
      check fixture.queued() == 0
      fixture.dropLock(fFd)

    test "an_unwilling_remote_postpone_keeps_a_granted_lease":
      # (The reviewer's case, review of 64e14c8.) `build-remote` postpones
      # whenever the worker has no free slot (amWilling = 0), even for a
      # derivation this host could build (`canBuildLocally = amWilling &&
      # couldBuildLocally`). The worker is merely busy: the lease stays.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("die;postpone"))
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      check fixture.settle(a) == "decline"
      let (f, lockOfF) = fixture.writeDrv("f")
      let fFd = fixture.takeLock(lockOfF)
      check fixture.ask(f, willing = true, platform = ForeignSystem) ==
        "postpone"
      check fixture.queued() == 1
      fixture.dropLock(aFd)
      check fixture.queuedBecomesZero()
      check fixture.granted() == 2000
      sleep(3 * HolderGrantPollMillis)
      check fixture.ask(f, willing = false, platform = ForeignSystem) ==
        "postpone"
      sleep(500)
      check fixture.granted() == 2000
      fixture.dropLock(fFd)

    test "a_stopped_lease_holder_does_not_stop_its_watcher":
      # The lease holder runs as the requester, who can stop it. Its
      # watcher forwards each `extend` the hook sends; a stopped lease
      # holder stops reading, and a watcher that waited for room in that
      # pipe would stop reading its own input, and then the hook would
      # block writing to it. This test is the hook: it starts one holder
      # itself, waits for its grant, stops the lease holder (THE SECOND
      # SIGNAL THIS FILE SENDS TO A PROCESS IT DID NOT START: SIGSTOP, then
      # SIGCONT, to its holder's lease holder, as the requester could), and
      # writes 30 000 `extend`s (over 200 KiB, three times a pipe's room on
      # both platforms) without blocking for more than 10 s.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      var env = newStringTable(modeCaseSensitive)
      env["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
      env["RUNQUOTA_SOCKET"] = fixture.rqSocket
      var holder = startProcess(cliPath(), args = [HookVerb, HoldFlag,
        "--label", "nix stopped", "--cpu-milli", "2000",
        "--memory-bytes", $(1024 * 1024 * 1024), "--unclaimed-millis",
        "60000"], env = env, options = {poStdErrToStdOut})
      defer:
        try:
          holder.inputStream.close()
          discard holder.waitForExit(10_000)
          holder.close()
        except CatchableError:
          discard
      var reader = LineReader(fd: cint(holder.outputHandle), limit: 4096)
      var line = ""
      check reader.readLine(10_000, line) == 1
      check line.startsWith("granted ")
      let leaseHolders = childrenOf(holder.processID)
      require leaseHolders.len == 1
      discard kill(Pid(leaseHolders[0]), SIGSTOP)
      defer: discard kill(Pid(leaseHolders[0]), SIGCONT)
      let input = cint(holder.inputHandle)
      discard fcntl(input, F_SETFL, fcntl(input, F_GETFL) or O_NONBLOCK)
      let deadline = getMonoTime() + initDuration(milliseconds = 10_000)
      var written = 0
      while written < 30_000 and getMonoTime() < deadline:
        let n = posix.write(input, cstring("extend\n"), 7)
        if n == 7: inc written
        else: sleep(5)
      check written == 30_000
      discard kill(Pid(leaseHolders[0]), SIGCONT)
      check fixture.granted() == 2000

    test "output_written_with_the_machine_line_is_relayed":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("accept-burst"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      discard fixture.acceptForeign()
      fixture.send(wireStrings([]) & wireStrings(["out"]))
      fixture.hook.process.inputStream.close()
      fixture.drainToEnd()
      check fixture.hook.process.waitForExit(5000) == 0
      check fixture.transcriptHas("rq-fake-remote: burst one")
      check fixture.transcriptHas("rq-fake-remote: burst two")

    test "an_idle_child_is_stopped_and_heard_at_the_end":
      # At the end of the build operation the hook closes the idle child's
      # input, passes on what it still says, and reaps it.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.fakeEnv("bye"))
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (f, _) = fixture.writeDrv("f")
      check fixture.ask(f, willing = true, platform = ForeignSystem) ==
        "postpone"
      fixture.hook.process.inputStream.close()
      fixture.drainToEnd()
      check fixture.hook.process.waitForExit(5000) == 0
      check fixture.transcriptHas("rq-fake-remote: bye")
      check "eof" in fixture.remoteLog()

  # -------------------------------------------------------------------------
  # The holder handoff: at a remote build's `# accept` the hook passes its
  # queued holders to the worker's next hook.
  # -------------------------------------------------------------------------

  proc handoffEnv(fixture: Fixture; actions: string; holdMillis = 8000):
      seq[(string, string)] =
    ## The fake's plan (with the hooks' temporary directory, see
    ## `fakeEnv`) and a remote build held `holdMillis`.
    fixture.fakeEnv(actions) & @[("RQTEST_FAKE_HOLD_MILLIS", $holdMillis)]

  proc testHandoffName(fixture: Fixture): string =
    ## The name both hooks use: this test is their worker. It must fit this
    ## platform's `sockaddr_un`, or the hooks cannot listen on it and the
    ## handoff cases would test nothing: a scratch root too long for it is
    ## a prerequisite failure, named, not a handoff that silently did not
    ## happen.
    result = handoffName(getCurrentProcessId(),
      workerStartOf(getCurrentProcessId()),
      fixture.root / ("runquota-nix-hook-" & $geteuid()))
    prerequisite fitsUnixAddress(result),
      "the handoff socket path does not fit sockaddr_un (" & $result.len &
        " bytes; the scratch root is too long): " & result

  proc kernelHasPeerPidfd(): bool =
    ## Whether this kernel offers SO_PEERPIDFD (Linux 6.5+).
    when defined(linux):
      var pair: array[2, cint]
      if socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0: return false
      defer:
        discard posix.close(pair[0])
        discard posix.close(pair[1])
      var pidfd: cint = -1
      var size = SockLen(sizeof(pidfd))
      if getsockopt(SocketHandle(pair[0]), SOL_SOCKET, 77, addr pidfd,
          addr size) != 0:
        return false
      discard posix.close(pidfd)
      true
    else:
      false

  proc nextHook(fixture: var Fixture): HookRun =
    ## The worker's next hook (the test starts it, as the worker would after
    ## an `# accept`); returns the previous one, still running.
    result = fixture.hook
    fixture.hook = HookRun()
    fixture.hook.process = startProcess(cliPath(), args = [HookVerb, "0"],
      env = fixture.hookEnv, options = {poStdErrToStdOut})
    fixture.hook.started = true

  proc endRun(run: var HookRun) =
    try:
      if run.started:
        if run.process.running:
          run.process.kill()
          discard run.process.waitForExit(10_000)
        run.process.close()
    except CatchableError:
      discard
    run.started = false

  proc leaseIds(fixture: Fixture; tag: string): seq[(int, string)] =
    ## (id, state) of every lease of the derivation `<...>-<tag>.drv`.
    let (code, text) = cli(privateEnv(fixture.rqSocket), ["leases", "--json"])
    prerequisite code == 0, "runquota leases failed: " & text
    for lease in parseJson(text)["leases"]:
      if lease["label"].getStr().endsWith("-" & tag & ".drv"):
        result.add((lease["id"].getInt(), lease["state"].getStr()))

  proc acceptRemote(fixture: var Fixture): string =
    ## A foreign derivation accepted by the fake, the worker's conversation
    ## sent and its end closed, as the worker does; the hook relays on.
    let (f, _) = fixture.writeDrv("f")
    let answer = fixture.ask(f, willing = true, platform = ForeignSystem)
    fixture.noteUnless(answer == "accept", "acceptRemote: answered '" &
      answer & "', not 'accept'")
    let machine = fixture.nextLine()
    fixture.noteUnless(machine == FakeMachine, "acceptRemote: the machine " &
      "line was '" & machine & "', not '" & FakeMachine & "'")
    fixture.send(wireStrings([]) & wireStrings(["out"]))
    fixture.hook.process.inputStream.close()
    f

  proc queueBehind(fixture: var Fixture; tags: openArray[string]):
      tuple[aFd: cint; ids: seq[int]] =
    ## A local derivation `a` takes the whole budget; each of `tags` queues
    ## behind it. Their lease ids.
    let (a, lockOfA) = fixture.writeDrv("a")
    result.aFd = fixture.takeLock(lockOfA)
    let settled = fixture.settle(a)
    fixture.noteUnless(settled == "decline", "queueBehind: a was answered '" &
      settled & "', not 'decline'")
    for tag in tags:
      let (drv, lock) = fixture.writeDrv(tag)
      discard fixture.takeLock(lock)
      let answer = fixture.ask(drv, willing = true)
      fixture.noteUnless(answer == "postpone", "queueBehind: " & tag &
        " was answered '" & answer & "', not 'postpone'")
    for _ in 0 ..< 20:
      if fixture.queued() == tags.len: break
      sleep(100)
    let queued = fixture.queued()
    fixture.noteUnless(queued == tags.len, "queueBehind: " & $queued &
      " queued, not " & $tags.len)
    for tag in tags:
      let ids = fixture.leaseIds(tag)
      fixture.noteUnless(ids.len == 1, "queueBehind: " & tag & " has " &
        $ids.len & " leases, not 1")
      if ids.len == 1:
        fixture.noteUnless(ids[0][1] == "queued", "queueBehind: " & tag &
          "'s lease is '" & ids[0][1] & "', not 'queued'")
        result.ids.add(ids[0][0])

  proc readAvailable(run: var HookRun; millis: int): int =
    ## Reads what `run` has written within `millis`, line by line, into its
    ## transcript; the number of lines.
    let deadline = getMonoTime() + initDuration(milliseconds = millis)
    let fd = cint(run.process.outputHandle)
    while getMonoTime() < deadline:
      var fds = [TPollfd(fd: fd, events: POLLIN)]
      let left = int((deadline - getMonoTime()).inMilliseconds)
      if poll(addr fds[0], Tnfds(1), cint(max(1, left))) <= 0: continue
      var chunk = newString(65536)
      let got = posix.read(fd, addr chunk[0], chunk.len)
      if got <= 0: break
      run.buffer.add(chunk[0 ..< got])
      while true:
        let nl = run.buffer.find('\n')
        if nl < 0: break
        run.transcript.add(run.buffer[0 ..< nl])
        run.buffer = run.buffer[nl + 1 .. ^1]
        inc result

  proc runHas(run: HookRun; text: string): bool =
    for line in run.transcript:
      if text in line: return true
    false

  proc startDetached(fixture: Fixture; args: openArray[string];
                     output: string): int =
    ## This binary with `args`, started by a shell that exits at once, so
    ## its parent is not the worker (this test); its pid.
    var sh = startProcess("/bin/sh", args = @["-c",
      "\"$0\" \"$@\" >\"$RQTEST_OUT\" 2>&1 </dev/null & echo $!",
      getAppFilename()] & @args,
      env = newStringTable({"RQTEST_OUT": output}, modeCaseSensitive),
      options = {poStdErrToStdOut})
    defer: sh.close()
    result = parseInt(sh.outputStream.readAll().strip())
    discard sh.waitForExit(5000)

  suite "the holder handoff":
    test "a_queued_holder_survives_an_accept_with_its_lease":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      var previous = fixture.nextHook()
      defer: endRun(previous)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (b, _) = fixture.writeDrv("b")
      # The next hook has b's holder: still queued, the same lease row
      # (so the same place in the queue and the same starvation clock).
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.transcriptHas("adopted 1 queued holder")
      check fixture.leaseIds("b") == @[(ids[0], "queued")]
      # a ends: b's holder is granted, and the next hook claims it.
      fixture.dropLock(aFd)
      check fixture.queuedBecomesZero()
      fixture.requireHookGrant(b)
      fixture.checkClaimed(b)
      let after = fixture.leaseIds("b")
      check after.len == 1
      if after.len == 1: check after[0][0] == ids[0]
      check fixture.granted() == 2000

    test "an_impostor_is_refused_and_the_next_hook_still_adopts":
      # Processes of the daemon's user that are not children of the worker
      # connect to the hook's socket first: refused, given nothing, warned
      # about once, and the socket stays for the real next hook. (Another
      # user cannot reach the socket at all: `no_other_user_can_connect_or_
      # bind`; a wrong uid's refusal is unit-tested, `handoffPeerProblem`.)
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      for n in 1 .. 2:
        let impostor = fixture.startDetached(["handoff-connect",
          fixture.testHandoffName()], fixture.root / ("impostor" & $n & ".out"))
        for _ in 0 ..< 50:
          if not processLive(impostor): break
          sleep(100)
        check readFile(fixture.root / ("impostor" & $n & ".out")).strip() ==
          "received 0 bytes"
      var previous = fixture.nextHook()
      defer: endRun(previous)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.transcriptHas("adopted 1 queued holder")
      check fixture.leaseIds("b") == @[(ids[0], "queued")]
      # Warned once, not once per refusal (the previous hook's stream, read
      # now: the worker would read it as the remote build's log).
      discard previous.readAvailable(500)
      var warnings = 0
      for line in previous.transcript:
        if "connected to the holder handoff socket; refused" in line:
          inc warnings
      check warnings == 1
      fixture.dropLock(aFd)

    test "a_full_listener_on_the_name_does_not_hold_the_hook":
      # A listener at the worker's name whose backlog is full (only the
      # daemon's user could make one: the directory is its alone; here the
      # test is that user). The hook's connection never waits: it gives up
      # at once and answers its first try within the usual bound. (Until
      # review the connection blocked, and on Linux any local user could
      # make such a listener on the abstract name then used: the hook and
      # its worker hung for good.)
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      let squatter = fixture.startDetached(["handoff-squat-full",
        fixture.testHandoffName()], fixture.root / "squatter.out")
      defer: discard kill(Pid(squatter), SIGKILL)
      for _ in 0 ..< 50:
        if fileExists(fixture.root / "squatter.out") and
            "squatting" in readFile(fixture.root / "squatter.out"): break
        sleep(100)
      check "squatting" in readFile(fixture.root / "squatter.out")
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"))
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      check fixture.settle(a) == "decline"
      check not fixture.transcriptHas("adopted ")
      fixture.dropLock(aFd)

    test "no_other_user_can_connect_or_bind":
      # The handoff directory is the daemon's user's alone (0700): another
      # user can neither connect to a hook's socket nor bind a name in it.
      # ANOTHER UID, HOW: on Linux, an unprivileged user namespace with
      # subordinate ids (`unshare --map-auto --map-root-user`, then
      # `setpriv` to an id mapped to one of this user's subuids: a
      # different uid on the host). Elsewhere, the two-account helper the
      # class-socket tests declare (`class_socket_accounts`): where it
      # cannot arrange a second account the case is SKIPPED, saying so, as
      # `t_class_sockets` is. It never borrows the host's `sudo`: whether a
      # runner's sudoers lets this account become another is not something
      # the suite declares or controls, and a hosted runner and a
      # self-hosted one answer differently. The Linux route is a
      # prerequisite (it fails, naming it). The
      # directory's parents are opened to others for this case, so only
      # the directory's own mode stands between them: the mutation that
      # creates it 0777 lets the bind through and fails this case. The
      # connect half has two walls, the directory and the socket file's
      # own mode (0600): the mutation that opens both (directory 0777,
      # socket 0777) lets the connect through and fails it too; opening
      # either one alone does not.
      when not defined(linux):
        # When a platform's two-account helper exists, this case runs its
        # probe through that helper's `startAs`; until then
        # `accountsUnavailable` says why not, and the case reports it.
        echo "SKIPPED: a second account cannot be arranged here: " &
          accountsUnavailable()
        skip()
      else:
        let base = "/tmp" / ("rqhandoff-" & $getCurrentProcessId())
        createDir(base)
        setFilePermissions(base, {fpUserRead, fpUserWrite, fpUserExec,
          fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
        defer: removeDir(base)
        copyFile(getAppFilename(), base / "probe")
        setFilePermissions(base / "probe", {fpUserRead, fpUserWrite,
          fpUserExec, fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
        var fixture: Fixture
        defer: fixture.finish()
        fixture.startDaemon(cpus = 2)
        var env = fixture.handoffEnv("accept-hold")
        for i, entry in env:
          if entry[0] == "TMPDIR": env[i] = ("TMPDIR", base)
        fixture.startHook(extraEnv = env,
          builderLog = fixture.root / "builder.log")
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (aFd, _) = fixture.queueBehind(["b"])
        discard fixture.acceptRemote()
        let dir = base / ("runquota-nix-hook-" & $geteuid())
        let name = handoffName(getCurrentProcessId(),
          workerStartOf(getCurrentProcessId()), dir)
        for _ in 0 ..< 30:
          if fileExists(name) or symlinkExists(name) or dirExists(name): break
          var info: Stat
          if stat(name.cstring, info) == 0: break
          sleep(100)
        # `newuidmap` maps subordinate ids only for a process whose gid is
        # its user's primary group (the test may run under `sg`), hence the
        # `sg` back to it.
        let primary = $getgrgid(getpwuid(getuid()).pw_gid).gr_name
        let command = "sg " & quoteShell(primary) & " -c " & quoteShell(
          "unshare --user --map-auto --map-root-user " &
          "setpriv --reuid=1000 --regid=1000 --clear-groups " &
          quoteShell(base / "probe") & " handoff-probe " & quoteShell(name) &
          " " & quoteShell(dir))
        let (output, code) = execCmdEx(command)
        prerequisite code == 0 and "connect=" in output,
          "cannot run the probe as another user: " & output
        echo output.strip()
        check ("connect=" & $EACCES) in output
        check ("bind=" & $EACCES) in output
        fixture.dropLock(aFd)

    test "with_no_next_hook_the_holders_are_ended":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold",
        holdMillis = 1500), builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, _) = fixture.queueBehind(["b", "c"])
      discard fixture.acceptRemote()
      # The remote build ends after 1.5 s and no next hook came: the queued
      # requests leave the queue, as before the handoff.
      discard fixture.hook.process.waitForExit(10_000)
      check fixture.queuedBecomesZero()
      fixture.dropLock(aFd)
      check fixture.grantedBecomes(0)
      check noHoldersLeft(fixture.holders)

    test "an_old_hook_that_dies_mid_handoff_passes_nothing":
      # TEST-ONLY KNOB, JUSTIFIED: `RUNQUOTA_NIX_HOOK_TEST_HANDOFF_DIE_AFTER`
      # (the daemon's environment, which no client sets) makes the previous
      # hook exit after sending one of its two holders: a death at that
      # exact point cannot be arranged from outside. The handoff is all or
      # nothing: the next hook adopts neither, both requests leave the
      # queue, and the next try asks afresh.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold") &
        @[(TestHandoffDieAfterEnvVar, "1")],
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b", "c"])
      discard fixture.acceptRemote()
      var previous = fixture.nextHook()
      defer: endRun(previous)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      check previous.process.waitForExit(5000) == 9
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check not fixture.transcriptHas("adopted ")
      var renewed = false
      for _ in 0 ..< 30:
        let now = fixture.leaseIds("b")
        if now.len == 1 and now[0][0] != ids[0]:
          renewed = true
          break
        sleep(100)
      check renewed
      check fixture.leaseIds("c").len == 0
      fixture.dropLock(aFd)

    test "a_handoff_directory_open_to_others_disables_the_handoff":
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      let dir = fixture.root / ("runquota-nix-hook-" & $geteuid())
      createDir(dir)
      setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec,
        fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      var previous = fixture.nextHook()
      defer: endRun(previous)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check not fixture.transcriptHas("adopted ")
      check previous.runHas("open to others")
      # Not listening, the previous hook ended its queued holder at once,
      # not at the end of its 8 s remote build: the next hook's try made a
      # new request, and the old one is gone.
      var oldGone = false
      for _ in 0 ..< 20:
        var seen = false
        for (id, _) in fixture.leaseIds("b"):
          if id == ids[0]: seen = true
        if not seen:
          oldGone = true
          break
        sleep(100)
      check oldGone
      check previous.process.running # its remote build still runs
      fixture.dropLock(aFd)

  suite "the holder handoff, review round 5":
    test "two_overlapping_remote_builds_hand_the_holder_on_twice":
      # The first hook's remote build (2 s) ends while the second hook's
      # (8 s) still runs and listens: the first must remove only its own
      # socket file, never the second's, so the third hook still adopts.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv(
        "accept-hold:2000;accept-hold:8000"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      var first = fixture.nextHook()
      defer: endRun(first)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.transcriptHas("adopted 1 queued holder")
      # The second hook accepts another foreign derivation, and listens.
      let (g, _) = fixture.writeDrv("g")
      check fixture.ask(g, willing = true, platform = ForeignSystem) ==
        "accept"
      check fixture.nextLine() == FakeMachine
      fixture.send(wireStrings([]) & wireStrings(["out"]))
      fixture.hook.process.inputStream.close()
      # The first remote build ends, and its hook with it.
      discard first.process.waitForExit(10_000)
      var second = fixture.nextHook()
      defer: endRun(second)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.transcriptHas("adopted 1 queued holder")
      check fixture.leaseIds("b") == @[(ids[0], "queued")]
      fixture.dropLock(aFd)

    test "a_chatty_remote_build_does_not_stall_the_handoff":
      # The remote builder writes about 1 MiB of log right after `# accept`.
      # The worker (this test) reads none of it while it starts the next
      # hook, as a real worker blocked in that hook's first try does: the
      # previous hook must buffer it and keep serving the handoff.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-chatty-hold"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      for _ in 0 ..< 50:
        if "chattered" in fixture.remoteLog(): break
        sleep(100)
      var previous = fixture.nextHook()
      defer: endRun(previous)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.transcriptHas("adopted 1 queued holder")
      check fixture.leaseIds("b") == @[(ids[0], "queued")]
      fixture.dropLock(aFd)

    test "an_adopted_holder_that_dies_is_asked_for_again_not_built_unadmitted":
      # THE THIRD SIGNAL THIS FILE SENDS TO A PROCESS IT DID NOT START:
      # SIGKILL to the process group of an adopted holder (its watcher, the
      # previous hook's child), as an operator or a crash could end it.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      var watcher = 0
      for pid in childrenOf(fixture.hook.process.processID):
        if "-b.drv" in processArgv(pid).join(" "): watcher = pid
      require watcher > 0
      discard fixture.acceptRemote()
      var previous = fixture.nextHook()
      defer: endRun(previous)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.transcriptHas("adopted 1 queued holder")
      discard kill(Pid(-watcher), SIGKILL)
      for _ in 0 ..< 30:
        if fixture.leaseIds("b").len == 0 or
            fixture.leaseIds("b")[0][0] != ids[0]: break
        sleep(100)
      # Asked again: a new request, queued behind a; never a decline.
      check fixture.ask(b, willing = true) == "postpone"
      check not fixture.transcriptHas("unadmitted")
      var renewed = false
      for _ in 0 ..< 30:
        for (id, _) in fixture.leaseIds("b"):
          if id != ids[0]: renewed = true
        if renewed: break
        sleep(100)
      check renewed
      fixture.dropLock(aFd)

    test "a_previous_hook_that_misses_the_ok_lets_go_without_killing":
      # TEST-ONLY KNOB, JUSTIFIED: `RUNQUOTA_NIX_HOOK_TEST_HANDOFF_IGNORE_OK`
      # (the daemon's environment) makes the previous hook treat a handoff
      # as failed although the next hook said `ok`, which is otherwise a
      # race on the bound. The previous hook must then only close its ends:
      # the next hook owns the holder, and it survives the previous hook's
      # end with its lease row.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold",
        holdMillis = 2000) & @[(TestHandoffIgnoreOkEnvVar, "1")],
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      var previous = fixture.nextHook()
      defer: endRun(previous)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.transcriptHas("adopted 1 queued holder")
      discard previous.process.waitForExit(10_000)
      sleep(500)
      check fixture.leaseIds("b") == @[(ids[0], "queued")]
      fixture.dropLock(aFd)
      check fixture.queuedBecomesZero()
      fixture.requireHookGrant(b)
      fixture.checkClaimed(b)

    test "stale_files_of_gone_workers_are_removed":
      # A hook killed while listening leaves its socket behind. Files of a
      # worker that no longer exists are removed when a hook next listens.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      let dir = fixture.root / ("runquota-nix-hook-" & $geteuid())
      createDir(dir)
      setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
      writeFile(dir / "999999-1.sock", "")
      writeFile(dir / "999999-1.sock.lock", "")
      # A live process with the wrong start time: its pid was reused.
      writeFile(dir / ($getCurrentProcessId() & "-0.sock"), "")
      # A live worker's files (the private runquotad stands in for one):
      # kept, the lock file included.
      let live = fixture.rqDaemon.processID
      let liveName = $live & "-" & workerStartOf(live) & ".sock"
      writeFile(dir / liveName, "")
      writeFile(dir / (liveName & ".lock"), "")
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, _) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      sleep(300)
      check not fileExists(dir / "999999-1.sock")
      check not fileExists(dir / "999999-1.sock.lock")
      check not fileExists(dir / ($getCurrentProcessId() & "-0.sock"))
      check fileExists(dir / liveName)
      check fileExists(dir / (liveName & ".lock"))
      fixture.dropLock(aFd)

    test "a_malformed_handoff_is_refused_and_leaves_nothing_open":
      # A child of the worker (this binary, started by the test, so it
      # passes the peer checks) offers holders the hook must refuse: socket
      # pairs instead of pipes, six descriptors in one record (more than
      # the receiver has room for: its ancillary data is cut), or more
      # records than the limit. The hook adopts nothing, answers, and (on
      # Linux, where its descriptors can be read) keeps none of them open.
      var limit: RLimit
      discard getrlimit(RLIMIT_NOFILE, limit)
      if int(limit.rlim_cur) < 8192:
        limit.rlim_cur = typeof(limit.rlim_cur)(min(8192,
          int(limit.rlim_max)))
        discard setrlimit(RLIMIT_NOFILE, limit)
      for variant in ["sockets", "sixfds", "duplicate", "endfds", "many"]:
        var fixture: Fixture
        defer: fixture.finish()
        fixture.startDaemon(cpus = 2)
        let name = fixture.testHandoffName()
        var server = startProcess(getAppFilename(),
          args = ["handoff-serve-bad", name, variant],
          options = {poStdErrToStdOut})
        defer:
          try:
            server.kill()
            discard server.waitForExit(5000)
            server.close()
          except CatchableError:
            discard
        var reader = LineReader(fd: cint(server.outputHandle), limit: 4096)
        var line = ""
        check reader.readLine(5000, line) == 1 and line == "serving"
        fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"))
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (a, lockOfA) = fixture.writeDrv("a")
        let aFd = fixture.takeLock(lockOfA)
        let answer = fixture.settle(a)
        check answer == "decline"
        if answer != "decline":
          echo("variant " & variant & "; the hook " &
            (if fixture.hook.process.running: "runs" else: "exited " &
             $fixture.hook.process.peekExitCode()) & "; it wrote: " &
            fixture.hook.transcript.join(" | ") & fixture.hook.buffer)
        check not fixture.transcriptHas("adopted ")
        # Nothing it was sent is kept open, on either platform: probed by
        # the sender (see `handoff-serve-bad`).
        for _ in 0 ..< 150:
          if fileExists(name & ".leak"): break
          sleep(100)
        let leak = if fileExists(name & ".leak"):
                     readFile(name & ".leak").strip() else: "no report"
        check leak == "0"
        if leak != "0": checkpoint(variant & " leaked " & leak)
        fixture.dropLock(aFd)

  suite "the holder handoff, review round 6":
    test "a_slow_handoff_does_not_leave_the_older_hook_listening":
      # (The reviewer's case, review of f24a621..7bac34c.) The previous hook
      # is stopped when the next one connects, so the next one times out,
      # adopts nothing and asks again; then the previous hook resumes and
      # accepts that dead connection. It must use its one attempt: stop
      # listening, release the lock, find the peer gone and end its holders
      # at once, so no duplicate request is left and the next hook can
      # listen and hand on at its own accept.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv(
        "accept-hold:20000;accept-hold:20000"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      sleep(300)
      let firstPid = fixture.hook.process.processID
      # THE FOURTH SIGNAL THIS FILE SENDS: SIGSTOP and SIGCONT to a hook
      # this test started, to make its handoff slow.
      discard kill(Pid(firstPid), SIGSTOP)
      var first = fixture.nextHook()
      defer:
        discard kill(Pid(firstPid), SIGCONT)
        endRun(first)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check not fixture.transcriptHas("adopted ")
      discard kill(Pid(firstPid), SIGCONT)
      # One request for b remains: the next hook's.
      var single = false
      var mine = -1
      for _ in 0 ..< 30:
        let now = fixture.leaseIds("b")
        if now.len == 1 and now[0][0] != ids[0]:
          single = true
          mine = now[0][0]
          break
        sleep(100)
      check single
      # The next hook accepts a foreign derivation and can listen: the hook
      # after it adopts b with that request.
      let (g, _) = fixture.writeDrv("g")
      check fixture.ask(g, willing = true, platform = ForeignSystem) ==
        "accept"
      check fixture.nextLine() == FakeMachine
      fixture.send(wireStrings([]) & wireStrings(["out"]))
      fixture.hook.process.inputStream.close()
      sleep(300)
      var second = fixture.nextHook()
      defer: endRun(second)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.transcriptHas("adopted 1 queued holder")
      check fixture.leaseIds("b") == @[(mine, "queued")]
      fixture.dropLock(aFd)

    test "one_listener_per_worker":
      # While a hook of the worker listens (here stopped, so its next hook
      # never reached it), a newer hook that accepts does not displace it:
      # it does not listen (it says so) and ends its own queued holder at
      # once. The older one's socket is left in place.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv(
        "accept-hold:20000;accept-hold:20000"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, _) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      sleep(300)
      let name = fixture.testHandoffName()
      var before: Stat
      check stat(name.cstring, before) == 0
      let firstPid = fixture.hook.process.processID
      discard kill(Pid(firstPid), SIGSTOP) # (see the previous case)
      var first = fixture.nextHook()
      defer:
        discard kill(Pid(firstPid), SIGCONT)
        endRun(first)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (c, _) = fixture.writeDrv("c")
      let cLock = fixture.takeLock(fixture.root / "store" /
        (repeat('o', 32) & "-c.lock"))
      discard cLock
      check fixture.ask(c, willing = true) == "postpone"
      var cIds: seq[int] = @[]
      for _ in 0 ..< 20:
        for (id, _) in fixture.leaseIds("c"): cIds.add(id)
        if cIds.len > 0: break
        sleep(100)
      check cIds.len == 1
      let (g, _) = fixture.writeDrv("g")
      check fixture.ask(g, willing = true, platform = ForeignSystem) ==
        "accept"
      check fixture.transcriptHas("an older hook of this worker")
      check fixture.nextLine() == FakeMachine
      # Its queued holder was ended at once.
      var cGone = false
      for _ in 0 ..< 20:
        if fixture.leaseIds("c").len == 0:
          cGone = true
          break
        sleep(100)
      check cGone
      # The older hook's socket is the same file.
      var after: Stat
      check stat(name.cstring, after) == 0
      check after.st_ino == before.st_ino
      fixture.dropLock(aFd)

  suite "the holder handoff, review round 7":
    test "a_peer_that_never_reads_cannot_hold_the_previous_hook":
      # (The reviewer's case, review of 8bb149e..307414d.) TEST-ONLY KNOB,
      # JUSTIFIED: `RUNQUOTA_NIX_HOOK_TEST_HANDOFF_SNDBUF` (the daemon's
      # environment) shrinks the accepting hook's send buffer so eight
      # records fill it; with the default buffer, records that pass the
      # record limit cannot fill it from a test. A child of the worker
      # connects and does not read for 8 s; the remote build ends 3 s
      # after the accept, and the previous hook still relays it and exits
      # (its sends give up at the handoff's deadline), the peer still
      # holding its socket.
      # SECOND TEST-ONLY KNOB, JUSTIFIED: `RUNQUOTA_NIX_HOOK_TEST_HOST_CPUS`
      # = 8. The eight records are eight queued holders, and the hook keeps
      # at most `min(max-jobs, CPUs)` of them: on a 4-CPU runner only four
      # queued (3 on a 3-CPU one), and the case failed there before it
      # reached the handoff. The knob gives the hook an 8-CPU host, so the
      # case fills the buffer on every runner.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold",
        holdMillis = 3000) & @[(TestHandoffSndbufEnvVar,
        (when defined(macosx): "512" else: "1")), (TestHostCpusEnvVar, "8")],
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 8))
      let (aFd, _) = fixture.queueBehind(
        ["b", "c", "d", "e", "f2", "g2", "h", "i"])
      discard fixture.acceptRemote()
      sleep(300)
      let name = fixture.testHandoffName()
      var holder = startProcess(getAppFilename(),
        args = ["handoff-hold", name], options = {poParentStreams})
      defer:
        if holder.running: holder.kill()
        discard holder.waitForExit(5000)
        holder.close()
      for _ in 0 ..< 30:
        if fileExists(name & ".held"): break
        sleep(100)
      check fileExists(name & ".held")
      let started = getMonoTime()
      let code = fixture.hook.process.waitForExit(6000)
      let took = (getMonoTime() - started).inMilliseconds
      checkpoint("the hook exited " & $code & " after " & $took & " ms")
      check took < 5000
      check code == 1 # the fake fails its remote build
      check holder.running
      fixture.dropLock(aFd)

    for (linger, pidfdOnly) in [(false, false), (true, false), (false, true)]:
      if pidfdOnly and not defined(linux): continue
      if pidfdOnly and not kernelHasPeerPidfd():
        # Without SO_PEERPIDFD (Linux below 6.5) there is no pidfd to
        # decide alone; the pid-based path is tested elsewhere.
        echo "  [SKIPPED] a_peer_that_closed_before_the_accept_and_exited" &
          "_by_its_pidfd_alone: this kernel has no SO_PEERPIDFD"
        continue
      test "a_peer_that_closed_before_the_accept" &
          (if linger: "_and_still_runs" else: "_and_exited") &
          (if pidfdOnly: "_by_its_pidfd_alone" else: ""):
        # (After the reviewer's case.) A process of the daemon's user that
        # is NOT a child of the worker connects and closes while the
        # previous hook is stopped. Once it has exited it cannot be
        # identified on either platform: it is taken as the next hook that
        # gave up, the previous hook's attempt is spent and its queued
        # holder ended (said in its output), and the real next hook adopts
        # nothing and asks again. Still running, Linux reads its parent
        # and refuses it, keeping the listener for the real next hook;
        # darwin reports no pid once the peer has closed, so the same as
        # exited.
        var fixture: Fixture
        defer: fixture.finish()
        fixture.startDaemon(cpus = 2)
        # TEST-ONLY KNOB, JUSTIFIED (the `_by_its_pidfd_alone` variant):
        # `RUNQUOTA_NIX_HOOK_TEST_NO_PID_FALLBACK` (the daemon's
        # environment) turns off the pid-based check, so the reaped peer is
        # judged by what SO_PEERPIDFD alone says (on Linux 6.12, EINVAL:
        # no task left); otherwise the pid check would decide it too.
        fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold") &
          (if pidfdOnly: @[(TestNoPidFallbackEnvVar, "1")] else: @[]),
          builderLog = fixture.root / "builder.log")
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (aFd, ids) = fixture.queueBehind(["b"])
        discard fixture.acceptRemote()
        sleep(300)
        let firstPid = fixture.hook.process.processID
        # SIGSTOP/SIGCONT to a hook this test started (see round 6).
        discard kill(Pid(firstPid), SIGSTOP)
        let outPath = fixture.root / "closer.out"
        let closer = fixture.startDetached((if linger:
          @["handoff-connect-close", fixture.testHandoffName(), "linger"]
          else: @["handoff-connect-close", fixture.testHandoffName()]),
          outPath)
        defer:
          if linger: discard kill(Pid(closer), SIGKILL)
        for _ in 0 ..< 50:
          if fileExists(outPath) and "closed" in readFile(outPath): break
          sleep(100)
        if not linger:
          # Reaped, not merely a zombie, so the reaped answer is what the
          # hook gets (EINVAL before Linux 6.16, a stale pidfd from 6.16).
          var reaped = false
          for _ in 0 ..< 50:
            if kill(Pid(closer), 0) != 0 and errno == ESRCH:
              reaped = true
              break
            sleep(100)
          check reaped
        discard kill(Pid(firstPid), SIGCONT)
        sleep(500)
        var previous = fixture.nextHook()
        defer: endRun(previous)
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (b, _) = fixture.writeDrv("b")
        check fixture.ask(b, willing = true) == "postpone"
        discard previous.readAvailable(500)
        let refused = linger and defined(linux)
        if refused:
          check fixture.transcriptHas("adopted 1 queued holder")
          check fixture.leaseIds("b") == @[(ids[0], "queued")]
          check previous.runHas("is not a child of this hook's worker")
        else:
          check not fixture.transcriptHas("adopted ")
          check previous.runHas(
            (when defined(macosx): "has left before it could be identified"
              else: "has exited before it could be identified"))
          var renewed = false
          for _ in 0 ..< 20:
            let now = fixture.leaseIds("b")
            if now.len == 1 and now[0][0] != ids[0]:
              renewed = true
              break
            sleep(100)
          check renewed
        fixture.dropLock(aFd)

    test "a_next_hook_whose_operation_names_no_machine_still_adopts":
      # A trusted client's `--builders ''` for the next build operation:
      # its hook connects all the same and adopts the previous hook's
      # queued holder, rather than leaving it queued for the previous
      # hook's whole remote build.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      sleep(300)
      var previous = fixture.nextHook()
      defer: endRun(previous)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4, builders = ""))
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.transcriptHas("adopted 1 queued holder")
      check fixture.leaseIds("b") == @[(ids[0], "queued")]
      fixture.dropLock(aFd)

  suite "the holder handoff, review round 8":
    test "an_out_of_range_send_buffer_knob_does_not_crash_the_previous_hook":
      # (The reviewer's case, review of 307414d..058f28e.) A knob value past
      # a C int is ignored and warned about; it does not raise mid-relay.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold") &
        @[(TestHandoffSndbufEnvVar, "99999999999")],
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      sleep(300)
      var previous = fixture.nextHook()
      defer: endRun(previous)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      discard previous.readAvailable(1000)
      check previous.process.running
      check not previous.runHas("Defect")
      check previous.runHas("not a size from 1 to")
      check fixture.transcriptHas("adopted 1 queued holder")
      check fixture.leaseIds("b") == @[(ids[0], "queued")]
      fixture.dropLock(aFd)

    when defined(linux):
      test "a_zombie_peer_is_taken_as_exited":
        # (After the reviewer's case.) A process of the daemon's user that
        # is not a child of the worker connects, closes and exits, but is
        # never reaped: its parent (this binary in `zombie-parent` mode,
        # SIGCHLD at its default) never waits for it. A zombie still
        # answers kill(pid, 0) and still shows its parent; it has exited
        # all the same, and is taken as the next hook that gave up.
        var fixture: Fixture
        defer: fixture.finish()
        fixture.startDaemon(cpus = 2)
        fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"),
          builderLog = fixture.root / "builder.log")
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (aFd, ids) = fixture.queueBehind(["b"])
        discard fixture.acceptRemote()
        sleep(300)
        let firstPid = fixture.hook.process.processID
        # SIGSTOP/SIGCONT to a hook this test started (see round 6).
        discard kill(Pid(firstPid), SIGSTOP)
        let outPath = fixture.root / "zombie.out"
        var parent = startProcess(getAppFilename(), args = ["zombie-parent",
          fixture.testHandoffName(), outPath], options = {})
        defer:
          parent.kill()
          discard parent.waitForExit(3000)
          parent.close()
        var zombie = 0
        for _ in 0 ..< 50:
          if fileExists(outPath):
            let text = readFile(outPath).strip()
            if text.len > 0:
              zombie = parseInt(text)
              break
          sleep(100)
        check zombie > 0
        var state = ' '
        for _ in 0 ..< 50:
          try:
            let stat = readFile("/proc" / $zombie / "stat")
            state = stat[stat.rfind(')') + 2]
          except CatchableError:
            state = '?'
          if state == 'Z': break
          sleep(100)
        check state == 'Z'
        discard kill(Pid(firstPid), SIGCONT)
        sleep(500)
        var previous = fixture.nextHook()
        defer: endRun(previous)
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (b, _) = fixture.writeDrv("b")
        check fixture.ask(b, willing = true) == "postpone"
        discard previous.readAvailable(500)
        check previous.runHas("has exited before it could be identified")
        check not fixture.transcriptHas("adopted ")
        var renewed = false
        for _ in 0 ..< 20:
          let now = fixture.leaseIds("b")
          if now.len == 1 and now[0][0] != ids[0]:
            renewed = true
            break
          sleep(100)
        check renewed
        fixture.dropLock(aFd)

    test "a_killed_listeners_socket_file_keeps_a_local_only_hook_quiet":
      # (After the reviewer's case.) A listener that was killed leaves its
      # socket file until its worker is gone; a next hook (here one whose
      # operation names no machine) connects, is refused (ECONNREFUSED),
      # and goes on at once without a word.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      let name = fixture.testHandoffName()
      createDir(parentDir(name))
      setFilePermissions(parentDir(name), {fpUserRead, fpUserWrite, fpUserExec})
      var address: Sockaddr_storage
      let length = impostorAddress(name, address)
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      check bindSocket(fd, cast[ptr SockAddr](addr address), length) == 0
      check listen(fd, 4) == 0
      discard posix.close(fd) # the listener is gone; its file stays
      var info: Stat
      check stat(name.cstring, info) == 0
      fixture.startHook(extraEnv = @[("TMPDIR", fixture.root)])
      let started = getMonoTime()
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4, builders = ""))
      let (a, _) = fixture.writeDrv("a")
      discard fixture.ask(a, willing = true)
      check (getMonoTime() - started).inMilliseconds < 1000
      check not fixture.transcriptHas("handoff")
      check not fixture.transcriptHas("adopted")

  suite "the holder handoff, review round 10":
    when defined(linux):
      for noPidfd in [false, true]:
        test "a_reaped_peer_whose_child_keeps_the_connection_is_refused" &
            (if noPidfd: "_without_a_pidfd" else: ""):
          # (After the reviewer's case, review of 21f3fc3..802dfc3.) A process
          # of the daemon's user connects, forks a child that inherits the
          # connection, and exits; it is reaped. The kernel can no longer name
          # it, its pid may already name another process (a child of the
          # worker, say), and its connection is still open. It must be refused
          # without being judged by its pid ("... the connection it opened is
          # still held ...", not "is not a child"), sent nothing, and the
          # listener kept, so the real next hook still adopts. A reused pid cannot be
          # arranged from a test; the message shows the pid was not consulted.
          var fixture: Fixture
          defer: fixture.finish()
          fixture.startDaemon(cpus = 2)
          # `_without_a_pidfd` (TEST-ONLY KNOB, `RUNQUOTA_NIX_HOOK_TEST_NO_PIDFD`):
          # the same through the pid-based path, where the connector's pid no
          # longer names a process.
          fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold") &
            (if noPidfd: @[(TestNoPidfdEnvVar, "1")]
              else: @[(TestNoPidFallbackEnvVar, "1")]),
            builderLog = fixture.root / "builder.log")
          fixture.send(remotePreamble("local?real=" & fixture.root / "store",
            cores = 2, maxJobs = 4))
          let (aFd, ids) = fixture.queueBehind(["b"])
          discard fixture.acceptRemote()
          sleep(300)
          let firstPid = fixture.hook.process.processID
          # SIGSTOP/SIGCONT to a hook this test started (see round 6).
          discard kill(Pid(firstPid), SIGSTOP)
          let name = fixture.testHandoffName()
          let outPath = fixture.root / "forker.out"
          let forker = fixture.startDetached(["handoff-connect-fork", name],
            outPath)
          var child = 0
          for _ in 0 ..< 50:
            if fileExists(outPath):
              for line in readFile(outPath).splitLines():
                if line.startsWith("child "): child = parseInt(line[6 .. ^1])
            if child > 0: break
            sleep(100)
          check child > 0
          # THE CHILD, KILLED: with its process group (the helper's), so it
          # is killed even if its pid was never read.
          defer: discard kill(Pid(-forker), SIGKILL)
          var reaped = false
          for _ in 0 ..< 50:
            if kill(Pid(forker), 0) != 0 and errno == ESRCH:
              reaped = true
              break
            sleep(100)
          check reaped
          discard kill(Pid(firstPid), SIGCONT)
          sleep(500)
          var previous = fixture.nextHook()
          defer: endRun(previous)
          fixture.send(remotePreamble("local?real=" & fixture.root / "store",
            cores = 2, maxJobs = 4))
          let (b, _) = fixture.writeDrv("b")
          check fixture.ask(b, willing = true) == "postpone"
          discard previous.readAvailable(500)
          check previous.runHas("the connection it opened is still held")
          check fixture.transcriptHas("adopted 1 queued holder")
          check fixture.leaseIds("b") == @[(ids[0], "queued")]
          # Nothing reached the stranger's child.
          check not fileExists(name & ".forked-got")
          fixture.dropLock(aFd)

  suite "the holder handoff, review round 11":
    test "a_zombie_connector_whose_child_keeps_the_connection_is_refused":
      # (The reviewer's case, review of 802dfc3..c7904f2.) A helper P (it
      # never reaps) forks Q; Q connects, forks R, which keeps the
      # connection, and exits: a zombie, its connection still open. It is
      # refused (on Linux, its pidfd polls readable while the connection
      # is open: "... the connection it opened is still held by another
      # process"), nothing reaches R, and the real next hook still adopts.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"),
        builderLog = fixture.root / "builder.log")
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (aFd, ids) = fixture.queueBehind(["b"])
      discard fixture.acceptRemote()
      sleep(300)
      let firstPid = fixture.hook.process.processID
      # SIGSTOP/SIGCONT to a hook this test started (see round 6).
      discard kill(Pid(firstPid), SIGSTOP)
      let name = fixture.testHandoffName()
      let outPath = fixture.root / "zombie.out"
      var parent = startProcess(getAppFilename(), args = ["zombie-parent",
        name, outPath, "fork"], options = {})
      var zombie = 0
      defer:
        if zombie > 0: discard kill(Pid(-zombie), SIGKILL) # R, with Q's group
        parent.kill()
        discard parent.waitForExit(3000)
        parent.close()
      for _ in 0 ..< 50:
        if fileExists(outPath):
          let text = readFile(outPath).strip()
          if text.len > 0:
            zombie = parseInt(text)
            break
        sleep(100)
      check zombie > 0
      when defined(linux):
        var state = ' '
        for _ in 0 ..< 50:
          try:
            let stat = readFile("/proc" / $zombie / "stat")
            state = stat[stat.rfind(')') + 2]
          except CatchableError:
            state = '?'
          if state == 'Z': break
          sleep(100)
        check state == 'Z'
      else:
        sleep(1000)
      discard kill(Pid(firstPid), SIGCONT)
      sleep(500)
      var previous = fixture.nextHook()
      defer: endRun(previous)
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      discard previous.readAvailable(500)
      check previous.runHas("connected to the holder handoff socket; refused")
      when defined(linux):
        check previous.runHas("the connection it opened is still held")
      check fixture.transcriptHas("adopted 1 queued holder")
      check fixture.leaseIds("b") == @[(ids[0], "queued")]
      check not fileExists(name & ".forked-got")
      fixture.dropLock(aFd)

    for (mode, noPidfd) in [("handover", false), ("handover", true),
                            ("child-sends", false), ("handover-shut", false),
                            ("handover-shut", true)]:
      if noPidfd and not defined(linux): continue
      let shutPart = if mode == "handover-shut": "shut_" else: ""
      let peerPart =
        if mode != "child-sends": "connector_handed_the_connection_on"
        else: "strangers_child_used_the_connection"
      let pidfdPart = if noPidfd: "_without_a_pidfd" else: ""
      test "a_peer_whose_" & shutPart & peerPart & "_is_refused" & pidfdPart:
        # handover: a child of the worker (this test starts it) connects,
        # forks R, which keeps the connection, closes its own copy and
        # stays running: the pid the kernel reports names a child of the
        # worker that does NOT hold the other end of this connection, the
        # stand-in for a pid given to another process. Refused ("does not
        # hold the other end of this connection"), nothing reaches R, and
        # the real next hook adopts. `_without_a_pidfd`: the same through
        # the pid-based path (TEST-ONLY KNOB, JUSTIFIED:
        # `RUNQUOTA_NIX_HOOK_TEST_NO_PIDFD`, the daemon's environment, acts
        # as a kernel below 6.5 so the path runs on this host).
        # child-sends: a stranger (not a child of the worker) connects and
        # stays; its child sends a byte first and keeps the connection
        # (darwin then reports the child as the peer). Refused as not a
        # child of the worker, and the real next hook adopts.
        var fixture: Fixture
        defer: fixture.finish()
        fixture.startDaemon(cpus = 2)
        fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold") &
          (if noPidfd: @[(TestNoPidfdEnvVar, "1")] else: @[]),
          builderLog = fixture.root / "builder.log")
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (aFd, ids) = fixture.queueBehind(["b"])
        discard fixture.acceptRemote()
        sleep(300)
        let firstPid = fixture.hook.process.processID
        # SIGSTOP/SIGCONT to a hook this test started (see round 6).
        discard kill(Pid(firstPid), SIGSTOP)
        let name = fixture.testHandoffName()
        var helper = 0
        var direct: Process = nil
        if mode != "child-sends":
          direct = startProcess(getAppFilename(), args = [
            "handoff-connect-fork", name, mode], options = {})
          helper = direct.processID
        else:
          helper = fixture.startDetached(["handoff-connect-fork", name, mode],
            fixture.root / "forker.out")
        # THE HELPER AND ITS CHILD, KILLED: its process group.
        defer:
          discard kill(Pid(-helper), SIGKILL)
          if direct != nil:
            discard direct.waitForExit(3000)
            direct.close()
        for _ in 0 ..< 50:
          if fileExists(name & ".forker-ready"): break
          sleep(100)
        check fileExists(name & ".forker-ready")
        sleep(300)
        discard kill(Pid(firstPid), SIGCONT)
        sleep(500)
        var previous = fixture.nextHook()
        defer: endRun(previous)
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (b, _) = fixture.writeDrv("b")
        check fixture.ask(b, willing = true) == "postpone"
        discard previous.readAvailable(500)
        let reason = if mode != "child-sends":
                       "does not hold the other end of this connection"
                     else: "is not a child of this hook's worker"
        check previous.runHas(reason)
        if not previous.runHas(reason):
          for line in previous.transcript: checkpoint("previous | " & line)
        if mode != "child-sends":
          for _ in 0 ..< 80:
            if fileExists(name & ".forked-checked"): break
            sleep(100)
          check fileExists(name & ".forked-checked")
        check fixture.transcriptHas("adopted 1 queued holder")
        check fixture.leaseIds("b") == @[(ids[0], "queued")]
        check not fileExists(name & ".forked-got")
        fixture.dropLock(aFd)

  suite "the holder handoff, review round 12":
    test "a_previous_hook_that_fails_the_full_check_gets_no_ok":
      # The next hook's look at the previous hook right after it connects
      # cannot see who holds the other end (nobody does before the accept);
      # its full check before `ok` must. Here a child of the worker listens
      # (it passes the first look), accepts, hands the connection to its
      # own child R and closes its copy; R sends a well-formed record and
      # the end. The next hook refuses (on Linux the listener no longer
      # holds the connection; on darwin R, which used it last, is not a
      # child of the worker), says no `ok`, and adopts nothing.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      let name = fixture.testHandoffName()
      var server = startProcess(getAppFilename(),
        args = ["handoff-serve-bad", name, "handover"],
        options = {poStdErrToStdOut})
      defer:
        # THE SERVER AND ITS CHILD, KILLED: R's pid, from the server.
        if fileExists(name & ".handed"):
          try: discard kill(Pid(parseInt(readFile(name & ".handed"))),
                            SIGKILL)
          except ValueError: discard
        try:
          server.kill()
          discard server.waitForExit(5000)
          server.close()
        except CatchableError:
          discard
      var reader = LineReader(fd: cint(server.outputHandle), limit: 4096)
      var line = ""
      check reader.readLine(5000, line) == 1 and line == "serving"
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"))
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      check fixture.settle(a) == "decline"
      check not fixture.transcriptHas("adopted ")
      check fixture.transcriptHas("no holders adopted")
      sleep(500)
      check not fileExists(name & ".ok")
      fixture.dropLock(aFd)

    when defined(linux):
      for withPidfd in [false, true]:
        test "without_unix_diag_" & (if withPidfd:
          "a_pidfd_alone_identifies_the_next_hook" else:
          "and_without_a_pidfd_the_next_hook_is_refused"):
        # TEST-ONLY KNOBS, JUSTIFIED: `RUNQUOTA_NIX_HOOK_TEST_NO_UNIX_DIAG`
          # (and, for the refusal, `RUNQUOTA_NIX_HOOK_TEST_NO_PIDFD`), the
          # daemon's environment, act as a kernel built without unix_diag
          # (and below 6.5). With a pidfd the next hook is identified by it
          # alone and adopts; with neither, it cannot be identified: the
          # previous hook refuses it and keeps listening, and the queued
          # holder is not handed on.
          var fixture: Fixture
          defer: fixture.finish()
          fixture.startDaemon(cpus = 2)
          fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold") &
            @[(TestNoUnixDiagEnvVar, "1")] &
            (if withPidfd: @[] else: @[(TestNoPidfdEnvVar, "1")]),
            builderLog = fixture.root / "builder.log")
          fixture.send(remotePreamble("local?real=" & fixture.root / "store",
            cores = 2, maxJobs = 4))
          let (aFd, ids) = fixture.queueBehind(["b"])
          discard fixture.acceptRemote()
          sleep(300)
          var previous = fixture.nextHook()
          defer: endRun(previous)
          fixture.send(remotePreamble("local?real=" & fixture.root / "store",
            cores = 2, maxJobs = 4))
          let (b, _) = fixture.writeDrv("b")
          check fixture.ask(b, willing = true) == "postpone"
          discard previous.readAvailable(500)
          if withPidfd:
            check fixture.transcriptHas("adopted 1 queued holder")
            check fixture.leaseIds("b") == @[(ids[0], "queued")]
          else:
            check previous.runHas("cannot be identified (no unix_diag")
            check not fixture.transcriptHas("adopted ")
          fixture.dropLock(aFd)

      test "a_half_closed_connection_is_never_sent_to":
        # Without unix_diag but with a pidfd (TEST-ONLY KNOB,
        # `RUNQUOTA_NIX_HOOK_TEST_NO_UNIX_DIAG`), who holds the other end
        # cannot be seen; the pidfd pins the connector. A child of the worker
        # connects, forks R, which shuts down its writing (shutdown(2)
        # SHUT_WR: it still receives), and closes its own copy. The
        # connection reads as hung up, so nothing is sent on it: the
        # previous hook spends its attempt and ends its queued holder, and R
        # receives nothing.
        var fixture: Fixture
        defer: fixture.finish()
        fixture.startDaemon(cpus = 2)
        fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold") &
          @[(TestNoUnixDiagEnvVar, "1")],
          builderLog = fixture.root / "builder.log")
        fixture.send(remotePreamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (aFd, ids) = fixture.queueBehind(["b"])
        discard fixture.acceptRemote()
        sleep(300)
        let firstPid = fixture.hook.process.processID
        # SIGSTOP/SIGCONT to a hook this test started (see round 6).
        discard kill(Pid(firstPid), SIGSTOP)
        let name = fixture.testHandoffName()
        var direct = startProcess(getAppFilename(), args = [
          "handoff-connect-fork", name, "handover-shut"], options = {})
        let helper = direct.processID
        # THE HELPER AND ITS CHILD, KILLED: its process group.
        defer:
          discard kill(Pid(-helper), SIGKILL)
          discard direct.waitForExit(3000)
          direct.close()
        for _ in 0 ..< 50:
          if fileExists(name & ".forker-ready"): break
          sleep(100)
        check fileExists(name & ".forker-ready")
        sleep(300)
        discard kill(Pid(firstPid), SIGCONT)
        for _ in 0 ..< 80:
          if fileExists(name & ".forked-checked"): break
          sleep(100)
        check fileExists(name & ".forked-checked")
        check not fileExists(name & ".forked-got")
        # The attempt was spent: the old request is gone.
        var gone = false
        for _ in 0 ..< 30:
          var seen = false
          for (id, _) in fixture.leaseIds("b"):
            if id == ids[0]: seen = true
          if not seen:
            gone = true
            break
          sleep(100)
        check gone
        fixture.dropLock(aFd)

  suite "the holder handoff, review round 13":
    test "a_previous_hook_that_hangs_up_before_the_ok_gets_none":
      # A child of the worker listens (it passes every check, holding the
      # connection it accepted), sends a well-formed record and the end,
      # then shuts down its writing and stays. The next hook says no `ok`
      # to a previous hook that has hung up, and adopts nothing.
      var fixture: Fixture
      defer: fixture.finish()
      fixture.startDaemon(cpus = 2)
      let name = fixture.testHandoffName()
      var server = startProcess(getAppFilename(),
        args = ["handoff-serve-bad", name, "halfclose"],
        options = {poStdErrToStdOut})
      defer:
        try:
          server.kill()
          discard server.waitForExit(5000)
          server.close()
        except CatchableError:
          discard
      var reader = LineReader(fd: cint(server.outputHandle), limit: 4096)
      var line = ""
      check reader.readLine(5000, line) == 1 and line == "serving"
      fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold"))
      fixture.send(remotePreamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      check fixture.settle(a) == "decline"
      check not fixture.transcriptHas("adopted ")
      check fixture.transcriptHas("has closed the connection")
      sleep(500)
      check not fileExists(name & ".ok")
      fixture.dropLock(aFd)

    when defined(linux):
      for probeFails in [false, true]:
        test "a_connector_in_another_network_namespace_is_refused" &
            (if probeFails: "_even_when_the_probe_fails" else: ""):
          # (After the reviewer's probe, review of bc6e6c7..d586b82.) A child
          # of the worker in a network namespace of its own (`unshare -rn`: a
          # user namespace mapping root to this user, and a new network
          # namespace; the same uid on the host) connects, forks R, which
          # keeps the connection, and closes its own copy. Its socket lives in
          # its namespace, where the hook's unix_diag cannot see it (ENOENT,
          # although unix_diag is present): it cannot be identified, it is
          # refused, nothing reaches R, and the real next hook adopts.
          # ANOTHER NAMESPACE, HOW: util-linux `unshare -rn`, which needs
          # unprivileged user namespaces (a prerequisite).
          let (probeOut, probeCode) = execCmdEx("unshare -rn true")
          prerequisite probeCode == 0,
            "cannot make a user and network namespace: " & probeOut
          var fixture: Fixture
          defer: fixture.finish()
          fixture.startDaemon(cpus = 2)
          # `_even_when_the_probe_fails` (TEST-ONLY KNOB,
          # `RUNQUOTA_NIX_HOOK_TEST_UNIX_DIAG_PROBE_FAILS`): the hook's
          # question about its own socket pair fails (ENOBUFS), so nothing is
          # known about unix_diag; still refused, but as "could not be
          # identified", not as another namespace.
          fixture.startHook(extraEnv = fixture.handoffEnv("accept-hold") &
            (if probeFails: @[(TestUnixDiagProbeFailsEnvVar, "1")] else: @[]),
            builderLog = fixture.root / "builder.log")
          fixture.send(remotePreamble("local?real=" & fixture.root / "store",
            cores = 2, maxJobs = 4))
          let (aFd, ids) = fixture.queueBehind(["b"])
          discard fixture.acceptRemote()
          sleep(300)
          let firstPid = fixture.hook.process.processID
          # SIGSTOP/SIGCONT to a hook this test started (see round 6).
          discard kill(Pid(firstPid), SIGSTOP)
          let name = fixture.testHandoffName()
          var direct = startProcess(findExe("unshare"), args = ["-rn",
            getAppFilename(), "handoff-connect-fork", name, "handover"],
            options = {})
          let helper = direct.processID # unshare execs the helper in place
                                        # THE HELPER AND ITS CHILD, KILLED: its process group.
          defer:
            discard kill(Pid(-helper), SIGKILL)
            discard direct.waitForExit(3000)
            direct.close()
          for _ in 0 ..< 50:
            if fileExists(name & ".forker-ready"): break
            sleep(100)
          check fileExists(name & ".forker-ready")
          sleep(300)
          discard kill(Pid(firstPid), SIGCONT)
          sleep(500)
          var previous = fixture.nextHook()
          defer: endRun(previous)
          fixture.send(remotePreamble("local?real=" & fixture.root / "store",
            cores = 2, maxJobs = 4))
          let (b, _) = fixture.writeDrv("b")
          check fixture.ask(b, willing = true) == "postpone"
          discard previous.readAvailable(500)
          if probeFails:
            check previous.runHas("its socket cannot be named")
            check not previous.runHas("another network namespace")
          else:
            check previous.runHas("its socket is in another network namespace")
          check fixture.transcriptHas("adopted 1 queued holder")
          check fixture.leaseIds("b") == @[(ids[0], "queued")]
          for _ in 0 ..< 80:
            if fileExists(name & ".forked-checked"): break
            sleep(100)
          check fileExists(name & ".forked-checked")
          check not fileExists(name & ".forked-got")
          fixture.dropLock(aFd)


when not (defined(linux) or defined(macosx)):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_nix_build_hook_protocol", "Linux and macOS",
    "the hook is built only on POSIX, and its requester lookup and release probe exist on Linux and darwin")
