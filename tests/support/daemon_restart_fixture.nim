## Fixture for the tests of running leases across a daemon restart
## (the user book's "Running leases across a restart").
##
## Every scenario is the same shape: a private `runquotad` on a scratch
## socket, a lease whose child keeps running, the daemon ended (SIGKILL, an
## idle exit, SIGTERM), and a SECOND daemon on the same endpoint that must
## charge that child. So the fixture owns:
##
## * a private daemon on `<root>/ep/d.sock` with an explicit 8-CPU, 8 GiB
##   budget, its CPU pressure pinned to zero (the shared host's load must not
##   be what holds a request) and no observation capture;
## * the shipped `runquota` CLI as every client: `acquire -- CMD` is the
##   supervising launcher whose lease reaches `LeaseRunning`, and a request
##   that waits is a background `acquire` whose exit is the grant;
## * a child that writes its own pid before it `exec`s `sleep`, so the test
##   knows which process the lease reported and can end it.
##
## NO MOCKS: the built binaries, a real socket, real processes. POSIX only;
## the restart scenarios are driven through POSIX signals and the stale
## socket a SIGKILLed daemon leaves behind.

when defined(posix):
  import std/[json, os, osproc, posix, strtabs, strutils, times]

  import daemon_binary
  import pinned_cpu_pressure
  import private_daemon_fixture

  export private_daemon_fixture.scratchDir, private_daemon_fixture.prerequisite,
    private_daemon_fixture.pathExists, private_daemon_fixture.output,
    private_daemon_fixture.stopOwned, private_daemon_fixture.exitWithin

  const
    BudgetCpuMilli* = 8000
    BudgetMemoryBytes* = 8'u64 * 1024'u64 * 1024'u64 * 1024'u64
    NotGrantedWindowMillis* = 3000
      ## How long a request must stay ungranted for "not granted while the
      ## child lives" to hold. Before the fix the grant is immediate (the
      ## record's probe: `B exit 0` at once), so three seconds separates the
      ## two by orders of magnitude even on a loaded host.
    GrantBudgetMillis* = 30_000
      ## How long a request may take to be granted once nothing holds the
      ## budget: one `GrantNext` poll after the child is gone, plus margin
      ## for a loaded host.

  type
    RestartScene* = object
      root*: string
      socket*: string
      env*: StringTableRef
      daemon*: Process

  proc endpointDir*(scene: RestartScene): string = scene.socket.parentDir

  proc leaseFilePath*(scene: RestartScene): string =
    ## Where the specification puts the lease file: beside the endpoint, in
    ## the verified rendezvous directory, named after it (`<socket>.leases`).
    scene.socket & ".leases"

  proc sceneEnv(socket: string): StringTableRef =
    result = privateEnv(socket)
    # A test run under a leased launcher (`repro test`) inherits a parent
    # lease of ANOTHER daemon; a client here must ask this one's host ledger.
    result.del("RUNQUOTA_PARENT_LEASE")
    result.del("RUNQUOTA_JOBSERVER_FIFO")
    result.del("MAKEFLAGS")
    result.del("RUNQUOTA_STRICT")

  proc newScene*(prefix: string): RestartScene =
    result.root = scratchDir(prefix)
    result.socket = result.root / "ep" / "d.sock"
    result.env = sceneEnv(result.socket)

  proc daemonArguments(scene: RestartScene; extra: openArray[string]):
      seq[string] =
    result = @["--socket", scene.socket,
      "--host-config", scene.root / "host.toml",
      "--host-identity-file", scene.root / "host-id",
      "--estimate-db", scene.root / "est.sqlite",
      "--no-write-stats",
      "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable",
      "--io-pressure-file", scene.root / "io-pressure",
      "--cpu-milli", $BudgetCpuMilli,
      "--memory-bytes", $BudgetMemoryBytes] &
      pinnedCpuPressureArgs(scene.root / "pressure")
    for arg in extra: result.add(arg)

  proc startDaemon*(scene: var RestartScene; extra: openArray[string] = []) =
    ## Start a daemon on the scene's endpoint and wait until it is bound.
    ## Raises (a failed prerequisite, not a failed check) when it does not
    ## bind, naming its output.
    scene.daemon = startProcess(daemonPath(), env = scene.env,
      args = scene.daemonArguments(extra), options = {poStdErrToStdOut})
    prerequisite awaitSocket(scene.daemon, scene.socket),
      scene.daemon.startupContext("the daemon did not bind " & scene.socket)

  proc crashDaemon*(scene: var RestartScene) =
    ## End the daemon with SIGKILL, as a crash does: no orderly shutdown, no
    ## endpoint released. The socket file it bound stays behind; it is moved
    ## aside so the next daemon can bind the name (the record's probe does
    ## the same: without it the next daemon refuses the endpoint with
    ## `Address already in use`, and the scene measures nothing). The lease
    ## file, if any, is left exactly as the dead daemon left it.
    discard posix.kill(Pid(scene.daemon.processID), SIGKILL)
    discard scene.daemon.waitForExit(10_000)
    scene.daemon.close()
    if pathExists(scene.socket):
      moveFile(scene.socket, scene.root / "stale.sock")

  proc stopDaemon*(scene: var RestartScene): string =
    ## An orderly stop (SIGTERM); answers the daemon's output.
    if scene.daemon != nil:
      if scene.daemon.running:
        discard posix.kill(Pid(scene.daemon.processID), SIGTERM)
        discard scene.daemon.waitForExit(30_000)
      result = scene.daemon.output
      stopOwned(scene.daemon)
      scene.daemon = nil

  proc cleanup*(scene: var RestartScene) =
    if scene.daemon != nil:
      stopOwned(scene.daemon)
      scene.daemon = nil
    try: removeDir(scene.root)
    except CatchableError: discard

  proc runquota*(scene: RestartScene; args: openArray[string];
                 env: StringTableRef = nil): tuple[code: int, output: string] =
    cli(if env.isNil: scene.env else: env, args)

  proc startRunquota*(scene: RestartScene; args: openArray[string];
                      env: StringTableRef = nil): Process =
    ## A `runquota` that runs in the background: a holder, or a request
    ## that may wait. Its output is merged so a failure can show it.
    startProcess(cliPath(), env = (if env.isNil: scene.env else: env),
      args = args, options = {poStdErrToStdOut})

  proc pidWritingCommand*(pidFile: string; seconds: int): seq[string] =
    ## A child that names itself before it does anything else: `$$` of the
    ## shell is the pid `exec` keeps, so the file holds the pid of the very
    ## process the launcher reported in `LeaseRunning`.
    @["sh", "-c", "echo $$ > '" & pidFile & "'; exec sleep " & $seconds]

  proc acquireArgs*(label: string; command: openArray[string];
                    cpuMilli = BudgetCpuMilli; memory = "1GiB"): seq[string] =
    result = @["acquire", "--cpu", $cpuMilli, "--mem", memory, "--label",
      label, "--"]
    for arg in command: result.add(arg)

  proc awaitFile*(path: string; budgetMillis = 30_000): bool =
    var waited = 0
    while waited < budgetMillis:
      if fileExists(path) and readFile(path).strip().len > 0: return true
      sleep(25)
      waited += 25

  proc readPid*(path: string): int =
    parseInt(readFile(path).strip())

  proc processAlive*(pid: int): bool =
    pid > 0 and (posix.kill(Pid(pid), 0) == 0 or errno == EPERM)

  proc endProcess*(pid: int; budgetMillis = 10_000): bool =
    ## SIGKILL `pid` and wait until no process has it any more (its parent,
    ## or init, has reaped it). True when it is gone within the budget.
    if pid <= 0: return true
    discard posix.kill(Pid(pid), SIGKILL)
    var waited = 0
    while waited < budgetMillis:
      if not processAlive(pid): return true
      sleep(25)
      waited += 25
    not processAlive(pid)

  proc finishedWithin*(process: Process; budgetMillis: int): bool =
    discard process.waitForExit(budgetMillis)
    not process.running

  proc killAndClose*(process: Process) =
    if process.isNil: return
    try:
      if process.running:
        process.kill()
        discard process.waitForExit(10_000)
      process.close()
    except CatchableError:
      discard

  proc leasesJson*(scene: RestartScene): JsonNode =
    ## `runquota leases --json` of the daemon serving now, parsed; an empty
    ## array when the answer is not JSON (the failure then shows the text).
    let answer = scene.runquota(["leases", "--json"])
    try:
      result = parseJson(answer.output)
    except CatchableError:
      result = newJArray()

  proc statusText*(scene: RestartScene): string =
    scene.runquota(["status", "--json"]).output

  proc awaitDaemonExit*(scene: var RestartScene; budgetMillis: int): int =
    result = scene.daemon.exitWithin(budgetMillis)

  proc elapsedMillis*(since: float): int =
    int((epochTime() - since) * 1000)
