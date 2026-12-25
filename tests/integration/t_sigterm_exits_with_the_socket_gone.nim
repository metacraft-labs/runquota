## `kill -TERM` must reach the exit WHEN THE SOCKET FILE IS NO LONGER THERE.
##
## THE DEFECT THIS EXISTS FOR, and it is not the one `t_sigterm_drains_before
## _exit` pins. That file asserts the orderly shutdown runs at all; this one
## asserts it can be STARTED on a daemon whose rendezvous state has been
## deleted underneath it, which is the ordinary condition of every orphaned
## `runquotad` on a build host.
##
## HOW THE WAKE USED TO WORK. A SIGTERM handler may call only
## async-signal-safe functions, so it records the request and writes one byte
## to a pipe; a waker thread parked on that pipe then opens ONE CONNECTION TO
## THE DAEMON'S OWN SOCKET, which makes the blocked `accept` return so the
## accept loop can look at the flag and break into `serve`'s `finally`.
##
## AND AN AF_UNIX `connect` NAMES THE ENDPOINT BY PATH. Unlink the socket and
## the dial fails with ENOENT; `dialOwnEndpoint` ignores every failure by
## design, so the waker exits having woken nobody and the accept loop stays
## parked in a listening socket that is otherwise in perfect health. The
## handler ran -- SIGTERM is caught, neither blocked nor ignored -- and never
## reached the exit. Only SIGKILL ends such a process.
##
## WHY THAT IS THE COMMON CASE AND NOT THE EXOTIC ONE. An auto-started daemon
## outlives the caller that started it, and the caller's scratch directory is
## removed on its way out -- so the orphans that persist are exactly the ones
## whose socket is gone, which is exactly the population that could not be
## stopped politely. Measured on one x86_64-linux host: of 22 leaked
## `runquotad` processes, the five that ignored SIGTERM and needed SIGKILL
## were EXACTLY the five whose `--socket` path no longer existed, and the
## seventeen whose socket was intact all terminated cleanly.
##
## WHAT THE TWO CASES ASSERT, and why each is separate:
##
##   1. **The socket file alone is removed**, the rendezvous directory and
##      everything else left in place. This isolates the socket as the
##      discriminator: nothing else about the daemon's world has changed, so
##      a failure here is about the wake and about nothing else.
##   2. **The whole scratch tree is removed** -- rendezvous directory,
##      published stats table, host identity file and observation database
##      together. This is the field shape, and it extends the claim from "the
##      socket" to "any scratch state": the shutdown that follows the wake
##      must also tolerate the absence of every path it would tidy.
##   3. **A client keeps its connection open** across the SIGTERM, as a
##      `runquota run` does for as long as its command runs. Shutdown must
##      end that connection rather than wait for the client to hang up; on
##      a busy host there is always such a client, and waiting for it is
##      what made systemd SIGKILL the daemon at its stop timeout.
##   4. **The SIGTERM arrives the moment the socket appears**, while the
##      daemon is still starting. The endpoint is bound some way before the
##      handler is armed, and a SIGTERM in between used to take its default
##      disposition: exit 143 and the socket file left behind, so the next
##      daemon on that path refused it ("private RunQuota endpoint already
##      exists"). A supervisor stopping a daemon that has only just started,
##      and every test that starts a daemon and stops it at once, land there.
##      So this case asserts the opposite of the readiness rule below: it
##      signals at the bound socket on purpose, and requires exit 0 with the
##      socket gone.
##
## THE CLAUSE IN BOTH IS THE SAME ONE, and it is the strongest available: the
## daemon must reach `exit(0)` inside a bounded window. 0 is only reachable
## by returning from `serve`, so it says the accept loop broke AND the
## `finally` ran to completion. A daemon that never left `accept` is SIGKILLed
## when the window closes and reports 137 -- which is literally the field
## observation this file is about.
##
## NO MOCKS AND NO SEAMS. The real `runquotad` binary, a real AF_UNIX socket
## it bound itself, a real `unlink`, a real `SIGTERM` from `kill(2)`, and the
## process's own exit status as the verdict. The daemon's output is inherited
## rather than piped (`poParentStreams`): a pipe nobody drains is a second way
## for a shutdown to wedge, and a wedge introduced by the test's own plumbing
## would be indistinguishable from the defect. The cost is that the daemon's
## startup lines appear in this file's output, which is evidence rather than
## noise. The daemon's CPU pressure input is pinned to a zero-pressure file
## through its supported `--cpu-pressure-file` override, so the result does
## not depend on the shared host's load.
##
## READINESS IS A COMPLETED ROUND TRIP AND NOT A BOUND SOCKET, and the
## distinction is load-bearing rather than fastidious. The endpoint is bound
## several steps BEFORE the SIGTERM handler is armed and the accept loop
## starts. A signal sent in that window is held until the arming and then
## handled (case 4 asserts it), so the shutdown it starts never goes through
## the accept loop's wait at all: it exits from the flag check the loop
## makes before its first `accept`. Cases 1 to 3 are about that wait, so
## they must not signal before the loop has waited once. A served request is
## the only readiness signal that rules both out: the reply cannot exist
## unless the accept loop accepted the connection and a worker answered it,
## and both of those are downstream of the arming.
##
## AND THE READINESS ATTEMPT IS BOUNDED AS A WHOLE, by the test and not by
## the client. The public client bounds each control-frame read
## (`RUNQUOTA_HANDSHAKE_TIMEOUT_MS`), but a POSIX `connect(2)` blocks without
## limit -- a listener whose backlog is full parks it in the kernel -- and
## the writes are not bounded either. So each attempt runs in a forked child
## that reports every exchange it starts over a pipe, and this process is its
## watchdog: armed with the remaining original deadline, it SIGKILLs and
## reaps the child when that runs out, and readiness fails naming the
## exchange that was blocked. A daemon that accepts and then stalls is thus a
## red test at the deadline, not a job that hangs until CI kills it.
##
## THE ONE STAND-IN, AND WHY IT IS ALLOWED. The watchdog's control case
## cannot use the real daemon, which never stalls on demand. It uses a real
## AF_UNIX listener this test binds itself in a real rendezvous directory,
## with a backlog of zero and one connection already queued, so the next
## `connect(2)` parks in the kernel exactly as it would against a wedged
## daemon. It answers nothing because it is never reached: the claim it
## carries is only "a stalled attempt ends at the deadline", and the stall is
## the real kernel's. Linux only: XNU refuses a connect to a full backlog
## (`ECONNREFUSED`) instead of parking it, so the stall has no such form on
## macOS.
##
## AND THE DEADLINE BOUNDS THE READINESS VERDICT FROM BELOW TOO. A failure
## reported before the original bind budget has run out blames a daemon that
## still had time to serve. Both the watchdog and the retry loop around it
## once read the time left as truncated whole milliseconds and gave up with
## up to a millisecond to go; the last case asserts, against an endpoint that
## is never bound, that the failure never comes before the deadline.

