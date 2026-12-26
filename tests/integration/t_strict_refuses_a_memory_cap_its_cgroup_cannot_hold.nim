## Under `RUNQUOTA_STRICT`, a memory cap in kill mode is refused when the
## tree would be placed but the memory controller does not reach its
## cgroup leaf, so no `memory.max` could be written.
##
## The launcher used to place such a tree, write no limit, say "memory cap
## not enforced" once the command ran, and run it also under STRICT. Now a
## STRICT `runquota run` refuses before anything starts: exit 1, the command
## never ran, the lease given back. Without STRICT it runs and says so, as
## before.
##
## THE CGROUPS ARE REAL. A test-owned root below the user's delegated
## subtree (`delegatedTestRoot`) holds two parents. `nomem` enables only
## `cpu` for its children, so a launcher root inside it gets a CPU-placed
## leaf without the memory controller. `withmem` enables `cpu` and
## `memory`. Each run names its root inside one of them in
## `RUNQUOTA_CGROUP_ROOT`. The daemon is real and private; its grant is the
## budget cap, whose kill figure is the cap itself.
##
## CONTROLS: the same STRICT kill-mode run under `withmem` starts; under
## `nomem`, STRICT with the cap advisory (`RUNQUOTA_MEMORY_CAP=advisory`)
## or none starts. Where this host gives the user no delegated cgroup v2
## subtree, every case is reported SKIPPED with the reason.

when defined(linux):
  import std/[os, osproc, streams, strtabs, strutils, unittest]

  import runquota_core
  import runquota_process
  from runquota_client import StrictRefusalExitCode
  import daemon_binary
  import private_daemon_fixture
  import cgroup_test_root

  const
    KiB = 1024'u64
    GiB = 1024'u64 * 1024'u64 * 1024'u64

  let root = scratchDir("rqstrictleaf")
  let socket = root / "d.sock"
  let env = privateEnv(socket)
  let procRoot = root / "proc"
  createDir(procRoot)
  writeFile(procRoot / "meminfo",
    "MemTotal:       " & $(32'u64 * GiB div KiB) & " kB\n" &
    "MemFree:        " & $(16'u64 * GiB div KiB) & " kB\n" &
    "MemAvailable:   " & $(30'u64 * GiB div KiB) & " kB\n" &
    "Buffers:          10240 kB\n" &
    "Cached:          204800 kB\n")
  let daemonEnv = newStringTable(modeCaseSensitive)
  for key, value in env.pairs: daemonEnv[key] = value
  daemonEnv["RUNQUOTA_PROC_ROOT"] = procRoot
  let daemon = launchOwned(root, socket, daemonEnv,
    daemonArgs(root, socket, ["--cpu-milli", "8000",
      "--memory-bytes", $(8'u64 * GiB)]))

  var reason = ""
  let testRoot = delegatedTestRoot(reason)

  proc parentWith(name, controllers: string): string =
    ## A cgroup directly in the test root whose children get exactly
    ## `controllers` ("" with the reason in `reason` when it cannot be made).
    result = testRoot / name
    try:
      createDir(testRoot)
      writeFile(testRoot / "cgroup.subtree_control", "+cpu +memory")
      createDir(result)
      writeFile(result / "cgroup.subtree_control", controllers)
    except IOError, OSError:
      reason = "cannot prepare " & result & ": " & getCurrentExceptionMsg()
      result = ""

  let noMemory = if testRoot.len > 0: parentWith("nomem", "+cpu") else: ""
  let withMemory =
    if noMemory.len > 0: parentWith("withmem", "+cpu +memory") else: ""

  type Ran = object
    code: int
    stderrText: string
    commandRan: bool

  proc runUnder(parent, name, capMode: string; strict: bool): Ran =
    ## `runquota run --cap` with its root in `parent`, its command touching
    ## a marker.
    let marker = root / (name & ".ran")
    var runEnv = newStringTable(modeCaseSensitive)
    for key, value in env.pairs: runEnv[key] = value
    runEnv["RUNQUOTA_CGROUP_ROOT"] = parent / ("root-" & name)
    runEnv["RUNQUOTA_MEMORY_CAP"] = capMode
    if strict: runEnv["RUNQUOTA_STRICT"] = "1"
    else: runEnv.del("RUNQUOTA_STRICT")
    let p = startProcess(cliPath(), env = runEnv, args = @["run",
      "--width", "1", "--mem", "64M", "--", "touch", marker],
      options = {poUsePath})
    defer: p.close()
    result.stderrText = p.errorStream.readAll()
    result.code = p.waitForExit()
    result.commandRan = fileExists(marker)
    checkpoint name & ": exit " & $result.code & "; stderr:\n" &
      result.stderrText

  proc noLeaseLeft(): bool =
    "\"leases\":[]" in cli(env, ["leases", "--json"]).output.replace(" ", "")

  const Refused = "RUNQUOTA_STRICT is set and the memory cap cannot be enforced"

  suite "STRICT refuses a kill-mode memory cap its cgroup leaf cannot hold":
    test "CONTROL: the memory controller reaches the leaf; a STRICT " &
        "kill-mode run starts":
      if withMemory.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let ran = runUnder(withMemory, "withmem", "kill", strict = true)
        check ran.code == 0
        check ran.commandRan
        check Refused notin ran.stderrText
        check "memory cap not enforced" notin ran.stderrText

    test "STRICT, no memory controller below the root: refused, the " &
        "command never ran, no lease left, the reason named":
      if noMemory.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let ran = runUnder(noMemory, "nomemstrict", "kill", strict = true)
        check ran.code == StrictRefusalExitCode
        check not ran.commandRan
        check noLeaseLeft()
        check Refused in ran.stderrText
        check "the tree's cgroup leaf can hold no memory limit" in
          ran.stderrText
        check noMemory in ran.stderrText

    test "without STRICT, no memory controller: it runs, and says the cap " &
        "is not enforced":
      if noMemory.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let ran = runUnder(noMemory, "nomemplain", "kill", strict = false)
        check ran.code == 0
        check ran.commandRan
        check Refused notin ran.stderrText
        check "memory cap not enforced" in ran.stderrText

    test "CONTROL: STRICT, no memory controller, the cap advisory by " &
        "choice or none: it runs":
      if noMemory.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        for mode in ["advisory", "none"]:
          let ran = runUnder(noMemory, "nomem-" & mode, mode, strict = true)
          check ran.code == 0
          check ran.commandRan
          check Refused notin ran.stderrText

  if testRoot.len > 0:
    let left = removeTestRoot(testRoot)
    if left.len > 0: echo "test root not removed: " & left
  daemon.terminate()
  discard daemon.waitForExit()
  daemon.stopOwned()
else:
  import reasoned_skip
  platformUnavailable("t_strict_refuses_a_memory_cap_its_cgroup_cannot_hold",
    "Linux", "cgroups exist only on Linux")
