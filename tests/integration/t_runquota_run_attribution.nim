## A session states the workspace, commit and branch its run was built from,
## and the daemon writes them into the run's `runs` row in place of NULL
## (`RunAttributionMinor`; Observation Store § `runs`).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A session that states all three gets a run carrying them. READ BACK
##   THROUGH THE QUERY INTERFACE (`runquota stats export`'s subject, over the
##   socket), never from the client's own memory: the values asserted on are
##   the ones the daemon rendered from its store (vacuity guard).
##   Mutation: `openObservationRun` writing `none` for the three (the code
##   before this test) turns every stated value into JSON null.
## * A session that states nothing gets NULL in all three -- JSON `null`,
##   not "" (negative control). Mutation: writing `some(session....)`
##   unconditionally writes "" and fails here.
## * An OLDER CLIENT is accepted and gets NULLs: its `RegisterSession` is
##   the minor-33 byte form (no attribution block), sent raw exactly as such
##   a client sends it. And a current client that meets an older daemon
##   (the `RUNQUOTA_TEST_DAEMON_MINOR` knob) sends no block, so its
##   registration is accepted too (the client's record of its daemon's
##   minor lowered, which is what the apps' `RUNQUOTA_TEST_DAEMON_MINOR`
##   knob does).
## * A malformed attribution is refused: the client library refuses a
##   commit that is not a git object id before sending, and the daemon
##   refuses the same registration sent raw.
##
## NO MOCKS: the real `runquotad` over a real socket, the real client
## library, a real SQLite store.

