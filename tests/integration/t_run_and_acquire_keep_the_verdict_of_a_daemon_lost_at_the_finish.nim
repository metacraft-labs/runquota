## `runquota run -- CMD` and `runquota acquire -- CMD` when the daemon is lost
## AFTER the command was reported running: the command's verdict stands.
##
## THE DEFECT. Both launchers ran their command to its end and then sent the
## finish and the release over a socket whose daemon had been killed. The
## write failed with EPIPE, an `OSError` rather than a `RunQuotaClientError`,
## which `run`'s handler did not catch and which `runWithGrantedLease`
## re-raised for `acquire`. Both exited 1 with nothing but "Broken pipe" on
## the terminal, and `acquire`, which captures its command's output and
## prints it after the finish, dropped that output entirely.
##
## THE CONTRACT (the user guide, `docs/book-isonim/content/usage_guide/cli.md`,
## `runquota acquire` and `runquota run` exit status, and `run`'s EXIT STATUS
## in `run_command.nim`): once the command has been reported running, a
## daemon lost at the finish or the release does not change the exit status,
## every byte the command wrote is printed, and the loss is said ONCE on
## standard error.
##
## NO MOCKS. The built CLI, a real private `runquotad` on a scratch socket,
## killed with SIGKILL so its socket closes under its clients, as a crash
## does. The command waits for a file this test creates after the kill, so
## the finish is always sent to a daemon that is already gone (no race with
## a fixed sleep). Only processes this file started are signalled.
##
## THE CONTROL keeps the daemon alive: the same commands exit with the same
## statuses and print the same output, and nothing is said about a lost
## daemon. Without it the "said once" check could pass on a launcher that
## says it every time.

