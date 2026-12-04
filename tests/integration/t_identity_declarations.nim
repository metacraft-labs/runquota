## A client declares its tasks once, names them in its finishes, and the
## store holds the chain: the execution's ``task_id``, the task's row and its
## repository's row. What the daemon cannot accept is refused and counted.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A declared task reaches the store: ``executions.task_id`` is the id
##   ``declareTask`` returned, and ``tasks`` and ``repositories`` hold the
##   declared content. Mutations: the daemon not passing the declared task
##   to the row (``captureObservation`` without ``task``) leaves
##   ``task_id`` NULL and the identity tables empty; the client not sending
##   the id in the finish (bit 8) does the same.
## * Declaring is once per connection: a second ``declareTask`` of the same
##   task sends nothing, and a redeclaration with the same content is not a
##   refusal. Mutation: refusing an identical redeclaration moves
##   ``identity_declarations_refused``.
## * A finish naming a task NOT declared on its connection costs the
##   execution's row, never the finish: the finish is acknowledged, no row
##   is written, the run's end record counts one lost observation, and
##   ``identity_references_refused`` counts the refusal. The task was
##   declared on ANOTHER connection, so a daemon that kept declarations
##   daemon-wide rather than per connection writes the row and fails.
## * Declarations that cannot be accepted are refused and counted: an id
##   that is not its content's address, a task whose repository was not
##   declared first, a remote that is not canonical, and a declaration
##   naming a session this connection does not own. Mutation: skipping the
##   id recomputation accepts the first.
##
## NO MOCKS: the real ``runquotad`` binary over a real socket, the real
## client library, a real SQLite store read back after the daemon stopped.
## The refused declarations and the undeclared finish are sent as raw
## frames because the client library refuses to build them, which is the
## point of having the daemon check them too. The daemon's CPU pressure
## input is pinned, as in every daemon test.

