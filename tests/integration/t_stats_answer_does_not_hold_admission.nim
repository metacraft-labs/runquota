## A stats answer is computed OUTSIDE the daemon-wide lock, in a slot of its
## own: it neither waits for sizing answers nor holds up admission, and a
## second stats answer waits for the first.
##
## REGRESSION TEST: `StatsQuery` used to be answered inside `handleRequest`,
## which the connection worker runs under `sharedDaemon.lock`. Its read and
## fold (`queryRanking`, `queryExecutions`, `queryExport`, `estimateFor`,
## bounded only by the request's own limit) then held every lease grant,
## release and record on the host until the answer was sent.
##
## THE PROPERTIES, AS ORDERS, with no time threshold:
## * while two slow sizing answers hold both sizing slots, a stats ranking
##   is ANSWERED: stats has a slot of its own, so it does not wait for
##   minutes behind sizing and pass its client's reply timeout;
## * while one slow stats ranking is computed, a lease is granted, and a
##   second ranking shows as WAITING for the first (one stats slot).
##
## ANTI-VACUITY. Both kinds of answer must be slow enough to have a middle.
## The store holds a sizing project as in
## `t_sizing_answer_does_not_hold_admission`, which must make one sizing
## answer take at least 300 ms. For the ranking, bulk rows are added in
## steps of `bulkStepExecutions` (under `bulkKeys` keys) until one ranking
## over the host, asked alone, takes at least 300 ms, so a faster host or a
## faster fold costs only more rows. Only at `bulkMaxExecutions` does the
## test fail its prerequisite, named.
##
## FALSIFYING MUTATIONS (the kit applies each; each must fail):
## * routing `rqStatsQuery` back through `handleRequest`: the lease waits
##   for the ranking, and the second ranking never waits;
## * no stats slot limit: the second ranking never waits;
## * stats sharing the sizing slots: the ranking waits behind the two
##   sizing answers.

when defined(linux) or defined(macosx):
  import std/[atomics, json, options, os, osproc, strutils, times, unittest]

  import runquota_client
  import runquota_core
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import named_host_file
  import pinned_cpu_pressure
  import private_daemon_fixture

  const
    GiB = 1024'i64 * 1024 * 1024
    MiB = 1024'i64 * 1024
    seededRuns = 1000
    bulkStepExecutions = 200_000
    bulkMaxExecutions = 3_000_000
    bulkKeys = 30_000
    bulkPerBatch = 2_000
    executionsPerRun = 50
    profileSamples = 256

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
    # The daemon writes into this test's own log, so a connection it closes
    # is reported in its own words beside the check that failed (and an
    # unread pipe can never fill and stall it).
    startProcess(daemonPath(), env = privateEnv(socket), args = args,
      options = {poParentStreams})

  proc observations(socket: string): JsonNode =
    ## The `observations` status subject, as the client library reads it;
    ## empty while the daemon cannot be reached. ``socket`` is the one the
    ## environment names (`RUNQUOTA_SOCKET`).
    try:
      var client = connectDefault()
      defer: client.close()
      parseJson(client.inspectionJson("observations")){"observations"}
    except CatchableError:
      newJObject()

  proc awaitCapture(socket: string): bool =
    for _ in 0 ..< 600:
      if observations(socket){"capture_enabled"}.getBool(false):
        return true
      sleep(50)

  proc seedSlowProject(store: ObservationStore) =
    ## Project "slow": `seededRuns` runs of `executionsPerRun` executions,
    ## each with a CPU and a memory profile of `profileSamples` seconds, so
    ## one answer reads the read limits whole and spends its replay budget.
    var hostId, hardwareId: string
    for pair in store.readHostHardware():
      hostId = pair.hostId
      hardwareId = pair.hardwareId
      break
    doAssert hostId.len > 0, "the daemon wrote no host row"
    let base = unixMillisNow() - 3_600_000
    var cpu = newSeq[uint16](profileSamples)
    var mem = newSeq[uint16](profileSamples)
    for i in 0 ..< profileSamples:
      cpu[i] = uint16(500 + (i * 37) mod 3500)
      mem[i] = uint16(64 + (i * 13) mod 900)
    for r in 0 ..< seededRuns:
      let runId = "slow-" & $r
      let started = base + int64(r) * 2_000
      var runs = @[RunRow(runId: runId, hostId: hostId, tool: "synthetic",
        toolVersion: "1", invocationKind: "build",
        startedAtUnixMillis: started, captureCompleteness: ccComplete,
        project: some("slow"), entryPoint: some("build"))]
      var execs: seq[ExecutionRow] = @[]
      for e in 0 ..< executionsPerRun:
        let duration = int64(profileSamples) * 1000
        let at = started + int64(e)
        var row = ExecutionRow(executionId: runId & "-" & $e, hostId: hostId,
          hardwareId: some(hardwareId), runId: runId,
          commandStatsId: "slow-key-" & $(e mod 7),
          leaseId: some(int64(r * executionsPerRun + e + 1)),
          startedAtUnixMillis: at, finishedAtUnixMillis: at + duration,
          durationMillis: duration, exitStatus: 0, termination: tExited,
          attempt: 1, peakRssBytes: 900 * MiB,
          cpuUserMillis: some(duration * 2), cpuSysMillis: some(0'i64),
          maxProcesses: 1, majorPageFaults: 0,
          captureCompleteness: ccComplete,
          requestedAtUnixMillis: some(at), cpuGrantedMilli: some(4000'i64))
        row.cpuProfileIntervalMillis = 1000
        row.cpuProfileSamples = cpu
        row.memoryProfileIntervalMillis = 1000
        row.memoryProfileSamples = mem
        execs.add(row)
      doAssert store.appendBatch(runs, execs), store.lastError

  # HOW LONG AN ASKER WAITS FOR ITS ANSWER. A timeout is reported by the
  # client as "daemon closed the RQSP connection" (`receiveFrame` returns
  # false for both), so a budget too short for a loaded host reads as a
  # dropped connection. Three answers that share two slots can take several
  # times one answer's time there; every asker still must be answered.
  const AnswerBudgetMillis = 600_000

  proc seedBulk(store: ObservationStore; already: int) =
    ## `bulkStepExecutions` more short rows without profiles under
    ## `bulkKeys` keys, after the `already` written, in runs of
    ## `bulkPerBatch`: what one ranking over the host reads, groups and
    ## sorts.
    var hostId, hardwareId: string
    for pair in store.readHostHardware():
      hostId = pair.hostId
      hardwareId = pair.hardwareId
      break
    doAssert hostId.len > 0, "the daemon wrote no host row"
    let base = unixMillisNow() - 7_200_000
    let first = already div bulkPerBatch
    for b in first ..< first + bulkStepExecutions div bulkPerBatch:
      let runId = "bulk-" & $b
      let started = base + int64(b) * 1_000
      var runs = @[RunRow(runId: runId, hostId: hostId, tool: "synthetic",
        toolVersion: "1", invocationKind: "build",
        startedAtUnixMillis: started, captureCompleteness: ccComplete,
        project: some("bulk"), entryPoint: some("build"))]
      var execs: seq[ExecutionRow] = @[]
      for e in 0 ..< bulkPerBatch:
        let n = b * bulkPerBatch + e
        execs.add(ExecutionRow(executionId: runId & "-" & $e, hostId: hostId,
          hardwareId: some(hardwareId), runId: runId,
          commandStatsId: "bulk-key-" & $(n mod bulkKeys),
          startedAtUnixMillis: started + int64(e),
          finishedAtUnixMillis: started + int64(e) + 100,
          durationMillis: 100 + int64(n mod 997), exitStatus: 0,
          termination: tExited, attempt: 1, peakRssBytes: 64 * MiB,
          captureCompleteness: ccComplete))
      doAssert store.appendBatch(runs, execs), store.lastError

  proc slowQuery(): QuerySizingMessage =
    var cpus: seq[uint32] = @[]
    for n in 1'u32 .. uint32(MaxSizingCpuCounts):
      cpus.add(n * 4)
    QuerySizingMessage(what: swSizing, project: "slow", cpus: cpus,
      sinceMillis: 7'u64 * 24 * 3_600_000, allUsers: true)

  # One record per asking thread; the plain fields are read only after
  # `joinThread`, which orders them, and the atomics while it still runs.
  type Asker = object
    aboutToSend: Atomic[bool]
    answered: Atomic[bool]
    error: string
    bytes: int
    millis: int

  var askers: array[3, Asker]

  proc rankHost(client: var RunQuotaClient): StatsResponseMessage =
    ## The top 100 keys of the host: the whole table is read, grouped and
    ## sorted, and the answer stays small.
    client.queryStats(statsSubjectRanking, scope = statsScopeWireHost,
      span = profileSpanWireAll, limit = 100)

  proc statsAsk(index: int) {.thread.} =
    {.cast(gcsafe).}:
      try:
        var client = connectDefault()
        askers[index].aboutToSend.store(true)
        let t0 = epochTime()
        try:
          askers[index].bytes = client.rankHost().rankings.len
        finally:
          askers[index].millis = int((epochTime() - t0) * 1000)
        client.close()
      except CatchableError as error:
        askers[index].error = error.msg
      askers[index].answered.store(true)

  proc ask(index: int) {.thread.} =
    {.cast(gcsafe).}:
      try:
        var client = connectDefault()
        askers[index].aboutToSend.store(true)
        let t0 = epochTime()
        try:
          let json = client.querySizing(slowQuery(),
            timeoutMs = AnswerBudgetMillis)
          askers[index].bytes = json.len
        finally:
          askers[index].millis = int((epochTime() - t0) * 1000)
        client.close()
      except CatchableError as error:
        askers[index].error = error.msg
      askers[index].answered.store(true)

  proc resetAskers() =
    for i in 0 ..< askers.len:
      askers[i].aboutToSend.store(false)
      askers[i].answered.store(false)
      askers[i].error = ""
      askers[i].bytes = 0
      askers[i].millis = 0

  proc leaseNow(client: var RunQuotaClient; name: string): bool =
    ## Registers a session, asks for a small lease and says whether it was
    ## granted. Its timing is the caller's business.
    var session = client.registerSession(name, "0.1.0")
    var lease = session.requestLease(resourceRequest(name, milliCpu(1000),
      bytes(64 * MiB)))
    result = lease.active
    if lease.active:
      lease.release()
    session.closeSession()

  proc report(i: int; kind: string) =
    let outcome =
      if askers[i].error.len > 0: askers[i].error
      else: $askers[i].bytes & (if kind == "stats": " rankings" else: " bytes")
    echo "    " & kind & " asker " & $i & ": " & outcome & " after " &
      $askers[i].millis & " ms"

  proc awaitField(socket, field: string; atLeast: int): bool =
    for _ in 0 ..< 4_000:
      if observations(socket){field}.getInt() >= atLeast:
        return true
      sleep(5)

  suite "stats_answer_does_not_hold_admission":
    let root = scratchDir("rqstlock")
    let socket = root / "ep" / "d.sock"
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)
    putEnv("RUNQUOTA_MEMORY_CAP", "none")
    var daemon = startDaemon(root, socket)
    prerequisite awaitSocket(daemon, socket),
      "the daemon did not bind " & socket & " (daemon exit " &
        $daemon.peekExitCode() & "; its own words are above)"
    prerequisite awaitCapture(socket), "capture never came on"
    stopOwned(daemon)
    seedSlowProject(openObservationStore(root / "observations.sqlite3"))

    # The controls, and the anti-vacuity guards: each kind asked alone. The
    # bulk grows a step at a time, the daemon stopped while it is written,
    # until one ranking takes 300 ms or the rows reach their limit.
    var bulk = 0
    var sizingMillis = -1
    var statsMillis = 0
    while true:
      seedBulk(openObservationStore(root / "observations.sqlite3"), bulk)
      bulk += bulkStepExecutions
      daemon = startDaemon(root, socket)
      prerequisite awaitSocket(daemon, socket),
        "the daemon did not restart on " & socket & " (daemon exit " &
          $daemon.peekExitCode() & "; its own words are above)"
      prerequisite awaitCapture(socket), "capture never came back on"
      var alone = connectDefault()
      if sizingMillis < 0:
        let t0 = epochTime()
        discard alone.querySizing(slowQuery(), timeoutMs = AnswerBudgetMillis)
        sizingMillis = int((epochTime() - t0) * 1000)
      let t1 = epochTime()
      let ranked = alone.rankHost().rankings.len
      statsMillis = int((epochTime() - t1) * 1000)
      alone.close()
      echo "    bulk rows " & $bulk & ": one ranking alone " & $statsMillis &
        " ms, " & $ranked & " keys"
      if statsMillis >= 300 or bulk >= bulkMaxExecutions:
        break
      stopOwned(daemon)
    echo "    one sizing answer alone: " & $sizingMillis & " ms"
    prerequisite sizingMillis >= 300,
      "one sizing answer took " & $sizingMillis & " ms; it must take 300"
    prerequisite statsMillis >= 300,
      "one ranking over " & $bulk & " bulk rows, the limit, took " &
        $statsMillis & " ms; it must take at least 300 ms"

    test "a stats ranking is answered while two sizing answers run":
      resetAskers()
      var threads: array[3, Thread[int]]
      createThread(threads[0], ask, 0)
      createThread(threads[1], ask, 1)
      check awaitField(socket, "sizing_answers_running", 2)
      createThread(threads[2], statsAsk, 2)
      # Until the ranking is answered, or both sizing answers are.
      while not askers[2].answered.load() and
          not (askers[0].answered.load() and askers[1].answered.load()):
        sleep(5)
      # THE DISCRIMINATOR: in a slot shared with sizing, the ranking would
      # wait for a sizing answer to end.
      var sizingAnsweredFirst = 0
      for i in 0 .. 1:
        if askers[i].answered.load(): inc sizingAnsweredFirst
      for i in 0 ..< 3:
        joinThread(threads[i])
        report(i, if i == 2: "stats" else: "sizing")
        check askers[i].error.len == 0
      checkpoint "sizing answered before the ranking: " &
        $sizingAnsweredFirst
      check askers[2].answered.load()
      check sizingAnsweredFirst == 0
      check askers[2].bytes > 0

    test "a lease is granted while a ranking runs, and a second waits":
      resetAskers()
      let waitedBefore = observations(socket){"stats_answers_waited"}.getInt()
      var first, second: Thread[int]
      createThread(first, statsAsk, 0)
      check awaitField(socket, "stats_answers_running", 1)
      createThread(second, statsAsk, 1)
      let sawWaiter = awaitField(socket, "stats_answers_waited",
        waitedBefore + 1)
      var b = connectDefault()
      let granted = b.leaseNow("beside-stats")
      # THE DISCRIMINATOR: under the daemon lock the lease waits for the
      # ranking.
      let firstAnsweredFirst = askers[0].answered.load()
      b.close()
      var maxRunning = 0
      while not (askers[0].answered.load() and askers[1].answered.load()):
        maxRunning = max(maxRunning,
          observations(socket){"stats_answers_running"}.getInt())
        sleep(5)
      joinThread(first)
      joinThread(second)
      report(0, "stats")
      report(1, "stats")
      checkpoint "ranking answered before the lease: " & $firstAnsweredFirst &
        ", most running at once: " & $maxRunning
      check askers[0].error.len == 0
      check askers[1].error.len == 0
      check sawWaiter
      check granted
      check not firstAnsweredFirst
      check maxRunning <= 1

    stopOwned(daemon)
    removeDir(root)
