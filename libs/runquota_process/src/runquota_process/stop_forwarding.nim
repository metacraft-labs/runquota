## A LAUNCHER'S STOP SIGNALS, FORWARDED TO ITS COMMAND AND TO NOBODY ELSE.
##
## A launcher that forwards SIGTERM, SIGHUP or SIGINT to the command it
## started (`runquota run`, `runquota acquire`) forwards by number: `kill`
## to the command's pid, or to the negative of its process group. Once the
## command's root is REAPED that number is free, and the kernel may give it
## to an unrelated process at any moment. A forward after the reap could
## then stop a stranger.
##
## THE RULE: forwarding ends BEFORE the reap. `LaunchedProcess.beforeReap`
## is called by the wait that reaps the root after the root has exited
## (`waitid` with `WNOWAIT` leaves it a zombie, so its number is still
## taken) and before the reaping `wait4`. Set it to `endForwarding`.
## `endForwarding` clears the targets and then waits until a handler that
## read a target before the clear has finished its `kill`, which still
## reaches the zombie. A signal after that is kept as pending and goes
## nowhere. One mechanism for the pid and the group, on Linux and macOS
## (a pidfd would cover neither the group nor macOS).
##
## USE, from a launcher:
##
##   signal(SIGTERM, forwardStop)        # SIGINT to the group: forwardStopToGroup
##   var child = launchForwarding(spec)  # runquota_process: launch, hook, targets
##   let completion = child.waitForCompletion()
##
## `launchForwarding` is the only launcher code that sets `beforeReap` or
## calls `forwardStopTo` (a source test holds it so).
##
## Everything here is async-signal-safe: plain integers, atomic loads and
## stores, and `kill(2)`.

