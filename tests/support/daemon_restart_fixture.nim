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
## THE ENDPOINT IS FREE BEFORE EVERY START, OR THE SCENE SAYS WHY NOT. A
## private `runquotad` refuses an endpoint that already exists ("private
## RunQuota endpoint already exists"), so a daemon started on a scene binds
## only if nothing is at its socket path. Three things put one there, and
## each is handled where it happens rather than left to surface as the next
## daemon's refusal:
##
## * a crash (`crashDaemon`): its socket is moved aside, as the record's
##   probe does;
## * an orderly stop (`stopDaemon`): it must remove the socket itself, and a
##   stop that did not -- the daemon killed at the end of the stop budget, a
##   non-zero exit, or a socket left behind -- RAISES AT THE STOP, naming
##   which, the exit status, what is at the path and the daemon's output;
## * a scene that needs the rendezvous directory before its first daemon
##   (a lease file put in place by hand): `prepareEndpointDir` creates and
##   verifies it with the daemon's own code, so no throwaway daemon runs on
##   the endpoint first.
##
## And when a start still fails to bind, its message describes what is at
## the socket path (`describePath`), so the refusal names its cause.
##
## A START ENDS WHEN THE DAEMON ANSWERS, NOT WHEN IT BINDS. `startDaemon`
## waits for both; see there for why the bind alone is not enough.
##
## NO MOCKS: the built binaries, a real socket, real processes. POSIX only;
## the restart scenarios are driven through POSIX signals and the stale
## socket a SIGKILLed daemon leaves behind.

