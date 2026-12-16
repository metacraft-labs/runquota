## A private `runquotad` and the shipped `runquota` CLI, for the tests of
## supervising clients started inside another supervised tree: a
## `runquota run` or `runquota acquire` under a parent lease, and one inside
## a `runquota jobserver` bridge.
##
## The tests drive real binaries only. The outer supervisor is started by
## the test, and the nested clients are started by a shell script that
## supervisor runs, exactly as a build step would run them. What the nested
## clients did is read back from the daemon (`runquota leases --json`,
## `runquota status --json`) by commands inside the nested tree, so it is
## observed while it is held, not reconstructed afterwards.
##
## A NESTED CLIENT THAT WAITS FOR EVER IS THE FAILURE UNDER TEST, so every
## outer command runs under a bound (`runOuter`): when the bound runs out
## the daemon THIS test started is stopped, which ends every client waiting
## on it, and the run reads as exit -1. Nothing else is signalled.
##
## ISOLATION. Every daemon is on its own socket in a fresh 0700 directory
## (`private_daemon_fixture`), and every variable through which an enclosing
## supervisor could reach the clients under test is removed: a parent lease,
## a bridge's lease, an enclosing jobserver and the width an enclosing
## `runquota run` exported. The suite itself is normally run under
## `runquota run`, so without this the tests would measure their runner.

