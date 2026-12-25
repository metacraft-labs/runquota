## A stopped `runquota acquire -- CMD` stops CMD, waits for it, gives the
## lease back after it and reports its status, as `runquota run` does.
##
## THE DEFECT. `acquire` installed no signal handlers. SIGTERM, SIGHUP or
## SIGINT ended it at once and CMD ran on: a stopped commit left its compiler
## checks running, holding their share of the budget.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * Every signal reaches the command, the launcher waits for it, the lease
##   is `running` until then and gone afterwards, and the command's own exit
##   status comes back. Mutations: `acquire` passing no hooks (it exits at
##   once); the handler ending the launcher once it has forwarded.
## * SIGINT reaches the command's whole process group: `acquire` starts the
##   command in a group of its own, where the terminal's Ctrl-C does not
##   reach. Mutation: sending it to the command alone (its child runs on).
## * A command that ignores the signal keeps its lease and its launcher.
## * The same without a daemon, and through a nested `acquire`. Mutation: the
##   daemonless path without the hooks.
## * SIGHUP or SIGINT ignored at the start (`nohup`, a background job) stays
##   ignored, SIGINT while the request waits too. Mutations: installing
##   either handler regardless; not ignoring SIGINT again at the start.
## * Once the command has ended a signal ends `acquire`, which may be writing
##   output that nobody reads. Mutation: the handlers left in place.
## * SIGKILL to the launcher, which nothing can forward: the command runs on,
##   its lease is `supervisor_lost` and still held, and the next request for
##   the whole budget is granted only after the command has ended.
##
## `runquota run` goes through the same table where the two must agree. It is
## left out for SIGINT, which it leaves to the terminal.
##
## NO MOCKS. The built CLI, a real private `runquotad`, real signals sent to
## the launcher this test started. The commands wait for files this test
## creates, so no verdict depends on how fast the host is, and each ends by
## itself after a minute if the test fails.

import ../support/reasoned_skip

