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
## * A run's rows are CAPPED, per run and per run per extension
##   (`MaxRunExtensionRowsPerRun`, `MaxRunExtensionRowsPerRunExtension`,
##   lowered for the test by the apps' `RUNQUOTA_TEST_RUN_EXTENSION_ROW_CAPS`
##   knob): a row past either cap is refused, counted in both
##   `extension_rows_refused` and `run_extension_rows_capped`, and never
##   written, while the next run starts from nothing. Mutations: dropping
##   the per-extension check writes the third row of the first extension;
##   dropping the per-run check writes the second row of the other; keying
##   the tally on the extension alone (or never forgetting it) refuses the
##   second run's row; not counting a capped refusal leaves
##   `run_extension_rows_capped` at 0; not charging it to the run leaves the
##   first run's end record (`run_ends.dropped_observations`, read with the
##   `sqlite3` tool after the daemon wrote it) at 0.
##
## NO MOCKS: the real `runquotad`, the real client library, a real store.

when defined(linux) or defined(macosx):
  import std/[json, os, osproc, sets, strtabs, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import daemon_binary
  import named_host_file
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

  proc startDaemon(root, socket: string; rowCaps = ""): Process =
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
    let env = privateEnv(socket)
    if rowCaps.len > 0:
      env["RUNQUOTA_TEST_RUN_EXTENSION_ROW_CAPS"] = rowCaps
    startProcess(daemonPath(), env = env, args = args,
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

  proc cappedRows(client: var RunQuotaClient): int64 =
    parseJson(client.inspectionJson("observations"))["observations"]{
      "run_extension_rows_capped"}.getBiggestInt(-1)

  proc row(session: var RunQuotaSession; index: uint32; key: string;
           hits: int64; extension = ExtensionId) =
    session.recordRunExtensionRow(index, extension, 1,
      ["compatibility_key", "hits"], [wireText(key), wireInt(hits)])

  proc sqliteScalar(db, sql: string): string =
    ## A committed-state read through the sqlite3 tool, as
    ## `t_daemon_run_losses_reach_the_run` reads `run_ends`.
    let (text, code) = execCmdEx(quoteShell(findExe("sqlite3")) & " " &
      quoteShell(db) & " " & quoteShell(sql))
    if code != 0: "" else: text.strip()

  proc awaitScalar(db, sql, expected: string): bool =
    for _ in 0 ..< 1200:
      if sqliteScalar(db, sql) == expected:
        return true
      sleep(50)

  proc rowsOf(reader: var RunQuotaClient; extension: string): seq[string] =
    ## `run|index|key` of every row of ``extension``.
    let answer = reader.queryStats(statsSubjectExtensionRows,
      extensionId = extension,
      extensionColumns = ["compatibility_key", "hits"])
    for entry in answer.extensionRows:
      result.add(entry.values[0] & "|" & entry.values[1] & "|" &
        entry.values[2])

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

    test "a run's rows are capped per run and per run per extension":
      const OtherExtension = "rk_wire_other"
      let root = scratchDir("rqrunkeyedcap")
      let socket = root / "ep" / "d.sock"
      var daemon: Process = nil
      try:
        # At most 3 rows a run, and 2 of any one extension.
        daemon = startDaemon(root, socket, rowCaps = "3,2")
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        prerequisite awaitCapture(socket), "capture never came on"
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")

        var client = connectDefault()
        prerequisite client.supportsRunExtensions(),
          "the daemon does not take run-keyed rows"
        var first = client.registerSession("rq-runkeyed-cap", "1")
        check first.declareExtension(ExtensionId, Owner, 1, steps()) == ""
        check first.declareExtension(OtherExtension, Owner, 1, steps()) == ""
        first.row(0, "a0", 1)
        first.row(1, "a1", 1)
        check client.refusedRows() == 0
        check client.cappedRows() == 0
        # The third row of one extension: past its per-extension cap.
        first.row(2, "a2", 1)
        check client.refusedRows() == 1
        check client.cappedRows() == 1
        # The other extension's first row is the run's third: admitted.
        first.row(0, "b0", 1, OtherExtension)
        check client.refusedRows() == 1
        # Its second is the run's fourth: past the per-run cap.
        first.row(1, "b1", 1, OtherExtension)
        check client.refusedRows() == 2
        check client.cappedRows() == 2
        first.closeSession()

        # A new run starts from nothing.
        var second = client.registerSession("rq-runkeyed-cap", "1")
        check second.declareExtension(ExtensionId, Owner, 1, steps()) == ""
        second.row(0, "c0", 1)
        check client.refusedRows() == 2
        check client.cappedRows() == 2
        second.closeSession()
        client.close()

        var reader = connectDefault()
        let rows = reader.rowsOf(ExtensionId)
        let others = reader.rowsOf(OtherExtension)
        reader.close()
        var keys: seq[string] = @[]
        var runs = initHashSet[string]()
        for entry in rows:
          let parts = entry.split('|')
          keys.add(parts[^1])
          runs.incl(parts[0])
        check rows.len == 3
        check "a0" in keys
        check "a1" in keys
        check "c0" in keys
        check "a2" notin keys
        check runs.len == 2
        check others.len == 1 and others[0].endsWith("|0|b0")
        # The first run's two capped rows are in its end record; the
        # second's is clean.
        check awaitScalar(root / "observations.sqlite3",
          "select group_concat(dropped_observations, ',') from " &
          "(select dropped_observations from run_ends " &
          "order by dropped_observations);", "0,2")
      finally:
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard
