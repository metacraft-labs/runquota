## AN OWNER'S `users` ROW ROLLED BACK WITH ITS BATCH IS QUEUED AGAIN.
##
## THE DEFECT THIS EXISTS FOR. The daemon's owner ledger counts an owner as
## recorded as soon as its `users` upsert is QUEUED. When the batch that
## carried the upsert was then rolled back by SQLite -- the store's write
## lock held past the busy timeout, a full disk -- the writer counted it in
## `owner_records_lost`, but the ledger was never told: the owner stayed
## "recorded", nothing queued the row again, and every later execution of
## that owner was refused by `executions_owner_is_a_user` (and lost with its
## whole batch) until the daemon restarted and re-seeded from the store.
## `docs/database.md`, "users": a row counts as recorded only once the batch
## carrying it has committed, and a row rolled back with its batch is queued
## again ahead of that owner's next execution.
##
## WHAT THIS ASSERTS, against the real daemon:
##
##   1. With capture on and the store's write lock held by another
##      connection, a client's first Hello queues its owner's row, and the
##      batch carrying it fails (`write_failures` >= 1, nothing written).
##   2. After the lock is released, the SAME connection (no second Hello)
##      finishes a lease. Its execution IS in the store under the caller's
##      owner id, the owner has its `users` row, and no observation was
##      dropped. On the unfixed daemon (runquota `9314210`) the store holds
##      no execution, `dropped` is non-zero, and `last_write_error` names
##      `executions_owner_is_a_user`'s refusal.
##
## The test asserts the property, not the mechanism: whether the writer
## retries the lost row itself or hands the owner back to the daemon to
## queue again, the owner's next execution must reach the store.
##
## HOW THE LOSS IS MADE, WITH NOTHING SUBSTITUTED: the real `runquotad`
## from `build/bin`, a real Unix-domain socket, the shipped client library,
## and a real SQLite store whose write lock a second real connection (the
## `sqlite3` tool, `tests/support/sqlite_lock_holder`) holds with `begin
## immediate` for longer than the daemon's 5-second busy timeout. The lock is
## taken only once the daemon has said capture is enabled (its startup line)
## and before the client's first Hello, so the owner's first row is the one
## the failed batch carries. The lock is released only once the daemon's
## own counter says that batch failed, so the sequence is exact rather than
## timed.
##
## THE NEGATIVE CONTROL is the unfixed daemon: built from runquota `9314210`
## this test fails clause 2 (0 executions, `executions.owner_uid names no
## users row`).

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
    SessionName = "owner-row-lost-with-its-batch"
    LossBudgetMillis = 60_000
      ## The failed batch settles one busy timeout (5 s) after it is taken;
      ## generous for a loaded shared host.

  proc scratchRoot(name: string): string =
    # Short on purpose: `Sockaddr_un_path_length` is 92 on macOS.
    result = getTempDir() / ("rq-ol-" & $getCurrentProcessId() & "-" & name)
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

  suite "owner_row_lost_with_its_batch_is_queued_again":

    test "an owner whose first row rolled back still has its later executions written":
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
        # CAPTURE IS ON BEFORE ANY HELLO. The store's verdict is among the
        # first startup lines; nothing has connected yet, so no owner is
        # known and the client's Hello below is its first sighting.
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

        # THE FIRST HELLO, with the store locked: the owner's row is queued
        # and its batch waits out the busy timeout and rolls back.
        var client = connectDefault()
        var waited = 0
        while client.observations(){"write_failures"}.getInt(0) < 1 and
            waited < LossBudgetMillis:
          sleep(100)
          waited += 100
        let during = client.observations()
        echo "  while locked: owner_records=" &
          $during["owner_records"].getInt() & " owner_records_lost=" &
          $during["owner_records_lost"].getInt() & " write_failures=" &
          $during["write_failures"].getInt()
        # CLAUSE 1: the precondition the defect needs.
        require during["write_failures"].getInt() >= 1
        require during["owner_records_written"].getInt() == 0

        releaseSqliteLock(lock)
        lockHeld = false

        # THE SAME CONNECTION, NO SECOND HELLO: a session and a lease.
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

        # CLAUSE 2, counters: the owner's row was written in the end, and no
        # observation was lost.
        let after = client.observations()
        echo "  after: dropped=" & $after["dropped"].getInt() &
          " write_failures=" & $after["write_failures"].getInt() &
          " owner_records_written=" &
          $after["owner_records_written"].getInt() &
          " last_write_error=" & after{"last_write_error"}.getStr("<absent>")
        check after["dropped"].getInt() == 0
        check after["owner_records_written"].getInt() >= 1
        client.close()

        # CLAUSE 2, the store: the execution is there, under the caller's
        # owner, and that owner has its row.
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
    "t_owner_row_lost_with_its_batch_is_queued_again", "Linux and macOS",
    "not ported: it drives a private runquotad over a Unix-domain socket and holds the store's write lock with the sqlite3 tool (sqlite_lock_holder); the Windows named-pipe daemon has its own fixture (windows_daemon_fixture) and this file has no cases on it")