import ../support/reasoned_skip
import private_broker_owner
import std/[monotimes, os, osproc, strutils, times, unittest]

when defined(posix):
  import std/posix

from runquota_ipc import endpointDirectoryPermissions
import runquota_client
import daemon_binary
import daemon_endpoint
import pinned_cpu_pressure

# The engine exports RUNQUOTA_ENDPOINT_SCOPE=private to every action it runs;
# this file asserts host-scope policy, so it must not inherit that. Under the
# inherited private scope the client demands mode 0600 of the readiness
# watchdog case's own listener, which `bind` leaves at the umask's mode, and
# refuses it before the stalled connect the case times.
useHostEndpointScope()

const
  ShutdownBudgetMillis = 15_000
    ## The same budget `t_sigterm_drains_before_exit` allows, and for the
    ## same reason: the shutdown joins a worker pool, lets the aggregate
    ## publisher take one more pass and drains two SQLite writers, each of
    ## which spawns a child. The clause is "it finishes", not "it finishes
    ## fast". A hang overruns this by an unbounded margin -- the processes
    ## this file is about sat on a host for hours -- so no margin is being
    ## cut fine here.
  BindBudgetMillis = 10_000

proc scratchRoot(name: string): string =
  # Short on purpose: `Sockaddr_un_path_length` is 104 on macOS.
  result = getTempDir() / ("rq-sg-" & $getCurrentProcessId() & "-" & name)
  removeDir(result)
  createDir(result)

proc rendezvousDir(root: string; fixturePolicy: var PrivateBrokerCallerPolicyBinding): string =
  result = root / "ep"
  createDir(result)
  fixturePolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(result))
  setFilePermissions(result, endpointDirectoryPermissions())

