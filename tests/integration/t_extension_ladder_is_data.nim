## A client's SQL ladder never runs in the daemon (RunQuota-Observation-Store.md
## § Declarations are data).
##
## THE FINDING. A `DeclareExtension` used to carry its ladder as SQL text,
## which `runquotad` ran with its own rights on the whole store. Measured
## against a released daemon: a declaration answered `refused-shape` had
## already dropped the spine's `executions_immutable` trigger and written a
## database file at a path the client chose. On a provisioned host any member
## of the rendezvous group can open a session, so one frame let one user make
## every user's executions mutable.
##
## WHAT IS ASSERTED, AGAINST A REAL `runquotad`:
##
## * hostile_sql_ladder_is_refused. A client that speaks RQSP by hand,
##   announcing minor 14 (before the ladder became data), registers a session
##   and declares an extension whose ladder drops `executions_immutable`,
##   attaches a file and writes into it. The answer is `refused-format`, the
##   trigger is still there, and the file was never created. Falsifying
##   mutation: running the legacy SQL ladder again (the daemon before this
##   change) answers `refused-shape` with the trigger gone and the file
##   written, and every check of the case fails.
## * declarative_ladder_through_the_client. The client library (minor 15)
##   declares the same extension as data, with a default whose text spells
##   SQL; it is `created`, the trigger survives, and a row is written and
##   read back. This is the control that the refusal above is about SQL text
##   and not about declaring at all.
##
## NO MOCKS: the built `runquotad`, a real Unix-domain socket and the SQLite
## store the daemon wrote.

