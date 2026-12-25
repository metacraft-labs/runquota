## Sized sub-leases are held to their parent's memory only when somebody
## chose that figure.
##
## WHY. A plain `runquota run --width 4 -- repro build` declares 128 MiB
## because the CLI has to declare something. Holding the build's actions to
## it would run them one at a time, for a figure nobody wrote.
##
## THE CASES, and the mutation each fails under:
##
## * under `run`, `acquire` and `jobserver` without a memory option the
##   daemon marks the lease's memory as no figure, and with one as a figure
##   (`leases --json`). Under the plain `run` two requests of 600 MiB overlap
##   and hold 0 bytes; under `run --mem 1GiB` they do not (mutation: ignore
##   the default bit);
## * A PARENT WHOSE CLIENT PREDATES THE BIT stated 1 GiB, but cannot say that
##   it did: the same two overlap (mutation: treat it as stated). The control
##   is the same `Hello` with this build's minor;
## * A PARENT RECHARGED AFTER A DAEMON RESTART: the lease file does not
##   record where the figure came from, so they overlap too (mutation: treat
##   it as stated);
## * TO AN OLDER DAEMON the client library sends neither bit, and asks for a
##   sized sub-lease with 0 bytes (mutation: send a bit whatever the daemon
##   announced).
##
## No mocks: the shipped CLI and `runquotad`, private daemons, real
## processes. The older client is this build's codec announcing an older
## minor: what the daemon goes by is that announcement.

when defined(posix):
  import std/[json, options, os, osproc, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_ipc
  import runquota_protocol
  import daemon_binary
  import daemon_restart_fixture
  import sized_sub_lease_fixture

  template overlap(client: var RunQuotaClient; session: var RunQuotaSession;
                   parent: ParentLeaseRef): bool =
    ## Whether two sized requests of 600 MiB run at once under `parent`.
    ## When they do they must hold nothing, and when not, 600 MiB.
    ##
    ## A template because it checks ("Checks in a helper", tests/README.md).
    block:
      # A template puts the caller's expression at every use: evaluate it once.
      let under = parent
      var first = session.askFor(under, "first", 600 * MiB)
      var second = session.askFor(under, "second", 600 * MiB)
      check first.granted
      let together = second.granted
      check client.rowOf("first").memoryHeld ==
        (if together: 0'u64 else: 600 * MiB)
      first.lease.release()
      check session.awaitGrant(second)
      second.lease.release()
      together

  proc connectAnnouncing(socket: string; minor: uint16): RunQuotaClient =
    ## A client whose `Hello` announces `minor` and that sends what a client
    ## of that minor sends.
    var connection = connectEndpoint(endpointForPath(socket))
    connection.sendFrame(encodeFrame(rqHello, FrameFlagRequest, 1'u64,
      encodeHello(HelloMessage(clientName: "older", clientVersion: "0",
        minProtocolMajor: RqspProtocolMajor,
        maxProtocolMajor: RqspProtocolMajor,
        processId: uint64(getCurrentProcessId()),
        userId: uint64(currentProcessOwnerId().get),
        desiredCapabilities: "m1-lease " & clientMinorAnnouncement(minor)))))
    var frame: RqspFrame
    var why = okDiagnostic()
    prerequisite connection.receiveFrame(frame, why, 5000), why.message
    var ok: HelloOkMessage
    prerequisite decodeHelloOk(frame.payload, ok), "no HelloOk"
    result = RunQuotaClient(connection: connection, nextRequestId: 1'u64,
      state: csConnected, daemonId: ok.daemonId, flow: ok.flow,
      capabilities: ok.capabilities, daemonRunId: ok.daemonRunId)
    result.capabilities.protocolMinor =
      min(result.capabilities.protocolMinor, minor)

  suite "a parent whose memory nobody chose":
    test "the shipped clients say which figure is a default":
      let daemon = startSizedDaemon("rqszd")
      defer: daemon.stop()
      let env = privateEnv(daemon.socket)
      for (args, stated) in {
          "run --width 4": false,
          "run --width 4 --mem 1GiB": true,
          "run --width 4 --expect-mem 1GiB": true,
          "acquire --cpu 4000": false,
          "acquire --cpu 4000 --mem 1GiB": true,
          "jobserver --width 4": false,
          "jobserver --width 4 --mem 1GiB": true}:
        checkpoint args
        let go = daemon.root / "go"
        let started = daemon.root / "started"
        removeFile(go)
        removeFile(started)
        let outer = startProcess(cliPath(), env = env,
          options = {poStdErrToStdOut},
          args = args.splitWhitespace() & @["--stats-key", "outer", "--",
            "/bin/sh", "-c",
            # Never empty: a jobserver's command has no parent lease to name.
          "printf 'lease=%s' \"$RUNQUOTA_PARENT_LEASE\" > \"$1.new\"; " &
          "mv \"$1.new\" \"$1\"; n=0; " &
          "while [ ! -e \"$2\" ] && [ $n -lt 1200 ]; " &
          "do sleep 0.1; n=$((n + 1)); done", "sh", started, go])
        defer: killAndClose(outer)
        prerequisite awaitFile(started), "the command did not start: " & args
        var client = runquota_client.connectDefault()
        defer: client.close()
        var row: JsonNode
        for lease in parseJson(client.inspectionJson("leases"))["leases"]:
          if lease["command_stats_id"].getStr() == "outer": row = lease
        prerequisite not row.isNil, "no lease for " & args
        check row["memory_is_figure"].getBool() == stated
        if args.startsWith("run"):
          let parent = parseParentLease(
            readFile(started).split("lease=", 1)[^1])
          prerequisite parent.isSome, "no parent reference"
          var session = client.registerSession("sized", "1")
          if not stated:
            check client.overlap(session, parent.get)
          elif "--mem" in args:
            check not client.overlap(session, parent.get)
          session.closeSession()
        writeFile(go, "")
        check finishedWithin(outer, 30_000)

    test "a client that predates the bit":
      let daemon = startSizedDaemon("rqszo")
      defer: daemon.stop()
      for (minor, expected) in {SizedSubLeaseMinor - 1'u16: true,
          SizedSubLeaseMinor: false}:
        checkpoint "minor " & $minor
        var older = connectAnnouncing(daemon.socket, minor)
        defer: older.close()
        var owner = older.registerSession("owner", "1")
        var parent = owner.statedParent(1 * GiB)
        var client = runquota_client.connectDefault()
        defer: client.close()
        var session = client.registerSession("sized", "1")
        check client.overlap(session, parent.parentLeaseReference()) ==
          expected
        parent.release()
        session.closeSession()
        owner.closeSession()

    test "neither bit goes to an older daemon":
      let daemon = startSizedDaemon("rqszn")
      defer: daemon.stop()
      var client = runquota_client.connectDefault()
      defer: client.close()
      check client.supportsSizedSubLeases()
      var session = client.registerSession("sized", "1")
      let request = resourceRequest("parent", milliCpu(4000),
        bytes(1 * GiB)).withDefaultMemory()
      # Control: to this daemon the bit goes, so the figure is a default.
      var parent = session.requestLease(request)
      check not client.leaseRow(parent.id)["memory_is_figure"].getBool()
      parent.release()
      # The client now takes the daemon for one minor older. This daemon
      # still reads both bits, so one sent anyway shows in its rows.
      client.capabilities.protocolMinor = SizedSubLeaseMinor - 1'u16
      check not client.supportsSizedSubLeases()
      parent = session.requestLease(request)
      check client.leaseRow(parent.id)["memory_is_figure"].getBool()
      var ask = session.askFor(parent.parentLeaseReference(), "old",
        600 * MiB)
      check ask.granted
      check not client.rowOf("old")["memory_sized"].getBool()
      check client.rowOf("old").memoryHeld == 0
      ask.lease.release()
      parent.release()
      session.closeSession()

    test "a parent recharged after a daemon restart":
      var scene = newScene("rqszc")
      defer: scene.cleanup()
      scene.startDaemon()
      useEndpoint(scene.socket)
      let started = scene.root / "started"
      let outer = scene.startRunquota(["run", "--width", "4", "--mem",
        "1GiB", "--stats-key", "outer", "--", "/bin/sh", "-c",
        "printf '%s' \"$RUNQUOTA_PARENT_LEASE\" > \"$1.new\"; " &
        "mv \"$1.new\" \"$1\"; n=0; " &
        "while [ ! -e \"$2\" ] && [ $n -lt 1200 ]; " &
        "do sleep 0.1; n=$((n + 1)); done", "sh", started,
        scene.root / "go"])
      defer: killAndClose(outer)
      prerequisite awaitFile(started), "the parent did not start"
      let parent = parseParentLease(readFile(started))
      prerequisite parent.isSome, "no parent reference"
      block:
        var client = runquota_client.connectDefault()
        defer: client.close()
        var session = client.registerSession("sized", "1")
        # Before the restart its 1 GiB counts.
        check not client.overlap(session, parent.get)
        session.closeSession()
        # Its record is written when its child is reported.
        var waited = 0
        while scene.leasesJson(){"leases"}{0}{"state"}.getStr() !=
            "running" and waited < 10_000:
          sleep(50)
          waited += 50
      scene.crashDaemon()
      scene.startDaemon()
      var client = runquota_client.connectDefault()
      defer: client.close()
      var session = client.registerSession("sized", "1")
      check scene.leasesJson(){"leases"}{0}{"recharged"}.getBool()
      check client.overlap(session, parent.get)
      session.closeSession()
      writeFile(scene.root / "go", "")
      check finishedWithin(outer, 30_000)
else:
  import ../support/reasoned_skip
  platformUnavailable("t_default_parent_memory_gates_nothing", "POSIX",
    "its fixtures drive private runquotad processes over Unix-domain sockets")
