## `test_rqm_overhead_gate_memory_cap`: the overhead gate's memory-cap switch
## compares arms that differ by exactly one stage of the cap, and refuses to
## run when its ON arm's launches apply no cap.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * The pairing (`memoryCapArms`): `memory-cap` is the whole mechanism
##   against none of it; `memory-cap:<stage>` is that stage against the
##   stage before it, so each comparison adds exactly one stage, and an
##   unknown stage is a usage error. So is `leaf`: the gate's trees have a
##   leaf of their own at `controller` too, and its arms would be the same.
##   Mutations: pairing a stage against the bottom arm (two stages at once)
##   fails the one-step property; accepting `leaf`.
## * The argument parsing: `--switch=memory-cap[:STAGE]` reaches the
##   configuration as given.
## * The probe (`memoryCapProbeLevel`): the level a tree's own cgroup shows
##   (none, controller, leaf, limits), from the probe script's output, and
##   `controller-root`: no memory files on the tree's leaf but on the group
##   directory above it. Each real-launch arm gets a root of its own,
##   as in the gate. Mutation: the placement enabling the controller in the
##   group directory at `controller-root` too (the ON arm then shows
##   `leaf` and the check refuses it).
## * THE CONFIGURATION CHECK PASSES ONLY ARMS THAT REALLY APPLY THEIR
##   STAGE, AND REFUSES A VACUOUS ON ARM, with real launches: for every
##   switch, each arm's environment, exactly as the gate builds it
##   (`memoryCapArms`), is resolved into a launch, the gate's probe script
##   runs in that launch's real cgroup, and `memoryCapConfigProblem` must
##   accept what it saw. An arm whose cap is left out must be refused.
##   In a delegated unit with a limit the test's roots lie inside the test's
##   own unit, where the gate never runs: a tree at `controller` then stays
##   in the shared leaf, and the check must refuse that.
##   Mutations: the switch leaving the ON arm's cap out (every switch's
##   real launch then shows a lower level, and the check that must accept
##   fails); a check that accepts any level (the vacuous arm is accepted).
## * The bottom arm through the REAL `runquota` CLI and a real private
##   `runquotad`: with `RUNQUOTA_MEMORY_CAP=none` its tree has no memory
##   cap at all, whatever the host file says (the cap is on by default on
##   Linux). Mutation: an environment that leaks a cap into the bottom arm
##   (the probe then shows one).
##
## Each arm's `RUNQUOTA_MEMORY_CAP` is turned into a launch's cap by the
## launching client's own resolver (`resolveMemoryCap`), with the host
## file's mode as this host's default (`defaultMemoryCapMode`) and a grant
## that carries a budget cap, as the gate's private daemon gives a first run
## of the probe, and launched through the real `runquota_process` launcher.
##
## * The report's spawn path (`memoryCapSpawnPath`): `clone3` for every
##   arm (each is placed), `fork` when `LD_PRELOAD` is set in the
##   launchers' environment, and the warning
##   (`ldPreloadWarning`) the gate prints when its own environment sets it.
##   Mutation: ignoring the environment.
##
## * THE DEFAULT PATH (`memory-cap:default`): the ON arm leaves
##   `RUNQUOTA_MEMORY_CAP` unset (`runEnv` exports nothing for it), its
##   probe is accepted at `mclLimits` at whatever cap the grant carries and
##   never at `max`, an ON arm that capped in advisory mode is refused with
##   the reason, the `run-64` actions name one command id, and the switch is
##   a usage error on macOS. Through the real CLI and daemon, with no host
##   file and a root of its own, the ON arm's probe shows a kill leaf.
##   Mutations: exporting `none` for the default arm (the real probe then
##   shows no cap), and accepting a value that is not a number as the granted cap.
##
## * `reprobuild-64` judges the whole cap on Linux too: its engine's
##   environment carries the arm's cgroup root and never an inherited one,
##   and `memory-cap:STAGE` / `memory-cap:default` are refused there (the
##   per-action launches have no stages, and the default path is the
##   launchers'), before any binary is looked for. Mutation: not dropping
##   an inherited `RUNQUOTA_CGROUP_ROOT` (the OFF arm's engine then gets
##   the gate's own).
##
## NO MOCKS: the real CLI and daemon (`daemon_binary`), the real cgroups of
## a test-owned root (`cgroup_test_root`). Linux only: the cap is a cgroup.

