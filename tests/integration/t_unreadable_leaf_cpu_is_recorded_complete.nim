## A run whose cgroup's `cpu.stat` cannot be read is recorded `complete`, and
## the launcher (`run`, `acquire`, `jobserver`) prints why nothing was judged.
##
## The command starts a busy process, does not wait for it and exits 0. The
## CONTROL is the same command under the built `runquota`, which can read the
## file: that row is `degraded` and nothing is printed. So the first row's
## `complete` means "not judged", and the printed reason is what tells.
##
## Falsifying mutations: marking the finish because the file could not be read
## (the first row is then `degraded`); not printing the reason, or losing it, in
## any of the three launchers (its output then lacks `cpu.stat`).
##
## THE ONE STAND-IN, and why: every cgroup v2 leaf has a readable `cpu.stat`,
## so this binary is compiled (`.nims` beside it) with the launcher looking for
## it under a name that does not exist, and re-executes itself as `runquota`.
## A file that is there and may not be read fails in the same `open`; only the
## system's words in the message differ.
## Everything else is real: the built `runquotad` and its store, the launcher's
## code, processes, and cgroups of a test-owned root.
when defined(linux):
  import std/[json, os, osproc, sequtils, streams, strtabs, strutils, times, unittest]
  import runquota_cli_support
  import runquota_cli_support/run_command
  import runquota_process
  import cgroup_test_root
  import daemon_binary
  import private_daemon_fixture

  const
    BurnSeconds = 1.0
    AsRunQuota = "RUNQUOTA_TEST_BINARY_IS_THE_CLI"
      ## Set for this binary's own child: it then runs as `runquota`.

  if paramCount() == 2 and paramStr(1) == "--burn":
    # Its own CPU time, not the clock's, so a busy host changes nothing.
    while cpuTime() < BurnSeconds: discard
    writeFile(paramStr(2), "burnt")
    # Still running, so nobody can have waited for it when the root ends.
    sleep(3_000)
    quit(0)
  if getEnv(AsRunQuota) == "1":
    exitWithStatus runThinApp("runquota")

  type Recorded = object
    code: int       ## The command's exit status.
    output: string  ## What the launcher and the command printed.
    problem: string ## What went wrong in the set-up, else "".
    grade: string   ## The row's `capture_completeness`.
    termination: string

  const Launches = {
    "run": @[],
    "acquire": @["--cpu", "1000", "--mem", "64MiB"],
    "jobserver": @["--width", "1", "--mem", "64MiB"]}
    ## Each launcher that prints for its command, and what it must be given.

  proc record(root, cgroupRoot, key, launcher, verb: string;
              options: seq[string]): Recorded =
    ## One run under `launcher VERB`, and the one row it left in a store of
    ## its own.
    let dir = root / key
    createDir(dir)
    let socket = dir / "ep" / "d.sock"
    # The fixture's daemon records nothing; this one must.
    var args = daemonArgs(dir, socket,
      ["--observation-db", dir / "observations.sqlite3",
       "--measurement", "capture=on"])
    args.keepItIf(it != "--no-write-stats")
    let daemon = startProcess(daemonPath(), env = privateEnv(socket),
      args = args, options = {poStdErrToStdOut})
    defer: stopOwned(daemon)
    if not awaitSocket(daemon, socket):
      result.problem = daemon.startupContext("the daemon did not bind")
      return
    let env = privateEnv(socket)
    var capture = false
    for _ in 0 ..< 600:
      capture = "\"capture_enabled\":true" in
        cli(env, ["observations", "--json"]).output
      if capture: break
      sleep(50)
    if not capture:
      result.problem = "capture never came on"
      return
    env[CgroupRootEnvVar] = cgroupRoot
    # `privateEnv` turns the memory cap mode off, which measures nothing.
    # `advisory` measures the tree and enforces nothing.
    env["RUNQUOTA_MEMORY_CAP"] = "advisory"
    env[AsRunQuota] = "1" # read by this binary only
    let marker = dir / "burnt"
    var run = startProcess(launcher, env = env,
      args = @[verb, "--stats-key", key] & options & @["--", "/bin/sh",
        "-c", "\"$0\" --burn \"$1\" >/dev/null 2>&1 & " &
        "i=0; while [ ! -e \"$1\" ] && [ $i -lt 400 ]; do " &
        "sleep 0.05; i=$((i+1)); done", getAppFilename(), marker],
      options = {poStdErrToStdOut})
    result.output = run.outputStream.readAll()
    result.code = run.waitForExit()
    run.close()
    if not fileExists(marker):
      result.problem = "the busy process did not use its CPU"
      return
    # The daemon writes the row after it has answered the finish. The other
    # lines of the answer are the table's heading, on stderr.
    var rows: seq[string]
    for _ in 0 ..< 200:
      rows = cli(env, ["stats", "export", key]).output.splitLines()
        .filterIt(it.startsWith("{"))
      if rows.len > 0: break
      sleep(50)
    if rows.len != 1:
      result.problem = "not exactly one row: " & $rows
      return
    let row = parseJson(rows[0])
    result.grade = row{"capture_completeness"}.getStr
    result.termination = row{"termination"}.getStr

  suite "a run whose leaf's CPU cannot be read":
    for (verb, options) in Launches:
      test verb & ": recorded complete, and it says why nothing was judged":
        var reason = ""
        let cgroupRoot = delegatedMemoryTestRoot(reason)
        if cgroupRoot.len == 0:
          echo "SKIPPED: " & reason
          skip()
        else:
          let root = scratchDir("rqcpustat")
          let unread = record(root, cgroupRoot, "unread", getAppFilename(),
            verb, options)
          let control = record(root, cgroupRoot, "control", cliPath(),
            verb, options)
          checkpoint "unread: " & $unread
          checkpoint "control: " & $control
          check unread.problem == ""
          check unread.code == 0
          check unread.termination == "exited"
          check unread.grade == "complete"
          check ("runquota " & verb & ": the CPU of the command's cgroup " &
            "could not be read") in unread.output
          check "cpu.stat" in unread.output
          check control.problem == ""
          check control.code == 0
          check control.termination == "exited"
          check control.grade == "degraded"
          check "could not be read" notin control.output
          removeDir(root)
          check removeTestRoot(cgroupRoot) == ""

when not defined(linux):
  import ../support/reasoned_skip
  platformUnavailable("t_unreadable_leaf_cpu_is_recorded_complete", "Linux",
    "cpu.stat is a Linux cgroup v2 file")