when defined(posix):
  import std/[monotimes, os, osproc, posix, streams, strtabs, strutils, times,
    unittest]

  import daemon_binary
  import private_daemon_fixture

  const
    BudgetMilli = "1000"
    StillThereMillis = 1000
      ## How long something that must NOT end is watched.

  var heard {.volatile.}: cint = 0
  proc hear(sig: cint) {.noconv.} = heard = sig

  if paramCount() == 2 and paramStr(1) == "--hear":
    # A command that listens for the signals although it was started with one
    # of them ignored. A shell cannot: it keeps an ignored signal ignored.
    signal(SIGHUP, hear)
    signal(SIGINT, hear)
    let dir = paramStr(2)
    writeFile(dir / "ready", "")
    for _ in 0 ..< 600:
      if fileExists(dir / "go"): break
      sleep(100)
    writeFile(dir / "end", $heard)
    quit(0)

  type Scene = object
    root: string
    env: StringTableRef
    daemon: Process ## nil without a daemon

  proc openScene(withDaemon = true): Scene =
    result.root = scratchDir("rqacqsig")
    let socket = result.root / "d.sock"
    result.env = privateEnv(socket)
    # Nothing of a lease or a jobserver this test itself runs under.
    for key in ["RUNQUOTA_JOBSERVER_FIFO", "RUNQUOTA_BRIDGE_LEASE",
        "RUNQUOTA_PARENT_LEASE", "RUNQUOTA_PARENT_CPU_MILLI",
        "RUNQUOTA_PARENT_MEMORY_BYTES", "RUNQUOTA_STRICT", "MAKEFLAGS",
        "MFLAGS", "CARGO_MAKEFLAGS"]:
      result.env.del(key)
    if withDaemon:
      result.daemon = launchOwned(result.root, socket, result.env,
        daemonArgs(result.root, socket, ["--cpu-milli", BudgetMilli]))

  proc close(scene: Scene) =
    # Lets every command of this scene end, whatever the test found.
    writeFile(scene.root / "go", "")
    if not scene.daemon.isNil:
      stopOwned(scene.daemon)
    removeDir(scene.root)

  proc launcherArgs(verb: string): seq[string] =
    if verb == "run": @["run", "--width", "1", "--adapter", "none", "--"]
    else: @["acquire", "--cpu", BudgetMilli, "--mem", "64MiB", "--"]

  proc start(scene: Scene; verb: string; command: varargs[string]): Process =
    startProcess(cliPath(), env = scene.env,
      args = launcherArgs(verb) & @command, options = {poStdErrToStdOut})

  proc awaitFile(path: string): bool =
    let deadline = getMonoTime() + initDuration(seconds = 30)
    while getMonoTime() < deadline:
      if fileExists(path):
        return true
      sleep(20)
    false

  proc leases(scene: Scene): string =
    cli(scene.env, ["leases", "--json"]).output.strip()

  proc finish(launcher: Process): tuple[code: int; output: string] =
    ## The launcher's status. One that has not ended after 30 s is killed.
    let code = launcher.waitForExit(30_000)
    (code, launcher.outputStream.readAll())

  proc sendTo(launcher: Process; sig: cint) =
    prerequisite(posix.kill(Pid(launcher.processID), sig) == 0,
      "the launcher ended before it was signalled")

  # The commands. `$1` is the scene's folder. `ready` appears once the traps
  # are set. The waits are bounded: 600 steps of 0.1 s.
  const
    AwaitGo = "i=0; while [ ! -e \"$1/go\" ] && [ $i -lt 600 ]; do " &
      "sleep 0.1; i=$((i+1)); done; "
    OnSignal = "stop() { echo got > \"$1/got\"; " & AwaitGo &
      "echo end > \"$1/end\"; exit 42; }; " &
      "trap 'stop \"$1\"' TERM HUP INT; echo > \"$1/ready\"; " &
      "i=0; while [ $i -lt 600 ]; do sleep 0.1; i=$((i+1)); done"
    Deaf = "trap '' TERM HUP INT; echo > \"$1/ready\"; " & AwaitGo &
      "echo end > \"$1/end\""
    Plain = "echo > \"$1/ready\"; exec sleep 60"
    WithChild = "sh -c 'echo $$ > \"$1/pid\"; echo > \"$1/ready\"; " &
      "exec sleep 60' sh \"$1\"; exit 7"
    Loud = "head -c 300000 /dev/zero; echo > \"$1/ready\""

  proc startReady(scene: Scene; verb, script: string): Process =
    result = scene.start(verb, "sh", "-c", script, "sh", scene.root)
    if not awaitFile(scene.root / "ready"):
      result.kill()
      let said = result.finish()
      result.close()
      raise newException(IOError, "the command never started: " & said.output)

  let matrix = [ # not a const: the numbers come from <signal.h> on macOS
    ("acquire", SIGTERM), ("acquire", SIGHUP),
    ("acquire", SIGINT), ("run", SIGTERM), ("run", SIGHUP)]

  suite "a stopped launcher stops its command":
    setup:
      # What the launchers inherit, whatever started this test.
      signal(SIGHUP, SIG_DFL)
      signal(SIGINT, SIG_DFL)

    for (verb, sig) in matrix:
      test verb & ", signal " & $sig & ": the command's own ending is " &
          "awaited, and then the lease is given back":
        let scene = openScene()
        defer: scene.close()
        let launcher = scene.startReady(verb, OnSignal)
        defer: launcher.close()
        launcher.sendTo(sig)
        check awaitFile(scene.root / "got")
        check launcher.running
        check "\"state\":\"running\"" in scene.leases
        check not fileExists(scene.root / "end")
        writeFile(scene.root / "go", "")
        let ended = launcher.finish()
        checkpoint ended.output
        check fileExists(scene.root / "end")
        check ended.code == 42
        check scene.leases == "{\"leases\":[]}"

      test verb & ", signal " & $sig & ": a command it kills is " &
          "reported as 128 + the signal":
        let scene = openScene()
        defer: scene.close()
        let launcher = scene.startReady(verb, Plain)
        defer: launcher.close()
        launcher.sendTo(sig)
        let ended = launcher.finish()
        checkpoint ended.output
        check ended.code == 128 + int(sig)
        check scene.leases == "{\"leases\":[]}"

    for verb in ["acquire", "run"]:
      test verb & ": a command that ignores the signal keeps its lease":
        let scene = openScene()
        defer: scene.close()
        let launcher = scene.startReady(verb, Deaf)
        defer: launcher.close()
        launcher.sendTo(SIGTERM)
        sleep(StillThereMillis)
        check launcher.running
        check "\"state\":\"running\"" in scene.leases
        writeFile(scene.root / "go", "")
        let ended = launcher.finish()
        checkpoint ended.output
        check fileExists(scene.root / "end")
        check ended.code == 0
        check scene.leases == "{\"leases\":[]}"

      test verb & ": killed, it leaves the command, and the daemon holds " &
          "the lease until the command has ended":
        let scene = openScene()
        defer: scene.close()
        let launcher = scene.startReady(verb, Deaf)
        defer: launcher.close()
        launcher.sendTo(SIGKILL)
        discard launcher.waitForExit(30_000)
        let next = scene.start("acquire", "true")
        defer: next.close()
        sleep(StillThereMillis)
        check next.running
        check "\"state\":\"supervisor_lost\"" in scene.leases
        check not fileExists(scene.root / "end")
        writeFile(scene.root / "go", "")
        let ended = next.finish()
        checkpoint ended.output
        check fileExists(scene.root / "end")
        check ended.code == 0
        check scene.leases == "{\"leases\":[]}"

    test "acquire, SIGINT: the command's child is interrupted too":
      let scene = openScene()
      defer: scene.close()
      let launcher = scene.startReady("acquire", WithChild)
      defer: launcher.close()
      launcher.sendTo(SIGINT)
      # The shell ends once its child has. A child that was not interrupted
      # sleeps for a minute, past the 30 s that `finish` waits.
      let ended = launcher.finish()
      checkpoint ended.output
      check ended.code == 128 + int(SIGINT)
      # Not every shell waits for its child: the child itself must be gone.
      let child = Pid(parseInt(readFile(scene.root / "pid").strip()))
      var gone = false
      for _ in 0 ..< 100:
        gone = posix.kill(child, 0) != 0
        if gone: break
        sleep(50)
      check gone

    for withDaemon in [true, false]:
      test "acquire can be stopped once its command has ended, " &
          (if withDaemon: "with a daemon" else: "without one"):
        # Its output is more than the pipe holds and nobody reads it.
        let scene = openScene(withDaemon)
        defer: scene.close()
        let launcher = scene.startReady("acquire", Loud)
        defer: launcher.close()
        if withDaemon:
          let deadline = getMonoTime() + initDuration(seconds = 30)
          while scene.leases != "{\"leases\":[]}" and
              getMonoTime() < deadline:
            sleep(20)
          check scene.leases == "{\"leases\":[]}"
        sleep(StillThereMillis)
        check launcher.running # it is writing
        launcher.sendTo(SIGTERM)
        check launcher.waitForExit(30_000) == 128 + int(SIGTERM)

    test "acquire started with SIGINT ignored ignores it while it waits too":
      let scene = openScene()
      defer: scene.close()
      let holder = scene.startReady("acquire", Deaf)
      defer: holder.close()
      signal(SIGINT, SIG_IGN)
      let waiting = scene.start("acquire", "true")
      defer: waiting.close()
      signal(SIGINT, SIG_DFL)
      let deadline = getMonoTime() + initDuration(seconds = 30)
      while "\"state\":\"queued\"" notin scene.leases and
          getMonoTime() < deadline:
        sleep(20)
      check "\"state\":\"queued\"" in scene.leases
      waiting.sendTo(SIGINT)
      sleep(StillThereMillis)
      check waiting.running
      writeFile(scene.root / "go", "")
      check waiting.finish().code == 0
      check holder.finish().code == 0

    test "a nested acquire passes the signal on":
      let scene = openScene()
      defer: scene.close()
      let launcher = scene.startReady("acquire",
        "exec '" & cliPath() & "' acquire --cpu 1000 --mem 64MiB -- " &
        "sh -c '" & OnSignal.replace("'", "'\\''") & "' sh \"$1\"")
      defer: launcher.close()
      launcher.sendTo(SIGTERM)
      check awaitFile(scene.root / "got")
      writeFile(scene.root / "go", "")
      let ended = launcher.finish()
      checkpoint ended.output
      check ended.code == 42
      check scene.leases == "{\"leases\":[]}"

    test "acquire with no daemon passes the signal on":
      let scene = openScene(withDaemon = false)
      defer: scene.close()
      let launcher = scene.startReady("acquire", OnSignal)
      defer: launcher.close()
      launcher.sendTo(SIGTERM)
      check awaitFile(scene.root / "got")
      check launcher.running
      writeFile(scene.root / "go", "")
      let ended = launcher.finish()
      checkpoint ended.output
      check ended.code == 42

    for (name, sig) in [("SIGHUP", SIGHUP), ("SIGINT", SIGINT)]:
      test "acquire started with " & name & " ignored goes on ignoring it":
        let scene = openScene()
        defer: scene.close()
        signal(sig, SIG_IGN)
        let launcher = scene.startReady("acquire",
          "exec '" & getAppFilename() & "' --hear \"$1\"")
        defer: launcher.close()
        signal(sig, SIG_DFL)
        launcher.sendTo(sig)
        sleep(StillThereMillis)
        check launcher.running
        writeFile(scene.root / "go", "")
        let ended = launcher.finish()
        checkpoint ended.output
        check readFile(scene.root / "end") == "0" # nothing was passed on
        check ended.code == 0
else:
  platformUnavailable("t_acquire_forwards_termination_signals", "POSIX",
    "termination signals are POSIX-only")