proc hostStateDir(root: string): string =
  result = root / "state"
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc startDaemon(socketPath, stateDir: string; spin = false): Process =
  ## A REAL DAEMON, waited for by the endpoint it binds rather than by its
  ## own account of having bound it.
  ##
  ## `spin` polls without sleeping, so the caller learns of the socket within
  ## microseconds of the `bind`. Case 4 needs that: a 25 ms poll finds the
  ## daemon already past the arming of its handler, and a SIGTERM sent then
  ## says nothing about the window between the two. Measured: with the poll
  ## the case passed against a daemon without the fix.
  result = startProcess(daemonPath(),
    args = @["--socket", socketPath,
            "--host-identity-file", stateDir / "host-id",
            "--ambient-sample-interval-millis", "0"] &
      pinnedCpuPressureArgs(stateDir),
    options = {poParentStreams})
  let deadline = getMonoTime() + initDuration(milliseconds = BindBudgetMillis)
  while getMonoTime() < deadline and not endpointIsBound(socketPath):
    if not spin:
      sleep(25)

proc requestServing(socketPath: string; step: proc (name: string)) =
  ## ONE REAL REQUEST, ANSWERED. `connect` already waits for `HelloOk` and
  ## `registerSession` for `SessionRegistered`, so returning from here means
  ## the accept loop accepted a connection and a worker replied to two
  ## frames on it -- which is only reachable after `installShutdownHandler`
  ## has run and the loop has gone back round to wait for the next
  ## connection. Raises rather than reports: a daemon that will not serve is
  ## not a daemon this file has anything to say about. `step` is told the
  ## name of each exchange before it starts, so a watchdog that has to end
  ## the attempt can say which one was blocked.
  putEnv("RUNQUOTA_SOCKET", socketPath)
  try:
    step("connect and Hello")
    var client = connectDefault()
    try:
      step("RegisterSession")
      var session = client.registerSession("sigterm-socket-gone", "0.1.0")
      step("CloseSession")
      session.closeSession()
    finally:
      client.close()
  finally:
    delEnv("RUNQUOTA_SOCKET")

