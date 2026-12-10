## An extension declaration is DATA, and a ladder of SQL text is never run.
##
## The defect this pins: a client's extension ladder used to be SQL the
## daemon ran as text with its own rights on the whole store, so one
## declaration could drop a spine trigger and attach a file of its choosing.
## Measured against a real daemon before the fix: `executions_immutable` was
## gone and a planted database existed.
##
## WHAT IS GUARDED, each with the mutation that breaks it:
##
## 1. The record's hostile declaration -- a step that commits, drops
##    `executions_immutable` and attaches a file -- sent as SQL text by a
##    client that announced minor 14 is answered `refused-format`; the
##    trigger survives and no file appears. Mutation: let the daemon run the
##    text form again (`prepareDeclaration` calling the store for it), and
##    the trigger is gone.
## 2. A client that announced the data form's minor and sends a ladder that
##    breaks a rule of it (a payload column named `host_id`) is answered
##    `refused-format` and nothing is created. Mutation: drop the store's
##    `declarationRefusal` check, and the composer writes a table whose key
##    column is declared twice, which SQLite refuses as a failed migration
##    rather than a format refusal.
## 2a. A data-form ladder that breaks a wire rule (an operation kind this
##    minor does not define) is answered `refused-format`, not with a
##    protocol error. Mutation: send the decode failure as a diagnostic
##    again, and the answer is not an `ExtensionDeclared`.
## 3. The control: the same client library a product uses declares a ladder
##    in the data form and it is `created`, so the refusals above are about
##    the form and not about declarations at all.
##
## NO MOCKS: the built `runquotad` with capture on, a real store, real
## frames over the real socket. The older client is the protocol's own
## encoders with an older minor in its `Hello`, which is all an older client
## is.

