## AN IDLE EXIT DOES NOT FORGET A SUPERVISOR-LOST LEASE WHOSE CHILD STILL
## RUNS (the user book's "Running leases across a restart").
##
## THE DEFECT (the third path the restart defect took).
## Idle exit counts connections, not leases. A lease whose supervising client
## was killed while its child ran is `supervisor_lost`: it keeps its
## reservation, but it has no connection, so the daemon idles out under it,
## and the next daemon on the endpoint used to start with an empty ledger and
## grant that child's capacity again. The user book said "no connection
## includes no lease", which this lease contradicts.
##
## THE SCENE:
##
## 1. A private daemon with `--idle-exit-after 2` and 8 CPUs.
##    `runquota acquire --cpu 8000 -- CHILD` leases the whole budget and
##    reports its child running.
## 2. The acquiring client is killed with SIGKILL; its child keeps running
##    (it is in its own process group). The lease becomes `supervisor_lost`.
## 3. With no connection left, the daemon idles out (exit 0).
## 4. A second daemon on the same endpoint does not grant a request for
##    8 CPUs while the child lives, and grants it once the child is ended.
##
## Negative control: the child is ended before the idle exit; the next daemon
## grants at once.
##
## NO MOCKS: the built binaries, a real socket, a real child. POSIX only:
## the idle exit is the POSIX per-user daemon's lifetime.

when defined(posix):
  import std/[json, os, osproc, strutils, unittest]

  import daemon_restart_fixture

  const
    PeriodSeconds = 2
    IdleExitBudgetMillis = 60_000
      ## "It exits", not "it exits fast": the orderly shutdown joins a worker
      ## pool, and the hosts this runs on are often loaded.
    ChildSeconds = 180

  proc leaseState(scene: RestartScene; label: string): string =
    for lease in scene.leasesJson(){"leases"}.getElems():
      if lease{"label"}.getStr() == label:
        return lease{"state"}.getStr()
    ""

  proc awaitLeaseState(scene: RestartScene; label, state: string): bool =
    for _ in 0 ..< 800:
      if scene.leaseState(label) == state: return true
      sleep(25)
    false

  proc loseTheSupervisor(scene: var RestartScene; pidFile: string): int =
    ## Steps 1 and 2: lease the whole budget, report a child running, and
    ## kill the supervising client. Answers the child's pid.
    let holder = scene.startRunquota(acquireArgs("A",
      pidWritingCommand(pidFile, ChildSeconds)))
    prerequisite awaitFile(pidFile), "lease A never started its child"
    result = readPid(pidFile)
    prerequisite scene.awaitLeaseState("A", "running"),
      "lease A never reached running: " & $scene.leasesJson()
    killAndClose(holder)
    prerequisite scene.awaitLeaseState("A", "supervisor_lost"),
      "lease A did not become supervisor_lost: " & $scene.leasesJson()

  suite "idle exit keeps a supervisor-lost lease":
    test "the next daemon does not grant a supervisor-lost lease's " &
        "capacity while its child lives":
      var scene = newScene("rqidl")
      defer: scene.cleanup()
      scene.startDaemon(["--idle-exit-after", $PeriodSeconds])
      let childPid = scene.loseTheSupervisor(scene.root / "a.pid")
      defer: discard endProcess(childPid)
      check processAlive(childPid)
      # Step 3: no connection is open, so the daemon idles out.
      let code = scene.awaitDaemonExit(IdleExitBudgetMillis)
      let log = scene.daemon.output
      checkpoint "first daemon:\n" & log
      prerequisite code == 0, "the daemon did not idle out (exit " & $code &
        ")"
      check "idle exit" in log
      check processAlive(childPid)
      scene.daemon.close()
      scene.daemon = nil

      scene.startDaemon()
      checkpoint "leases under the second daemon: " & $scene.leasesJson()
      let request = scene.startRunquota(acquireArgs("B", ["true"]))
      defer: killAndClose(request)
      sleep(NotGrantedWindowMillis)
      # THE CLAUSE. Before the fix the second daemon grants at once.
      check request.running
      check processAlive(childPid)
      check endProcess(childPid)
      check request.finishedWithin(GrantBudgetMillis)
      if not request.running:
        checkpoint "B: " & request.output
        check request.peekExitCode() == 0

    test "negative control: with the child ended before the idle exit, " &
        "the next daemon grants at once":
      var scene = newScene("rqidn")
      defer: scene.cleanup()
      scene.startDaemon(["--idle-exit-after", $PeriodSeconds])
      let childPid = scene.loseTheSupervisor(scene.root / "a.pid")
      check endProcess(childPid)
      let code = scene.awaitDaemonExit(IdleExitBudgetMillis)
      checkpoint "first daemon:\n" & scene.daemon.output
      prerequisite code == 0, "the daemon did not idle out (exit " & $code &
        ")"
      scene.daemon.close()
      scene.daemon = nil
      scene.startDaemon()
      let request = scene.startRunquota(acquireArgs("B", ["true"]))
      defer: killAndClose(request)
      check request.finishedWithin(GrantBudgetMillis)
      if not request.running:
        checkpoint "B: " & request.output
        check request.peekExitCode() == 0
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_idle_exit_keeps_a_supervisor_lost_lease", "POSIX",
    "the idle exit is the POSIX per-user daemon's lifetime")
