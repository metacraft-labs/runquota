## A daemon-backed run's losses reach the run's own verdict.
##
## THE DEFECT. A daemon-backed run is registered with a ``runs`` row that
## says ``complete`` and 0 drops, and that row is immutable after write. Every
## loss the daemon suffered afterwards -- an execution its bounded writer
## queue had no room for, a batch SQLite rolled back -- was counted only in
## the daemon-wide counters of ``runquota observations --json``. The run
## stayed ``complete`` with 0 drops, the export said so, and sizing replayed
## it as a whole run.
##
## THE RULE: every dropped observation is counted, and reaches the verdict
## of its run as well as the daemon's counters. The daemon counts every loss
## of a run's observations against that run and, when the run ends, writes
## the count once in the run's ``run_ends`` record. A run's verdict is its
## ``runs`` row and that record read together, and every reader -- the
## export's ``run_*`` columns, sizing replay -- reads it that way.
##
## HOW THE LOSS IS MADE, WITH NOTHING SUBSTITUTED. The real ``runquotad``
## binary, a real socket, the real client library and a real SQLite store.
## The loss is SQLite's own: a second connection (the ``sqlite3`` tool,
## ``tests/support/sqlite_lock_holder``) holds the store's write lock with
## ``begin immediate`` for longer than the daemon's 5-second busy timeout,
## so every batch the writer tries in that window fails and is rolled back
## whole -- the "batch rolled back" loss the spec lists. Enough executions finish while the lock is held
## that the 1024-row queue normally overflows as well, the "no room" loss;
## which of the two took each row depends on the host's speed, and the
## assertion is on their sum, which does not. The lock is released only
## once the daemon's own counter says every one of those executions has
## been lost, so the expected count is exact.
##
## THE CONTROL. The same session shape with no lock: the run reads
## ``complete`` with 0 drops and sizing replays it. Without the control a
## daemon that marked every run ``degraded`` would pass.
##
## FALSIFYING MUTATIONS, each known to fail the "lost" case:
## * not writing the ``run_ends`` record (``endObservationRun`` a no-op):
##   the run reads ``complete``/0 and sizing replays it -- the defect as
##   filed;
## * the writer not attributing a rolled-back batch to its runs
##   (``tallyLost`` a no-op): the count falls short of the executions lost
##   while the store was locked;
## * a reader that ignores ``run_ends`` (the export's ``run_*`` columns or
##   the sizing run query reading ``r.capture_completeness`` alone).
##
## THE LEASE PATHS, the second test: an execution whose lease is released
## while running, or reclaimed with a client that went away, produced no row
## and is one loss of its run -- once, even after the daemon refused a
## ``LeaseFinished`` for it (the refusal leaves the lease running, so the
## release or reclaim that follows is the same execution). Mutations, each
## known to fail it: charging the refused frame and the release separately
## (2 or 3 instead of 1); not charging a release; charging every release,
## which the finished-then-released control catches.
##
## THE CPU PRESSURE INPUT IS PINNED, as in every daemon test, so the result
## does not depend on the shared host's load.

