## `runquota jobserver` giving back the width its command does not use, end
## to end: the built CLI, a real private `runquotad` on a scratch socket, and
## GNU make as the jobserver client.
##
## A resizable bridge is granted the widest free width in its range. Without
## self-narrowing, a command that never reads a token (a single-threaded
## step) keeps a whole idle host from other work: four concurrent
## `runquota jobserver --width 1:8 -- sleep 3` on 8 CPUs ran one after
## another, at +0, +3, +6 and +9 s. Against a daemon that lets a lease's
## holder lower its own target (protocol minor 16, `LeaseNarrow`), the bridge
## narrows itself while at least half of its tokens have sat unused in the
## FIFO for one resize poll -- to its minimum plus the tokens in use -- and
## asks to grow again when every token is out and a reader has been waiting
## for one poll.
##
## WHAT IS GUARDED, each with the mutation that breaks it:
##
## 1. IDLE BRIDGES OVERLAP: the four `sleep 3` bridges on an 8-CPU budget all
##    finish within about 4 s of the first start. Mutations: never narrow,
##    and they serialise again; narrow but never report the width given
##    back (`LeaseResized`), and the charge stays at the old width, so they
##    serialise just the same.
## 2. A NARROWED MAKE GROWS BACK: a bridge whose command idles for a second
##    and then runs `make` over eight 2 s jobs is narrowed to 1 while it
##    idles, and once make waits for a token it grows back to 8 on a free
##    host: eight jobs run at once. Mutation: never ask to grow, and make
##    runs one job at a time.
## 3. NARROWING TAKES NO RUNNING TOKEN AND SIGNALS NOTHING: a make running
##    two 3 s jobs under a 1..8 bridge holds one token; the bridge narrows to
##    its minimum plus that token (2), never to 1, both jobs run their whole
##    time side by side, and neither is signalled.
## 4. AN OLDER DAEMON CHANGES NOTHING: with the bridge told the daemon is at
##    minor 15 (`RUNQUOTA_TEST_ASSUME_DAEMON_MINOR`, the gate it consults is
##    the same comparison as `supportsClientNarrowing`), an idle bridge keeps
##    its whole width, and two concurrent idle bridges run one after the
##    other, as before.
##
## Linux and macOS: Linux observes "a reader waiting for a token" through
## `/proc`; macOS cannot, and takes every token being out for a poll as one.
## Elsewhere the bridge does not narrow (it would strand a narrowed make at
## its minimum), so this file has no cases there.
##
## NO MOCKS, EXCEPT ONE, JUSTIFIED. Each make recipe is a small shell job
## that logs its start and end with a wall-clock stamp and sleeps for a known
## time, and traps SIGTERM, SIGINT and SIGHUP to log that it was signalled:
## real compiles end too fast and too unevenly to show jobs overlapping or to
## tell a job cut short from one that finished. The jobs hold make's tokens
## exactly as compiles would. The CPU pressure signal is read from a file
## this test holds low, so the shared host's real pressure cannot stop the
## widening case 2 relies on.
##
## ISOLATION. One private daemon per case, on its own socket inside a fresh
## 0700 directory with `RUNQUOTA_ENDPOINT_SCOPE=private`; the bridges run
## with that endpoint in their environment. Only processes this file started
## are signalled: the daemons, through their `Process`.