when defined(posix):
  import std/[json, monotimes, os, osproc, posix, strtabs, strutils, times]

  import runquota_ipc

  import bounded_output
  import daemon_binary
  import named_host_file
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
    StopBudgetMillis* = 30_000
      ## How long an orderly stop (SIGTERM) may take before the daemon is
      ## killed and the stop is reported as unfinished. Measured on an idle
      ## host at about 0.1 s and under a load of about 44 at under 1.3 s, so
      ## the budget only ends a stop that could not run.
    StartBudgetMillis* = 30_000
      ## How long a daemon that has bound may take to answer its first
      ## request (`startDaemon`). Between the two it only takes over the
      ## lease file and starts its threads, well under a second on an idle
      ## host; the bound is as generous as `awaitSocket`'s, so only a start
      ## that cannot finish reaches it.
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
      "--host-config", namedHostFile(scene.root / "host.toml"),
      "--host-identity-file", scene.root / "host-id",
      "--estimate-db", scene.root / "est.sqlite",
      "--no-write-stats",
      "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable",
      "--io-pressure-file", scene.root / "io-pressure",
      "--cpu-milli", $BudgetCpuMilli,
      "--memory-bytes", $BudgetMemoryBytes] &
      pinnedCpuPressureArgs(scene.root / "pressure")
    # A scene records nothing, unless its caller names a store.
    if "--observation-db" in extra:
      result.delete(result.find("--no-write-stats"))
    for arg in extra: result.add(arg)

  proc describePath*(path: string): string =
    ## What is at `path`, by `lstat` (a symbolic link is described, not
    ## followed): its kind, owner uid, mode and age. For a failure message:
    ## a daemon that refuses an existing endpoint says only that it exists,
    ## and this says what it is and how long it has been there.
    var info: Stat
    if lstat(path.cstring, info) != 0:
      let code = errno
      return if code == ENOENT: "nothing"
             else: "cannot be inspected (" & $strerror(code) & ")"
    let kind =
      if S_ISSOCK(info.st_mode): "a socket"
      elif S_ISREG(info.st_mode): "a regular file"
      elif S_ISDIR(info.st_mode): "a directory"
      elif S_ISLNK(info.st_mode): "a symbolic link"
      else: "a special file"
    let ageMillis = int64(epochTime() * 1000) -
      (int64(info.st_mtim.tv_sec) * 1000 + int64(info.st_mtim.tv_nsec) div
        1_000_000)
    kind & " owned by uid " & $info.st_uid & ", mode " &
      toOct(int(info.st_mode) and 0o7777, 4) & ", modified " & $ageMillis &
      " ms ago"

  proc prepareEndpointDir*(scene: RestartScene) =
    ## Create the scene's rendezvous directory and verify it, with the
    ## daemon's own code (`runquota_ipc.ensureEndpointDir` under the private
    ## policy the scene's daemons run with), for a scene that must put a
    ## file beside the endpoint before its first daemon starts. No daemon
    ## runs, so the endpoint stays free: a throwaway daemon started only to
    ## create the directory would be one more daemon on the path, and its
    ## stop one more chance to leave the socket the next daemon refuses.
    ensureEndpointDir(endpointForPath(scene.socket),
      privateRendezvousPolicy())

  proc awaitServing(scene: RestartScene; budgetMillis: int): string =
    ## "" once the scene's daemon answers `runquota status --json` (the CLI
    ## exits 0); otherwise why it had not by the end of `budgetMillis`.
    ##
    ## THE BUDGET BOUNDS EVERY ATTEMPT TOO. A connection made before the
    ## daemon serves waits in its listen backlog, so one `status` usually
    ## spans the whole wait; it is given only what is left of the budget,
    ## and `waitForExit` ends it there (SIGKILL, on POSIX), so a daemon that
    ## accepts and never answers fails the start at the bound instead of
    ## hanging the test. An attempt that fails sooner (the CLI's own
    ## handshake bound) is retried while the daemon runs. The answer is read
    ## while the CLI runs, not after it exits (`outputWithin`).
    let deadline = getMonoTime() + initDuration(milliseconds = budgetMillis)
    var last = "no `runquota status` was answered"
    while true:
      let left = int((deadline - getMonoTime()).inMilliseconds)
      if left <= 0:
        return "it did not answer within " & $budgetMillis & " ms (" & last &
          ")"
      if not scene.daemon.running:
        return "it exited before it answered (" & last & ")"
      # The shipped CLI, as every client of the scene (`startRunquota`,
      # which is declared below this).
      let status = startProcess(cliPath(), env = scene.env,
        args = ["status", "--json"], options = {poStdErrToStdOut})
      # READ BEFORE WAITING (`bounded_output`): an answer is about 6 KB, and
      # where a new pipe holds only 8192 bytes, a CLI whose output nobody
      # reads can stop in `write` before its answer is out; waiting for its
      # exit first then waited out the whole budget, read as a daemon that
      # never answered.
      var text = ""
      if status.outputWithin(left, text):
        discard status.waitForExit(
          max(1, int((deadline - getMonoTime()).inMilliseconds)))
      if status.running:
        status.kill()
        discard status.waitForExit(10_000)
      let code = status.peekExitCode()
      text = text.strip()
      status.close()
      if code == 0:
        return ""
      last =
        if getMonoTime() >= deadline:
          "`runquota status` still had no answer when the bound ran out"
        else:
          "`runquota status` exited " & $code & ": " &
            text[0 ..< min(400, text.len)]
      sleep(25)

  proc startDaemon*(scene: var RestartScene; extra: openArray[string] = []) =
    ## Start a daemon on the scene's endpoint and wait until it has FINISHED
    ## STARTING: bound, and answering requests. Raises (a failed
    ## prerequisite, not a failed check) when it does not, naming which step
    ## is missing, its output and what is at the socket path and, for an
    ## unfinished start, at the lease file's.
    ##
    ## BOUND IS NOT STARTED. `runquotad` binds and listens, and only then
    ## takes over its lease file (`startLeaseFile`: it reads the previous
    ## run's file, then replaces it with its own) and starts the workers that
    ## serve connections. `awaitSocket` returns as soon as the socket
    ## listens, so a scene that looked at the lease file right after a start
    ## could look before the daemon had written it: the case of two daemons
    ## in one directory checks each one's file at once, and failed so on a
    ## slow CI runner (no file at `<socket>.leases`). The first answer to a
    ## request comes from a worker, and the workers start after the lease
    ## file, so once the daemon answers, its start is complete.
    scene.daemon = startProcess(daemonPath(), env = scene.env,
      args = scene.daemonArguments(extra), options = {poStdErrToStdOut})
    if not awaitSocket(scene.daemon, scene.socket):
      prerequisite false,
        scene.daemon.startupContext("the daemon did not bind " &
          scene.socket) & "; at " & scene.socket & ": " &
          describePath(scene.socket)
    let unfinished = scene.awaitServing(StartBudgetMillis)
    if unfinished.len > 0:
      prerequisite false,
        scene.daemon.startupContext("the daemon bound " & scene.socket &
          " but did not finish starting: " & unfinished) & "; at " &
          scene.leaseFilePath & ": " & describePath(scene.leaseFilePath)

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

  proc stopDaemon*(scene: var RestartScene;
                   budgetMillis = StopBudgetMillis): string =
    ## An orderly stop (SIGTERM); answers the daemon's output.
    ##
    ## RAISES WHEN THE STOP WAS NOT ORDERLY: the daemon was still running at
    ## the end of the budget (it is then killed: `waitForExit` sends SIGKILL
    ## on POSIX when its timeout runs out), it exited non-zero, or anything
    ## is left at the socket path. Each of those leaves the endpoint to the
    ## next daemon in a state it refuses, so the failure is named here, with
    ## the exit status, what is at the path and the daemon's output, instead
    ## of surfacing as that daemon's "private RunQuota endpoint already
    ## exists". The process is closed and `scene.daemon` cleared first, so a
    ## caller's `cleanup` still runs normally.
    if scene.daemon != nil:
      var finished = true
      if scene.daemon.running:
        discard posix.kill(Pid(scene.daemon.processID), SIGTERM)
        let started = getMonoTime()
        discard scene.daemon.waitForExit(budgetMillis)
        # `waitForExit` answers the same status for a daemon that exited and
        # for one it killed at the budget; the elapsed time tells them apart.
        # Monotonic, so a wall-clock step during the stop cannot misname it.
        finished = (getMonoTime() - started).inMilliseconds < budgetMillis
      let code = scene.daemon.peekExitCode()
      result = scene.daemon.output
      stopOwned(scene.daemon)
      scene.daemon = nil
      let left = pathExists(scene.socket)
      if finished and code == 0 and not left:
        return
      let what =
        if not finished: "did not finish its orderly stop within " &
          $budgetMillis & " ms and was killed"
        elif code != 0: "exited with status " & $code & " on SIGTERM"
        else: "exited 0 on SIGTERM but did not remove its socket"
      raise newException(IOError, "the daemon on " & scene.socket & " " &
        what & " (exit status " & $code & "); at " & scene.socket & ": " &
        describePath(scene.socket) & "; the next daemon on this endpoint " &
        "would refuse it. Daemon output:\n" & result.strip())

  proc cleanup*(scene: var RestartScene) =
    if scene.daemon != nil:
      stopOwned(scene.daemon)
      scene.daemon = nil
    try: removeDir(scene.root)
    except CatchableError: discard

  proc runquota*(scene: RestartScene; args: openArray[string];
                 env: StringTableRef = nil): tuple[code: int; output: string] =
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
    ## Whether it ended BY ITSELF in that time. `waitForExit` with a time
    ## limit is no such question: it kills the process when the time is over,
    ## so that afterwards nothing is running in either case.
    var waited = 0
    while process.running:
      if waited >= budgetMillis: return false
      sleep(25)
      waited += 25
    true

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