when defined(linux):
  import std/[options, os, strutils, tempfiles, unittest]

  import runquota_core
  import runquota_exec
  import runquota_process
  import runquota_process/memory_cap_unit
  import runquota_daemon/host_config
  import cgroup_test_root
  import daemon_binary

  import ../../benchmarks/lib/runquota_overhead_gate as gate

  suite "the overhead gate's memory-cap switch":
    test "each comparison adds exactly one stage":
      let order = [mclNone, mclLeaf, mclLimits]
      proc rank(level: MemoryCapLevel): int = order.find(level)
      let whole = memoryCapArms("memory-cap")
      check whole[armOff].cap == GateNoMemoryCap
      check whole[armOff].level == mclNone
      check whole[armOn].cap == GateMemoryCap
      check whole[armOn].stage == ""
      check whole[armOn].level == mclLimits
      for (previous, stage) in [("off", "controller"), ("leaf", "limits"),
          ("limits", "classify")]:
        let arms = memoryCapArms("memory-cap:" & stage)
        check arms[armOn].stage == stage
        check arms[armOn].cap == GateMemoryCap
        # The OFF arm is the stage before: none for the first stage.
        if previous == "off":
          check arms[armOff].cap == GateNoMemoryCap
          check arms[armOff].stage == ""
        else:
          check arms[armOff].cap == GateMemoryCap
          check arms[armOff].stage == previous
        # One visible step, except classify, whose reads at the end are
        # invisible from inside the tree.
        if stage == "classify":
          check arms[armOff].level == arms[armOn].level
        else:
          check rank(arms[armOn].level) == rank(arms[armOff].level) + 1
      # The stage left out: `controller` shows what `leaf` shows.
      check memoryCapArms("memory-cap:controller")[armOn].level ==
        memoryCapArms("memory-cap:limits")[armOff].level
      try:
        discard memoryCapArms("memory-cap:leaf")
        check false
      except ValueError as refusal:
        check "both arms would do the same" in refusal.msg
      # `controller-root` is a measurement beside the chain, not a step of
      # it: the controller in the root only, against no cap.
      let rootOnly = memoryCapArms("memory-cap:controller-root")
      check rootOnly[armOff].cap == GateNoMemoryCap
      check rootOnly[armOff].stage == ""
      check rootOnly[armOff].level == mclNone
      check rootOnly[armOn].cap == GateMemoryCap
      check rootOnly[armOn].stage == "controller-root"
      check rootOnly[armOn].level == mclControllerRoot
      for bad in ["memory-cap:", "memory-cap:none", "memory-capx",
                  "memory-cap:limits:x"]:
        expect ValueError:
          discard memoryCapArms(bad)

    test "the default path: unset in the ON arm, any granted cap, one id":
      let arms = memoryCapArms("memory-cap:default")
      check arms[armOff].cap == GateNoMemoryCap
      check arms[armOff].level == mclNone
      check arms[armOn].cap == GateDefaultMemoryCap
      check arms[armOn].stage == ""
      check arms[armOn].level == mclLimits
      check armCapBytes(arms[armOn]) == 0'u64
      check armCapBytes(arms[armOff]) == GateMemoryCapBytes
      check capReportText(arms[armOn]) == "unset (the default path)"
      check capReportText(arms[armOff]) == GateNoMemoryCap
      expect ValueError:
        discard memoryCapArms("memory-cap:default", macos = true)
      # The ON arm exports no RUNQUOTA_MEMORY_CAP at all; the OFF arm
      # exports `none`, whatever the gate's own environment carries.
      let hadCap = existsEnv(MemoryCapEnvVar)
      let priorCap = getEnv(MemoryCapEnvVar)
      putEnv(MemoryCapEnvVar, "kill")
      defer:
        if hadCap: putEnv(MemoryCapEnvVar, priorCap)
        else: delEnv(MemoryCapEnvVar)
      let onEnv = runEnv("/s", "", "/r", memoryCap = arms[armOn])
      let offEnv = runEnv("/s", "", "/r", memoryCap = arms[armOff])
      for entry in onEnv:
        check not entry.startsWith(MemoryCapEnvVar & "=")
      check (MemoryCapEnvVar & "=" & GateNoMemoryCap) in offEnv
      # Any numeric cap is the default path's grant; `max` is not a cap.
      const granted = "cgroup=/u/r/group-x/cap-1-2\nmemory=1\n" &
        "max=17179869184\noomgroup=1\n"
      check memoryCapProbeLevel(granted, 0'u64) == mclLimits
      check memoryCapProbeLevel(granted, GateMemoryCapBytes) == mclUnknown
      check memoryCapProbeLevel("cgroup=/u/r/group-x/cap-1-2\nmemory=1\n" &
        "max=max\noomgroup=1\n", 0'u64) == mclLeaf
      check memoryCapProbeLevel("cgroup=/u/r/group-x/cap-1-2\nmemory=1\n" &
        "max=garbled\noomgroup=1\n", 0'u64) == mclUnknown
      # An ON arm that capped in advisory mode (a leaf without a limit) is
      # refused, and the refusal says the default was narrowed.
      let advisory = memoryCapConfigProblem(arms, [mclNone, mclLeaf])
      check "unset, the default path" in advisory
      check "advisory mode" in advisory
      check memoryCapConfigProblem(arms, [mclNone, mclLimits]) == ""
      # Both arms' actions name the same command id.
      let script = run64Script("/bin/runquota", Run64DefaultStatsKey)
      check ("--stats-key " & Run64DefaultStatsKey) in script
      check "--stats-key" notin run64Script("/bin/runquota")

    test "reprobuild-64: the arm's cgroup root, and the whole cap only":
      let hadRoot = existsEnv("RUNQUOTA_CGROUP_ROOT")
      let priorRoot = getEnv("RUNQUOTA_CGROUP_ROOT")
      putEnv("RUNQUOTA_CGROUP_ROOT", "/sys/fs/cgroup/inherited")
      defer:
        if hadRoot: putEnv("RUNQUOTA_CGROUP_ROOT", priorRoot)
        else: delEnv("RUNQUOTA_CGROUP_ROOT")
      let placed = reprobuildEnv("/s", armOn, "/sock", "", "4G",
        "/sys/fs/cgroup/u/gate-engine-on.slice")
      check "RUNQUOTA_CGROUP_ROOT=/sys/fs/cgroup/u/gate-engine-on.slice" in
        placed
      check "RUNQUOTA_MEMORY_CAP=4G" in placed
      let unplaced = reprobuildEnv("/s", armOff, "/sock", "")
      for env in [placed, unplaced]:
        check "RUNQUOTA_CGROUP_ROOT=/sys/fs/cgroup/inherited" notin env
      for entry in unplaced:
        check not entry.startsWith("RUNQUOTA_CGROUP_ROOT=")
      for switch in ["memory-cap:controller", "memory-cap:default"]:
        checkpoint(switch)
        var cfg = parseGateArgs(["--case=reprobuild-64", "--switch=" & switch])
        let scratch = createTempDir("rqgrb", "")
        defer: removeDir(scratch)
        try:
          discard makeCase(cfg, scratch)
          check false
        except CaseUnavailable as refusal:
          check "whole memory cap" in refusal.msg

    test "the switch is parsed as given":
      let cfg = parseGateArgs(["--case=run-64", "--switch=memory-cap:limits"])
      check cfg.switch == "memory-cap:limits"
      check isMemoryCapSwitch(cfg.switch)
      check isMemoryCapSwitch("memory-cap")
      check not isMemoryCapSwitch("cgroups")

    test "the probe's levels":
      const capped = "cgroup=/u/r/group-x/cap-1-2\nmemory=1\nmax=1073741824\n" &
        "oomgroup=1\n"
      check memoryCapProbeLevel(capped, GateMemoryCapBytes) == mclLimits
      check memoryCapProbeLevel(capped, 2 * GateMemoryCapBytes) == mclUnknown
      check memoryCapProbeLevel("cgroup=/u/r/group-x/cap-1-2\nmemory=1\n" &
        "max=max\noomgroup=1\n", GateMemoryCapBytes) == mclLeaf
      check memoryCapProbeLevel("cgroup=/u/r/group-x/shared\nmemory=1\n" &
        "max=max\noomgroup=0\n", GateMemoryCapBytes) == mclController
      check memoryCapProbeLevel("cgroup=/u/r/group-x/shared\nmemory=0\n",
        GateMemoryCapBytes) == mclNone
      # The group directory above the shared leaf has the memory files:
      # the controller enabled in the root only.
      check memoryCapProbeLevel("cgroup=/u/r/group-x/shared\nmemory=0\n" &
        "parentmemory=1\n", GateMemoryCapBytes) == mclControllerRoot
      check memoryCapProbeLevel("cgroup=/u/r/group-x/shared\nmemory=0\n" &
        "parentmemory=0\n", GateMemoryCapBytes) == mclNone
      # The same in a leaf of the tree's own, which is where a tree outside
      # its launcher's unit is.
      check memoryCapProbeLevel("cgroup=/u/r/group-x/cap-1-2\nmemory=0\n" &
        "parentmemory=1\n", GateMemoryCapBytes) == mclControllerRoot
      check memoryCapProbeLevel("cgroup=/u/r/group-x/cap-1-2\nmemory=0\n" &
        "parentmemory=0\n", GateMemoryCapBytes) == mclNone
      check memoryCapProbeLevel("cgroup=/u/r/other/cap-1-2\nmemory=0\n" &
        "parentmemory=1\n", GateMemoryCapBytes) == mclUnknown
      # A tree left in the launcher's own cgroup (placement refused): its
      # slice has memory files, but it is not placed, so it is no level the
      # check could accept for controller-root.
      check memoryCapProbeLevel("cgroup=/user.slice/u/app.slice/x.scope\n" &
        "memory=0\nparentmemory=1\n", GateMemoryCapBytes) == mclUnknown
      check memoryCapProbeLevel("", GateMemoryCapBytes) == mclUnknown

    test "the check refuses an arm that is not at its level":
      let arms = memoryCapArms("memory-cap")
      check memoryCapConfigProblem(arms, [mclNone, mclLimits]) == ""
      let vacuous = memoryCapConfigProblem(arms, [mclNone, mclNone])
      check "on arm" in vacuous
      check "vacuous" in vacuous
      check memoryCapConfigProblem(arms, [mclLimits, mclLimits]).len > 0
      check memoryCapConfigProblem(memoryCapArms("memory-cap:limits"),
        [mclLeaf, mclLeaf]).len > 0
      # A tree in the shared leaf was not placed as the gate configured it.
      check memoryCapConfigProblem(memoryCapArms("memory-cap:controller"),
        [mclNone, mclController]).len > 0

    test "the report names the spawn path, and LD_PRELOAD is warned about":
      # The launcher creates every placed tree with clone3, capped or not
      # and at every stage, unless LD_PRELOAD is set in ITS environment,
      # which the gate's clients inherit from the gate. Mutation: ignoring
      # the environment (every arm then reads clone3).
      let preload = @["PATH=/bin", "LD_PRELOAD=/x/shim.so"]
      let clean = @["PATH=/bin", "LD_PRELOAD="]
      for switch in ["memory-cap", "memory-cap:controller-root",
          "memory-cap:controller", "memory-cap:limits",
          "memory-cap:classify", "memory-cap:default"]:
        checkpoint(switch)
        let arms = memoryCapArms(switch)
        for arm in Arm:
          check memoryCapSpawnPath(arms[arm], clean) ==
            (if hostPreloadSet(): "fork" else: "clone3")
          check memoryCapSpawnPath(arms[arm], preload) == "fork"
      check ldPreloadWarning(clean) == ""
      let warning = ldPreloadWarning(preload)
      check "LD_PRELOAD" in warning
      check "/x/shim.so" in warning
      check "fork" in warning

    var reason = ""
    let root = delegatedMemoryTestRoot(reason)
    var armRoots: seq[string]
      ## One fresh root per arm of each switch, as the gate gives each arm
      ## a root of its own: an arm's probe reads the directory above its
      ## leaf, which another arm's controller in a shared root would change.

    proc freshRoot(): string =
      var why = ""
      result = delegatedMemoryTestRoot(why)
      doAssert result.len > 0, why
      armRoots.add result

    proc resolveArm(arm: MemoryCapArm; spec: var CommandSpec) =
      ## The launching client's rule for `RUNQUOTA_MEMORY_CAP`, with this
      ## host's default mode and a grant that carries a budget cap, as the
      ## gate's private daemon grants a first run (see the header): an arm
      ## that left the variable unset would then be capped at it, and the
      ## check would see it.
      let resolution = resolveMemoryCap(GrantMemoryCap(known: true,
        capBytes: 8'u64 shl 30, basis: mcbBudget), defaultMemoryCapMode(),
        arm.cap, nested = false)
      doAssert resolution.error.len == 0, resolution.error
      spec.applyMemoryCap(resolution)

    proc launchedLevel(arm: MemoryCapArm; root, group: string):
        MemoryCapLevel =
      ## The level the gate's probe sees in a real launch of `arm`.
      var spec = commandSpec(["/bin/sh", "-c", memoryCapProbeScript])
      spec.cgroup = targetFor(CgroupRoot(state: crsExplicit, path: root),
        group, sessionPriorityNormal, reclaimed = false)
      resolveArm(arm, spec)
      if arm.stage.len > 0:
        putEnv(MemoryCapStageEnvVar, arm.stage)
      else:
        delEnv(MemoryCapStageEnvVar)
      defer: delEnv(MemoryCapStageEnvVar)
      var child = launchProcess(spec)
      let completion = child.waitForCompletion(30_000)
      child.close()
      memoryCapProbeLevel(completion.stdout, GateMemoryCapBytes)

    test "test_rqm_overhead_gate_memory_cap: real launches pass the check, a vacuous ON arm is refused":
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        # As the launcher decides it (`leafWithinCaller`).
        let insideCaller = leafWithinCaller(root,
          callerUnitDir(readFile("/proc/self/cgroup")))
        echo "  the test's roots lie " &
          (if insideCaller: "inside" else: "outside") & " its own unit"
        for switch in ["memory-cap", "memory-cap:controller-root",
                       "memory-cap:controller", "memory-cap:limits",
                       "memory-cap:classify"]:
          let arms = memoryCapArms(switch)
          var observed: array[Arm, MemoryCapLevel]
          for arm in Arm:
            observed[arm] = launchedLevel(arms[arm], freshRoot(),
              switch.replace(":", "-") & "-" & $arm)
          checkpoint switch & ": off " & $observed[armOff] & ", on " &
            $observed[armOn]
          if insideCaller and switch == "memory-cap:controller":
            check observed == [mclNone, mclController]
            check memoryCapConfigProblem(arms, observed).len > 0
          else:
            check memoryCapConfigProblem(arms, observed) == ""
        # The vacuous ON arm: the cap left out (the mode off for the run),
        # the stage still asked for.
        let arms = memoryCapArms("memory-cap")
        var leftOut = arms[armOn]
        leftOut.cap = GateNoMemoryCap
        let vacuous = launchedLevel(leftOut, freshRoot(), "vacuous")
        check vacuous == mclNone
        check "vacuous" in memoryCapConfigProblem(arms, [mclNone, vacuous])

    test "the bottom arm through the real CLI and daemon has no memory cap":
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let scratch = createTempDir("rqgmc", "")
        defer: removeDir(scratch)
        var cfg = parseGateArgs(["--case=run-64", "--switch=memory-cap"])
        cfg.daemonBin = daemonPath()
        cfg.cliBin = cliPath()
        let switches = armSwitchText(cfg, armOff)
        let daemon = gate.startDaemon(cfg, scratch, armOff, switches)
        defer: stopDaemon(daemon)
        let arms = memoryCapArms("memory-cap")
        # A root of its own: one a capped launch has used carries the
        # memory controller in its group directory, which the probe reads.
        let offRoot = freshRoot()
        let probed = probeMemoryCapLevel(cfg.cliBin, runEnv(daemon.socketPath,
          switches, offRoot, memoryCap = arms[armOff]), scratch)
        checkpoint "probe output: " & probed.output
        check probed.level == mclNone
        # The real ON arm, reported for the record: it shows the full cap
        # only once the launching client resolves the variable.
        let real = probeMemoryCapLevel(cfg.cliBin, runEnv(daemon.socketPath,
          switches, root, memoryCap = arms[armOn]), scratch)
        echo "  the ON arm through the real CLI shows '" & $real.level & "'"

    test "the default path through the real CLI and daemon caps in kill mode":
      var problem = ""
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      elif enforcementMemoryCapSetting(problem).isSome:
        echo "SKIPPED: " & hostConfigPath & " names a memory-cap mode"
        skip()
      else:
        let scratch = createTempDir("rqgmd", "")
        defer: removeDir(scratch)
        var cfg = parseGateArgs(["--case=run-64",
          "--switch=memory-cap:default"])
        cfg.daemonBin = daemonPath()
        cfg.cliBin = cliPath()
        let switches = armSwitchText(cfg, armOn)
        let daemon = gate.startDaemon(cfg, scratch, armOn, switches)
        defer: stopDaemon(daemon)
        let arms = memoryCapArms("memory-cap:default")
        let onRoot = freshRoot()
        # What a launch decides for the units above this root: kill where
        # they are safe, advisory where not (and then the gate refuses).
        # Asked as a launch asks, so this records the real verdict on the
        # nearest unit's cgroup, as the probe's own launch would.
        let unsafe = memoryCapUnitUnsafeAtLaunch(onRoot)
        echo "  units above the root: " &
          (if unsafe.len == 0: "safe, kill branch checked"
            else: "unsafe (" & unsafe & "), advisory branch checked")
        let probed = probeMemoryCapLevel(cfg.cliBin, runEnv(daemon.socketPath,
          switches, onRoot, memoryCap = arms[armOn]), scratch,
          armCapBytes(arms[armOn]))
        checkpoint "probe output: " & probed.output
        if unsafe.len == 0:
          check probed.level == mclLimits
          check memoryCapConfigProblem(arms, [mclNone, probed.level]) == ""
        else:
          check probed.level == mclLeaf
          check "advisory mode" in memoryCapConfigProblem(arms,
            [mclNone, probed.level])

    test "the test root is left empty":
      if root.len > 0:
        check removeTestRoot(root) == ""
      for armRoot in armRoots:
        check removeTestRoot(armRoot) == ""

when not defined(linux):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_overhead_gate_memory_cap", "Linux",
    "the memory-cap switch's arms differ by a Linux cgroup v2 cap")
