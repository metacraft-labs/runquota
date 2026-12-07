## The cgroup tests' own root (`tests/support/cgroup_test_root.nim`) stays
## under the limit of the cgroup that runs them, so the suite can run inside
## the memory-capped unit a shared build host wraps a heavy step in.
##
## THE DEFECT GUARDED. `delegatedTestRoot` used to put every test root beside
## the user's `runquota.slice`, and to skip (its reason: "name its unit in
## RUNQUOTA_AGENT_SESSION_SCOPE") whenever the suite ran under a limited
## cgroup, because a tree there would leave the limit. Under `systemd-run
## --user -p MemoryMax=...` every cgroup test then reported SKIPPED, and
## naming the unit did not help: the root was still a sibling slice, outside
## the cap. Now the root follows RunQuota's own rule for a caller's limit
## (`resolveCgroupRoot`): inside the limited cgroup L when systemd delegates
## it, a refusal naming `-p Delegate=yes` when it does not.
##
## WHAT IS GUARDED, each case starting a copy of this test as the PROBE in a
## real `systemd-run --user --scope` with a real `MemoryMax`. The probe asks
## `delegatedMemoryTestRoot` for a root, places a memory-capped child in it
## through RunQuota's own launch path (`RUNQUOTA_CGROUP_ROOT` naming the
## root, `currentCgroupRoot`, `launchProcess`), removes the root, and prints
## what happened.
##
## * (a) Delegated, capped scope: the root lies inside the scope, the probe
##   was moved into `<scope>/caller`, the child ran in a leaf below the root
##   with its cap, and the root was removed. Fails against the old helper,
##   which returned "" with the skip reason.
## * (b) Capped scope that is not delegated: no root, and the reason names
##   the scope, its `memory.max` and `-p Delegate=yes`, so a skip says which
##   host arrangement lets the test run.
## * (c) The agent session's scope, named by the marker: the scope is left
##   on purpose, so the root is the slice beside `runquota.slice`, as before.
##
## SKIPPED, with the reason, where this user has no `systemd-run --user` or
## no delegated cgroup v2 subtree with the cpu and memory controllers.
##
## NO MOCKS: real scopes, real limits, real cgroup files. Each scope ends
## with its probe, and systemd removes its cgroup.

when defined(linux):
  import std/[os, osproc, posix, strutils, unittest]

  import runquota_core
  import runquota_process
  import cgroup_test_root

  proc ownCgroup(): string = cgroupOfPid(getCurrentProcessId())

  if paramCount() >= 1 and paramStr(1) == "--report":
    echo ownCgroup()
    quit(0)

  if paramCount() >= 1 and paramStr(1) == "--probe":
    # Inside the scope: the root the cgroup tests would get, and one capped
    # launch into it, as `t_memory_cap_linux` makes.
    var reason = ""
    let root = delegatedMemoryTestRoot(reason)
    echo "root=" & root
    echo "reason=" & reason.replace("\n", " ")
    echo "caller_cgroup=" & ownCgroup()
    if root.len > 0:
      putEnv(CgroupRootEnvVar, root)
      let resolved = currentCgroupRoot()
      echo "resolved_path=" & resolved.path
      echo "resolved_holder=" & resolved.holder
      var spec = commandSpec([getAppFilename(), "--report"])
      spec.cgroup = targetFor(resolved, "test-root-probe",
        sessionPriorityNormal, reclaimed = false)
      spec.memoryCapBytes = 64'u64 shl 20
      spec.memoryCapAction = mcaKill
      var child = launchProcess(spec)
      let info = child.info
      let completion = child.waitForCompletion(60_000)
      child.close()
      echo "child_cgroup_path=" & info.cgroupPath
      echo "child_problem=" & info.cgroupProblem.replace("\n", " ")
      echo "child_memory_problem=" & info.memoryCapProblem.replace("\n", " ")
      echo "child_reported=" & completion.stdout.strip()
      echo "removed=" & removeTestRoot(root)
      echo "root_left=" & $dirExists(root)
    quit(0)

  proc field(output, key: string): string =
    for line in output.splitLines():
      if line.startsWith(key & "="):
        return line[key.len + 1 .. ^1]
    ""

  proc systemdRunProblem(): string =
    if findExe("systemd-run").len == 0:
      return "no systemd-run on PATH"
    let (output, code) = execCmdEx("systemd-run --user --scope -q -- true")
    if code != 0:
      return "systemd-run --user --scope does not work here (exit " & $code &
        "): " & output.strip()
    ""

  proc inScope(properties: seq[string]; unit: string;
               env: seq[string]): string =
    ## Run the probe in a fresh scope; its output.
    var command = "systemd-run --user --scope -q"
    if unit.len > 0:
      command.add(" --unit=" & quoteShell(unit))
    for property in properties:
      command.add(" -p " & quoteShell(property))
    command.add(" -- env -u " & AgentSessionScopeEnvVar & " -u " &
      CgroupRootEnvVar)
    for entry in env:
      command.add(" " & quoteShell(entry))
    command.add(" " & quoteShell(getAppFilename()) & " --probe")
    let (output, code) = execCmdEx(command)
    checkpoint output
    doAssert code == 0, "the scope's probe failed: " & output
    output

  suite "the cgroup tests' root under the caller's limit":
    # Whether this host can give a test root at all, limits aside: the
    # precondition of every case.
    var reason = systemdRunProblem()
    if reason.len == 0:
      let sibling = delegatedTestRoot(reason, checkLimits = false)
      if sibling.len > 0:
        let memory = probeMemory(CgroupRoot(state: crsExplicit,
          path: sibling))
        if not memory.available:
          reason = memory.problem
    let tag = $getCurrentProcessId()

    test "(a) a delegated, capped scope holds the test root":
      if reason.len > 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let output = inScope(@["Delegate=yes", "MemoryMax=1G"], "", @[])
        let caller = output.field("caller_cgroup")
        let scope = CgroupMountPoint & caller.parentDir
        let root = output.field("root")
        check output.field("reason") == ""
        check caller.endsWith("/" & HolderCallerLeaf)
        check root.parentDir == scope
        check root.extractFilename.startsWith("runquota-test-")
        # The probe's own launcher resolves the root as given: no second
        # holder, since the root already lies inside the limit.
        check output.field("resolved_path") == root
        check output.field("resolved_holder") == ""
        check output.field("child_problem") == ""
        check output.field("child_memory_problem") == ""
        check output.field("child_cgroup_path").startsWith(root & "/")
        check CgroupMountPoint & output.field("child_reported") ==
          output.field("child_cgroup_path")
        check output.field("removed") == ""
        check output.field("root_left") == "false"

    test "(b) a capped scope that is not delegated names Delegate=yes":
      if reason.len > 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let output = inScope(@["MemoryMax=1G"], "", @[])
        let why = output.field("reason")
        check output.field("root") == ""
        check output.field("caller_cgroup") in why
        check "memory.max=1073741824" in why
        check "-p Delegate=yes" in why
        # The skip says what happens to the test, not to a launcher's tree.
        check "the tree runs in the launcher's cgroup" notin why
        check why.endsWith("so this test has no cgroup root and is skipped")

    test "(c) the agent session's scope is left: the root is beside runquota.slice":
      if reason.len > 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let unit = "agent-session-rqtest-root-" & tag
        let output = inScope(@["MemoryMax=1G"], unit,
          @[AgentSessionScopeEnvVar & "=" & unit & ".scope"])
        let root = output.field("root")
        check output.field("reason") == ""
        check root.parentDir.endsWith("/user@" & $getuid() & ".service")
        check root.extractFilename.startsWith("runquota-test-")
        check root.endsWith(".slice")
        check output.field("child_cgroup_path").startsWith(root & "/")
        check output.field("removed") == ""

when not defined(linux):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_cgroup_test_root_under_caller_limit", "Linux",
    "the cgroup tests' root is a Linux cgroup v2 directory")
