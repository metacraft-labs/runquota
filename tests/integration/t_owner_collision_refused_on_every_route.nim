## A principal the owner table shows to collide is refused on EVERY route,
## and a frame already past the frame loop's gate when the refusal falls is
## refused by its route.
##
## The owner table cannot be read when the daemon starts, so a Hello cannot
## be checked against it: the daemon serves it and remembers the principal.
## Once a read works, a principal the table does not name for its id is
## refused from its next request on, whatever the request -- on the lock or
## off it -- except ending a lease, so the leases it holds run to their end.
##
## THE COLLISION IS STAGED IN THE TABLE. A uid's principal is the uid itself,
## so on POSIX two principals cannot share an id; the test writes a `users`
## row that gives THIS process's uid to a SID principal, past the table's
## check constraints, as a 62-bit collision would leave it. The row is
## written while the daemon is held at its owner-read pause point
## (`RUNQUOTA_TEST_OWNER_READ_PAUSE`): after the store's open-time
## `quick_check`, which reports a CHECK violation and would set the store
## aside, and before the first read of the table. The table's root page is
## damaged in the same pause, so this process's Hello is served while
## unread; the page is put back and the next read finds the row.
##
## Checked:
##
## * EVERY ROUTE. On the connection that was served, a frame of every
##   request kind the protocol defines is answered with the collision
##   refusal, except a Hello and ending a lease. The kinds are the
##   protocol's own enumeration, so a request kind added later, and routed
##   around the check, fails this test without anyone remembering to list
##   it. The routes that decode before they ask (benchmark record, sizing,
##   consent, fleet export) are sent only a DECODABLE frame, and so is a
##   growth change, which is routed off the lock by its payload rather than
##   its kind: their refusal must come from the route itself even with the
##   frame loop's gate exempting them (mutants ``gate-*``, expected to
##   pass), and the test fails once the route's question is gone as well
##   (``r1-*``). A declaration, prepared off the
##   lock before it is answered, creates
##   no table. The lease held from before is finished and released; a new
##   connection is refused.
## * THE WINDOW BETWEEN GATE AND ROUTE. A declaration is held after the
##   frame loop's gate and before its route (`RUNQUOTA_TEST_ROUTE_PAUSE`),
##   with nothing refused yet. The refusal then falls, as a second
##   connection's refusal shows, and the held declaration is released: it
##   must be refused and must create no table.
##
## FALSIFYING MUTATIONS: letting any one of the off-lock routes (a benchmark
## record, a sizing query, a consent change, a growth expectation, a fleet
## export, a declaration) past the gate fails the first case; dropping the
## route's own question from the declaration's snapshot hold fails the
## second.