when defined(posix):
  type ReadinessAttempt = object
    ## What one forked readiness attempt reported before it ended or was
    ## ended. `outcome` is the child's last line: `ok`, `oserror <code>
    ## <msg>` or `error <msg>`; empty when the child said nothing final.
    lastStep: string
    outcome: string
    watchdogFired: bool

  proc writeAll(fd: cint; line: string) =
    ## The child's report channel. Short writes on a pipe are retried; a
    ## failed write leaves the parent with a missing line, which it reads
    ## as an attempt that said nothing final -- a failure, never a pass.
    var sent = 0
    while sent < line.len:
      let n = posix.write(fd, unsafeAddr line[sent], line.len - sent)
      if n <= 0:
        if n < 0 and errno == EINTR:
          continue
        return
      sent += n

  proc runAttemptInChild(socketPath: string; readBudget: int;
                         reportFd: cint) {.noreturn.} =
    ## The forked side: the three real exchanges, each announced on the
    ## pipe, then one final line. `exitnow` so the child never runs the
    ## parent's exit handlers or unittest's bookkeeping. The handshake read
    ## bound is set here, in the child only, so the parent's own value or
    ## absence of `RUNQUOTA_HANDSHAKE_TIMEOUT_MS` is never touched.
    try:
      putEnv("RUNQUOTA_HANDSHAKE_TIMEOUT_MS", $readBudget)
      requestServing(socketPath, proc (name: string) =
        writeAll(reportFd, "step " & name & "\n"))
      writeAll(reportFd, "ok\n")
    except OSError as exc:
      writeAll(reportFd, "oserror " & $exc.errorCode & " " &
        exc.msg.replace('\n', ' ') & "\n")
    except CatchableError as exc:
      writeAll(reportFd, "error " & $exc.name & ": " &
        exc.msg.replace('\n', ' ') & "\n")
    except Defect as exc:
      writeAll(reportFd, "error " & $exc.name & ": " &
        exc.msg.replace('\n', ' ') & "\n")
    exitnow(0)

  proc ceilMillis(left: Duration): int =
    ## A positive time left, as whole milliseconds ROUNDED UP, for the APIs
    ## that take a millisecond count (`poll`, `sleep`, the handshake read
    ## bound). `inMilliseconds` truncates, so 0.9 ms left reads 0: a wait of
    ## 0 returns at once, and a caller that tests the count for "time is up"
    ## gives its verdict while the deadline is still ahead. Rounding up can
    ## only wait past the deadline by under a millisecond, and every caller
    ## re-reads the clock against the deadline after the wait, so the
    ## verdict is never early. Callers compare `left` with `DurationZero`
    ## first; this is not the test for whether time remains.
    int((left + initDuration(nanoseconds = 999_999)).inMilliseconds)

  proc boundedAttempt(socketPath: string; readBudget: int;
                      deadline: MonoTime): ReadinessAttempt =
    ## ONE READINESS ATTEMPT UNDER A TEST-OWNED WATCHDOG.
    ##
    ## The public client bounds each control-frame READ
    ## (`RUNQUOTA_HANDSHAKE_TIMEOUT_MS`), but not the POSIX `connect(2)`
    ## (blocking, unbounded: a listener whose backlog is full parks it in
    ## the kernel), nor the writes. So the attempt runs in a forked child
    ## and this process is its watchdog: it waits on the child's report
    ## pipe with `poll` for no longer than the remaining ORIGINAL deadline,
    ## and when that runs out it SIGKILLs the child and reaps it. The kill
    ## is the only way to end a thread parked in `connect`; a signal to a
    ## thread of this process would leave the descriptor and the client's
    ## state half-built. Disarmed and joined on every path: the `finally`
    ## kills a child that is still running for any reason (an exception in
    ## here included) and always `waitpid`s it, so no attempt outlives the
    ## call and no zombie is left behind.
    var fds: array[2, cint]
    doAssert pipe(fds) == 0, "could not create the readiness report pipe"
    let child = fork()
    if child < 0:
      discard posix.close(fds[0])
      discard posix.close(fds[1])
      raise newException(OSError, "could not fork the readiness attempt")
    if child == 0:
      discard posix.close(fds[0])
      runAttemptInChild(socketPath, readBudget, fds[1])
    discard posix.close(fds[1])
    try:
      var buffered = ""
      var eof = false
      # The loop ends at the child's final line, not at its EOF: the outcome
      # was reported before the deadline, so a deadline that passes while
      # the exiting child closes the pipe must not be read as a stall. The
      # caller checks the clock against the deadline after a success.
      while not eof and result.outcome.len == 0:
        # THE DEADLINE IS COMPARED AS A MONOTIME, and the poll's timeout is
        # rounded UP to whole milliseconds. Truncating it fired the watchdog
        # up to a millisecond early: with 0.9 ms left, `inMilliseconds`
        # reads 0, and the control case below measured 1999 ms against its
        # 2000 ms deadline on a CI runner.
        let left = deadline - getMonoTime()
        if left <= DurationZero:
          result.watchdogFired = true
          break
        let remaining = ceilMillis(left)
        var pfd = TPollfd(fd: fds[0], events: POLLIN)
        let ready = poll(addr pfd, Tnfds(1), cint(remaining))
        if ready < 0:
          if errno == EINTR:
            continue
          raiseOSError(osLastError(), "polling the readiness report pipe")
        if ready == 0:
          continue
        var chunk: array[512, char]
        let n = posix.read(fds[0], addr chunk[0], chunk.len)
        if n < 0:
          if errno == EINTR:
            continue
          raiseOSError(osLastError(), "reading the readiness report pipe")
        if n == 0:
          eof = true
        else:
          for i in 0 ..< n:
            buffered.add chunk[i]
        while (let nl = buffered.find('\n'); nl >= 0):
          let line = buffered[0 ..< nl]
          buffered = buffered[nl + 1 .. ^1]
          if line.startsWith("step "):
            result.lastStep = line[5 .. ^1]
          else:
            result.outcome = line
    finally:
      discard posix.close(fds[0])
      # A child that reported its outcome exits at once; one that did not
      # is ended here. SIGKILL to an already-exited (zombie) child is
      # harmless, and the `waitpid` reaps it either way.
      var status: cint
      if result.outcome.len == 0 or result.watchdogFired:
        discard kill(child, SIGKILL)
      while waitpid(child, status, 0) < 0 and errno == EINTR:
        discard

