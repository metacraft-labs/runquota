## The tree's totals and CPU profile in a finish, end to end: a real
## `runquota acquire -- <command>` (the `runquota_exec` wrapper) launches a
## process tree under a private `runquotad`, and the execution row, the
## stored profile and the daemon's learned CPU estimate are read back.
##
## WHAT IS GUARDED.
##
## 1. Totals come from the launcher's wait for the tree's root, so they
##    include GRANDCHILDREN the root waited for. The fixture is a shell
##    that starts three burners of one CPU-second each and waits; the
##    finish must report at least 3 s of CPU. Falsifying mutation: report
##    only the direct child's own usage (the shell's `utime + stime` before
##    it is reaped, rather than `wait4`'s rusage) and the row carries about
##    0 s and fails. With `profiles` off (the default) no profile row is
##    written: the execution keeps its totals only.
## 2. With `RUNQUOTA_MEASUREMENT=profiles=on`, once with `tree-sampling`
##    off and once with it on (see the case), a tree that burns 8 CPUs for
##    10 s and then 2 CPUs for 20 s yields a profile within 10% of that
##    curve. Two comparisons, both at 10%:
##    * against the tree's REAL CPU use per second, read from the burners'
##      own CPU clocks: each burner records its CPU clock against the
##      monotonic clock every few milliseconds while it runs, so the CPU it
##      used in any one second is known exactly, not assumed spread evenly
##      over its life. This is independent of host load: a burner that was
##      starved of a core in some second says so for that second, so the
##      comparison measures the sampler, not the host;
##    * against the nominal curve (8000 then 2000 milli-CPUs), for the
##      seconds wholly inside each phase -- ONLY WHEN THE BURNERS GOT THEIR
##      CPU. The burners are bounded by CPU time, so on a host without 8
##      idle CPUs the first phase stretches and the nominal curve is simply
##      not what ran. Whether they got it is read from the same clocks, at
##      one threshold and at two grains: every burner's wall time within
##      5% of its CPU time over its life, AND, in every second and
##      learned-shape point a nominal comparison judges, the burners' CPU
##      within 5% of the nominal figure. The second is needed because the
##      first averages: a burner that loses its core for 400 ms of its 20 s
##      ran 1.02x its CPU, while the second it lost holds 1200 of the
##      nominal 2000 milli-CPUs (a deterministic case reproduces such a
##      run). When they did not get it, the nominal comparisons are
##      skipped and the output says so and why. The tolerance is never
##      widened to make a loaded host pass.
##    Neither per-second comparison judges the seconds of the phase
##    change (from the first phase's first burner ending to the second's
##    last starting): the profile and the clocks split that edge between
##    seconds differently, so a bound there would test where it fell. A
##    deterministic case checks the per-second comparison against a run
##    that failed on such a second (1391 against 1263).
##    Falsifying mutation: feed the sampler the live processes' own CPU
##    only (no reaped descendants' time): when the first phase's burners
##    are reaped the reading falls, the sampler holds it, and the second
##    phase reads as idle.
## 3. The daemon folds that uncontended profile into the key's learned
##    shape: twenty points, each within 10% of the burners' real CPU over
##    its twentieth of the run (and, when the burners got their CPU, the
##    first phase's near 8000 and the second's near 2000), and an expected
##    duration at the granted width. Neither shape comparison uses the
##    first point (it holds the launch) or the last (the profile's last
##    sample is partial, by however much the run's end falls short of a
##    whole profile interval); a deterministic case checks the nominal
##    comparison against a shape whose last point is 11.8% low, as a real
##    run's was. The own-clock shape comparison assumes a judged point is
##    one rate: the point is a resample of one-second samples onto the
##    launcher's grid, and the clocks are read from the mark. When the
##    burners' own one-second slices inside a judged point already differ
##    by more than that 10%, the comparison is skipped and the output says
##    which point and by how much. A steady share of fewer cores is still
##    judged (an idle 4-core host at whole-life stretch 2.02 matched); a
##    deterministic case holds a smooth run apart from one whose point is
##    not one rate. The uncontended ceiling is set to 100% here
##    (`--profile-uncontended-pct`) because whether the host is busy when
##    the suite runs is not what this test is about; the verdict itself is
##    unit-tested.
##
## FIXTURE: the test binary re-executes itself as the burner
## (`--burn SECONDS OUT`) and as a clock mark (`--mark OUT`), so the
## workload depends on nothing outside this file. NO MOCKS: the built
## `runquotad` and `runquota`, a real store, real processes. The daemon's CPU
## pressure input is pinned to a zero-pressure file through its supported
## `--cpu-pressure-file` override, so the result does not depend on the
## shared host's load.

