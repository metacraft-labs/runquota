## A daemon from another build makes way: `RetireDaemon` and
## `runquota daemon stop` against a real `runquotad`.
##
## WHY THIS EXISTS. On Windows `runquotad` serves the per-user pipe and is
## left running for every invocation that adopts it, so when an installer
## replaced the bundle it came from, it kept serving the new `repro` from the
## old image and nothing could stop it short of killing it -- which ends the
## leases it holds. The decision, "a daemon from another build makes way":
##
## * a retiring daemon keeps serving every client it has, and admits new
##   ones, until no client connection is open; then it exits 0 through the
##   orderly shutdown and FREES ITS ENDPOINT, so the next daemon can bind it;
## * a request that names the image the daemon runs leaves it running;
## * `runquota daemon stop` asks unconditionally, and `--wait` reports a
##   daemon that clients still hold open (exit 3) rather than hanging.
##
## Each clause is observed from outside: the daemon's exit status and its
## log, whether its endpoint still exists, whether a second daemon can bind
## the same endpoint, and whether a lease taken before the stop is still
## served after it. Stop counting admitted connections and the drain case
## fails (the daemon exits under a live lease); stop unlinking the socket the
## listener bound and the idle case fails on POSIX (the endpoint outlives the
## daemon); compare no digest and the same-image case fails (the daemon
## exits). Not covered: that a retiring daemon frees its endpoint BEFORE the
## rest of its shutdown -- the drain after the decision is too short to
## observe from outside without a timing race.
##
## A PRIVATE DAEMON, ALWAYS: `--socket` on a scratch endpoint, reached through
## `RUNQUOTA_SOCKET`. Nothing here talks to the host's daemon, which a stop
## would end for every workspace on the machine.
##
## NO MOCKS. The shipped `runquota` and `runquotad` binaries, a real
## endpoint, the real client library.
## The daemon's CPU pressure input is pinned to a zero-pressure file through
## its supported `--cpu-pressure-file` override, so the result does not
## depend on the shared host's load.

import private_broker_owner
import named_host_file
import std/[monotimes, os, osproc, streams, strutils, times, unittest]

from runquota_ipc import Endpoint, endpointDirectoryPermissions,
  endpointForPath
import runquota_client
import runquota_core
import runquota_core/image_digest
import runquota_protocol
import daemon_binary
import daemon_endpoint
import pinned_cpu_pressure
from runquota_core/child_process import runCapturedProcess
import scratch_root

const
  MiB = 1024'u64 * 1024'u64
  ExitBudgetMillis = 15_000
    ## Generous: the exit joins a worker pool and drains the publisher. The
    ## clause is "it exits", not "it exits fast".

proc scratchRoot(name: string): string =
  # Short on purpose: `Sockaddr_un_path_length` is 92 on macOS.
  result = getTempDir() / ("rq-ret-" & $getCurrentProcessId() & "-" & name)
  removeDir(result)
  createDir(result)

proc rendezvousDir(root: string;
                   fixturePolicy: var PrivateBrokerCallerPolicyBinding): string =
  result = root / "ep"
  createDir(result)
  fixturePolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(result))
  setFilePermissions(result, endpointDirectoryPermissions())

proc hostStateDir(root: string): string =
  result = root / "state"
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc startDaemon(socketPath, stateDir: string): Process =
  result = startProcess(daemonPath(),
    args = @["--socket", socketPath,
             "--host-config", namedHostFile(stateDir / "runquotad.toml"),
             "--host-identity-file", stateDir / "host-id",
             "--ambient-sample-interval-millis", "0", "--no-write-stats",
             "--memory-bytes", $(8'u64 * 1024'u64 * MiB),
             "--memory-pressure-source", "unavailable"] &
           pinnedCpuPressureArgs(stateDir),
    options = {poStdErrToStdOut})
  # Not yet owned by any `defer` of the caller: a failed startup stops the
  # daemon here, a Defect from `doAssert` included, so a bind wait that times
  # out does not leave a running daemon behind.
  var started = false
  try:
    for _ in 0 ..< 400:
      if endpointIsBound(socketPath): break
      sleep(25)
    doAssert endpointIsBound(socketPath), "runquotad did not bind " & socketPath
    discard readRequiredStartupLines(result, 3, "t_daemon_retirement")
    started = true
  finally:
    if not started:
      result.kill()
      discard result.waitForExit(5000)
      result.close()