when defined(linux) or defined(macosx):
  import std/[json, os, osproc, strutils, unittest]

  from runquota_ipc import sendFrame, receiveFrame
  import runquota_client
  import runquota_codec
  import runquota_core
  import runquota_protocol
  import daemon_binary
  import named_host_file
  import pinned_cpu_pressure
  import private_daemon_fixture

  const
    GiB = 1024'i64 * 1024 * 1024
    Commit = "0123456701234567012345670123456701234567"
      ## Made up. Few distinct digits, so the secret scan does not take it
      ## for a real value.
    Workspace = "sha256:0d1e2f3a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f6"
    Branch = "feature/attribution"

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

  proc awaitCapture(socket: string): bool =
    for _ in 0 ..< 600:
      let (code, text) = cli(privateEnv(socket), ["observations", "--json"])
      if code == 0 and "\"capture_enabled\":true" in text:
        return true
      sleep(50)

  proc runOneLease(session: var RunQuotaSession; key: string) =
    var request = resourceRequest(key, milliCpu(100),
      bytes(1024'u64 * 1024'u64))
    request.commandStatsId = key
    var lease = session.requestLease(request)
    doAssert lease.active, "lease " & key & " was not granted"
    lease.markStarting()
    lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
    lease.finish(succeeded())

  proc exportedRun(key: string): JsonNode =
    ## The one execution of ``key`` as `stats export` renders it, read over
    ## the socket. Its `run_*` columns are the run's row.
    var client = connectDefault()
    defer: client.close()
    let answer = client.queryStats(statsSubjectExport, statsKey = key)
    doAssert answer.extensionRows.len == 1,
      "expected one exported row for " & key & ", got " &
      $answer.extensionRows.len
    parseJson(answer.extensionRows[0].values[0])

  proc rawRegister(client: var RunQuotaClient; payload: string): RqspFrame =
    ## A `RegisterSession` sent as bytes, as a client the library would not
    ## build sends it, and the daemon's answer.
    inc client.nextRequestId
    let requestId = client.nextRequestId
    client.connection.sendFrame(encodeFrame(rqRegisterSession,
      FrameFlagRequest, requestId, payload))
    doAssert client.connection.receiveFrame(result),
      "no answer to a raw RegisterSession"

  suite "run attribution":
    test "stated values reach the run; unstated and older clients get NULL":
      let root = scratchDir("rqattrib")
      let socket = root / "ep" / "d.sock"
      var daemon: Process = nil
      try:
        daemon = startDaemon(root, socket)
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        prerequisite awaitCapture(socket), "capture never came on"
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
        putEnv("RUNQUOTA_MEMORY_CAP", "none")

        # --- a session that states all three -----------------------------
        var stated = connectDefault()
        check stated.supportsRunAttribution()
        var statedSession = stated.registerSession("rq-attrib", "1",
          attribution = RunAttribution(workspaceId: Workspace,
            gitCommit: Commit, gitBranch: Branch))
        statedSession.runOneLease("attrib-stated")
        statedSession.closeSession()
        stated.close()

        # --- a session that states nothing -------------------------------
        var silent = connectDefault()
        var silentSession = silent.registerSession("rq-attrib", "1")
        silentSession.runOneLease("attrib-silent")
        silentSession.closeSession()
        silent.close()

        # --- a commit only, on a detached head ---------------------------
        var detached = connectDefault()
        var detachedSession = detached.registerSession("rq-attrib", "1",
          attribution = RunAttribution(gitCommit: Commit))
        detachedSession.runOneLease("attrib-detached")
        detachedSession.closeSession()
        detached.close()

        # --- an older client: the minor-33 bytes, no attribution block ---
        var older = connectDefault()
        let olderPayload = encodeRegisterSession(RegisterSessionMessage(
          name: "rq-attrib-older", version: "1", metadata: metadataNone()))
        let olderAnswer = older.rawRegister(olderPayload)
        check olderAnswer.header.messageKind == rqSessionRegistered
        var registered: SessionRegisteredMessage
        check decodeSessionRegistered(olderAnswer.payload, registered)
        var olderSession = RunQuotaSession(client: addr older,
          id: registered.sessionId, active: true,
          groupName: InteractiveSessionGroup)
        olderSession.runOneLease("attrib-older")
        olderSession.closeSession()
        older.close()

        # --- a current client meeting an older daemon --------------------
        # The client records the daemon's minor and decides what to send
        # from that record alone, so lowering it is meeting an older daemon
        # (what the apps' `RUNQUOTA_TEST_DAEMON_MINOR` knob does).
        var knobbed = connectDefault()
        knobbed.capabilities.protocolMinor = RunAttributionMinor - 1
        check not knobbed.supportsRunAttribution()
        var knobbedSession = knobbed.registerSession("rq-attrib", "1",
          attribution = RunAttribution(workspaceId: Workspace,
            gitCommit: Commit, gitBranch: Branch))
        knobbedSession.runOneLease("attrib-knobbed")
        knobbedSession.closeSession()
        knobbed.close()

        # --- malformed attributions are refused --------------------------
        var refused = connectDefault()
        expect RunQuotaClientError:
          discard refused.registerSession("rq-attrib", "1",
            attribution = RunAttribution(gitCommit: "not-a-commit"))
        # The same registration, raw: the daemon refuses it too.
        var bad = RegisterSessionMessage(name: "rq-attrib", version: "1",
          metadata: metadataNone(),
          attribution: RunAttribution(gitCommit: "ABCDEF"))
        let badAnswer = refused.rawRegister(encodeRegisterSession(bad))
        check badAnswer.header.messageKind != rqSessionRegistered
        refused.close()

        # --- read back through the query interface -----------------------
        let statedRow = exportedRun("attrib-stated")
        check statedRow["run_workspace_id"].getStr == Workspace
        check statedRow["run_git_commit"].getStr == Commit
        check statedRow["run_git_branch"].getStr == Branch

        let detachedRow = exportedRun("attrib-detached")
        check detachedRow["run_git_commit"].getStr == Commit
        check detachedRow["run_git_branch"].kind == JNull
        check detachedRow["run_workspace_id"].kind == JNull

        for key in ["attrib-silent", "attrib-older", "attrib-knobbed"]:
          let row = exportedRun(key)
          checkpoint key
          # NULL, not "": the negative control.
          check row["run_workspace_id"].kind == JNull
          check row["run_git_commit"].kind == JNull
          check row["run_git_branch"].kind == JNull
          # The run itself was recorded: the NULLs are not a missing join.
          check row["run_tool"].kind == JString
      finally:
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard
