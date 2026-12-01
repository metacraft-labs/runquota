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
  import std/[json, monotimes, os, osproc, streams, strtabs, strutils, times]

  import daemon_binary
  import private_daemon_fixture

  export private_daemon_fixture

  const InheritedSupervisorKeys* = ["RUNQUOTA_PARENT_LEASE",
    "RUNQUOTA_PARENT_CPU_MILLI", "RUNQUOTA_BRIDGE_LEASE", "RUNQUOTA_JOBSERVER_FIFO",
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

  proc runOuter*(daemon: var NestedDaemon; args: openArray[string];
                 seconds: int): OuterRun =
    ## `runquota ARGS` with the daemon's environment, stderr merged into
    ## stdout. A run still going after `seconds` reads as exit -1, and is
    ## ended: first by stopping the daemon this test started, which ends
    ## every client waiting on it; then, since a bridge that has lost its
    ## daemon keeps running its command, by ending the outer process this
    ## test started (SIGTERM, which a supervising client forwards to its
    ## command, then SIGKILL).
    var process = startProcess(cliPath(), env = daemon.env, args = args,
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