when defined(linux) or defined(macosx):
  import std/[json, math, monotimes, options, os, osproc, strtabs, strutils,
    unittest]
  import std/posix

  import runquota_client
  import runquota_core
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import private_daemon_fixture
  import pinned_cpu_pressure

  proc cpuNanos(): int64 =
    var ts: Timespec
    discard clock_gettime(CLOCK_PROCESS_CPUTIME_ID, ts)
    int64(ts.tv_sec) * 1_000_000_000'i64 + int64(ts.tv_nsec)

  proc burn(seconds: float64; output: string) =
    ## Spin until this process has used `seconds` of CPU, then record when
    ## it started and ended (monotonic ns) and the CPU it used (µs) on the
    ## first line, followed by one `monotonic-ns cpu-ns` line per
    ## checkpoint: the CPU clock read against the monotonic clock every
    ## 5 ms or so, so the CPU this burner used in any window can be read
    ## off to within one checkpoint.
    let started = getMonoTime().ticks
    let target = int64(seconds * 1e9)
    let cpuStart = cpuNanos()
    var x = 0'u64
    var checkpoints = newStringOfCap(64 * 1024)
    var lastCheckpoint = started
    while true:
      for i in 0 ..< 100_000:
        x = x * 6364136223846793005'u64 + 1442695040888963407'u64
      let used = cpuNanos() - cpuStart
      let now = getMonoTime().ticks
      if now - lastCheckpoint >= 5_000_000 or used >= target:
        checkpoints.add($now & " " & $used & "\n")
        lastCheckpoint = now
      if used >= target:
        break
    let ended = getMonoTime().ticks
    let used = (cpuNanos() - cpuStart) div 1000
    writeFile(output, $started & " " & $ended & " " & $used & " " &
      $(x and 1) & "\n" & checkpoints)

  if paramCount() >= 3 and paramStr(1) == "--burn":
    burn(parseFloat(paramStr(2)), paramStr(3))
    quit(0)
  if paramCount() >= 2 and paramStr(1) == "--mark":
    writeFile(paramStr(2), $getMonoTime().ticks)
    quit(0)

  type Burn = object
    startNs, endNs: int64
    cpuMicros: int64
    clock: seq[(int64, int64)]
      ## (monotonic ns, CPU ns used so far), in time order.

  proc readBurn(path: string): Burn =
    let lines = readFile(path).splitLines()
    let parts = lines[0].splitWhitespace()
    result = Burn(startNs: parseBiggestInt(parts[0]),
      endNs: parseBiggestInt(parts[1]), cpuMicros: parseBiggestInt(parts[2]))
    result.clock.add((result.startNs, 0'i64))
    for line in lines[1 .. ^1]:
      let fields = line.splitWhitespace()
      if fields.len == 2:
        result.clock.add((parseBiggestInt(fields[0]),
          parseBiggestInt(fields[1])))

  proc cpuNanosAt(b: Burn; at: float64): float64 =
    ## The CPU this burner had used by monotonic time `at`, interpolated
    ## between its checkpoints: 0 before it started, all of it after.
    if b.clock.len == 0 or at <= float64(b.clock[0][0]):
      return 0.0
    for k in 1 ..< b.clock.len:
      let (t1, c1) = b.clock[k]
      if at <= float64(t1):
        let (t0, c0) = b.clock[k - 1]
        if t1 <= t0:
          return float64(c1)
        return float64(c0) + float64(c1 - c0) *
          (at - float64(t0)) / float64(t1 - t0)
    float64(b.clock[^1][1])

  proc cpuMilliIn(burns: openArray[Burn]; origin: int64;
                  loMillis, hiMillis: float64): float64 =
    ## The tree's mean CPU use, in milli-CPUs, over `[lo, hi)` ms after
    ## `origin`, from the burners' own clocks.
    if hiMillis <= loMillis:
      return 0.0
    var nanos = 0.0
    for b in burns:
      nanos += b.cpuNanosAt(float64(origin) + hiMillis * 1e6) -
        b.cpuNanosAt(float64(origin) + loMillis * 1e6)
    nanos / 1e6 / (hiMillis - loMillis) * 1000.0

  proc startDaemon(root, socket: string; extra: openArray[string]): Process =
    var args = @["--socket", socket,
      "--host-config", root / "host.toml",
      "--host-identity-file", root / "host-id",
      "--observation-db", root / "observations.sqlite3",
      # Capture is named explicitly (on by default; this
        # test does not lean on the default); this test reads what it records.
      "--measurement", "capture=on",
      "--estimate-db", root / "est.sqlite",
      "--cpu-milli", "16000",
      "--memory-pressure-source", "unavailable"]
    args.add(pinnedCpuPressureArgs(root))
    for arg in extra: args.add(arg)
    startProcess(daemonPath(), env = privateEnv(socket), args = args,
      options = {poStdErrToStdOut})

  proc awaitCapture(socket: string): bool =
    ## The endpoint is served before the store is verified, and a session
    ## registered before capture is on records nothing; wait for it.
    for _ in 0 ..< 600:
      let (code, text) = cli(privateEnv(socket), ["observations", "--json"])
      if code == 0 and "\"capture_enabled\":true" in text:
        return true
      sleep(50)

  proc acquire(env: StringTableRef; cpuMilli: int; key, script: string):
      tuple[code: int; output: string] =
    cli(env, ["acquire", "--cpu", $cpuMilli, "--stats-key", key, "--",
      "/bin/sh", "-c", script])

  proc stoppedStore(daemon: Process; root: string): ObservationStore =
    ## Stop the daemon (SIGTERM drains the writer) and open its store.
    stopOwned(daemon)
    openObservationStore(root / "observations.sqlite3")

  proc estimatesJson(socket: string): JsonNode =
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)
    var client = connectDefault()
    defer: client.close()
    parseJson(client.inspectionJson("estimates"))

  proc within(actual, expected, fraction: float64): bool =
    abs(actual - expected) <= fraction * expected

  const
    shapeFirstWhole = 1
      ## The learned shape's first point holds the launch, so no comparison
      ## uses it.
    shapeLastWhole = 18
      ## The last point (19) is skipped by every comparison: the profile's
      ## last sample is partial (how partial depends on where the run's end
      ## falls in the one-second profile interval) and is stretched to the
      ## end, so it can sit well below the phase it belongs to.

  proc nominalShapePoint(k: int): float64 =
    ## The nominal curve at point `k` of the 20-point shape: points 1-5 lie
    ## in the first phase (1.5 s each, 8000 milli-CPUs), 8 to the last whole
    ## point in the second (2000). -1 for the points no nominal comparison
    ## judges.
    if k in shapeFirstWhole .. 5: 8000.0
    elif k in 8 .. shapeLastWhole: 2000.0
    else: -1.0

  proc nominalShapeMisses(shape: openArray[int]): seq[string] =
    ## The 20-point shape against the nominal curve. Each miss is reported
    ## as "k: actual vs nominal".
    for k in shapeFirstWhole .. shapeLastWhole:
      let nominal = nominalShapePoint(k)
      if nominal >= 0.0 and not within(float64(shape[k]), nominal, 0.10):
        result.add($k & ": " & $shape[k] & " vs " & $int(nominal))

  proc edgeSeconds(edgeStartMillis, edgeEndMillis: int64): Slice[int] =
    ## The profile seconds the phase change touches: every second that
    ## overlaps `[edgeStart, edgeEnd]` ms after the clock mark, where
    ## `edgeStart` is the end of the first phase's first burner to finish
    ## and `edgeEnd` the start of the second phase's last burner to start.
    int(edgeStartMillis div 1000) .. int(edgeEndMillis div 1000)

  proc perSecondMisses[T: SomeInteger](samples: openArray[T];
                       truth: openArray[float64];
                       edge: Slice[int]):
                       tuple[misses: seq[string]; compared: int] =
    ## The profile against the burners' own CPU, second by second, within
    ## 10%. Skipped: the first sample (it includes the launch), the last
    ## (it may be partial), seconds the burners used no CPU in, and the
    ## seconds in `edge`. Those are boundary seconds too: the profile's
    ## grid starts at the launch and the clocks' grid at the mark the
    ## launched shell writes a few ms later, so the two split the falling
    ## edge between seconds differently. Each ms of offset moves up to 8
    ## CPU-ms across the boundary: a few % of 8000, but 10% of the little
    ## that is left once most of the first phase has ended (a real run:
    ## 1391 against 1263). A bound there tests where the edge fell, not the
    ## sampler. Each miss is reported as "i: actual vs truth." (the truth
    ## rounded to whole milli-CPUs, as `formatFloat` prints it);
    ## `compared` counts the seconds actually judged, so a caller can
    ## tell a clean run from one that skipped everything.
    for i in 1 ..< samples.len - 1:
      if i in edge or i >= truth.len: continue
      let expected = truth[i]
      if expected <= 0.0: continue
      inc result.compared
      if not within(float64(samples[i]), expected, 0.10):
        result.misses.add($i & ": " & $samples[i] & " vs " &
          formatFloat(expected, ffDecimal, 0))

  proc secondNominals(count: int; phase1EndNs: int64;
                      edge: Slice[int]): seq[float64] =
    ## The nominal curve per profile second, for the seconds the nominal
    ## comparison judges: those wholly inside the first phase (8000) or the
    ## second (2000), but neither the first (it holds the launch), the last
    ## (it may be partial) nor the seconds in `edge`. -1 for every other
    ## second. `phase1EndNs` is the first phase's end after the clock mark.
    for i in 0 ..< count:
      let lo = int64(i) * 1_000_000_000'i64
      let hi = lo + 1_000_000_000'i64
      result.add(
        if i == 0 or i == count - 1 or i in edge: -1.0
        elif hi <= phase1EndNs and i < 10: 8000.0
        elif lo >= phase1EndNs: 2000.0
        else: -1.0)

  proc nominalSecondMisses[T: SomeInteger](samples: openArray[T];
                           nominals: openArray[float64]): seq[string] =
    ## The profile against the nominal curve, within 10%, in the seconds
    ## `nominals` judges. Each miss is reported as "i: actual vs nominal".
    for i in 0 ..< min(samples.len, nominals.len):
      if nominals[i] < 0.0: continue
      if not within(float64(samples[i]), nominals[i], 0.10):
        result.add($i & ": " & $samples[i] & " vs " & $nominals[i])

  const starvedStretch = 1.05
    ## How much longer than the CPU it used a burner may run -- and how far
    ## short of the nominal curve the tree may fall in one window that a
    ## nominal comparison judges -- before the nominal curve no longer
    ## describes what ran.

  proc worstBurnerStretch(burns: openArray[Burn]): float64 =
    ## The largest wall/CPU ratio of any burner over its whole life. Each is
    ## bounded by CPU time, so one that shared its core ran longer than the
    ## CPU it used.
    for b in burns:
      if b.cpuMicros > 0:
        result = max(result,
          float64(b.endNs - b.startNs) / 1000.0 / float64(b.cpuMicros))

  proc nominalStarvation(burns: openArray[Burn]; origin: int64;
                         nominals: openArray[float64];
                         shapeBinMillis: float64): string =
    ## Why the nominal curve is NOT what ran, or "" when it is: DID THE
    ## BURNERS GET THEIR CPU? Asked twice, at the same threshold.
    ##
    ## * Over each burner's whole life: its wall time within
    ##   `starvedStretch` of its CPU time.
    ## * In every window a nominal comparison judges -- each second
    ##   `nominals` names, and each point `nominalShapePoint` names, of
    ##   `shapeBinMillis` each -- the burners' own CPU within
    ##   `starvedStretch` of the nominal figure. The whole-life ratio
    ##   cannot see this: a burner of 20 CPU-seconds that loses its core
    ##   for 400 ms ran 1.02x its CPU, yet the second it lost holds 1200
    ##   milli-CPUs where the nominal curve says 2000. The nominal
    ##   comparisons judge each window at 10%, so a starvation is judged
    ##   at the same grain.
    ##
    ## Only a shortfall counts. A window ABOVE the nominal figure is not
    ## the host's doing, and the nominal comparison is left to judge it.
    let whole = worstBurnerStretch(burns)
    if whole > starvedStretch:
      return "a burner ran " & formatFloat(whole, ffDecimal, 2) &
        "x longer than the CPU it used"
    for i, nominal in nominals:
      if nominal < 0.0: continue
      let used = cpuMilliIn(burns, origin, float64(i) * 1000.0,
        float64(i + 1) * 1000.0)
      if used * starvedStretch < nominal:
        return "the burners used " & $int(round(used)) &
          " of the nominal " & $int(nominal) & " milli-CPUs in second " & $i
    for k in 0 ..< 20:
      let nominal = nominalShapePoint(k)
      if nominal < 0.0: continue
      let used = cpuMilliIn(burns, origin, shapeBinMillis * float64(k),
        shapeBinMillis * float64(k + 1))
      if used * starvedStretch < nominal:
        return "the burners used " & $int(round(used)) &
          " of the nominal " & $int(nominal) &
          " milli-CPUs over learned-shape point " & $k
    ""

  const shapeSliceSwing = 0.10
    ## How far apart the burners' own one-second slices inside one judged
    ## shape point may sit, as a fraction of that point's mean rate, before
    ## the point is not one rate and the 10% comparison against the clocks
    ## cannot tell the sampler from the host.
    ##
    ## The learned point time-weights one-second profile samples on the
    ## launcher's grid (`resample`); the clocks are integrated from the
    ## mark the shell writes after launch. On a slope those two windows
    ## disagree by a fraction of the slope. A point whose own slices
    ## already differ by more than the comparison's tolerance is that
    ## slope: the bound would be grading where the grids fell. Whole-life
    ## stretch is the wrong signal for it. An idle 4-core host ran these
    ## burners at 2.02x and the comparison passed, because every interior
    ## second sat near 3960 milli-CPUs; a busy runner missed point 4 by
    ## 11% (5430 against 4874) at a whole-life stretch of only 1.11-1.14,
    ## which a steady rate does not do. Below this swing the comparison
    ## still runs, so that steady host is judged, and a sampler that is
    ## 11% off a steady point still fails.

  proc shapeClockStarvation(burns: openArray[Burn]; origin: int64;
                            durationMillis,
                                phaseChangeMillis: float64): string =
    ## Why the own-clock shape comparison cannot be judged, or "" when it
    ## can. Only points that comparison judges are looked at: not the
    ## first, not the last, and not one within a second of the phase
    ## change. A point whose one-second clock slices differ by more than
    ## `shapeSliceSwing` of its mean is named, with the two rates.
    if durationMillis <= 0.0:
      return ""
    let bin = durationMillis / 20.0
    for k in shapeFirstWhole .. shapeLastWhole:
      let lo = bin * float64(k)
      let hi = lo + bin
      if hi > phaseChangeMillis - 1000.0 and lo < phaseChangeMillis + 1000.0:
        continue
      let mean = cpuMilliIn(burns, origin, lo, hi)
      if mean <= 0.0:
        continue
      var loRate, hiRate: float64
      var slices = 0
      var t = lo
      while t < hi:
        let sliceHi = min(hi, t + 1000.0)
        if sliceHi - t >= 200.0:
          let rate = cpuMilliIn(burns, origin, t, sliceHi)
          if slices == 0:
            loRate = rate
            hiRate = rate
          else:
            loRate = min(loRate, rate)
            hiRate = max(hiRate, rate)
          inc slices
        t = sliceHi
      if slices < 2:
        continue
      let swing = (hiRate - loRate) / mean
      if swing > shapeSliceSwing:
        return "learned-shape point " & $k & " saw the burners vary from " &
          formatFloat(loRate, ffDecimal, 0) & " to " &
          formatFloat(hiRate, ffDecimal, 0) & " milli-CPUs within the point (" &
          formatFloat(swing, ffDecimal, 2) & " of its mean " &
          formatFloat(mean, ffDecimal, 0) & "), past " &
          formatFloat(shapeSliceSwing, ffDecimal, 2) &
          "; a resample of one-second samples onto that slope is not " &
          "comparable to the clocks within 10%"
    ""

  proc syntheticBurn(startMillis, cpuMillis: int64; stallAtMillis = 0'i64;
                     stallMillis = 0'i64): Burn =
    ## For the deterministic cases: a burner's clocks, from a clock mark at
    ## 0, had it run from `startMillis` with a core to itself until it used
    ## `cpuMillis`, except for `stallMillis` from `stallAtMillis`, when it
    ## had none. One checkpoint every 5 ms, as `burn` writes them.
    result.startNs = startMillis * 1_000_000
    result.clock.add((result.startNs, 0'i64))
    var at = startMillis
    var used = 0'i64
    while used < cpuMillis:
      at += 5
      if not (at > stallAtMillis and at <= stallAtMillis + stallMillis):
        used = min(cpuMillis, used + 5)
      result.clock.add((at * 1_000_000, used * 1_000_000))
    result.endNs = at * 1_000_000
    result.cpuMicros = cpuMillis * 1000

  let self = getAppFilename()

  suite "finish totals from the launcher":
    test "a finish carries the CPU of grandchildren its root waited for":
      let root = scratchDir("rqtotals")
      defer: removeDir(root)
      let socket = root / "ep" / "d.sock"
      let daemon = startDaemon(root, socket,
        ["--ambient-sample-interval-millis", "0"])
      defer: stopOwned(daemon)
      prerequisite awaitSocket(daemon, socket),
        daemon.startupContext("the daemon did not bind " & socket)
      prerequisite awaitCapture(socket), "capture never came on"
      var env = privateEnv(socket)
      # Profiles off here (they are on by default): this case is about the
      # totals alone, and must find no profile row.
      env["RUNQUOTA_MEASUREMENT"] = "tree-sampling=off,profiles=off"
      let script = quoteShell(self) & " --burn 1 " & quoteShell(root / "a") &
        " & " & quoteShell(self) & " --burn 1 " & quoteShell(root / "b") &
        " & " & quoteShell(self) & " --burn 1 " & quoteShell(root / "c") &
        " & wait"
      let (code, text) = acquire(env, 1000, "totals-fixture", script)
      checkpoint text
      check code == 0
      var burned = 0'i64
      for name in ["a", "b", "c"]:
        burned += readBurn(root / name).cpuMicros
      check burned >= 3_000_000
      let store = stoppedStore(daemon, root)
      let executions = store.readExecutions()
      check executions.len == 1
      if executions.len == 1:
        let row = executions[0]
        checkpoint "cpu user " & $row.cpuUserMillis & " sys " &
          $row.cpuSysMillis & " duration " & $row.durationMillis &
          " peak " & $row.peakRssBytes
        echo "totals: cpu user ", row.cpuUserMillis, " sys ", row.cpuSysMillis,
          " ms, duration ", row.durationMillis, " ms, peak ", row.peakRssBytes
        check row.cpuUserMillis.isSome and row.cpuSysMillis.isSome
        if row.cpuUserMillis.isSome and row.cpuSysMillis.isSome:
          check row.cpuUserMillis.get + row.cpuSysMillis.get >= 3000
        check row.durationMillis >= 1000
        # Tree sampling is off, yet the finish has a peak: `ru_maxrss`.
        check row.peakRssBytes > 0
      # `profiles` is off: totals only, no profile row.
      check store.readCpuProfiles().len == 0

    test "out-of-range totals from a client are stored saturated, not fatal":
      # A peer can put any u64 on the wire. Converting one above
      # `int64.high` to a store integer raised `RangeDefect` in the daemon,
      # so one malformed finish took down the host-wide daemon for every
      # user. Falsifying mutation: a plain `int64(...)` in place of the
      # daemon's saturating conversion -- the daemon dies on the finish and
      # the second session below cannot connect.
      let root = scratchDir("rqtotalsrange")
      defer: removeDir(root)
      let socket = root / "ep" / "d.sock"
      let daemon = startDaemon(root, socket,
        ["--ambient-sample-interval-millis", "0"])
      defer: stopOwned(daemon)
      prerequisite awaitSocket(daemon, socket),
        daemon.startupContext("the daemon did not bind " & socket)
      prerequisite awaitCapture(socket), "capture never came on"
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
      putEnv("RUNQUOTA_SOCKET", socket)
      block:
        var client = connectDefault()
        defer: client.close()
        var session = client.registerSession("totals-range", "0.1.0")
        var request = resourceRequest("totals-range", milliCpu(1000),
          bytes(64'u64 * 1024'u64 * 1024'u64))
        request.commandStatsId = "totals-range"
        var lease = session.requestLease(request)
        check lease.active
        lease.markStarting()
        lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
        lease.finish(outcome = succeeded(),
          totals = FinishTotals(known: true, cpuUserMicros: high(uint64),
            cpuSysMicros: 0'u64, maxRssBytes: high(uint64),
            majorPageFaults: high(uint64), durationMillis: high(uint64)))
        lease.release()
        session.closeSession()
      # The daemon still serves.
      block:
        var client = connectDefault()
        defer: client.close()
        var session = client.registerSession("totals-range-after", "0.1.0")
        session.closeSession()
      check daemon.running
      let store = stoppedStore(daemon, root)
      let executions = store.readExecutions()
      check executions.len == 1
      if executions.len == 1:
        let row = executions[0]
        check row.durationMillis == high(int64)
        check row.peakRssBytes == high(int64)
        check row.majorPageFaults == high(int64)
        # Divided to milliseconds first, so this one fits exactly.
        check row.cpuUserMillis == some(int64(high(uint64) div 1000'u64))

  template curveCase(measurement: string) =
    let root = scratchDir("rqprofile")
    defer: removeDir(root)
    let socket = root / "ep" / "d.sock"
    let daemon = startDaemon(root, socket,
      ["--ambient-sample-interval-millis", "250",
       "--profile-uncontended-pct", "100"])
    defer: stopOwned(daemon)
    prerequisite awaitSocket(daemon, socket),
      daemon.startupContext("the daemon did not bind " & socket)
    prerequisite awaitCapture(socket), "capture never came on"
    var env = privateEnv(socket)
    # BOTH WAYS: with profiles alone, and with tree sampling on as well.
    # The profile-only walk used to read second 10 low (1978 vs 2231
    # milli-CPU) because its interval boundaries drifted a few ms per
    # second behind the launch-relative grid, so the first phase's last
    # ms fell into sample 9; the boundaries are on the grid now and the
    # case must hold without tree sampling's extra readings.
    env["RUNQUOTA_MEASUREMENT"] = measurement
    var script = quoteShell(self) & " --mark " & quoteShell(root / "mark") &
      "; "
    for i in 0 ..< 8:
      script.add(quoteShell(self) & " --burn 10 " &
        quoteShell(root / ("p1-" & $i)) & " & ")
    script.add("wait; ")
    for i in 0 ..< 2:
      script.add(quoteShell(self) & " --burn 20 " &
        quoteShell(root / ("p2-" & $i)) & " & ")
    script.add("wait")
    let (code, text) = acquire(env, 8000, "profile-fixture", script)
    checkpoint text
    check code == 0

    let origin = parseBiggestInt(readFile(root / "mark").strip())
    var burns: seq[Burn] = @[]
    for i in 0 ..< 8: burns.add(readBurn(root / ("p1-" & $i)))
    for i in 0 ..< 2: burns.add(readBurn(root / ("p2-" & $i)))

    let estimates = estimatesJson(socket)
    let store = stoppedStore(daemon, root)
    let profiles = store.readCpuProfiles()
    let executions = store.readExecutions()
    check profiles.len == 1
    check executions.len == 1
    prerequisite profiles.len == 1 and executions.len == 1,
      "no profile or execution was stored"
    let profile = profiles[0]
    let samples = profile.samples
    checkpoint "interval " & $profile.intervalMillis & " samples " & $samples
    echo "profile interval ", profile.intervalMillis, " ms: ", samples
    check profile.intervalMillis == 1000
    check profile.source == "client-tree"

    # The tree's real CPU per second, from the burners' own clocks.
    proc truth(i: int): float64 =
      cpuMilliIn(burns, origin, float64(i) * 1000.0, float64(i + 1) * 1000.0)
    var phase1End = 0'i64
    for i in 0 ..< 8: phase1End = max(phase1End, burns[i].endNs - origin)
    checkpoint "first phase ended at " & $(phase1End div 1_000_000) & " ms"
    # The phase change, from the first burner of the first phase to end
    # to the last of the second to start: the falling and rising edges.
    var edgeStart = high(int64)
    var edgeEnd = phase1End
    for i in 0 ..< 8: edgeStart = min(edgeStart, burns[i].endNs - origin)
    for i in 8 ..< 10: edgeEnd = max(edgeEnd, burns[i].startNs - origin)
    let edge = edgeSeconds(edgeStart div 1_000_000, edgeEnd div 1_000_000)
    checkpoint "phase change from " & $(edgeStart div 1_000_000) & " to " &
      $(edgeEnd div 1_000_000) & " ms: seconds " & $edge
    # DID THE BURNERS GET THEIR CPU, over each one's life and in every
    # window a nominal comparison judges (`nominalStarvation` says why
    # both)? If so, the nominal curve is what ran; otherwise it is not,
    # and comparing against it would test the host's load rather than
    # the sampler.
    let nominals = secondNominals(samples.len, phase1End, edge)
    let durationMillis = float64(executions[0].durationMillis)
    let shapeBin = durationMillis / 20.0
    let phaseChangeMillis = float64(phase1End) / 1e6
    let starvation = nominalStarvation(burns, origin, nominals, shapeBin)
    let gotTheirCpu = starvation.len == 0
    # The own-clock shape comparison needs each judged point to be one
    # rate. A point that is not is the host's delivery, and only the
    # per-second comparison still stands in for the nominal curve.
    let clockStarved = shapeClockStarvation(burns, origin, durationMillis,
      phaseChangeMillis)
    let stoodIn =
      if clockStarved.len == 0:
        "the per-second and shape comparisons against the burners' own " &
          "clocks above stand in for it"
      else:
        "the per-second comparison against the burners' own clocks above " &
          "stands in for it"
    let starvedReason = starvation &
      ", so the host did not give the tree " &
      "8 then 2 idle CPUs; " & stoodIn
    checkpoint "worst burner wall/CPU " &
      formatFloat(worstBurnerStretch(burns), ffDecimal, 3)

    # Every full second but the boundary seconds: within 10% of the real
    # use (perSecondMisses says which are boundary seconds and why).
    var truths: seq[float64] = @[]
    for i in 0 ..< samples.len: truths.add(truth(i))
    let (mismatches, compared) = perSecondMisses(samples, truths, edge)
    checkpoint "against the burners' own CPU: " & $mismatches
    check mismatches.len == 0
    # Not vacuous: the phase change leaves most of a ~30 s run compared.
    # Counted by the comparison itself, so a skip rule that swallowed
    # the run fails here and not only in the deterministic case.
    checkpoint "seconds compared " & $compared
    check compared >= 20

    # Against the nominal curve, the seconds wholly inside each phase --
    # when that is the curve that ran.
    var nominalMisses: seq[string] = @[]
    if gotTheirCpu:
      nominalMisses = nominalSecondMisses(samples, nominals)
    else:
      echo "SKIPPED the nominal-curve comparison: ", starvedReason
    checkpoint "against the nominal curve: " & $nominalMisses
    check nominalMisses.len == 0
    # And the curve spans the run: ~30 s, CPU-time totals ~120 s.
    check samples.len >= 29
    let row = executions[0]
    check row.cpuUserMillis.isSome
    if row.cpuUserMillis.isSome:
      check within(float64(row.cpuUserMillis.get +
        row.cpuSysMillis.get(0)), 120_000.0, 0.10)

    # The daemon folded it into the key's learned shape.
    checkpoint $estimates
    var found = false
    for entry in estimates["cpu_estimates"]:
      if not entry["key"].getStr.endsWith("profile-fixture"):
        continue
      found = true
      check entry["profiles_folded"].getInt == 1
      let shape = entry["shape_milli_cpu"]
      check shape.kind == JArray and shape.len == 20
      if shape.kind == JArray and shape.len == 20:
        # Each point against the burners' real CPU over its twentieth of
        # the run (the launcher's duration). Skipped: the first (it holds
        # the launch), the last (the profile's last sample is partial and
        # is stretched to the end), and any point within one profile
        # interval of the phase change, where the profile's one-second
        # resolution blurs a step the clocks see exactly.
        let bin = shapeBin
        let change = float64(phase1End) / 1e6
        var shapeMisses: seq[string] = @[]
        for k in shapeFirstWhole .. shapeLastWhole:
          let lo = bin * float64(k)
          let hi = lo + bin
          if hi > change - 1000.0 and lo < change + 1000.0:
            continue
          let expected = cpuMilliIn(burns, origin, lo, hi)
          if not within(float64(shape[k].getInt), expected, 0.10):
            shapeMisses.add($k & ": " & $shape[k].getInt & " vs " &
              formatFloat(expected, ffDecimal, 0))
        checkpoint "shape against the burners' own CPU: " & $shapeMisses
        if clockStarved.len == 0:
          check shapeMisses.len == 0
        else:
          echo "SKIPPED the shape comparison against the burners' own " &
            "clocks: ", clockStarved
        # And, when the nominal curve is what ran, against that curve.
        if gotTheirCpu:
          var points: seq[int] = @[]
          for point in shape:
            points.add(point.getInt)
          let nominalShape = nominalShapeMisses(points)
          checkpoint "shape against the nominal curve: " & $nominalShape
          check nominalShape.len == 0
        else:
          echo "SKIPPED the nominal-shape comparison: ", starvedReason
      let widths = entry["expected_duration_by_width"]
      check widths.len == 1
      if widths.len == 1:
        check widths[0]["cpu_milli"].getInt == 8000
        check widths[0]["expected_duration_millis"].getInt >= 29_000
    check found

  suite "CPU profiles":
    test "the nominal shape comparison skips the partial last point":
      # A shape of a run that burned the nominal curve: every whole point
      # within 10% of it, and the last point, partial and stretched, 11.8%
      # below 2000. The last four points are those of a real run (runquota
      # aa83259) that failed the comparison on point 19 alone. The
      # comparison must not count that point, or the curve cases pass or
      # fail by where the run ended.
      const observed = [8650, 8010, 7990, 8020, 7980, 7900, 4400, 2010,
        1990, 2000, 1985, 2005, 1995, 2010, 1980, 2000, 1975, 1972, 1975,
        1765]
      check nominalShapeMisses(observed).len == 0
      # Negative control: a whole point outside 10% is still reported.
      var low = observed
      low[18] = 1765
      check nominalShapeMisses(low) == @["18: 1765 vs 2000"]
      var high = observed
      high[3] = 9000
      check nominalShapeMisses(high) == @["3: 9000 vs 8000"]

    test "the per-second comparison skips the seconds of the phase change":
      # A run on a contended host (runquota 34fb3f7c) whose first phase
      # ended at 11106 ms read second 10, inside the falling edge, as 1391
      # against the clocks' 1263 (+10.1%); every other second matched.
      # Second 10 is that run's; the rest of the profile is illustrative,
      # with the clocks 1% above it. Second 10 lies in that run's edge
      # whatever its start: the first phase still burned in it (1263 > 0)
      # and had partly ended before it closed (1263 < 8000).
      const samples = [8650, 7850, 7900, 7950, 8010, 7990, 7930, 7960, 8020,
        7970, 1391, 2180, 1980, 2000, 2010, 1990, 2005, 1995, 2000, 1985,
        2010, 1990, 2000, 2005, 1995, 2000, 1990, 2010, 2000, 2005, 1200]
      var truth: seq[float64] = @[]
      for i in 0 ..< samples.len:
        truth.add(float64(samples[i]) * 1.01)
      truth[10] = 1263.0
      let edge = edgeSeconds(10_040, 11_106)
      check edge == 10 .. 11
      # Seconds 1 to 29 but the edge's two: 27 judged, none missed.
      check perSecondMisses(samples, truth, edge) ==
        (misses: newSeq[string](), compared: 27)
      # Judged with no second excluded, the run fails on second 10 alone,
      # as the suite did.
      check perSecondMisses(samples, truth, 0 .. -1) ==
        (misses: @["10: 1391 vs 1263."], compared: 29)
      # Negative controls: the seconds either side of the edge are still
      # compared.
      var low = samples
      low[9] = 7000
      check perSecondMisses(low, truth, edge).misses ==
        @["9: 7000 vs 8050."]
      var high = samples
      high[12] = 2300
      check perSecondMisses(high, truth, edge).misses ==
        @["12: 2300 vs 2000."]

    test "the nominal comparisons are skipped when the host starved one second":
      # A run on a shared macOS CI host (runquota ad20688): every burner
      # ran within 2% of its CPU over its life (worst 1.020), yet second 20
      # read 1215 against the nominal 2000 and learned-shape point 13 read
      # 1484. The profile matched the burners' own clocks in every second
      # and point; the nominal comparisons failed on those two alone.
      # Modelled here: both second-phase burners lose their core for
      # 400 ms in second 20.
      var burns: seq[Burn] = @[]
      for _ in 0 ..< 8: burns.add(syntheticBurn(5, 10_000))
      for _ in 0 ..< 2: burns.add(syntheticBurn(10_010, 20_000, 20_200, 400))
      check formatFloat(worstBurnerStretch(burns), ffDecimal, 3) == "1.020"
      let nominals = secondNominals(31, 10_005_000_000'i64,
        edgeSeconds(10_005, 10_010))
      var exact: seq[int] = @[]
      for i in 0 ..< 31:
        exact.add(int(cpuMilliIn(burns, 0, float64(i) * 1000.0,
          float64(i + 1) * 1000.0) + 0.5))
      # A profile that read the burners exactly fails the nominal curve on
      # second 20, as that run did: the whole-life ratio alone let it run.
      check nominalSecondMisses(exact, nominals) == @["20: 1200 vs 2000.0"]
      let shapeBin = float64(burns[^1].endNs) / 1e6 / 20.0
      check nominalStarvation(burns, 0, nominals, shapeBin) ==
        "the burners used 1200 of the nominal 2000 milli-CPUs in second 20"
      # Negative controls. Without the stall, the nominal curve is what ran
      # and is compared.
      var steady = burns
      for i in 8 ..< 10: steady[i] = syntheticBurn(10_010, 20_000)
      check nominalStarvation(steady, 0, nominals, shapeBin) == ""
      # The threshold is the whole-life one, 1.05: a second 40 ms short
      # (1920 of 2000) is the nominal curve, one 50 ms short (1900) is not.
      for i in 8 ..< 10: steady[i] = syntheticBurn(10_010, 20_000, 20_200, 40)
      check nominalStarvation(steady, 0, nominals, shapeBin) == ""
      for i in 8 ..< 10: steady[i] = syntheticBurn(10_010, 20_000, 20_200, 50)
      check nominalStarvation(steady, 0, nominals, shapeBin) ==
        "the burners used 1900 of the nominal 2000 milli-CPUs in second 20"
      # The learned shape is judged at its own grain: with no second
      # judged, the same stall is still caught, over point 13 (that run's
      # read 1484).
      var noSeconds: seq[float64] = @[]
      for _ in 0 ..< 31: noSeconds.add(-1.0)
      check nominalStarvation(burns, 0, noSeconds, shapeBin) ==
        "the burners used 1474 of the nominal 2000 milli-CPUs over " &
        "learned-shape point 13"
      # And a whole-life stretch past 1.05 is still reported as such.
      var slow = burns
      for i in 8 ..< 10: slow[i] = syntheticBurn(10_010, 20_000, 20_200, 1600)
      check nominalStarvation(slow, 0, nominals, shapeBin) ==
        "a burner ran 1.08x longer than the CPU it used"

    test "the own-clock shape comparison is skipped when a judged point is not one rate":
      # A smooth run, including one that only has half a core and so stretches
      # 2x the way an idle 4-core host does, is still one rate per point: the
      # comparison runs. A clump of stall inside a judged point is not, and
      # the reason names that point. Whole-life stretch cannot say which is
      # which: the smooth half-core run stretches more than the stalled one.
      proc sliced(startMillis, cpuMillis: int64): Burn =
        result.startNs = startMillis * 1_000_000
        result.clock.add((result.startNs, 0'i64))
        var at = startMillis
        var used = 0'i64
        while used < cpuMillis:
          let step = min(5'i64, cpuMillis - used)
          at += step
          used += step
          result.clock.add((at * 1_000_000, used * 1_000_000))
          if used < cpuMillis:
            at += 5
            result.clock.add((at * 1_000_000, used * 1_000_000))
        result.endNs = at * 1_000_000
        result.cpuMicros = cpuMillis * 1000
      var smooth: seq[Burn] = @[]
      for _ in 0 ..< 8: smooth.add(syntheticBurn(5, 10_000))
      for _ in 0 ..< 2: smooth.add(syntheticBurn(10_010, 20_000))
      let smoothDuration = float64(smooth[^1].endNs) / 1e6
      check shapeClockStarvation(smooth, 0, smoothDuration, 10_005.0) == ""
      var half: seq[Burn] = @[]
      for _ in 0 ..< 8: half.add(sliced(5, 10_000))
      for _ in 0 ..< 2: half.add(sliced(20_010, 20_000))
      let halfStretch = worstBurnerStretch(half)
      check halfStretch > 1.99 and halfStretch < 2.01
      let halfDuration = float64(half[^1].endNs) / 1e6
      # Phase 1 ends when the sliced burners have used 10 s at half speed.
      check shapeClockStarvation(half, 0, halfDuration, 20_005.0) == ""
      var starved = smooth
      for i in 8 ..< 10:
        starved[i] = syntheticBurn(10_010, 20_000, 15_000, 800)
      let starvedDuration = float64(starved[^1].endNs) / 1e6
      let reason = shapeClockStarvation(starved, 0, starvedDuration, 10_005.0)
      check reason.len > 0
      check "learned-shape point" in reason
      check "past 0.10" in reason
      # A 40 ms hole is inside the tolerance: the point is still one rate.
      for i in 8 ..< 10:
        starved[i] = syntheticBurn(10_010, 20_000, 15_000, 40)
      check shapeClockStarvation(starved, 0,
        float64(starved[^1].endNs) / 1e6, 10_005.0) == ""

    test "a tree burning 8 CPUs for 10 s then 2 for 20 s yields that curve (profiles alone)":
      curveCase("profiles=on,tree-sampling=off")

    test "a tree burning 8 CPUs for 10 s then 2 for 20 s yields that curve (with tree sampling)":
      curveCase("profiles=on,tree-sampling=on")

when not (defined(linux) or defined(macosx)):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_finish_totals_and_profiles", "Linux and macOS",
    "the launcher profiles a tree only on Linux (/proc) and macOS (libproc)")
