## A LOST CLIENT'S LEASE IS HELD WHILE ITS COMMAND'S CGROUP HOLDS PROCESSES.
##
## THE DEFECT. A lost lease watched one process, the child the client
## reported. A command that ends and leaves a server or a background job
## running (`sh -c 'server & exit 0'`) freed the reservation under it, and the
## next request was admitted beside work that still used the capacity.
##
## THE SCENE. A private daemon whose whole CPU budget one lease takes. Its
## command is a shell that starts a `sleep` and then exits 0 when told to.
##
## 1. The client is killed, the shell exits 0, the `sleep` lives on in the
##    command's own cgroup: a second request for the budget is not granted. It
##    is granted once the `sleep` is gone. Mutation: judging the child alone
##    grants it at once.
## 2. A LIVING client, the same command: its lease ends with the command,
##    while the `sleep` still runs. That is today's rule, unchanged and pinned
##    here: the client knows its command ended, and a step may leave a server
##    behind on purpose.
## 3. The client is killed and the tree has no cgroup of its own: the child is
##    all the daemon can ask about, so the lease goes with it. A documented
##    limit.
## 4. As 1, and the DAEMON is killed too, once the shell has ended: the next
##    daemon finds the witness in the lease file and holds the lease as well.
##    Mutation: leaving the witness out of the record, or not reading it back.
## 5. A client that talks to a daemon from before the witness sends none.
##    Mutation: sending it whatever the daemon's minor.
## 6. As 4, but the cgroup of that path is another tree's by then: the lease
##    is released, for the witness is bound to the directory's inode.
##    Mutation: going by the path alone holds it.
## 7. A client names a cgroup that also holds the daemon and itself: refused,
##    with the reason in `runquota leases --json`, and the lease goes with its
##    child. Mutation: taking the client's word holds it for ever.
##
## SKIPPED, with the reason, where this user has no delegated cgroup v2 subtree
## with the memory controller. NO MOCKS: the built binaries, a real socket,
## real cgroups below a root of the test's own, real processes.