when defined(posix):
  import std/posix

  var pidTarget: cint
    ## The pid stop signals go to, or 0.
  var groupTarget: cint
    ## The process group `forwardStopToGroup` signals, or 0.
  var pending: cint
    ## A stop signal that found no target, or 0.
  var pendingForGroup: cint
    ## 1 when `pending` was kept by `forwardStopToGroup`.
  var inFlight: int32
    ## Handlers between reading a target and finishing their `kill`.
  var sentCount: int32
    ## How many signals were forwarded (`stopsSentForTests`).
  var stopArrivedNs: int64
    ## CLOCK_MONOTONIC, in nanoseconds, when the first SIGTERM or SIGHUP
    ## reached a forwarding handler, or 0. The start of a launcher's stop
    ## grace (`stopArrivedMonoNs`): after it, the launch's own leaf is ended.

  var hangupNotAStop: int32
    ## 1 when a SIGHUP is passed on but is no stop of the launcher: `run`
    ## started under `nohup` (`setHangupNotAStop`).

  proc setHangupNotAStop*(notAStop: bool) =
    ## A launcher that was started with SIGHUP ignored (`nohup`) and still
    ## passes a SIGHUP on (to a command that ignores it too) says so here: a
    ## SIGHUP then starts no stop grace, and the command runs on.
    atomicStoreN(addr hangupNotAStop, int32(ord(notAStop)), ATOMIC_SEQ_CST)

  proc noteStop(sig: cint) =
    ## Records the first SIGTERM or SIGHUP. `clock_gettime` is
    ## async-signal-safe (signal-safety(7)).
    if sig == SIGHUP and atomicLoadN(addr hangupNotAStop, ATOMIC_SEQ_CST) == 1:
      return
    if sig == SIGTERM or sig == SIGHUP:
      if atomicLoadN(addr stopArrivedNs, ATOMIC_SEQ_CST) == 0:
        var ts: Timespec
        if clock_gettime(CLOCK_MONOTONIC, ts) == 0:
          let ns = max(1'i64, int64(ts.tv_sec) * 1_000_000_000'i64 +
            int64(ts.tv_nsec))
          var expected = 0'i64
          discard atomicCompareExchangeN(addr stopArrivedNs, addr expected,
            ns, false, ATOMIC_SEQ_CST, ATOMIC_SEQ_CST)

  proc forwardTo(which: ptr cint; negate: bool; sig: cint) =
    noteStop(sig)
    discard atomicAddFetch(addr inFlight, 1, ATOMIC_SEQ_CST)
    let t = atomicLoadN(which, ATOMIC_SEQ_CST)
    if t > 0:
      discard kill(Pid(if negate: -t else: t), sig)
      discard atomicAddFetch(addr sentCount, 1, ATOMIC_SEQ_CST)
    else:
      atomicStoreN(addr pendingForGroup, cint(ord(negate)), ATOMIC_SEQ_CST)
      atomicStoreN(addr pending, sig, ATOMIC_SEQ_CST)
    discard atomicSubFetch(addr inFlight, 1, ATOMIC_SEQ_CST)

  proc forwardStop*(sig: cint) {.noconv.} =
    ## A signal handler: `sig` to the command's pid, or kept as pending when
    ## there is none (before the launch, or after `endForwarding`).
    forwardTo(addr pidTarget, false, sig)

  proc forwardStopToGroup*(sig: cint) {.noconv.} =
    ## A signal handler: `sig` to the command's process group, or kept as
    ## pending when there is none.
    forwardTo(addr groupTarget, true, sig)

  proc keepStop*(sig: cint) {.noconv.} =
    ## A signal handler that never sends: keeps `sig` as pending while there
    ## is no pid target and nothing is pending yet. For a keyboard signal
    ## (SIGINT, SIGQUIT) a terminal has already sent to the command's group:
    ## a launcher must not send it a second time, but must still not start a
    ## command it was told to stop.
    if atomicLoadN(addr pidTarget, ATOMIC_SEQ_CST) == 0 and
        atomicLoadN(addr pending, ATOMIC_SEQ_CST) == 0:
      atomicStoreN(addr pendingForGroup, 0, ATOMIC_SEQ_CST)
      atomicStoreN(addr pending, sig, ATOMIC_SEQ_CST)

  proc forwardStopTo*(pid: int; group = 0) =
    ## Makes `pid` and `group` the targets. GROUP 0 MEANS THE PID ONLY:
    ## `forwardStopToGroup` then keeps its signal as pending. REFUSED, and
    ## stored as 0: the launcher's own pid and its own group, so no caller
    ## can signal itself. A SIGNAL KEPT BEFORE THEY EXISTED is sent now, to
    ## the target its handler names: one kept by `forwardStopToGroup` to the
    ## whole group (to the pid when there is no group), one kept by
    ## `forwardStop` to the pid.
    let g = if group > 0 and Pid(group) != getpgrp(): group else: 0
    let p = if pid > 0 and Pid(pid) != getpid(): pid else: 0
    atomicStoreN(addr groupTarget, cint(g), ATOMIC_SEQ_CST)
    atomicStoreN(addr pidTarget, cint(p), ATOMIC_SEQ_CST)
    let early = atomicLoadN(addr pending, ATOMIC_SEQ_CST)
    if early != 0:
      if atomicLoadN(addr pendingForGroup, ATOMIC_SEQ_CST) != 0 and g > 0:
        discard kill(Pid(-g), early)
      elif p > 0:
        discard kill(Pid(p), early)

  proc endForwarding*() {.nimcall, gcsafe, raises: [].} =
    ## No target from here on; returns once no handler is still sending to
    ## one. The `beforeReap` of a `LaunchedProcess`. Safe to call more than
    ## once: `runquota run` also calls it first when it ends a command whose
    ## lease the daemon did not answer, and the reap then calls it again.
    atomicStoreN(addr pidTarget, 0, ATOMIC_SEQ_CST)
    atomicStoreN(addr groupTarget, 0, ATOMIC_SEQ_CST)
    while atomicLoadN(addr inFlight, ATOMIC_SEQ_CST) != 0:
      cpuRelax()

  proc stopArrivedMonoNs*(): int64 =
    ## When the first SIGTERM or SIGHUP reached a forwarding handler
    ## (CLOCK_MONOTONIC nanoseconds), or 0: a launcher's stop grace starts
    ## there.
    atomicLoadN(addr stopArrivedNs, ATOMIC_SEQ_CST)

  proc pendingStop*(): cint =
    ## The stop signal that found no target, or 0.
    atomicLoadN(addr pending, ATOMIC_SEQ_CST)

  proc stopTargetForTests*(): (int, int) =
    (int(atomicLoadN(addr pidTarget, ATOMIC_SEQ_CST)),
     int(atomicLoadN(addr groupTarget, ATOMIC_SEQ_CST)))

  proc stopsSentForTests*(): int =
    int(atomicLoadN(addr sentCount, ATOMIC_SEQ_CST))

  proc resetStopForTests*() =
    ## No targets, nothing pending, nothing counted.
    endForwarding()
    atomicStoreN(addr pending, 0, ATOMIC_SEQ_CST)
    atomicStoreN(addr pendingForGroup, 0, ATOMIC_SEQ_CST)
    atomicStoreN(addr sentCount, 0, ATOMIC_SEQ_CST)
    atomicStoreN(addr stopArrivedNs, 0, ATOMIC_SEQ_CST)
    atomicStoreN(addr hangupNotAStop, 0, ATOMIC_SEQ_CST)