when defined(posix):
  import std/[os, osproc, posix, strtabs, strutils, unittest]

  import runquota_client
  import runquota_core
  from runquota_ipc import LocalConnection, receiveFrame, sendFrame
  import runquota_ladder
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import pinned_cpu_pressure
  import private_daemon_fixture

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    RetryMillis = 3_000
    ForgedSid = "S-1-5-21-1111111111-2222222222-3333333333-4242"
    Collided = "held by another principal"

  type SavedPage = object
    offset: int64
    bytes: string

  proc scalar(path, sql: string): int64 =
    let outcome = runSqlite(path, sql)
    doAssert outcome.ok, outcome.error
    parseBiggestInt(outcome.output.strip())

  proc damageTable(path, table: string): SavedPage =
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

  proc startDaemon(root, socket, db: string; env: StringTableRef): Process =
    ## Capture ON, which the shared fixture's arguments turn off. `[fleet]`
    ## lists another owner, so a consent change is this caller's to make.
    writeFile(root / "host.toml", "schema = \"runquota.host-config.v1\"\n" &
      "\n[fleet]\nhub = \"https://hub.example.invalid\"\n" &
      "hub-ca-file = \"/etc/runquota/fleet-hub-ca.pem\"\n" &
      "share-owners = [\"nobody-listed-here\"]\n")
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

  proc awaitFile(path: string): bool =
    var waited = 0
    while not fileExists(path) and waited < 60_000:
      sleep(20)
      waited += 20
    fileExists(path)

  proc awaitCapture(env: StringTableRef): bool =
    for _ in 0 ..< 1200:
      let (code, text) = cli(env, ["observations", "--json"])
      if code == 0 and "\"capture_enabled\":true" in text:
        return true
      sleep(50)

  proc stoppedContext(daemon: Process; what: string): string =
    ## The daemon's own words when a pause point is not reached: it is
    ## stopped first, so its output can be read.
    if daemon.peekExitCode() < 0:
      daemon.terminate()
      discard daemon.waitForExit(5_000)
    startupContext(daemon, what)

  proc clientEnvironment(socket: string) =
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)
    putEnv("RUNQUOTA_MEMORY_CAP", "none")
    delEnv("RUNQUOTA_SESSION")

  proc steps(): seq[LadderStep] =
    @[@[createTable([ladderColumn("x", lctText, required = true)])]]

  proc tableCount(db, extensionId: string): int64 =
    scalar(db, "select count(*) from sqlite_master where name = '" &
      extensionTableName(extensionId) & "';")

  proc collisionOutcome(answer: RqspFrame): string =
    ## "" when ``answer`` is the collision refusal, else what it is instead.
    if answer.header.messageKind != rqError:
      return "answered with " & $answer.header.messageKind
    var error: ProtocolErrorMessage
    if not decodeProtocolError(answer.payload, error):
      return "an error frame that does not decode"
    if error.diagnostic.code != diagDenied or
        Collided notin error.diagnostic.message:
      return $error.diagnostic.code & ": " & error.diagnostic.message
    ""

  proc refusedAsCollision(connection: var LocalConnection;
                          kind: RqspMessageKind; requestId: uint64): string =
    ## Sends one frame of ``kind`` with an empty payload; see
    ## ``collisionOutcome``. The gate comes before any decoding, so the
    ## payload does not matter.
    connection.sendFrame(encodeFrame(kind, 0'u16, requestId, ""))
    var answer: RqspFrame
    var frameDiagnostic: Diagnostic
    if not connection.receiveFrame(answer, frameDiagnostic, 10_000):
      return "no frame back: " & frameDiagnostic.message
    collisionOutcome(answer)

  template withCollisionStaged(routeGate: string; body: untyped) =
    ## Starts the daemon, stages the collision at its owner-read pause and
    ## runs ``body`` with ``db``, ``env``, ``saved`` (the damaged page) and
    ## ``client``/``session``/``lease``: a lease served, and running, while
    ## the table could not be read. ``routeGate`` is passed to the daemon as
    ## the route pause point unless empty.
    let root = scratchDir("rqoc")
    defer: removeDir(root)
    let socket = root / "d.sock"
    let db {.inject.} = root / "observations.sqlite3"
    let gate = root / "owner-gate"
    let fixture = openObservationStore(db)
    require fixture.captureEnabled
    closePooledConnections(db)
    var env {.inject.} = privateEnv(socket)
    env["RUNQUOTA_TEST_OWNER_READ_PAUSE"] = gate
    env["RUNQUOTA_TEST_OWNER_READ_RETRY_MS"] = $RetryMillis
    if routeGate.len > 0:
      env["RUNQUOTA_TEST_ROUTE_PAUSE"] = routeGate
    let daemon = startDaemon(root, socket, db, env)
    defer: stopOwned(daemon)
    if not awaitFile(gate & ".reached"):
      echo stoppedContext(daemon, "the owner-read pause point")
    require fileExists(gate & ".reached")
    let uid = int64(getuid())
    let forged = runSqlite(db, "pragma ignore_check_constraints = on; " &
      "insert into users (owner_uid, principal_kind, principal, name, " &
      "first_seen_at_unix_millis, name_updated_at_unix_millis) values (" &
      $uid & ", 'sid', '" & ForgedSid & "', null, 1, null);")
    require forged.ok
    # VACUITY GUARD: the table gives this uid to a different principal.
    require scalar(db, "select count(*) from users where owner_uid = " &
      $uid & " and principal = '" & ForgedSid & "';") == 1
    let saved {.inject.} = damageTable(db, "users")
    writeFile(gate, "")
    require awaitCapture(env)
    clientEnvironment(socket)

    var client {.inject.} = connectDefault()
    defer: client.close()
    var session {.inject.} = client.registerSession("owner-collision", "1")
    var lease {.inject.} = session.requestLease(resourceRequest("host",
      milliCpu(500), bytes(GiB)))
    require lease.active
    lease.markStarting()
    lease.markRunning()
    # A bench task, declared while served, so a benchmark record can be
    # decoded and checked later.
    let benchTask {.inject.} = session.declareTask("", "bench",
      "owner-collision")
    require benchTask.len > 0
    body

  suite "owner_collision_refused_on_every_route":
    test "a principal the owner table shows to collide is refused on every route but ending a lease":
      withCollisionStaged(""):
        restorePage(db, saved)
        sleep(RetryMillis + 500)

        # A DECLARATION IS PREPARED OFF THE LOCK: it must do nothing, not
        # only be answered with a refusal. Its frame is also the first after
        # the interval, so its retry reads the table and finds the row.
        var declared = ""
        try:
          declared = session.declareExtension("m16collide",
            "owner-collision", 1, steps())
        except RunQuotaClientError:
          declared = "refused: " & client.lastDiagnostic.message
        checkpoint "declaration: " & declared
        check Collided in declared
        check tableCount(db, "m16collide") == 0

        # EVERY REQUEST KIND the protocol defines, but Hello and ending a
        # lease, with an empty payload. The routes that decode before they
        # ask are sent only decodable, below, so their refusal is their own
        # and not the frame loop's gate.
        var notRefused: seq[string] = @[]
        var requestId = 7_000_000'u64
        for kind in RqspMessageKind:
          if kind in {rqHello, rqReleaseLease, rqLeaseFinished,
              rqRecordBenchmark, rqQuerySizing, rqShareConsent,
              rqExportSince}:
            continue
          inc requestId
          let outcome = client.connection.refusedAsCollision(kind, requestId)
          if outcome.len > 0:
            notRefused.add($kind & " (" & outcome & ")")
        # DECODABLE FRAMES for the routes that decode before they ask, so
        # the refusal is their own and not a decoding error; and a growth
        # change, which is routed off the lock by its payload, not its kind.
        let decodable = [
          ("benchmark record", rqRecordBenchmark, encodeRecordBenchmark(
            RecordBenchmarkMessage(taskId: benchTask, gitCommit: "abc"))),
          ("sizing profile", rqQuerySizing, encodeQuerySizing(
            QuerySizingMessage(what: swProfile, project: "owner-collision",
            sinceMillis: 7'u64 * 24 * 3_600_000))),
          ("consent change", rqShareConsent, encodeShareConsent(
            ShareConsentMessage(on: true))),
          ("fleet export", rqExportSince, encodeExportSince(
            ExportSinceMessage(maxEntries: 10))),
          ("growth change", rqExpectGrowth, encodeExpectGrowth(
            ExpectGrowthMessage(commandStatsId: "owner-collision",
            action: egSet, sizeBytes: GiB)))]
        for (label, kind, payload) in decodable:
          inc requestId
          client.connection.sendFrame(encodeFrame(kind, 0'u16, requestId,
            payload))
          var answer: RqspFrame
          var answerDiagnostic: Diagnostic
          if not client.connection.receiveFrame(answer, answerDiagnostic,
              10_000):
            notRefused.add(label & " (no frame back)")
          else:
            let outcome = collisionOutcome(answer)
            if outcome.len > 0:
              notRefused.add(label & " (" & outcome & ")")
        checkpoint "not refused: " & notRefused.join("; ")
        check notRefused.len == 0

        # The lease held from before runs to its end.
        var ended = true
        try:
          lease.finish(succeeded())
          lease.release()
        except RunQuotaClientError:
          ended = false
        check ended

        # And a new connection is refused.
        var refusedAgain = ""
        try:
          var again = connectDefault()
          defer: again.close()
          discard again.registerSession("owner-collision-again", "1")
        except CatchableError as error:
          refusedAgain = error.msg
        check Collided in refusedAgain

    test "a frame past the gate when the refusal falls is refused by its route and leaves nothing":
      let routeGate = getTempDir() / "rqoc-route-" & $getpid()
      defer:
        removeFile(routeGate)
        removeFile(routeGate & ".reached")
      withCollisionStaged(routeGate):
        # HELD BETWEEN GATE AND ROUTE while the table is still damaged:
        # nothing can be refused yet, so the gate lets it through.
        client.connection.sendFrame(encodeFrame(rqDeclareExtension, 0'u16,
          8_000_001'u64, encodeDeclareExtension(DeclareExtensionMessage(
          sessionId: session.id, extensionId: "m16window",
          owner: "owner-collision", schemaVersion: 1, declarative: true,
          steps: steps()))))
        if not awaitFile(routeGate & ".reached"):
          echo "the declaration did not reach the route pause point"
        require fileExists(routeGate & ".reached")

        # THE REFUSAL FALLS meanwhile: the table is read again, from another
        # connection, which is refused itself.
        restorePage(db, saved)
        sleep(RetryMillis + 500)
        var otherRefused = ""
        try:
          var other = connectDefault()
          defer: other.close()
          discard other.registerSession("owner-collision-other", "1")
        except CatchableError as error:
          otherRefused = error.msg
        # VACUITY GUARD: the refusal has fallen before the held frame moves.
        require Collided in otherRefused

        writeFile(routeGate, "")
        var answer: RqspFrame
        var frameDiagnostic: Diagnostic
        require client.connection.receiveFrame(answer, frameDiagnostic,
          30_000)
        let outcome = collisionOutcome(answer)
        checkpoint "held declaration: " & outcome
        check outcome.len == 0
        check tableCount(db, "m16window") == 0
else:
  import ../support/reasoned_skip
  platformUnavailable("t_owner_collision_refused_on_every_route", "POSIX",
    "the collision is staged on this process's uid, and the daemon fixture " &
    "is POSIX")