when defined(linux) or defined(macosx):
  import std/[json, options, os, osproc, sets, strutils, unittest]

  from runquota_ipc import sendFrame
  import runquota_client
  import runquota_core
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import pinned_cpu_pressure
  import private_daemon_fixture

  const
    GiB = 1024'i64 * 1024 * 1024
    Remote = "github.com/example/identity-fixture"

  proc startDaemon(root, socket: string): Process =
    var args = @["--socket", socket,
      "--host-config", root / "host.toml",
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

  proc awaitCapture(socket: string): bool =
    for _ in 0 ..< 600:
      let (code, text) = cli(privateEnv(socket), ["observations", "--json"])
      if code == 0 and "\"capture_enabled\":true" in text:
        return true
      sleep(50)

  proc counter(client: var RunQuotaClient; name: string): int64 =
    ## A refusal count from the daemon's status. Read on the SAME connection
    ## the one-way frames went out on, so the daemon has handled every one
    ## of them before it answers.
    let status = parseJson(client.inspectionJson("status"))
    status{name}.getBiggestInt(-1)

  proc sendDeclaration(client: var RunQuotaClient;
                       msg: DeclareIdentityMessage) =
    inc client.nextRequestId
    client.connection.sendFrame(encodeFrame(rqDeclareIdentity,
      FrameFlagRequest, client.nextRequestId, encodeDeclareIdentity(msg)))

  proc runningLease(session: var RunQuotaSession; key: string): RunQuotaLease =
    var request = resourceRequest(key, milliCpu(100),
      bytes(1024'u64 * 1024'u64))
    request.commandStatsId = key
    result = session.requestLease(request)
    doAssert result.active, "lease " & key & " was not granted"
    result.markStarting()
    result.markRunning(childProcessId = uint64(getCurrentProcessId()))

  proc sqliteScalar(db, sql: string): string =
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

  suite "identity declarations":
    test "a declared task reaches the store; undeclared and invalid ones are refused and counted":
      let root = scratchDir("rqidentity")
      let socket = root / "ep" / "d.sock"
      let db = root / "observations.sqlite3"
      var daemon: Process = nil
      try:
        daemon = startDaemon(root, socket)
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        prerequisite awaitCapture(socket), "capture never came on"
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
        putEnv("RUNQUOTA_MEMORY_CAP", "none")

        # --- a declared task -------------------------------------------
        var client = connectDefault()
        check client.supportsIdentity()
        var session = client.registerSession("rq-identity", "1",
          project = "rqidentity-declared", entryPoint = "test")
        let task = session.declareTask(Remote, "test", "suite/declared")
        let expected = taskId(repositoryId(Remote), "test", "suite/declared")
        check task == expected
        # Once per connection: the second call sends nothing new.
        check session.declareTask(Remote, "test", "suite/declared") == task
        check client.declaredIdentities.len == 2
        var lease = session.runningLease("identity-declared")
        lease.finish(succeeded(), taskId = task)
        # An identical redeclaration, sent raw, is not a refusal.
        client.sendDeclaration(DeclareIdentityMessage(sessionId: session.id,
          id: repositoryId(Remote), kind: ikRepository,
          canonicalRemote: Remote))
        check client.counter("identity_declarations_refused") == 0

        # --- declarations the daemon refuses ---------------------------
        # An id that is not the content's address.
        client.sendDeclaration(DeclareIdentityMessage(sessionId: session.id,
          id: repositoryId("github.com/example/other"), kind: ikRepository,
          canonicalRemote: Remote))
        # A task whose repository was not declared on this connection.
        let stranger = repositoryId("github.com/example/never-declared")
        client.sendDeclaration(DeclareIdentityMessage(sessionId: session.id,
          id: taskId(stranger, "test", "x"), kind: ikTask,
          repositoryId: stranger, taskKind: "test", name: "x"))
        # A remote that is not canonical (a scheme and a `.git`).
        let raw = "https://github.com/example/raw.git"
        client.sendDeclaration(DeclareIdentityMessage(sessionId: session.id,
          id: repositoryId(raw), kind: ikRepository, canonicalRemote: raw))
        # A session this connection does not own.
        client.sendDeclaration(DeclareIdentityMessage(
          sessionId: sessionId(session.id.value + 1000), id: repositoryId(""),
          kind: ikRepository, canonicalRemote: ""))
        check client.counter("identity_declarations_refused") == 4
        session.closeSession()

        # --- a task declared on ANOTHER connection ---------------------
        # `client` declared it; `other` names it without declaring it.
        var other = connectDefault()
        var otherSession = other.registerSession("rq-identity", "1",
          project = "rqidentity-undeclared", entryPoint = "test")
        var undeclared = otherSession.runningLease("identity-undeclared")
        undeclared.finish(succeeded(), taskId = task)   # acknowledged
        check undeclared.state == leaseClientFinished
        check other.counter("identity_references_refused") == 1
        otherSession.closeSession()
        other.close()
        client.close()

        check awaitScalar(db, "select count(*) from run_ends;", "2")
        stopOwned(daemon)
        daemon = nil

        let store = openObservationStore(db)
        var declaredRow = none(ExecutionRow)
        for row in store.readExecutions():
          check row.commandStatsId != "identity-undeclared"
          if row.commandStatsId == "identity-declared":
            declaredRow = some(row)
        require declaredRow.isSome
        check declaredRow.get.taskId == some(expected)
        let tasks = store.readTasks()
        check tasks.len == 1
        check tasks[0].taskId == expected
        check tasks[0].repositoryId == repositoryId(Remote)
        check tasks[0].kind == "test"
        check tasks[0].name == "suite/declared"
        let repositories = store.readRepositories()
        check repositories.len == 1
        check repositories[0].canonicalRemote == Remote
        # The undeclared finish's run lost its one execution; the declared
        # run lost nothing.
        check sqliteScalar(db, "select x.capture_completeness || '|' || " &
          "x.dropped_observations from runs r join run_ends x on " &
          "x.host_id = r.host_id and x.run_id = r.run_id join projects p " &
          "on p.project_id = r.project_id where p.name = " &
          "'rqidentity-undeclared';") == "degraded|1"
        check sqliteScalar(db, "select x.capture_completeness || '|' || " &
          "x.dropped_observations from runs r join run_ends x on " &
          "x.host_id = r.host_id and x.run_id = r.run_id join projects p " &
          "on p.project_id = r.project_id where p.name = " &
          "'rqidentity-declared';") == "complete|0"
      finally:
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard
