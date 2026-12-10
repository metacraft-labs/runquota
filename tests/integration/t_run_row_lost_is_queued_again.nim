## A SESSION'S `runs` ROW LOST AT THE DOOR OR WITH ITS BATCH IS QUEUED AGAIN.
##
## THE DEFECT THIS EXISTS FOR. The daemon writes a session's `runs` row once,
## when the session registers, and discarded the writer's answer. When the
## queue refused the row (full), or the batch carrying it was rolled back by
## SQLite (the store's write lock held past the busy timeout, a full disk),
## nothing queued the row again: every later execution of the session named
## a run `executions`' foreign key to `runs` refuses, and each one took its
## whole batch -- other sessions' rows included -- down with it.
## `docs/database.md`, "Two writers": a `runs` row the queue refuses is owed
## and offered again ahead of the run's next row, and one rolled back with
## its batch goes back to the front of the writer's next pass.
##
## WHAT THIS ASSERTS, against the real daemon:
##
##   * ROLLED BACK. A session registers while another connection holds the
##     store's write lock, so the batch carrying its `runs` row fails
##     (`write_failures` >= 1). After the lock is released the session's
##     next execution IS in the store, under a run that has its row, and no
##     observation was dropped.
##   * REFUSED AT THE DOOR. With the write lock held, more sessions register
##     than the writer's queue holds (1024), so the last rows are refused
##     (`run_rows_owed` >= 1 says the daemon owes them, and is the guard
##     that this arm reached the door at all). After the lock is released,
##     the last session's execution IS in the store under a run that has its
##     row, and once every session has closed nothing is owed or dropped.
##
## Both assert the property, not the mechanism: whoever queues the lost row
## again, the run's next execution must reach the store.
##
## HOW THE LOSS IS MADE, WITH NOTHING SUBSTITUTED: the real `runquotad`
## from `build/bin`, a real Unix-domain socket, the shipped client library,
## and a real SQLite store whose write lock a second real connection (the
## `sqlite3` tool, `tests/support/sqlite_lock_holder`) holds with `begin
## immediate` for longer than the daemon's 5-second busy timeout. The owner's
## `users` row is written before the lock is taken, so the only prerequisite
## at stake is the run's. The lock is released only once the daemon's own
## counters say the loss happened, so the sequence is exact rather than
## timed.
##
## THE NEGATIVE CONTROL is the unfixed daemon: built from runquota `7d7925b`
## both arms fail (0 executions, `executions.run_id names no runs row`
## or the foreign key's refusal as `last_write_error`).