proc proveServing(socketPath: string; deadline: MonoTime) =
  ## Binding publishes the inode before listen/worker readiness. Retry ONLY
  ## transport-not-ready errors; protocol refusals and all other errors remain
  ## failures. All three original real control exchanges must finish inside
  ## the ORIGINAL bind budget, counted from before the daemon was started,
  ## and the WHOLE attempt -- connect and writes included, which the
  ## client's read bound does not cover -- is ended by a test-owned watchdog
  ## when that budget runs out (`boundedAttempt`).
  when defined(posix):
    var lastFailure: ref OSError
    while getMonoTime() < deadline:
      # THE DEADLINE IS COMPARED AS A MONOTIME here as in `boundedAttempt`,
      # and for the same reason: a truncated millisecond count reads 0.9 ms
      # left as none, and this loop then reported the bind budget spent
      # while it was not. The counts handed to `sleep` and the read bound
      # are rounded up (`ceilMillis`).
      let left = deadline - getMonoTime()
      if left <= DurationZero:
        break
      let remaining = ceilMillis(left)
      if not endpointIsBound(socketPath):
        sleep(min(25, remaining))
        continue
      # Each of Hello/Register/Close has header and payload reads. Give those
      # six reads only the remaining original budget; no unbounded fallback.
      var readBudget = max(1, remaining div 6)
      if existsEnv("RUNQUOTA_HANDSHAKE_TIMEOUT_MS"):
        try:
          let requested = parseInt(getEnv("RUNQUOTA_HANDSHAKE_TIMEOUT_MS"))
          if requested > 0:
            readBudget = min(readBudget, requested)
        except ValueError:
          discard
      let attempt = boundedAttempt(socketPath, readBudget, deadline)
      if attempt.watchdogFired:
        raise newException(OSError,
          "readiness watchdog fired at the original bind budget: the " &
          "attempt was blocked in " &
          (if attempt.lastStep.len > 0: attempt.lastStep
            else: "its start, before connecting"))
      if attempt.outcome == "ok":
        doAssert getMonoTime() <= deadline,
          "daemon served the real request only after its original bind budget"
        return
      if attempt.outcome.startsWith("oserror "):
        let rest = attempt.outcome[8 .. ^1]
        let space = rest.find(' ')
        let code =
          try: parseInt(if space < 0: rest else: rest[0 ..< space])
          except ValueError: 0
        var failure = newException(OSError, "readiness attempt failed in " &
          attempt.lastStep & ": " & (if space < 0: "" else: rest[space + 1 .. ^1]))
        failure.errorCode = int32(code)
        if code != ECONNREFUSED and code != ENOENT:
          raise failure
        lastFailure = failure
      elif attempt.outcome.startsWith("error "):
        raise newException(CatchableError, "readiness attempt failed in " &
          attempt.lastStep & ": " & attempt.outcome[6 .. ^1])
      else:
        raise newException(OSError, "readiness attempt in " &
          attempt.lastStep & " ended without reporting an outcome")
      let stillLeft = deadline - getMonoTime()
      if stillLeft > DurationZero:
        sleep(min(25, ceilMillis(stillLeft)))
    if lastFailure != nil:
      raise lastFailure
    raise newException(OSError,
      "daemon did not serve the real request within the original bind budget")
  else:
    doAssert false, "proveServing is POSIX-only; its callers skip elsewhere"

when defined(linux):
  proc parkedAt(pid: int): string =
    ## Where the daemon's MAIN THREAD is parked, which is the whole
    ## diagnosis when this file goes red: a hang under this defect reads
    ## `__skb_wait_for_more_packets`, the wait inside `unix_accept`. Linux
    ## only, and absent rather than fatal anywhere else -- it is evidence
    ## for a failure, never part of the verdict.
    try:
      result = readFile("/proc/" & $pid & "/wchan").strip()
    except CatchableError:
      result = "unavailable"
else:
  proc parkedAt(pid: int): string = "unavailable"

type Ending = object
  exitCode: int
  elapsedMillis: float
  parked: string
    ## Non-empty only when the budget was overrun.

when defined(posix):
  proc removeStartingDaemonTree(root: string) =
    # Hello is served while the observation store opens, so SQLite can create
    # another file between recursive removal's directory walk and rmdir.
    # Complete the real removal before asserting absence and sending SIGTERM;
    # keep unexpected filesystem errors fatal and this setup phase bounded.
    let deadline = getMonoTime() + initDuration(milliseconds = BindBudgetMillis)
    while true:
      try:
        removeDir(root)
        return
      except OSError as error:
        if error.errorCode != ENOTEMPTY or getMonoTime() >= deadline:
          raise
        sleep(10)

  proc termAndWait(daemon: Process; budgetMillis: int): Ending =
    ## SIGTERM, then a bounded wait for the process to go.
    ##
    ## THE WAIT IS OURS RATHER THAN `waitForExit`'s because the interesting
    ## run is the one that overruns, and that is the run in which the daemon
    ## has to be INSPECTED before it is killed. `waitForExit(timeout)` kills
    ## on its own deadline and hands back 137 with nothing said about where
    ## the process was; this does the same escalation and records the wchan
    ## first. The escalation itself is not optional: an unbounded wait here
    ## would turn a failing case into a wedged binary.
    doAssert kill(Pid(daemon.processID), SIGTERM) == 0,
      "could not send SIGTERM to the daemon"
    let started = epochTime()
    var waited = 0
    while waited < budgetMillis and daemon.running:
      sleep(10)
      waited += 10
    if daemon.running:
      result.parked = parkedAt(daemon.processID)
      doAssert kill(Pid(daemon.processID), SIGKILL) == 0,
        "could not SIGKILL a daemon that outlasted its shutdown budget"
    result.exitCode = daemon.waitForExit()
    result.elapsedMillis = (epochTime() - started) * 1000.0

