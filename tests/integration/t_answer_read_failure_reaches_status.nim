## A read that fails inside a sizing or stats answer reaches the daemon's
## status.
##
## Both answers read the store OUTSIDE the daemon lock, on a handle of their
## own (`declarationHandle`), and a failed read is counted on that handle.
## What the handle learned has to be folded back into the daemon's store, or
## status keeps saying the store is healthy while answers fail to read it.
##
## The read FAILS FOR REAL against a running daemon: the test renames a table
## the answer reads (`projects` for a sizing profile, `executions` for a
## ranking) from a connection of its own, and every connection sees the
## schema change. What is checked:
##
## * before: the answer reads, and status says healthy with no failed read
##   (the control);
## * with the table gone: the answer is given, and status counts a failed
##   read, of kind `unreadable`, and says the store is not healthy;
## * with the table still gone, a sizing question refused before any read
##   (a replay without a project) leaves the failure as it was: an answer
##   that did not read says nothing about the store;
## * with the table back: the next answer's read works and status says
##   healthy again, keeping the count.
##
## FALSIFYING MUTATIONS: not folding a sizing answer's handle back fails the
## first case; folding the count but not the kind fails both at
## `store_read_failure`; folding the kind of a handle that never read clears
## the failure at the refused question in the first case.

when defined(posix):
  import std/[json, os, osproc, strtabs, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import pinned_cpu_pressure
  import private_daemon_fixture

  const GiB = 1024'u64 * 1024'u64 * 1024'u64

  proc scalar(path, sql: string): int64 =
    let outcome = runSqlite(path, sql)
    doAssert outcome.ok, outcome.error
    parseBiggestInt(outcome.output.strip())

  proc rename(path, table, to: string) =
    let outcome = runSqlite(path, "alter table " & table & " rename to " &
      to & ";")
    doAssert outcome.ok, outcome.error

  proc tableExists(path, table: string): bool =
    scalar(path, "select count(*) from sqlite_master where type = 'table' " &
      "and name = '" & table & "';") == 1

  proc startDaemon(root, socket, db: string; env: StringTableRef): Process =
    ## Capture ON, which the shared fixture's arguments turn off.
    writeFile(root / "host.toml", "schema = \"runquota.host-config.v1\"\n")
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

  proc clientEnvironment(socket: string) =
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)
    putEnv("RUNQUOTA_MEMORY_CAP", "none")
    delEnv("RUNQUOTA_SESSION")

  proc askProfile() =
    var client = connectDefault()
    defer: client.close()
    discard client.querySizing(QuerySizingMessage(what: swProfile,
      project: "read-failure", sinceMillis: 7'u64 * 24 * 3_600_000))

  proc askRefused(): bool =
    ## A sizing replay without a project: refused before the store is read.
    ## True when it was refused.
    var client = connectDefault()
    defer: client.close()
    try:
      discard client.querySizing(QuerySizingMessage(what: swSizing,
        cpus: @[1'u32]))
    except RunQuotaClientError:
      result = client.lastDiagnostic.code == diagInvalidArgument

  proc noAnswer(): bool = true

  proc askRanking() =
    var client = connectDefault()
    defer: client.close()
    discard client.queryStats(statsSubjectRanking, scope = statsScopeWireHost,
      span = profileSpanWireAll, limit = 10)

  template checkFailureReachesStatus(name, table: string;
                                     ask, askWithoutReading: untyped) =
    ## A TEMPLATE, NOT A PROC: `check` marks the case failed only inside the
    ## test body. In a proc a failed check sets the exit status and the case
    ## still prints OK.
    let root = scratchDir(name)
    defer: removeDir(root)
    let socket = root / "d.sock"
    let db = root / "observations.sqlite3"
    let env = privateEnv(socket)
    let daemon = startDaemon(root, socket, db, env)
    defer: stopOwned(daemon)
    if not awaitCapture(env):
      echo startupContext(daemon, "capture on")
    require awaitCapture(env)
    clientEnvironment(socket)

    # THE CONTROL: with the table in place the answer reads and status says
    # healthy, with no failed read.
    ask
    let before = observations(env)
    check before{"store_read_failures"}.getInt(-1) == 0
    check before{"store_read_failure"}.getStr() == "none"
    check before{"store_healthy"}.getBool(false)

    rename(db, table, table & "_gone")
    # VACUITY GUARD: the table the answer reads is really gone.
    require not tableExists(db, table)
    ask
    let failed = observations(env)
    check failed{"store_read_failures"}.getInt(0) >= 1
    check failed{"store_read_failure"}.getStr() == "unreadable"
    check failed{"store_healthy"}.getBool(true) == false
    # Kinds and counts only: the database's own text, which names the table
    # and can name the file, is not in the failure fields (`store_path` is
    # where the store is, and says so on every answer).
    for key in ["store_read_failure", "store_read_failures", "store_healthy"]:
      check db notin $failed{key}
      check "no such table" notin $failed{key}

    # AN ANSWER THAT DID NOT READ leaves the failure as it was.
    require askWithoutReading
    let unread = observations(env)
    check unread{"store_read_failure"}.getStr() == "unreadable"
    check unread{"store_healthy"}.getBool(true) == false

    rename(db, table & "_gone", table)
    require tableExists(db, table)
    ask
    let again = observations(env)
    check again{"store_read_failure"}.getStr() == "none"
    check again{"store_healthy"}.getBool(false)
    check again{"store_read_failures"}.getInt(0) ==
      failed{"store_read_failures"}.getInt(-1)

  suite "answer_read_failure_reaches_status":
    test "a failed read in a sizing answer reaches status, and a good one clears it":
      checkFailureReachesStatus("rqarf-sizing", "projects", askProfile(),
        askRefused())

    test "a failed read in a stats answer reaches status, and a good one clears it":
      checkFailureReachesStatus("rqarf-stats", "executions", askRanking(),
        noAnswer())
else:
  import ../support/reasoned_skip
  platformUnavailable("t_answer_read_failure_reaches_status", "POSIX",
    "the daemon fixture is POSIX")