when defined(linux) or defined(macosx):
  import std/[options, os, osproc, strutils, unittest]

  import runquota_client
  import runquota_codec
  import runquota_core
  import runquota_ipc
  import runquota_protocol
  import runquota_ladder
  import private_daemon_fixture

  proc rawRequest(connection: var LocalConnection; kind: RqspMessageKind;
                  requestId: uint64; payload: string): RqspFrame =
    connection.sendFrame(encodeFrame(kind, FrameFlagRequest, requestId,
      payload))
    var diagnosticSeen: Diagnostic
    prerequisite(connection.receiveFrame(result, diagnosticSeen,
      timeoutMs = 10_000), "no answer to " & $kind & ": " &
      diagnosticSeen.message)

  proc rawSession(connection: var LocalConnection; minor: int): SessionId =
    let hello = rawRequest(connection, rqHello, 1, encodeHello(HelloMessage(
      clientName: "declaring-client", clientVersion: "0",
      minProtocolMajor: RqspProtocolMajor,
      maxProtocolMajor: RqspProtocolMajor,
      processId: uint64(getCurrentProcessId()),
      userId: uint64(currentProcessOwnerId().get(0)),
      desiredCapabilities: "m1-lease rqsp-minor=" & $minor)))
    prerequisite(hello.header.messageKind == rqHelloOk, "Hello refused")
    let registered = rawRequest(connection, rqRegisterSession, 2,
      encodeRegisterSession(RegisterSessionMessage(name: "declaring",
        version: "0", metadata: metadataNone())))
    var session: SessionRegisteredMessage
    prerequisite(decodeSessionRegistered(registered.payload, session),
      "no session")
    session.sessionId

  proc declaredAnswer(frame: RqspFrame): ExtensionDeclaredMessage =
    prerequisite(frame.header.messageKind == rqExtensionDeclared,
      "not an ExtensionDeclared: " & $frame.header.messageKind)
    prerequisite(decodeExtensionDeclared(frame.payload, result),
      "undecodable ExtensionDeclared")

  proc storeObjects(store: string): string =
    execProcess("sqlite3", args = [store,
      "select group_concat(name, ',') from (select name from sqlite_master " &
      "order by name);"], options = {poUsePath}).strip()

  suite "extension declarations are data":
    let root = scratchDir("rqdecl")
    let socket = root / "d.sock"
    let store = root / "observations.sqlite3"
    let planted = root / "planted.db"
    var args: seq[string] = @[]
    for arg in daemonArgs(root, socket,
        ["--observation-db", store, "--measurement", "capture=on"]):
      if arg != "--no-write-stats": args.add(arg)
    var daemon = launchOwned(root, socket, privateEnv(socket), args)
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)

    # The store is verified after the endpoint binds; a declaration before
    # that is answered `unavailable`. Wait for the client's own control
    # declaration to be accepted, which is also case 3.
    var client = runquota_client.connectDefault()
    var current = client.registerSession("current", "0")
    var controlOutcome = "unavailable"
    for _ in 0 ..< 600:
      controlOutcome = current.declareExtension("decl_control", "decl-test",
        1, @[@[createTable([ladderColumn("label", lctText, required = true)])]])
      if controlOutcome != "unavailable": break
      sleep(100)

    test "the record's hostile SQL ladder from a minor-14 client runs nothing":
      var connection = connectEndpoint(endpointForPath(socket))
      defer: connection.close()
      let session = rawSession(connection, 14)
      let hostile = "commit; drop trigger executions_immutable; " &
        "attach database '" & planted & "' as p; create table p.planted (x); " &
        "insert into p.planted values ('written by a client'); " &
        "detach database p; begin;"
      let answer = declaredAnswer(rawRequest(connection, rqDeclareExtension, 3,
        encodeDeclareExtension(DeclareExtensionMessage(sessionId: session,
          extensionId: "hostile", owner: "decl-test", schemaVersion: 1,
          migrations: @[hostile]))))
      check not answer.accepted
      check answer.outcome == "refused-format"
      check not fileExists(planted)

    test "a data-form ladder that breaks a rule is refused as its format":
      var connection = connectEndpoint(endpointForPath(socket))
      defer: connection.close()
      let session = rawSession(connection, int(ExtensionSchemaMinor))
      let answer = declaredAnswer(rawRequest(connection, rqDeclareExtension, 3,
        encodeDeclareExtension(DeclareExtensionMessage(sessionId: session,
          extensionId: "decl_keyed", owner: "decl-test", schemaVersion: 1,
          declarative: true,
          steps: @[@[createTable([ladderColumn("host_id", lctText)])]]))))
      check not answer.accepted
      check answer.outcome == "refused-format"

    test "a data-form ladder that breaks a wire rule is refused as its format":
      # An operation kind this minor does not define is a refused format,
      # answered as one, not a broken peer.
      var connection = connectEndpoint(endpointForPath(socket))
      defer: connection.close()
      let session = rawSession(connection, int(ExtensionSchemaMinor))
      var w = writer()
      w.writeU64(session.value)
      w.writeString("decl_kind")
      w.writeString("decl-test")
      w.writeU32(1'u32)
      w.writeU32(1'u32)
      w.writeU32(1'u32)
      w.writeU8(4'u8)
      let answer = declaredAnswer(rawRequest(connection, rqDeclareExtension, 3,
        w.data))
      check not answer.accepted
      check answer.outcome == "refused-format"

    test "the control: the client library's data-form declaration is created":
      check controlOutcome == ""

    current.closeSession()
    client.close()
    stopOwned(daemon)

    test "after the daemon stops, the spine trigger survived and nothing was planted":
      let objects = storeObjects(store)
      checkpoint objects
      check "executions_immutable" in objects.split(',')
      check "ext_decl_control" in objects.split(',')
      check "ext_hostile" notin objects.split(',')
      check "ext_decl_keyed" notin objects.split(',')
      check "ext_decl_kind" notin objects.split(',')
      check not fileExists(planted)
    removeDir(root)
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_extension_declaration_is_data", "Linux and macOS",
    "its fixtures drive a private runquotad over a Unix-domain socket; the Windows daemon takes the same declaration path")
