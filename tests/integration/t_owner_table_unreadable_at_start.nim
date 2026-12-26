## A daemon whose owner table cannot be read when it opens the store.
##
## The daemon reads `users` once, right after the store's open-time check,
## to learn which principal holds which owner id. Here that read FAILS FOR
## REAL: the daemon is held at the test pause point
## (`RUNQUOTA_TEST_OWNER_READ_PAUSE`) between the check and the read, and the
## test overwrites the table's root page in the file meanwhile, as a damaged
## disk would. What is checked, against the running daemon:
##
## * status says the owner table is unread, of which kind, and that the
##   store is unhealthy -- with no path and no database text;
## * leases are still granted, and the execution a finished lease produces
##   is dropped and counted, not written under an owner nobody vouched for;
## * owner-scoped stats, a sizing export, a benchmark record and a fleet
##   consent change answer unavailable, with the reason; a sizing profile is
##   answered;
## * fifty Hellos inside one retry interval cause at most one read;
## * once the page is put back, a later Hello's read recovers the ledger,
##   the store is healthy again, and the next finished lease is written.
##
## A second test checks that without the variable the daemon does not pause.
##
## WHAT IS NOT HERE: a COLLISION. It needs two principals on one owner id,
## which on POSIX cannot exist (the principal of a uid is the uid itself),
## and a test process has one uid. The ledger-level test
## (`t_owner_ledger_unread`) covers it with a forged SID principal.
##
## FALSIFYING MUTATIONS: treating the failed read as an empty table leaves
## status `read` and the first check fails; letting rows of known owners
## through leaves `owner_rows_dropped` at 0; turning the failed read back
## into an empty list does both; answering a sizing export or recording a
## benchmark while unread fails at their checks.

