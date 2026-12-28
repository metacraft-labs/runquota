## A sizing answer is computed OUTSIDE the daemon-wide lock, at most two at
## once, and neither an answer nor a wait for one holds up admission.
##
## REGRESSION TEST: `QuerySizing` used to be answered inside
## `handleRequest`, which the connection worker runs under
## `sharedDaemon.lock`. Its store read (up to 1000 runs and 50 000
## executions) and its replay (up to the work budget) then held every lease
## grant, release and record on the host until the answer was sent.
##
## THE PROPERTY, AS AN ORDER. Client A asks for a slow sizing answer on a
## thread of its own. Client B then registers and asks for a lease, and B
## must be granted while A is still unanswered. With the answer under the
## daemon-wide lock, B is answered only after A, so the discriminating
## check fails. No time threshold is asserted.
##
## THE ONE SLEEP, AND WHY IT IS ONE-SIDED. Nothing the daemon reports says
## "a sizing answer is being computed" before it is, so after A's thread
## says it is about to send, the test sleeps 100 ms. A local socket
## delivers in microseconds. If A's frame were slower than that, B would be
## served first even on the unfixed daemon: a missed red, never a false
## one. The second case does not need the sleep: it waits until `status`
## shows two answers running and one waiting.
##
## ANTI-VACUITY. The answer must be slow enough to have a middle: the store
## is sized so that one answer, asked alone first, takes at least 300 ms.
## The case fails its prerequisite, named, if it does not.
##
## FALSIFYING MUTATIONS (each applied by hand and seen to fail):
## * routing `rqQuerySizing` back to `handleRequest` (the daemon lock): that
##   handler refuses the query as misrouted, and the case stops at A's
##   answer (it also stops t_sizing_end_to_end and
##   t_sizing_while_verifying_says_not_ready);
## * taking the sizing slot while holding `sharedDaemon.lock`: the waiting
##   third holds the lock, B waits, and the second case fails;
## * no slot limit: `sizing_answers_running` reaches 3, and the second case
##   fails.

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

  suite "sizing_answer_does_not_hold_admission":
    let root = scratchDir("rqszlock")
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
    daemon = startDaemon(root, socket)
    prerequisite awaitSocket(daemon, socket),
      "the daemon did not restart on " & socket & " (daemon exit " &
        $daemon.peekExitCode() & "; its own words are above)"
    prerequisite awaitCapture(socket), "capture never came back on"

    # The control, and the anti-vacuity guard: one answer, asked alone.
    var alone = connectDefault()
    let t0 = epochTime()
    let aloneJson = alone.querySizing(slowQuery(),
      timeoutMs = AnswerBudgetMillis)
    let aloneMillis = int((epochTime() - t0) * 1000)
    alone.close()
    echo "    one answer alone: " & $aloneMillis & " ms, " & $aloneJson.len &
      " bytes"
    prerequisite aloneMillis >= 300,
      "one sizing answer took " & $aloneMillis &
        " ms; the store must make it at least 300 ms for the order to mean anything"

    test "a lease is granted while a sizing answer is being computed":
      resetAskers()
      var a: Thread[int]
      createThread(a, ask, 0)
      for _ in 0 ..< 4_000:
        if askers[0].aboutToSend.load(): break
        sleep(1)
      check askers[0].aboutToSend.load()
      sleep(100)
      var b = connectDefault()
      let granted = b.leaseNow("beside-sizing")
      # THE DISCRIMINATOR: under the daemon lock B is answered after A.
      let aAnsweredFirst = askers[0].answered.load()
      b.close()
      joinThread(a)
      let outcome =
        if askers[0].error.len > 0: askers[0].error
        else: $askers[0].bytes & " bytes"
      checkpoint "A: " & outcome
      check granted
      check not aAnsweredFirst
      check askers[0].error.len == 0

    test "two slow answers and a waiting third never hold admission":
      resetAskers()
      let waitedBefore = observations(socket){"sizing_answers_waited"}.getInt()
      var threads: array[3, Thread[int]]
      for i in 0 ..< 3:
        createThread(threads[i], ask, i)
      # Until two hold a slot and the third has found none free.
      var sawTwoAndAWaiter = false
      var maxRunning = 0
      for _ in 0 ..< 2_000:
        let o = observations(socket)
        let running = o{"sizing_answers_running"}.getInt()
        maxRunning = max(maxRunning, running)
        if running == 2 and
            o{"sizing_answers_waited"}.getInt() >= waitedBefore + 1:
          sawTwoAndAWaiter = true
          break
        sleep(5)
      check sawTwoAndAWaiter
      var b = connectDefault()
      let granted = b.leaseNow("beside-three-sizing")
      var answeredFirst = 0
      for i in 0 ..< 3:
        if askers[i].answered.load(): inc answeredFirst
      b.close()
      # Keep sampling the slot count until every answer is in.
      while not (askers[0].answered.load() and askers[1].answered.load() and
                 askers[2].answered.load()):
        maxRunning = max(maxRunning,
          observations(socket){"sizing_answers_running"}.getInt())
        sleep(20)
      for i in 0 ..< 3:
        joinThread(threads[i])
        # Printed whatever the outcome: the times say how loaded the host was.
        echo "    asker " & $i & ": " & (if askers[i].error.len > 0:
          askers[i].error else: $askers[i].bytes & " bytes") & " after " &
          $askers[i].millis & " ms"
        check askers[i].error.len == 0
      checkpoint "answered before B: " & $answeredFirst &
        ", most running at once: " & $maxRunning
      check granted
      check answeredFirst == 0
      check maxRunning <= 2
      # No starvation: the third was answered too (checked above), and the
      # count of waits says it did wait.
      check observations(socket){"sizing_answers_waited"}.getInt() >=
        waitedBefore + 1

    stopOwned(daemon)
    removeDir(root)