when defined(linux) or defined(macosx):
  import private_broker_owner
  import std/[json, options, os, osproc, streams, strutils, unittest]

  from runquota_ipc import endpointDirectoryPermissions
  import runquota_client
  import runquota_core
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import owner_uid
  import pinned_cpu_pressure
  import scratch_root
  import sqlite_lock_holder

  const
    MiB = 1024'u64 * 1024'u64
    SessionName = "run-row-lost"
    QueueOverfill = 1100
      ## More sessions than the writer's queue holds (1024), registered
      ## while one pass waits out the busy timeout.
    LossBudgetMillis = 60_000
      ## The failed batch settles one busy timeout (5 s) after it is taken;
      ## generous for a loaded shared host.

  proc scratchRoot(name: string): string =
    # Short on purpose: `Sockaddr_un_path_length` is 92 on macOS.
    result = getTempDir() / ("rq-rl-" & $getCurrentProcessId() & "-" & name)
    removeDir(result)
    createDir(result)

  proc rendezvousDir(root: string;
                     fixturePolicy: var PrivateBrokerCallerPolicyBinding):
      string =
    result = root / "ep"
    createDir(result)
    fixturePolicy = bindPrivateBrokerPolicyToCaller(
      privateEndpointGroup(result))
    setFilePermissions(result, endpointDirectoryPermissions())

  proc hostStateDir(root: string): string =
    result = root / "state"
    createDir(result)
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

  proc stopDaemon(process: Process) =
    if process.running:
      process.terminate()
      discard process.waitForExit(10_000)
    if process.running:
      process.kill()
      discard process.waitForExit(5000)
    process.close()

  proc observations(client: var RunQuotaClient): JsonNode =
    parseJson(client.inspectionJson("observations"))["observations"]

  proc startCapturingDaemon(socketPath, dbPath, state: string): Process =
    result = startProcess(daemonPath(),
      args = @["--socket", socketPath,
               "--observation-db", dbPath,
               "--measurement", "capture=on",
               "--host-identity-file", state / "host-id",
               "--ambient-sample-interval-millis", "0",
               "--retention-sweep-interval-millis", "0"] &
             pinnedCpuPressureArgs(state),
      options = {poStdErrToStdOut})
    var lines: seq[string] = @[]
    var captureOn = false
    while lines.len < 3 and not captureOn:
      lines.add(result.outputStream.readLine())
      captureOn = lines[^1].contains("capture enabled")
    echo "  startup lines: " & lines.join(" | ")
    doAssert captureOn, "capture did not come on"

  proc awaitOwnerRow(client: var RunQuotaClient) =
    ## The connection's Hello queued its owner's `users` row; written before
    ## the lock is taken, so only the run's row is at stake.
    var waited = 0
    while client.observations(){"owner_records_written"}.getInt(0) < 1 and
        waited < LossBudgetMillis:
      sleep(50)
      waited += 50
    doAssert client.observations(){"owner_records_written"}.getInt(0) >= 1

  proc runOneLease(session: var RunQuotaSession) =
    var lease = session.requestLease(resourceRequest(SessionName,
      milliCpu(100), bytes(1'u64 * MiB)))
    doAssert lease.active
    lease.markStarting()
    lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
    lease.finish(outcome = succeeded(), peakMemoryBytes = 4'u64 * MiB,
      processCount = 1'u32)
    lease.release()

  proc executionsWithTheirRun(dbPath: string): tuple[executions: int,
      withRun: int] =
    ## How many executions the store holds, and how many name a run that
    ## has its `runs` row.
    let store = openObservationStore(dbPath)
    doAssert store.captureEnabled
    var runIds: seq[string] = @[]
    for run in store.readRuns():
      runIds.add(run.runId)
    for execution in store.readExecutions():
      inc result.executions
      if execution.runId in runIds:
        inc result.withRun
    echo "  executions recorded: " & $result.executions & " (with their run: " &
      $result.withRun & ")"

  suite "run_row_lost_is_queued_again":

    test "a session whose runs row rolled back still has its next execution written":
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let root = scratchRoot("b")
      defer: removeScratchRoot(root)
      var endpointPolicy: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy)
      let socketPath = rendezvousDir(root, endpointPolicy) / "d.sock"
      let state = hostStateDir(root)
      let dbPath = state / "observations.sqlite3"
      require fileExists(daemonPath())
      require findExe("sqlite3").len > 0

      putEnv("RUNQUOTA_SOCKET", socketPath)
      var daemon: Process = nil
      var lock: Process = nil
      var lockHeld = false
      try:
        daemon = startCapturingDaemon(socketPath, dbPath, state)
        var client = connectDefault()
        client.awaitOwnerRow()

        let ready = root / "lock-ready"
        lock = startSqliteLockHolder(dbPath, ready)
        lockHeld = true
        require awaitSqliteLock(ready)

        # THE REGISTRATION, with the store locked: the session's `runs` row
        # is queued, and its batch waits out the busy timeout and rolls
        # back.
        var session = client.registerSession(SessionName, "0.1.0")
        var waited = 0
        while client.observations(){"write_failures"}.getInt(0) < 1 and
            waited < LossBudgetMillis:
          sleep(100)
          waited += 100
        let during = client.observations()
        echo "  while locked: write_failures=" &
          $during["write_failures"].getInt() & " dropped=" &
          $during["dropped"].getInt()
        require during["write_failures"].getInt() >= 1

        releaseSqliteLock(lock)
        lockHeld = false

        session.runOneLease()
        session.closeSession()
        # `queryStats` flushes the writer, so every queued row has settled.
        discard client.queryStats(statsSubjectDistribution,
          statsKey = SessionName)
        let after = client.observations()
        echo "  after: dropped=" & $after["dropped"].getInt() &
          " write_failures=" & $after["write_failures"].getInt() &
          " run_rows_owed=" & $after{"run_rows_owed"}.getInt(-1) &
          " last_write_error=" & after{"last_write_error"}.getStr("<absent>")
        check after["dropped"].getInt() == 0
        client.close()
        check executionsWithTheirRun(dbPath) == (executions: 1, withRun: 1)
      finally:
        if lockHeld:
          abandonSqliteLock(lock)
        if not daemon.isNil:
          stopDaemon(daemon)
        delEnv("RUNQUOTA_SOCKET")
        closePooledConnections(dbPath)

    test "a session whose runs row the full queue refused still has its next execution written":
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let root = scratchRoot("d")
      defer: removeScratchRoot(root)
      var endpointPolicy: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy)
      let socketPath = rendezvousDir(root, endpointPolicy) / "d.sock"
      let state = hostStateDir(root)
      let dbPath = state / "observations.sqlite3"
      require fileExists(daemonPath())
      require findExe("sqlite3").len > 0

      putEnv("RUNQUOTA_SOCKET", socketPath)
      var daemon: Process = nil
      var lock: Process = nil
      var lockHeld = false
      try:
        daemon = startCapturingDaemon(socketPath, dbPath, state)
        var client = connectDefault()
        client.awaitOwnerRow()

        let ready = root / "lock-ready"
        lock = startSqliteLockHolder(dbPath, ready)
        lockHeld = true
        require awaitSqliteLock(ready)

        # ONE SESSION FIRST: the writer's next pass (every 25 ms) takes its
        # `runs` row and then waits out the busy timeout on the held lock,
        # and nothing queued after it is drained for five seconds.
        var sessions: seq[RunQuotaSession] = @[]
        sessions.add(client.registerSession(SessionName, "0.1.0"))
        sleep(500)
        # THEN MORE SESSIONS THAN THE QUEUE HOLDS, well inside that window
        # (about 50 ms for a thousand on an idle host): one `runs` row
        # each, and the last of them are refused at the door.
        for i in 0 ..< QueueOverfill:
          sessions.add(client.registerSession(SessionName, "0.1.0"))
        let during = client.observations()
        echo "  while locked: write_failures=" &
          $during["write_failures"].getInt() & " dropped=" &
          $during["dropped"].getInt() & " run_rows_owed=" &
          $during{"run_rows_owed"}.getInt(-1)
        # THE GUARD that this arm reached the door: the daemon owes rows.
        check during{"run_rows_owed"}.getInt(0) >= 1

        releaseSqliteLock(lock)
        lockHeld = false
        # Every row queued so far settles; the queue has room again.
        discard client.queryStats(statsSubjectDistribution,
          statsKey = SessionName)

        # THE LAST SESSION, whose row was refused at the door: its next
        # execution.
        sessions[^1].runOneLease()
        for session in sessions.mitems:
          session.closeSession()
        discard client.queryStats(statsSubjectDistribution,
          statsKey = SessionName)
        let after = client.observations()
        echo "  after: dropped=" & $after["dropped"].getInt() &
          " write_failures=" & $after["write_failures"].getInt() &
          " run_rows_owed=" & $after{"run_rows_owed"}.getInt(-1) &
          " last_write_error=" & after{"last_write_error"}.getStr("<absent>")
        check after["dropped"].getInt() == 0
        check after{"run_rows_owed"}.getInt(-1) == 0
        client.close()
        check executionsWithTheirRun(dbPath) == (executions: 1, withRun: 1)
        let store = openObservationStore(dbPath)
        check store.readRuns().len == QueueOverfill + 1
      finally:
        if lockHeld:
          abandonSqliteLock(lock)
        if not daemon.isNil:
          stopDaemon(daemon)
        delEnv("RUNQUOTA_SOCKET")
        closePooledConnections(dbPath)

else:
  # A file with no case here would print nothing and exit 0, which the
  # runner refuses (scripts/test_case_verdict.sh): it reports one skipped
  # case carrying its capability record instead.
  import ../support/reasoned_skip
  platformUnavailable(
    "t_run_row_lost_is_queued_again", "Linux and macOS",
    "not ported: it drives a private runquotad over a Unix-domain socket and holds the store's write lock with the sqlite3 tool (sqlite_lock_holder); the Windows named-pipe daemon has its own fixture (windows_daemon_fixture) and this file has no cases on it")
