## The fleet store's host half, end to end through a real daemon
## (docs/database.md, "Shipping to the fleet store").
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A host file with `[fleet]` turns the journal on once the store is
##   open: a finished lease's execution is journaled. Mutation: the daemon
##   not applying the journal plan after install (`applyFleetJournal`).
## * `ExportSince` from the daemon's own account writes one service-class
##   artifact (the owner is named by `share-owners`) carrying that
##   execution, and answers its range; `AckExport` moves the cursor, which
##   `runquota fleet status --json` reports.
## * The artifact is created with mode 0600 before SQLite writes into it,
##   in a spool of mode 0700. Mutation: the daemon not passing its
##   store-file creator (the artifact comes out under the umask, 0644).
##   The Windows arm (DACLs set at create, `store_files`) is compiled by
##   `nim check --os:windows` but not executed here: the fixture is POSIX.
## * `BackfillJournal` from the daemon's account journals the acknowledged
##   run and execution again, answers how far back the store reaches, and
##   the next export carries the execution again. Mutation: the daemon not
##   routing `BackfillJournal` to the fleet handler (the request is
##   refused as unknown).
## * `[fleet] defer-while-leased`: while a lease is held `ExportSince` is
##   refused as deferred (stable text `fleet export deferred`) and the
##   deferral's start is reported; once the lease ends the export runs and
##   its ack clears the start. The shipper's configuration (hub, CA file,
##   token file, the deferral switch) is reported by `fleet status --json`.
##   Mutations: the daemon not consulting the deferral (the export runs);
##   live leases not counted (it is never deferred).
## * A daemon whose store is still being opened (its open-time
##   `quick_check` waits behind a real `sqlite3` holding an exclusive lock)
##   refuses `ExportSince` as not ready (stable text `fleet export not
##   ready`), not as "capture is off", and `runquota fleet ship` then exits
##   0 without recording a failure; once the store is open the export runs.
##   Mutations: the daemon answering "capture is off" in that window (the
##   shipper records a failure and backs off); the shipper not reading the
##   not-ready text (it exits 1).
## * `runquota fleet share on|off`, through the real CLI and daemon: an
##   owner the host lists is refused (it ships by configuration); an
##   unlisted owner's `on` makes their next leased run ship in the person
##   class under `default`, and `off` records an erasure, after which the
##   export carries none of their rows. Mutations: the daemon not refusing
##   a listed owner; the export ignoring the erasure.
## * A reload without `[fleet]` turns the journal off, and `ExportSince` and
##   `BackfillJournal` are then refused as not shipping. Mutation: the
##   reload not re-planning the journal (a lease after it is still
##   journaled).
##
## The refusal of a non-administrator is in
## `t_participant_reads_aggregates_only`, which has a real second uid.
##
## NO MOCKS: the real `runquotad` and `runquota` binaries over a real
## socket, the real client library, the store read back. The daemon's CPU
## pressure input is pinned, as in every daemon test.

