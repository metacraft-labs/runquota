## A DAEMON THAT STARTS AFTER A CRASH CHARGES THE LEASES ITS PREDECESSOR
## RECORDED AS RUNNING (the user book's "Running leases across a restart").
##
## THE DEFECT. The daemon's ledger lived in memory only, so after a crash the
## next daemon on the same endpoint started from an empty ledger and granted
## the whole budget on top of children still running under leases of the
## dead one (the defect's reproduction: `B exit 0` while A's child, leased
## for the same 8 CPUs, still ran).
##
## THE SCENE, the record's probe as a test:
##
## 1. A private daemon with 8 CPUs. `runquota acquire --cpu 8000 -- CHILD`
##    (lease A) takes the whole budget and reports its child running.
## 2. Control under the first daemon: a request for 8 CPUs (B0) is not
##    granted while A holds the budget. Without it, a B that waits below
##    could be waiting for a reason that has nothing to do with A.
## 3. The daemon is killed with SIGKILL; a new one is started on the same
##    endpoint (the dead socket is moved aside, as in the probe).
## 4. A request for 8 CPUs (B) is NOT granted while A's child lives, and IS
##    granted once the test ends that child.
##
## The negative control is the same restart with A's child already exited
## before the crash: the new daemon grants B at once. It shows the hold in
## the case above comes from the running child, not from anything the
## restart itself leaves behind.
##
## Remove the lease file (the daemon records nothing, or the next daemon
## reloads nothing) and the first case fails at step 4: B is granted at once.
## Release a reloaded lease whose child still runs, ignoring the start stamp
## or the pid, and the same step fails; never release it and the last step
## fails (B is never granted).
##
## NO MOCKS: the built `runquotad` and `runquota`, a real socket, a real
## child process (`sh` that execs `sleep`). POSIX only: the scene is driven
## by POSIX signals.