when defined(linux) or defined(macosx):
  import std/[algorithm, json, monotimes, os, osproc, streams, strtabs,
    strutils, times, unittest]

  import runquota_client
  import runquota_core
  import daemon_binary
  import private_daemon_fixture

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    BudgetMilli = 8000

  type
    Daemon = object
      root, socket: string
      env: StringTableRef
      process: Process
    JobEvent = object
      start: bool
      stamp: int64 ## wall-clock nanoseconds
      job: int

  proc startDaemon(prefix: string): Daemon =
    result.root = scratchDir(prefix)
    result.socket = result.root / "d.sock"
    result.env = privateEnv(result.socket)
    for key in ["RUNQUOTA_PARENT_LEASE", "RUNQUOTA_JOBSERVER_FIFO",
        "MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS", "RUNQUOTA_SESSION",
        "RUNQUOTA_TEST_ASSUME_DAEMON_MINOR"]:
      result.env.del(key)
    # The CPU pressure gate holds back widening on a loaded host; this file
    # is about the bridge, so the signal is a file held at zero.
    writeFile(result.root / "psi", "some avg10=0.00 avg60=0.00 " &
      "avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
    result.process = launchOwned(result.root, result.socket, result.env,
      daemonArgs(result.root, result.socket,
        ["--cpu-milli", $BudgetMilli, "--memory-bytes", $(64'u64 * GiB),
         "--cpu-pressure-file", result.root / "psi"]))
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", result.socket)
    delEnv("RUNQUOTA_SESSION")

  proc stop(daemon: var Daemon) =
    stopOwned(daemon.process)
    removeDir(daemon.root)

  proc nowNanos(): int64 =
    let t = getTime()
    t.toUnix() * 1_000_000_000'i64 + int64(t.nanosecond)

  proc makeProject(dir, log: string; sleeps: openArray[string]) =
    ## One target per entry of `sleeps`, each logging `+ <ns> <k>` when it
    ## starts, `- <ns> <k>` when its sleep is over, and `! <ns> <k>` if it is
    ## sent SIGTERM, SIGINT or SIGHUP.
    createDir(dir)
    var targets: seq[string] = @[]
    var rules = ""
    for k, seconds in sleeps:
      let name = "t" & $(k + 1)
      targets.add name
      rules.add name & ":\n" &
        "\t@trap 'echo \"! $$(date +%s%N) " & $(k + 1) & "\" >> " & log &
        "; exit 1' TERM INT HUP; " &
        "echo \"+ $$(date +%s%N) " & $(k + 1) & "\" >> " & log & "; " &
        "sleep " & seconds & "; " &
        "echo \"- $$(date +%s%N) " & $(k + 1) & "\" >> " & log & "\n"
    writeFile(dir / "Makefile", "all: " & targets.join(" ") & "\n" & rules &
      ".PHONY: all " & targets.join(" ") & "\n")

  proc events(log: string): seq[JobEvent] =
    if not fileExists(log): return
    for line in readFile(log).splitLines():
      let parts = line.splitWhitespace()
      if parts.len != 3: continue
      if parts[0] == "!":
        result.add JobEvent(start: false, stamp: -1, job: parseInt(parts[2]))
        continue
      result.add JobEvent(start: parts[0] == "+",
        stamp: parseBiggestInt(parts[1]), job: parseInt(parts[2]))
    result.sort(proc (a, b: JobEvent): int =
      if a.stamp != b.stamp: cmp(a.stamp, b.stamp)
      else: cmp(ord(a.start), ord(b.start)))

  proc peak(evs: seq[JobEvent]): int =
    ## The deepest overlap of the job intervals.
    var depth = 0
    for ev in evs:
      if ev.stamp < 0: continue
      depth += (if ev.start: 1 else: -1)
      result = max(result, depth)

  proc startedCount(log: string): int =
    for ev in events(log):
      if ev.start: inc result

  proc bridgeLeases(client: var RunQuotaClient): seq[JsonNode] =
    ## The bridges' leases that hold width (a queued request is listed too,
    ## and holds none).
    for row in parseJson(client.inspectionJson("leases"))["leases"]:
      if row["label"].getStr().startsWith("jobserver") and
          row["state"].getStr() in ["granted", "starting", "running"]:
        result.add row

  proc targetOfOnlyBridge(client: var RunQuotaClient): int =
    ## The target of the one bridge lease held, or -1 when none is.
    let rows = client.bridgeLeases()
    if rows.len != 1: -1 else: rows[0]["width"]["target_milli"].getInt()

  proc waitFor(condition: proc (): bool; seconds: int): bool =
    let deadline = getMonoTime() + initDuration(seconds = seconds)
    while getMonoTime() < deadline:
      if condition(): return true
      sleep(20)
    condition()

  proc startBridge(env: StringTableRef; dir: string;
                   command: openArray[string]): Process =
    var args = @["jobserver", "--width", "1:8", "--verbose", "--"]
    args.add command
    startProcess(cliPath(), workingDir = dir, env = env, args = args,
      options = {poStdErrToStdOut})

  proc stampedSleep(log, name, seconds: string): seq[string] =
    ## A single-threaded step that never reads a token: it logs its start and
    ## end, as `+`/`-` lines of `events`, around a sleep.
    @["sh", "-c", "echo \"+ $(date +%s%N) " & name & "\" >> " & log &
      "; sleep " & seconds & "; echo \"- $(date +%s%N) " & name & "\" >> " &
      log]

  proc finish(bridge: Process; label: string; output: var string): int =
    result = bridge.waitForExit(120_000)
    output = bridge.outputStream.readAll()
    checkpoint label & ":\n" & output

  proc finish(bridge: Process; label: string): int =
    var output = ""
    bridge.finish(label, output)

  proc startsAndEnds(log: string): (seq[int64], seq[int64]) =
    for ev in events(log):
      if ev.stamp < 0: continue
      if ev.start: result[0].add ev.stamp else: result[1].add ev.stamp
    result[0].sort()
    result[1].sort()

  suite "runquota jobserver narrows itself while its tokens sit unused":
    prerequisite findExe("make").len > 0,
      "make is not on PATH (it is in the development shell)"

    test "t_idle_jobserver_narrows_so_concurrent_jobs_overlap: four idle " &
        "1..8 bridges on 8 CPUs finish within about 4 s of the first start":
      var daemon = startDaemon("rqjsn1")
      defer: daemon.stop()
      let log = daemon.root / "steps.log"
      var bridges: seq[Process] = @[]
      for k in 1 .. 4:
        bridges.add startBridge(daemon.env, daemon.root,
          stampedSleep(log, $k, "3"))
      var codes: seq[int] = @[]
      for k, bridge in bridges:
        codes.add bridge.finish("bridge " & $(k + 1))
        bridge.close()
      check codes == @[0, 0, 0, 0]
      let (starts, ends) = startsAndEnds(log)
      check starts.len == 4
      check ends.len == 4
      if starts.len == 4 and ends.len == 4:
        let spanMillis = (ends[^1] - starts[0]) div 1_000_000
        let startSpread = (starts[^1] - starts[0]) div 1_000_000
        let measured = "starts spread over " & $startSpread & " ms; the " &
          "last ended " & $spanMillis & " ms after the first start"
        checkpoint measured
        echo "    measured: ", measured
        # Serialised (the failure) is about 12 s; overlapped is 3 s plus
        # the narrowing polls of the bridges in front.
        check spanMillis <= 4500
        check startSpread <= 1500

    test "a narrowed make grows back to its preferred width on a free host":
      var daemon = startDaemon("rqjsn2")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      let dir = daemon.root / "make"
      let log = daemon.root / "jobs.log"
      var sleeps: seq[string] = @[]
      for _ in 1 .. 8: sleeps.add "2"
      makeProject(dir, log, sleeps)
      var bridge = startBridge(daemon.env, dir,
        ["sh", "-c", "sleep 1.5; exec make"])
      defer: bridge.close()
      # While the command idles, every token sits in the FIFO: the bridge
      # narrows to its minimum.
      check waitFor(proc (): bool = client.targetOfOnlyBridge() == 1000, 5)
      check startedCount(log) == 0
      check bridge.finish("bridge") == 0
      let evs = events(log)
      check evs.len == 16
      # Make waited for a token with every token out: the bridge asked to
      # grow, the free host widened it, and all eight jobs ran at once.
      check peak(evs) == 8

    test "narrowing keeps the tokens running jobs hold and signals nothing":
      var daemon = startDaemon("rqjsn3")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      let dir = daemon.root / "make"
      let log = daemon.root / "jobs.log"
      makeProject(dir, log, ["3", "3"])
      var bridge = startBridge(daemon.env, dir, ["make"])
      defer: bridge.close()
      check waitFor(proc (): bool = startedCount(log) == 2, 10)
      # Make holds its implicit token and one from the FIFO; six of seven
      # sit unused. The bridge narrows to its minimum (1) plus the one in
      # use: 2, never 1.
      check waitFor(proc (): bool = client.targetOfOnlyBridge() == 2000, 2)
      var lowest = high(int)
      while startedCount(log) == 2 and events(log).len < 4:
        let target = client.targetOfOnlyBridge()
        if target > 0: lowest = min(lowest, target)
        sleep(50)
      check lowest == 2000
      check bridge.finish("bridge") == 0
      let evs = events(log)
      var starts: array[1 .. 2, int64]
      var signalled = 0
      var ended = 0
      for ev in evs:
        if ev.stamp < 0: inc signalled
        elif ev.start: starts[ev.job] = ev.stamp
        else:
          inc ended
          # Not cut short: the job slept its whole time.
          check ev.stamp - starts[ev.job] >= 3_000_000_000'i64
      check signalled == 0
      check ended == 2
      check peak(evs) == 2

    test "against a daemon below minor 16 an idle bridge keeps its width":
      var daemon = startDaemon("rqjsn4")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      let env = newStringTable(modeCaseSensitive)
      for key, value in daemon.env: env[key] = value
      env["RUNQUOTA_TEST_ASSUME_DAEMON_MINOR"] = "15"
      let log = daemon.root / "steps.log"
      var first = startBridge(env, daemon.root, stampedSleep(log, "1", "2"))
      check waitFor(proc (): bool = client.targetOfOnlyBridge() == 8000, 5)
      var second = startBridge(env, daemon.root, stampedSleep(log, "2", "2"))
      # Several resize polls with all seven tokens unused: still 8.
      sleep(1000)
      let rows = client.bridgeLeases()
      check rows.len == 1
      if rows.len == 1:
        check rows[0]["width"]["target_milli"].getInt() == 8000
      var firstOutput = ""
      let firstCode = first.finish("first", firstOutput)
      let secondCode = second.finish("second")
      first.close()
      second.close()
      check firstCode == 0
      check secondCode == 0
      # The bridge says why it keeps its width, once.
      check firstOutput.count("predates client-initiated narrowing") == 1
      let (starts, ends) = startsAndEnds(log)
      check starts.len == 2
      check ends.len == 2
      if starts.len == 2 and ends.len == 2:
        # One after the other, as before self-narrowing.
        check starts[1] >= ends[0]
