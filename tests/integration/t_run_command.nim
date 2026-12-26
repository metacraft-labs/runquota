## `runquota run` end to end: the built CLI, a real private `runquotad` on a
## scratch socket, and real child processes.
##
## NO MOCKS, EXCEPT ONE, JUSTIFIED. The Nim compile tests run the real `nim`
## and the real C compiler; the only thing standing in for anything is a
## small `--cc` wrapper script that sleeps a fraction of a second and logs
## when each compile step starts and ends, then runs the real compiler. It
## exists to MEASURE concurrency (a compile of ten tiny modules is otherwise
## over before a sampler could see two of them overlap), and it does not
## change what the compiler does.
##
## The nextest tests run the real cargo, rustc and cargo-nextest (all in the
## development shell; a missing one fails the test rather than skipping it).
## They measure the same way: a `RUSTC_WRAPPER` logs each real compile and
## sleeps one second inside it, and each fixture test logs around a sleep of
## its own. The wrapper runs the real rustc with the real arguments.
##
## The nix test uses a STUB `nix` executable earlier on PATH that records its
## argv. A real `nix build` under a test would depend on the store, the
## daemon and the network, and the contract under test is the command line
## `runquota run` hands to nix, which the stub records exactly.
##
## ISOLATION. Every daemon is started on its own socket inside a fresh 0700
## directory with `RUNQUOTA_ENDPOINT_SCOPE=private`, every CLI call gets that
## endpoint in its environment, and only processes this file started are
## stopped (the daemon, through its `Process`). Nothing touches the host
## endpoint.
##
## WHAT IS DELIBERATELY NOT HERE: `--cap` enforcement. On Linux it is in
## `t_priority_enforcement`, which needs a cgroup root of its own; on
## Windows (Job Object CPU rate control) it is in
## `tests/integration/t_run_command_windows.nim`. The learned width's rules
## are pinned over plain numbers in `t_learned_width`; here, that a real
## `run` with `profiles` on teaches it and the next `run` without PREF gets
## it -- on a daemon with capture on, which judges the CPU free to the
## runs -- and that on one with capture off, which cannot judge it, the next
## `run` keeps its default. Mutations: `run` not marking its default, or the
## daemon ignoring the mark (the fourth run is granted 4); `run` marking an
## explicit PREF too, or the daemon replacing a range without the mark (the
## explicit run is granted 2 or 1); the daemon not replacing the width at
## either intake, `OfferCandidates` or `RequestLease` (that request is
## granted 4).

import ../support/reasoned_skip

when defined(posix):
  import std/[algorithm, atomics, json, os, osproc, streams, strtabs,
    strutils, unittest]

  import daemon_binary
  import private_daemon_fixture
  from runquota_ipc import endpointForPath
  import runquota_client
  import runquota_core

  const BudgetMilli = 4000

  # THE HOST'S BUSIEST MOMENT, measured by the test itself, independently of
  # the daemon: the busy CPUs over each 100 ms from the kernel's counters
  # (`/proc/stat`, Linux only; elsewhere nothing is measured and -1 is
  # answered). Finer than the daemon's 250 ms samples, so its maximum is at
  # least what the daemon's busiest sample can read.
  var
    busyStop: Atomic[bool]
    busyMaxMilli: Atomic[int]
    busyThread: Thread[int]

  proc cpuCounters(busy, total: var int64): bool =
    ## The aggregate `cpu` line of `/proc/stat`: idle is idle + iowait, and
    ## the total sums the eight fields before the guest times, which are
    ## already counted in user and nice (proc(5)).
    when defined(linux):
      try:
        let fields = readLines("/proc/stat", 1)[0].splitWhitespace()
        if fields.len < 9 or fields[0] != "cpu":
          return false
        total = 0
        for i in 1 .. 8:
          total += parseBiggestInt(fields[i])
        busy = total - parseBiggestInt(fields[4]) - parseBiggestInt(fields[5])
        true
      except CatchableError:
        false
    else:
      false

  proc sampleBusy(hostCpus: int) {.thread.} =
    var lastBusy, lastTotal: int64
    if not cpuCounters(lastBusy, lastTotal):
      return
    {.cast(gcsafe).}:
      while not busyStop.load:
        sleep(100)
        var busy, total: int64
        if not cpuCounters(busy, total):
          return
        if total > lastTotal:
          let milli = int(int64(hostCpus * 1000) * (busy - lastBusy) div
            (total - lastTotal))
          if milli > busyMaxMilli.load:
            busyMaxMilli.store(milli)
        lastBusy = busy
        lastTotal = total

  proc startBusySampler() =
    busyStop.store(false)
    var busy, total: int64
    busyMaxMilli.store(if cpuCounters(busy, total): 0 else: -1)
    createThread(busyThread, sampleBusy, countProcessors())

  proc stopBusySampler(): int =
    ## The most CPUs, in milli-CPUs, the host had busy at once since the
    ## start; -1 when it could not be measured.
    busyStop.store(true)
    joinThread(busyThread)
    busyMaxMilli.load

  type RunResult = tuple[code: int, output: string]

  var
    root: string
    socket: string
    daemon: Process
    baseEnv: StringTableRef

  proc runq(env: StringTableRef; args: openArray[string];
            workDir = ""): RunResult =
    ## The shipped CLI as a process, stderr merged into stdout.
    var process = startProcess(cliPath(), workingDir = workDir, env = env,
      args = args, options = {poStdErrToStdOut})
    defer: process.close()
    let text = process.outputStream.readAll()
    (process.waitForExit(), text)

  proc withVars(env: StringTableRef; pairs: openArray[(string, string)]):
      StringTableRef =
    result = newStringTable(modeCaseSensitive)
    for key, value in env: result[key] = value
    for (key, value) in pairs: result[key] = value

  proc noLeases(): bool =
    ## The file's daemon holds no lease.
    runq(baseEnv, ["leases", "--json"]).output.strip() == "{\"leases\":[]}"

  proc writeScript(path, body: string) =
    writeFile(path, "#!/bin/sh\n" & body)
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

  # One daemon for the whole file, started before the suite and stopped
  # after it (this Nim's unittest has no suite-level setup).
  root = scratchDir("rqrun")
  socket = root / "d.sock"
  baseEnv = privateEnv(socket)
  daemon = launchOwned(root, socket, baseEnv,
    daemonArgs(root, socket, ["--cpu-milli", $BudgetMilli]))

  suite "runquota run":
    # -----------------------------------------------------------------
    # nim_parallel_build_bounded
    # -----------------------------------------------------------------

    proc peakConcurrency(logPath: string): tuple[peak, compiles: int] =
      ## The wrapper logs `+ <ns>` at the start of each C compile and
      ## `- <ns>` at its end; the peak is the deepest overlap.
      var events: seq[(int64, int)] = @[]
      for line in readFile(logPath).splitLines():
        let parts = line.splitWhitespace()
        if parts.len != 2: continue
        let stamp = parseBiggestInt(parts[1])
        if parts[0] == "+":
          events.add((stamp, 1))
          inc result.compiles
        else:
          events.add((stamp, -1))
      # Ends sort before starts on a tie, so back-to-back compiles do not
      # count as overlapping.
      events.sort(proc (a, b: (int64, int)): int =
        if a[0] != b[0]: cmp(a[0], b[0]) else: cmp(a[1], b[1]))
      var depth = 0
      for (_, delta) in events:
        depth += delta
        result.peak = max(result.peak, depth)

    proc compileProject(name: string; runArgs: seq[string];
                        nimExtra: seq[string]): tuple[run: RunResult,
        peak, compiles: int, work: string] =
      ## Ten tiny modules, compiled through the logging `--cc` wrapper.
      let work = root / name
      createDir(work)
      var imports: seq[string] = @[]
      var sum: seq[string] = @[]
      for k in 0 ..< 10:
        writeFile(work / ("m" & $k & ".nim"),
          "proc f" & $k & "*(x: int): int = x * " & $(k + 2) & " + 1\n")
        imports.add "m" & $k
        sum.add "f" & $k & "(1)"
      writeFile(work / "main.nim",
        "import " & imports.join(", ") & "\necho " & sum.join(" + ") & "\n")
      let log = work / "cc.log"
      # The C compiler Nim uses on this platform: clang on macOS (Nim's
      # default there, and the dev shell's `cc`), gcc elsewhere. Not gcc
      # everywhere: on macOS `/usr/bin/gcc` is Apple's `xcrun` stub, which
      # exists but cannot resolve a gcc inside a Nix dev shell, so every
      # compile failed with "tool 'gcc' not found".
      const ccName = when defined(macosx): "clang" else: "gcc"
      let realCc = findExe(ccName)
      prerequisite realCc.len > 0, "no " & ccName & " on PATH"
      let wrapper = work / "cc-wrapper.sh"
      writeScript(wrapper,
        "case \" $* \" in\n" &
        "  *\" -c \"*)\n" &
        "    echo \"+ $(date +%s%N)\" >> '" & log & "'\n" &
        "    sleep 0.3\n" &
        "    '" & realCc & "' \"$@\"; rc=$?\n" &
        "    echo \"- $(date +%s%N)\" >> '" & log & "'\n" &
        "    exit $rc ;;\n" &
        "  *) exec '" & realCc & "' \"$@\" ;;\n" &
        "esac\n")
      var args = runArgs
      args.add ["nim", "c", "--hints:off", "--verbosity:0",
        "--nimcache:" & work / "nc", "--out:" & work / "main",
        "--cc:" & ccName, "--" & ccName & ".exe:" & wrapper,
        "--" & ccName & ".linkerexe:" & wrapper]
      args.add nimExtra
      args.add work / "main.nim"
      let run = runq(baseEnv, args, workDir = work)
      let measured = peakConcurrency(log)
      (run, measured.peak, measured.compiles, work)

    test "nim_parallel_build_bounded: nim c under a 3-slot " &
        "grant never runs more than 3 C compiles at once":
      let bounded = compileProject("bounded", @["run", "--width", "3", "--"],
        @[])
      checkpoint bounded.run.output
      check bounded.run.code == 0
      check bounded.compiles >= 8
      check bounded.peak <= 3
      # Not vacuous: the fan-out really reached the bound.
      check bounded.peak >= 2
      # The build produced a working program: sum over k of (k+2)+1 = 75.
      let ran = execCmdEx(quoteShell(bounded.work / "main"))
      check ran.exitCode == 0
      check ran.output.strip() == "75"

    test "nim_parallel_build_bounded (control): without the " &
        "adapter the same build exceeds 3":
      let control = compileProject("control",
        @["run", "--width", "3", "--adapter", "none", "--"],
        @["--parallelBuild:8"])
      checkpoint control.run.output
      check control.run.code == 0
      check control.peak > 3

    test "a --parallelBuild the user set too wide is capped to the grant":
      let capped = compileProject("capped", @["run", "--width", "3", "--"],
        @["--parallelBuild:8"])
      checkpoint capped.run.output
      check capped.run.code == 0
      check capped.peak <= 3

    # -----------------------------------------------------------------
    # nextest_compile_and_tests_bounded
    # -----------------------------------------------------------------

    proc nextestWorkspace(name: string; crates: int): tuple[
        dir, compileLog, testLog: string, env: StringTableRef] =
      ## A workspace of `crates` independent library crates, each with one
      ## test that logs `+`/`-` around a 0.8 s sleep, and a `RUSTC_WRAPPER`
      ## that logs each real compile (not cargo's `-vV` and target-info
      ## probes) and sleeps one second inside it. A fresh directory per
      ## call, so every run compiles from nothing.
      let dir = root / name
      createDir(dir)
      result.dir = dir
      result.compileLog = dir / "compile.log"
      result.testLog = dir / "test.log"
      var members: seq[string] = @[]
      for k in 0 ..< crates:
        let crate = "c" & $k
        members.add "\"" & crate & "\""
        createDir(dir / crate / "src")
        writeFile(dir / crate / "Cargo.toml",
          "[package]\nname = \"" & crate & "\"\nversion = \"0.1.0\"\n" &
          "edition = \"2021\"\n\n[lib]\npath = \"src/lib.rs\"\n")
        writeFile(dir / crate / "src" / "lib.rs",
          "pub fn f() -> u32 { " & $(k + 1) & " }\n\n" &
          "#[test]\nfn marks() {\n" &
          "    use std::io::Write;\n" &
          "    let log = std::env::var(\"RQ_TEST_LOG\").unwrap();\n" &
          "    let mark = |c: &str| {\n" &
          "        let n = std::time::SystemTime::now()\n" &
          "            .duration_since(std::time::UNIX_EPOCH).unwrap()\n" &
          "            .as_nanos();\n" &
          "        let mut f = std::fs::OpenOptions::new().create(true)\n" &
          "            .append(true).open(&log).unwrap();\n" &
          "        // One write per line: `writeln!` on a File issues a\n" &
          "        // write per piece, and six tests append at once.\n" &
          "        f.write_all(format!(\"{} {}\\n\", c, n).as_bytes())\n" &
          "            .unwrap();\n" &
          "    };\n" &
          "    mark(\"+\");\n" &
          "    std::thread::sleep(std::time::Duration::from_millis(800));\n" &
          "    mark(\"-\");\n" &
          "    assert_eq!(f(), " & $(k + 1) & ");\n" &
          "}\n")
      writeFile(dir / "Cargo.toml", "[workspace]\nresolver = \"2\"\n" &
        "members = [" & members.join(", ") & "]\n")
      let wrapper = dir / "rustc-wrapper.sh"
      writeScript(wrapper,
        "case \" $* \" in\n" &
        "  *\" --crate-name ___ \"*) exec \"$@\" ;;\n" &
        "  *\" --crate-name \"*)\n" &
        "    echo \"+ $(date +%s%N)\" >> '" & result.compileLog & "'\n" &
        "    sleep 1\n" &
        "    \"$@\"; rc=$?\n" &
        "    echo \"- $(date +%s%N)\" >> '" & result.compileLog & "'\n" &
        "    exit $rc ;;\n" &
        "  *) exec \"$@\" ;;\n" &
        "esac\n")
      # `CARGO_BUILD_JOBS` and nextest's own variables are dropped so the
      # host's settings cannot stand in for the bound under test; each test
      # sets cargo's job count itself (`nextestRun`'s `envExtra`).
      var env = newStringTable(modeCaseSensitive)
      for key, value in baseEnv.pairs:
        if key notin ["CARGO_BUILD_JOBS", "NEXTEST_TEST_THREADS",
            "NEXTEST_BUILD_JOBS"]:
          env[key] = value
      result.env = env.withVars({"RUSTC_WRAPPER": wrapper,
        "CARGO_HOME": dir / "cargo-home",
        "CARGO_TARGET_DIR": dir / "target",
        "CARGO_TERM_COLOR": "never",
        "CARGO_INCREMENTAL": "0",
        "RQ_TEST_LOG": result.testLog})

    proc nextestRun(name: string; runArgs: seq[string];
                    nextestExtra: seq[string] = @[];
                    envExtra: seq[(string, string)] = @[]): tuple[
        run: RunResult, compilePeak, compiles, testPeak, tests: int] =
      ## Six crates under `runquota <runArgs> cargo nextest run
      ## <nextestExtra> --offline --workspace`, and the peak of each phase.
      prerequisite findExe("cargo").len > 0, "cargo is not on PATH (it " &
        "is in the development shell; run the suite from `nix develop`)"
      prerequisite findExe("cargo-nextest").len > 0, "cargo-nextest is " &
        "not on PATH (it is in the development shell; run the suite from " &
        "`nix develop`)"
      let ws = nextestWorkspace(name, 6)
      var args = runArgs
      args.add ["cargo", "nextest", "run"]
      args.add nextestExtra
      args.add ["--offline", "--workspace"]
      let run = runq(ws.env.withVars(envExtra), args, workDir = ws.dir)
      let compiled = peakConcurrency(ws.compileLog)
      let tested = peakConcurrency(ws.testLog)
      (run, compiled.peak, compiled.compiles, tested.peak, tested.compiles)

    test "nextest_compile_and_tests_bounded: cargo nextest run under a " &
        "2-slot grant never runs more than 2 compiles, nor 2 tests, at once":
      # The T2 bound covers the whole command: nextest first builds the
      # test binaries with cargo's own job count, then runs the tests.
      # `CARGO_BUILD_JOBS=6` makes cargo's own job count wider than the
      # grant on any host, so only the adapter's `--build-jobs` can keep
      # the compile at 2 (the CLI flag outranks the variable).
      let bounded = nextestRun("nextest-bounded",
        @["run", "--width", "2", "--"], @[], @[("CARGO_BUILD_JOBS", "6")])
      checkpoint bounded.run.output
      check bounded.run.code == 0
      check bounded.compiles >= 6
      check bounded.tests == 6
      check bounded.compilePeak <= 2
      check bounded.testPeak <= 2
      # Not vacuous: both phases really reached the bound.
      check bounded.compilePeak >= 2
      check bounded.testPeak >= 2

    test "nextest_compile_and_tests_bounded (control): a tests-only " &
        "bound (-j 2) leaves the compile wider than 2":
      # What the adapter inserted before it bounded the compile: `-j` is
      # nextest's test count and nothing else. The fixture can exceed the
      # grant, so the bounded case above measures the adapter.
      # `CARGO_BUILD_JOBS=6` stands in for cargo's default of one job per
      # CPU, so the control holds on a host with 2 CPUs too, exactly as in
      # the bounded case above.
      let control = nextestRun("nextest-control",
        @["run", "--width", "2", "--adapter", "none", "--"], @["-j", "2"],
        @[("CARGO_BUILD_JOBS", "6")])
      checkpoint control.run.output
      check control.run.code == 0
      check control.tests == 6
      check control.testPeak <= 2
      check control.compilePeak > 2

    test "a --build-jobs the user set too wide is capped to the grant":
      let capped = nextestRun("nextest-capped",
        @["run", "--width", "2", "--"], @["--build-jobs", "16"],
        @[("CARGO_BUILD_JOBS", "16")])
      # `CARGO_BUILD_JOBS=16` as well: an adapter that deleted the user's
      # flag instead of capping it would leave cargo at 16 and fail here.
      checkpoint capped.run.output
      check capped.run.code == 0
      check capped.compiles >= 6
      check capped.tests == 6
      check capped.compilePeak <= 2
      check capped.testPeak <= 2
      # Not vacuous: the capped flag still let the compile reach the grant.
      check capped.compilePeak >= 2
      check capped.testPeak >= 2

    # -----------------------------------------------------------------
    # nix_build_gets_granted_cores
    # -----------------------------------------------------------------

    proc nixStub(name: string): tuple[env: StringTableRef, record: string] =
      ## A directory with a `nix` that writes its argv, one word per line,
      ## to a file and exits with $STUB_EXIT (default 0).
      let bin = root / name
      createDir(bin)
      let record = bin / "argv.txt"
      writeScript(bin / "nix",
        "printf '%s\\n' \"$@\" > '" & record & "'\n" &
        "exit \"${STUB_EXIT:-0}\"\n")
      (baseEnv.withVars({"PATH": bin & ":" & getEnv("PATH")}), record)

    proc recorded(path: string): string =
      readFile(path).strip().splitLines().join(" ")

    test "nix_build_gets_granted_cores: nix build is invoked " &
        "with --max-jobs 1 --cores equal to the grant":
      let stub = nixStub("nixstub1")
      let result = runq(stub.env, ["run", "--width", "4", "--", "nix",
        "build", ".#x"])
      checkpoint result.output
      check result.code == 0
      check recorded(stub.record) == "build --max-jobs 1 --cores 4 .#x"

    test "a --cores the user set is capped, not replaced; nix-build too":
      let stub = nixStub("nixstub2")
      check runq(stub.env, ["run", "--width", "4", "--", "nix", "build",
        "--cores", "64", ".#x"]).code == 0
      check recorded(stub.record) == "build --max-jobs 1 --cores 4 .#x"
      check runq(stub.env, ["run", "--width", "4", "--", "nix", "build",
        "--cores", "2", ".#x"]).code == 0
      check recorded(stub.record) == "build --max-jobs 1 --cores 2 .#x"

    test "no daemon is not an error: the command runs unchanged":
      let stub = nixStub("nixstub3")
      let env = stub.env.withVars({
        "RUNQUOTA_SOCKET": root / "nobody-listens.sock"})
      let result = runq(env, ["run", "--width", "4", "--", "nix", "build",
        ".#x"])
      checkpoint result.output
      check result.code == 0
      check recorded(stub.record) == "build .#x"

    # -----------------------------------------------------------------
    # Lease lifecycle, exit codes, arguments
    # -----------------------------------------------------------------

    test "the child sees its lease; afterwards the daemon holds none":
      let rq = quoteShell(cliPath())
      let during = runq(baseEnv,
        ["run", "--width", "3", "--stats-key", "test/lease-visible", "--",
         "sh", "-c", rq & " leases --json; echo width=$RUNQUOTA_RUN_WIDTH"])
      checkpoint during.output
      check during.code == 0
      check "\"cpu_milli\":3000" in during.output
      check "\"state\":\"running\"" in during.output
      check "\"command_stats_id\":\"test/lease-visible\"" in during.output
      check "width=3" in during.output
      let after = runq(baseEnv, ["leases", "--json"])
      check after.output.strip() == "{\"leases\":[]}"

    # -----------------------------------------------------------------
    # --expect-mem: an expected peak for a key with no learned figure
    # -----------------------------------------------------------------

    proc leaseOf(output, statsKey: string): JsonNode =
      ## The entry of `runquota leases --json` (printed by the command
      ## inside the run) whose stats key is `statsKey`, or nil.
      for line in output.splitLines():
        if not line.startsWith("{\"leases\""): continue
        for lease in parseJson(line)["leases"]:
          if lease["command_stats_id"].getStr() == statsKey:
            return lease
      nil

    proc learnedMemoryOf(statsKey: string): BiggestInt =
      ## The daemon's learned admission figure for `statsKey`, or -1 when it
      ## has no row for it.
      result = -1
      let text = runq(baseEnv, ["estimates", "--json"]).output
      for row in parseJson(text.strip())["estimates"]:
        if row["command_stats_id"].getStr() == statsKey:
          return row["conservative_memory_bytes"].getBiggestInt()

    test "--expect-mem sizes a key with no history, and still sizes it " &
        "once the key has a learned figure":
      const Key = "test/expect-mem-fresh"
      const Hint = 3'u64 * 1024'u64 * 1024'u64 * 1024'u64
      const Reservation = 128 * 1024 * 1024
      let rq = quoteShell(cliPath())
      check learnedMemoryOf(Key) == -1
      # THE FIRST RUN: no learned row, so the hint is the effective memory.
      # The command also holds ~300 MB in one process (`tail` keeps the
      # whole newline-free stream as its last line), so the row the run
      # teaches is above the 128 MiB reservation, and the second run below
      # shows the hint winning over that learned figure.
      let first = runq(baseEnv,
        ["run", "--expect-mem", "3G", "--stats-key", Key, "--",
         "sh", "-c", rq & " leases --json; " &
           "head -c 300000000 /dev/zero | tail -n 1 > /dev/null"])
      checkpoint first.output
      check first.code == 0
      let fresh = leaseOf(first.output, Key)
      check not fresh.isNil
      if not fresh.isNil:
        check fresh["resources"]["memory_bytes"].getBiggestInt() ==
          BiggestInt(Hint)
        check fresh["expected_memory_bytes"].getBiggestInt() ==
          BiggestInt(Hint)
        check fresh["expected_memory_applied"].getBool()
      # Two more runs of the same command: a learned figure needs three
      # runs of the key to agree (the second-largest peak of its recent
      # runs), so one run teaches none.
      for _ in 1 .. 2:
        let teach = runq(baseEnv,
          ["run", "--expect-mem", "3G", "--stats-key", Key, "--",
           "sh", "-c", "head -c 300000000 /dev/zero | tail -n 1 > /dev/null"])
        checkpoint teach.output
        check teach.code == 0
      # THE SECOND RUN: the key now has a learned row, and the hint still
      # sizes admission (operator decision 2026-12-10: an explicit
      # declaration wins over the learned figure; the learned figure keeps
      # setting the cap). Mutation: the old "ignored once the key has
      # history" admits at the learned figure.
      let learned = learnedMemoryOf(Key)
      checkpoint "learned conservative_memory_bytes: " & $learned
      check learned > 0
      let second = runq(baseEnv,
        ["run", "--expect-mem", "5GiB", "--stats-key", Key, "--",
         "sh", "-c", rq & " leases --json"])
      checkpoint second.output
      check second.code == 0
      let known = leaseOf(second.output, Key)
      check not known.isNil
      if not known.isNil:
        check known["resources"]["memory_bytes"].getBiggestInt() ==
          BiggestInt(5'u64 * Hint div 3'u64)
        check known["expected_memory_bytes"].getBiggestInt() ==
          BiggestInt(5'u64 * Hint div 3'u64)
        check known["expected_memory_applied"].getBool()

    test "without --expect-mem a lease records no expected peak":
      let rq = quoteShell(cliPath())
      let result = runq(baseEnv,
        ["run", "--stats-key", "test/expect-mem-none", "--",
         "sh", "-c", rq & " leases --json"])
      checkpoint result.output
      check result.code == 0
      let lease = leaseOf(result.output, "test/expect-mem-none")
      check not lease.isNil
      if not lease.isNil:
        check lease["expected_memory_bytes"].getBiggestInt() == 0
        check not lease["expected_memory_applied"].getBool()
        check lease["resources"]["memory_bytes"].getBiggestInt() ==
          128 * 1024 * 1024

    test "--verbose names the expected peak sent":
      let result = runq(baseEnv,
        ["run", "-v", "--expect-mem", "512M", "--stats-key",
         "test/expect-mem-verbose", "--", "true"])
      checkpoint result.output
      check result.code == 0
      check "expected peak 536870912 bytes (512.0 MiB) sent" in result.output

    test "--state-dependent-peak reaches the lease, and its absence does not":
      # The flag's whole effect is on the daemon's grant (the cap's basis),
      # which `libs/runquota_daemon/tests` and
      # `tests/integration/t_rqm_state_dependent_peak.nim` pin; here it is
      # that the CLI sends it at all. Mutation: `run` not setting
      # `withStateDependentPeak` leaves `state_dependent_peak` false.
      let rq = quoteShell(cliPath())
      let marked = runq(baseEnv,
        ["run", "--state-dependent-peak", "--stats-key", "test/state-dep",
         "--", "sh", "-c", rq & " leases --json"])
      checkpoint marked.output
      check marked.code == 0
      let markedLease = leaseOf(marked.output, "test/state-dep")
      check not markedLease.isNil
      if not markedLease.isNil:
        check markedLease["state_dependent_peak"].getBool()
      let plain = runq(baseEnv,
        ["run", "--stats-key", "test/state-dep-none",
         "--", "sh", "-c", rq & " leases --json"])
      checkpoint plain.output
      check plain.code == 0
      let plainLease = leaseOf(plain.output, "test/state-dep-none")
      check not plainLease.isNil
      if not plainLease.isNil:
        check not plainLease["state_dependent_peak"].getBool()

    test "--expect-mem refuses zero, fractions, signs and junk with exit 2":
      for bad in ["0", "1.5G", "-1G", "1 G", "lots", ""]:
        let result = runq(baseEnv, ["run", "--expect-mem", bad, "--", "true"])
        checkpoint bad & ": " & result.output
        check result.code == 2
        check "--expect-mem takes a size" in result.output
      check runq(baseEnv, ["run", "--expect-mem"]).code == 2

    test "the lease is released when the command fails too":
      check runq(baseEnv, ["run", "--", "sh", "-c", "exit 5"]).code == 5
      check runq(baseEnv, ["leases", "--json"]).output.strip() ==
        "{\"leases\":[]}"

    test "the child's exit status is the exit status, signals as 128+N":
      check runq(baseEnv, ["run", "--", "sh", "-c", "exit 7"]).code == 7
      check runq(baseEnv, ["run", "--", "sh", "-c", "exit 200"]).code == 200
      check runq(baseEnv, ["run", "--", "sh", "-c", "kill -TERM $$"]).code ==
        143
      check runq(baseEnv, ["run", "--", "sh", "-c", "kill -KILL $$"]).code ==
        137
      let missing = runq(baseEnv, ["run", "--", "no-such-command-runq"])
      check missing.code == 127

    test "SIGTERM sent to the wrapper reaches the command, and its " &
        "status comes back":
      # The wrapper pid is the one THIS test started; nothing else is
      # signalled. The command traps TERM, says so, and exits 42.
      var wrapper = startProcess(cliPath(), env = baseEnv,
        args = ["run", "--width", "1", "--", "sh", "-c",
          "trap 'echo got-term; exit 42' TERM; " &
          "while :; do sleep 0.1; done"],
        options = {poStdErrToStdOut})
      defer: wrapper.close()
      # Wait until the lease is running, so the command exists and has
      # installed its trap (the trap is the first thing the script does,
      # and the daemon is told "running" after the launch).
      var seen = false
      for _ in 0 ..< 300:
        if "\"state\":\"running\"" in runq(baseEnv,
            ["leases", "--json"]).output:
          seen = true
          break
        sleep(50)
      check seen
      sleep(300)
      wrapper.terminate()
      let text = wrapper.outputStream.readAll()
      let code = wrapper.waitForExit(30_000)
      checkpoint text
      check code == 42
      check "got-term" in text
      check runq(baseEnv, ["leases", "--json"]).output.strip() ==
        "{\"leases\":[]}"

    test "the session group from the environment is joined":
      let rq = quoteShell(cliPath())
      let result = runq(baseEnv.withVars({
          "RUNQUOTA_SESSION": "runq-test:1",
          "RUNQUOTA_SESSION_PRIORITY": "high"}),
        ["run", "--width", "1", "--", "sh", "-c", rq & " status --json"])
      checkpoint result.output
      check result.code == 0
      check "\"name\":\"runq-test:1\"" in result.output
      check "\"priority\":\"high\"" in result.output

    test "a width range is negotiated down to what the budget grants":
      let result = runq(baseEnv, ["run", "--width", "1:16", "--", "sh", "-c",
        "echo width=$RUNQUOTA_RUN_WIDTH"])
      checkpoint result.output
      check result.code == 0
      check "width=" & $(BudgetMilli div 1000) in result.output

    test "a fixed width the budget cannot grant fails and runs nothing":
      let marker = root / "must-not-exist"
      let result = runq(baseEnv, ["run", "--width", "16", "--", "sh", "-c",
        "touch '" & marker & "'"])
      checkpoint result.output
      check result.code == 1
      check "exceeds machine CPU budget" in result.output
      check not fileExists(marker)

    test "--cap that cannot be enforced runs the command and says so":
      # Placement off: the cap cannot be enforced, and the command must run
      # anyway, with the gap on stderr. Enforcement itself is tested in
      # `t_priority_enforcement`, on a cgroup root of its own.
      let marker = root / "cap-ran"
      var env = newStringTable(modeCaseSensitive)
      for key, value in baseEnv.pairs: env[key] = value
      env["RUNQUOTA_CGROUP_ROOT"] = "off"
      let result = runq(env, ["run", "--cap", "--", "sh", "-c",
        "touch '" & marker & "'"])
      checkpoint result.output
      check result.code == 0
      when defined(macosx):
        # macOS has no hard CPU cap for a process tree: `--cap` is a stated
        # platform limit (`run_command`, "a platform limit"), not a warning
        # STRICT would turn into a refusal, so it offers no STRICT way out.
        check "runquota run: --cap not enforced: " in result.output
        check "RUNQUOTA_CGROUP_ROOT=off" in result.output
        check "macOS has no cgroups and no hard CPU cap for a process tree" in
          result.output
        check "a platform limit: the width is booked, the tree is not held " &
          "to it, and the command runs also under RUNQUOTA_STRICT" in
          result.output
        check "Set RUNQUOTA_STRICT=1 to refuse instead." notin result.output
      else:
        check "warning: --cap not enforced: " in result.output
        check "RUNQUOTA_CGROUP_ROOT=off" in result.output
        check "the width is booked, but the command's tree is not held to it" in
          result.output
        check "Set RUNQUOTA_STRICT=1 to refuse instead." in result.output
      check fileExists(marker)
      check noLeases()

    # --cap UNDER RUNQUOTA_STRICT (`capNotEnforced`), one case per place in
    # `run_command`: refused before the command starts (its marker is never
    # made), exit 1, the lease given back (none is left), the reason and the
    # way out named. With a working cgroup nothing changes: that is
    # `t_priority_enforcement` and the systemd-unit proof of this change.

    # macOS: the same run is a platform limit, said, and the command runs
    # under STRICT too (`docs/book-isonim/content/usage_guide/cli.md`, the
    # `--cap` row: "also under `RUNQUOTA_STRICT`").
    const strictNoTargetCase =
      when defined(macosx):
        "STRICT, --cap on macOS: a platform limit, said; the command runs"
      else:
        "STRICT, --cap with no cgroup target: refused, no lease left"

    test strictNoTargetCase:
      # Mutation: the check before the launch removed (the command runs).
      let marker = root / "cap-strict-ran"
      let env = withVars(baseEnv, [("RUNQUOTA_CGROUP_ROOT", "off"),
        ("RUNQUOTA_STRICT", "1")])
      let result = runq(env, ["run", "--cap", "--", "sh", "-c",
        "touch '" & marker & "'"])
      checkpoint result.output
      when defined(macosx):
        # Mutation: the STRICT refusal applied on macOS (exit 1, no run).
        check result.code == 0
        check "runquota run: --cap not enforced: " in result.output
        check "and the command runs also under RUNQUOTA_STRICT" in
          result.output
        check "; not running the command. " notin result.output
        check fileExists(marker)
      else:
        check result.code == StrictRefusalExitCode
        check "RUNQUOTA_STRICT is set and --cap cannot be enforced: " in
          result.output
        check "RUNQUOTA_CGROUP_ROOT=off" in result.output
        check "; not running the command. " in result.output
        check "run without --cap" in result.output
        check not fileExists(marker)
      check noLeases()

    test "STRICT, --cap inside a jobserver bridge's tree: refused":
      # Mutation: the refusal inside the bridge removed (the command runs
      # at the bridge's tokens).
      let marker = root / "cap-bridge-ran"
      let env = withVars(baseEnv, [("RUNQUOTA_STRICT", "1")])
      let result = runq(env, ["jobserver", "--width", "2", "--", cliPath(),
        "run", "--cap", "--", "sh", "-c", "touch '" & marker & "'"])
      checkpoint result.output
      check result.code == StrictRefusalExitCode
      check "RUNQUOTA_STRICT is set and --cap cannot be enforced: the " &
        "command runs inside a jobserver bridge's tree" in result.output
      check "Run it outside the bridge, or without --cap." in result.output
      check not fileExists(marker)
      check noLeases()

    test "--cap inside a jobserver bridge's tree, not STRICT: runs, warned":
      let marker = root / "cap-bridge-warned"
      let result = runq(baseEnv, ["jobserver", "--width", "2", "--",
        cliPath(), "run", "--cap", "--", "sh", "-c", "touch '" & marker & "'"])
      checkpoint result.output
      check result.code == 0
      check "warning: --cap not enforced: the command runs inside a " &
        "jobserver bridge's tree" in result.output
      check fileExists(marker)
      check noLeases()

    test "--cap with no daemon: STRICT refuses, else runs and says so":
      # STRICT has refused before the --cap line (`unleasedFallback`).
      # Mutation: the --cap line with no daemon removed (the second case).
      let absent = withVars(baseEnv, [("RUNQUOTA_SOCKET",
        root / "no-daemon.sock")])
      let marker = root / "cap-nodaemon-ran"
      let strict = runq(withVars(absent, [("RUNQUOTA_STRICT", "1")]),
        ["run", "--cap", "--", "sh", "-c", "touch '" & marker & "'"])
      checkpoint strict.output
      check strict.code == StrictRefusalExitCode
      check "not running the command" in strict.output
      check not fileExists(marker)
      let plain = runq(absent, ["run", "--cap", "--", "sh", "-c",
        "touch '" & marker & "'"])
      checkpoint plain.output
      check plain.code == 0
      check "--cap not enforced: no daemon answered" in plain.output
      check fileExists(marker)

    test "bad arguments exit 2":
      check runq(baseEnv, ["run", "--width", "0", "--", "true"]).code == 2
      check runq(baseEnv, ["run", "--width", "6:2", "--", "true"]).code == 2
      check runq(baseEnv, ["run", "--adapter", "nosuch", "--", "true"]).code ==
        2
      check runq(baseEnv, ["run", "--width", "2"]).code == 2
      check runq(baseEnv, ["run", "--bogus", "--", "true"]).code == 2

    test "--adapter list names every adapter":
      let result = runq(baseEnv, ["run", "--adapter", "list"])
      check result.code == 0
      for name in ["nim", "go", "nextest", "nix", "pnpm", "yarn",
          "playwright", "npm"]:
        check name in result.output

    # Templates because they check ("Checks in a helper", tests/README.md).
    template teachTwoBusy(env: StringTableRef; key: string) =
      ## Three runs granted the whole 4-slot budget (`--width 1:4`) that
      ## keep two CPUs busy for 4 s, with `profiles` on: the daemon records
      ## each run's peak from the CPU profile `run` sends only then.
      let busy = "timeout 4 sh -c 'while :; do :; done' & " &
        "timeout 4 sh -c 'while :; do :; done' & wait"
      for i in 1 .. 3:
        let teach = runq(env, ["run", "--width", "1:4", "--stats-key", key,
          "--", "sh", "-c", busy & "; echo width=$RUNQUOTA_RUN_WIDTH"])
        checkpoint teach.output
        check teach.code == 0
        check "width=4" in teach.output

    template teachOneBusy(env: StringTableRef; key: string) =
      ## Three runs granted 3 slots (`--width 1:3`) that keep one CPU busy
      ## for 3 s, with `profiles` on. Room left unused then needs 4 CPUs free
      ## of other load, which a shared host has far more often than the 5 a
      ## 4-slot grant would need. A grant of 3 leaves room above a learned
      ## width of 2 as well as 1: a profile sample that reads the loop over
      ## 1.1 CPUs learns 2 slots, which a grant of 2 would leave no room
      ## above.
      let busy = "timeout 3 sh -c 'while :; do :; done'"
      for i in 1 .. 3:
        let teach = runq(env, ["run", "--width", "1:3", "--stats-key", key,
          "--", "sh", "-c", busy & "; echo width=$RUNQUOTA_RUN_WIDTH"])
        checkpoint teach.output
        check teach.code == 0
        check "width=3" in teach.output

    proc learnedOwners(env: StringTableRef; key: string): seq[JsonNode] =
      let estimates = runq(env, ["estimates", "--json"])
      checkpoint estimates.output
      for row in parseJson(estimates.output)["estimates"]:
        if row["command_stats_id"].getStr() == key:
          for owner in row["learned_width"]["owners"]:
            result.add(owner)

    proc defaultWiderThanLearned(): bool =
      ## ANTI-VACUITY: without the learned width, a run is granted the
      ## default PREF capped at the budget's 4 slots. Below 3 logical CPUs
      ## that default is no wider than what is learned, and neither case
      ## below could tell them apart.
      min(countProcessors(), 8) >= 3

    proc roomCanShow(): bool =
      ## A run shows room only when the CPU free to it stayed at least its
      ## grant plus one slot: the teaching runs are granted 3, so they need
      ## 4 CPUs free of other load at their busiest sample. Below 6 logical
      ## CPUs the daemon, the client and the host's own work leave too
      ## little over that for the case to be decided by the rule rather
      ## than by the host's load.
      countProcessors() >= 6

    test "learned_width_used: three runs with CPU free keeping one busy " &
        "make `run` without --width ask for one":
      # The daemon replaces the default PREF of the next request that leaves
      # it to the default with the learned width once a run that had CPU
      # free above its grant left room unused. Judging the free CPU reads
      # the ambient CPU samples the daemon takes only with capture on, so
      # this case runs its own daemon with capture on, sampling every
      # 250 ms. The runs are granted 3 slots, so it needs 4 CPUs free of
      # other load at the busiest sample of a teaching run.
      if not defaultWiderThanLearned():
        skipBecause("this host has fewer than 3 logical CPUs, so the " &
          "default width is no wider than the learned one and the case " &
          "cannot tell them apart")
      if not roomCanShow():
        skipBecause("this host has fewer than 6 logical CPUs, so whether a " &
          "run granted 3 had a slot free above its grant would be decided " &
          "by the host's own load")
      let capRoot = scratchDir("rqrunw")
      let capSocket = capRoot / "d.sock"
      let capEnv = privateEnv(capSocket)
      var args: seq[string]
      for arg in daemonArgs(capRoot, capSocket, ["--cpu-milli", $BudgetMilli,
          "--observation-db", capRoot / "observations.sqlite3",
          "--measurement", "capture=on",
          "--ambient-sample-interval-millis", "250"]):
        # The fixture turns capture off with the older spelling, which wins
        # over `capture=on`; this daemon needs it on.
        if arg != "--no-write-stats": args.add(arg)
      var capDaemon = launchOwned(capRoot, capSocket, capEnv, args)
      defer:
        stopOwned(capDaemon)
        removeDir(capRoot)
      # The endpoint is served before the store is verified, and the
      # sampler starts with capture: wait for it.
      var captureOn = false
      for _ in 0 ..< 600:
        let observed = runq(capEnv, ["observations", "--json"])
        if observed.code == 0 and "\"capture_enabled\":true" in observed.output:
          captureOn = true
          break
        sleep(50)
      check captureOn
      let env = capEnv.withVars({"RUNQUOTA_MEASUREMENT": "profiles=on"})
      let key = "learned-width-one"
      startBusySampler()
      teachOneBusy(env, key)
      let hostBusyMax = stopBusySampler()
      checkpoint "the host's busiest 100 ms while teaching: " &
        $hostBusyMax & " milli-CPUs of " & $(countProcessors() * 1000)
      # A HOST TOO BUSY FOR THE RULE TO SHOW ROOM: a teaching run's own loop
      # plus 4 CPUs free needs the host's busy CPUs at most its CPUs less 4
      # at every sample, with a CPU's slack for the run's own mean read
      # below its loop. Measured by the test, not the daemon, so a daemon
      # that never finds room still fails here on a host quiet enough.
      if hostBusyMax > (countProcessors() - 4) * 1000:
        skipBecause("the host was too busy while the runs were taught: " &
          $hostBusyMax & " milli-CPUs of " & $(countProcessors() * 1000) &
          " busy at once, so no run granted 3 could have had 4 CPUs free")
      else:
        let rq = quoteShell(cliPath())
        let learned = runq(env, ["run", "--stats-key", key, "--", "sh", "-c",
          "echo width=$RUNQUOTA_RUN_WIDTH; " & rq & " leases --json"])
        checkpoint learned.output
        check learned.code == 0
        # One busy CPU, read on a shared host: one slot; two when a sample's
        # interval ran long enough to read over 1.1. Never the default's 4.
        check "width=1" in learned.output or "width=2" in learned.output
        check "\"preferred_width_learned\":true" in learned.output
        var shown = false
        var free = 0
        for owner in learnedOwners(env, key):
          shown = shown or (owner["known"].getBool() and
            owner["room_shown"].getBool())
          for run in owner["runs"]:
            if run["free_above_grant"].getBool(): inc free
        check shown
        check free >= 1
        # A REPRODUCIBLE BUILD ENGINE'S OFFER gets the same width: a candidate
        # of `OfferCandidates` marked the same way, under the same launcher
        # name and owner. Mutation: not replacing the width at that intake
        # grants the candidate the budget's 4 slots.
        # The library reads the endpoint policy from this process's
        # environment, as the CLI reads it from its own: the private policy
        # the fixture gives every client, for this connection only.
        var saved: seq[(string, string, bool)]
        for name, value in capEnv:
          saved.add((name, getEnv(name), existsEnv(name)))
          putEnv(name, value)
        defer:
          for (name, value, present) in saved:
            if present: putEnv(name, value) else: delEnv(name)
        var client = connect(endpointForPath(capSocket))
        var session = client.registerSession("runquota run", "test")
        var request = resourceRequest("offer", milliCpu(4000),
          bytes(1'u64 shl 27)).withWidthRange(milliCpu(1000),
          milliCpu(4000)).withPreferredDefault()
        request.commandStatsId = key
        var offered = session.offerCandidates([toCandidate(1'u64, request)])
        check offered.len == 1
        check offered[0].lease.active and not offered[0].queued
        checkpoint "offered width: " & $offered[0].lease.resources.cpu.value
        check offered[0].lease.resources.cpu.value <= 2000'u32
        offered[0].lease.release()
        # A PLAIN `RequestLease` carrying the mark gets it too: `run` and the
        # offer above both reach the daemon as `OfferCandidates`, so this is
        # the one check of the other intake. Mutation: not replacing the
        # width there grants this request the budget's 4 slots.
        var direct = session.requestLease(request)
        checkpoint "requested width: " & $direct.resources.cpu.value
        check direct.active
        check direct.resources.cpu.value <= 2000'u32
        direct.release()
        session.closeSession()
        client.close()
        # An explicit PREF is never replaced.
        let explicit = runq(env, ["run", "--width", "1:4", "--stats-key", key,
          "--", "sh", "-c", "echo width=$RUNQUOTA_RUN_WIDTH"])
        checkpoint explicit.output
        check "width=4" in explicit.output

    test "with capture off, runs are not judged and `run` keeps its default":
      # The suite's daemon runs with capture off, as a host does by default:
      # it takes no ambient samples, so it cannot judge whether a run had
      # the CPU it was granted. The same three runs are recorded and their
      # width is known, but none shows room left unused, and the next `run`
      # without --width is granted the default. Mutation: taking an
      # unjudged run as having free CPU narrows it as in the case above.
      if not defaultWiderThanLearned():
        skipBecause("this host has fewer than 3 logical CPUs, so the " &
          "default width is no wider than the learned one and the case " &
          "cannot tell them apart")
      let env = baseEnv.withVars({"RUNQUOTA_MEASUREMENT": "profiles=on"})
      let key = "learned-width-unjudged"
      teachTwoBusy(env, key)
      let rq = quoteShell(cliPath())
      let fourth = runq(env, ["run", "--stats-key", key, "--", "sh", "-c",
        "echo width=$RUNQUOTA_RUN_WIDTH; " & rq & " leases --json"])
      checkpoint fourth.output
      check fourth.code == 0
      # The default: the host's logical CPUs, at most 8, within the
      # budget's 4 slots.
      let defaultWidth = min(min(countProcessors(), 8), BudgetMilli div 1000)
      check ("width=" & $defaultWidth) in fourth.output
      check "\"preferred_width_learned\":false" in fourth.output
      check "\"preferred_width_learned\":true" notin fourth.output
      var known = false
      for owner in learnedOwners(env, key):
        known = known or owner["known"].getBool()
        check not owner["room_shown"].getBool()
        for run in owner["runs"]:
          check not run["free_above_grant"].getBool()
      check known

    test "a parent run's recorded peak includes its sub-lease's tree":
      # The parent's launcher reads its own descendants, and a nested `run`
      # (a sub-lease of the parent) and the command it starts are among
      # them. So the CPU a sub-lease's tree uses is in the parent's profile,
      # and the width learned for the parent covers it. The parent's own
      # shell is idle: a recorded peak above one slot can only be the
      # child's two busy loops. Mutation: a launcher that read only the
      # root's own CPU records the idle shell (a peak near 0).
      let env = baseEnv.withVars({"RUNQUOTA_MEASUREMENT": "profiles=on"})
      let rq = quoteShell(cliPath())
      let busy = "timeout 4 sh -c 'while :; do :; done' & " &
        "timeout 4 sh -c 'while :; do :; done' & wait"
      let nested = runq(env, ["run", "--width", "1:4", "--stats-key",
        "nested-parent", "--", "sh", "-c", rq & " run --width 2 " &
        "--stats-key nested-child -- sh -c " & quoteShell(busy)])
      checkpoint nested.output
      check nested.code == 0
      let estimates = runq(env, ["estimates", "--json"])
      checkpoint estimates.output
      var parentPeak = -1
      for row in parseJson(estimates.output)["estimates"]:
        if row["command_stats_id"].getStr() == "nested-parent":
          for owner in row["learned_width"]["owners"]:
            for run in owner["runs"]:
              parentPeak = max(parentPeak, run["peak_milli"].getInt())
      checkpoint "parent peak: " & $parentPeak
      check parentPeak > 1100
  stopOwned(daemon)
  removeDir(root)
else:
  platformUnavailable(
    "t_run_command", "POSIX",
    "its fixtures drive a private runquotad over a Unix-domain socket and POSIX process APIs; the Windows named-pipe daemon has its own tests (t_run_command_windows)")
