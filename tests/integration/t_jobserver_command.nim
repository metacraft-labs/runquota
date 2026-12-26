## `runquota jobserver` end to end: the built CLI, a real private `runquotad`
## on a scratch socket, and the real jobserver clients -- cargo and rustc,
## GNU make 4.4 and ninja 1.13 -- building real projects.
##
## NO MOCKS, EXCEPT ONE, JUSTIFIED. Concurrency is measured through small
## logging wrappers: a `RUSTC_WRAPPER` for cargo, and recipe commands for
## make and ninja, that write `+ <ns>` when a job starts and `- <ns>` when it
## ends, and sleep long enough for jobs to overlap. A build of tiny crates is
## otherwise over before two compiles could be seen running together. The
## wrapper runs the real rustc with the real arguments; it holds the job's
## token while it sleeps exactly as a slow compile would.
##
## ONE TEST HOOK, JUSTIFIED. `job_control_without_a_guard` sets
## `RUNQUOTA_TEST_FAIL_GROUP_GUARD=1`, which makes the bridge skip starting
## its guard process. The case under test is a failed fork of that guard,
## and no test can make that one fork fail without failing others (a
## process limit would refuse the command's own fork too); skipping it
## leaves exactly the state a failed fork leaves.
##
## ONE PRELOADED SHIM, JUSTIFIED. `stop_after_bg_is_followed` preloads
## `tests/support/delay_sigcont_shim.c` (built here from source) into the
## bridge, delaying the return of its kill(-group, SIGCONT). The defect it
## guards against is an ordering inside the bridge (stop reports cleared
## after the command is continued) that loses only when the command's next
## stop is reported within microseconds; nothing outside the bridge can
## widen that window, and the shim changes nothing but the timing.
##
## THE TEST BINARY AS A HELPER. With `RQJS_HELPER=setsid-sleep` in its
## environment this binary starts a session of its own (`setsid`) and sleeps:
## a daemon a command leaves behind, made without a `setsid(1)` tool, which
## macOS does not ship. With `RQJS_HELPER=tty-reader` it reads the terminal
## as a process that never reaps its children does. Only commands under test
## get that variable.
##
## ISOLATION. Every daemon is started on its own socket inside a fresh 0700
## directory with `RUNQUOTA_ENDPOINT_SCOPE=private`, every CLI call gets that
## endpoint in its environment, and cargo gets a `CARGO_HOME` of its own and
## `--offline` (the fixture crates have no dependencies). Only processes this
## file started are signalled: the daemons, through their `Process`, and in
## the crash test the one command the bridge it started launched, by the pid
## the daemon reports for that lease.
##
## THE TOOLS ARE PREREQUISITES, NOT OPTIONS. cargo, rustc, make and ninja are
## in the development shell (`flake.nix`); a test that cannot find one fails
## rather than skips, since a skip here would read as a bridge that works.

