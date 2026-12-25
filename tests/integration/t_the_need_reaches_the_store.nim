## What the launcher read of a tree's memory is what the daemon recorded.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * `runquota run` with `memory-need` on: the row of a real command has the
##   need of what the command held, marked as covering the run, and both peaks
##   of its cgroup. Mutation: the finish sent without the figures.
## * With `memory-need` off the same command's row has none of them.
##   Mutation: a figure sent with its flag and no reading behind it.
## * EVERY FIGURE GOES TO ITS OWN COLUMN: a completion with three different
##   made-up numbers gives a row with the same numbers. Mutations: two figures
##   exchanged, in the finish or in the row; a lower bound recorded as the
##   need of the whole run.
##
## The first test is SKIPPED, with the reason, without a delegated cgroup v2
## subtree or on a kernel that gives no need. NO MOCKS: the real CLI, client
## library and daemon, real cgroups, and real memory: this program, started
## again with `--hold`, keeps 64 MiB for 1.5 s.

when defined(linux):
  import std/[options, os, osproc, strtabs, strutils, unittest]

  import cgroup_test_root
  import private_daemon_fixture
  import runquota_client
  import runquota_core
  import runquota_exec
  import runquota_exec/memory_cap_launch
  import runquota_observation_store
  import runquota_process
  import runquota_protocol

  const
    MiB = 1'i64 shl 20
    HeldMiB = 64

  if paramCount() >= 1 and paramStr(1) == "--hold":
    var bytes = newSeqUninit[byte](HeldMiB * 1024 * 1024)
    for at in countup(0, bytes.high, 4096): bytes[at] = 1
    sleep(1500)
    quit(if bytes[0] == 1: 0 else: 3)

  type Recorder = object
    process: Process
    root, socket, store: string

  proc startRecorder(prefix: string): Recorder =
    ## A daemon of this test's own that records what it is told. The caller
    ## owns it once this returns.
    result.root = scratchDir(prefix)
    result.socket = result.root / "d.sock"
    result.store = result.root / "observations.sqlite3"
    var args: seq[string] = @[]
    # The fixture's arguments without the one that turns the store off.
    for arg in daemonArgs(result.root, result.socket,
        ["--cpu-milli", "4000", "--memory-bytes", $(4096 * MiB),
         "--observation-db", result.store, "--measurement", "capture=on"]):
      if arg != "--no-write-stats":
        args.add(arg)
    result.process = launchOwned(result.root, result.socket,
      privateEnv(result.socket), args)
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", result.socket)

  proc awaitCapture(recorder: Recorder): bool =
    ## Asked on a connection of its own each time: executions of a connection
    ## opened before the store was ready are not recorded.
    for _ in 0 ..< 600:
      var probe = connectDefault()
      let text = probe.inspectionJson("observations")
      probe.close()
      if "\"capture_enabled\":true" in text:
        return true
      sleep(50)

  proc rowsOf(recorder: Recorder; count: int): seq[ExecutionRow] =
    ## The rows, once `count` of them are written; what there is after 30 s.
    for _ in 0 ..< 600:
      let store = openObservationStore(recorder.store)
      if store.captureEnabled:
        result = store.readExecutions()
        if result.len >= count:
          return
      sleep(50)

  proc stop(recorder: Recorder) =
    stopOwned(recorder.process)
    removeDir(recorder.root)

  suite "the memory figures from the launcher to the store":
    var reason = ""
    var root = delegatedMemoryTestRoot(reason)
    var lag = 0'u64
    var unbounded = ""
    if root.len > 0 and not hostMemoryStatLag(lag, unbounded):
      discard removeTestRoot(root)
      (root, reason) = ("", unbounded)

    template onRoot(body: untyped) =
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        body

    test "a real command's need and both peaks are in its row":
      onRoot:
        let daemon = startRecorder("rqneed")
        defer: daemon.stop()
        check daemon.awaitCapture()
        var env = privateEnv(daemon.socket)
        # Not the host file's mode: with `off` no tree gets a cgroup.
        env["RUNQUOTA_MEMORY_CAP"] = "advisory"
        env["RUNQUOTA_CGROUP_ROOT"] = root
        for (key, switch) in {"need-on": "on", "need-off": "off"}:
          env["RUNQUOTA_MEASUREMENT"] = "memory-need=" & switch
          let ran = cli(env, @["run", "--mem", "200M", "--stats-key", key,
            "--", getAppFilename(), "--hold"])
          checkpoint key & ": " & ran.output
          check ran.code == 0
        let rows = rowsOf(daemon, 2)
        check rows.len == 2
        for row in rows:
          checkpoint row.commandStatsId & " " & $row.needBytes & " " &
            $row.leafPeakBytes & " " & $row.leafSwapPeakBytes
          check row.statedMemoryBytes == some(200 * MiB)
          if row.commandStatsId == "need-on":
            check row.needCoversRun
            check row.needBytes.get(0) >= HeldMiB * MiB
            check row.needBytes.get(0) < 3 * HeldMiB * MiB
            if row.leafPeakBytes.isSome:
              # The kernel counts in batches per CPU, so allow a little.
              check row.leafPeakBytes.get(0) + row.leafSwapPeakBytes.get(0) +
                16 * MiB >= row.needBytes.get(0)
            # Each where the kernel has the file.
            check row.leafPeakBytes.isSome == fileExists(
              "/sys/fs/cgroup/user.slice/memory.peak")
            check row.leafSwapPeakBytes.isSome == fileExists(
              "/sys/fs/cgroup/user.slice/memory.swap.peak")
          else:
            check row.needBytes.isNone
            check row.leafPeakBytes.isNone
            check row.leafSwapPeakBytes.isNone

    test "each figure of a finish is in its own column":
      let daemon = startRecorder("rqneedx")
      defer: daemon.stop()
      check daemon.awaitCapture()
      # Three different numbers, or an exchange could not be seen, and a
      # need that is only a lower bound, which the first test never has.
      const read = MemoryNeed(known: true, bytes: 3_000_001,
        coversRun: false, readings: 4,
        leafPeakKnown: true, leafPeakBytes: 5_000_011,
        leafSwapPeakKnown: true, leafSwapPeakBytes: 7_000_021)
      let completion = ProcessCompletion(memoryNeed: read)
      var client = connectDefault()
      var session = client.registerSession("need", "0.2.0")
      var request = resourceRequest("need", milliCpu(1000),
        bytes(uint64(200 * MiB)))
      request.commandStatsId = "need-exact"
      var lease = session.requestLease(request)
      lease.markStarting()
      lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
      lease.finish(peakMemoryBytes = 5, processCount = 1,
        memoryFigures = completion.finishMemoryFigures())
      lease.release()
      session.closeSession()
      client.close()
      let rows = rowsOf(daemon, 1)
      check rows.len == 1
      for row in rows:
        check row.needBytes == some(int64(read.bytes))
        check row.needCoversRun == read.coversRun
        check row.leafPeakBytes == some(int64(read.leafPeakBytes))
        check row.leafSwapPeakBytes == some(int64(read.leafSwapPeakBytes))

    if root.len > 0:
      test "the test root is gone":
        check removeTestRoot(root) == ""
else:
  import ../support/reasoned_skip

  platformUnavailable("t_the_need_reaches_the_store", "Linux",
    "the need is read from a cgroup v2 leaf")
