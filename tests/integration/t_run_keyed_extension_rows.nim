## A client declares a RUN-KEYED extension and records rows for its own run
## with no execution at all (`RunExtensionMinor`), and reads them back over
## the socket (Observation Store § Domain Extensions).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE FAILS UNDER.
##
## * A session that ran nothing leaves rows keyed by its run: read back
##   through `queryStats(statsSubjectExtensionRows)`, with `run_id` and
##   `row_index` first, and no execution in the export. Mutation: the
##   daemon not dispatching `rqRunExtensionRow` (or resolving no run) leaves
##   nothing to read, and `extension_rows_refused` moves.
## * Each session's rows name ITS run: two sessions' rows carry two run ids.
## * A client that meets an older daemon is refused locally
##   (`refused-unstorable-version`) and sends nothing.
## * A run-keyed row naming another connection's session is refused and
##   counted, never written.
##
## NO MOCKS: the real `runquotad`, the real client library, a real store.

when defined(linux) or defined(macosx):
  import std/[json, os, osproc, sets, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import daemon_binary
  import pinned_cpu_pressure
  import private_daemon_fixture

  const
    GiB = 1024'i64 * 1024 * 1024
    ExtensionId = "rk_wire_cache"
    Owner = "runquota-run-keyed-wire"

  proc steps(): seq[LadderStep] =
    @[@[createRunTable([
      ladderColumn("compatibility_key", lctText, required = true),
      ladderColumn("hits", lctInteger, required = true)])]]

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

  proc refusedRows(client: var RunQuotaClient): int64 =
    ## Read on the connection the rows went out on, so the daemon has handled
    ## every one of them before it answers.
    parseJson(client.inspectionJson("observations"))["observations"]{
      "extension_rows_refused"}.getBiggestInt(-1)

  proc row(session: var RunQuotaSession; index: uint32; key: string;
           hits: int64) =
    session.recordRunExtensionRow(index, ExtensionId, 1,
      ["compatibility_key", "hits"], [wireText(key), wireInt(hits)])

  suite "run-keyed extension rows over the socket":
    test "a session that ran nothing records rows keyed by its run":
      let root = scratchDir("rqrunkeyed")
      let socket = root / "ep" / "d.sock"
      var daemon: Process = nil
      try:
        daemon = startDaemon(root, socket)
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        prerequisite awaitCapture(socket), "capture never came on"
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")

        var first = connectDefault()
        check first.supportsRunExtensions()
        var one = first.registerSession("rq-runkeyed", "1")
        check one.declareExtension(ExtensionId, Owner, 1, steps()) == ""
        one.row(0, "key-a", 3)
        one.row(1, "key-b", 1)

        var second = connectDefault()
        var two = second.registerSession("rq-runkeyed", "1")
        check two.declareExtension(ExtensionId, Owner, 1, steps()) == ""
        two.row(0, "key-a", 5)
        # A row naming the FIRST connection's session, sent from the second.
        var foreign = one
        foreign.client = addr second
        foreign.row(7, "stolen", 1)
        check second.refusedRows() == 1

        # An older daemon is told nothing.
        var older = connectDefault()
        older.capabilities.protocolMinor = RunExtensionMinor - 1
        var three = older.registerSession("rq-runkeyed", "1")
        check three.declareExtension(ExtensionId, Owner, 1, steps()) ==
          "refused-unstorable-version"
        three.closeSession()
        older.close()

        check first.refusedRows() == 1
        one.closeSession()
        two.closeSession()
        first.close()
        second.close()

        var reader = connectDefault()
        let answer = reader.queryStats(statsSubjectExtensionRows,
          extensionId = ExtensionId,
          extensionColumns = ["compatibility_key", "hits"])
        check answer.extensionRows.len == 3
        var runs = initHashSet[string]()
        var seen: seq[string] = @[]
        for entry in answer.extensionRows:
          check entry.columns == @["run_id", "row_index",
            "compatibility_key", "hits"]
          check entry.executionId == ""
          runs.incl(entry.values[0])
          seen.add(entry.values[1] & ":" & entry.values[2] & ":" &
            entry.values[3])
        check runs.len == 2
        check "0:key-a:3" in seen
        check "1:key-b:1" in seen
        check "0:key-a:5" in seen
        # Nothing executed: the export has no row.
        check reader.queryStats(statsSubjectExport).extensionRows.len == 0
        reader.close()
      finally:
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard
