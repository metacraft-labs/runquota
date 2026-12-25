## A RESTART SCENE'S ORDERLY STOP FREES ITS ENDPOINT, OR SAYS AT THE STOP
## THAT IT DID NOT.
##
## The restart scenarios (`tests/support/daemon_restart_fixture.nim`) stop a
## daemon and start the next one on the same private endpoint. A private
## `runquotad` refuses any endpoint that already exists ("private RunQuota
## endpoint already exists"), by design: without the launcher's locks it
## cannot tell a dead daemon's socket from a starting one's. So the next
## daemon binds only if the stop before it removed the socket, and a stop
## that did not -- because the daemon had to be killed at the end of the
## stop budget, or crashed on its way out -- used to surface only later, as
## that refusal, with nothing to say which daemon left the path or why. That
## is how `t_unreadable_lease_file_grants_nothing` once failed on a loaded CI
## host: its case stopped one daemon and started another, and the second
## found the first one's socket.
##
## THE CASES:
##
## * a daemon that cannot finish its orderly stop within the budget is
##   reported AT THE STOP, naming that it was killed and the socket it left;
## * CONTROL: an orderly stop leaves nothing at the endpoint, and the next
##   daemon binds it;
## * a process that still runs at its limit has not finished, and asking does
##   not end it. The cases about a lost lease rest on that answer.
##   CONTROL: one that ends within its limit has finished.
##   Mutations: `finishedWithin` that waits with `waitForExit(limit)`, which
##   KILLS the process at the limit, and one that answers true there.
##
## NO MOCKS: the built `runquotad`, a real socket, real signals. The stop that
## cannot finish is made with SIGSTOP: a stopped process is the real-process
## stand-in for a host that does not schedule the daemon for the whole stop
## budget (the CI host above ran at a load of about 35). The daemon receives
## SIGTERM while stopped, so the orderly stop is requested exactly as the
## fixture requests it and cannot run, and the budget runs out on a real
## process. POSIX only: the scene and the signals are POSIX.

when defined(posix):
  import std/[osproc, posix, strutils, unittest]

  import daemon_restart_fixture

  const StopCaseBudgetMillis = 2000
    ## The stop budget of the case whose daemon cannot stop at all.

  suite "a restart scene's stop frees its endpoint":
    test "an orderly stop the daemon cannot finish is reported at the " &
        "stop, not as the next daemon's refusal":
      var scene = newScene("rqsfs")
      defer: scene.cleanup()
      scene.startDaemon()
      check posix.kill(Pid(scene.daemon.processID), SIGSTOP) == 0
      var stopFailure = ""
      try:
        # A short budget: the stopped daemon cannot finish in any budget, so
        # the full one would only make the case wait for it.
        discard scene.stopDaemon(budgetMillis = StopCaseBudgetMillis)
      except IOError as error:
        stopFailure = error.msg
      checkpoint "stop: " & stopFailure
      check "did not finish its orderly stop" in stopFailure
      check scene.socket & ": a socket owned by" in stopFailure
      # What the next daemon meets: the killed daemon's socket. Shown so the
      # report carries the refusal this case exists to explain.
      var nextStart = ""
      try:
        scene.startDaemon()
      except IOError as error:
        nextStart = error.msg
      checkpoint "next start: " & nextStart
      check "private RunQuota endpoint already exists" in nextStart

    test "control: an orderly stop leaves nothing at the endpoint and the " &
        "next daemon binds it":
      var scene = newScene("rqsfc")
      defer: scene.cleanup()
      scene.startDaemon()
      discard scene.stopDaemon()
      check not pathExists(scene.socket)
      scene.startDaemon()
      check pathExists(scene.socket)

    test "a process still running at its limit has not finished, and goes on":
      let running = startProcess("sleep", args = ["60"], options = {poUsePath})
      defer: killAndClose(running)
      check not running.finishedWithin(300)
      check running.running
      check processAlive(running.processID)

    test "control: a process that ends within its limit has finished":
      let ending = startProcess("sh", args = ["-c", "sleep 0.2; exit 3"],
        options = {poUsePath})
      defer: killAndClose(ending)
      check ending.finishedWithin(30_000)
      check ending.peekExitCode() == 3
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_restart_scene_stop_frees_its_endpoint", "POSIX",
    "the scene is driven by POSIX signals and the endpoint it frees is a Unix socket path")
