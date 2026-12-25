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
## * `runquota acquire` has one rule with one dividing line, its look for a
##   signal directly before the launch. A signal that came before it: nothing
##   is started. One that comes after it, while the command is being started:
##   the command gets it as soon as it exists. Both sides have a case.
##
## WHY THE HANDLER IS CALLED DIRECTLY. The window is the launch itself, a
## few milliseconds that no test can aim a real signal into reliably. The
## handler is called as the kernel would call it (`terminationHandlerForTests`
## is the handler, not a copy), and the rest -- the forwarding `kill(2)`, the
## child, the daemon, the lease -- is real. NO OTHER MOCKS.

import reasoned_skip

when defined(posix):
  import std/[os, osproc, posix, strtabs, strutils, times]

  import runquota_client
  import runquota_core
  import runquota_exec
  import runquota_process
  import runquota_process/stop_forwarding
  from runquota_ipc import endpointForPath
  import runquota_cli_support/run_command
  from runquota_cli_support/bridge_join import ignoredAtStart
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

  proc signalledDuringLaunch(signalNumber: cint): TerminationHooks =
    ## The hooks of `runquota acquire`, with `signalNumber` raised in this
    ## process right after `acquire` looked for a signal and found none.
    let hooks = acquireTerminationHooks()
    result = hooks
    result.beforeLaunch = proc (): int {.gcsafe, raises: [].} =
      result = hooks.beforeLaunch()
      discard posix.kill(getpid(), signalNumber)

  template usePrivateEndpoint(env: StringTableRef) =
    ## Until the end of the test, a client in THIS process finds the test's
    ## own daemon by the private policy. Otherwise the host's applies, and on
    ## a host with a `runquota` account it refuses a directory this user owns.
    var saved: seq[(string, string, bool)]
    for key in ["RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_SOCKET",
                "RUNQUOTA_MEMORY_CAP"]:
      saved.add((key, getEnv(key), existsEnv(key)))
      putEnv(key, env[key])
    defer:
      for (key, value, existed) in saved:
        if existed: putEnv(key, value) else: delEnv(key)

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

    test "acquire with one pending at its launch starts nothing":
      # `runWithLease` with the hooks `runquota acquire` passes it. Mutation:
      # `beforeLaunch` not reporting the signal.
      let root = scratchDir("rqacqpend")
      let socket = root / "d.sock"
      let env = privateEnv(socket)
      let daemon = launchOwned(root, socket, env, daemonArgs(root, socket))
      defer:
        stopOwned(daemon)
        removeDir(root)
      usePrivateEndpoint(env)
      var client = connect(endpointForPath(socket))
      defer: client.close()
      var session = client.registerSession("acquire-pending", "0")
      let marker = root / "ran"
      resetStopForTests()
      forwardStop(SIGTERM)
      let execution = session.runWithLease(
        resourceRequest("pending", milliCpu(1000), bytes(1'u64 shl 26)),
        commandSpec(["/bin/sh", "-c", "touch '" & marker & "'"]),
        waitForQueued = true, signals = acquireTerminationHooks())
      resetStopForTests()
      signal(SIGTERM, SIG_DFL)
      signal(SIGHUP, SIG_DFL)
      signal(SIGINT, SIG_DFL)
      check execution.stoppedBySignal == SIGTERM
      check not fileExists(marker)
      check execution.leaseReleased
      check cli(env, ["leases", "--json"]).output.strip() ==
        "{\"leases\":[]}"

    for signalNumber in [SIGTERM, SIGINT]:
      test "acquire, signal " & $signalNumber &
          " during the launch: sent to the command once it exists":
        # The other side of the same line: the signal comes after `acquire`
        # looked for one and before there is a command to send it to. It is
        # raised in this process at exactly that point. Mutation: the start
        # not sending a kept signal; the command then runs its 20 s.
        if ignoredAtStart(signalNumber):
          echo "SKIPPED: this process was started with signal ",
            signalNumber, " ignored, and `acquire` keeps it ignored"
          skip()
        else:
          let root = scratchDir("rqacqrace")
          let socket = root / "d.sock"
          let env = privateEnv(socket)
          let daemon = launchOwned(root, socket, env, daemonArgs(root, socket))
          defer:
            stopOwned(daemon)
            removeDir(root)
          usePrivateEndpoint(env)
          var client = connect(endpointForPath(socket))
          defer: client.close()
          var session = client.registerSession("acquire-race", "0")
          resetStopForTests()
          let started = epochTime()
          let execution = session.runWithLease(
            resourceRequest("race", milliCpu(1000), bytes(1'u64 shl 26)),
            commandSpec([findExe("sleep", followSymlinks = false), "20"]),
            waitForQueued = true, signals = signalledDuringLaunch(signalNumber))
          let seconds = epochTime() - started
          resetStopForTests()
          signal(SIGTERM, SIG_DFL)
          signal(SIGHUP, SIG_DFL)
          signal(SIGINT, SIG_DFL)
          checkpoint "ended after " & $seconds & " s"
          # The command was started, and ended by the signal.
          check execution.stoppedBySignal == 0
          check seconds < 10.0
          check execution.leaseReleased
          check cli(env, ["leases", "--json"]).output.strip() ==
            "{\"leases\":[]}"

    test "acquire, once its command is reaped: no signal goes to its old pid":
      # The pid may name another process by then. SIGCONT, so that the
      # mutation signals a stranger with nothing that could harm it.
      # Mutation: `launchForwarding` leaving its target set at the reap.
      let root = scratchDir("rqacqreap")
      let socket = root / "d.sock"
      let env = privateEnv(socket)
      let daemon = launchOwned(root, socket, env, daemonArgs(root, socket))
      defer:
        stopOwned(daemon)
        removeDir(root)
      usePrivateEndpoint(env)
      var client = connect(endpointForPath(socket))
      defer: client.close()
      var session = client.registerSession("acquire-reaped", "0")
      for handler in [forwardStop, forwardStopToGroup]:
        resetStopForTests()
        let execution = session.runWithLease(
          resourceRequest("reaped", milliCpu(1000), bytes(1'u64 shl 26)),
          commandSpec(["/bin/sh", "-c", "exit 3"]),
          waitForQueued = true, signals = acquireTerminationHooks())
        check execution.process.exitCode == 3
        check pendingStop() == 0
        handler(SIGCONT)
        check pendingStop() == SIGCONT
      resetStopForTests()
      signal(SIGTERM, SIG_DFL)
      signal(SIGHUP, SIG_DFL)
      signal(SIGINT, SIG_DFL)
else:
  platformUnavailable("t_run_signal_before_launch", "POSIX",
    "SIGTERM and SIGHUP forwarding is POSIX-only")