when defined(posix):
  import std/[algorithm, json, monotimes, os, osproc, streams, strtabs,
      strutils, times]

  import daemon_binary
  import private_daemon_fixture

  export private_daemon_fixture

  const InheritedSupervisorKeys* = ["RUNQUOTA_PARENT_LEASE",
    "RUNQUOTA_PARENT_CPU_MILLI", "RUNQUOTA_PARENT_MEMORY_BYTES",
    "RUNQUOTA_BRIDGE_LEASE", "RUNQUOTA_JOBSERVER_FIFO",
    "RUNQUOTA_JOBSERVER_TREE", "RUNQUOTA_RUN_WIDTH",
    "RUNQUOTA_RUN_STATS_KEY", "MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS"]

  type
    NestedDaemon* = object
      root*, socket*: string
      env*: StringTableRef
      process*: Process
      stopped*: bool

    OuterRun* = tuple[code: int, output: string, timedOut: bool]

  proc startNestedDaemon*(prefix: string; cpuMilli: int): NestedDaemon =
    result.root = scratchDir(prefix)
    result.socket = result.root / "d.sock"
    result.env = privateEnv(result.socket)
    for key in InheritedSupervisorKeys:
      result.env.del(key)
    # The scripts below name the CLI and the scratch directory through
    # these two variables rather than through text substituted into them.
    result.env["RQN_CLI"] = cliPath()
    result.env["RQN_DIR"] = result.root
    result.process = launchOwned(result.root, result.socket, result.env,
      daemonArgs(result.root, result.socket, ["--cpu-milli", $cpuMilli]))

  proc stop*(daemon: var NestedDaemon) =
    if not daemon.stopped:
      stopOwned(daemon.process)
      daemon.stopped = true
    removeDir(daemon.root)

  proc writeScript*(daemon: NestedDaemon; name, body: string): string =
    ## A `/bin/sh` script in the daemon's scratch directory.
    result = daemon.root / name
    writeFile(result, "#!/bin/sh\n" & body)
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

  proc writeFakeNim*(daemon: var NestedDaemon): string =
    ## A stand-in `nim` in the scratch directory, named so that `runquota
    ## run`'s `nim` adapter recognises `nim c ...` and passes the width as
    ## `--parallelBuild:N`: the explicit form a client inside a bridge takes
    ## tokens for. It prints `TAG width=<RUNQUOTA_RUN_WIDTH>
    ## parallelBuild=<N>` and then runs the script given after TAG, if any,
    ## with `sh`. Its path is also in the environment as `RQN_NIM`.
    ##
    ## JUSTIFIED STAND-IN: the behaviour under test is what the client gives
    ## its command, and a real compile would add minutes and nothing else.
    createDir(daemon.root / "bin")
    result = daemon.writeScript("bin/nim", """
[ "$1" = c ] && shift
pb=none
case "$1" in --parallelBuild:*) pb=${1#--parallelBuild:}; shift ;; esac
tag=$1; shift
echo "$tag width=$RUNQUOTA_RUN_WIDTH parallelBuild=$pb"
if [ $# -gt 0 ]; then exec sh "$@"; fi
""")
    daemon.env["RQN_NIM"] = result

  proc runWith*(daemon: var NestedDaemon; env: StringTableRef;
                args: openArray[string]; seconds: int): OuterRun

  proc runOuter*(daemon: var NestedDaemon; args: openArray[string];
                 seconds: int): OuterRun =
    ## `runWith` the daemon's own environment.
    daemon.runWith(daemon.env, args, seconds)

  proc runWith*(daemon: var NestedDaemon; env: StringTableRef;
                args: openArray[string]; seconds: int): OuterRun =
    ## `runquota ARGS` with the daemon's environment, stderr merged into
    ## stdout. A run still going after `seconds` reads as exit -1, and is
    ## ended: first by stopping the daemon this test started, which ends
    ## every client waiting on it; then, since a bridge that has lost its
    ## daemon keeps running its command, by ending the outer process this
    ## test started (SIGTERM, which a supervising client forwards to its
    ## command, then SIGKILL).
    var process = startProcess(cliPath(), env = env, args = args,
      options = {poStdErrToStdOut})
    defer: process.close()
    let deadline = getMonoTime() + initDuration(seconds = seconds)
    while process.running and getMonoTime() < deadline:
      sleep(50)
    let timedOut = process.running
    if timedOut:
      stopOwned(daemon.process)
      daemon.stopped = true
      if process.running:
        process.terminate()
        discard process.waitForExit(10_000)
      if process.running:
        process.kill()
    let text = process.outputStream.readAll()
    let code = process.waitForExit(30_000)
    ((if timedOut: -1 else: code), text, timedOut)

  proc readJsonFile*(path: string): JsonNode =
    ## The JSON a command inside the nested tree wrote, or nil when it
    ## wrote none (it never ran).
    if not fileExists(path):
      return nil
    try: parseJson(readFile(path))
    except CatchableError: nil

  proc leaseByStatsKey*(leases: JsonNode; key: string): JsonNode =
    ## The lease of a `runquota leases --json` answer whose command stats
    ## key is `key`, or nil.
    if leases.isNil or not leases.hasKey("leases"):
      return nil
    for lease in leases["leases"]:
      if lease{"command_stats_id"}.getStr() == key:
        return lease
    nil

  proc hostLeaseCount*(leases: JsonNode): int =
    ## Leases that are not sub-leases: those the host ledger holds.
    if leases.isNil or not leases.hasKey("leases"):
      return -1
    for lease in leases["leases"]:
      if lease{"parent_lease_id"}.getBiggestInt() == 0:
        inc result

  proc idOf*(lease: JsonNode): int64 =
    if lease.isNil: -1 else: lease{"id"}.getBiggestInt()

  proc parentOf*(lease: JsonNode): int64 =
    if lease.isNil: -1 else: lease{"parent_lease_id"}.getBiggestInt()

  proc cpuOf*(lease: JsonNode): int64 =
    if lease.isNil: -1 else: lease{"resources"}{"cpu_milli"}.getBiggestInt()

  proc memoryOf*(lease: JsonNode): int64 =
    if lease.isNil: -1
    else: lease{"resources"}{"memory_bytes"}.getBiggestInt()

  type HostLedger* = tuple[reservedCpu, reservedMemory, groupCpu,
    groupMemory: int64]

  proc hostLedger*(status: JsonNode): HostLedger =
    ## What the host ledger holds, from a `runquota status --json` answer:
    ## the machine's reserved CPU and memory, and the sum of what every
    ## session group holds. -1 throughout when there is no answer.
    if status.isNil or not status.hasKey("reserved"):
      return (-1'i64, -1'i64, -1'i64, -1'i64)
    result.reservedCpu = status["reserved"]{"cpu_milli"}.getBiggestInt()
    result.reservedMemory = status["reserved"]{"memory_bytes"}.getBiggestInt()
    if status.hasKey("session_groups"):
      for group in status["session_groups"]:
        result.groupCpu += group{"held_cpu_milli"}.getBiggestInt()
        result.groupMemory += group{"held_memory_bytes"}.getBiggestInt()

  proc withBridgeVariables*(env: StringTableRef; fifoPath: string):
      StringTableRef =
    ## `env` plus the variables a bridge gives its command, naming
    ## `fifoPath` as its FIFO and a lease that does not exist: what a
    ## process finds when the bridge that set them has ended.
    result = newStringTable(modeCaseSensitive)
    for key, value in env: result[key] = value
    result["RUNQUOTA_JOBSERVER_FIFO"] = fifoPath
    result["MAKEFLAGS"] = " -j4 --jobserver-auth=fifo:" & fifoPath
    result["CARGO_MAKEFLAGS"] = result["MAKEFLAGS"]
    result["RUNQUOTA_BRIDGE_LEASE"] = "987654"

  proc peakConcurrency*(logPath: string): tuple[peak, jobs: int] =
    ## The deepest overlap of `+ ns` / `- ns` intervals written by jobs to
    ## `logPath`. Ends sort before starts on a tie, so back-to-back jobs do
    ## not count as overlapping.
    if not fileExists(logPath): return
    var events: seq[(int64, int)] = @[]
    for line in readFile(logPath).splitLines():
      let parts = line.splitWhitespace()
      if parts.len != 2: continue
      let stamp = parseBiggestInt(parts[1])
      if parts[0] == "+":
        events.add((stamp, 1))
        inc result.jobs
      elif parts[0] == "-":
        events.add((stamp, -1))
    events.sort(proc (a, b: (int64, int)): int =
      result = cmp(a[0], b[0])
      if result == 0: result = cmp(a[1], b[1]))
    var depth = 0
    for (_, delta) in events:
      depth += delta
      result.peak = max(result.peak, depth)