when defined(posix):
  import std/[json, os, osproc, strtabs, unittest]

  import runquota_client
  import runquota_core
  from runquota_ipc import endpointForPath
  import daemon_restart_fixture

  const ChildSeconds = 120
    ## Longer than the case: the test ends the child itself, and the bound
    ## only matters when the test dies before it can.

  suite "a restarted daemon charges running leases":
    test "a request for the whole budget waits while a lease of the " &
        "crashed daemon still runs, and is granted once its child exits":
      var scene = newScene("rqrst")
      defer: scene.cleanup()
      scene.startDaemon()
      let pidFile = scene.root / "a.pid"
      let holder = scene.startRunquota(acquireArgs("A",
        pidWritingCommand(pidFile, ChildSeconds)))
      defer: killAndClose(holder)
      prerequisite awaitFile(pidFile), "lease A never started its child"
      let childPid = readPid(pidFile)
      defer: discard endProcess(childPid)
      # LeaseRunning is answered after the pid file is written; wait until the
      # daemon shows A running so the crash below cannot precede it.
      var running = false
      for _ in 0 ..< 400:
        let leases = scene.leasesJson()
        for lease in leases{"leases"}.getElems():
          if lease{"label"}.getStr() == "A" and
              lease{"state"}.getStr() == "running":
            running = true
        if running: break
        sleep(25)
      prerequisite running, "lease A never reached running: " &
        $scene.leasesJson()

      # CONTROL under the first daemon: the budget is enforced while it lives.
      let control = scene.startRunquota(acquireArgs("B0", ["true"]))
      defer: killAndClose(control)
      sleep(NotGrantedWindowMillis)
      check control.running
      killAndClose(control)

      scene.crashDaemon()
      check processAlive(childPid)
      scene.startDaemon()
      checkpoint "leases under the second daemon: " & $scene.leasesJson()

      let request = scene.startRunquota(acquireArgs("B", ["true"]))
      defer: killAndClose(request)
      sleep(NotGrantedWindowMillis)
      # THE CLAUSE. Before the fix B is granted at once and exits 0 here.
      check request.running
      check processAlive(childPid)

      # Once A's child is gone, the next admission decision releases the
      # recharged lease (the orphan policy's verdict) and B is granted.
      check endProcess(childPid)
      check request.finishedWithin(GrantBudgetMillis)
      if not request.running:
        let code = request.peekExitCode()
        checkpoint "B: " & request.output
        check code == 0

    test "negative control: with A's child already exited before the " &
        "crash, the new daemon grants at once":
      var scene = newScene("rqrsn")
      defer: scene.cleanup()
      scene.startDaemon()
      let pidFile = scene.root / "a.pid"
      let holder = scene.startRunquota(acquireArgs("A",
        pidWritingCommand(pidFile, ChildSeconds)))
      defer: killAndClose(holder)
      prerequisite awaitFile(pidFile), "lease A never started its child"
      let childPid = readPid(pidFile)
      var running = false
      for _ in 0 ..< 400:
        for lease in scene.leasesJson(){"leases"}.getElems():
          if lease{"label"}.getStr() == "A" and
              lease{"state"}.getStr() == "running":
            running = true
        if running: break
        sleep(25)
      prerequisite running, "lease A never reached running"
      # The holder must not report the finish: it is killed first, so the
      # lease stays recorded as running with a child that then exits.
      killAndClose(holder)
      check endProcess(childPid)
      scene.crashDaemon()
      scene.startDaemon()
      let request = scene.startRunquota(acquireArgs("B", ["true"]))
      defer: killAndClose(request)
      check request.finishedWithin(GrantBudgetMillis)
      if not request.running:
        checkpoint "B: " & request.output
        check request.peekExitCode() == 0
    test "a second daemon on another socket in the same directory does " &
        "not take over the first one's lease file":
      # Two daemons can share a rendezvous directory (`repro` starts
      # `runquotad-<digest>.sock` beside a running `runquotad.sock` that
      # refuses it), so each keeps a file named after its own socket. With
      # one file per directory the second daemon would replace the first
      # one's at start, and the first one's restart would charge nothing.
      var scene = newScene("rqrs2")
      defer: scene.cleanup()
      scene.startDaemon()
      let pidFile = scene.root / "a.pid"
      let holder = scene.startRunquota(acquireArgs("A",
        pidWritingCommand(pidFile, ChildSeconds)))
      defer: killAndClose(holder)
      prerequisite awaitFile(pidFile), "lease A never started its child"
      let childPid = readPid(pidFile)
      defer: discard endProcess(childPid)
      var running = false
      for _ in 0 ..< 400:
        for lease in scene.leasesJson(){"leases"}.getElems():
          if lease{"label"}.getStr() == "A" and
              lease{"state"}.getStr() == "running":
            running = true
        if running: break
        sleep(25)
      prerequisite running, "lease A never reached running"
      var neighbour = newScene("rqrs2n")
      defer: neighbour.cleanup()
      neighbour.socket = scene.endpointDir / "e.sock"
      neighbour.env = newStringTable(modeCaseSensitive)
      for key, value in scene.env.pairs: neighbour.env[key] = value
      neighbour.env["RUNQUOTA_SOCKET"] = neighbour.socket
      neighbour.startDaemon()
      check fileExists(scene.leaseFilePath)
      check fileExists(neighbour.leaseFilePath)
      check scene.leaseFilePath != neighbour.leaseFilePath
      discard neighbour.stopDaemon()
      scene.crashDaemon()
      scene.startDaemon()
      let request = scene.startRunquota(acquireArgs("B", ["true"]))
      defer: killAndClose(request)
      sleep(NotGrantedWindowMillis)
      check request.running
      check endProcess(childPid)
      check request.finishedWithin(GrantBudgetMillis)
    test "a VM restarted in place is charged by its new process across a " &
        "crash":
      # `VirtualMachineStarted` again names the VM's new host process (a
      # guest reboot gives an Incus VM a new hypervisor process). The new
      # identity is committed in a fresh slot before the old one is freed,
      # so at no instant is the running VM unrecorded; after a crash the
      # next daemon charges the NEW process, and releases the lease when it
      # is gone, whatever the old one does.
      var scene = newScene("rqrsv")
      defer: scene.cleanup()
      scene.startDaemon()
      let hadScope = existsEnv("RUNQUOTA_ENDPOINT_SCOPE")
      let oldScope = getEnv("RUNQUOTA_ENDPOINT_SCOPE")
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
      defer:
        if hadScope: putEnv("RUNQUOTA_ENDPOINT_SCOPE", oldScope)
        else: delEnv("RUNQUOTA_ENDPOINT_SCOPE")
      var client = connect(endpointForPath(scene.socket))
      var session = client.registerSession("vm-restart", "1")
      var vm = session.registerVirtualMachineWaiting("vm", "vm",
        resourceVector(milliCpu(uint32(BudgetCpuMilli)), bytes(1'u64 shl 30)),
        maxPolls = 200)
      prerequisite vm.active, "the VM registration was not granted"
      let first = startProcess("sleep", args = ["120"], options = {poUsePath})
      defer: killAndClose(first)
      vm.markVirtualMachineStarted(uint64(first.processID))
      let second = startProcess("sleep", args = ["120"], options = {poUsePath})
      defer: killAndClose(second)
      vm.markVirtualMachineStarted(uint64(second.processID))
      # One record, in a fresh slot: the old one was freed after the move.
      let used = parseJson(scene.statusText()){"lease_file"}{"slots_used"}
      check used.getInt() == 1
      killAndClose(first)
      scene.crashDaemon()
      client.close()
      scene.startDaemon()
      var charged = false
      for lease in scene.leasesJson(){"leases"}.getElems():
        if lease{"recharged"}.getBool() and
            lease{"child_process_id"}.getInt() == second.processID:
          charged = true
      checkpoint "leases: " & $scene.leasesJson()
      check charged
      let request = scene.startRunquota(acquireArgs("B", ["true"]))
      defer: killAndClose(request)
      sleep(NotGrantedWindowMillis)
      check request.running
      killAndClose(second)
      check request.finishedWithin(GrantBudgetMillis)
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_restarted_daemon_charges_running_leases", "POSIX",
    "the scene is driven by POSIX signals and a stale Unix socket")
