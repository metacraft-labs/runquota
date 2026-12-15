## `runquota jobserver` giving back the width its command does not use, end
## to end: the built CLI, a real private `runquotad` on a scratch socket, and
## GNU make as the jobserver client.
##
## A resizable bridge is granted the widest free width in its range. Without
## self-narrowing, a command that never reads a token (a single-threaded
## step) keeps a whole idle host from other work: four concurrent
## `runquota jobserver --width 1:8 -- sleep 3` on 8 CPUs ran one after
## another, at +0, +3, +6 and +9 s. Against a daemon that lets a lease's
## holder lower its own target (protocol minor `ClientNarrowMinor`,
## `LeaseNarrow`), the bridge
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
##    the minor below `ClientNarrowMinor` (`RUNQUOTA_TEST_ASSUME_DAEMON_MINOR`;
##    the gate it consults is the same comparison as
##    `supportsClientNarrowing`), an idle bridge keeps its whole width, and two concurrent idle bridges run one after the
##    other, as before.
## 5. GROWTH BACKS OFF WHEN ITS TOKENS GO UNUSED, on Linux too: ninja keeps
##    the FIFO open and sleeps in `ppoll` while it wants no token, so it
##    reads as a waiting reader. Over one `sleep 8` edge the bridge asks
##    to grow at most about log2(8 s / poll) times, not every two polls (33
##    times at the first implementation). The same for a make holding its
##    tokens with demand guessed as on macOS
##    (`RUNQUOTA_TEST_GUESS_DEMAND=1`): holding tokens is not taking one
##    from a grow, so it does not reset the backoff.
## 6. THE READER CHECK IS CHEAP: at full width no grow can be asked, so the
##    bridge does not walk `/proc`. A make running eight jobs of 64 threads
##    each costs the bridge near zero CPU (4.41 s over 15 s when it walked
##    every 20 ms).
## 7. THE FIFO IS FOUND BY DEVICE AND INODE: with TMPDIR a symlink, a
##    narrowed make still grows back (it never did when the bridge compared
##    the paths the command's descriptors name).
## 8. A LOST DAEMON GIVES THE WIDTH BACK TO THE COMMAND: a bridge narrowed
##    to 1 that loses its daemon writes its withheld tokens back up to its
##    grant, so the make that starts afterwards runs eight jobs at once.
## 9. A CLAMPED NARROWING IS NOT RESENT: with a sub-lease of 3 CPUs held
##    from the bridge's lease, the daemon clamps its narrowing to 3, and
##    over 2.5 s of idle tokens the bridge asks for it once (about 25 times
##    when it resent it every poll).
## 10. NARROWING FREES CPU ONLY: narrowed to 1, the lease still charges the
##    memory it was granted (8 slots of 512 MiB). The daemon does this; the
##    case guards it from a bridge that would ask for memory back.
## 11. A GROW RUNQUOTA TOOK BACK COMES BACK: a make grown to 8 is narrowed to
##    4 for a waiting `runquota acquire --cpu 4000`; once the waiter is
##    done, the bridge is 8 again while make still wants tokens. The daemon
##    re-widens a lease to the width it last asked to grow to by itself, so
##    this case passes with or without the bridge re-arming its own ask; the
##    re-arming is guarded by the unit tests of `decideDemand`.
## 12. THE READER CHECK STAYS CHEAP WHILE NARROWED: over 32 processes of 128
##    sleeping threads that hold no FIFO, a narrowed bridge spends under
##    1 s of CPU in 12 s (6.6 s when it read every thread's wait channel at
##    every poll).
## 13. A NARROWED NINJA GROWS BACK: ninja takes a token only when a job
##    ends, so over 16 edges of 2 s it reaches a peak of at least 4 only if
##    grown tokens get a grace before they are narrowed back (peak 1 and
##    33.7 s with a grace of one poll).
## 14. A TREE THAT CANNOT BE READ STOPS THE NARROWING: a non-dumpable reader
##    hides its descriptors; the bridge stops narrowing and grows back, so
##    the reader gets its token (it waited for ever before).
## 15. A ZOMBIE IS NOT A HIDDEN PROCESS: a never-reaped child's
##    /proc/<pid>/fd is root's and 0500, but it holds nothing. The bridge
##    narrows, grows for a reader, and narrows again; it used to stop
##    narrowing for good at the first look.
## 16. A CLIENT THAT LEFT THE TREE BY A DOUBLE FORK IS SEEN: re-parented to
##    the bridge (its subreaper, when it does not lead its group), a reader
##    started after the narrowing gets its token. It used to wait until the
##    command ended and was killed as a leftover.
## 17. A PROCESS WHOSE MAIN THREAD HAS EXITED IS NOT A ZOMBIE: a reader
##    thread of a process whose leader called pthread_exit gets its token.
##    The leader reads Z with no memory map, as a zombie does, and the
##    bridge took the whole process for one: it never grew, and the reader
##    waited for ever (measured at runquota `38eb5f79`).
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
## One test knob, not a mock: `RUNQUOTA_TEST_GUESS_DEMAND=1` makes a Linux
## bridge guess demand as a macOS bridge does (every token out for a poll),
## so the macOS rule runs against a real daemon and make on a host where
## runquota's development shell can be entered. The bridge says on stderr
## that it applied the knob, and the case checks that it did on Linux, and
## that on macOS, where the rule is already the bridge's own, it did not.
##
## WHAT A READER PRINTS IS BUILT AT RUN TIME. A bridge run with `--verbose`
## echoes its command line, and a reader passed as `python3 -c SCRIPT` puts
## its whole source there. So a reader prints `'took ' + 'a token'`: the
## text "took a token" then reaches the output only when the reader really
## took one. Printed as one literal, the check passed with the reader's read
## removed.
##
## ISOLATION. One private daemon per case, on its own socket inside a fresh
## 0700 directory with `RUNQUOTA_ENDPOINT_SCOPE=private`; the bridges run
## with that endpoint in their environment. Only processes this file started
## are signalled: the daemons, through their `Process`.

