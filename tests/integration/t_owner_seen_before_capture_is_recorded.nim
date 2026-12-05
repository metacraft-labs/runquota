## AN OWNER FIRST SEEN BEFORE CAPTURE CAME ON STILL GETS ITS `users` ROW.
##
## THE DEFECT THIS EXISTS FOR. `runquotad` serves connections while its
## observation store is still being verified (`docs/database.md`, "When the
## endpoint appears"). The owner ledger queued an owner's `users` row only at
## the owner's FIRST Hello, and only if capture was on at that moment. A
## client whose Hello was answered during verification, and which then kept
## its connection and registered a session and finished a lease after capture
## came on, therefore had no `users` row: the batch carrying its execution
## was refused by `executions_owner_is_a_user`, `observations` showed
## `dropped: 2` and `write_failures: 1`, and nothing said why.
##
## WHAT THIS ASSERTS, against the real daemon:
##
##   1. The execution that connection finishes after capture comes on IS in
##      the store, attributed to the caller's owner id, and that owner has a
##      `users` row. On the unfixed daemon the store holds no execution.
##   2. Nothing was dropped and no batch failed (`dropped`, `write_failures`)
##      and `last_write_error` is empty. On the unfixed daemon these read
##      2 / 1, and `last_write_error` -- which this fix also adds -- names the
##      refused constraint.
##
## HOW THE WINDOW IS HELD OPEN, and why this is not a mock: exactly as in
## `t_endpoint_serves_before_store_verification`, a REAL `sqlite3` process
## holds a REAL `BEGIN EXCLUSIVE` on a REAL store file in rollback-journal
## mode, so the daemon's open-time `quick_check` waits on SQLite's own busy
## handler until the lock is released. The Hello is provably answered while
## the lock is still held. NO MOCKS: the real `runquotad` from `build/bin`, a
## real Unix-domain socket (named pipe on Windows), the shipped client
## library, and the store read back through the store library.

import private_broker_owner
import std/[json, options, os, osproc, streams, strutils, times, unittest]

from runquota_ipc import endpointDirectoryPermissions
import runquota_client
import runquota_core
import runquota_observation_store
import runquota_protocol
import daemon_binary
import owner_uid
import pinned_cpu_pressure
import scratch_root

const
  LockHeldCeilingMillis = 3500
    ## Released well inside the daemon's 5 s busy timeout, past which the
    ## check would (correctly) call the store corrupt and turn capture off.
  MiB = 1024'u64 * 1024'u64
  SessionName = "owner-seen-before-capture"

proc scratchRoot(name: string): string =
  # Short on purpose: `Sockaddr_un_path_length` is 92 on macOS.
  result = getTempDir() / ("rq-ob-" & $getCurrentProcessId() & "-" & name)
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

suite "owner_seen_before_capture_is_recorded":

  test "a connection opened during verification records its owner and its executions":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("o")
    defer: removeScratchRoot(root)
    var endpointPolicy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    let socketPath = rendezvousDir(root, endpointPolicy) / "d.sock"
    let state = hostStateDir(root)
    let dbPath = state / "observations.sqlite3"
    require fileExists(daemonPath())
    require findExe("sqlite3").len > 0
    let expectedOwner = callerOwnerUid()

    # A real, current-schema store with NO `users` row, so the daemon's
    # open takes the "existing file" path that runs the check, and the only
    # way the caller's owner can get a row is the daemon writing it.
    let fixture = openObservationStore(dbPath)
    require fixture.captureEnabled
    require fixture.readUsers().len == 0
    # The read left a pooled connection on the file; the lock below has to
    # switch the journal mode, which no other connection may hold open.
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

      # THE HELLO, while the check is provably still blocked on the lock.
      var reachable = false
      var client: RunQuotaClient
      while not reachable and lock.millisHeld() < LockHeldCeilingMillis - 500:
        (reachable, client) = tryConnect()
        if not reachable:
          sleep(10)
      require reachable
      require lock.process.running
      let during = parseJson(client.inspectionJson("observations"))
      require during["observations"]{"store_status"}.getStr() == "verifying"
      require during["observations"]["capture_enabled"].getBool() == false

      lock.release()
      # The second and third startup lines are the store's verdict, so once
      # they are read capture is installed.
      var lines: seq[string] = @[]
      for _ in 0 ..< 3:
        lines.add(daemon.outputStream.readLine())
      echo "  startup lines: " & lines.join(" | ")
      require lines[1].contains("capture enabled")

      # THE SAME CONNECTION, NO SECOND HELLO: a session and a lease after
      # capture came on.
      let settled = parseJson(client.inspectionJson("observations"))
      require settled["observations"]["capture_enabled"].getBool() == true
      var session = client.registerSession(SessionName, "0.1.0")
      var lease = session.requestLease(resourceRequest(SessionName,
        milliCpu(100), bytes(1'u64 * MiB)))
      require lease.active
      lease.markStarting()
      lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
      lease.finish(outcome = succeeded(), peakMemoryBytes = 4'u64 * MiB,
        processCount = 1'u32)
      lease.release()
      session.closeSession()
      # `queryStats` flushes the writer, so every queued row has settled.
      discard client.queryStats(statsSubjectDistribution,
        statsKey = SessionName)

      # CLAUSE 2: nothing lost, no batch refused, no reason to give.
      let after = parseJson(client.inspectionJson("observations"))
      let observations = after["observations"]
      echo "  dropped=" & $observations["dropped"].getInt() &
        " write_failures=" & $observations["write_failures"].getInt() &
        " last_write_error=" &
        observations{"last_write_error"}.getStr("<absent>")
      check observations["dropped"].getInt() == 0
      check observations["write_failures"].getInt() == 0
      check observations{"last_write_error"}.getStr("<absent>") == ""
      client.close()

      # CLAUSE 1: the execution is in the store, under the caller's owner,
      # and that owner has its row.
      let store = openObservationStore(dbPath)
      require store.captureEnabled
      let executions = store.readExecutions()
      echo "  executions recorded: " & $executions.len
      check executions.len == 1
      if executions.len == 1:
        check executions[0].ownerUid == some(expectedOwner)
      let user = store.userRow(expectedOwner)
      check user.isSome
      if user.isSome:
        check user.get.principal == callerOwnerPrincipal().principal
    finally:
      lock.release()
      if not daemon.isNil:
        stopDaemon(daemon)
      delEnv("RUNQUOTA_SOCKET")
      closePooledConnections(dbPath)