when defined(linux):
  import std/[json, os, osproc, strtabs, strutils, unittest]
  from std/posix import chmod, getuid, rmdir

  import runquota_client
  import runquota_core
  import runquota_ipc
  import runquota_protocol
  import cgroup_test_root
  import daemon_restart_fixture

  const
    DescendantSeconds = 180
    Held = "run sh"
      ## The label of the lease under test: what `runquota run -- sh` gets.

  proc leaseField(scene: RestartScene; label, field: string): string =
    for lease in scene.leasesJson(){"leases"}.getElems():
      if lease{"label"}.getStr() == label:
        return lease{field}.getStr()
    ""

  proc idOf(scene: RestartScene; label: string): string =
    for lease in scene.leasesJson(){"leases"}.getElems():
      if lease{"label"}.getStr() == label: return $lease{"id"}.getInt()
    prerequisite false, "no lease " & label

  proc witnessField(scene: RestartScene; label, field: string): string =
    for lease in scene.leasesJson(){"leases"}.getElems():
      if lease{"label"}.getStr() == label:
        return lease{"witness", field}.getStr("absent")
    "no lease"

  proc awaitState(scene: RestartScene; label, state: string): bool =
    for _ in 0 ..< 800:
      if scene.leaseField(label, "state") == state: return true
      sleep(25)
    false

  type Holder = object
    client: Process
    shell, descendant: int
    go: string

  proc startHolder(scene: RestartScene; env: StringTableRef): Holder =
    ## The first client: it takes the whole budget and runs the command.
    let shellFile = scene.root / "shell.pid"
    let leftFile = scene.root / "left.pid"
    result.go = scene.root / "go"
    let command = "sleep " & $DescendantSeconds & " >/dev/null 2>&1 & " &
      "echo $! > '" & leftFile & "'; echo $$ > '" & shellFile & "'; " &
      "while [ ! -e '" & result.go & "' ]; do sleep 0.05; done; exit 0"
    result.client = scene.startRunquota(@["run", "--width",
      $(BudgetCpuMilli div 1000), "--mem", "1GiB",
      "--stats-key", "lost-leaf", "--", "sh", "-c", command], env)
    prerequisite awaitFile(shellFile), "the command never started"
    result.shell = readPid(shellFile)
    result.descendant = readPid(leftFile)
    prerequisite scene.awaitState(Held, "running"),
      "the lease never reached running: " & $scene.leasesJson()

  proc letTheShellExit(holder: Holder): bool =
    writeFile(holder.go, "")
    for _ in 0 ..< 400:
      if not processAlive(holder.shell): return true
      sleep(25)
    false

  proc second(scene: RestartScene): Process =
    ## Asks for the whole budget, so it runs only when A holds nothing.
    scene.startRunquota(acquireArgs("B", ["true"]))

  suite "a lost lease and what its command left running":
    test "held while the command's cgroup holds a process, then released":
      var reason = ""
      let root = delegatedMemoryTestRoot(reason)
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        var scene = newScene("rqleaf")
        defer:
          scene.cleanup()
          let left = removeTestRoot(root)
          check left == ""
        scene.startDaemon()
        var env = newStringTable(modeCaseSensitive)
        for key, value in scene.env: env[key] = value
        env.del("RUNQUOTA_MEMORY_CAP")
        env["RUNQUOTA_CGROUP_ROOT"] = root
        let holder = scene.startHolder(env)
        defer: discard endProcess(holder.descendant)
        let leaf = scene.witnessField(Held, "path")
        checkpoint "leaf: " & leaf
        check leaf.startsWith(root & "/")
        check ("/cap-" & $holder.client.processID & "-") in leaf
        check scene.witnessField(Held, "problem") == ""
        check scene.witnessField(Held, "waiting_for") == ""
        killAndClose(holder.client)
        prerequisite scene.awaitState(Held, "supervisor_lost"),
          "the lease did not become supervisor_lost: " & $scene.leasesJson()
        check scene.witnessField(Held, "waiting_for") == "child"
        check holder.letTheShellExit()
        check processAlive(holder.descendant)
        let request = scene.second()
        defer: killAndClose(request)
        sleep(NotGrantedWindowMillis)
        # THE CLAUSE.
        check request.running
        check scene.leaseField(Held, "state") == "supervisor_lost"
        check scene.witnessField(Held, "waiting_for") == "witness"
        check processAlive(holder.descendant)
        check endProcess(holder.descendant)
        check request.finishedWithin(GrantBudgetMillis)
        if not request.running:
          check request.peekExitCode() == 0

    test "a living client's lease ends with its command, as before":
      var reason = ""
      let root = delegatedMemoryTestRoot(reason)
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        var scene = newScene("rqlive")
        defer:
          scene.cleanup()
          let left = removeTestRoot(root)
          check left == ""
        scene.startDaemon()
        var env = newStringTable(modeCaseSensitive)
        for key, value in scene.env: env[key] = value
        env.del("RUNQUOTA_MEMORY_CAP")
        env["RUNQUOTA_CGROUP_ROOT"] = root
        let holder = scene.startHolder(env)
        defer:
          killAndClose(holder.client)
          discard endProcess(holder.descendant)
        check scene.witnessField(Held, "path").len > 0
        check holder.letTheShellExit()
        check holder.client.finishedWithin(GrantBudgetMillis)
        check processAlive(holder.descendant)
        let request = scene.second()
        defer: killAndClose(request)
        check request.finishedWithin(GrantBudgetMillis)
        if not request.running:
          check request.peekExitCode() == 0
        check processAlive(holder.descendant)

    test "without a cgroup of its own the child is the only witness":
      var scene = newScene("rqbare")
      defer: scene.cleanup()
      scene.startDaemon()
      var env = newStringTable(modeCaseSensitive)
      for key, value in scene.env: env[key] = value
      env["RUNQUOTA_MEMORY_CAP"] = "none"
      env["RUNQUOTA_CGROUP_ROOT"] = "off"
      let holder = scene.startHolder(env)
      defer: discard endProcess(holder.descendant)
      check scene.witnessField(Held, "path") == ""
      killAndClose(holder.client)
      prerequisite scene.awaitState(Held, "supervisor_lost"),
        "the lease did not become supervisor_lost: " & $scene.leasesJson()
      check holder.letTheShellExit()
      let request = scene.second()
      defer: killAndClose(request)
      check request.finishedWithin(GrantBudgetMillis)
      check processAlive(holder.descendant)

    test "a daemon from before the witness is sent none":
      # Its decoder refuses bytes it does not know, and the client would lose
      # the lease it is about to use. The client is told the older minor.
      var reason = ""
      let root = delegatedMemoryTestRoot(reason)
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        var scene = newScene("rqolder")
        defer:
          scene.cleanup()
          let left = removeTestRoot(root)
          check left == ""
        scene.startDaemon()
        var env = newStringTable(modeCaseSensitive)
        for key, value in scene.env: env[key] = value
        env.del("RUNQUOTA_MEMORY_CAP")
        env["RUNQUOTA_CGROUP_ROOT"] = root
        env["RUNQUOTA_TEST_DAEMON_MINOR"] = $(LeaseWitnessMinor - 1'u16)
        let holder = scene.startHolder(env)
        defer:
          killAndClose(holder.client)
          discard endProcess(holder.descendant)
        check scene.leaseField(Held, "state") == "running"
        check scene.witnessField(Held, "path") == ""
        check scene.witnessField(Held, "problem") == ""
        check holder.letTheShellExit()
        check holder.client.finishedWithin(GrantBudgetMillis)

    test "the next daemon holds it too, from the lease file":
      var reason = ""
      let root = delegatedMemoryTestRoot(reason)
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        var scene = newScene("rqnext")
        defer:
          scene.cleanup()
          let left = removeTestRoot(root)
          check left == ""
        scene.startDaemon()
        var env = newStringTable(modeCaseSensitive)
        for key, value in scene.env: env[key] = value
        env.del("RUNQUOTA_MEMORY_CAP")
        env["RUNQUOTA_CGROUP_ROOT"] = root
        let holder = scene.startHolder(env)
        defer: discard endProcess(holder.descendant)
        let leaf = scene.witnessField(Held, "path")
        check leaf.startsWith(root & "/")
        killAndClose(holder.client)
        check holder.letTheShellExit()
        # Two daemons in a row: the second reads what the first one wrote.
        for run in 1 .. 2:
          checkpoint "daemon " & $run
          scene.crashDaemon()
          scene.startDaemon()
          check scene.leaseField(Held, "state") == "supervisor_lost"
          check scene.witnessField(Held, "path") == leaf
          check scene.witnessField(Held, "waiting_for") == "witness"
        let request = scene.second()
        defer: killAndClose(request)
        sleep(NotGrantedWindowMillis)
        check request.running
        check endProcess(holder.descendant)
        check request.finishedWithin(GrantBudgetMillis)
        if not request.running:
          check request.peekExitCode() == 0

    test "a later cgroup of the same name is not the lease's":
      # Launcher pids are used again, so another lease's tree can get the
      # name that the lease file still holds. While no daemon runs, the
      # lease's own cgroup goes and one of the same name comes, with a
      # process of somebody else in it.
      var reason = ""
      let root = delegatedMemoryTestRoot(reason)
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        var scene = newScene("rqreuse")
        defer:
          scene.cleanup()
          let left = removeTestRoot(root)
          check left == ""
        scene.startDaemon()
        var env = newStringTable(modeCaseSensitive)
        for key, value in scene.env: env[key] = value
        env.del("RUNQUOTA_MEMORY_CAP")
        env["RUNQUOTA_CGROUP_ROOT"] = root
        let holder = scene.startHolder(env)
        defer: discard endProcess(holder.descendant)
        let leaf = scene.witnessField(Held, "path")
        prerequisite leaf.startsWith(root & "/"), "no witness: " & leaf
        killAndClose(holder.client)
        check holder.letTheShellExit()
        scene.crashDaemon()
        check endProcess(holder.descendant)
        var gone = false
        for _ in 0 ..< 200:
          gone = rmdir(cstring(leaf)) == 0
          if gone: break
          sleep(25)
        prerequisite gone, "the lease's cgroup could not be removed"
        createDir(leaf)
        let stranger = startProcess("sleep", args = ["120"],
          options = {poUsePath})
        defer: killAndClose(stranger)
        writeFile(leaf / "cgroup.procs", $stranger.processID)
        check "populated 1" in readFile(leaf / "cgroup.events")
        scene.startDaemon()
        # The record was read: the lease is there, by its old path.
        check scene.witnessField(Held, "path") == leaf
        check scene.witnessField(Held, "waiting_for") == "nothing"
        let request = scene.second()
        defer: killAndClose(request)
        check request.finishedWithin(GrantBudgetMillis)
        if not request.running:
          check request.peekExitCode() == 0
        check processAlive(stranger.processID)

    test "a process that leaves the cgroup is no longer waited for":
      # A LIMIT, pinned so that a change of it is noticed: the kernel says
      # only whether the cgroup holds a process, never that one has left.
      var reason = ""
      let root = delegatedMemoryTestRoot(reason)
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        var scene = newScene("rqleave")
        defer:
          scene.cleanup()
          let left = removeTestRoot(root)
          check left == ""
        scene.startDaemon()
        var env = newStringTable(modeCaseSensitive)
        for key, value in scene.env: env[key] = value
        env.del("RUNQUOTA_MEMORY_CAP")
        env["RUNQUOTA_CGROUP_ROOT"] = root
        let holder = scene.startHolder(env)
        defer: discard endProcess(holder.descendant)
        prerequisite scene.witnessField(Held, "path").startsWith(root & "/"),
          "no witness"
        killAndClose(holder.client)
        check holder.letTheShellExit()
        prerequisite scene.awaitState(Held, "supervisor_lost"),
          "the lease did not become supervisor_lost"
        check scene.witnessField(Held, "waiting_for") == "witness"
        createDir(root / "elsewhere")
        writeFile(root / "elsewhere" / "cgroup.procs", $holder.descendant)
        check scene.witnessField(Held, "waiting_for") == "nothing"
        let request = scene.second()
        defer: killAndClose(request)
        check request.finishedWithin(GrantBudgetMillis)
        check request.peekExitCode() == 0
        check processAlive(holder.descendant)

    test "an administrator can end it while the cgroup holds a process":
      var reason = ""
      let root = delegatedMemoryTestRoot(reason)
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        var scene = newScene("rqadmin")
        defer:
          scene.cleanup()
          let left = removeTestRoot(root)
          check left == ""
        scene.startDaemon()
        var env = newStringTable(modeCaseSensitive)
        for key, value in scene.env: env[key] = value
        env.del("RUNQUOTA_MEMORY_CAP")
        env["RUNQUOTA_CGROUP_ROOT"] = root
        let holder = scene.startHolder(env)
        defer: discard endProcess(holder.descendant)
        let id = scene.idOf(Held)
        proc release(scene: RestartScene; flags: varargs[string]):
            tuple[code: int; output: string] =
          scene.runquota(@["leases", "release", id] & @flags)
        # Its client is there, and then its child: neither can be cut off.
        var answer = scene.release()
        check answer.code == 1
        check "not supervisor_lost" in answer.output
        killAndClose(holder.client)
        prerequisite scene.awaitState(Held, "supervisor_lost"),
          "the lease did not become supervisor_lost"
        answer = scene.release()
        check answer.code == 1
        check ("process " & $holder.shell) in answer.output
        check holder.letTheShellExit()
        let request = scene.second()
        defer: killAndClose(request)
        sleep(NotGrantedWindowMillis)
        check request.running
        # Its work still runs: that takes a second word.
        answer = scene.release()
        check answer.code == 1
        check "--force" in answer.output
        check "waits for \"witness\"" in answer.output
        check request.running
        # THE CLAUSE.
        answer = scene.release("--force")
        check answer.code == 0
        check "released; it waited for \"witness\"" in answer.output
        check request.finishedWithin(GrantBudgetMillis)
        check request.peekExitCode() == 0
        check processAlive(holder.descendant)
        answer = scene.release()
        check answer.code == 1
        check "there is no lease" in answer.output
        # Each of the five requests is in the daemon's log, refused or not.
        let log = scene.stopDaemon()
        check log.count("runquotad: release of lease " & id) == 5
        check log.count(" with --force asked for by user ") == 1

    test "a loop of refused requests does not fill the log":
      var scene = newScene("rqwrel")
      defer: scene.cleanup()
      scene.startDaemon()
      for _ in 1 .. 13:
        check scene.runquota(["leases", "release", "999"]).code == 1
      let log = scene.stopDaemon()
      check log.count("runquotad: release of lease 999") == 10

    test "a cgroup that cannot be read is let go once it is empty":
      # The cgroup above it still says when nothing is left below.
      var reason = ""
      let root = delegatedMemoryTestRoot(reason)
      if root.len == 0 or getuid() == 0:
        echo "SKIPPED: " & (if root.len == 0: reason else: "root reads all")
        skip()
      else:
        var scene = newScene("rqclosed")
        var leaf = ""
        defer:
          if leaf.len > 0: discard chmod(cstring(leaf), 0o755)
          scene.cleanup()
          let left = removeTestRoot(root)
          check left == ""
        scene.startDaemon()
        var env = newStringTable(modeCaseSensitive)
        for key, value in scene.env: env[key] = value
        env.del("RUNQUOTA_MEMORY_CAP")
        env["RUNQUOTA_CGROUP_ROOT"] = root
        let holder = scene.startHolder(env)
        defer: discard endProcess(holder.descendant)
        leaf = scene.witnessField(Held, "path")
        prerequisite leaf.startsWith(root & "/"), "no witness: " & leaf
        check chmod(cstring(leaf), 0) == 0
        killAndClose(holder.client)
        check holder.letTheShellExit()
        prerequisite scene.awaitState(Held, "supervisor_lost"),
          "the lease did not become supervisor_lost"
        check scene.witnessField(Held, "waiting_for") == "unreadable_witness"
        let request = scene.second()
        defer: killAndClose(request)
        sleep(NotGrantedWindowMillis)
        check request.running
        # Nobody can tell whether its work has ended, so that takes --force.
        let id = scene.idOf(Held)
        let refused = scene.runquota(["leases", "release", id])
        check refused.code == 1
        check "unreadable_witness" in refused.output
        check "--force" in refused.output
        check request.running
        check endProcess(holder.descendant)
        # THE CLAUSE: nobody has to do anything.
        check request.finishedWithin(GrantBudgetMillis)
        check request.peekExitCode() == 0

    test "a cgroup that is not the tree's alone is refused, and shown":
      var scene = newScene("rqwide")
      defer: scene.cleanup()
      scene.startDaemon()
      let own = readFile("/proc/self/cgroup").strip()
      if not own.startsWith("0::/") or own == "0::/":
        echo "SKIPPED: this test runs in no cgroup of cgroup v2 below its root"
        skip()
      else:
        # This process is the client; the daemon and the child, which it
        # started, are in its cgroup.
        let child = startProcess("sleep", args = ["120"],
          options = {poUsePath})
        defer: killAndClose(child)
        block:
          for key, value in scene.env:
            if key.startsWith("RUNQUOTA_"): putEnv(key, value)
          var client = connect(unixEndpoint(scene.socket))
          # Closed with the lease still running: a lost client.
          defer: client.close()
          var session = client.registerSession("wide", "0")
          var lease = session.requestLease(resourceRequest(Held,
            milliCpu(BudgetCpuMilli), bytes(1024'u64 * 1024'u64)))
          lease.markStarting()
          lease.markRunning(childProcessId = uint64(child.processID),
            witnessPath = "/sys/fs/cgroup" & own[3 .. ^1])
          check scene.leaseField(Held, "state") == "running"
          check scene.witnessField(Held, "path") == ""
          check "client that registered it" in
            scene.witnessField(Held, "problem")
        prerequisite scene.awaitState(Held, "supervisor_lost"),
          "the lease did not become supervisor_lost: " & $scene.leasesJson()
        killAndClose(child)
        let request = scene.second()
        defer: killAndClose(request)
        check request.finishedWithin(GrantBudgetMillis)
else:
  import ../support/reasoned_skip
  platformUnavailable("t_a_lost_lease_waits_for_what_its_child_left", "Linux",
    "only cgroup v2 gives a tree a leaf the daemon can ask about")
