## `runquota run` acts on a SIGTERM or SIGHUP that arrives before its command
## has started.
##
## THE DEFECT. The launcher installs its forwarding handler once the lease
## is granted, and the handler forwarded to "the child", which does not
## exist until the launch -- placement, `clone3` -- has returned. A signal in
## that window was dropped, and the launcher went on to start its command
## and run it to the end: told to stop, it ran. Seen as a launcher (and its
## placed tree) that outlived a stopped overhead gate's SIGTERM to its whole
## run by more than twenty seconds, keeping the gate's cgroup root alive.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * A signal the handler gets before there is a child is sent to the child
##   the moment it exists (`childStarted`), and one it gets after that goes
##   straight to the child. Mutation: the handler dropping a signal that
##   finds no child (the sleeper then runs on).
## * A launcher that has such a signal when it is about to launch starts
##   nothing: through a real private `runquotad`, `runRun` returns 128 + the
##   signal and its command never ran. Mutation: dropping the check before
##   the launch (the command then runs and the run returns 0).
##
## WHY THE HANDLER IS CALLED DIRECTLY. The window is the launch itself, a
## few milliseconds that no test can aim a real signal into reliably. The
## handler is called as the kernel would call it (`terminationHandlerForTests`
## is the handler, not a copy), and the rest -- the forwarding `kill(2)`, the
## child, the daemon, the lease -- is real. NO OTHER MOCKS.

import reasoned_skip

when defined(posix):
  import std/[os, osproc, posix, strtabs, times]

  import runquota_core
  import runquota_cli_support/run_command
  import daemon_binary
  import private_daemon_fixture

  proc endsWithin(p: Process; millis: int): bool =
    let deadline = epochTime() + millis / 1000
    while epochTime() < deadline:
      if not p.running:
        return true
      sleep(10)
    not p.running

  proc sleeper(): Process =
    startProcess(findExe("sleep", followSymlinks = false), args = ["60"])

  suite "a termination signal before the command starts":
    test "one that finds no child is sent to the child when it starts":
      resetTerminationForTests()
      terminationHandlerForTests(SIGTERM)
      check pendingTerminationSignal() == SIGTERM
      var child = sleeper()
      defer:
        if child.running:
          child.kill()
        discard child.waitForExit()
        child.close()
      childStarted(child.processID)
      check child.endsWithin(5000)
      check child.waitForExit() == 128 + SIGTERM or
        child.waitForExit() == -SIGTERM
      childEnded()
      resetTerminationForTests()

    test "one after the child started goes to it at once":
      resetTerminationForTests()
      var child = sleeper()
      defer:
        if child.running:
          child.kill()
        discard child.waitForExit()
        child.close()
      childStarted(child.processID)
      check child.running
      # SIGTERM, not SIGHUP, though the handler treats both alike: a child
      # started under `nohup` inherits SIGHUP ignored and would outlive it.
      terminationHandlerForTests(SIGTERM)
      check child.endsWithin(5000)
      check pendingTerminationSignal() == 0
      childEnded()
      resetTerminationForTests()

    test "a launcher with one pending at its launch starts nothing":
      let root = scratchDir("rqrunsig")
      let socket = root / "d.sock"
      let env = privateEnv(socket)
      let daemon = launchOwned(root, socket, env, daemonArgs(root, socket))
      defer:
        stopOwned(daemon)
        removeDir(root)
      # `runRun` reads its endpoint from this process's environment.
      var saved: seq[(string, string, bool)]
      for key in ["RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_SOCKET",
                  "RUNQUOTA_MEMORY_CAP"]:
        saved.add((key, getEnv(key), existsEnv(key)))
        putEnv(key, env[key])
      defer:
        for (key, value, existed) in saved:
          if existed: putEnv(key, value) else: delEnv(key)
      let marker = root / "ran"
      resetTerminationForTests()
      terminationHandlerForTests(SIGTERM)
      let code = runRun(@["--width", "1", "--adapter", "none", "--",
          "/bin/sh", "-c", "touch '" & marker & "'"],
        proc (message: string; last: Diagnostic): string = message,
        "test")
      resetTerminationForTests()
      check code == 128 + SIGTERM
      check not fileExists(marker)
else:
  platformUnavailable("t_run_signal_before_launch", "POSIX",
    "SIGTERM and SIGHUP forwarding is POSIX-only")