when defined(linux) or defined(macosx):
  import std/[json, os, osproc, posix, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import daemon_binary
  import pinned_cpu_pressure
  import private_daemon_fixture
  import runquota_observation_store
  import sqlite_lock_holder

  const GiB = 1024'u64 * 1024 * 1024

  proc hostFile(root: string; fleet: bool; deferWhileLeased = false;
                tokenFile = ""; shareOwner = $getuid()) =
    var text = "schema = \"runquota.host-config.v1\"\n"
    if fleet:
      text.add("\n[fleet]\nhub = \"https://hub.example.invalid\"\n" &
        "hub-ca-file = \"/etc/runquota/fleet-hub-ca.pem\"\n" &
        "share-owners = [\"" & shareOwner & "\"]\n")
      if deferWhileLeased:
        text.add("defer-while-leased = true\n")
      if tokenFile.len > 0:
        text.add("token-file = \"" & tokenFile & "\"\n")
    writeFile(root / "host.toml", text)

  proc startDaemon(root, socket: string): Process =
    var args = @["--socket", socket,
      "--host-config", root / "host.toml",
      "--host-identity-file", root / "host-id",
      "--observation-db", root / "observations.sqlite3",
      "--estimate-db", root / "est.sqlite",
      "--cpu-milli", "16000",
      "--memory-bytes", $(16'u64 * GiB),
      "--memory-pressure-source", "unavailable",
      "--ambient-sample-interval-millis", "0",
      "--measurement", "capture=on"]
    args.add(pinnedCpuPressureArgs(root))
    startProcess(daemonPath(), env = privateEnv(socket), args = args,
      options = {poStdErrToStdOut})

  proc fleetStatus(socket: string): JsonNode =
    let (code, text) = cli(privateEnv(socket), ["fleet", "status", "--json"])
    checkpoint text
    if code != 0: newJNull() else: parseJson(text)

  proc awaitJournal(socket: string; on: bool): bool =
    for _ in 0 ..< 400:
      let status = fleetStatus(socket)
      if status.kind == JObject and status{"journal_on"}.getBool == on:
        return true
      sleep(25)

  proc finishOne(key: string) =
    var client = connectDefault()
    defer: client.close()
    var session = client.registerSession("rq-fleet", "1")
    var request = resourceRequest(key, milliCpu(100),
      bytes(1024'u64 * 1024'u64))
    request.commandStatsId = key
    var lease = session.requestLease(request)
    doAssert lease.active
    lease.markStarting()
    lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
    lease.finish(succeeded())
    session.closeSession()

  proc sqliteScalar(db, sql: string): string =
    let (text, code) = execCmdEx(quoteShell(findExe("sqlite3")) & " " &
      quoteShell(db) & " " & quoteShell(sql))
    if code != 0: "error: " & text else: text.strip()

  proc journaled(db, key: string): int =
    let (text, code) = execCmdEx(quoteShell(findExe("sqlite3")) & " " &
      quoteShell(db) & " " & quoteShell("select count(*) from ship_journal " &
      "j join executions e on e.host_id = j.host_id and e.execution_id = " &
      "j.row_id where j.table_name = 'executions' and e.command_stats_id = " &
      "'" & key & "';"))
    if code != 0: -1 else: parseInt(text.strip())

  proc awaitJournaled(db, key: string): bool =
    for _ in 0 ..< 400:
      if journaled(db, key) == 1:
        return true
      sleep(25)

  suite "fleet export through the daemon":
    test "a [fleet] host journals, exports, acknowledges, and stops on reload":
      let root = scratchDir("rqfleetd")
      let socket = root / "ep" / "d.sock"
      let db = root / "observations.sqlite3"
      hostFile(root, fleet = true)
      var daemon: Process = nil
      # A permissive umask, inherited by the daemon, so a file it did NOT
      # create narrow would show it (0644), whatever the runner's umask.
      let savedUmask = umask(Mode(0o022))
      defer: discard umask(savedUmask)
      # A spool left from before, wide and holding a stale file: the
      # daemon narrows its own (POSIX: a real directory of its account).
      createDir(root / "fleet-spool")
      setFilePermissions(root / "fleet-spool", {fpUserRead, fpUserWrite,
        fpUserExec, fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
      try:
        daemon = startDaemon(root, socket)
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
        putEnv("RUNQUOTA_MEMORY_CAP", "none")
        prerequisite awaitJournal(socket, true), "the journal never came on"

        finishOne("fleet-shipped")
        check awaitJournaled(db, "fleet-shipped")

        var client = connectDefault()
        check client.supportsFleetExport()
        let answer = client.exportSince()
        check answer.firstSeq > 0
        check answer.artifacts.len == 1
        if answer.artifacts.len == 1:
          let artifact = answer.artifacts[0]
          check artifact.consentClass == "service"
          # The service class ships under the fleet's `ci` policy.
          check artifact.policy == "ci"
          check artifact.digest.startsWith("sha256:")
          check artifact.rows >= 2   # the run and the execution
          check fileExists(artifact.path)
          # The daemon's alone from their first instant: the artifact is
          # created 0600 before SQLite writes into it, the spool is 0700.
          # (Under the umask set above, a file SQLite created is 0644.)
          check getFilePermissions(artifact.path) == {fpUserRead,
            fpUserWrite}
          check getFilePermissions(artifact.path.parentDir) == {fpUserRead,
            fpUserWrite, fpUserExec}
          # The key itself is redacted under `default`, so count the rows:
          # the store held exactly this one execution when it was exported.
          let (count, code) = execCmdEx(quoteShell(findExe("sqlite3")) &
            " " & quoteShell(artifact.path) & " " & quoteShell(
            "select count(*) from executions;"))
          check code == 0 and count.strip() == "1"
        client.ackExport(AckExportMessage(seq: answer.lastSeq))
        let acked = fleetStatus(socket)
        check acked{"store"}{"acked_seq"}.getBiggestInt ==
          int64(answer.lastSeq)

        # Backfill: the acknowledged run and execution are journaled again,
        # and the next export carries the execution again (the hub's
        # inserts are idempotent, so a re-ship costs transfer only).
        check client.supportsFleetBackfill()
        let filled = client.backfillJournal(0)
        check filled.entries >= 2'u64   # the run and the execution
        check filled.oldestStartedAtUnixMillis > 0
        let again = client.exportSince()
        check again.firstSeq > answer.lastSeq
        check again.artifacts.len == 1
        if again.artifacts.len == 1:
          let (count, code) = execCmdEx(quoteShell(findExe("sqlite3")) &
            " " & quoteShell(again.artifacts[0].path) & " " & quoteShell(
            "select count(*) from executions;"))
          check code == 0 and count.strip() == "1"
        client.ackExport(AckExportMessage(seq: again.lastSeq))
        client.close()

        # Reload without [fleet]: the journal turns off.
        hostFile(root, fleet = false)
        let (reloadCode, reloadText) = cli(privateEnv(socket),
          ["config", "reload"])
        checkpoint reloadText
        check reloadCode == 0
        check awaitJournal(socket, false)
        finishOne("fleet-not-shipped")
        sleep(500)
        check journaled(db, "fleet-not-shipped") == 0
        var after = connectDefault()
        expect RunQuotaClientError:
          discard after.exportSince()
        check "does not ship" in after.lastDiagnostic.message
        expect RunQuotaClientError:
          discard after.backfillJournal(0)
        check "does not ship" in after.lastDiagnostic.message
        after.close()
      finally:
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard
    test "defer-while-leased: no export while a lease is held, then one":
      let root = scratchDir("rqfleetdefer")
      let socket = root / "ep" / "d.sock"
      let db = root / "observations.sqlite3"
      hostFile(root, fleet = true, deferWhileLeased = true)
      var daemon: Process = nil
      try:
        daemon = startDaemon(root, socket)
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
        putEnv("RUNQUOTA_MEMORY_CAP", "none")
        prerequisite awaitJournal(socket, true), "the journal never came on"
        # The shipper's configuration is reported, paths only.
        let configured = fleetStatus(socket)
        check configured{"hub"}.getStr == "https://hub.example.invalid"
        check configured{"hub_ca_file"}.getStr ==
          "/etc/runquota/fleet-hub-ca.pem"
        check configured{"token_file"}.kind == JNull
        check configured{"defer_while_leased"}.getBool
        finishOne("fleet-deferred")
        check awaitJournaled(db, "fleet-deferred")

        # A lease held: the export is deferred, and that is recorded.
        var holder = connectDefault()
        var session = holder.registerSession("rq-fleet-hold", "1")
        var lease = session.requestLease(resourceRequest("fleet-hold",
          milliCpu(100), bytes(1024'u64 * 1024'u64)))
        check lease.active
        var client = connectDefault()
        expect RunQuotaClientError:
          discard client.exportSince()
        check client.lastDiagnostic.message.startsWith(
          "fleet export deferred")
        client.close()
        let deferring = fleetStatus(socket)
        check deferring{"store"}{"deferring_since_unix_millis"}.kind == JInt
        check deferring{"store"}{"forced_after_deferral"}.getInt == 0

        # Released: the export runs, and its ack ends the deferral.
        lease.markStarting()
        lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
        lease.finish(succeeded())
        session.closeSession()
        holder.close()
        var after = connectDefault()
        let answer = after.exportSince()
        check answer.artifacts.len == 1
        after.ackExport(AckExportMessage(seq: answer.lastSeq))
        after.close()
        check fleetStatus(socket){"store"}{
          "deferring_since_unix_millis"}.kind == JNull
      finally:
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard

    test "a store still being opened: not ready, and the shipper waits":
      let root = scratchDir("rqfleetopen")
      let socket = root / "ep" / "d.sock"
      let db = root / "observations.sqlite3"
      let token = root / "host-token"
      writeFile(token, "fleet-test-token\n")
      setFilePermissions(token, {fpUserRead, fpUserWrite})
      hostFile(root, fleet = true, tokenFile = token)
      # A real, current-schema store, so the daemon's open takes the path
      # that runs the check; then a real exclusive lock the check waits on.
      block:
        let fixture = openObservationStore(db)
        require fixture.captureEnabled
      let ready = root / "lock-ready"
      var holder = startSqliteLockHolder(db, ready, exclusive = true)
      var held = awaitSqliteLock(ready)
      var daemon: Process = nil
      try:
        require held
        daemon = startDaemon(root, socket)
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
        putEnv("RUNQUOTA_MEMORY_CAP", "none")
        var client = connectDefault()
        expect RunQuotaClientError:
          discard client.exportSince()
        check client.lastDiagnostic.message.startsWith(
          "fleet export not ready")
        client.close()
        let (code, text) = cli(privateEnv(socket), ["fleet", "ship", "--now"])
        checkpoint text
        check code == 0
        check "not ready" in text
        # Released well inside the check's 5 s busy timeout.
        releaseSqliteLock(holder)
        held = false
        prerequisite awaitJournal(socket, true), "the store never opened"
        let status = fleetStatus(socket)
        check status{"store"}{"consecutive_failures"}.getInt == 0
        check status{"store"}{"last_error"}.kind == JNull
        var after = connectDefault()
        discard after.exportSince()
        after.close()
      finally:
        if held: releaseSqliteLock(holder)
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard

    test "fleet share on and off, for the caller only":
      let root = scratchDir("rqfleetshare")
      let socket = root / "ep" / "d.sock"
      let db = root / "observations.sqlite3"
      hostFile(root, fleet = true)
      var daemon: Process = nil
      try:
        daemon = startDaemon(root, socket)
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
        putEnv("RUNQUOTA_MEMORY_CAP", "none")
        prerequisite awaitJournal(socket, true), "the journal never came on"
        # Listed (share-owners names this uid): refused, nothing recorded.
        let (listedCode, listedText) = cli(privateEnv(socket),
          ["fleet", "share", "on"])
        checkpoint listedText
        check listedCode == 1
        check "by this host's configuration" in listedText
        # Not listed: the host lists someone else.
        hostFile(root, fleet = true, shareOwner = "ci-nobody-*")
        check cli(privateEnv(socket), ["config", "reload"])[0] == 0
        let (onCode, onText) = cli(privateEnv(socket),
          ["fleet", "share", "on"])
        checkpoint onText
        check onCode == 0
        check "ship to the fleet store" in onText
        finishOne("fleet-shared")
        check awaitJournaled(db, "fleet-shared")
        var client = connectDefault()
        let first = client.exportSince()
        client.close()
        check first.artifacts.len == 1
        if first.artifacts.len == 1:
          check first.artifacts[0].consentClass == "person"
          check first.artifacts[0].policy == "default"
        # Off: the erasure is recorded, and the export carries none of the
        # caller's rows again, re-journaled or not.
        let (offCode, offText) = cli(privateEnv(socket),
          ["fleet", "share", "off"])
        checkpoint offText
        check offCode == 0
        check "erased" in offText
        finishOne("fleet-after-off")
        check awaitJournaled(db, "fleet-after-off")
        var again = connectDefault()
        let second = again.exportSince()
        again.close()
        # One person artifact: the closed interval and the erasure, which
        # travel to the hub, and none of the caller's rows.
        check second.artifacts.len == 1
        if second.artifacts.len == 1:
          let p = second.artifacts[0].path
          check sqliteScalar(p, "select count(*) from executions;") == "0"
          check sqliteScalar(p, "select count(*) from fleet_erasure;") == "1"
          check sqliteScalar(p, "select count(*) from fleet_consent where " &
            "closed_at_unix_millis is not null;") == "1"
      finally:
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard

else:
  import ../support/reasoned_skip
  platformUnavailable("t_fleet_export_through_the_daemon", "Linux and macOS",
    "the daemon fixture is POSIX")