when defined(linux) or defined(macosx):
  import std/[json, os, osproc, strutils, unittest]

  from runquota_ipc import sendFrame, receiveFrame
  import runquota_client
  import runquota_core
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import named_host_file
  import pinned_cpu_pressure
  import private_daemon_fixture
  import sqlite_lock_holder

  const
    GiB = 1024'i64 * 1024 * 1024
    BeforeLock = 3
      ## Executions committed before the store is locked, so the lost run
      ## still has rows the export can show it through.
    LostWhileLocked = 1100
      ## More than the writer queue's 1024 rows.

  proc startDaemon(root, socket: string): Process =
    var args = @["--socket", socket,
      "--host-config", namedHostFile(root / "host.toml"),
      "--host-identity-file", root / "host-id",
      "--observation-db", root / "observations.sqlite3",
      "--estimate-db", root / "est.sqlite",
      "--cpu-milli", "16000",
      "--memory-bytes", $(16 * GiB),
      "--memory-pressure-source", "unavailable",
      "--ambient-sample-interval-millis", "0",
      "--measurement", "capture=on"]
    args.add(pinnedCpuPressureArgs(root))
    startProcess(daemonPath(), env = privateEnv(socket), args = args,
      options = {poStdErrToStdOut})

  proc observationsJson(socket: string): JsonNode =
    let (code, text) = cli(privateEnv(socket), ["observations", "--json"])
    if code != 0:
      return nil
    try: parseJson(text){"observations"} except CatchableError: nil

  proc awaitCapture(socket: string): bool =
    for _ in 0 ..< 600:
      if observationsJson(socket){"capture_enabled"}.getBool(false):
        return true
      sleep(50)

  proc dropped(socket: string): int64 =
    ## The writer's daemon-wide count of lost observations.
    observationsJson(socket){"dropped"}.getBiggestInt(-1)

  proc sqliteScalar(db, sql: string): string =
    ## A committed-state read through the sqlite3 tool. WAL readers see
    ## every committed row and never wait on the daemon's writer.
    let (text, code) = execCmdEx(quoteShell(findExe("sqlite3")) & " " &
      quoteShell(db) & " " & quoteShell(sql))
    if code != 0: "" else: text.strip()

  proc awaitScalar(db, sql, expected: string; budgetMillis = 60_000): bool =
    var waited = 0
    while waited < budgetMillis:
      if sqliteScalar(db, sql) == expected:
        return true
      sleep(50)
      waited += 50

  proc runLeases(session: var RunQuotaSession; prefix: string; count: int) =
    for i in 0 ..< count:
      var request = resourceRequest(prefix & "-" & $i, milliCpu(100),
        bytes(1024'u64 * 1024'u64))
      # The stats key is what the export is searched by below.
      request.commandStatsId = prefix & "-" & $i
      var lease = session.requestLease(request)
      doAssert lease.active, "lease " & $i & " was not granted"
      lease.markStarting()
      lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
      lease.finish(succeeded())

  proc sizingRuns(socket, project: string): JsonNode =
    let (code, text) = cli(privateEnv(socket), ["sizing", "--project",
      project, "--cpus", "1", "--since", "1d", "--json"])
    checkpoint "sizing " & project & " exit " & $code & ": " & text
    try: parseJson(text){"runs"} except CatchableError: newJObject()

  type RunVerdict = object
    found: bool
    completeness: string
    dropped: int64

  proc exportedRunVerdict(store: ObservationStore;
                          statsKeyPrefix: string): RunVerdict =
    ## The run verdict the store's export reports beside an execution of
    ## the run -- the reader every ``runquota`` surface goes through.
    let columns = exportColumns()
    var keyAt, completenessAt, droppedAt = -1
    for i, column in columns:
      case column.name
      of "command_stats_id": keyAt = i
      of "run_capture_completeness": completenessAt = i
      of "run_dropped_observations": droppedAt = i
      else: discard
    doAssert keyAt >= 0 and completenessAt >= 0 and droppedAt >= 0
    for cells in store.queryExport(RowQuery(scope: statsScopeHost,
        span: spanAllProfiles)):
      if cells[keyAt].text.startsWith(statsKeyPrefix):
        let verdict = RunVerdict(found: true,
          completeness: cells[completenessAt].text,
          dropped: parseBiggestInt(cells[droppedAt].text))
        if result.found:
          doAssert verdict == result, "one run, two verdicts"
        result = verdict

  proc runningLease(session: var RunQuotaSession; key: string): RunQuotaLease =
    ## A lease whose execution has started and not finished.
    var request = resourceRequest(key, milliCpu(100),
      bytes(1024'u64 * 1024'u64))
    request.commandStatsId = key
    result = session.requestLease(request)
    doAssert result.active, "lease " & key & " was not granted"
    result.markStarting()
    result.markRunning(childProcessId = uint64(getCurrentProcessId()))

  proc sendRefusedFinish(client: var RunQuotaClient; session: RunQuotaSession;
                         lease: RunQuotaLease): bool =
    ## A ``LeaseFinished`` the daemon refuses as contradictory: a memory
    ## kill with its exit-status evidence zeroed on the wire. No client
    ## library can build these bytes, so they are forged, as in
    ## ``t_observation_socket_write_path``. True when the daemon answered
    ## with an error, which leaves the lease running.
    var payload = encodeLeaseFinished(LeaseFinishedMessage(
      sessionId: session.id, leaseId: lease.id,
      finish: oomKilled(killedWithExitCode(137'u32)),
      diagnostic: okDiagnostic()))
    const ExitStatusAt = 8 + 8 + 4
    doAssert payload[ExitStatusAt] == char(137)
    for i in 0 ..< 4:
      payload[ExitStatusAt + i] = '\0'
    inc client.nextRequestId
    client.connection.sendFrame(encodeFrame(rqLeaseFinished,
      FrameFlagRequest, client.nextRequestId, payload))
    var answer = RqspFrame()
    if not client.connection.receiveFrame(answer):
      return false
    answer.header.messageKind == rqError

  proc storedEnd(db, project: string): string =
    ## The run's end record, as ``completeness|dropped``; empty when the
    ## run has none yet.
    sqliteScalar(db, "select x.capture_completeness || '|' || " &
      "x.dropped_observations from runs r join run_ends x on " &
      "x.host_id = r.host_id and x.run_id = r.run_id join projects p on " &
      "p.project_id = r.project_id where p.name = '" & project & "';")

  suite "a daemon-backed run's losses reach the run":
    let root = scratchDir("rqrunloss")
    let socket = root / "ep" / "d.sock"
    let db = root / "observations.sqlite3"
    var daemon: Process = nil
    var lock: Process = nil

    test "lost executions make the run degraded with their count; control stays complete":
      try:
        daemon = startDaemon(root, socket)
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        prerequisite awaitCapture(socket), "capture never came on"
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
        putEnv("RUNQUOTA_MEMORY_CAP", "none")

        # --- the control: nothing is lost --------------------------------
        var controlClient = connectDefault()
        var control = controlClient.registerSession("rq-run-loss", "1",
          project = "rqloss-control", entryPoint = "build")
        control.runLeases("control", BeforeLock)
        control.closeSession()
        controlClient.close()

        # --- the lost run --------------------------------------------------
        var client = connectDefault()
        var session = client.registerSession("rq-run-loss", "1",
          project = "rqloss-lost", entryPoint = "build")
        session.runLeases("kept", BeforeLock)
        # Every row so far is committed before the lock is taken, so the
        # losses below are exactly the executions finished under it.
        check awaitScalar(db, "select count(*) from executions;",
          $(2 * BeforeLock))
        let droppedBefore = dropped(socket)
        check droppedBefore == 0
        let ready = root / "lock-ready"
        lock = startSqliteLockHolder(db, ready)
        require awaitSqliteLock(ready)
        session.runLeases("lost", LostWhileLocked)
        # Hold the lock until the daemon itself has counted every one of
        # them lost: rolled back after the busy timeout, or refused at a
        # full queue. Bounded generously; the host is shared.
        var waited = 0
        while dropped(socket) < droppedBefore + LostWhileLocked and
            waited < 180_000:
          sleep(200)
          waited += 200
        let droppedAfter = dropped(socket)
        echo "daemon-wide dropped while locked: ", droppedAfter - droppedBefore
        check droppedAfter - droppedBefore == LostWhileLocked
        releaseSqliteLock(lock)
        lock = nil
        session.closeSession()
        client.close()

        # --- sizing, through the daemon ------------------------------------
        let lostRuns = sizingRuns(socket, "rqloss-lost")
        check lostRuns{"incomplete"}.getInt(-1) == 1
        check lostRuns{"replayed"}.getInt(-1) == 0
        let controlRuns = sizingRuns(socket, "rqloss-control")
        check controlRuns{"incomplete"}.getInt(-1) == 0
        check controlRuns{"replayed"}.getInt(-1) == 1

        # --- the stored verdicts -------------------------------------------
        stopOwned(daemon)
        let store = openObservationStore(db)
        let lost = store.exportedRunVerdict("kept-")
        check lost.found
        check lost.completeness == $ccDegraded
        check lost.dropped == LostWhileLocked
        let kept = store.exportedRunVerdict("control-")
        check kept.found
        check kept.completeness == $ccComplete
        check kept.dropped == 0
        # The runs rows themselves were written at registration and were
        # never touched (rows are immutable): the verdict is in the end record.
        check sqliteScalar(db, "select count(*) from runs where " &
          "capture_completeness <> 'complete' or dropped_observations <> 0;") ==
          "0"
        check sqliteScalar(db, "select count(*) from executions;") ==
          $(2 * BeforeLock)
      finally:
        if lock != nil: abandonSqliteLock(lock)
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard

    test "an execution that never finishes is charged to its run once":
      # THE LEASE PATHS. An execution whose lease leaves the live set
      # without a finish -- released while running, or reclaimed with a
      # client that went away -- produced no row and never will, and a
      # refused ``LeaseFinished`` leaves its lease running, so the release
      # or reclaim that follows is the SAME lost execution. Each run below
      # lost exactly one, and must say 1: a count of 2 or 3 is the refused
      # frames and the release charged separately.
      #
      # THE CONTROL is a run whose lease finished and was then released, as
      # ``runquota_exec`` releases every lease: a daemon that charged every
      # release would mark it degraded.
      let root2 = scratchDir("rqrunlease")
      let socket2 = root2 / "ep" / "d.sock"
      let db2 = root2 / "observations.sqlite3"
      var daemon2: Process = nil
      try:
        daemon2 = startDaemon(root2, socket2)
        prerequisite awaitSocket(daemon2, socket2),
          daemon2.startupContext("the daemon did not bind " & socket2)
        prerequisite awaitCapture(socket2), "capture never came on"
        putEnv("RUNQUOTA_SOCKET", socket2)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
        putEnv("RUNQUOTA_MEMORY_CAP", "none")

        # Finished, then released: nothing lost.
        var controlClient = connectDefault()
        var control = controlClient.registerSession("rq-run-lease", "1",
          project = "rqlease-control", entryPoint = "build")
        var finished = control.runningLease("control-0")
        finished.finish(succeeded())
        if finished.active:
          finished.release()
        control.closeSession()
        controlClient.close()

        # Released while running.
        var releasedClient = connectDefault()
        var released = releasedClient.registerSession("rq-run-lease", "1",
          project = "rqlease-released", entryPoint = "build")
        var abandoned = released.runningLease("released-0")
        abandoned.release()
        released.closeSession()
        releasedClient.close()

        # Refused twice, then released.
        var refusedClient = connectDefault()
        var refused = refusedClient.registerSession("rq-run-lease", "1",
          project = "rqlease-refused", entryPoint = "build")
        var refusedLease = refused.runningLease("refused-0")
        check refusedClient.sendRefusedFinish(refused, refusedLease)
        check refusedClient.sendRefusedFinish(refused, refusedLease)
        refusedLease.release()
        refused.closeSession()
        refusedClient.close()

        # Refused, then the client goes away: the session is reclaimed.
        var goneClient = connectDefault()
        var gone = goneClient.registerSession("rq-run-lease", "1",
          project = "rqlease-gone", entryPoint = "build")
        var goneLease = gone.runningLease("gone-0")
        check goneClient.sendRefusedFinish(gone, goneLease)
        goneClient.close()

        check awaitScalar(db2, "select count(*) from run_ends;", "4")
        check storedEnd(db2, "rqlease-control") == "complete|0"
        check storedEnd(db2, "rqlease-released") == "degraded|1"
        check storedEnd(db2, "rqlease-refused") == "degraded|1"
        check storedEnd(db2, "rqlease-gone") == "degraded|1"
      finally:
        if daemon2 != nil: stopOwned(daemon2)
        try: removeDir(root2)
        except CatchableError: discard

else:
  # A file with no case here would print nothing and exit 0, which the
  # runner refuses (scripts/test_case_verdict.sh): it reports one skipped
  # case carrying its capability record instead.
  import ../support/reasoned_skip
  platformUnavailable(
    "t_daemon_run_losses_reach_the_run", "Linux and macOS",
    "not ported: it drives a private runquotad over a Unix-domain socket (private_daemon_fixture) and holds the store's write lock with the sqlite3 tool; the Windows named-pipe daemon has its own fixture (windows_daemon_fixture) and this file has no cases on it")
