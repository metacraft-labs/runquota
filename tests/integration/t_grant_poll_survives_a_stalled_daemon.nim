## A bounded grant poll survives a daemon that stops draining its socket.
##
## WHY THIS EXISTS. A ~4 h build on a host at load ~180 failed an action
## that was queued for its grant with "runquota inline grant polling failed:
## RQSP frame write timed out", although the action had never started.
## `pollNextGrantBounded` sends a fresh
## `GrantNext` with the same short bound it reads with. When the daemon was
## not draining its socket for that long, the write timed out before a byte
## was sent and the client raised -- although nothing was written, the stream
## was intact, and the next poll could simply have sent the request.
##
## Two clauses are held here, both against a REAL daemon:
##
## * a `GrantNext` that cannot be written within the bound, with nothing
##   sent, is reported as a timed-out poll (`grantPollTimeout`, with
##   `writeDeferred`), not raised; no request is left parked or in flight,
##   and once the daemon drains the next poll sends it and gets the decision;
## * a bounded status probe (`daemonStatus(timeoutMs)`, the liveness probe a
##   waiting caller runs after a quiet poll) that times out WAITING FOR THE
##   ANSWER gives back its in-flight slot. It used to keep it, so a silence
##   of `maxInflightRequests` probes (about 48 s at reprobuild's 1.5 s probe
##   interval) used up the limit, and the first `GrantNext` after the daemon
##   recovered was refused with "in-flight request limit exceeded" -- the
##   same failure as above, reached by waiting a little longer.
##
## HOW THE STALL IS MADE, WITHOUT A HOOK IN THE DAEMON. The daemon is
## stopped with `SIGSTOP`. The client's send buffer is shrunk (`SO_SNDBUF`)
## and filled with `LeaseObservation` frames for the client's own running
## lease: real, one-way protocol frames that the daemon reads and folds in
## once it runs again, and that it never answers. Each is a few dozen bytes,
## so the kernel takes it whole or not at all, and a filler that does not fit
## leaves no partial frame behind. `SIGCONT` then lets the daemon drain them.
##
## A PRIVATE DAEMON, ALWAYS (`tests/support/private_daemon_fixture`): an
## explicit `--socket` in a scratch `0700` directory under
## `RUNQUOTA_ENDPOINT_SCOPE=private`. The only process signalled is the
## daemon this file started.
##
## NO MOCKS. The built `runquotad`, a real socket, real signals and the
## client library under test.

