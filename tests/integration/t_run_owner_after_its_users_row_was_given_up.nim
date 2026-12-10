## A RUN WHOSE OWNER'S `users` ROW THE WRITER GAVE UP ON IS STILL WRITTEN,
## AND TAKES NOTHING DOWN WITH IT.
##
## THE DEFECT THIS EXISTS FOR. A `runs` row names its owner (schema 11), and
## `runs_owner_is_a_user` refuses one whose owner has no `users` row, taking
## the whole writer batch -- every user's rows in it -- with it. The owner
## ledger counts an owner as recorded once its upsert is queued. When the
## writer GIVES UP on that upsert (every one of its `MaxRunEndAttempts`
## passes failed), it hands the owner back (`takeAbandonedOwners`), and only
## `recordOwedOwner` takes it. Registering a session used `noteOwner` alone,
## which never takes them: the owner stayed "recorded", no `users` row was
## queued, and the session's run row -- for a run with no executions, the
## only row it has -- was refused with its batch.
##
## WHAT THIS ASSERTS, against the real daemon:
##
##   1. With capture on and the store's write lock held by another
##      connection for every attempt, a client's first Hello queues its
##      owner's row and the writer gives it up (`owner_records_lost` >= 1,
##      nothing written).
##   2. After the lock is released, the SAME connection (no second Hello)
##      registers a session and closes it with no executions. The store
##      holds that run's row under the caller's owner id, the owner has its
##      `users` row, and no observation was dropped. Mutation: removing the
##      `recordOwedOwner` call in `openObservationRun` leaves no run row and
##      `dropped` non-zero (`runs.owner_uid names no users row`).
##
## HOW THE LOSS IS MADE, WITH NOTHING SUBSTITUTED: as in
## `t_owner_row_lost_with_its_batch_is_queued_again`, the real `runquotad`
## from `build/bin`, a real Unix-domain socket, the shipped client library,
## and a real SQLite store whose write lock a second real connection (the
## `sqlite3` tool, `tests/support/sqlite_lock_holder`) holds with `begin
## immediate`. It is held until the daemon's own counter says the owner's
## row was given up, so the sequence is exact rather than timed.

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
    SessionName = "run-owner-after-users-row-given-up"
    GiveUpBudgetMillis = 180_000
      ## Five failed passes, each one busy timeout (5 s) long, before the
      ## writer gives the row up; generous for a loaded shared host.

  proc scratchRoot(name: string): string =
    # Short on purpose: `Sockaddr_un_path_length` is 92 on macOS.
    result = getTempDir() / ("rq-ro-" & $getCurrentProcessId() & "-" & name)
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

  suite "run_owner_after_its_users_row_was_given_up":

    test "a run with no executions is written after its owner's row was given up":
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let root = scratchRoot("r")
      defer: removeScratchRoot(root)
      var endpointPolicy: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy)
      let socketPath = rendezvousDir(root, endpointPolicy) / "d.sock"
      let state = hostStateDir(root)
      let dbPath = state / "observations.sqlite3"
      require fileExists(daemonPath())
      require findExe("sqlite3").len > 0
      let expectedOwner = callerOwnerUid()

      putEnv("RUNQUOTA_SOCKET", socketPath)
      var daemon: Process = nil
      var lock: Process = nil
      var lockHeld = false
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
        var lines: seq[string] = @[]
        var captureOn = false
        while lines.len < 3 and not captureOn:
          lines.add(daemon.outputStream.readLine())
          captureOn = lines[^1].contains("capture enabled")
        echo "  startup lines: " & lines.join(" | ")
        require captureOn

        let ready = root / "lock-ready"
        lock = startSqliteLockHolder(dbPath, ready)
        lockHeld = true
        require awaitSqliteLock(ready)

        # THE FIRST HELLO, with the store locked through every attempt: the
        # owner's row is queued, fails each pass, and is given up.
        var client = connectDefault()
        var waited = 0
        while client.observations(){"owner_records_lost"}.getInt(0) < 1 and
            waited < GiveUpBudgetMillis:
          sleep(250)
          waited += 250
        let during = client.observations()
        echo "  while locked: owner_records_lost=" &
          $during["owner_records_lost"].getInt() & " write_failures=" &
          $during["write_failures"].getInt()
        # CLAUSE 1: the precondition the defect needs.
        require during["owner_records_lost"].getInt() >= 1
        require during["owner_records_written"].getInt() == 0

        releaseSqliteLock(lock)
        lockHeld = false

        # THE SAME CONNECTION, NO SECOND HELLO: a session with no executions.
        var session = client.registerSession(SessionName, "0.1.0")
        session.closeSession()
        # `queryStats` flushes the writer, so every queued row has settled.
        discard client.queryStats(statsSubjectDistribution,
          statsKey = SessionName)

        # CLAUSE 2, counters: nothing after the release was lost.
        let after = client.observations()
        echo "  after: dropped=" & $after["dropped"].getInt() &
          " owner_records_written=" &
          $after["owner_records_written"].getInt() &
          " last_write_error=" & after{"last_write_error"}.getStr("<absent>")
        check after["dropped"].getInt() == 0
        check after["owner_records_written"].getInt() >= 1
        client.close()

        # CLAUSE 2, the store: the run is there, under the caller's owner,
        # and that owner has its row.
        let store = openObservationStore(dbPath)
        require store.captureEnabled
        var found = false
        for run in store.readRuns():
          if run.tool == SessionName:
            found = true
            check run.ownerUid == some(expectedOwner)
        check found
        check store.userRow(expectedOwner).isSome
      finally:
        if lockHeld:
          abandonSqliteLock(lock)
        if not daemon.isNil:
          stopDaemon(daemon)
        delEnv("RUNQUOTA_SOCKET")
        closePooledConnections(dbPath)
else:
  # POSIX ONLY HERE, as `t_owner_row_lost_with_its_batch_is_queued_again`
  # is: the lock holder is the `sqlite3` tool on a Unix-socket daemon. The
  # one skipped case carries its capability record, which the runner requires
  # of every skip (scripts/test_case_verdict.sh).
  import ../support/reasoned_skip
  platformUnavailable(
    "t_run_owner_after_its_users_row_was_given_up", "Linux and macOS",
    "not ported: it drives a private runquotad over a Unix-domain socket and holds the store's write lock with the sqlite3 tool (sqlite_lock_holder); the Windows named-pipe daemon has its own fixture (windows_daemon_fixture)")