proc reap(daemon: var Process): int =
  ## The daemon's exit status, waiting at most `ExitBudgetMillis`; -1 when it
  ## is still running then (it is killed, so the suite does not leak it).
  result = daemon.waitForExit(ExitBudgetMillis)
  if daemon.running:
    daemon.kill()
    discard daemon.waitForExit(5000)
    result = -1

proc restOfLog(daemon: Process): string =
  ## What the daemon printed after its startup lines; read once it has exited.
  try:
    daemon.outputStream.readAll()
  except IOError, OSError:
    ""

type CliResult = object
  output: string
  code: int

proc runCli(args: varargs[string]): CliResult =
  var argv: seq[string] = @[]
  for arg in args:
    argv.add(arg)
  let captured = runCapturedProcess(cliPath(), argv, options = {})
  doAssert captured.failure.len == 0, captured.failure
  result = CliResult(output: captured.output & captured.error,
    code: captured.exitCode)
  checkpoint "runquota " & argv.join(" ") & " -> " & $result.code & "\n" &
    result.output

proc takeLease(session: var RunQuotaSession; label: string): RunQuotaLease =
  result = session.requestLease(resourceRequest(label, milliCpu(100),
    bytes(1'u64 * MiB)))
  doAssert result.active, "lease " & label & " was not granted"

proc retireOnceIdle(endpoint: Endpoint; imageDigest, reason: string;
                    asker: var RunQuotaClient): DaemonRetirementMessage =
  ## Ask the daemon, as the image `imageDigest` names, to make way once no
  ## other client connection is open, and return its `retirementRetiring`
  ## answer with `asker` still connected: the daemon exits when it closes.
  ##
  ## WHY IT ASKS MORE THAN ONCE. The daemon counts a connection from
  ## admission until a worker has read its EOF, and a client's `close`
  ## returns before that. A connection the test has already closed can
  ## therefore still be counted when the next one asks, and so can the one
  ## an attempt below has just closed. Under load this happened:
  ## the count included a probe closed a moment earlier, and the case
  ## failed with `otherConnections was 1`. No sleep is long enough on every
  ## host, and only the daemon knows when its count reaches zero. A declined
  ## handover is how it says that it has not: it marks nothing and reports
  ## the count. So a decline is answered by asking again on a fresh
  ## connection, until the daemon answers `retiring` or the budget runs out.
  ## Any other answer is returned at once. A daemon that never retires once
  ## idle still fails the case: when the budget runs out, the last declined
  ## answer is returned, with `asker` connected, and the caller's checks on
  ## it fail. Returning rather than raising keeps the case going to its
  ## `reap()`, which kills the daemon, so a failing case leaves no
  ## `runquotad` behind.
  ##
  ## THE GAP BACKS OFF, from 25 ms doubling up to 500 ms. The daemon logs
  ## a line for every `RetireDaemon`, into a pipe this suite reads only after
  ## the daemon exits (`restOfLog`). Asking every 25 ms for the whole budget
  ## filled that 64 KiB pipe: the daemon blocked writing its log line, the
  ## client waited for an answer that never came, and a daemon that never
  ## went idle hung the case until the runner's per-test bound, not the
  ## budget here. With the backoff, the budget comes to a few dozen lines.
  let deadline = getMonoTime() + initDuration(milliseconds = ExitBudgetMillis)
  var gapMillis = 25
  while true:
    asker = connect(endpoint)
    result = asker.retireDaemon(expectedImageDigest = imageDigest,
      reason = reason)
    if result.decision != retirementDeclined:
      return
    if getMonoTime() >= deadline:
      checkpoint "runquotad never became idle enough to retire: " &
        result.detail
      return
    checkpoint "retire declined, asking again: " & result.detail
    asker.close()
    sleep(gapMillis)
    gapMillis = min(gapMillis * 2, 500)

suite "daemon retirement":

  test "an idle daemon stops on request and frees its endpoint for the next":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("idle")
    defer: removeScratchRoot(root)
    var policy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(policy)
    let socket = rendezvousDir(root, policy) / "d.sock"
    let state = hostStateDir(root)
    putEnv("RUNQUOTA_SOCKET", socket)
    defer: delEnv("RUNQUOTA_SOCKET")

    var first = startDaemon(socket, state)
    let stop = runCli("daemon", "stop", "--wait", "--timeout", "15")
    check stop.code == 0
    check "runquotad (pid " & $first.processID & ") is stopping" in stop.output
    check "has stopped" in stop.output
    # `serve` returned: an exit through the orderly shutdown, not a kill.
    check first.reap() == 0
    let log = first.restOfLog()
    checkpoint "first daemon's log:\n" & log
    check "RetireDaemon from pid " in log
    check "(runquota daemon stop)" in log
    check "runquotad: retiring now: no client connection remains" in log
    first.close()
    # THE ENDPOINT IS FREE, which is what the next client needs.
    check not endpointIsBound(socket)

    # And a second daemon binds the same endpoint and serves it.
    var second = startDaemon(socket, state)
    var client = connect(endpointForPath(socket))
    var session = client.registerSession("after", "1")
    var lease = session.takeLease("after-retirement")
    lease.release()
    session.closeSession()
    client.close()
    check runCli("daemon", "stop", "--wait", "--timeout", "15").code == 0
    check second.reap() == 0
    second.close()

  test "a stop drains: clients are served, new ones admitted, exit after the last":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("drain")
    defer: removeScratchRoot(root)
    var policy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(policy)
    let socket = rendezvousDir(root, policy) / "d.sock"
    let state = hostStateDir(root)
    putEnv("RUNQUOTA_SOCKET", socket)
    defer: delEnv("RUNQUOTA_SOCKET")

    var daemon = startDaemon(socket, state)
    var holder = connect(endpointForPath(socket))
    var held = holder.registerSession("holder", "1")
    var before = held.takeLease("before-stop")

    let stop = runCli("daemon", "stop")
    check stop.code == 0
    check "is stopping once its 1 other client connection(s) close" in
      stop.output

    # STILL SERVING. A build in flight is not cut off: its lease stands, and
    # it can take another.
    sleep(300)
    check daemon.running
    var after = held.takeLease("after-stop")
    let status = holder.daemonStatus()
    check status.activeLeases == 2'u32
    after.release()

    # A NEW CLIENT IS ADMITTED while clients remain: refusing it would fail
    # whoever arrives during somebody else's build.
    var late = connect(endpointForPath(socket))
    var lateSession = late.registerSession("late", "1")
    var lateLease = lateSession.takeLease("late")
    lateLease.release()

    # `--wait` with clients still connected reports it instead of hanging.
    let waited = runCli("daemon", "stop", "--wait", "--timeout", "1")
    check waited.code == 3
    check "still answers after 1s" in waited.output

    lateSession.closeSession()
    late.close()
    sleep(300)
    check daemon.running # the holder is still connected

    before.release()
    held.closeSession()
    holder.close()
    check daemon.reap() == 0
    let log = daemon.restOfLog()
    checkpoint "daemon's log:\n" & log
    check "runquotad: retiring now: no client connection remains" in log
    daemon.close()
    check not endpointIsBound(socket)

  test "a request naming the running image leaves the daemon running":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("same")
    defer: removeScratchRoot(root)
    var policy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(policy)
    let socket = rendezvousDir(root, policy) / "d.sock"
    let state = hostStateDir(root)
    putEnv("RUNQUOTA_SOCKET", socket)
    defer: delEnv("RUNQUOTA_SOCKET")

    var daemon = startDaemon(socket, state)
    # A running daemon answers a probe: the one `daemon stop --wait` uses to
    # tell it from a daemon that is gone.
    check probeEndpoint(endpointForPath(socket), 5_000) == probeAnswered
    # The digest the daemon took of ITSELF at start is the digest of the file
    # this suite started: the identity a client compares is real.
    let image = imageDigestOf(daemonPath())
    require image.startsWith(ImageDigestPrefix)

    var asker = connect(endpointForPath(socket))
    check asker.supportsRetirement()
    let same = asker.retireDaemon(expectedImageDigest = image,
      reason = "same build")
    check same.decision == retirementCurrent
    check same.daemonImageDigest == image
    check same.daemonProcessId == uint64(daemon.processID)
    asker.close()
    sleep(300)
    check daemon.running

    # Another image retires it, and with nobody else connected it goes as
    # soon as the asker hangs up. The same daemon answers, so the request
    # that named its own image left it running. The count is not read
    # straight after the asker's close: see `retireOnceIdle`.
    var other: RunQuotaClient
    let differs = retireOnceIdle(endpointForPath(socket),
      ImageDigestPrefix & repeat('0', 64), "another build", other)
    check differs.decision == retirementRetiring
    check differs.otherConnections == 0'u32
    check differs.daemonImageDigest == image
    check differs.daemonProcessId == uint64(daemon.processID)
    other.close()
    check daemon.reap() == 0
    daemon.close()
    check not endpointIsBound(socket)

  test "a handover to a busy daemon is declined, and the daemon stays":
    # THE WAR, FROM THE DAEMON'S SIDE: two current images retiring each
    # other's per-user daemon. Another image's client asks while this daemon serves a build. Before
    # the fix it was marked retiring and exited when that build left, so the
    # user's daemon changed image at every alternation. Now it declines, is
    # NOT marked, and outlives the build; only once idle does a handover
    # retire it.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("busy")
    defer: removeScratchRoot(root)
    var policy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(policy)
    let socket = rendezvousDir(root, policy) / "d.sock"
    let state = hostStateDir(root)
    putEnv("RUNQUOTA_SOCKET", socket)
    defer: delEnv("RUNQUOTA_SOCKET")
    let otherImage = ImageDigestPrefix & repeat('0', 64)

    var daemon = startDaemon(socket, state)
    var build = connect(endpointForPath(socket))
    var session = build.registerSession("build", "1")
    var lease = session.takeLease("in-flight")

    var asker = connect(endpointForPath(socket))
    let busy = asker.retireDaemon(expectedImageDigest = otherImage,
      reason = "another build")
    check busy.decision == retirementDeclined
    check busy.otherConnections == 1'u32
    check "busy" in busy.detail
    asker.close()

    # The build ends and every client is gone: the daemon STAYS, because
    # nothing marked it retiring.
    lease.release()
    session.closeSession()
    build.close()
    sleep(500)
    check daemon.running

    # Idle now: the same handover retires it, and it goes once the asker
    # hangs up. The daemon that answers is the one that declined, so it
    # stayed. The connections just closed may still be counted for a moment:
    # see `retireOnceIdle`.
    var idleAsker: RunQuotaClient
    let idle = retireOnceIdle(endpointForPath(socket), otherImage,
      "another build, idle", idleAsker)
    check idle.decision == retirementRetiring
    check idle.otherConnections == 0'u32
    check idle.daemonProcessId == uint64(daemon.processID)
    idleAsker.close()
    check daemon.reap() == 0
    let log = daemon.restOfLog()
    checkpoint "daemon's log:\n" & log
    check "declined, busy" in log
    daemon.close()
    check not endpointIsBound(socket)

  test "daemon pin records, prints and clears the per-user image pin":
    when defined(posix):
      let root = scratchRoot("pin")
      defer: removeScratchRoot(root)
      # The documented isolation knob for the per-user endpoint directory.
      putEnv("RUNQUOTA_USER_ENDPOINT_DIR", root / "ep")
      defer: delEnv("RUNQUOTA_USER_ENDPOINT_DIR")
      let none = runCli("daemon", "pin")
      check none.code == 0
      check "no runquotad is pinned" in none.output
      let pinned = runCli("daemon", "pin", daemonPath())
      check pinned.code == 0
      check runCli("daemon", "pin").output.strip() == daemonPath()
      check readFile(root / "ep" / "runquotad.pin").strip() == daemonPath()
      check runCli("daemon", "pin", root / "no-such-runquotad").code == 1
      check runCli("daemon", "pin", "--bogus").code == 2
      let cleared = runCli("daemon", "pin", "--clear")
      check cleared.code == 0
      check "removed the runquotad pin" in cleared.output
      check not fileExists(root / "ep" / "runquotad.pin")

  test "stop with no daemon is success, and bad arguments are refused":
    let root = scratchRoot("none")
    defer: removeScratchRoot(root)
    putEnv("RUNQUOTA_SOCKET", root / "absent.sock")
    defer: delEnv("RUNQUOTA_SOCKET")
    let none = runCli("daemon", "stop", "--wait")
    check none.code == 0
    check "nothing to stop" in none.output
    check runCli("daemon", "stop", "--timeout").code == 2
    check runCli("daemon", "stop", "--timeout", "soon").code == 2
    check runCli("daemon", "stop", "--timeout", "-1").code == 2
    check runCli("daemon", "stop", "--force").code == 2