when defined(posix):
  import std/[monotimes, os, osproc, posix, strutils, tables, times, unittest]
  import std/net except Socket

  import runquota_core
  import runquota_ipc
  import runquota_protocol
  import runquota_client
  import private_daemon_fixture

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    MiB = 1024'u64 * 1024'u64
    PollBoundMillis = 20
      ## The bound reprobuild's scheduler passes for one inline grant poll.
    RecoveryMillis = 60_000
      ## How long a resumed daemon may take to drain and answer, on a loaded
      ## shared host.
    FillerRequestBase = 1'u64 shl 40
      ## Request ids for the filler frames, far from the client's own, so a
      ## filler can never be mistaken for one of its requests.

  proc setClientPolicy(): tuple[had: bool, value: string] =
    ## The in-process client reads its endpoint policy from the environment.
    result = (existsEnv("RUNQUOTA_ENDPOINT_SCOPE"),
      getEnv("RUNQUOTA_ENDPOINT_SCOPE"))
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")

  proc restoreClientPolicy(saved: tuple[had: bool, value: string]) =
    if saved.had: putEnv("RUNQUOTA_ENDPOINT_SCOPE", saved.value)
    else: delEnv("RUNQUOTA_ENDPOINT_SCOPE")

  proc signalDaemon(daemon: Process; sig: cint) =
    ## Only ever a daemon this test started and still owns.
    prerequisite posix.kill(Pid(daemon.processID), sig) == 0,
      "cannot signal the daemon: " & $strerror(errno)

  proc stopDaemon(daemon: Process) =
    ## `SIGSTOP`, and wait until the daemon really is stopped. `kill` returns
    ## once the signal is queued, and a daemon running on another CPU can
    ## still answer a request in between -- which made a "silent" probe
    ## answered. The daemon is this process's child, so `waitpid` with
    ## `WUNTRACED` reports the stop; it consumes only that stop report, not
    ## the exit status `osproc` reaps later.
    daemon.signalDaemon(SIGSTOP)
    let deadline = getMonoTime() + initDuration(milliseconds = RecoveryMillis)
    while getMonoTime() < deadline:
      var status: cint
      let waited = waitpid(Pid(daemon.processID), status, WNOHANG or WUNTRACED)
      prerequisite waited >= 0, "cannot wait for the daemon to stop: " &
        $strerror(errno)
      if waited == Pid(daemon.processID):
        prerequisite WIFSTOPPED(status), "the daemon exited instead of stopping"
        return
      sleep(1)
    prerequisite false, "the daemon did not stop within " & $RecoveryMillis &
      " ms of SIGSTOP"

  proc fillSendBuffer(client: var RunQuotaClient; session: SessionId;
                      lease: LeaseId): int =
    ## Fills the client's send buffer with one-way observation frames until
    ## one no longer fits within a short bound. Returns how many fitted.
    var size = cint(4096)
    prerequisite setsockopt(client.connection.socket.getFd(), SOL_SOCKET,
      SO_SNDBUF, addr size, SockLen(sizeof(size))) == 0,
      "cannot shrink the client's send buffer"
    for i in 0 ..< 100_000:
      let frame = encodeFrame(rqLeaseObservation, FrameFlagRequest,
        FillerRequestBase + uint64(i), encodeLeaseObservation(
          LeaseObservationMessage(sessionId: session, leaseId: lease,
            cpuMilliPct: 0, rssBytes: 0,
            sampledAtUnixMillis: uint64(epochTime() * 1000))))
      var problem: Diagnostic
      if not client.connection.sendFrame(frame, problem, 50):
        return i
    raise newException(IOError, "the send buffer never filled")

  proc pollUntilFrame(session: var RunQuotaSession): GrantPollFrame =
    let deadline = getMonoTime() + initDuration(milliseconds = RecoveryMillis)
    while getMonoTime() < deadline:
      result = session.pollNextGrantBounded(200)
      if result.kind == grantPollFrame:
        return
      sleep(10)
    raise newException(IOError, "no GrantNext answer within " &
      $RecoveryMillis & " ms of the daemon resuming")

  proc awaitGrant(session: var RunQuotaSession; candidate: uint64):
      RunQuotaLease =
    let deadline = getMonoTime() + initDuration(milliseconds = RecoveryMillis)
    while getMonoTime() < deadline:
      let polled = session.pollNextGrantBounded(200)
      if polled.kind == grantPollFrame:
        for decision in polled.decisions:
          if decision.clientCandidateId == candidate and
              decision.lease.active and not decision.queued:
            return decision.lease
      sleep(10)
    raise newException(IOError, "candidate " & $candidate &
      " was not granted within " & $RecoveryMillis & " ms")

  template withQueuedWaiter(prefix: string; body: untyped) =
    ## A private daemon with one CPU slot, a session holding it (candidate
    ## 1, `holder`) and a second candidate queued behind it (2, `waiter`).
    ## Injects `daemon`, `client`, `session`, `holder` and `stopped`.
    let saved = setClientPolicy()
    defer: restoreClientPolicy(saved)
    let root = scratchDir(prefix)
    defer: removeDir(root)
    let socket = root / "d.sock"
    let env = privateEnv(socket)
    let daemon {.inject.} = launchOwned(root, socket, env,
      daemonArgs(root, socket, ["--cpu-milli", "1000",
        "--memory-bytes", $(8'u64 * GiB)]))
    var stopped {.inject.} = false
    defer:
      # A stopped daemon cannot act on SIGTERM; resume it first.
      if stopped:
        try: daemon.signalDaemon(SIGCONT)
        except CatchableError: discard
      stopOwned(daemon)
    var client {.inject.} = connect(endpointForPath(socket),
      "t_grant_poll_survives_a_stalled_daemon")
    defer: client.close()
    var session {.inject.} = client.registerSession("grant-poll-stall", "1")
    let held = session.offerCandidates([toCandidate(1'u64,
      resourceRequest("holder", milliCpu(1000), bytes(64'u64 * MiB)))])
    prerequisite held.len == 1 and not held[0].queued and
      held[0].lease.active, "the holder was not granted at once"
    var holder {.inject.} = held[0].lease
    let waiting = session.offerCandidates([toCandidate(2'u64,
      resourceRequest("waiter", milliCpu(1000), bytes(64'u64 * MiB)))])
    prerequisite waiting.len == 1 and waiting[0].queued,
      "the waiter did not queue behind the holder"
    body

  suite "a bounded grant poll against a daemon that stops draining":
    test "an unwritable GrantNext is a quiet poll, and is sent once the daemon drains":
      withQueuedWaiter("rqgw"):
        stopped = true
        daemon.stopDaemon()
        let filled = fillSendBuffer(client, session.id, holder.id)
        checkpoint "filler frames that fitted: " & $filled
        let inflightBefore = client.inflightRequestIds.len
        let requestIdBefore = client.nextRequestId
        var polled: GrantPollFrame
        var raised = ""
        try:
          polled = session.pollNextGrantBounded(PollBoundMillis)
        except RunQuotaClientError as err:
          raised = err.msg
        # THE DEFECT: "RQSP frame write timed out", raised.
        check raised == ""
        check polled.kind == grantPollTimeout
        check polled.writeDeferred
        # Positive control: the client really tried to send a request, and
        # it really could not.
        check client.nextRequestId > requestIdBefore
        check "write timed out" in client.lastDiagnostic.message
        # Nothing was sent, so nothing waits for an answer.
        check session.pendingGrantRequestId == 0'u64
        check client.inflightRequestIds.len == inflightBefore
        # Still stopped: still a quiet poll, as often as it is asked.
        raised = ""
        try:
          polled = session.pollNextGrantBounded(PollBoundMillis)
        except RunQuotaClientError as err:
          raised = err.msg
        check raised == ""
        check polled.kind == grantPollTimeout
        daemon.signalDaemon(SIGCONT)
        stopped = false
        # The daemon drains the fillers, and the next poll's GrantNext is
        # answered: the waiter is still queued behind the holder.
        let answered = session.pollUntilFrame()
        for decision in answered.decisions:
          check not (decision.clientCandidateId == 2'u64 and
            decision.lease.active and not decision.queued)
        holder.release()
        var waiter = session.awaitGrant(2'u64)
        check waiter.active
        waiter.release()
        session.closeSession()

    test "liveness probes that time out give back their in-flight slots":
      withQueuedWaiter("rqgp"):
        stopped = true
        daemon.stopDaemon()
        let limit = int(client.flow.maxInflightRequests)
        prerequisite limit > 0, "the daemon announced no in-flight limit"
        var silent = 0
        var refusedLocally = 0
        for _ in 0 ..< limit + 4:
          try:
            discard client.daemonStatus(timeoutMs = 30)
          except RunQuotaClientError:
            inc silent
            if "in-flight request limit" in client.lastDiagnostic.message:
              inc refusedLocally
        check silent == limit + 4
        # THE DEFECT: each timed-out probe kept its slot, so the last four
        # were refused before they were sent and the limit stayed used up.
        check refusedLocally == 0
        check client.inflightRequestIds.len == 0
        daemon.signalDaemon(SIGCONT)
        stopped = false
        # The late status answers arrive first and are dropped; the
        # GrantNext after them is sent and answered.
        discard session.pollUntilFrame()
        holder.release()
        var waiter = session.awaitGrant(2'u64)
        check waiter.active
        waiter.release()
        session.closeSession()
        check client.responseBuffer.len == 0

when not defined(posix):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_grant_poll_survives_a_stalled_daemon", "POSIX",
    "it stops a private runquotad with SIGSTOP and shrinks a Unix-domain socket's send buffer")
