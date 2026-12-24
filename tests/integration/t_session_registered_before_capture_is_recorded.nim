## A SESSION REGISTERED BEFORE CAPTURE CAME ON STILL HAS ITS EXECUTIONS RECORDED.
##
## THE DEFECT THIS EXISTS FOR. `runquotad` serves connections while its
## observation store is still being verified (`docs/database.md`, "When the
## endpoint appears"). A session registered in that window got no run:
## `openObservationRun` returns while capture is off, and `installCapture`
## opened none for the sessions already registered. Every later finish in
## that session then ended at `captureObservation`'s run check without a row
## AND WITHOUT A COUNT, so `observations` read `dropped: 0` over a store that
## kept nothing of the session. A build tool that registers once and finishes
## many sub-leases lost all of them.
##
## WHAT THIS ASSERTS, against the real daemon:
##
##   1. Both executions the session finishes after capture comes on -- a
##      host lease and a sub-lease under it -- are in the store, under ONE
##      run that the store also holds. On the unfixed daemon the store holds
##      no execution and no run.
##   2. The run is dated from the session's registration, not from when
##      capture came on: it starts no later than `registerSession` returned,
##      and the lock is held 400 ms past that, so a run dated from the
##      hand-over would start visibly later.
##   3. Nothing was dropped and no batch failed. Together with clause 1 this
##      separates the two halves of the fix: with the run opened at hand-over
##      both hold; with only the count, clause 1 fails while `dropped` reads 2
##      (a loss that is counted, not silent); with neither, clause 1 fails
##      and `dropped` reads 0. Clause 2 fails if the run is dated from the
##      hand-over.
##
## HOW THE WINDOW IS HELD OPEN, and why this is not a mock: exactly as in
## `t_owner_seen_before_capture_is_recorded`, a REAL `sqlite3` process holds
## a REAL `BEGIN EXCLUSIVE` on a REAL store file in rollback-journal mode, so
## the daemon's open-time `quick_check` waits on SQLite's own busy handler
## until the lock is released. The session is provably registered while the
## lock is still held. NO MOCKS: the real `runquotad` from `build/bin`, a real
## Unix-domain socket (named pipe on Windows), the shipped client library,
## and the store read back through the store library.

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
  MiB = 1024'u64 * 1024'u64
  SessionName = "session-before-capture"
  HostLeaseKey = "fixture/build"
  SubLeaseKey = "rustc/fixture/lib/o0"

proc scratchRoot(name: string): string =
  # Short on purpose: `Sockaddr_un_path_length` is 92 on macOS.
  result = getTempDir() / ("rq-sb-" & $getCurrentProcessId() & "-" & name)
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

suite "session_registered_before_capture_is_recorded":

  test "a session registered during verification has its executions recorded":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("s")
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
    require fixture.readRuns().len == 0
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

      # THE SESSION, while the check is provably still blocked on the lock.
      let registering = unixMillisNow()
      var session = client.registerSession(SessionName, "0.1.0")
      let registered = unixMillisNow()
      require lock.process.running
      let during = parseJson(client.inspectionJson("observations"))
      require during["observations"]{"store_status"}.getStr() == "verifying"
      require during["observations"]["capture_enabled"].getBool() == false

      # The hand-over comes visibly later than the registration.
      sleep(400)
      require lock.millisHeld() < LockHeldCeilingMillis
      lock.release()
      # The second and third startup lines are the store's verdict, so once
      # they are read capture is installed.
      var lines: seq[string] = @[]
      for _ in 0 ..< 3:
        lines.add(daemon.outputStream.readLine())
      echo "  startup lines: " & lines.join(" | ")
      require lines[1].contains("capture enabled")
      let settled = parseJson(client.inspectionJson("observations"))
      require settled["observations"]["capture_enabled"].getBool() == true

      # THE SAME SESSION, after capture came on: a host lease, and a
      # sub-lease under it as a compiler wrapper takes one.
      var request = resourceRequest(SessionName, milliCpu(200),
        bytes(8'u64 * MiB))
      request.commandStatsId = HostLeaseKey
      var lease = session.requestLease(request)
      require lease.active
      lease.markStarting()
      lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
      var sub = session.requestSubLeaseWaiting(lease.parentLeaseReference(),
        "unit", SubLeaseKey, milliCpu(100), milliCpu(100), bytes(MiB),
        pollMillis = 20, maxPolls = 100)
      require sub.active
      sub.markStarting()
      sub.markRunning(childProcessId = uint64(getCurrentProcessId()))
      sub.finish(outcome = succeeded(), peakMemoryBytes = 1'u64 * MiB,
        processCount = 1'u32)
      sub.release()
      lease.finish(outcome = succeeded(), peakMemoryBytes = 4'u64 * MiB,
        processCount = 1'u32)
      lease.release()
      session.closeSession()
      # `queryStats` flushes the writer, so every queued row has settled.
      discard client.queryStats(statsSubjectDistribution,
        statsKey = HostLeaseKey)

      # CLAUSE 3: nothing lost, no batch refused.
      let after = parseJson(client.inspectionJson("observations"))
      let observations = after["observations"]
      echo "  dropped=" & $observations["dropped"].getInt() &
        " write_failures=" & $observations["write_failures"].getInt() &
        " last_write_error=" &
        observations{"last_write_error"}.getStr("<absent>")
      check observations["dropped"].getInt() == 0
      check observations["write_failures"].getInt() == 0
      client.close()

      # CLAUSE 1: both executions are in the store, under the session's run.
      let store = openObservationStore(dbPath)
      require store.captureEnabled
      let runs = store.readRuns()
      let executions = store.readExecutions()
      var keys: seq[string] = @[]
      for execution in executions:
        keys.add(execution.commandStatsId)
      echo "  runs recorded: " & $runs.len & ", executions recorded: " &
        $executions.len & " " & $keys
      check runs.len == 1
      check executions.len == 2
      check HostLeaseKey in keys
      check SubLeaseKey in keys
      if runs.len == 1:
        for execution in executions:
          check execution.runId == runs[0].runId
        # CLAUSE 2: the run is dated from the registration. The daemon moves
        # the registration's monotonic time onto the wall clock, so a few
        # milliseconds of rounding are allowed on either side.
        let started = runs[0].startedAtUnixMillis
        echo "  run started at registration " & $(started - registering) &
          " ms after the call began (the call took " &
          $(registered - registering) & " ms)"
        check started >= registering - 50
        check started <= registered + 50
    finally:
      lock.release()
      if not daemon.isNil:
        stopDaemon(daemon)
      delEnv("RUNQUOTA_SOCKET")
      closePooledConnections(dbPath)