proc report(label: string; ending: Ending) =
  echo "  ", label, ": exit=", ending.exitCode, " after ",
    ending.elapsedMillis.formatFloat(ffDecimal, 1), " ms",
    (if ending.parked.len > 0:
      " -- OVERRAN THE BUDGET, main thread parked in " & ending.parked
    else: "")

suite "sigterm_exits_with_the_socket_gone":

  test "a TERMed daemon exits after its socket file has been unlinked":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # POSIX ONLY, BY DESIGN: there is no SIGTERM on Windows, and no socket
    # file to unlink either -- the Windows endpoint is a named pipe, reached
    # by name rather than through the filesystem, so the hazard has no form
    # there. See the section headed "WINDOWS HAS NO SIGTERM, AND THAT IS NOT
    # THE SAME AS HAVING NO STOP" in `runquota_daemon`.
    when defined(posix):
      let root = scratchRoot("sock")
      var endpointPolicy1: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy1)
      let endpointDir = rendezvousDir(root, endpointPolicy1)
      let socketPath = endpointDir / "d.sock"
      let state = hostStateDir(root)
      require fileExists(daemonPath())

      let bindDeadline = getMonoTime() + initDuration(
          milliseconds = BindBudgetMillis)
      var daemon = startDaemon(socketPath, state)
      var ending: Ending
      try:
        # THE PRECONDITION IS ASSERTED, not assumed. A daemon that never
        # reached its accept loop would pass every clause below by never
        # having been in `accept` at all.
        require endpointIsBound(socketPath)
        proveServing(socketPath, bindDeadline)
        removeFile(socketPath)
        require not fileExists(socketPath)
        # AND THE DIRECTORY IS STILL THERE, which is what makes this case
        # about the socket and nothing else.
        require dirExists(endpointDir)
        ending = termAndWait(daemon, ShutdownBudgetMillis)
      finally:
        if daemon.running:
          daemon.kill()
          discard daemon.waitForExit(5000)
        daemon.close()

      report("socket unlinked", ending)
      check ending.exitCode == 0
      check ending.elapsedMillis < float(ShutdownBudgetMillis)

      removeDir(root)
    else:
      skipBecause("there is no SIGTERM on Windows; runquotad's stop request comes from the Service Control Manager there")

  test "a TERMed daemon exits after its whole scratch tree has been removed":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    when defined(posix):
      let root = scratchRoot("tree")
      var endpointPolicy2: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy2)
      let endpointDir = rendezvousDir(root, endpointPolicy2)
      let socketPath = endpointDir / "d.sock"
      let state = hostStateDir(root)
      require fileExists(daemonPath())

      let bindDeadline = getMonoTime() + initDuration(
          milliseconds = BindBudgetMillis)
      var daemon = startDaemon(socketPath, state)
      var ending: Ending
      try:
        require endpointIsBound(socketPath)
        proveServing(socketPath, bindDeadline)
        # EVERYTHING THE DAEMON WAS GIVEN, gone in one stroke: the socket,
        # the published stats table beside it, the host identity file and
        # the observation database. This is what happens to an orphan when
        # the caller that started it removes its scratch directory.
        removeStartingDaemonTree(root)
        require not fileExists(socketPath)
        require not dirExists(endpointDir)
        require not dirExists(state)
        ending = termAndWait(daemon, ShutdownBudgetMillis)
      finally:
        if daemon.running:
          daemon.kill()
          discard daemon.waitForExit(5000)
        daemon.close()

      report("scratch tree removed", ending)
      check ending.exitCode == 0
      check ending.elapsedMillis < float(ShutdownBudgetMillis)

      removeDir(root)
    else:
      skipBecause("there is no SIGTERM on Windows; runquotad's stop request comes from the Service Control Manager there")

  test "a TERMed daemon exits while a client still holds its connection open":
    # THE FLEET'S HANG. A busy build host always has a client connected: a
    # `runquota run` holds its connection for as long as its command runs.
    # Shutdown used to join every connection worker, and a worker returns
    # only when its client hangs up, so SIGTERM waited for the longest
    # running build on the host and systemd SIGKILLed the daemon at its 90 s
    # stop timeout. The clause is the same as the cases above: exit 0 inside
    # the budget. Without the fix this daemon is SIGKILLed at the budget
    # (137), parked in the worker join. And the client must see its
    # connection end rather than hang on a daemon that has gone.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    when defined(posix):
      let root = scratchRoot("held")
      var endpointPolicy4: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy4)
      let endpointDir = rendezvousDir(root, endpointPolicy4)
      let socketPath = endpointDir / "d.sock"
      let state = hostStateDir(root)
      require fileExists(daemonPath())

      let bindDeadline = getMonoTime() + initDuration(
          milliseconds = BindBudgetMillis)
      var daemon = startDaemon(socketPath, state)
      var ending: Ending
      var sessionEnded = false
      try:
        require endpointIsBound(socketPath)
        proveServing(socketPath, bindDeadline)
        # A REAL SESSION ON A REAL CONNECTION, left open across the SIGTERM:
        # the daemon answered Hello and RegisterSession on it, so a worker is
        # serving it and is parked reading its next frame.
        putEnv("RUNQUOTA_SOCKET", socketPath)
        var client = connectDefault()
        try:
          var session = client.registerSession("sigterm-client-held", "0.1.0")
          ending = termAndWait(daemon, ShutdownBudgetMillis)
          # The daemon is gone, so the session's next request must fail. A
          # client left waiting here would be the same hang one side over.
          try:
            session.closeSession()
          except CatchableError as error:
            echo "  held client after the stop: ", error.msg
            sessionEnded = true
        finally:
          client.close()
          delEnv("RUNQUOTA_SOCKET")
      finally:
        if daemon.running:
          daemon.kill()
          discard daemon.waitForExit(5000)
        daemon.close()

      report("client connection held", ending)
      check ending.exitCode == 0
      check ending.elapsedMillis < float(ShutdownBudgetMillis)
      check sessionEnded

      removeDir(root)
    else:
      skipBecause("there is no SIGTERM on Windows; runquotad's stop request comes from the Service Control Manager there")

  test "a daemon TERMed the moment its socket appears exits and takes the socket with it":
    # NO READINESS ROUND TRIP HERE, ON PURPOSE: `startDaemon(spin = true)`
    # returns as soon as the socket inode exists, before the handler is armed.
    # Three daemons, each on its own path and each checked on its own, so
    # any one of them dying of the default disposition fails the case.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    when defined(posix):
      for attempt in 1 .. 3:
        let root = scratchRoot("early" & $attempt)
        var endpointPolicy5: PrivateBrokerCallerPolicyBinding
        defer: restorePrivateBrokerPolicy(endpointPolicy5)
        let endpointDir = rendezvousDir(root, endpointPolicy5)
        let socketPath = endpointDir / "d.sock"
        let state = hostStateDir(root)
        require fileExists(daemonPath())

        var daemon = startDaemon(socketPath, state, spin = true)
        var ending: Ending
        try:
          # The precondition: the daemon has bound its endpoint, so a stop
          # now has a socket to take away.
          require endpointIsBound(socketPath)
          ending = termAndWait(daemon, ShutdownBudgetMillis)
        finally:
          if daemon.running:
            daemon.kill()
            discard daemon.waitForExit(5000)
          daemon.close()

        report("TERM at bind, attempt " & $attempt, ending)
        # 0, not 143: the signal was handled, not left to its default.
        check ending.exitCode == 0
        check ending.elapsedMillis < float(ShutdownBudgetMillis)
        # And the endpoint is free for the next daemon on this path: no
        # socket inode left (`fileExists` is false for a socket, so it
        # cannot say this).
        check not endpointIsBound(socketPath)

        removeDir(root)
    else:
      skipBecause("there is no SIGTERM on Windows; runquotad's stop request comes from the Service Control Manager there")

  test "the readiness watchdog ends an attempt stalled in connect at its deadline":
    when defined(linux):
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let root = scratchRoot("wdog")
      var endpointPolicy3: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy3)
      let endpointDir = rendezvousDir(root, endpointPolicy3)
      let socketPath = endpointDir / "d.sock"
      # A REAL LISTENER WITH A FULL BACKLOG (see the header): backlog 0
      # admits one queued connection, the filler; every connect after it
      # blocks in the kernel until the listener accepts, which it never does.
      let listener = socket(AF_UNIX, SOCK_STREAM, 0)
      require int(listener) >= 0
      let filler = socket(AF_UNIX, SOCK_STREAM, 0)
      require int(filler) >= 0
      try:
        var address: Sockaddr_un
        address.sun_family = TSa_Family(AF_UNIX)
        require socketPath.len < address.sun_path.len
        for i, c in socketPath:
          address.sun_path[i] = c
        require bindSocket(listener, cast[ptr SockAddr](addr address),
          SockLen(sizeof(address))) == 0
        require listen(listener, 0) == 0
        require connect(filler, cast[ptr SockAddr](addr address),
          SockLen(sizeof(address))) == 0
        require endpointIsBound(socketPath)

        const WatchdogBudgetMillis = 2_000
        let started = getMonoTime()
        let deadline = started + initDuration(
            milliseconds = WatchdogBudgetMillis)
        var failure = ""
        try:
          proveServing(socketPath, deadline)
        except CatchableError as exc:
          failure = exc.msg
        let elapsed = (getMonoTime() - started).inMilliseconds
        echo "  stalled connect: readiness failed after ", elapsed,
          " ms: ", failure
        # FAILED, AT THE DEADLINE, NAMING THE STEP. Not earlier: an early
        # failure would be some other bound (the read bound never applies,
        # since no frame is ever read), and the claim is about this one.
        # Not much later: the slack covers only the kill and the reap.
        check failure.len > 0
        check "watchdog fired" in failure
        check "connect and Hello" in failure
        check elapsed >= WatchdogBudgetMillis
        check elapsed < WatchdogBudgetMillis + 3_000
      finally:
        discard posix.close(filler)
        discard posix.close(listener)
        removeDir(root)
    else:
      skipBecause("XNU refuses a connect to a full listener backlog instead of parking it, so there is no stalled connect to bound; Windows has no AF_UNIX endpoint here")

  test "readiness never declares the bind budget spent before its deadline":
    # THE SAME EARLY VERDICT AS THE WATCHDOG'S, ONE LOOP OUT. `proveServing`
    # gives up when the original bind budget has run out, and "run out" has
    # to mean the deadline has passed -- not that fewer than one WHOLE
    # millisecond is left. A truncated `inMilliseconds` reads 0.9 ms as 0,
    # so a daemon still inside its budget was reported as never serving.
    #
    # The endpoint is never bound, so the only possible verdict is the
    # bind-budget failure, and the question is only WHEN it comes. Each
    # round's deadline is under a millisecond away, which is exactly the
    # window a truncation misreads. The clock is read after the raise has
    # propagated, so a scheduler delay can only make a round look later,
    # never earlier: an early round is proof, and the rounds are repeated so
    # that preemption cannot make the defect pass by luck.
    when defined(posix):
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let root = scratchRoot("edge")
      var endpointPolicy6: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy6)
      let endpointDir = rendezvousDir(root, endpointPolicy6)
      let socketPath = endpointDir / "d.sock"
      try:
        require not endpointIsBound(socketPath)
        const
          Rounds = 20
          LeadMicros = 900
        var raised, namedBudget, early = 0
        var earliestMicros = 0'i64
        var lastFailure = ""
        for _ in 1 .. Rounds:
          let deadline = getMonoTime() + initDuration(microseconds = LeadMicros)
          var failure = ""
          var failedAt: MonoTime
          try:
            proveServing(socketPath, deadline)
          except CatchableError as exc:
            failedAt = getMonoTime()
            failure = exc.msg
          if failure.len == 0:
            continue
          inc raised
          lastFailure = failure
          if "original bind budget" in failure:
            inc namedBudget
          if failedAt < deadline:
            inc early
            earliestMicros = max(earliestMicros,
              (deadline - failedAt).inMicroseconds)
        echo "  sub-millisecond budget: ", raised, "/", Rounds,
          " rounds failed, ", early, " of them before the deadline (earliest ",
          earliestMicros, " us early): ", lastFailure
        # IT FAILED EVERY TIME, which keeps the timing clause from passing
        # vacuously, and it failed FOR THE BUDGET rather than for some other
        # reason that would say nothing about the deadline.
        check raised == Rounds
        check namedBudget == Rounds
        check early == 0
      finally:
        removeDir(root)
    else:
      skipBecause("proveServing is POSIX-only; there is no AF_UNIX endpoint to wait for on Windows")