when defined(posix):
  import std/[algorithm, json, monotimes, os, osproc, posix, sequtils,
    streams, strtabs, strutils, times, unittest]

  import runquota_client
  import daemon_binary
  import private_daemon_fixture

  const HelperVar = "RQJS_HELPER"
  if getEnv(HelperVar) == "setsid-sleep":
    discard setsid()
    sleep(300_000)
    quit(0)
  if getEnv(HelperVar) == "tty-reader":
    # A reader that never reaps a child (unlike a shell, whose `wait`
    # reaps every child), so a zombie its exec'ing parent left stays in
    # its process group: after `RQJS_DELAY_MS`, twenty reads of the
    # terminal, each failure named.
    try:
      sleep(parseInt(getEnv("RQJS_DELAY_MS", "0")))
    except ValueError:
      discard
    for _ in 1 .. 20:
      let fd = posix.open("/dev/tty", O_RDONLY)
      if fd < 0:
        echo "ERR open ", $strerror(errno)
        continue
      var b: char
      let got = posix.read(fd, addr b, 1)
      let failure = errno
      discard posix.close(fd)
      if got >= 0:
        echo "READ"
        break
      echo "ERR ", $strerror(failure)
    echo "X-DONE"
    quit(0)

  type CliResult = tuple[code: int, output: string]

  proc withVars(env: StringTableRef; pairs: openArray[(string, string)]):
      StringTableRef =
    result = newStringTable(modeCaseSensitive)
    for key, value in env: result[key] = value
    for (key, value) in pairs: result[key] = value

  proc runq(env: StringTableRef; args: openArray[string];
            workDir = ""): CliResult =
    ## The shipped CLI as a process, stderr merged into stdout. A `--json`
    ## answer comes from stdout alone, through the shared fixture: a warning
    ## of the CLI on stderr is not part of the document.
    if "--json" in args:
      return cli(env, args)
    var process = startProcess(cliPath(), workingDir = workDir, env = env,
      args = args, options = {poStdErrToStdOut})
    defer: process.close()
    let text = process.outputStream.readAll()
    (process.waitForExit(), text)

  type Daemon = object
    root, socket: string
    env: StringTableRef
    process: Process
    stopped: bool

  proc runqWithin(env: StringTableRef; args: openArray[string];
                  seconds: int; daemon: var Daemon): CliResult =
    ## As `runq`, but a run still going after `seconds` is ended by
    ## stopping `daemon` -- the daemon THIS test started, which every
    ## waiting client then loses -- and reads as exit -1. Used where the
    ## defect under test is a client waiting forever on the daemon.
    var process = startProcess(cliPath(), env = env, args = args,
      options = {poStdErrToStdOut})
    defer: process.close()
    let deadline = getMonoTime() + initDuration(seconds = seconds)
    while process.running and getMonoTime() < deadline:
      sleep(50)
    let timedOut = process.running
    if timedOut:
      stopOwned(daemon.process)
      daemon.stopped = true
    let text = process.outputStream.readAll()
    let code = process.waitForExit(30_000)
    ((if timedOut: -1 else: code), text)

  proc writeScript(path, body: string) =
    writeFile(path, "#!/bin/sh\n" & body)
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

  proc peakConcurrency(logPath: string): tuple[peak, jobs: int] =
    ## The deepest overlap of `+ ns` / `- ns` intervals. Ends sort before
    ## starts on a tie, so back-to-back jobs do not count as overlapping.
    if not fileExists(logPath): return
    var events: seq[(int64, int)] = @[]
    for line in readFile(logPath).splitLines():
      let parts = line.splitWhitespace()
      if parts.len != 2: continue
      let stamp = parseBiggestInt(parts[1])
      if parts[0] == "+":
        events.add((stamp, 1))
        inc result.jobs
      else:
        events.add((stamp, -1))
    events.sort(proc (a, b: (int64, int)): int =
      if a[0] != b[0]: cmp(a[0], b[0]) else: cmp(a[1], b[1]))
    var depth = 0
    for (_, delta) in events:
      depth += delta
      result.peak = max(result.peak, depth)

  proc requireTool(name: string): string =
    result = findExe(name)
    prerequisite result.len > 0, name & " is not on PATH (it is in the " &
      "development shell; run the suite from `nix develop`)"

  proc startDaemon(prefix: string; cpuMilli: int): Daemon =
    result.root = scratchDir(prefix)
    result.socket = result.root / "d.sock"
    result.env = privateEnv(result.socket)
    # The bridge's own environment must not carry a parent from whoever
    # runs the suite, nor a jobserver from an enclosing make.
    for key in ["RUNQUOTA_PARENT_LEASE", "RUNQUOTA_JOBSERVER_FIFO",
        "MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS"]:
      result.env.del(key)
    result.process = launchOwned(result.root, result.socket, result.env,
      daemonArgs(result.root, result.socket, ["--cpu-milli", $cpuMilli]))

  proc stop(daemon: var Daemon) =
    if not daemon.stopped:
      stopOwned(daemon.process)
      daemon.stopped = true
    removeDir(daemon.root)

  proc killDaemon(daemon: var Daemon) =
    ## Loses the daemon THIS test started at once: SIGKILL, so its sockets
    ## close under its clients. Stopped politely, it would first wait for
    ## the leases it holds to end, and nothing would be lost.
    daemon.process.kill()
    discard daemon.process.waitForExit(10_000)
    stopOwned(daemon.process)
    daemon.stopped = true

  proc noLeases(daemon: Daemon): bool =
    runq(daemon.env, ["leases", "--json"]).output.strip() == "{\"leases\":[]}"

  # -------------------------------------------------------------------
  # The cargo fixture
  # -------------------------------------------------------------------

  proc cargoWorkspace(dir: string; crates: int; log: string): string =
    ## A workspace of `crates` independent library crates and a
    ## `RUSTC_WRAPPER` that logs each real compile (not cargo's `-vV` and
    ## target-info probes) and sleeps one second inside it. Returns the
    ## wrapper's path.
    createDir(dir)
    var members: seq[string] = @[]
    for k in 0 ..< crates:
      let name = "c" & $k
      members.add "\"" & name & "\""
      createDir(dir / name / "src")
      writeFile(dir / name / "Cargo.toml",
        "[package]\nname = \"" & name & "\"\nversion = \"0.1.0\"\n" &
        "edition = \"2021\"\n\n[lib]\npath = \"src/lib.rs\"\n")
      writeFile(dir / name / "src" / "lib.rs",
        "pub fn f" & $k & "() -> u32 { " & $(k + 1) & " }\n")
    writeFile(dir / "Cargo.toml", "[workspace]\nresolver = \"2\"\n" &
      "members = [" & members.join(", ") & "]\n")
    result = dir / "rustc-wrapper.sh"
    writeScript(result,
      "case \" $* \" in\n" &
      "  *\" --crate-name ___ \"*) exec \"$@\" ;;\n" &
      "  *\" --crate-name \"*)\n" &
      "    echo \"+ $(date +%s%N)\" >> '" & log & "'\n" &
      "    sleep 1\n" &
      "    \"$@\"; rc=$?\n" &
      "    echo \"- $(date +%s%N)\" >> '" & log & "'\n" &
      "    exit $rc ;;\n" &
      "  *) exec \"$@\" ;;\n" &
      "esac\n")

  proc cargoEnv(base: StringTableRef; dir, wrapper: string):
      StringTableRef =
    base.withVars({"RUSTC_WRAPPER": wrapper,
      "CARGO_HOME": dir / "cargo-home",
      "CARGO_TARGET_DIR": dir / "target",
      "CARGO_TERM_COLOR": "never",
      "CARGO_INCREMENTAL": "0"})

  suite "runquota jobserver":
    discard requireTool("cargo")
    discard requireTool("rustc")
    discard requireTool("make")
    discard requireTool("ninja")

    # -----------------------------------------------------------------
    # cargo_peak_equals_lease_slots
    # -----------------------------------------------------------------

    test "cargo_peak_equals_lease_slots: 16 independent crates under a " &
        "4-slot lease never run more than 4 rustc at once, and reach 4":
      var daemon = startDaemon("rqjsc", 8000)
      defer: daemon.stop()
      let work = daemon.root / "ws"
      let log = daemon.root / "rustc.log"
      let wrapper = cargoWorkspace(work, 16, log)
      let run = runq(cargoEnv(daemon.env, work, wrapper),
        ["jobserver", "--width", "4", "--verbose", "--",
         "cargo", "build", "--offline", "--workspace"], workDir = work)
      checkpoint run.output
      check run.code == 0
      let measured = peakConcurrency(log)
      check measured.jobs == 16
      # EXACTLY the lease: three tokens plus cargo's implicit one. Serving
      # N tokens for N slots would let a fifth rustc in.
      check measured.peak == 4
      check "lease 1 width 4, 3 tokens" in run.output
      # cargo gave every token back.
      check "returned 3 of 3 tokens" in run.output
      check daemon.noLeases()

    # -----------------------------------------------------------------
    # nested_bridge_does_not_wait_on_host
    # -----------------------------------------------------------------

    test "nested_bridge_does_not_wait_on_host: with a host budget of 4, " &
        "four 1-slot parents each running a bridged cargo build all finish":
      # The four parents fill the host budget. A bridge that asked the host
      # ledger for its own lease would wait for capacity only the parents
      # can release, and the parents wait for their bridges: a deadlock,
      # which this test turns into a failure by its bounded wait.
      var daemon = startDaemon("rqjsn", 4000)
      defer: daemon.stop()
      let log = daemon.root / "rustc.log"
      var parents: seq[Process] = @[]
      for p in 0 ..< 4:
        let work = daemon.root / ("ws" & $p)
        let wrapper = cargoWorkspace(work, 3, log)
        parents.add startProcess(cliPath(), workingDir = work,
          env = cargoEnv(daemon.env, work, wrapper),
          args = ["acquire", "--cpu", "1000", "--mem", "1GiB", "--",
            cliPath(), "jobserver", "--verbose", "--", "cargo", "build",
            "--offline", "--workspace"],
          options = {poStdErrToStdOut})
      # Bounded: the four builds take about 3-4 s each when they run side
      # by side; 120 s is far beyond that on a loaded host and far below
      # the suite's per-binary bound.
      let deadline = getMonoTime() + initDuration(seconds = 120)
      var finished = true
      for parent in parents:
        while parent.running and getMonoTime() < deadline:
          sleep(100)
        if parent.running: finished = false
      if not finished:
        # Ending the daemon THIS TEST started is what ends every client
        # waiting on it; nothing else is signalled.
        stopOwned(daemon.process)
        daemon.stopped = true
      var outputs = ""
      for parent in parents:
        let code = parent.waitForExit(30_000)
        let text = parent.outputStream.readAll()
        outputs.add "--- exit " & $code & "\n" & text
        check code == 0
        parent.close()
      checkpoint outputs
      check finished
      # Each bridge took a sub-lease of its own parent, one slot wide, so
      # each cargo ran one rustc at a time and the host never ran more than
      # its budget.
      check outputs.count("of parent lease") == 4
      check outputs.count("width 1, 0 tokens") == 4
      let measured = peakConcurrency(log)
      check measured.jobs == 12
      check measured.peak <= 4
      if finished:
        check daemon.noLeases()

    # -----------------------------------------------------------------
    # make_and_ninja_bounded
    # -----------------------------------------------------------------

    proc makeProject(dir, log: string; jobs: int) =
      createDir(dir)
      var targets: seq[string] = @[]
      for k in 1 .. jobs: targets.add "t" & $k
      writeFile(dir / "Makefile",
        "T := " & targets.join(" ") & "\n" &
        "all: $(T)\n" &
        "$(T):\n" &
        "\t@echo \"+ $$(date +%s%N)\" >> '" & log & "'; sleep 0.5; " &
        "echo \"- $$(date +%s%N)\" >> '" & log & "'\n" &
        ".PHONY: all $(T)\n")

    proc ninjaProject(dir, log: string; jobs: int) =
      createDir(dir)
      var text = "rule s\n  command = echo \"+ $$(date +%s%N)\" >> '" &
        log & "'; sleep 0.5; echo \"- $$(date +%s%N)\" >> '" & log &
        "'; touch $out\n"
      for k in 1 .. jobs:
        text.add "build o" & $k & ": s\n"
      writeFile(dir / "build.ninja", text)

    test "make_and_ninja_bounded: make -j, make -j8 and ninja under a " &
        "3-slot lease stay at 3 jobs":
      var daemon = startDaemon("rqjsm", 8000)
      defer: daemon.stop()
      for (name, argv) in [("make-j", @["make", "-j"]),
          ("make-j8", @["make", "-j8"]),
          ("make", @["make"]),
          ("ninja", @["ninja"]),
          ("ninja-j8", @["ninja", "-j", "8"])]:
        let dir = daemon.root / name
        let log = dir & ".log"
        if argv[0] == "make": makeProject(dir, log, 8)
        else: ninjaProject(dir, log, 8)
        var args = @["jobserver", "--width", "3", "--verbose", "--"]
        args.add argv
        let run = runq(daemon.env, args, workDir = dir)
        checkpoint name & ":\n" & run.output
        check run.code == 0
        let measured = peakConcurrency(log)
        check measured.jobs == 8
        check measured.peak == 3
        check "returned 2 of 2 tokens" in run.output
      check daemon.noLeases()

    test "make_and_ninja_bounded (control): the same make -j8 with no " &
        "bridge runs 8 at once, so the fixture can exceed 3":
      let dir = getTempDir() / ("rqjs-ctl-" & $getCurrentProcessId())
      let log = dir & ".log"
      makeProject(dir, log, 8)
      defer:
        removeDir(dir)
        removeFile(log)
      let env = cleanEnvironment()
      for key in ["MAKEFLAGS", "MFLAGS"]: env.del(key)
      var process = startProcess(requireTool("make"), workingDir = dir,
        env = env, args = ["-j8"], options = {poStdErrToStdOut})
      let code = process.waitForExit()
      process.close()
      check code == 0
      check peakConcurrency(log).peak > 3

    # -----------------------------------------------------------------
    # tokens_returned_on_child_crash
    # -----------------------------------------------------------------

    test "tokens_returned_on_child_crash: killing the command ends what " &
        "it left, removes the jobserver and releases the lease":
      var daemon = startDaemon("rqjsk", 4000)
      defer: daemon.stop()
      let dir = daemon.root / "crash"
      createDir(dir)
      let pids = dir / "pids"
      # Eight recipes that record their pid and then sit on their token;
      # make holds the other tokens for them. Killing make with SIGKILL
      # leaves the recipes orphaned and still running.
      writeFile(dir / "Makefile",
        "T := t1 t2 t3 t4 t5 t6 t7 t8\nall: $(T)\n$(T):\n" &
        "\t@echo $$$$ >> '" & pids & "'; " &
        "exec sleep 300 </dev/null >/dev/null 2>&1\n.PHONY: all $(T)\n")
      var bridge = startProcess(cliPath(), workingDir = dir, env = daemon.env,
        args = ["jobserver", "--width", "4", "--verbose", "--", "make"],
        options = {poStdErrToStdOut})
      defer: bridge.close()
      # The command's pid, as the daemon recorded it for the lease.
      var child = 0
      var fifoDir = ""
      let until = getMonoTime() + initDuration(seconds = 60)
      while child == 0 and getMonoTime() < until:
        let leases = parseJson(runq(daemon.env, ["leases", "--json"]).output)
        for lease in leases["leases"]:
          if lease["state"].getStr() == "running":
            child = lease["child_process_id"].getInt()
        sleep(50)
      prerequisite child > 0, "the bridge's lease never reported a child"
      # Four recipes start (four slots); wait until all have.
      while getMonoTime() < until and
          (not fileExists(pids) or readFile(pids).splitLines().len < 5):
        sleep(50)
      let recipePids = readFile(pids).strip().splitLines()
      check recipePids.len == 4
      # The one process signalled: the command the bridge THIS test started
      # launched, by the pid the daemon holds for that lease.
      check kill(Pid(child), SIGKILL) == 0
      let code = bridge.waitForExit(60_000)
      let text = bridge.outputStream.readAll()
      checkpoint text
      check code == 137
      for line in text.splitLines():
        if " tokens at " in line:
          fifoDir = line.split(" tokens at ")[1].split(": ")[0].parentDir
      check fifoDir.len > 0
      check not dirExists(fifoDir)
      check "ended what the command left in its group" in text
      # What make left behind is gone with it. (The recipes write nothing to
      # the bridge's output, so a bridge that left them running still exits
      # and this check, not the read of its output, is what fails.)
      for pid in recipePids:
        let recipe = Pid(parseInt(pid.strip()))
        let alive = kill(recipe, 0) == 0
        check not alive
        when defined(linux):
          if alive and readFile("/proc/" & $recipe & "/cmdline").startsWith(
              "sleep\x00300"):
            # Only under a defect: the recipe THIS test's make started and
            # recorded, still running; not left for the host.
            discard kill(recipe, SIGKILL)
      # And every slot is back: the whole budget is grantable at once
      # (`acquire` without --benchmark does not wait).
      check daemon.noLeases()
      let full = runq(daemon.env, ["acquire", "--cpu", "4000", "--mem",
        "1GiB", "--", "true"])
      checkpoint full.output
      check full.code == 0

    test "a nested bridge's slots go back to its parent when its " &
        "command is killed":
      var daemon = startDaemon("rqjsp", 4000)
      defer: daemon.stop()
      let rq = quoteShell(cliPath())
      # Inside one 4-slot parent: a bridge whose command kills itself, then
      # a second bridge that must get all four slots of the parent again.
      # Bounded: a bridge that asked the host instead of the parent would
      # wait forever behind its own parent.
      let run = runqWithin(daemon.env, ["acquire", "--cpu", "4000", "--mem",
        "1GiB", "--", "sh", "-c",
        rq & " jobserver --width 4 --verbose -- sh -c 'kill -KILL $$'; " &
        "echo first=$?; " &
        rq & " jobserver --width 4 --verbose -- true; echo second=$?"], 60,
        daemon)
      checkpoint run.output
      check run.code == 0
      check "first=137" in run.output
      check "second=0" in run.output
      check run.output.count("width 4, 3 tokens") == 2
      check run.output.count("of parent lease 1") == 2
      check daemon.noLeases()

    # -----------------------------------------------------------------
    # Environment, joining, fallbacks
    # -----------------------------------------------------------------

    test "the command gets MAKEFLAGS, CARGO_MAKEFLAGS and no parent lease":
      var daemon = startDaemon("rqjse", 4000)
      defer: daemon.stop()
      let run = runq(daemon.env.withVars({
          "MAKEFLAGS": " -k -j9 --jobserver-auth=fifo:/nonexistent"}),
        ["jobserver", "--width", "2", "--", "sh", "-c",
         "echo \"MF=[$MAKEFLAGS]\"; echo \"CMF=[$CARGO_MAKEFLAGS]\"; " &
         "echo \"PL=[${RUNQUOTA_PARENT_LEASE-unset}]\"; " &
         "echo \"W=[$RUNQUOTA_RUN_WIDTH]\"; " &
         "test -p \"$RUNQUOTA_JOBSERVER_FIFO\" && echo fifo-ok"])
      checkpoint run.output
      check run.code == 0
      check "fifo-ok" in run.output
      check "PL=[unset]" in run.output
      check "W=[2]" in run.output
      var fifo = ""
      for line in run.output.splitLines():
        if line.startsWith("MF=["):
          check line.startsWith("MF=[ -k -j2 --jobserver-auth=fifo:")
          check "/nonexistent" notin line
          fifo = line[line.find("fifo:") + 5 .. ^2]
        if line.startsWith("CMF=["):
          check line.startsWith("CMF=[ -k -j2 --jobserver-auth=fifo:")
      check fifo.len > 0
      check not fileExists(fifo)

    test "a bridge inside a bridge joins its jobserver and takes no lease":
      var daemon = startDaemon("rqjsj", 4000)
      defer: daemon.stop()
      let rq = quoteShell(cliPath())
      let run = runq(daemon.env, ["jobserver", "--width", "3", "--verbose",
        "--", "sh", "-c",
        rq & " jobserver --verbose -- sh -c " &
        "'echo inner=$RUNQUOTA_RUN_WIDTH; " & rq & " leases --json'"])
      checkpoint run.output
      check run.code == 0
      check "joining the jobserver at" in run.output
      check "inner=3" in run.output
      check run.output.count("\"id\":") == 1

    test "a stale RUNQUOTA_PARENT_LEASE falls back to a host lease":
      var daemon = startDaemon("rqjss", 4000)
      defer: daemon.stop()
      # A bare id names no daemon run (a launcher older than run ids wrote
      # it): refused before the id is even looked up, since it may be a
      # lease of another run.
      let run = runq(daemon.env.withVars({"RUNQUOTA_PARENT_LEASE": "999"}),
        ["jobserver", "--width", "2", "--verbose", "--", "true"])
      checkpoint run.output
      check run.code == 0
      check "cannot be used" in run.output
      check "parent lease 999 names no daemon run" in run.output
      check "width 2, 1 tokens" in run.output
      # An id of THIS run that names no lease is unknown. The run comes from
      # `runquota status`, which every client may read.
      let status = runq(daemon.env, ["status", "--json"])
      let marker = "\"run_id\":\""
      let at = status.output.find(marker)
      check at >= 0
      let runId = status.output[at + marker.len ..< at + marker.len + 16]
      let unknown = runq(daemon.env.withVars({
          "RUNQUOTA_PARENT_LEASE": "999@" & runId}),
        ["jobserver", "--width", "2", "--verbose", "--", "true"])
      checkpoint unknown.output
      check unknown.code == 0
      check "cannot be used" in unknown.output
      check "parent lease 999 is unknown" in unknown.output

    test "a sub-lease wider than its parent is refused, not fallen back":
      # Without the parent's granted CPU (`RUNQUOTA_PARENT_CPU_MILLI`, which
      # the parent's supervisor exports beside its lease) the minimum is
      # sent as asked, and the daemon refuses one wider than the parent.
      var daemon = startDaemon("rqjsw", 4000)
      defer: daemon.stop()
      let rq = quoteShell(cliPath())
      let marker = daemon.root / "must-not-exist"
      let run = runqWithin(daemon.env, ["acquire", "--cpu", "1000", "--mem",
        "1GiB", "--", "sh", "-c", "env -u RUNQUOTA_PARENT_CPU_MILLI " & rq &
        " jobserver --width 3 -- touch '" & marker & "'; echo inner=$?"],
        60, daemon)
      checkpoint run.output
      check "inner=1" in run.output
      check "exceeds its parent's CPU" in run.output
      check not fileExists(marker)

    test "a minimum wider than its parent is clamped to the parent's grant":
      # With it, the minimum is clamped to the parent's grant: the bridge
      # is a sub-lease of the 1-slot parent at width 1, never a host lease.
      var daemon = startDaemon("rqjsk", 4000)
      defer: daemon.stop()
      let rq = quoteShell(cliPath())
      let run = runqWithin(daemon.env, ["acquire", "--cpu", "1000", "--mem",
        "1GiB", "--", "sh", "-c", rq & " jobserver --verbose --width 3 -- " &
        "sh -c 'echo clamped-width=$RUNQUOTA_RUN_WIDTH'; echo inner=$?"],
        60, daemon)
      checkpoint run.output
      check "inner=0" in run.output
      check "clamped-width=1" in run.output
      check "of parent lease" in run.output

    test "no daemon: the command runs unchanged, with no jobserver":
      let root = scratchDir("rqjs0")
      defer: removeDir(root)
      let env = privateEnv(root / "nobody.sock")
      env.del("MAKEFLAGS")
      let run = runq(env, ["jobserver", "--", "sh", "-c",
        "echo \"MF=[${MAKEFLAGS-unset}]\"; exit 3"])
      checkpoint run.output
      check run.code == 3
      check "MF=[unset]" in run.output

    test "the finish carries the command's CPU totals":
      # The same launcher totals every other finish carries (the wait for
      # the command's root), read back from the daemon's learned CPU
      # estimate for the stats key. Mutation: finish without `totals` and
      # the estimate has seen none.
      var daemon = startDaemon("rqjst", 4000)
      defer: daemon.stop()
      let run = runq(daemon.env, ["jobserver", "--stats-key",
        "test/jobserver-totals", "--", "sh", "-c",
        "i=0; while [ $i -lt 400000 ]; do i=$((i+1)); done"])
      checkpoint run.output
      check run.code == 0
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
      putEnv("RUNQUOTA_SOCKET", daemon.socket)
      var client = connectDefault()
      defer: client.close()
      let estimates = parseJson(client.inspectionJson("estimates"))
      var found = false
      for entry in estimates["cpu_estimates"]:
        if entry["key"].getStr().endsWith("test/jobserver-totals"):
          found = true
          check entry["totals_seen"].getInt() == 1
          check entry["conservative_cpu_millis"].getInt() > 0
      check found

    test "exit statuses and bad arguments":
      var daemon = startDaemon("rqjsx", 4000)
      defer: daemon.stop()
      check runq(daemon.env, ["jobserver", "--", "sh", "-c", "exit 7"]).code ==
        7
      check runq(daemon.env, ["jobserver", "--", "sh", "-c",
        "kill -TERM $$"]).code == 143
      check runq(daemon.env, ["jobserver", "--",
          "no-such-command-rqjs"]).code ==
        127
      check runq(daemon.env, ["jobserver", "--width", "0", "--",
        "true"]).code == 2
      check runq(daemon.env, ["jobserver", "--mem", "0", "--", "true"]).code ==
        2
      check runq(daemon.env, ["jobserver", "--bogus", "--", "true"]).code == 2
      check runq(daemon.env, ["jobserver"]).code == 2
      check daemon.noLeases()

  # -------------------------------------------------------------------
  # Job control, a killed bridge, and the queue wait
  # -------------------------------------------------------------------
  #
  # A REAL TERMINAL, NOT A STAND-IN. Stop, continue and interrupt are what a
  # terminal driver and a job-control shell do to process groups, so these
  # cases run a real `bash` on a real pseudo-terminal (`posix_openpt`), make
  # it the session leader with the terminal as its controlling terminal, and
  # type ^Z and ^C into the master side as a user would. Nothing is mocked.
  #
  # ONLY OUR OWN PROCESSES ARE SIGNALLED: the shell or bridge each case
  # forked, the bridge's own group in the group-kill case (it is the group
  # this test created for it), and, in the clean-up after a failure, the
  # process group of a command a bridge started by this test launched, by
  # the pid the daemon reports for its lease.

  proc posixOpenpt(flags: cint): cint {.importc: "posix_openpt",
    header: "<stdlib.h>".}
  proc grantpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
  proc unlockpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
  proc ptsname(fd: cint): cstring {.importc, header: "<stdlib.h>".}
  proc ioctlInt(fd: cint; request: culong; arg: cint): cint {.
    importc: "ioctl", header: "<sys/ioctl.h>", varargs.}
  var TIOCSCTTY {.importc, header: "<sys/ioctl.h>".}: culong
  proc childExit(status: cint) {.importc: "_exit", header: "<unistd.h>",
    noreturn.}

  type Spawned = object
    pid: Pid
    master: cint   ## the terminal's master side, or -1
    output: string ## everything read from the master so far
    cursor: int    ## where the next `expect` starts looking
    status: cint
    reaped: bool

  proc envList(env: StringTableRef): seq[string] =
    for key, value in env: result.add key & "=" & value

  proc spawnSession(argv: seq[string]; env: StringTableRef;
                    terminal: bool; logPath = ""): Spawned =
    ## Forks `argv` as the leader of a NEW process group: with `terminal`,
    ## of a new session whose controlling terminal is a fresh pty (stdin,
    ## stdout and stderr all on it); without, of a group of its own with
    ## stdin on /dev/null and its output in `logPath`. Everything the child
    ## needs is built before the fork; after it the child only makes system
    ## calls.
    result.master = -1
    var slaveName = ""
    if terminal:
      result.master = posixOpenpt(O_RDWR or O_NOCTTY)
      prerequisite result.master >= 0, "posix_openpt failed"
      prerequisite grantpt(result.master) == 0 and
        unlockpt(result.master) == 0, "cannot unlock the pty"
      slaveName = $ptsname(result.master)
      discard fcntl(result.master, F_SETFD, FD_CLOEXEC)
      discard fcntl(result.master, F_SETFL,
        fcntl(result.master, F_GETFL) or O_NONBLOCK)
    let program = if argv[0].isAbsolute: argv[0] else: findExe(argv[0])
    prerequisite program.len > 0, argv[0] & " is not on PATH"
    let argvC = allocCStringArray(argv)
    let envC = allocCStringArray(envList(env))
    defer:
      deallocCStringArray(argvC)
      deallocCStringArray(envC)
    let slaveC = slaveName.cstring
    let logC = logPath.cstring
    let master = result.master
    let pid = fork()
    if pid == 0:
      if terminal:
        discard setsid()
        let slave = posix.open(slaveC, O_RDWR)
        if slave < 0: childExit(126)
        discard ioctlInt(slave, TIOCSCTTY, 0)
        discard dup2(slave, 0)
        discard dup2(slave, 1)
        discard dup2(slave, 2)
        if slave > 2: discard posix.close(slave)
        discard posix.close(master)
      else:
        discard setpgid(0, 0)
        let null = posix.open("/dev/null", O_RDONLY)
        discard dup2(null, 0)
        let log = posix.open(logC, O_WRONLY or O_CREAT or O_TRUNC,
          Mode(0o600))
        discard dup2(log, 1)
        discard dup2(log, 2)
      discard execve(program.cstring, argvC, envC)
      childExit(127)
    prerequisite pid > 0, "fork failed"
    result.pid = pid

  proc pump(session: var Spawned; millis: int) =
    ## Reads whatever the terminal has for up to `millis`.
    if session.master < 0:
      sleep(millis)
      return
    var pfd = TPollfd(fd: session.master, events: POLLIN)
    if poll(addr pfd, 1, cint(millis)) <= 0:
      return
    var buffer: array[4096, char]
    while true:
      let got = posix.read(session.master, addr buffer[0], buffer.len)
      if got <= 0: break
      for i in 0 ..< got: session.output.add buffer[i]

  proc expect(session: var Spawned; needle: string; seconds: int): bool =
    ## Whether `needle` appears in the terminal output after the cursor
    ## within `seconds`; moves the cursor past it.
    let deadline = getMonoTime() + initDuration(seconds = seconds)
    while true:
      let at = session.output.find(needle, session.cursor)
      if at >= 0:
        session.cursor = at + needle.len
        return true
      if getMonoTime() >= deadline: return false
      session.pump(50)

  proc send(session: Spawned; text: string) =
    discard posix.write(session.master, text.cstring, text.len)

  proc awaitExit(session: var Spawned; seconds: int): bool =
    ## Whether the forked process exited within `seconds` (its status in
    ## `status`), reading the terminal meanwhile so it never blocks on it.
    let deadline = getMonoTime() + initDuration(seconds = seconds)
    while not session.reaped:
      var status: cint
      let waited = waitpid(session.pid, status, WNOHANG)
      if waited == session.pid:
        session.status = status
        session.reaped = true
      elif getMonoTime() >= deadline:
        return false
      else:
        session.pump(50)
    session.pump(50)
    true

  proc finish(session: var Spawned) =
    ## Ends the forked process if it is still there, and closes the pty.
    ##
    ## The master is closed BEFORE the blocking wait. On macOS a session
    ## leader that exits with output still queued on its terminal waits in
    ## the tty close for that output to drain, and nothing reads the master
    ## any more, so a wait with the master open never returns (seen on macOS:
    ## a SIGKILLed bash sat in state `E` for two hours). Closing the master
    ## hangs the terminal up and discards the queue; Linux discards it at
    ## exit anyway.
    if session.master >= 0:
      discard posix.close(session.master)
      session.master = -1
    if not session.reaped and session.pid > 0:
      discard kill(session.pid, SIGKILL)
      var status: cint
      discard waitpid(session.pid, status, 0)
      session.reaped = true

  proc runningLeases(daemon: Daemon): seq[JsonNode] =
    let leases = parseJson(runq(daemon.env, ["leases", "--json"]).output)
    for lease in leases["leases"]:
      if lease["state"].getStr() == "running":
        result.add lease

  proc awaitRunningLease(daemon: Daemon; seconds = 60): int =
    ## The pid of the command a running lease reports, once there is one.
    let deadline = getMonoTime() + initDuration(seconds = seconds)
    while getMonoTime() < deadline:
      for lease in daemon.runningLeases():
        let child = lease{"child_process_id"}.getInt()
        if child > 0: return child
      sleep(50)

  proc endLeaseGroups(daemon: Daemon) =
    ## Clean-up after a failure only: SIGKILL to the process group of every
    ## command a bridge this test started still runs (the bridge put each
    ## in a group of its own, whose id is the command's pid), and SIGKILL
    ## to the command itself, for a command that has no group of its own.
    try:
      for lease in daemon.runningLeases():
        let child = lease{"child_process_id"}.getInt()
        if child > 0:
          discard kill(Pid(-child), SIGKILL)
          # A command left in its bridge's group (an orphaned background
          # bridge does not give it one of its own) is not in the group
          # named by its pid, so it is killed by pid too; its bridge, which
          # waits for it, then ends.
          discard kill(Pid(child), SIGKILL)
    except CatchableError:
      discard

  proc processGone(pid: int): bool =
    ## Gone or a zombie: a reaped-later zombie runs nothing.
    if kill(Pid(pid), 0) != 0: return true
    when defined(linux):
      try:
        let stat = readFile("/proc/" & $pid & "/stat")
        let state = stat[stat.rfind(')') + 2]
        return state == 'Z'
      except IOError, OSError:
        return true
    else:
      false

  const PsTool = when defined(macosx): "/bin/ps" else: "ps"
    ## THE SYSTEM'S `ps` ON macOS, BY ITS PATH. The CI runners' PATH has
    ## nixpkgs' `procps` (adv_cmds `ps`) ahead of `/bin`. That build prints
    ## the `state` column EMPTY for `/bin/sh`, `/bin/sleep` and the like
    ## (Apple platform binaries; presumably it lacks the entitlement
    ## `/bin/ps` has to read their task), while `ppid` still prints, so a
    ## split of "state ppid" yields one field: measured on macOS
    ## 26.5.1, `ps -o state=,ppid= -p <pid of /bin/sh>` gives "S  70878"
    ## from `/bin/ps` and "     70878" from the nixpkgs one.

  proc psColumn(pid: int; column: string): string =
    ## One `ps` column of `pid`, stripped, or "" when `ps` prints nothing
    ## (no such process) or cannot be run. One column per call: an empty
    ## column among several would shift the others when split.
    try:
      result = execProcess(PsTool, args = ["-o", column & "=", "-p", $pid],
        options = {poUsePath}).strip()
    except CatchableError:
      result = ""

  proc statFields(pid: int): seq[string] =
    ## A process's state letter and parent pid, or empty: from
    ## `/proc/<pid>/stat` on Linux, from `ps` elsewhere ("?" for a state
    ## `ps` cannot read).
    when defined(linux):
      try:
        let stat = readFile("/proc/" & $pid & "/stat")
        result = stat[stat.rfind(')') + 2 .. ^1].splitWhitespace()
      except IOError, OSError:
        discard
    else:
      let parent = psColumn(pid, "ppid")
      if parent.len == 0: return
      let state = psColumn(pid, "state")
      result = @[(if state.len > 0: state else: "?"), parent]

  proc stateOf(pid: int): char =
    ## The process state letter ('T' for stopped), or '?' when unknown.
    let fields = statFields(pid)
    if fields.len > 0: fields[0][0] else: '?'

  proc cpuShareOf(pid: int): float =
    ## CPU time over wall time since `pid` started, or -1 when it cannot be
    ## read: from `/proc/<pid>/stat` and `/proc/uptime` on Linux, from
    ## `ps`'s `time` and `etime` columns elsewhere, read one at a time.
    when defined(linux):
      try:
        let stat = readFile("/proc/" & $pid & "/stat")
        let fields = stat[stat.rfind(')') + 2 .. ^1].splitWhitespace()
        let ticks = float(sysconf(SC_CLK_TCK))
        let cpu = (parseFloat(fields[11]) + parseFloat(fields[12])) / ticks
        let started = parseFloat(fields[19]) / ticks
        let uptime = parseFloat(readFile("/proc/uptime").splitWhitespace()[0])
        let wall = uptime - started
        result = if wall > 0.2: cpu / wall else: -1.0
      except CatchableError:
        result = -1.0
    else:
      proc seconds(text: string): float =
        ## `[[dd-]hh:]mm:ss[.ff]` as seconds.
        var rest = text
        var days = 0.0
        let dash = rest.find('-')
        if dash >= 0:
          days = parseFloat(rest[0 ..< dash])
          rest = rest[dash + 1 .. ^1]
        for part in rest.split(':'):
          result = result * 60.0 + parseFloat(part)
        result += days * 86400.0
      try:
        let cpu = psColumn(pid, "time")
        let elapsed = psColumn(pid, "etime")
        if cpu.len == 0 or elapsed.len == 0: return -1.0
        let wall = seconds(elapsed)
        result = if wall > 0.2: seconds(cpu) / wall else: -1.0
      except CatchableError:
        result = -1.0

  proc parentOf(pid: int): int =
    let fields = statFields(pid)
    if fields.len > 1: parseInt(fields[1]) else: 0

  proc terminalEnv(daemon: Daemon): StringTableRef =
    daemon.env.withVars({"TERM": "dumb", "PS1": "rqjs$ ",
      "HISTFILE": "/dev/null"})

  suite "runquota jobserver: job control and supervision":
    let bash = requireTool("bash")

    test "job_control_stop_and_continue: ^Z gives the shell a stopped job " &
        "and its prompt, fg finishes the command, the lease is held " &
        "throughout":
      var daemon = startDaemon("rqjsz", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = spawnSession(@[bash, "--norc", "--noprofile", "-i"],
        daemon.terminalEnv(), terminal = true)
      defer: shell.finish()
      check shell.expect("rqjs$ ", 30)
      # The markers are computed so the terminal's echo of the typed line
      # cannot match them.
      shell.send(quoteShell(cliPath()) & " jobserver --width 2 -- sh -c " &
        "'echo STA$((1+1)); sleep 3; echo FIN$((40+2))'\n")
      check shell.expect("STA2", 60)
      sleep(300)
      shell.send("\x1a")
      let stopped = shell.expect("Stopped", 15)
      check stopped
      check shell.expect("rqjs$ ", 15)
      # The job still exists, so its lease is still held.
      check daemon.runningLeases().len == 1
      # And it is really stopped: its 3 s of sleep would be over by now.
      shell.pump(4000)
      check "FIN42" notin shell.output
      if stopped:
        shell.send("fg\n")
        check shell.expect("FIN42", 60)
        check shell.expect("rqjs$ ", 15)
        shell.send("echo RC=$((0+$?))\n")
        check shell.expect("RC=0", 15)
        check daemon.noLeases()
      checkpoint shell.output

    test "job_control_stop_and_background: ^Z then bg lets the job " &
        "finish in the background, and the shell reports it Done":
      var daemon = startDaemon("rqjsb", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = spawnSession(@[bash, "--norc", "--noprofile", "-i"],
        daemon.terminalEnv(), terminal = true)
      defer: shell.finish()
      check shell.expect("rqjs$ ", 30)
      shell.send(quoteShell(cliPath()) & " jobserver --width 2 -- sh -c " &
        "'echo STA$((1+1)); sleep 3; echo FIN$((40+2))'\n")
      check shell.expect("STA2", 60)
      sleep(300)
      shell.send("\x1a")
      check shell.expect("Stopped", 15)
      check shell.expect("rqjs$ ", 15)
      shell.send("bg\n")
      check shell.expect("FIN42", 60)
      # bash reports a finished background job before its next prompt.
      let until = getMonoTime() + initDuration(seconds = 30)
      var done = false
      while not done and getMonoTime() < until:
        shell.send("\n")
        done = shell.expect("Done", 1)
      check done
      check daemon.noLeases()
      checkpoint shell.output

    test "foreign_stop_is_left_to_its_sender: with no terminal, a " &
        "SIGSTOP or SIGTSTP of the command and a SIGCONT leave the bridge " &
        "running, and it exits with the command's status":
      # Someone pausing a build, or a supervisor throttling it, stops the
      # command and continues it later. That is not job control: the
      # bridge must not stop itself (nothing would continue it) nor send a
      # stop to the group of whoever started it.
      var daemon = startDaemon("rqjsf", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      # `sleep` itself as the command: a non-interactive shell ignores a
      # SIGTSTP sent to it alone, so `sh -c` would not stop for it.
      var bridge = spawnSession(@[cliPath(), "jobserver", "--", "sleep",
        "10"], daemon.env, terminal = false,
        logPath = daemon.root / "bridge.log")
      defer: bridge.finish()
      let child = daemon.awaitRunningLease()
      prerequisite child > 0, "the bridge's lease never reported a child"
      for stopSignal in [SIGSTOP, SIGTSTP]:
        # The command the bridge THIS test started launched.
        check kill(Pid(child), stopSignal) == 0
        # Long enough for a bridge on a loaded host to act on the stop.
        sleep(3000)
        check kill(Pid(child), SIGCONT) == 0
      check bridge.awaitExit(60)
      checkpoint readFile(daemon.root / "bridge.log")
      check WIFEXITED(bridge.status) and WEXITSTATUS(bridge.status) == 0
      check daemon.noLeases()

    test "foreign_stop_on_a_terminal_is_left_to_its_sender: in a session " &
        "with a controlling terminal, a SIGTSTP sent to the command alone " &
        "and a SIGCONT leave the bridge and its caller running":
      # The terminal stops a whole group; a supervisor that stops one pid
      # is not job control even where a terminal exists.
      var daemon = startDaemon("rqjst2", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      # An interactive shell, so the bridge is a job of its own whose
      # group a stop is not discarded for (a group with no parent outside
      # it in the session is orphaned, and the kernel drops its stops).
      var shell = spawnSession(@[bash, "--norc", "--noprofile", "-i"],
        daemon.terminalEnv(), terminal = true)
      defer: shell.finish()
      check shell.expect("rqjs$ ", 30)
      # `sleep` itself as the command: a non-interactive shell ignores a
      # SIGTSTP sent to it alone, so `sh -c` would not stop at all.
      shell.send(quoteShell(cliPath()) & " jobserver -- sleep 8; " &
        "echo RC=$((7+$?))\n")
      let child = daemon.awaitRunningLease()
      prerequisite child > 0, "the bridge's lease never reported a child"
      let bridgePid = parentOf(child)
      prerequisite bridgePid > 0, "cannot read the command's parent"
      # The bridge has handed the terminal to the command's group, so it is
      # past its start-up and in its wait (the group's id is the command's
      # pid). Only then is the stop sent.
      let handedBy = getMonoTime() + initDuration(seconds = 15)
      while tcgetpgrp(shell.master) != Pid(child) and
          getMonoTime() < handedBy:
        shell.pump(20)
      prerequisite tcgetpgrp(shell.master) == Pid(child),
        "the bridge never handed the terminal to its command"
      # The command the bridge THIS test started launched, by its pid alone.
      check kill(Pid(child), SIGTSTP) == 0
      let stoppedBy = getMonoTime() + initDuration(seconds = 5)
      while stateOf(child) != 'T' and getMonoTime() < stoppedBy:
        shell.pump(10)
      prerequisite stateOf(child) == 'T', "the command did not stop"
      # For 3 s the bridge must neither stop nor stop waiting.
      var bridgeStopped = false
      let watchUntil = getMonoTime() + initDuration(seconds = 3)
      while getMonoTime() < watchUntil:
        if stateOf(bridgePid) == 'T': bridgeStopped = true
        shell.pump(20)
      check not bridgeStopped
      check parentOf(child) == bridgePid
      check stateOf(child) == 'T'
      check kill(Pid(child), SIGCONT) == 0
      check shell.expect("RC=7", 30)
      checkpoint shell.output
      check "Stopped" notin shell.output
      check daemon.noLeases()

    test "controlling_terminal_without_stdin: a command that opens " &
        "/dev/tty while the bridge's stdin is not the terminal gets the " &
        "terminal, as it would without the bridge":
      # The terminal is the session's, whatever stdin is: `stty` on
      # /dev/tty from a group that is not in front of it is stopped by
      # SIGTTOU, so a bridge that decided from stdin left it stopped.
      var daemon = startDaemon("rqjsd", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = spawnSession(@[bash, "--norc", "--noprofile", "-c",
        quoteShell(cliPath()) & " jobserver -- sh -c " &
        "'stty -echo </dev/tty && echo OK$((1+1))' </dev/null; " &
        "echo NEXT$((2+2))"], daemon.terminalEnv(), terminal = true)
      defer: shell.finish()
      check shell.awaitExit(30)
      checkpoint shell.output
      check "OK2" in shell.output
      check "NEXT4" in shell.output
      check WIFEXITED(shell.status) and WEXITSTATUS(shell.status) == 0
      check daemon.noLeases()

    test "controlling_terminal_under_make: a bridged recipe of make -j2 " &
        "on a terminal can use /dev/tty (make gives recipes a pipe as " &
        "stdin)":
      var daemon = startDaemon("rqjse2", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      let dir = daemon.root / "tty"
      createDir(dir)
      writeFile(dir / "Makefile",
        "all: a b\n" &
        "a:\n\t@" & quoteShell(cliPath()) & " jobserver -- sh -c " &
        "'stty -echo </dev/tty && echo OK$$((1+1))'\n" &
        "b:\n\t@sleep 1; echo B$$((2+2))\n" &
        ".PHONY: all a b\n")
      let make = requireTool("make")
      var shell = spawnSession(@[bash, "--norc", "--noprofile", "-c",
        "cd " & quoteShell(dir) & " && " & quoteShell(make) &
        " -j2 </dev/null; echo MAKE=$((0+$?))"],
        daemon.terminalEnv(), terminal = true)
      defer: shell.finish()
      check shell.awaitExit(30)
      checkpoint shell.output
      check "OK2" in shell.output
      check "B4" in shell.output
      check "MAKE=0" in shell.output
      check daemon.noLeases()

    test "self_interrupt_does_not_interrupt_the_caller: a command that " &
        "sends SIGINT to itself ends the bridge by SIGINT, not the " &
        "script that ran it":
      # Only the terminal's interrupt reaches the caller's group; a
      # command's own `kill -INT $$` never did, with or without a bridge.
      var daemon = startDaemon("rqjsv", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = spawnSession(@[bash, "--norc", "--noprofile", "-c",
        quoteShell(cliPath()) & " jobserver -- sh -c " &
        "'sleep 0.3; kill -INT $$'; echo NEXT-RAN rc=$?"],
        daemon.terminalEnv(), terminal = true)
      defer: shell.finish()
      check shell.awaitExit(60)
      checkpoint shell.output
      check "NEXT-RAN rc=130" in shell.output
      check WIFEXITED(shell.status) and WEXITSTATUS(shell.status) == 0
      check daemon.noLeases()

    test "group_kill_ends_the_command: SIGKILL to the bridge's process " &
        "group, as `timeout -s KILL` sends it, leaves nothing of the " &
        "command running":
      var daemon = startDaemon("rqjsg", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      let pids = daemon.root / "pids"
      # The command's root and a process it started, both in the command's
      # group and neither in the bridge's.
      var bridge = spawnSession(@[cliPath(), "jobserver", "--", "sh", "-c",
        "sleep 300 & echo $! > '" & pids & "'; echo $$ >> '" & pids &
        "'; wait"], daemon.env, terminal = false,
        logPath = daemon.root / "bridge.log")
      defer: bridge.finish()
      let child = daemon.awaitRunningLease()
      prerequisite child > 0, "the bridge's lease never reported a child"
      let until = getMonoTime() + initDuration(seconds = 30)
      while getMonoTime() < until and
          (not fileExists(pids) or readFile(pids).strip().splitLines().len < 2):
        sleep(50)
      let commandPids = readFile(pids).strip().splitLines()
      prerequisite commandPids.len == 2, "the command did not start"
      # The group THIS test created for the bridge (`spawnSession`).
      check kill(Pid(-bridge.pid), SIGKILL) == 0
      check bridge.awaitExit(30)
      let deadline = getMonoTime() + initDuration(seconds = 15)
      var gone = false
      while not gone and getMonoTime() < deadline:
        gone = true
        for pid in commandPids:
          if not processGone(parseInt(pid)): gone = false
        if not gone: sleep(50)
      checkpoint readFile(daemon.root / "bridge.log")
      check gone
      for pid in commandPids:
        # Only under a defect: what the bridge THIS test started launched.
        if not processGone(parseInt(pid)):
          discard kill(Pid(parseInt(pid)), SIGKILL)

    test "interrupt_ends_the_calling_script: ^C on a bridged command " &
        "stops `cmd; next` and the shell dies by SIGINT":
      var daemon = startDaemon("rqjsi", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = spawnSession(@[bash, "--norc", "--noprofile", "-c",
        quoteShell(cliPath()) & " jobserver -- sleep 30; echo SEC$((1+1))"],
        daemon.terminalEnv(), terminal = true)
      defer: shell.finish()
      prerequisite daemon.awaitRunningLease() > 0,
        "the bridge's lease never reported a child"
      sleep(300)
      shell.send("\x03")
      check shell.awaitExit(30)
      checkpoint shell.output
      check "SEC2" notin shell.output
      check WIFSIGNALED(shell.status) and WTERMSIG(shell.status) == SIGINT
      check daemon.noLeases()

    test "queued_lease_says_it_waits: a request queued behind a full " &
        "budget prints one waiting line on a terminal and nothing for a " &
        "wait under five seconds otherwise":
      var daemon = startDaemon("rqjsq", 2000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      proc holdBudget(daemon: Daemon): Process =
        result = startProcess(cliPath(), env = daemon.env, args = ["acquire",
          "--cpu", "2000", "--mem", "64MiB", "--", "sleep", "3"],
          options = {poStdErrToStdOut})
        prerequisite daemon.awaitRunningLease() > 0,
          "the budget holder never ran"
      # On a terminal.
      var holder = daemon.holdBudget()
      defer: holder.close()
      var bridge = spawnSession(@[cliPath(), "jobserver", "--width", "1",
        "--", "sh", "-c", "echo RAN$((1+1))"], daemon.env, terminal = true)
      defer: bridge.finish()
      check bridge.expect("runquota jobserver: waiting for a lease", 15)
      check bridge.expect("RAN2", 60)
      check bridge.awaitExit(30)
      checkpoint bridge.output
      check WIFEXITED(bridge.status) and WEXITSTATUS(bridge.status) == 0
      check bridge.output.count("waiting for a lease") == 1
      check "granted after" in bridge.output
      check holder.waitForExit(30_000) == 0
      # Not on a terminal: a wait this short is silent.
      var second = daemon.holdBudget()
      defer: second.close()
      let quiet = runq(daemon.env, ["jobserver", "--width", "1", "--",
        "sh", "-c", "echo RAN$((1+1))"])
      checkpoint quiet.output
      check quiet.code == 0
      check "RAN2" in quiet.output
      check "waiting" notin quiet.output
      check "granted" notin quiet.output
      check second.waitForExit(30_000) == 0
      check daemon.noLeases()

    test "queued_lease_says_it_waits (control): an immediate grant on a " &
        "terminal prints nothing":
      var daemon = startDaemon("rqjsr", 2000)
      defer: daemon.stop()
      var bridge = spawnSession(@[cliPath(), "jobserver", "--width", "1",
        "--", "sh", "-c", "echo RAN$((1+1))"], daemon.env, terminal = true)
      defer: bridge.finish()
      check bridge.expect("RAN2", 60)
      check bridge.awaitExit(30)
      checkpoint bridge.output
      check "waiting" notin bridge.output

    test "queued_lease_says_why_off_a_terminal: a request queued from a " &
        "script says why after five seconds, and again when the daemon's " &
        "reason changes":
      # Standard error is a FILE: the bridge runs as a script's command
      # would. The reason changes from the full budget to benchmark
      # isolation once a benchmark request has queued too.
      var daemon = startDaemon("rqjsw", 2000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      proc awaitText(path, needle: string; seconds: int): bool =
        let until = getMonoTime() + initDuration(seconds = seconds)
        while getMonoTime() < until:
          if fileExists(path) and needle in readFile(path): return true
          sleep(50)
        false
      # The budget holder runs until this test removes its flag.
      let holdFlag = daemon.root / "hold"
      writeFile(holdFlag, "")
      var holder = startProcess(cliPath(), env = daemon.env, args = [
        "acquire", "--cpu", "2000", "--mem", "64MiB", "--", "sh", "-c",
        "while [ -e " & quoteShell(holdFlag) & " ]; do sleep 0.1; done"],
        options = {poStdErrToStdOut})
      defer: holder.close()
      prerequisite daemon.awaitRunningLease() > 0,
        "the budget holder never ran"
      let err = daemon.root / "bridge.err"
      let started = getMonoTime()
      var bridge = startProcess(bash, env = daemon.env, args = ["--norc",
        "--noprofile", "-c", quoteShell(cliPath()) &
        " jobserver --width 1 -- sh -c 'echo RAN$((1+1))' 2>" &
        quoteShell(err)], options = {poStdErrToStdOut})
      defer: bridge.close()
      check awaitText(err, "runquota jobserver: waiting for a lease", 30)
      # Not before the five seconds a script waits in silence.
      check inMilliseconds(getMonoTime() - started) >= 4500
      check "waiting for resource budget" in readFile(err)
      var bench = startProcess(cliPath(), env = daemon.env, args = [
        "acquire", "--benchmark", "--cpu", "1000", "--mem", "64MiB", "--",
        "true"], options = {poStdErrToStdOut})
      defer: bench.close()
      check awaitText(err, "waiting for benchmark isolation", 30)
      removeFile(holdFlag)
      check holder.waitForExit(30_000) == 0
      check bench.waitForExit(60_000) == 0
      check bridge.waitForExit(60_000) == 0
      let output = readFile(err)
      checkpoint output
      check bridge.outputStream.readAll().contains("RAN2")
      # One waiting line, one line per change of reason, one at the grant.
      check output.count("runquota jobserver: waiting for a lease") == 1
      check output.count("waiting for resource budget") == 1
      check output.count("waiting for benchmark isolation") == 1
      check output.count("granted after") == 1
      check daemon.noLeases()

    # -----------------------------------------------------------------
    # Who does job control, stale witness reports, and the guard
    # -----------------------------------------------------------------

    proc interactiveShell(daemon: Daemon; extra: openArray[(string, string)] = []):
        Spawned =
      ## `bash -i` on a fresh pty, its prompt already shown.
      result = spawnSession(@[bash, "--norc", "--noprofile", "-i"],
        daemon.terminalEnv().withVars(extra), terminal = true)
      prerequisite result.expect("rqjs$ ", 30), "bash never prompted"

    proc awaitNoLeases(daemon: Daemon; seconds = 15): bool =
      ## Whether the daemon holds no lease within `seconds`: a bridge
      ## releases its lease a moment after its command's last output.
      let until = getMonoTime() + initDuration(seconds = seconds)
      while getMonoTime() < until:
        if daemon.noLeases(): return true
        sleep(100)
      false

    proc awaitHandedTo(shell: var Spawned; group: int; seconds = 15): bool =
      ## Whether `group` comes to the front of the shell's terminal.
      let until = getMonoTime() + initDuration(seconds = seconds)
      while getMonoTime() < until:
        if tcgetpgrp(shell.master) == Pid(group): return true
        shell.pump(20)
      false

    proc commandNameOf(pid: int): string =
      ## The command name of `pid` (the file name it was executed by), or
      ## "" when it cannot be read: from `/proc/<pid>/stat` on Linux, from
      ## the last component of `ps -o comm=` elsewhere. Not `ucomm`
      ## (`p_comm`): macOS takes that from the file the path resolves to,
      ## and nixpkgs' coreutils there are symlinks to one `coreutils`
      ## binary (measured on macOS 26.5.1, with `/bin/ps`: `exec sleep`
      ## reads `ucomm` "coreutils", `comm` "sleep").
      when defined(linux):
        try:
          let stat = readFile("/proc/" & $pid & "/stat")
          result = stat[stat.find('(') + 1 ..< stat.rfind(')')]
        except IOError, OSError:
          discard
      else:
        try:
          result = execProcess(PsTool, args = ["-ww", "-o", "comm=", "-p",
            $pid], options = {poUsePath}).strip().extractFilename()
        except CatchableError:
          discard

    proc awaitExec(shell: var Spawned; pid: int; name: string;
                   seconds = 30): bool =
      ## Whether process `pid` has executed `name` (its command name).
      let until = getMonoTime() + initDuration(seconds = seconds)
      while getMonoTime() < until:
        if commandNameOf(pid) == name:
          return true
        shell.pump(20)
      false

    proc watchNotStopped(shell: var Spawned; pid: int; millis: int): bool =
      ## Whether `pid` stays out of the stopped state for `millis`.
      result = true
      let until = getMonoTime() + initDuration(milliseconds = millis)
      while getMonoTime() < until:
        if stateOf(pid) == 'T': result = false
        shell.pump(20)

    test "stale_stop_report_is_not_followed: a ^Z the command ignored " &
        "does not make a later SIGTSTP of the command alone a job stop":
      # The terminal's ^Z reaches the guard (a report) but not the command,
      # which ignores SIGTSTP for its first two seconds; a supervisor's stop
      # of the command alone, seconds later, must not be paired with that
      # report.
      block:
        var daemon = startDaemon("rqjsy", 4000)
        defer: daemon.stop()
        defer: daemon.endLeaseGroups()
        var shell = daemon.interactiveShell()
        defer: shell.finish()
        shell.send(quoteShell(cliPath()) & " jobserver -- sh -c " &
          "'trap \"\" TSTP; echo IGN$((1+1)); sleep 2; trap - TSTP; " &
          "exec sleep 8'; echo RC=$((7+$?))\n")
        let child = daemon.awaitRunningLease()
        prerequisite child > 0, "the bridge's lease never reported a child"
        let bridgePid = parentOf(child)
        prerequisite bridgePid > 0, "cannot read the command's parent"
        prerequisite shell.awaitHandedTo(child), "no hand-over"
        # The ^Z only once the command ignores it.
        prerequisite shell.expect("IGN2", 30), "the command never ignored ^Z"
        shell.send("\x1a")
        # The root executes `sleep` once its ignoring phase is over.
        prerequisite shell.awaitExec(child, "sleep"), "the command never " &
          "reached its second phase"
        shell.pump(500)
        check kill(Pid(child), SIGTSTP) == 0
        let stoppedBy = getMonoTime() + initDuration(seconds = 5)
        while stateOf(child) != 'T' and getMonoTime() < stoppedBy:
          shell.pump(10)
        prerequisite stateOf(child) == 'T', "the command did not stop"
        check shell.watchNotStopped(bridgePid, 3000)
        check kill(Pid(child), SIGCONT) == 0
        check shell.expect("RC=7", 30)
        checkpoint shell.output
        check "Stopped" notin shell.output
        check daemon.awaitNoLeases()

    test "stale_interrupt_report_is_not_mirrored: a ^C the command " &
        "ignored does not send a later SIGINT of the command to the " &
        "bridge's group":
      # In a pipeline the bridge leads a group that holds the pipeline's
      # other member too. A ^C the command ignores reaches the guard;
      # seconds later the command is killed by SIGINT sent to it alone,
      # which must end the bridge alone, not interrupt that other member.
      block:
        var daemon = startDaemon("rqjsx2", 4000)
        defer: daemon.stop()
        defer: daemon.endLeaseGroups()
        var shell = daemon.interactiveShell()
        defer: shell.finish()
        shell.send(quoteShell(cliPath()) & " jobserver -- sh -c " &
          "'trap \"\" INT; echo IGN$((1+1)) >&2; sleep 6; trap - INT; " &
          "exec sleep 30' | " &
          "{ trap 'echo CAT-GOT-$((7*7))' INT; cat; echo CAT-END$((1+1)); }\n")
        let child = daemon.awaitRunningLease()
        prerequisite child > 0, "the bridge's lease never reported a child"
        prerequisite shell.awaitHandedTo(child), "no hand-over"
        # The shell puts a pipeline's group in front as its members start,
        # which can come after the bridge handed the terminal on; the test
        # needs the hand-over to have lasted before its ^C.
        shell.pump(500)
        prerequisite shell.awaitHandedTo(child), "no lasting hand-over"
        # The ^C only once the command ignores it.
        prerequisite shell.expect("IGN2", 30), "the command never ignored ^C"
        shell.send("\x03")
        prerequisite shell.awaitExec(child, "sleep"), "the command never " &
          "reached its second phase"
        shell.pump(1000)
        check kill(Pid(child), SIGINT) == 0
        # The other member of the pipeline, in the bridge's group, ends when
        # the bridge does, without an interrupt. (The markers are computed,
        # so the echo of the typed line cannot match them.)
        check shell.expect("CAT-END2", 30)
        checkpoint shell.output
        check "CAT-GOT-49" notin shell.output
        checkpoint shell.output
        check daemon.awaitNoLeases()

    test "background_bridge_in_a_script_leaves_the_terminal: a script " &
        "that starts a bridge with & and then reads the terminal gets " &
        "what is typed":
      var daemon = startDaemon("rqjsa", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      let script = daemon.root / "bg.sh"
      # The read starts after the bridge is up: a read already blocked on
      # the terminal is not stopped when its group leaves the front.
      writeFile(script, quoteShell(cliPath()) & " jobserver -- sleep 3 &\n" &
        "sleep 1\nread x\necho READ=$x\nwait\necho DONE$((1+1))\n")
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      shell.send("bash " & quoteShell(script) & "\n")
      prerequisite daemon.awaitRunningLease() > 0, "the bridge never ran"
      shell.pump(1500)
      shell.send("hello\n")
      check shell.expect("READ=hello", 20)
      check shell.expect("DONE2", 30)
      checkpoint shell.output
      check "Stopped" notin shell.output
      check daemon.awaitNoLeases()

    test "make_with_an_unbridged_tty_recipe: make -j2 runs a bridged " &
        "recipe and a recipe that uses /dev/tty side by side":
      var daemon = startDaemon("rqjsu", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      let dir = daemon.root / "mk"
      createDir(dir)
      writeFile(dir / "Makefile",
        "all: a b\n" &
        "a:\n\t@" & quoteShell(cliPath()) & " jobserver -- sleep 2\n" &
        "b:\n\t@sleep 0.5; stty -echo </dev/tty && echo B$$((2+2))\n" &
        ".PHONY: all a b\n")
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      shell.send("cd " & quoteShell(dir) & " && " &
        quoteShell(requireTool("make")) &
        " -j2 </dev/null; echo MK-END-$((10+$?))\n")
      # Markers computed by the shell, so the echo of the typed line cannot
      # match them.
      check shell.expect("MK-END-1", 60)
      checkpoint shell.output
      check "B4" in shell.output
      check "MK-END-10" in shell.output
      check "Stopped" notin shell.output
      check daemon.awaitNoLeases()

    test "make_with_two_bridged_tty_recipes: two concurrent bridges whose " &
        "commands use /dev/tty both finish":
      var daemon = startDaemon("rqjs2b", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      let dir = daemon.root / "mk2"
      createDir(dir)
      let rq = quoteShell(cliPath())
      writeFile(dir / "Makefile",
        "all: a b\n" &
        # The second bridge starts while the first command is in front of
          # the terminal, and its command uses the terminal then.
        "a:\n\t@" & rq & " jobserver -- sh -c " &
        "'sleep 1; stty -echo </dev/tty && sleep 2 && echo A$$((1+1))'\n" &
        "b:\n\t@sleep 0.5; " & rq & " jobserver -- sh -c " &
        "'sleep 1; stty -echo </dev/tty && echo B$$((2+2))'\n" &
        ".PHONY: all a b\n")
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      shell.send("cd " & quoteShell(dir) & " && " &
        quoteShell(requireTool("make")) &
        " -j2 </dev/null; echo MK-END-$((10+$?))\n")
      check shell.expect("MK-END-1", 60)
      checkpoint shell.output
      check "A2" in shell.output
      check "B4" in shell.output
      check "MK-END-10" in shell.output
      check "Stopped" notin shell.output
      check daemon.awaitNoLeases()

    test "orphaned_background_bridge_ends: a bridge whose group is " &
        "orphaned in the background finishes rather than looping":
      # A subshell that starts the bridge in the background and exits
      # orphans the bridge's group. Its command touches the terminal, which
      # the kernel refuses an orphaned background group (EIO), so it ends.
      #
      # THE COMMAND WAITS FOR THE TEST, NOT FOR A CLOCK. It blocks reading
      # a FIFO (`gate`) until the test has read the bridge's pid and seen
      # the subshell gone, and only then touches the terminal. With a
      # `sleep 1` in its place, a loaded host could let the command end
      # before the test read its parent ("cannot read the command's
      # parent", a macOS host at load 52-86). The bridge is held back from reporting
      # its command running for 4 s (`RUNQUOTA_TEST_MARK_RUNNING_DELAY_MS`),
      # longer than the command used to live, so a timed wait fails here
      # on every host, loaded or not.
      var daemon = startDaemon("rqjso", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      let gate = daemon.root / "gate"
      let subshellFile = daemon.root / "subshell.pid"
      # The bridge's (and its command's) standard error, for the failure
      # report below: a bridge that gives up prints why there, whether or
      # not it is verbose. A regular file, so writing it never stops a
      # background bridge (SIGTTOU is for a terminal).
      let bridgeLog = daemon.root / "bridge.log"
      prerequisite mkfifo(gate.cstring, Mode(0o600)) == 0,
        "cannot make the gate FIFO"
      shell.send("(echo $BASHPID >" & quoteShell(subshellFile) & "; " &
        "RUNQUOTA_TEST_MARK_RUNNING_DELAY_MS=4000 " &
        quoteShell(cliPath()) & " jobserver -- sh -c " &
        quoteShell("read _ <" & quoteShell(gate) &
          "; stty -echo </dev/tty; sleep 2; echo X") &
        " >/dev/null 2>" & quoteShell(bridgeLog) & " &)\n")
      let child = daemon.awaitRunningLease()
      prerequisite child > 0, "the bridge never ran"
      let bridgePid = parentOf(child)
      if bridgePid <= 0:
        # WHICH OF TWO THINGS HAPPENED: the command is gone (it ended, or
        # something ended it, before its gate opened), or it runs and its
        # parent could not be read. The macOS CI host showed only the
        # bare message; this says which.
        var psOut = ""
        try:
          psOut = execProcess("ps", args = ["-o", "pid=,ppid=,pgid=,stat=",
            "-p", $child], options = {poUsePath, poStdErrToStdOut})
        except CatchableError as error:
          psOut = "ps failed: " & error.msg
        var logText = ""
        try: logText = readFile(bridgeLog)
        except CatchableError: logText = "(no bridge log)"
        prerequisite false, "cannot read the command's parent: command " &
          $child & (if kill(Pid(child), 0) == 0: " still exists"
          else: " is gone") & "; ps: " & psOut.strip() &
          "; bridge stderr: " & logText.strip()
      # The bridge's group is orphaned once the subshell has exited (and
      # its shell reaped it).
      var subshell = 0
      try: subshell = parseInt(readFile(subshellFile).strip())
      except CatchableError: discard
      prerequisite subshell > 0, "the subshell never said its pid"
      let orphanedBy = getMonoTime() + initDuration(seconds = 20)
      while kill(Pid(subshell), 0) == 0 and getMonoTime() < orphanedBy:
        shell.pump(50)
      prerequisite kill(Pid(subshell), 0) != 0, "the subshell never exited"
      # Open the gate: a writer that opens and closes it gives the waiting
      # reader end-of-file. Non-blocking, so a reader not yet there (ENXIO)
      # is waited for here rather than in a blocking open.
      var opened = false
      let gateBy = getMonoTime() + initDuration(seconds = 20)
      while not opened and getMonoTime() < gateBy:
        let writer = posix.open(gate.cstring, O_WRONLY or O_NONBLOCK)
        if writer >= 0:
          discard posix.close(writer)
          opened = true
        else:
          shell.pump(50)
      prerequisite opened, "the command never waited at the gate"
      # The bridge's CPU share over its life, sampled until it is gone: a
      # bridge that spins (a stop-and-continue loop, a poll with no wait)
      # spends most of its time on the CPU; a waiting one almost none.
      var share = -1.0
      let until = getMonoTime() + initDuration(seconds = 20)
      var ended = false
      while not ended and getMonoTime() < until:
        let sample = cpuShareOf(bridgePid)
        if sample >= 0.0: share = sample
        ended = daemon.noLeases()
        if not ended: shell.pump(200)
      var endLog = ""
      try: endLog = readFile(bridgeLog)
      except CatchableError: discard
      checkpoint shell.output & "\nCPU share " & $share &
        "\nbridge stderr: " & endLog
      check ended
      check share >= 0.0
      check share < 0.5

    test "a_background_read_is_followed: a bridged command started with & " &
        "that reads the terminal makes a stopped job, and fg lets it read":
      var daemon = startDaemon("rqjsn2", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      # THE READ IS RETRIED. On macOS a read of the terminal that the
      # background stop (SIGTTIN) interrupted fails once the job is
      # continued, rather than being restarted as on Linux: measured on
      # macOS 26.5.1, `sh -c 'read x </dev/tty'` started with & in an
      # interactive bash, then `fg`, ends with status 128 and reads nothing,
      # with and without the bridge. A tool that wants its input reads
      # again; a bounded loop does that, and is a no-op on Linux.
      shell.send(quoteShell(cliPath()) & " jobserver -- sh -c " &
        "'n=0; until read x </dev/tty; do n=$((n+1)); " &
        "[ $n -lt 3 ] || break; done; echo GOT=$x' &\n")
      prerequisite daemon.awaitRunningLease() > 0, "the bridge never ran"
      let until = getMonoTime() + initDuration(seconds = 20)
      var stopped = false
      while not stopped and getMonoTime() < until:
        shell.send("\n")
        stopped = shell.expect("Stopped", 1)
      check stopped
      shell.send("fg\n")
      shell.pump(1000)
      shell.send("hello\n")
      let got = shell.expect("GOT=hello", 20)
      checkpoint shell.output
      check got
      check daemon.awaitNoLeases()

    test "job_control_without_a_guard: when the guard cannot be started, " &
        "^Z still makes a stopped job and fg finishes it":
      # THE ONE TEST HOOK. A failed fork of the guard cannot be caused for
      # that one fork without failing others, so the bridge honours
      # RUNQUOTA_TEST_FAIL_GROUP_GUARD=1 by not starting it, which is
      # exactly the state a failed fork leaves.
      var daemon = startDaemon("rqjsh", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = daemon.interactiveShell(
        {"RUNQUOTA_TEST_FAIL_GROUP_GUARD": "1"})
      defer: shell.finish()
      shell.send(quoteShell(cliPath()) & " jobserver -- sh -c " &
        "'echo STA$((1+1)); sleep 3; echo FIN$((40+2))'\n")
      check shell.expect("STA2", 60)
      sleep(300)
      shell.send("\x1a")
      let stopped = shell.expect("Stopped", 15)
      check stopped
      if stopped:
        check shell.expect("rqjs$ ", 15)
        shell.send("fg\n")
        check shell.expect("FIN42", 60)
      checkpoint shell.output
      check daemon.awaitNoLeases()

    test "the command gets SIGPIPE at its default: a pipe whose reader " &
        "goes away ends its writer quietly, under jobserver and run":
      var daemon = startDaemon("rqjsp2", 4000)
      defer: daemon.stop()
      for verb in [@["jobserver", "--"], @["run", "--"]]:
        var args = verb
        args.add @["sh", "-c", "yes | head -1"]
        let run = runq(daemon.env, args)
        checkpoint verb[0] & ": " & run.output
        check run.code == 0
        check "Broken pipe" notin run.output

    test "an interrupted command's bridge exits promptly when nothing " &
        "can have interrupted its group":
      var daemon = startDaemon("rqjsq2", 4000)
      defer: daemon.stop()
      let started = getMonoTime()
      let run = runq(daemon.env, ["jobserver", "--", "sh", "-c",
        "kill -INT $$"])
      let took = inMilliseconds(getMonoTime() - started)
      checkpoint run.output & " took " & $took & " ms"
      check run.code == 130
      check took < 1500

    # Leftovers of a command that shares the bridge's process group. The
    # CLI started here is not its group's leader (it is in this test's
    # group), so its command stays in that group and what the command
    # leaves running is ended by pid.

    proc pidFromFile(path: string; seconds = 15): int =
      let until = getMonoTime() + initDuration(seconds = seconds)
      while getMonoTime() < until:
        if fileExists(path):
          let text = readFile(path).strip()
          if text.len > 0: return parseInt(text)
        sleep(20)

    proc goneWithin(pid: int; seconds: int): bool =
      let until = getMonoTime() + initDuration(seconds = seconds)
      while getMonoTime() < until:
        if processGone(pid): return true
        sleep(50)
      processGone(pid)

    test "shared_group_leftovers_are_ended: a process the command left, " &
        "orphaned before the command exited, is ended after it":
      var daemon = startDaemon("rqjsl", 4000)
      defer: daemon.stop()
      let pidFile = daemon.root / "leftover.pid"
      # The command's own child starts `sleep` in the background and exits
      # at once, so `sleep` is orphaned while the command still runs.
      let run = runq(daemon.env, ["jobserver", "--", "sh", "-c",
        "sh -c 'sleep 300 >/dev/null 2>&1 & echo $! > " &
        quoteShell(pidFile) & "'; sleep 0.5; exit 0"])
      checkpoint run.output
      check run.code == 0
      let leftover = pidFromFile(pidFile)
      prerequisite leftover > 0, "the command never started its leftover"
      let gone = goneWithin(leftover, 3)
      check gone
      if not gone:
        # Only under a defect: the process the command THIS test ran left.
        discard kill(Pid(leftover), SIGKILL)

    test "shared_group_leftovers_are_killed: a leftover that ignores " &
        "SIGTERM is ended by SIGKILL after the grace period":
      var daemon = startDaemon("rqjsk2", 4000)
      defer: daemon.stop()
      let pidFile = daemon.root / "stubborn.pid"
      let run = runq(daemon.env, ["jobserver", "--", "sh", "-c",
        "(trap '' TERM; exec sleep 300) >/dev/null 2>&1 & echo $! > " &
        quoteShell(pidFile) & "; exit 0"])
      checkpoint run.output
      check run.code == 0
      let leftover = pidFromFile(pidFile)
      prerequisite leftover > 0, "the command never started its leftover"
      let gone = goneWithin(leftover, 3)
      check gone
      if not gone:
        discard kill(Pid(leftover), SIGKILL)

    test "shared_group_leftovers_spare_a_sibling: an orphan in the same " &
        "process group that the command did not start survives the clean-up":
      # The bridge shares its caller's group, so the group holds processes
      # that are not the command's: here a sibling the calling script
      # orphans (re-parented away, as the command's own leftover is) while
      # the command runs. Only the command's leftover may be ended.
      var daemon = startDaemon("rqjss", 4000)
      defer: daemon.stop()
      let own = daemon.root / "own.pid"
      let sibling = daemon.root / "sibling.pid"
      let script = quoteShell(cliPath()) & " jobserver -- sh -c " &
        quoteShell("sleep 1; (sleep 300 >/dev/null 2>&1 & echo $! > " &
          quoteShell(own) & "); exit 0") & " &\n" &
        "sleep 0.3\n" &
        "(sleep 300 >/dev/null 2>&1 & echo $! > " & quoteShell(sibling) &
        ")\nwait\n"
      # The caller leads a group of its own, so the bridge it starts with &
      # (no job control) shares that group with the sibling; its output
      # goes to a file, so no pipe of this process reaches either orphan.
      var caller = spawnSession(@[requireTool("sh"), "-c", script],
        daemon.env, terminal = false, logPath = daemon.root / "caller.log")
      defer: caller.finish()
      check caller.awaitExit(60)
      checkpoint readFile(daemon.root / "caller.log")
      check WIFEXITED(caller.status) and WEXITSTATUS(caller.status) == 0
      let leftover = pidFromFile(own)
      let spared = pidFromFile(sibling)
      prerequisite leftover > 0, "the command never started its leftover"
      prerequisite spared > 0, "the script never started its sibling"
      let gone = goneWithin(leftover, 3)
      check gone
      let survived = not processGone(spared)
      check survived
      # Both are processes THIS test's script started.
      if not gone:
        discard kill(Pid(leftover), SIGKILL)
      if survived:
        discard kill(Pid(spared), SIGKILL)

    test "daemon_lost_before_running_is_reported: when the daemon is lost " &
        "as the bridge reports its command running, the bridge takes the " &
        "terminal back, ends the command and exits 1":
      # RUNQUOTA_TEST_MARK_RUNNING_DELAY_MS holds the bridge, its command
      # already running with the terminal, before it reports it running:
      # the only way to lose the daemon at exactly that point. The daemon
      # stopped here is the one this test started.
      #
      # The bridge is a foreground job of a job-control shell (`set -m`),
      # which takes the terminal back only once its job has ended, so
      # while the bridge lives only the bridge can have taken it back. The
      # command ignores SIGTERM, which keeps the bridge in its two-second
      # grace period: the terminal is read then, while the bridge is alive.
      var daemon = startDaemon("rqjsd5", 4000)
      defer: daemon.stop()
      var bridge = spawnSession(@[requireTool("bash"), "--norc",
        "--noprofile", "-c", "set -m; " & quoteShell(cliPath()) &
        " jobserver -- sh -c " & quoteShell("trap '' TERM; echo PID=$$; " &
          "echo STA$((1+1)); sleep 30") & "; echo RC=$((10+$?))"],
        daemon.terminalEnv().withVars(
          {"RUNQUOTA_TEST_MARK_RUNNING_DELAY_MS": "4000"}), terminal = true)
      defer: bridge.finish()
      check bridge.expect("STA2", 30)
      var command = 0
      for line in bridge.output.splitLines():
        if line.startsWith("PID="):
          command = parseInt(line[4 .. ^1].strip())
      prerequisite command > 0, "the command never said its pid"
      prerequisite bridge.awaitHandedTo(command), "no hand-over"
      let bridgePid = parentOf(command)
      prerequisite bridgePid > 0, "cannot read the command's parent"
      daemon.killDaemon()
      check bridge.awaitHandedTo(bridgePid, 10)
      check bridge.awaitExit(30)
      checkpoint bridge.output
      check "RC=11" in bridge.output
      check "test knob RUNQUOTA_TEST_MARK_RUNNING_DELAY_MS=4000" in
        bridge.output
      let gone = goneWithin(command, 5)
      check gone
      if not gone:
        # Only under a defect: the command the bridge THIS test started.
        discard kill(Pid(-command), SIGKILL)

    test "daemon_lost_before_running_is_reported (shared group): a bridge " &
        "that does not lead its group ends its command and exits 1":
      var daemon = startDaemon("rqjsd6", 4000)
      defer: daemon.stop()
      let pidFile = daemon.root / "command.pid"
      var bridge = startProcess(cliPath(), env = daemon.env.withVars(
          {"RUNQUOTA_TEST_MARK_RUNNING_DELAY_MS": "4000"}),
        args = ["jobserver", "--", "sh", "-c",
          "echo $$ > " & quoteShell(pidFile) & "; sleep 30"],
        options = {poStdErrToStdOut})
      defer: bridge.close()
      let command = pidFromFile(pidFile, 30)
      prerequisite command > 0, "the command never started"
      daemon.killDaemon()
      let code = bridge.waitForExit(30_000)
      checkpoint bridge.outputStream.readAll()
      check code == 1
      let gone = goneWithin(command, 5)
      check gone
      if not gone:
        discard kill(Pid(command), SIGKILL)

    # -----------------------------------------------------------------
    # The daemon lost while the command runs, and at its finish
    # -----------------------------------------------------------------

    proc bashLine(daemon: Daemon; line: string; seconds: int;
                  env: StringTableRef = nil): CliResult =
      ## `line` run by `bash -c` (no job control, so a bridge in it shares
      ## its group), stderr merged into stdout.
      var process = startProcess(requireTool("bash"),
        env = (if env.isNil: daemon.env else: env),
        args = ["--norc", "--noprofile", "-c", line],
        options = {poStdErrToStdOut})
      defer: process.close()
      let text = process.outputStream.readAll()
      (process.waitForExit(seconds * 1000), text)

    test "daemon_lost_mid_run_lets_the_command_finish: a daemon lost " &
        "after the command was reported running leaves the command running " &
        "to its end, and the bridge reports its status or its signal":
      # Resizable (1:2, which talks to the daemon while the command runs)
      # and fixed (2, which talks to it only at the finish).
      for width in ["1:2", "2"]:
        for (body, expected) in [("exit 7", "RC=7"),
                                 ("kill -TERM $$", "RC=143")]:
          var daemon = startDaemon("rqjsm", 4000)
          defer: daemon.stop()
          let pidFile = daemon.root / "command.pid"
          var process = startProcess(requireTool("bash"), env = daemon.env,
            args = ["--norc", "--noprofile", "-c",
              quoteShell(cliPath()) & " jobserver --width " & width &
              " -- sh -c " & quoteShell("echo $$ > " & quoteShell(pidFile) &
                "; sleep 3; echo FINISHED$((1+1)); " & body) &
              "; echo RC=$?"],
            options = {poStdErrToStdOut})
          defer: process.close()
          prerequisite pidFromFile(pidFile, 30) > 0, "the command never ran"
          sleep(500)
          daemon.killDaemon()
          let text = process.outputStream.readAll()
          discard process.waitForExit(30_000)
          checkpoint "width " & width & ", " & body & ": " & text
          check "FINISHED2" in text
          check expected in text

    # -----------------------------------------------------------------
    # Job control: stops after bg and fg, pipelines, an orphaned job
    # -----------------------------------------------------------------

    test "stop_after_bg_is_followed: a background command that touches the " &
        "terminal again as soon as bg continues it is a stopped job again, " &
        "every time":
      # The report of each new stop must survive the continuation of the
      # one before it.
      var daemon = startDaemon("rqjsbg", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      # The shim (see the file header) holds the bridge for 300 ms right
      # after each kill(-group, SIGCONT), so the command's next stop is
      # reported before the bridge's next step, every time.
      let shim = daemon.root / "delay_sigcont_shim.so"
      let mark = daemon.root / "shim.loaded"
      # `-ldl` where `dlsym` still lives in libdl (glibc before 2.34; it is
      # an empty stub after); macOS has `dlsym` in libSystem.
      let build = execCmdEx(quoteShell(requireTool("cc")) &
          " -shared -fPIC -o " &
        quoteShell(shim) & " " &
        quoteShell(currentSourcePath().parentDir.parentDir / "support" /
          "delay_sigcont_shim.c") & (when defined(linux): " -ldl" else: ""))
      prerequisite build.exitCode == 0, "cannot build the shim: " & build.output
      let preload = when defined(macosx): "DYLD_INSERT_LIBRARIES"
                    else: "LD_PRELOAD"
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      # The terminal access is retried, as in
      # `a_background_read_is_followed`: on macOS one interrupted by the
      # background stop fails once continued instead of being restarted.
      shell.send(preload & "=" & quoteShell(shim) & " DELAYCONT_US=300000 " &
        "DELAYCONT_MARK=" & quoteShell(mark) & " " &
        quoteShell(cliPath()) & " jobserver -- sh -c " &
        "'n=0; until stty -echo </dev/tty; do n=$((n+1)); " &
        "[ $n -lt 10 ] || break; done; echo OK$((1+1))' &\n")
      prerequisite daemon.awaitRunningLease() > 0, "the bridge never ran"
      proc awaitStopped(shell: var Spawned): bool =
        let until = getMonoTime() + initDuration(seconds = 15)
        while getMonoTime() < until:
          shell.send("\n")
          if shell.expect("Stopped", 1): return true
        false
      check shell.awaitStopped()
      for round in 1 .. 4:
        shell.send("bg\n")
        let again = shell.awaitStopped()
        checkpoint "round " & $round
        check again
        if not again: break
      shell.send("fg\n")
      let ok = shell.expect("OK2", 20)
      checkpoint shell.output
      check ok
      # The shim was loaded and delayed the bridge: the test tested what it
      # means to.
      check fileExists(mark)
      check daemon.awaitNoLeases()

    test "fg_after_bg_hands_the_terminal: ^Z, bg, then fg gives the command " &
        "the terminal again, so its later read is not a stop":
      var daemon = startDaemon("rqjsfg", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      shell.send(quoteShell(cliPath()) & " jobserver -- sh -c " &
        "'echo STA$((1+1)); sleep 3; read x </dev/tty; echo GOT$((1+1))=$x'\n")
      check shell.expect("STA2", 60)
      let child = daemon.awaitRunningLease()
      prerequisite child > 0, "the bridge's lease never reported a child"
      shell.pump(500)
      shell.send("\x1a")
      check shell.expect("Stopped", 15)
      check shell.expect("rqjs$ ", 15)
      shell.send("bg\n")
      shell.pump(500)
      shell.send("fg\n")
      # The terminal is the command's again at once, while it still sleeps
      # and before it touches the terminal: a bridge that handed it on only
      # at the command's next terminal stop would pass the read below too.
      check shell.awaitHandedTo(child, 2)
      # The command's sleep ends about two seconds later, in front.
      shell.pump(3000)
      shell.send("hello\n")
      let got = shell.expect("GOT2=hello", 20)
      checkpoint shell.output
      check got
      check shell.output.count("Stopped") == 1
      check daemon.awaitNoLeases()

    test "pipeline_member_gets_the_terminal: another member of a bridged " &
        "command's pipeline reads the terminal as it would without the bridge":
      var daemon = startDaemon("rqjspm", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      # The reader retries, as in `a_background_read_is_followed`: the
      # terminal stops it once (SIGTTIN) before the bridge can give it the
      # terminal, and on macOS a read interrupted so fails once continued
      # instead of being restarted.
      #
      # The reader outlives the bridge by two seconds, so how the shell
      # reports the job once the bridge exits is not a race between the two
      # exits. That report differs by platform (the specification's
      # limitation): Linux tells the shell that the bridge continued the
      # reader (SIGCHLD with CLD_CONTINUED), so the job is never shown
      # stopped. XNU sends the parent nothing for a continue. Bash MAY then
      # show the job "Stopped" once the bridge has exited although the
      # reader runs, and `fg` then waits for it: it does when it reaped the
      # reader's stop before the bridge continued the reader, and does not
      # when the continue came first (m1-mini, load 5: 2 runs of 15). XNU
      # shows no one whether a parent has reaped a stop, so neither the
      # bridge nor this test can wait for it. Measured on macOS 26.5.1 with
      # bash 5.3.9, and without RunQuota by continuing a pipeline member
      # from a third process.
      #
      # WHAT IS GUARANTEED, on both paths: the reader gets the terminal and
      # reads what is typed there. It prints the marker it read; the
      # terminal's echo of the typed line carries no `GOT2=` before it, and
      # the command line spells it `GOT$((1+1))`, so only the reader's own
      # output can match.
      const marker = "rqpm-typed-7319"
      shell.send(quoteShell(cliPath()) & " jobserver -- sleep 4 | " &
        "{ sleep 1.5; n=0; until read x </dev/tty; do n=$((n+1)); " &
        "[ $n -lt 3 ] || break; done; echo GOT$((1+1))=$x; cat; sleep 2; " &
        "echo RDONE$((1+1)); }\n")
      let child = daemon.awaitRunningLease()
      prerequisite child > 0, "the bridge's lease never reported a child"
      prerequisite shell.awaitHandedTo(child), "no hand-over"
      shell.pump(2500)
      shell.send(marker & "\n")
      let got = shell.expect("GOT2=" & marker, 20)
      check got
      var finished = false
      when defined(macosx):
        # Either path: "Stopped" and then `fg`, or a straight finish.
        var stopped = false
        let deadline = getMonoTime() + initDuration(seconds = 35)
        while not finished and getMonoTime() < deadline:
          let rest = shell.output[min(shell.cursor, shell.output.len) .. ^1]
          if "RDONE2" in rest:
            finished = true
          elif not stopped and "Stopped" in rest:
            stopped = true
            shell.send("fg\n")
          else:
            shell.pump(50)
        echo "    path: ", (if stopped: "Stopped, then fg" else: "straight finish")
      else:
        finished = shell.expect("RDONE2", 20)
      shell.pump(500)
      checkpoint shell.output
      check finished
      when not defined(macosx):
        check "Stopped" notin shell.output
      check daemon.awaitNoLeases()

    proc orphanedJob(daemon: Daemon; bridgeDelay, scriptDelay,
                     readDelay: string; reader = ""):
        tuple[output: string, share: float, done: bool, sameGroup: bool] =
      ## A bridge made a job by a `set -m` script, started `bridgeDelay`
      ## seconds after the job; the script exits `scriptDelay` seconds after
      ## starting the job (so the bridge's group is orphaned when the bridge
      ## starts, or later while its command runs). Its command reads
      ## the terminal after `readDelay` seconds with a RETRYING reader: `dd`
      ## names the error, so the log shows whether each read was refused
      ## (EIO, what the command alone gets in an orphaned group) or
      ## interrupted by a stop (EINTR) and tried again. Also answers whether
      ## the command ran in the bridge's own process group. A `reader`
      ## given replaces the `dd` loop (it must end by printing X-DONE).
      let outLog = daemon.root / "out.log"
      let bridgePidFile = daemon.root / "bridge.pid"
      let commandPidFile = daemon.root / "command.pid"
      let commandGroupFile = daemon.root / "command.pgid"
      let inner = daemon.root / "inner.sh"
      let bridge = "exec " & quoteShell(cliPath()) & " jobserver -- sh -c " &
        quoteShell("ps -o pgid= -p $$ > " & quoteShell(commandGroupFile) &
          "; echo $$ > " & quoteShell(commandPidFile) & "; sleep " &
          readDelay & "; " &
          (if reader.len > 0: reader else: "n=0; " &
            "until dd if=/dev/tty of=/dev/null bs=1 count=1; do " &
            "n=$((n+1)); [ $n -lt 20 ] || break; done; echo TRIES=$n; " &
            "echo X-DONE")) & " >" & quoteShell(outLog) & " 2>&1"
      # `( ...; exec bridge ) &` is a job of its own whose leader becomes
      # the bridge, so the bridge leads its group.
      writeFile(inner, "set -m\n(sleep " & bridgeDelay & "; " & bridge &
        ") &\necho $! > " & quoteShell(bridgePidFile) & "\nsleep " &
        scriptDelay & "\nexit 0\n")
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      shell.send("bash " & quoteShell(inner) & "\n")
      let bridgePid = pidFromFile(bridgePidFile, 30)
      prerequisite bridgePid > 0, "the bridge never started"
      let commandPid = pidFromFile(commandPidFile, 30)
      prerequisite commandPid > 0, "the command never started"
      # Read by the command itself, before it reads the terminal: both may
      # be gone by the time this process could look.
      result.sameGroup = pidFromFile(commandGroupFile) == bridgePid
      result.share = -1.0
      let until = getMonoTime() + initDuration(seconds = 20)
      while not result.done and getMonoTime() < until:
        let sample = cpuShareOf(bridgePid)
        if sample >= 0.0: result.share = sample
        result.done = fileExists(outLog) and "X-DONE" in readFile(outLog)
        if not result.done: shell.pump(200)
      result.output = if fileExists(outLog): readFile(outLog) else: ""

    test "orphaned_leader_bridge_ends: a bridge whose group is orphaned " &
        "when it starts runs its command in that group, so the command's " &
        "immediate read of the terminal is refused as it would be alone":
      # Without the bridge the command alone would be an orphaned background
      # group, which the kernel refuses the terminal (EIO) instead of
      # stopping it. A bridge already orphaned does no job control.
      var daemon = startDaemon("rqjsol", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      let run = daemon.orphanedJob("0.5", "0", "0")
      checkpoint run.output & "\nCPU share " & $run.share
      check run.done
      # On Linux this check alone tells the fixed bridge from one that gives
      # the command a group of its own: there the stopped read is restarted
      # once the bridge joins, so the output is EIO either way. Keep it.
      check run.sameGroup
      check run.share < 0.5
      check "Input/output error" in run.output
      check "Interrupted" notin run.output
      check daemon.awaitNoLeases()

    test "orphaned_later_bridge_ends: a bridge whose group is orphaned " &
        "while its command runs joins the command's group before the " &
        "command reads the terminal, so the read is refused as alone":
      var daemon = startDaemon("rqjsol2", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      let run = daemon.orphanedJob("0", "0.5", "1.5")
      checkpoint run.output & "\nCPU share " & $run.share
      check run.done
      check run.share < 0.5
      check "Input/output error" in run.output
      check "Interrupted" notin run.output
      check daemon.awaitNoLeases()

    test "orphaned_later_bridge_ends_despite_a_zombie: a zombie the " &
        "command never reaps does not keep the bridge from joining":
      # macOS joins only while no member of the command's group is stopped,
      # and the kernel answers nothing about a zombie's details: a zombie
      # must count as not stopped, or the join never happens and every read
      # is stopped and interrupted instead of refused.
      var daemon = startDaemon("rqjsoz", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      # The zombie exists from the start, before the script exits and
      # orphans the bridge's group; the reader waits 1.5 s, past the join.
      let run = daemon.orphanedJob("0", "0.5", "0",
        reader = "(exit 0) & RQJS_HELPER=tty-reader RQJS_DELAY_MS=1500 " &
          "exec " & quoteShell(getAppFilename()))
      checkpoint run.output & "\nCPU share " & $run.share
      check run.done
      check "Input/output error" in run.output
      check "Interrupted" notin run.output
      check daemon.awaitNoLeases()

    test "keyboard_interrupt_reaches_the_pipeline: ^C on a bridged command " &
        "holding the terminal also interrupts the other member of its pipeline":
      # Without the bridge the terminal sends ^C to the whole pipeline; with
      # it, to the command's group, so the bridge must send it on to its own.
      var daemon = startDaemon("rqjski", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      shell.send(quoteShell(cliPath()) & " jobserver -- sleep 30 | " &
        "{ trap 'echo CAT-GOT-$((7*7))' INT; cat; echo CAT-END$((1+1)); }\n")
      let child = daemon.awaitRunningLease()
      prerequisite child > 0, "the bridge's lease never reported a child"
      prerequisite shell.awaitHandedTo(child), "no hand-over"
      shell.pump(500)
      prerequisite shell.awaitHandedTo(child), "no lasting hand-over"
      shell.send("\x03")
      let got = shell.expect("CAT-GOT-49", 15)
      shell.pump(1000)
      checkpoint shell.output
      check got
      check daemon.awaitNoLeases()

    # -----------------------------------------------------------------
    # Inherited dispositions and what a shared-group command leaves
    # -----------------------------------------------------------------

    test "inherited_ignored_interrupt_stays_ignored: a command started in " &
        "the background of a script keeps SIGINT ignored under jobserver, " &
        "run and acquire":
      var daemon = startDaemon("rqjsig", 4000)
      defer: daemon.stop()
      let rq = quoteShell(cliPath())
      for verb in ["jobserver --", "run --",
          "acquire --cpu 1000 --mem 64MiB --"]:
        let run = daemon.bashLine(rq & " " & verb &
          " sh -c 'kill -INT $$; echo SURVIVED$((1+1))' & wait", 60)
        checkpoint verb & ": " & run.output
        check "SURVIVED2" in run.output
      # A bridge inside it that joins its jobserver executes its command in
      # place; the command keeps SIGINT ignored there too.
      let nested = daemon.bashLine(rq & " jobserver -- sh -c " &
        quoteShell(rq & " jobserver --verbose -- sh -c " &
          quoteShell("kill -INT $$; echo SURVIVED$((1+1))")) & " & wait", 60)
      checkpoint "nested: " & nested.output
      check "joining the jobserver" in nested.output
      check "SURVIVED2" in nested.output

    test "shared_group_setsid_leftover_is_spared: a process the command " &
        "left in a session of its own outlives the bridge":
      var daemon = startDaemon("rqjsd7", 4000)
      defer: daemon.stop()
      let pidFile = daemon.root / "daemon.pid"
      let run = runq(daemon.env.withVars({HelperVar: "setsid-sleep"}),
        ["jobserver", "--", "sh", "-c", quoteShell(getAppFilename()) &
          " >/dev/null 2>&1 </dev/null & echo $! > " & quoteShell(pidFile) &
          "; sleep 0.5; exit 0"])
      checkpoint run.output
      check run.code == 0
      let leftover = pidFromFile(pidFile)
      prerequisite leftover > 0, "the command never started its daemon"
      sleep(2500)
      let survived = not processGone(leftover)
      check survived
      # The helper THIS test's command started.
      discard kill(Pid(leftover), SIGKILL)

    test "shared_group_orphans_are_reaped: an orphan that exits while the " &
        "command still runs does not stay a zombie of the bridge":
      # On macOS this holds by the platform: an orphan goes to launchd,
      # never to the bridge, so the bridge has no adopted zombie to reap.
      # The test still runs there, as a check that nothing the bridge does
      # leaves a zombie child of its own.
      var daemon = startDaemon("rqjsz2", 4000)
      defer: daemon.stop()
      var bridge = startProcess(cliPath(), env = daemon.env,
        args = ["jobserver", "--", "sh", "-c",
          "(sleep 0.2 &); (sleep 0.2 &); sleep 3"],
        options = {poStdErrToStdOut})
      defer: bridge.close()
      sleep(1500)
      var zombies = 0
      var unreadable = 0
      let table = execProcess(PsTool, args = ["-A", "-o", "ppid=,stat="],
        options = {poUsePath})
      for line in table.splitLines():
        let fields = line.splitWhitespace()
        if fields.len == 0: continue
        # A row whose state `ps` left empty cannot say whether it is a
        # zombie, so a child of the bridge in that state fails the case
        # rather than passing it unexamined.
        if fields[0] == $bridge.processID and fields.len < 2:
          inc unreadable
        elif fields.len == 2 and fields[0] == $bridge.processID and
            fields[1].startsWith("Z"):
          inc zombies
      check bridge.waitForExit(30_000) == 0
      check unreadable == 0
      check zombies == 0

    test "tostop_bridge_message_does_not_spin: with `stty tostop`, a " &
        "message the bridge writes while its command holds the terminal " &
        "neither loops nor stops the job":
      # The daemon is lost while the command runs, so a verbose resizable
      # bridge says it cannot report its width, from a group that is not in
      # front of a terminal with TOSTOP set.
      var daemon = startDaemon("rqjstt", 4000)
      defer: daemon.stop()
      defer: daemon.endLeaseGroups()
      var shell = daemon.interactiveShell()
      defer: shell.finish()
      shell.send("stty tostop\n")
      check shell.expect("rqjs$ ", 15)
      shell.send(quoteShell(cliPath()) & " jobserver --verbose --width 1:2 " &
        "-- sh -c 'sleep 4; echo DONE$((1+1))'; echo RC=$((7+$?))\n")
      let child = daemon.awaitRunningLease()
      prerequisite child > 0, "the bridge's lease never reported a child"
      prerequisite shell.awaitHandedTo(child), "no hand-over"
      let bridgePid = parentOf(child)
      prerequisite bridgePid > 0, "cannot read the command's parent"
      daemon.killDaemon()
      var share = -1.0
      let until = getMonoTime() + initDuration(seconds = 15)
      var done = false
      while not done and getMonoTime() < until:
        let sample = cpuShareOf(bridgePid)
        if sample >= 0.0: share = sample
        done = "RC=7" in shell.output
        if not done: shell.pump(200)
      checkpoint shell.output & "\nCPU share " & $share
      check "DONE2" in shell.output
      check done
      check "cannot report the width" in shell.output
      check share >= 0.0
      check share < 0.5

    test "broken_stderr_does_not_end_the_command: a bridge whose standard " &
        "error is a pipe nobody reads runs its command to its end":
      var daemon = startDaemon("rqjsse", 4000)
      defer: daemon.stop()
      let flag = daemon.root / "finished"
      let rc = daemon.root / "rc"
      # Standard error goes into a pipe whose reader has exited, so every
      # write the verbose bridge makes fails (EPIPE).
      # The bridge starts half a second after `true` has exited.
      let run = daemon.bashLine("{ sleep 0.5; " & quoteShell(cliPath()) &
        " jobserver --verbose -- sh -c " &
        quoteShell("sleep 1; echo yes > " & quoteShell(flag)) &
        " >/dev/null; echo $? > " & quoteShell(rc) & "; } 2>&1 | true", 60,
        daemon.env.withVars({"RUNQUOTA_TEST_MARK_RUNNING_DELAY_MS": "500"}))
      checkpoint run.output
      let finished = fileExists(flag)
      check finished
      check fileExists(rc) and readFile(rc).strip() == "0"

    test "stopped_leftover_is_continued_before_it_is_killed: a leftover " &
        "that stopped itself acts on the SIGTERM within the grace period":
      # Without a SIGCONT beside it, a SIGTERM waits for a stopped process
      # to be continued, so it would only be ended by SIGKILL.
      #
      # ONLY A BRIDGE SHARING ITS CALLER'S GROUP IS TESTED. When the bridge
      # leads its group, the end of its command's group is preceded by the
      # guard's retirement, and the guard is the last member whose parent
      # is outside the group: its exit orphans the group, and the kernel
      # itself sends a group so orphaned with a stopped member SIGHUP and
      # SIGCONT (POSIX `_exit`, "Consequences of Process Termination";
      # measured on Linux 6.12: the stopped leftover received SIGHUP before
      # the bridge's SIGTERM). The leader path's own SIGCONT is therefore
      # masked by the kernel's, and no test can tell whether it is sent.
      var daemon = startDaemon("rqjssc", 4000)
      defer: daemon.stop()
      let termed = daemon.root / "termed"
      let leftover = "trap " & quoteShell("echo TERMED > " &
        quoteShell(termed) & "; exit 0") & " TERM; kill -STOP $$; " &
        "sleep 300 & wait"
      let command = @[cliPath(), "jobserver", "--", "sh", "-c",
        "sh -c " & quoteShell(leftover) & " >/dev/null 2>&1 & " &
        "sleep 1; exit 0"]
      # The caller leads a group of its own and stays alive (the `; exit`
      # keeps the shell from replacing itself with the bridge, which would
      # then lead the group), so the group holding the stopped leftover is
      # never orphaned and only the bridge can continue the leftover.
      var caller = spawnSession(@[requireTool("sh"), "-c",
        command.mapIt(quoteShell(it)).join(" ") & "; exit $?"], daemon.env,
        terminal = false, logPath = daemon.root / "caller.log")
      defer: caller.finish()
      check caller.awaitExit(30)
      let until = getMonoTime() + initDuration(seconds = 3)
      while not fileExists(termed) and getMonoTime() < until:
        sleep(50)
      checkpoint readFile(daemon.root / "caller.log")
      check fileExists(termed)

    test "nested_bridge_leftovers_are_ended: what a nested bridge's command " &
        "leaves is ended even when the outer command exits first":
      # The inner bridge takes a lease of its own (MAKEFLAGS emptied, so it
      # does not join). The outer command exits while the inner one runs;
      # the inner command has left a process that ignores SIGTERM.
      var daemon = startDaemon("rqjsnb", 4000)
      defer: daemon.stop()
      let rq = quoteShell(cliPath())
      let pidFile = daemon.root / "stubborn.pid"
      let inner = "(trap '' TERM; exec sleep 300) >/dev/null 2>&1 & " &
        "echo $! > " & quoteShell(pidFile) & "; sleep 30"
      # One slot each, so the inner lease fits beside the outer one.
      let run = daemon.bashLine(rq & " jobserver --width 1 -- sh -c " &
        quoteShell("MAKEFLAGS= " & rq & " jobserver --width 1 -- sh -c " &
          quoteShell(inner) & " & sleep 1; exit 0"), 60)
      checkpoint run.output
      let stubborn = pidFromFile(pidFile)
      prerequisite stubborn > 0, "the inner command never started"
      let gone = goneWithin(stubborn, 6)
      check gone
      if not gone:
        # Only under a defect: the process THIS test's command started.
        discard kill(Pid(stubborn), SIGKILL)

    test "colon_tmpdir_leftovers_are_ended: with a ':' in TMPDIR, what a " &
        "shared-group command and a nested bridge's command leave is ended":
      # The bridge's FIFO, and so the path in RUNQUOTA_JOBSERVER_TREE, lies
      # under TMPDIR; a ':' in it must not split the path in that list.
      # Only macOS reads the list; on Linux the bridge finds its leftovers
      # as their subreaper, so this test passes there whatever the list
      # holds, and the encoding is checked by the unit test of `treeItem`.
      var daemon = startDaemon("rqjscl", 4000)
      defer: daemon.stop()
      let tmp = daemon.root / "t:mp"
      createDir(tmp)
      let env = daemon.env.withVars({"TMPDIR": tmp})
      let rq = quoteShell(cliPath())
      let own = daemon.root / "own.pid"
      let first = runq(env, ["jobserver", "--", "sh", "-c",
        "sh -c 'sleep 300 >/dev/null 2>&1 & echo $! > " & quoteShell(own) &
        "'; sleep 0.5; exit 0"])
      checkpoint first.output
      check first.code == 0
      let leftover = pidFromFile(own)
      prerequisite leftover > 0, "the command never started its leftover"
      let gone = goneWithin(leftover, 3)
      check gone
      if not gone:
        discard kill(Pid(leftover), SIGKILL)
      let stubbornFile = daemon.root / "stubborn.pid"
      let inner = "(trap '' TERM; exec sleep 300) >/dev/null 2>&1 & " &
        "echo $! > " & quoteShell(stubbornFile) & "; sleep 30"
      let second = daemon.bashLine(rq & " jobserver --width 1 -- sh -c " &
        quoteShell("MAKEFLAGS= " & rq & " jobserver --width 1 -- sh -c " &
          quoteShell(inner) & " & sleep 1; exit 0"), 60, env)
      checkpoint second.output
      let stubborn = pidFromFile(stubbornFile)
      prerequisite stubborn > 0, "the inner command never started"
      let stubbornGone = goneWithin(stubborn, 6)
      check stubbornGone
      if not stubbornGone:
        discard kill(Pid(stubborn), SIGKILL)

    test "session_leader_bridge_has_no_job_control: a bridge leading its " &
        "own session on a terminal runs its command in its own group, ^C " &
        "ends it by SIGINT, and a background job left in the session is " &
        "ended at exit":
      # A session leader's group is orphaned by definition (its parent is
      # outside the session), so the bridge does no job control there, as
      # under `ssh -t host runquota jobserver -- ...` or a terminal emulator
      # running it directly.
      var daemon = startDaemon("rqjssl", 4000)
      defer: daemon.stop()
      let pgidFile = daemon.root / "command.pgid"
      var bridge = spawnSession(@[cliPath(), "jobserver", "--", "sh", "-c",
        "ps -o pgid= -p $$ > " & quoteShell(pgidFile) & "; exec sleep 30"],
        daemon.terminalEnv(), terminal = true)
      defer: bridge.finish()
      let commandGroup = pidFromFile(pgidFile, 30)
      prerequisite commandGroup > 0, "the command never started"
      check commandGroup == bridge.pid
      # The pgid is visible before the shell has reaped ps. If ^C arrives
      # then, the shell can see a successful ps and go on to start sleep
      # after the interrupt. Wait for that same pid to exec sleep first.
      let command = daemon.awaitRunningLease(30)
      prerequisite command > 0, "the bridge's lease never reported a child"
      prerequisite bridge.awaitExec(command, "sleep"), "sleep never started"
      check getpgid(Pid(command)) == bridge.pid
      bridge.send("\x03")
      check bridge.awaitExit(15)
      checkpoint bridge.output
      check WIFSIGNALED(bridge.status) and WTERMSIG(bridge.status) == SIGINT
      check processGone(command)
      check daemon.awaitNoLeases()

      # An interactive shell in it: its background job takes a group of its
      # own but stays in the session, and is ended when the bridge's command
      # exits (the bridge ends what its command left by pid, sparing only
      # another session).
      let jobFile = daemon.root / "job.pid"
      var second = spawnSession(@[cliPath(), "jobserver", "--", "bash",
        "--norc", "--noprofile", "-i"], daemon.terminalEnv(),
        terminal = true)
      defer: second.finish()
      check second.expect("rqjs$ ", 30)
      second.send("sleep 300 & echo $! > " & quoteShell(jobFile) & "\n")
      let job = pidFromFile(jobFile, 15)
      prerequisite job > 0, "the background job never started"
      check getpgid(Pid(job)) != second.pid
      check getsid(Pid(job)) == second.pid
      second.send("exit\n")
      check second.awaitExit(15)
      let gone = goneWithin(job, 5)
      checkpoint second.output
      check gone
      if not gone:
        # Only under a defect: the job THIS test's shell started.
        discard kill(Pid(job), SIGKILL)

else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_jobserver_command", "POSIX",
    "its fixtures drive a private runquotad over a Unix-domain socket and POSIX process APIs; the Windows named-pipe daemon has its own tests (t_jobserver_command_windows)")
