## A sizing query asked while the observation store is still being verified
## is refused as NOT READY, never answered `capture-off`.
##
## WHY. `serve` binds the endpoint before the store's open-time check ends
## and hands the store over only after it (`installCapture`), so for that
## time capture is not on yet, though it may be about to be. A
## `capture-off` answer says "nothing has been recorded and nothing will
## be", which is untrue in that window. The fleet export already answers
## "not ready" there (`fleet export not ready`); a profile, a sizing replay
## and a sizing export do the same.
##
## HOW THE WINDOW IS HELD OPEN. As in
## `t_session_registered_before_capture_is_recorded`: a REAL `sqlite3`
## process holds a REAL `BEGIN EXCLUSIVE` on the store file, in
## rollback-journal mode, so the daemon's check waits on it. The lock is
## released well inside the 5-second busy timeout.
##
## FALSIFYING MUTATION: dropping the `verifying` branch of `answerSizing`
## answers `capture-off` in the window, and the first check fails.

import private_broker_owner
import std/[json, options, os, osproc, streams, strutils, times, unittest]

from runquota_ipc import endpointDirectoryPermissions
import runquota_client
import runquota_core
import runquota_observation_store
import runquota_protocol
import daemon_binary
import pinned_cpu_pressure
import scratch_root

const
  LockHeldCeilingMillis = 3500
    ## Released well inside the daemon's 5 s busy timeout, past which the
    ## check would (correctly) call the store corrupt and turn capture off.

proc scratchRoot(name: string): string =
  # Short on purpose: `Sockaddr_un_path_length` is 92 on macOS.
  result = getTempDir() / ("rq-sv-" & $getCurrentProcessId() & "-" & name)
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

type StoreLock = object
  process: Process
  takenAt: float

proc holdExclusiveLock(dbPath: string): StoreLock =
  ## A real `sqlite3` connection holding `BEGIN EXCLUSIVE`; returns once the
  ## lock is HELD (the `select` cannot print before the `begin` succeeded).
  let process = startProcess(findExe("sqlite3"),
    args = ["-batch", "-noheader", "-bail", dbPath], options = {})
  let input = process.inputStream
  # Rollback-journal mode: under WAL an exclusive writer does not block the
  # check's reads and the window would not open at all.
  input.write("pragma journal_mode = delete;\n")
  input.write("begin exclusive;\n")
  input.write("select 'lock-held';\n")
  input.flush()
  var line = ""
  while process.outputStream.readLine(line):
    if line.strip() == "lock-held":
      return StoreLock(process: process, takenAt: epochTime())
  raise newException(IOError, "sqlite3 exited before taking the lock: " &
    process.errorStream.readAll())

proc millisHeld(lock: StoreLock): int =
  int((epochTime() - lock.takenAt) * 1000.0)

proc release(lock: var StoreLock) =
  if lock.process.isNil:
    return
  if lock.process.running:
    try:
      lock.process.inputStream.write("commit;\n.quit\n")
      lock.process.inputStream.flush()
      lock.process.inputStream.close()
    except CatchableError:
      discard
    discard lock.process.waitForExit(5000)
  if lock.process.running:
    lock.process.kill()
    discard lock.process.waitForExit(5000)
  lock.process.close()
  lock.process = nil

proc stopDaemon(process: Process) =
  if process.running:
    process.terminate()
    discard process.waitForExit(10_000)
  if process.running:
    process.kill()
    discard process.waitForExit(5000)
  process.close()

proc tryConnect(): (bool, RunQuotaClient) =
  try:
    (true, connectDefault())
  except CatchableError:
    (false, default(RunQuotaClient))

proc profileQuery(): QuerySizingMessage =
  QuerySizingMessage(what: swProfile, sinceMillis: 7'u64 * 24 * 3_600_000)

suite "sizing_while_verifying_says_not_ready":

  test "a sizing query during verification is refused as not ready":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("v")
    defer: removeScratchRoot(root)
    var endpointPolicy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    let socketPath = rendezvousDir(root, endpointPolicy) / "d.sock"
    let state = hostStateDir(root)
    let dbPath = state / "observations.sqlite3"
    require fileExists(daemonPath())
    require findExe("sqlite3").len > 0

    # A real, current-schema store, so the daemon's open takes the
    # "existing file" path that runs the check.
    let fixture = openObservationStore(dbPath)
    require fixture.captureEnabled
    closePooledConnections(dbPath)

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var lock = holdExclusiveLock(dbPath)
    var daemon: Process = nil
    try:
      daemon = startProcess(daemonPath(),
        args = @["--socket", socketPath,
                 "--observation-db", dbPath,
                 "--measurement", "capture=on",
                 "--host-identity-file", state / "host-id",
                 "--ambient-sample-interval-millis", "0",
                 "--retention-sweep-interval-millis", "0"] &
               pinnedCpuPressureArgs(state),
        options = {poStdErrToStdOut})

      var reachable = false
      var client: RunQuotaClient
      while not reachable and lock.millisHeld() < LockHeldCeilingMillis - 500:
        (reachable, client) = tryConnect()
        if not reachable:
          sleep(10)
      require reachable

      # THE QUERY, while the check is provably still blocked on the lock.
      var refused = false
      var answer = ""
      try:
        answer = client.querySizing(profileQuery())
      except RunQuotaClientError:
        refused = true
      let diag = client.lastDiagnostic
      require lock.process.running
      let during = parseJson(client.inspectionJson("observations"))
      require during["observations"]{"store_status"}.getStr() == "verifying"
      checkpoint "answer: " & answer & " diagnostic: " & $diag.code & " " &
        diag.message
      check refused
      check diag.code == diagUnavailable
      check diag.message.startsWith("observation store not ready")
      check "capture is OFF" notin answer

      require lock.millisHeld() < LockHeldCeilingMillis
      lock.release()
      var lines: seq[string] = @[]
      for _ in 0 ..< 3:
        lines.add(daemon.outputStream.readLine())
      require lines[1].contains("capture enabled")

      # CONTROL: once the store is handed over, the same query is answered.
      let after = parseJson(client.querySizing(profileQuery()))
      check after{"status"}.getStr() == "no-runs"
      client.close()
    finally:
      lock.release()
      if not daemon.isNil:
        stopDaemon(daemon)