when defined(posix):
  import std/[json, monotimes, os, osproc, streams, strtabs, strutils, times,
    unittest]

  import daemon_binary
  import private_daemon_fixture

  const LostNotice = "the daemon was lost"
    ## The words of the one notice each launcher writes; the full line is
    ## `runquota <verb>: the daemon was lost after the command ran (...)`.

  type
    Daemon = object
      root, socket: string
      env: StringTableRef
      process: Process
      stopped: bool

    Launched = object
      process: Process
      started, go: string

    Ended = tuple[code: int, stdout, stderr: string]

  proc startDaemon(prefix: string): Daemon =
    result.root = scratchDir(prefix)
    result.socket = result.root / "d.sock"
    result.env = privateEnv(result.socket)
    for key in ["RUNQUOTA_JOBSERVER_FIFO", "RUNQUOTA_BRIDGE_LEASE",
        "MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS"]:
      result.env.del(key)
    result.process = launchOwned(result.root, result.socket, result.env,
      daemonArgs(result.root, result.socket, ["--cpu-milli", "4000"]))

  proc stop(daemon: var Daemon) =
    if not daemon.stopped:
      stopOwned(daemon.process)
      daemon.stopped = true
    removeDir(daemon.root)

  proc killDaemon(daemon: var Daemon) =
    ## SIGKILL to the daemon THIS test started: its socket closes under its
    ## clients at once. Stopped politely, it would wait for their leases.
    daemon.process.kill()
    discard daemon.process.waitForExit(10_000)
    stopOwned(daemon.process)
    daemon.stopped = true

  proc runningLeases(daemon: Daemon): int =
    let answer = cli(daemon.env, ["leases", "--json"])
    if answer.code != 0: return 0
    try:
      for lease in parseJson(answer.output)["leases"]:
        if lease["state"].getStr() == "running" and
            lease{"child_process_id"}.getInt() > 0:
          inc result
    except CatchableError:
      return 0

  proc awaitRunning(daemon: Daemon; count: int; seconds = 60): bool =
    let deadline = getMonoTime() + initDuration(seconds = seconds)
    while getMonoTime() < deadline:
      if daemon.runningLeases() >= count: return true
      sleep(50)

  proc launch(daemon: Daemon; name: string; verbArgs: openArray[string];
              tail: string): Launched =
    ## `runquota <verbArgs> -- sh -c '...'`: the command marks that it has
    ## started, waits for this test's go file, prints `<name>-output` and
    ## runs `tail` (its exit).
    result.started = daemon.root / (name & ".started")
    result.go = daemon.root / (name & ".go")
    let script = "echo started > " & quoteShell(result.started) &
      "; while [ ! -e " & quoteShell(result.go) & " ]; do sleep 0.05; done" &
      "; echo " & name & "-output; " & tail
    result.process = startProcess(cliPath(), env = daemon.env,
      args = @verbArgs & @["--", "sh", "-c", script],
      # Explicitly empty: `startProcess`'s default merges stderr into
        # stdout, and where the notice goes is part of the contract.
      options = {})

  proc release(launched: Launched) =
    writeFile(launched.go, "")

  proc ended(launched: var Launched): Ended =
    ## Output is a few lines, far below a pipe's buffer, so reading one
    ## stream to its end before the other cannot block the CLI.
    result.stdout = launched.process.outputStream.readAll()
    result.stderr = launched.process.errorStream.readAll()
    result.code = launched.process.waitForExit(60_000)
    launched.process.close()

  proc awaitFiles(paths: openArray[string]; seconds = 30): bool =
    ## The daemon hears `LeaseRunning` once the command is launched, which
    ## can be before the shell has run its first line.
    let deadline = getMonoTime() + initDuration(seconds = seconds)
    while getMonoTime() < deadline:
      var all = true
      for path in paths:
        if not fileExists(path): all = false
      if all: return true
      sleep(50)

  proc probe(lose: bool; tail: string): seq[(string, Ended)] =
    ## Both launchers, with the daemon lost (or kept) after both commands
    ## were reported running and before either ends. The verdicts are
    ## returned and checked by `expectVerdicts` INSIDE the test body:
    ## `check` in a plain proc reports a failure but leaves the test `[OK]`.
    var daemon = startDaemon(if lose: "rqlf" else: "rqlk")
    defer: daemon.stop()
    var acquire = daemon.launch("acquire",
      ["acquire", "--cpu", "1000", "--mem", "64MiB"], tail)
    var run = daemon.launch("run", ["run", "--width", "1"], tail)
    var reaped = false
    defer:
      # A failure before the go files leaves the commands waiting: release
      # them so nothing this test started outlives it.
      if not reaped:
        acquire.release()
        run.release()
        discard acquire.process.waitForExit(30_000)
        discard run.process.waitForExit(30_000)
    prerequisite daemon.awaitRunning(2),
      "both commands were never reported running"
    prerequisite awaitFiles([acquire.started, run.started]),
      "a command reported running never started"
    if lose:
      daemon.killDaemon()
    acquire.release()
    run.release()
    let acquired = acquire.ended()
    let ran = run.ended()
    reaped = true
    @[("acquire", acquired), ("run", ran)]

  template expectVerdicts(lose: bool; tail: string; expected: int) =
    for (verb, outcome) in probe(lose, tail):
      checkpoint verb & " (daemon " & (if lose: "lost" else: "kept") &
        ", tail " & tail & "): exit " & $outcome.code & "\nstdout: " &
        outcome.stdout & "\nstderr: " & outcome.stderr
      check outcome.code == expected
      check (verb & "-output") in outcome.stdout
      if lose:
        check outcome.stderr.count(LostNotice) == 1
        check ("runquota " & verb & ": " & LostNotice) in outcome.stderr
      else:
        check LostNotice notin outcome.stderr
        check "Broken pipe" notin outcome.stderr

  suite "run and acquire keep the verdict of a daemon lost at the finish":
    test "lost_at_the_finish_success: a command that exits 0 after the " &
        "daemon was killed exits 0, its output is printed, and the loss is " &
        "said once":
      expectVerdicts(lose = true, tail = "exit 0", expected = 0)

    test "lost_at_the_finish_failure: the command's own non-zero status " &
        "is kept, not replaced by 1":
      expectVerdicts(lose = true, tail = "exit 7", expected = 7)

    test "kept_control: with the daemon alive the same commands exit with " &
        "their own status, print their output, and say nothing of a loss":
      expectVerdicts(lose = false, tail = "exit 0", expected = 0)
      expectVerdicts(lose = false, tail = "exit 7", expected = 7)

else:
  # A file with no case here would print nothing and exit 0, which the
  # runner refuses (scripts/test_case_verdict.sh): it reports one skipped
  # case carrying its capability record instead.
  import ../support/reasoned_skip
  platformUnavailable(
    "t_run_and_acquire_keep_the_verdict_of_a_daemon_lost_at_the_finish",
    "POSIX",
    "not ported: it SIGKILLs a private runquotad on a Unix-domain socket so the socket closes under its clients (private_daemon_fixture); the Windows named-pipe daemon has its own fixture (windows_daemon_fixture) and this file has no cases on it")