when defined(linux) or defined(macosx):
  import std/[algorithm, json, monotimes, os, osproc, streams, strtabs,
    strutils, times, unittest]
  when defined(linux):
    from std/posix import sysconf, SC_CLK_TCK

  import runquota_client
  import runquota_core
  import runquota_protocol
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

    test "against a daemon below client narrowing an idle bridge keeps " &
        "its width":
      var daemon = startDaemon("rqjsn4")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      let env = newStringTable(modeCaseSensitive)
      for key, value in daemon.env: env[key] = value
      env["RUNQUOTA_TEST_ASSUME_DAEMON_MINOR"] = $(ClientNarrowMinor - 1)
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

  proc linesSaying(output, what: string): int =
    for line in output.splitLines():
      if what in line: inc result

  suite "runquota jobserver: growth backs off, and the reader check is cheap":
    prerequisite findExe("make").len > 0,
      "make is not on PATH (it is in the development shell)"

    test "under ninja, whose wait on the FIFO is not demand, the bridge " &
        "asks to grow about log2(8 s / poll) times in 8 s":
      prerequisite findExe("ninja").len > 0,
        "ninja is not on PATH (it is in the development shell)"
      var daemon = startDaemon("rqjsn5")
      defer: daemon.stop()
      let dir = daemon.root / "ninja"
      createDir(dir)
      # Start ninja after the bridge has had time to narrow, as on a loaded
      # host. With three independent edges, ninja can then start only one,
      # take a grown token when it finishes and legitimately reset backoff
      # for another eight seconds. One edge needs only the implicit token
      # throughout, however late ninja starts. Case 13 covers real demand.
      writeFile(dir / "build.ninja", "rule s\n  command = sleep 8\n" &
        "build a: s\n")
      var bridge = startBridge(daemon.env, dir,
        ["sh", "-c", "sleep 1.5; exec ninja"])
      defer: bridge.close()
      var output = ""
      check bridge.finish("bridge", output) == 0
      let grows = output.linesSaying("asked to grow")
      echo "    measured: ", grows, " grow requests, ",
        output.linesSaying("narrowed itself"), " narrowings"
      # log2(8000 / 100) is about 6.3, plus the first ask, which waits for
      # nothing. Without the backoff: 33.
      check output.linesSaying("narrowed itself to 1 ") > 0
      check grows > 0
      check grows <= 8

    test "with demand guessed (as on macOS), a make holding its tokens " &
        "does not reset the backoff":
      var daemon = startDaemon("rqjsn6")
      defer: daemon.stop()
      let env = newStringTable(modeCaseSensitive)
      for key, value in daemon.env: env[key] = value
      env["RUNQUOTA_TEST_GUESS_DEMAND"] = "1"
      let dir = daemon.root / "make"
      makeProject(dir, daemon.root / "jobs.log", ["8", "8"])
      var bridge = startBridge(env, dir, ["make"])
      defer: bridge.close()
      var output = ""
      check bridge.finish("bridge", output) == 0
      # The knob turns the Linux rule into the macOS one; on macOS that
      # rule is already the bridge's own, so there is nothing to apply and
      # nothing is said.
      let applied = output.linesSaying("RUNQUOTA_TEST_GUESS_DEMAND=1 applied")
      when defined(linux):
        check applied == 1
      else:
        check applied == 0
      let grows = output.linesSaying("asked to grow")
      echo "    measured: ", grows, " grow requests, ",
        output.linesSaying("narrowed itself"), " narrowings"
      check grows <= 8

    test "with a narrowed bridge's TMPDIR a symlink, make still grows back":
      var daemon = startDaemon("rqjsn7")
      defer: daemon.stop()
      let real = daemon.root / "realtmp"
      createDir(real)
      createSymlink(real, daemon.root / "linktmp")
      let env = newStringTable(modeCaseSensitive)
      for key, value in daemon.env: env[key] = value
      env["TMPDIR"] = daemon.root / "linktmp"
      let dir = daemon.root / "make"
      let log = daemon.root / "jobs.log"
      var sleeps: seq[string] = @[]
      for _ in 1 .. 8: sleeps.add "2"
      makeProject(dir, log, sleeps)
      let started = nowNanos()
      var bridge = startBridge(env, dir, ["sh", "-c", "sleep 1.5; exec make"])
      defer: bridge.close()
      check bridge.finish("bridge") == 0
      let wallMillis = (nowNanos() - started) div 1_000_000
      echo "    measured: ", wallMillis, " ms, peak ", peak(events(log))
      check peak(events(log)) == 8
      # 1.5 s idle, a poll or two to grow, one round of 2 s jobs.
      check wallMillis <= 6000

    test "a bridge that loses its daemon writes its withheld tokens back":
      var daemon = startDaemon("rqjsn8")
      defer: daemon.stop()
      var client = connectDefault()
      let dir = daemon.root / "make"
      let log = daemon.root / "jobs.log"
      var sleeps: seq[string] = @[]
      for _ in 1 .. 8: sleeps.add "2"
      makeProject(dir, log, sleeps)
      # Make starts only once this case says so: after the daemon is gone,
      # however long it takes to go.
      let go = daemon.root / "go"
      var bridge = startBridge(daemon.env, dir,
        ["sh", "-c", "while [ ! -e " & go & " ]; do sleep 0.1; done; " &
         "exec make"])
      defer: bridge.close()
      check waitFor(proc (): bool = client.targetOfOnlyBridge() == 1000, 5)
      client.close()
      # The daemon goes away while the bridge holds 1 of its grant of 8. It
      # is the daemon this case started; `stop` (deferred) closes it.
      daemon.process.terminate()
      discard daemon.process.waitForExit(10_000)
      check not daemon.process.running
      # A few resize polls, so the bridge finds the daemon gone.
      sleep(500)
      check startedCount(log) == 0
      writeFile(go, "")
      var output = ""
      check bridge.finish("bridge", output) == 0
      check output.contains("cannot report the width")
      # Back at its grant: make runs all eight at once, not one at a time.
      check peak(events(log)) == 8

    test "a narrowing the daemon clamped is not asked for again":
      var daemon = startDaemon("rqjsn10")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      let dir = daemon.root / "make"
      let log = daemon.root / "jobs.log"
      var sleeps: seq[string] = @[]
      for _ in 1 .. 8: sleeps.add "1"
      makeProject(dir, log, sleeps)
      # Make holds every token for a second, then the command idles 4 s.
      var bridge = startBridge(daemon.env, dir,
        ["sh", "-c", "make; sleep 4"])
      defer: bridge.close()
      check waitFor(proc (): bool = startedCount(log) == 8, 5)
      let rows = client.bridgeLeases()
      check rows.len == 1
      check rows.len == 1 and rows[0]["width"]["target_milli"].getInt() == 8000
      # A sub-lease of the bridge's lease, held by this test: the daemon
      # clamps any narrowing of the bridge to the 3 CPUs it holds.
      var session = client.registerSession("clamp-test", "1")
      var sub = session.requestSubLeaseWaiting(
        ParentLeaseRef(id: leaseId(uint64(rows[0]["id"].getBiggestInt())),
          runId: client.daemonRunId), "sub", "",
        milliCpu(3000), milliCpu(3000), bytes(0), pollMillis = 20,
        maxPolls = 100)
      check sub.active
      # Make's jobs end; every token is idle: narrowed, and clamped to 3.
      check waitFor(proc (): bool = client.targetOfOnlyBridge() == 3000, 5)
      # Twenty-five resize polls with the tokens still idle above the clamp.
      sleep(2500)
      # Released while the bridge still holds its lease. A narrowing after
      # this is to 1, which the count below does not include.
      sub.release()
      var output = ""
      check bridge.finish("bridge", output) == 0
      let narrowings = output.linesSaying("narrowed itself to 3 ")
      echo "    measured: ", narrowings, " narrowings to the clamp"
      # Asked once. Resending it every poll asked about 25 times.
      check narrowings == 1

    test "a grow RunQuota narrowed for a waiter comes back once it leaves":
      var daemon = startDaemon("rqjsn12")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      let dir = daemon.root / "make"
      let log = daemon.root / "jobs.log"
      var sleeps: seq[string] = @[]
      for _ in 1 .. 48: sleeps.add "1"
      makeProject(dir, log, sleeps)
      let go = daemon.root / "go"
      var bridge = startBridge(daemon.env, dir,
        ["sh", "-c", "while [ ! -e " & go & " ]; do sleep 0.1; done; " &
         "exec make"])
      defer: bridge.close()
      # Narrowed while idle, then grown back by make's demand: lent width.
      check waitFor(proc (): bool = client.targetOfOnlyBridge() == 1000, 5)
      writeFile(go, "")
      check waitFor(proc (): bool = client.targetOfOnlyBridge() == 8000, 5)
      # A waiter for 4 CPUs: RunQuota takes lent width back for it.
      var waiter = startProcess(cliPath(), workingDir = daemon.root,
        env = daemon.env, args = ["acquire", "--cpu", "4000", "--mem",
          "1GiB", "--", "sleep", "1"], options = {poStdErrToStdOut})
      defer: waiter.close()
      check waitFor(proc (): bool =
        let target = client.targetOfOnlyBridge()
        target > 0 and target <= 4000, 5)
      check waiter.waitForExit(30_000) == 0
      # Make still wants every token: the bridge is widened back.
      check waitFor(proc (): bool = client.targetOfOnlyBridge() == 8000, 5)
      check startedCount(log) < 48
      check bridge.finish("bridge") == 0

    test "narrowing gives back CPU only: the memory granted stays charged":
      var daemon = startDaemon("rqjsn11")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      var bridge = startBridge(daemon.env, daemon.root, ["sleep", "2"])
      defer: bridge.close()
      # 1:8 with no --memory: 512 MiB a slot at the preferred width.
      let granted = 8 * 512 * 1024 * 1024
      check waitFor(proc (): bool = client.targetOfOnlyBridge() == 1000, 5)
      # Wait for the charge to follow the target, then look at the memory.
      var cpu, memory = -1
      check waitFor(proc (): bool =
        let rows = client.bridgeLeases()
        if rows.len == 1:
          cpu = rows[0]["resources"]["cpu_milli"].getInt()
          memory = rows[0]["resources"]["memory_bytes"].getInt()
        cpu == 1000, 5)
      echo "    measured: narrowed to ", cpu, " mCPU, memory ", memory
      check memory == granted
      check bridge.finish("bridge") == 0

  when defined(linux):
    proc cpuSecondsOf(pid: int): float =
      ## User plus system CPU of `pid` so far (`/proc/<pid>/stat` fields 14
      ## and 15, after the parenthesised command name), or -1 once it is gone.
      let stat = try: readFile("/proc/" & $pid & "/stat") except IOError: ""
      let close = stat.rfind(')')
      if close < 0: return -1.0
      let fields = stat[close + 2 .. ^1].splitWhitespace()
      # fields[0] is the state, field 3 of the file; utime is field 14.
      let ticks = parseInt(fields[11]) + parseInt(fields[12])
      float(ticks) / float(sysconf(SC_CLK_TCK))

    suite "runquota jobserver: the reader check costs nothing at full width":
      prerequisite findExe("make").len > 0 and findExe("python3").len > 0,
        "make or python3 is not on PATH (both are in the development shell)"

      test "a full-width make of 8 jobs of 64 threads keeps the bridge's " &
          "CPU near zero":
        var daemon = startDaemon("rqjsn9")
        defer: daemon.stop()
        let dir = daemon.root / "make"
        createDir(dir)
        var rules = ""
        var targets: seq[string] = @[]
        for k in 1 .. 8:
          targets.add "t" & $k
          rules.add "t" & $k & ":\n\t@python3 -c \"import threading,time; " &
            "[threading.Thread(target=time.sleep,args=(10,)).start() " &
            "for _ in range(64)]\"\n"
        writeFile(dir / "Makefile", "all: " & targets.join(" ") & "\n" &
          rules & ".PHONY: all " & targets.join(" ") & "\n")
        var bridge = startBridge(daemon.env, dir, ["make"])
        defer: bridge.close()
        var cpu = 0.0
        while bridge.running:
          let sample = cpuSecondsOf(bridge.processID)
          if sample >= 0.0: cpu = sample
          sleep(200)
        check bridge.finish("bridge") == 0
        echo "    measured: bridge CPU ", formatFloat(cpu, ffDecimal, 2),
          " s over a 10 s full-width build"
        # Walking /proc every 20 ms cost about 3 s here.
        check cpu < 0.5

      test "a narrowed bridge over 32 processes of 128 sleeping threads " &
          "keeps its CPU low":
        # No process holds the FIFO, and the bridge sits narrowed to 1 with
        # every token out, so a grow could be asked at every poll and the
        # reader check runs. It used to read every thread's wait channel at
        # every poll: 9.4 s of CPU in 15 s at this size.
        var daemon = startDaemon("rqjsn13")
        defer: daemon.stop()
        var client = connectDefault()
        defer: client.close()
        # Hold all 4096 threads for the entire sample. A failed fork or
        # thread creation must fail the test, not make the bridge cheaper.
        writeFile(daemon.root / "worker.py", """
import os, threading, time
done = threading.Event()
for _ in range(128):
    threading.Thread(target=done.wait, args=(90,)).start()
open("ready-" + str(os.getpid()), "w").close()
while not os.path.exists("release") and threading.active_count() > 1:
    time.sleep(0.1)
done.set()
""")
        # pollCompletion also walks every thread once a second for resource
        # telemetry. Those unrelated scans can cost more than the reader
        # check itself. Measure only the bridge's search for FIFO holders.
        daemon.env["RUNQUOTA_MEASUREMENT"] = "tree-sampling=off,profiles=off"
        let script = "for i in $(seq 32); do python3 worker.py & done; wait"
        var bridge = startBridge(daemon.env, daemon.root,
          ["sh", "-c", script])
        defer: bridge.close()
        defer: writeFile(daemon.root / "release", "")
        check waitFor(proc (): bool = client.targetOfOnlyBridge() == 1000, 5)
        check waitFor(proc (): bool =
          var ready = 0
          for _ in walkFiles(daemon.root / "ready-*"): inc ready
          ready == 32, 30)
        proc reads(): int =
          # syscr counts read system calls, including the empty children
          # files. Each full walk costs at least one per worker thread.
          for line in lines("/proc/" & $bridge.processID & "/io"):
            if line.startsWith("syscr:"):
              return parseInt(line.splitWhitespace()[1])
          raise newException(IOError, "missing syscr in /proc/pid/io")
        let before = reads()
        sleep(12_000)
        let calls = reads() - before
        let cpu = cpuSecondsOf(bridge.processID)
        writeFile(daemon.root / "release", "")
        check bridge.finish("bridge") == 0
        echo "    measured: narrowed bridge CPU ",
          formatFloat(cpu, ffDecimal, 2), " s, ", calls,
          " reads over 12 s of 32 x 128 threads"
        # Walk at 0, 1, 3, 7 and 11 s at most, then every 4 s. Allow one
        # walk's worth of reads for ordinary polling and lease traffic.
        check calls >= 2 * 32 * 128
        check calls < 6 * 32 * 128
        check cpu >= 0.0
        check cpu < 1.0

    suite "runquota jobserver: readers the bridge must still see":
      prerequisite findExe("ninja").len > 0 and findExe("python3").len > 0,
        "ninja or python3 is not on PATH (both are in the development shell)"

      test "a narrowed ninja over 2 s edges grows back and runs them in " &
          "parallel":
        # ninja reads a token only when one of its jobs ends. Grown tokens
        # it has not read yet must not be narrowed back after one 100 ms
        # poll, or a narrowed ninja runs its edges one at a time (33.8 s at
        # peak 1 for these 16 edges, against 4.1 s at peak 8 un-narrowed).
        var daemon = startDaemon("rqjsn14")
        defer: daemon.stop()
        let dir = daemon.root / "ninja"
        let log = daemon.root / "jobs.log"
        createDir(dir)
        var rules = "rule s\n  command = echo \"+ $$(date +%s%N) $out\" >> " &
          log & "; sleep 2; echo \"- $$(date +%s%N) $out\" >> " & log & "\n"
        for k in 1 .. 16:
          rules.add "build " & $k & ": s\n"
        writeFile(dir / "build.ninja", rules)
        let started = nowNanos()
        var bridge = startBridge(daemon.env, dir,
          ["sh", "-c", "sleep 1.5; exec ninja"])
        defer: bridge.close()
        check bridge.finish("bridge") == 0
        let wallMillis = (nowNanos() - started) div 1_000_000
        let evs = events(log)
        echo "    measured: ", wallMillis, " ms, peak ", peak(evs)
        check evs.len == 32
        check peak(evs) >= 4

      test "a reader whose descriptors cannot be read stops the narrowing":
        # A non-dumpable process (prctl PR_SET_DUMPABLE 0) hides
        # /proc/<pid>/fd from its own user, so the bridge cannot tell
        # whether it holds the FIFO. It must not stay narrowed on that: a
        # reader it cannot see would wait for a token for ever.
        var daemon = startDaemon("rqjsn15")
        defer: daemon.stop()
        let script = "import ctypes, os, re, time\n" &
          "ctypes.CDLL(None).prctl(4, 0, 0, 0, 0)\n" &
          "time.sleep(1.5)\n" &
          "path = re.search(r'fifo:(\\S+)', " &
          "os.environ['MAKEFLAGS']).group(1)\n" &
          "fd = os.open(path, os.O_RDWR)\n" &
          "token = os.read(fd, 1)\n" &
          "os.write(fd, token)\n" &
          "print('took ' + 'a token', flush=True)\n"
        var bridge = startBridge(daemon.env, daemon.root,
          ["python3", "-c", script])
        defer: bridge.close()
        # Not `waitForExit(timeout)`, which SIGKILLs on expiry and would
        # leave the blocked reader behind: SIGTERM lets the bridge end it.
        let deadline = getMonoTime() + initDuration(seconds = 15)
        while bridge.running and getMonoTime() < deadline:
          sleep(100)
        let stillWaiting = bridge.running
        if stillWaiting:
          # Ours: the bridge this case started, still narrowed at 1.
          bridge.terminate()
        let code = bridge.waitForExit()
        let output = bridge.outputStream.readAll()
        checkpoint output
        check not stillWaiting
        check code == 0
        check "took a token" in output

      test "a zombie in the command's tree does not stop the narrowing":
        # A child that has exited and is never reaped keeps its pid, but
        # has no memory map, so its /proc/<pid>/fd is root's and 0500. It
        # holds nothing: the bridge must not take it for a process that
        # hides its descriptors, stop narrowing and stay wide for the rest
        # of the run. Here the reader takes one token after the first
        # narrowing, so the bridge grows, then idles again: it narrows a
        # second time.
        var daemon = startDaemon("rqjsn16")
        defer: daemon.stop()
        let script = "import os, re, time\n" &
          "if os.fork() == 0:\n" &
          "    os._exit(0)\n" &
          "time.sleep(1.2)\n" &
          "path = re.search(r'fifo:(\\S+)', " &
          "os.environ['MAKEFLAGS']).group(1)\n" &
          "fd = os.open(path, os.O_RDWR)\n" &
          "token = os.read(fd, 1)\n" &
          "os.write(fd, token)\n" &
          "print('took ' + 'a token', flush=True)\n" &
          "time.sleep(1.5)\n"
        var bridge = startBridge(daemon.env, daemon.root,
          ["python3", "-c", script])
        defer: bridge.close()
        let deadline = getMonoTime() + initDuration(seconds = 15)
        while bridge.running and getMonoTime() < deadline:
          sleep(100)
        let stillWaiting = bridge.running
        if stillWaiting:
          # Ours: the bridge this case started.
          bridge.terminate()
        let code = bridge.waitForExit()
        let output = bridge.outputStream.readAll()
        checkpoint output
        check not stillWaiting
        check code == 0
        check "took a token" in output
        check "cannot all be read in /proc" notin output
        check output.linesSaying("narrowed itself to 1 ") >= 2

      test "a reader whose main thread has exited is still seen reading":
        # The main thread ends with pthread_exit; another thread of the
        # same process opens the FIFO after the bridge narrowed and blocks
        # reading it. The leader then reads like a zombie that gave up its
        # memory map (state Z, no VmSize, /proc/<pid>/fd root's and 0500),
        # but the process is alive and waits for a token. Taken for a
        # process that has left, it held nothing: the bridge never grew,
        # and the reader waited until it was killed.
        var daemon = startDaemon("rqjsn18")
        defer: daemon.stop()
        let script = "import ctypes, os, re, threading, time\n" &
          "def reader():\n" &
          "    time.sleep(1.2)\n" &
          "    path = re.search(r'fifo:(\\S+)', " &
          "os.environ['MAKEFLAGS']).group(1)\n" &
          "    fd = os.open(path, os.O_RDWR)\n" &
          "    token = os.read(fd, 1)\n" &
          "    os.write(fd, token)\n" &
          "    print('took ' + 'a token', flush=True)\n" &
          "threading.Thread(target=reader).start()\n" &
          "ctypes.CDLL(None).pthread_exit(None)\n"
        var bridge = startBridge(daemon.env, daemon.root,
          ["python3", "-c", script])
        defer: bridge.close()
        let deadline = getMonoTime() + initDuration(seconds = 15)
        while bridge.running and getMonoTime() < deadline:
          sleep(100)
        let stillWaiting = bridge.running
        if stillWaiting:
          # Ours: the bridge this case started, still narrowed at 1.
          bridge.terminate()
        let code = bridge.waitForExit()
        let output = bridge.outputStream.readAll()
        checkpoint output
        check not stillWaiting
        check code == 0
        check "took a token" in output
        # Not vacuous: the reader came after the narrowing, and it was seen,
        # not merely let through by a bridge gone blind.
        check "narrowed itself to 1 " in output
        check "every token out, a reader waiting" in output
        check "cannot all be read in /proc" notin output

      test "a reader that left the command's tree by a double fork is " &
          "seen through the bridge it was re-parented to":
        # `(reader &)` orphans the reader: its subshell exits at once. A
        # bridge started by this test does not lead its process group, so
        # it is the reaper of what its command orphans, and the reader is
        # re-parented to the bridge, outside the command's tree. Started
        # after the bridge narrowed itself, it waits for a token; the
        # bridge must see it there and grow back. Before, it waited until
        # the command ended and the bridge ended it as a leftover.
        var daemon = startDaemon("rqjsn17")
        defer: daemon.stop()
        let reader = daemon.root / "reader.py"
        writeFile(reader, "import os, re\n" &
          "path = re.search(r'fifo:(\\S+)', " &
          "os.environ['MAKEFLAGS']).group(1)\n" &
          "fd = os.open(path, os.O_RDWR)\n" &
          "token = os.read(fd, 1)\n" &
          "os.write(fd, token)\n" &
          "print('took ' + 'a token', flush=True)\n")
        var bridge = startBridge(daemon.env, daemon.root,
          ["sh", "-c", "sleep 1.2; (python3 " & quoteShell(reader) &
           " &); sleep 9"])
        defer: bridge.close()
        var output = ""
        check bridge.finish("bridge", output) == 0
        check "narrowed itself to 1 " in output
        check "took a token" in output

else:
  # A file with no case here would print nothing and exit 0, which the
  # runner refuses (scripts/test_case_verdict.sh): it reports one skipped
  # case carrying its capability record instead.
  import ../support/reasoned_skip
  platformUnavailable(
    "t_jobserver_self_narrowing", "Linux and macOS",
    "the bridge it drives is the POSIX FIFO jobserver, with GNU make and ninja as its clients, against a private runquotad on a Unix-domain socket; the Windows jobserver is a different mechanism with its own tests (t_jobserver_command_windows)")