when defined(posix):
  import std/[json, os, osproc, posix, strtabs, strutils, times, unittest]

  import runquota_client
  from runquota_ipc import LocalConnection, receiveFrame, sendFrame
  import runquota_core
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import pinned_cpu_pressure
  import private_daemon_fixture

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    RetryMillis = 3_000
      ## The retry spacing this test sets (`RUNQUOTA_TEST_OWNER_READ_RETRY_MS`);
      ## the default, 30 s, is asserted in `t_owner_ledger_unread`.

  type SavedPage = object
    offset: int64
    bytes: string

  proc scalar(path, sql: string): int64 =
    let outcome = runSqlite(path, sql)
    doAssert outcome.ok, outcome.error
    parseBiggestInt(outcome.output.strip())

  proc damageTable(path, table: string): SavedPage =
    ## The table's root page, overwritten in the file after a checkpoint has
    ## moved every page out of the write-ahead log.
    let checkpoint = runSqlite(path, "pragma wal_checkpoint(TRUNCATE);")
    doAssert checkpoint.ok, checkpoint.error
    let root = scalar(path, "select rootpage from sqlite_master where " &
      "name = '" & table & "';")
    let pageSize = scalar(path, "pragma page_size;")
    closePooledConnections(path)
    result.offset = (root - 1) * pageSize
    var file = open(path, fmReadWriteExisting)
    defer: file.close()
    file.setFilePos(result.offset)
    result.bytes = newString(16)
    doAssert file.readBuffer(addr result.bytes[0], 16) == 16
    file.setFilePos(result.offset)
    let garbage = repeat('\xFF', 16)
    doAssert file.writeBuffer(unsafeAddr garbage[0], 16) == 16

  proc restorePage(path: string; saved: SavedPage) =
    var file = open(path, fmReadWriteExisting)
    defer: file.close()
    file.setFilePos(saved.offset)
    doAssert file.writeBuffer(unsafeAddr saved.bytes[0], 16) == 16

  proc hostFile(root: string) =
    ## A host that ships to the fleet, listing an owner that is not this
    ## one, so a consent change is the caller's to make.
    writeFile(root / "host.toml", "schema = \"runquota.host-config.v1\"\n" &
      "\n[fleet]\nhub = \"https://hub.example.invalid\"\n" &
      "hub-ca-file = \"/etc/runquota/fleet-hub-ca.pem\"\n" &
      "share-owners = [\"nobody-listed-here\"]\n")

  proc startDaemon(root, socket, db: string; env: StringTableRef): Process =
    ## Capture ON, which the shared fixture's arguments turn off.
    var args = @["--socket", socket,
      "--host-config", root / "host.toml",
      "--host-identity-file", root / "host-id",
      "--observation-db", db,
      "--estimate-db", root / "est.sqlite",
      "--cpu-milli", "4000",
      "--memory-bytes", $(16'u64 * GiB),
      "--memory-pressure-source", "unavailable",
      "--ambient-sample-interval-millis", "0",
      "--retention-sweep-interval-millis", "0",
      "--measurement", "capture=on"]
    args.add(pinnedCpuPressureArgs(root))
    startProcess(daemonPath(), env = env, args = args,
      options = {poStdErrToStdOut})

  proc observations(env: StringTableRef): JsonNode =
    let (code, text) = cli(env, ["observations", "--json"])
    doAssert code == 0, text
    parseJson(text)["observations"]

  proc awaitCapture(env: StringTableRef): bool =
    for _ in 0 ..< 1200:
      let (code, text) = cli(env, ["observations", "--json"])
      if code == 0 and "\"capture_enabled\":true" in text:
        return true
      sleep(50)

  proc finishOneLease(): bool =
    ## Registers a session, is granted one lease, finishes and releases it.
    ## True when the lease was granted: leases go on whatever the store says.
    var client = connectDefault()
    defer: client.close()
    var session = client.registerSession("owner-unread", "1")
    var lease = session.requestLease(resourceRequest("host", milliCpu(500),
      bytes(GiB)))
    result = lease.active
    lease.markStarting()
    lease.markRunning()
    lease.finish(succeeded())
    session.closeSession()
    lease.release()

  proc clientEnvironment(socket: string) =
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)
    putEnv("RUNQUOTA_MEMORY_CAP", "none")
    delEnv("RUNQUOTA_SESSION")

  suite "owner_table_unreadable_at_start":
    test "an owner table that cannot be read is unread, not empty, until a read works":
      let root = scratchDir("rqou")
      defer: removeDir(root)
      let socket = root / "d.sock"
      let db = root / "observations.sqlite3"
      let gate = root / "owner-gate"
      hostFile(root)
      let fixture = openObservationStore(db)
      require fixture.captureEnabled
      closePooledConnections(db)
      var env = privateEnv(socket)
      env["RUNQUOTA_TEST_OWNER_READ_PAUSE"] = gate
      env["RUNQUOTA_TEST_OWNER_READ_RETRY_MS"] = $RetryMillis
      let daemon = startDaemon(root, socket, db, env)
      defer: stopOwned(daemon)
      var waited = 0
      while not fileExists(gate & ".reached") and waited < 60_000:
        sleep(20)
        waited += 20
      if not fileExists(gate & ".reached"):
        echo startupContext(daemon, "the owner-read pause point")
      require fileExists(gate & ".reached")
      let saved = damageTable(db, "users")
      writeFile(gate, "")
      require awaitCapture(env)
      clientEnvironment(socket)

      # VACUITY GUARD: the damage really failed the daemon's read.
      let unread = observations(env)
      check unread{"owner_table"}.getStr() == "unread"
      check unread{"owner_table_failure"}.getStr() == "damaged"
      check unread{"store_healthy"}.getBool(true) == false
      check db notin $unread{"owner_table_failure"}

      # Leases go on; what a finished lease produces is dropped and counted.
      check finishOneLease()
      let afterLease = observations(env)
      check afterLease{"owner_rows_dropped"}.getInt() >= 1

      # Owner-scoped answers and a consent change are unavailable.
      var client = connectDefault()
      var statsRefused = false
      try:
        discard client.queryStats(statsSubjectExecutions)
      except RunQuotaClientError:
        statsRefused = true
      check statsRefused
      check client.lastDiagnostic.code == diagUnavailable
      check "owner table cannot be read (damaged)" in
        client.lastDiagnostic.message
      check db notin client.lastDiagnostic.message
      var consentRefused = false
      try:
        discard client.shareConsent(true)
      except RunQuotaClientError:
        consentRefused = true
      check consentRefused
      check client.lastDiagnostic.code == diagUnavailable
      check "owner table cannot be read" in client.lastDiagnostic.message

      # A SIZING EXPORT IS ROWS of their owners: unavailable. A profile is an
      # aggregate and is answered (the control).
      discard client.querySizing(QuerySizingMessage(what: swProfile,
        project: "owner-unread", sinceMillis: 7'u64 * 24 * 3_600_000))
      var exportRefused = false
      try:
        discard client.querySizing(QuerySizingMessage(what: swExport,
          project: "owner-unread"))
      except RunQuotaClientError:
        exportRefused = true
      check exportRefused
      check client.lastDiagnostic.code == diagUnavailable
      check "owner table cannot be read" in client.lastDiagnostic.message

      # A BENCHMARK RECORD NAMES ITS OWNER: unavailable, though its task is
      # declared and the record decodes, so the refusal is the route's own.
      var benchSession = client.registerSession("owner-unread-bench", "1")
      let benchTask = benchSession.declareTask("", "bench", "owner-unread")
      require benchTask.len > 0
      client.connection.sendFrame(encodeFrame(rqRecordBenchmark, 0'u16,
        9_000_001'u64, encodeRecordBenchmark(RecordBenchmarkMessage(
        taskId: benchTask, gitCommit: "abc"))))
      var benchAnswer: RqspFrame
      var benchFrameDiagnostic: Diagnostic
      require client.connection.receiveFrame(benchAnswer,
        benchFrameDiagnostic, 10_000)
      check benchAnswer.header.messageKind == rqError
      var benchError: ProtocolErrorMessage
      check decodeProtocolError(benchAnswer.payload, benchError)
      check benchError.diagnostic.code == diagUnavailable
      check "owner table cannot be read" in benchError.diagnostic.message
      client.close()

      # FIFTY HELLOS INSIDE ONE INTERVAL ask for at most one read.
      let retriesBefore = observations(env){"owner_table_retries"}.getInt()
      let started = epochTime()
      for _ in 0 ..< 50:
        var hello = connectDefault()
        hello.close()
      let elapsedMillis = int((epochTime() - started) * 1000.0)
      let retriesAfter = observations(env){"owner_table_retries"}.getInt()
      checkpoint "50 Hellos took " & $elapsedMillis & " ms"
      require elapsedMillis < RetryMillis
      check retriesAfter - retriesBefore <= 1

      # RECOVERY: the page put back, a later Hello's read works.
      restorePage(db, saved)
      var recovered = false
      for _ in 0 ..< 10:
        sleep(RetryMillis + 300)
        var hello = connectDefault()
        hello.close()
        if observations(env){"owner_table"}.getStr() == "read":
          recovered = true
          break
      check recovered
      let healthy = observations(env)
      check healthy{"store_healthy"}.getBool(false)
      let droppedBefore = healthy{"owner_rows_dropped"}.getInt()
      check finishOneLease()
      check observations(env){"owner_rows_dropped"}.getInt() == droppedBefore
      var after = connectDefault()
      discard after.queryStats(statsSubjectExecutions)
      after.close()

    test "without the variable the daemon does not pause before the read":
      let root = scratchDir("rqon")
      defer: removeDir(root)
      let socket = root / "d.sock"
      let db = root / "observations.sqlite3"
      hostFile(root)
      let env = privateEnv(socket)
      check not env.hasKey("RUNQUOTA_TEST_OWNER_READ_PAUSE")
      let daemon = startDaemon(root, socket, db, env)
      defer: stopOwned(daemon)
      check awaitCapture(env)
      check observations(env){"owner_table"}.getStr() == "read"
      var reached = false
      for path in walkDirRec(root):
        if path.endsWith(".reached"):
          reached = true
      check not reached
else:
  import ../support/reasoned_skip
  platformUnavailable("t_owner_table_unreadable_at_start", "POSIX",
    "the daemon fixture is POSIX")