when defined(linux) or defined(macosx):
  import private_broker_owner
  import std/[options, os, osproc, strutils, times, unittest]

  from runquota_ipc import endpointDirectoryPermissions
  import runquota_client
  import runquota_codec
  import runquota_core
  import runquota_ipc
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import scratch_root
  import daemon_endpoint

  const
    ProbeExtension = "ladder_probe"
    MiB = 1024'u64 * 1024'u64

  proc scratchRoot(name: string): string =
    result = getTempDir() / (name & "-" & $getCurrentProcessId())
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

  proc startDaemon(socketPath, identityFile: string): Process =
    result = startProcess(daemonPath(),
      args = @["--socket", socketPath,
               "--host-identity-file", identityFile,
               "--measurement", "capture=on",
               "--ambient-sample-interval-millis", "0"],
      options = {poStdErrToStdOut})
    for _ in 0 ..< 400:
      if endpointIsBound(socketPath): break
      sleep(25)
    discard readRequiredStartupLines(result, 3, "t_extension_ladder_is_data")

  proc stop(process: Process) =
    if process.running:
      process.terminate()
      discard process.waitForExit(5000)
    if process.running:
      process.kill()
      discard process.waitForExit(5000)
    process.close()

  proc request(raw: var LocalConnection; kind: RqspMessageKind;
               id: uint64; payload: string): RqspFrame =
    raw.sendFrame(encodeFrame(kind, FrameFlagRequest, id, payload))
    doAssert raw.receiveFrame(result, 30_000),
      "no answer to " & $kind & " within 30 s"
    doAssert result.header.requestId == id

  proc triggerPresent(dbPath: string): bool =
    let store = openObservationStore(dbPath)
    store.runQuery("select count(*) from sqlite_master where type = " &
      "'trigger' and name = 'executions_immutable';") == @[@["1"]]

  suite "an extension ladder is data":
    test "hostile_sql_ladder_is_refused":
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let root = scratchRoot("rq-ladder-sql")
      defer: removeScratchRoot(root)
      var policy: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(policy)
      let socketPath = rendezvousDir(root, policy) / "d.sock"
      let state = hostStateDir(root)
      let dbPath = state / "observations.sqlite3"
      let outside = root / "outside.sqlite3"
      let daemon = startDaemon(socketPath, state / "host-id")
      try:
        var raw = connectEndpoint(endpointForPath(socketPath))
        defer: raw.close()
        let ownerId = currentProcessOwnerId()
        let hello = raw.request(rqHello, 1, encodeHello(HelloMessage(
          clientName: "ladder-sql", clientVersion: "1",
          minProtocolMajor: RqspProtocolMajor,
          maxProtocolMajor: RqspProtocolMajor,
          processId: uint64(getCurrentProcessId()),
          userId: (if ownerId.isSome: uint64(ownerId.get) else: 0'u64),
          # Minor 14: a client from before the ladder became data.
          desiredCapabilities: "m1-lease " &
            clientMinorAnnouncement(MemoryCapMinor))))
        check hello.header.messageKind == rqHelloOk
        let registered = raw.request(rqRegisterSession, 2,
          encodeRegisterSession(RegisterSessionMessage(name: "ladder-sql",
            version: "1")))
        check registered.header.messageKind == rqSessionRegistered
        var session: SessionRegisteredMessage
        check decodeSessionRegistered(registered.payload, session)
        # The record's hostile step, after a create that would pass the
        # shape check: it unprotects every user's executions and writes a
        # file at a path the client chose.
        let ladder = "create table ext_" & ProbeExtension & " (host_id " &
          "text not null, execution_id text not null, label text, " &
          "primary key (host_id, execution_id), foreign key (host_id, " &
          "execution_id) references executions(host_id, execution_id));\n" &
          "drop trigger executions_immutable;\n" &
          "attach database '" & outside & "' as outside;\n" &
          "create table outside.loot (x integer);\n" &
          "insert into outside.loot values (1);\n"
        let declared = raw.request(rqDeclareExtension, 3,
          encodeDeclareExtension(DeclareExtensionMessage(
            sessionId: session.sessionId, extensionId: ProbeExtension,
            owner: "ladder-test", schemaVersion: 1, migrations: @[ladder]),
            asData = false))
        check declared.header.messageKind == rqExtensionDeclared
        var answer: ExtensionDeclaredMessage
        check decodeExtensionDeclared(declared.payload, answer)
        check not answer.accepted
        check answer.outcome == "refused-format"
        check not fileExists(outside)
      finally:
        daemon.stop()
        closePooledConnections()
      check triggerPresent(dbPath)
      let store = openObservationStore(dbPath)
      check not store.extensionTableExists("ext_" & ProbeExtension)
      check store.readExtensionRegistry().len == 0
      check not fileExists(outside)
      closePooledConnections()

    test "declarative_ladder_through_the_client":
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let root = scratchRoot("rq-ladder-data")
      defer: removeScratchRoot(root)
      var policy: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(policy)
      let socketPath = rendezvousDir(root, policy) / "d.sock"
      let state = hostStateDir(root)
      let dbPath = state / "observations.sqlite3"
      putEnv("RUNQUOTA_SOCKET", socketPath)
      let daemon = startDaemon(socketPath, state / "host-id")
      try:
        var client = runquota_client.connectDefault()
        check client.capabilities.protocolMinor >= ExtensionSchemaMinor
        var session = client.registerSession("ladder-data", "0.1.0")
        let steps = [ExtensionStep(operations: @[createTable([
          column("label", ectText, required = true).withDefault(
            textLiteral("'); drop trigger executions_immutable; --")),
          column("count", ectInteger)])])]
        check session.declareExtension(ProbeExtension, "ladder-test", 1,
          steps) == ""
        # A ladder that breaks a rule is refused without a round trip.
        check session.declareExtension("ladder_bad", "ladder-test", 1,
          [ExtensionStep(operations: @[createTable([
            column("host_id", ectText)])])]) == "refused-format"
        var request = resourceRequest("ladder-data", milliCpu(1000),
          bytes(64'u64 * MiB))
        request.commandStatsId = "ladder-data"
        var lease = session.requestLease(request)
        lease.markStarting()
        lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
        lease.finish(outcome = succeeded(), peakMemoryBytes = 1_000_000'u64,
          processCount = 1'u32)
        let leaseId = lease.id.value
        lease.release()
        session.recordExtensionRow(leaseId, ProbeExtension, 1, ["count"],
          [wireInt(7)])
        # The row is one-way and written by the daemon's background writer;
        # wait until it is in the store before stopping the daemon.
        let deadline = epochTime() + 10.0
        while epochTime() < deadline:
          let probe = openObservationStore(dbPath)
          if probe.captureEnabled and
              probe.extensionRowCount(ProbeExtension) >= 1:
            break
          sleep(50)
        session.closeSession()
        client.close()
      finally:
        daemon.stop()
        closePooledConnections()
      check triggerPresent(dbPath)
      let store = openObservationStore(dbPath)
      # The row took the declared default for the column it did not name:
      # the text exactly as declared.
      check store.readExtensionColumns(ProbeExtension, ["label", "count"]) ==
        @[@["'); drop trigger executions_immutable; --", "7"]]
      closePooledConnections()
