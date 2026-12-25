## The overhead gate with `memory-need` under test: both arms' trees are
## placed in cgroups, and the gate refuses to start unless the ON arm's
## daemon recorded a need and the OFF arm's none.
##
## WHY. The launcher reads the need from the tree's own cgroup leaf. A gate
## that places no tree has nothing to read in either arm, both do the same
## work, and the measurement passes at no cost.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * The rule (`memoryNeedConfigProblem`), over every combination of what the
##   arms recorded. Mutation: an ON arm without a need is accepted.
## * What counts as a recorded need (`memoryNeedRecord`): a row without the
##   field, with null, with a lower bound, or below what the probe holds does
##   not. Mutation: a row counted for being there.
## * The arms (`memoryNeedArms`): a cgroup root for each, no two the same;
##   none when no arm takes the measurement. And `--measure=all` either takes
##   it or says that it does not: it leaves it out while the store does not
##   keep the need, where no tree can be placed, and on `reprobuild-64`, whose
##   engine does not send it. Mutations: leaving it out without a word; not
##   asking for the memory controller; taking it on `reprobuild-64`, where the
##   default run would then refuse itself.
## * The arguments: `memory-need` without `capture` in both arms cannot be
##   checked, beside `--switch` the arms are placed differently, and in the
##   baseline as well as under test the arms are the same: usage errors.
## * THE WIRING, through real daemons, launchers and cgroups: `runGate` calls
##   the check before its first round, both arms' probe runs in a leaf of its
##   own, and a daemon that records no need is refused. Mutations: `runGate`
##   not calling `prepare`; an arm not placed. And `MemoryNeedStored` says
##   what the daemon's rows show.
##
## NO MOCKS: the shipped CLI and daemon (`daemon_binary`), the gate's own
## cgroup roots. Linux only: the need is read from a cgroup.

when defined(linux):
  import std/[json, os, strutils, tempfiles, unittest]

  import runquota_core/measurement
  import runquota_process
  import cgroup_test_root
  import daemon_binary

  import ../../benchmarks/lib/runquota_overhead_gate as gate
  from ../../benchmarks/lib/runquota_overhead_gate/process_cost import RunCost

  proc needArms(captureOff = true): MemoryNeedArms =
    MemoryNeedArms(active: true, wanted: [false, true],
      captures: [captureOff, true])

  proc rows(rows, known, covered: int): MemoryNeedRecord =
    MemoryNeedRecord(rows: rows, known: known, covered: covered)

  var noRoot = ""
  let testRoot = delegatedMemoryTestRoot(noRoot)

  proc needConfig(args: varargs[string]): GateConfig =
    ## Beside the root a test would get: the gate itself takes none inside a
    ## limited cgroup, and a test usually runs in one.
    result = parseGateArgs(@["--case=run-64"] & @args)
    if testRoot.len > 0:
      result.cgroupParent = testRoot.parentDir

  const needOn = ["--measure=memory-need", "--baseline=capture",
    "--min-rounds=2", "--max-rounds=2"]

  suite "the overhead gate and the memory a tree needs":
    test "only an ON arm that recorded a need and an OFF arm that did not":
      let good = rows(1, 1, 1)
      let empty = rows(1, 0, 0)
      check memoryNeedConfigProblem(needArms(), [empty, good], 1) == ""
      # The vacuous gate: nothing was read in either arm.
      check "ON arm recorded no need" in
        memoryNeedConfigProblem(needArms(), [empty, empty], 1)
      # Read, but only a lower bound.
      check "ON arm recorded no need" in
        memoryNeedConfigProblem(needArms(), [empty, rows(1, 1, 0)], 1)
      check "OFF arm recorded a need" in
        memoryNeedConfigProblem(needArms(), [good, good], 1)
      check "OFF arm's daemon recorded no run" in
        memoryNeedConfigProblem(needArms(), [rows(0, 0, 0), good], 1)
      check "ON arm's daemon recorded no run" in
        memoryNeedConfigProblem(needArms(), [empty, rows(0, 0, 0)], 1)
      # Every action of a build, not one of them.
      check "63 of 64" in memoryNeedConfigProblem(needArms(),
        [rows(64, 0, 0), rows(64, 63, 63)], 64)
      # Under `all` the OFF arm keeps no rows, and is not asked for any.
      check memoryNeedConfigProblem(needArms(captureOff = false),
        [rows(0, 0, 0), good], 1) == ""

    test "what counts as a recorded need":
      const mib64 = MemoryNeedProbeBytes
      proc row(extra: string; key = "k"): string =
        "{\"command_stats_id\":\"" & key & "\",\"peak_rss_bytes\":5" & extra & "}\n"
      let need = ",\"need_bytes\":" & $mib64
      check memoryNeedRecord(row(""), mib64) == rows(1, 0, 0)
      check memoryNeedRecord(row(",\"need_bytes\":null"), mib64) ==
        rows(1, 0, 0)
      check memoryNeedRecord(row(need), mib64) == rows(1, 1, 0)
      check memoryNeedRecord(row(need & ",\"need_covers_run\":0"), mib64) ==
        rows(1, 1, 0)
      check memoryNeedRecord(row(need & ",\"need_covers_run\":1"), mib64) ==
        rows(1, 1, 1)
      check memoryNeedRecord(row(need & ",\"need_covers_run\":true"),
        mib64) == rows(1, 1, 1)
      check memoryNeedRecord(row(need & ",\"need_covers_run\":1"),
        mib64 + 1) == rows(1, 1, 0)
      check memoryNeedRecord("status: ok\n{broken\n" & row("") &
        row("", "other"), mib64, "k") == rows(1, 0, 0)
      # Without a key: every launch but the probe's.
      check memoryNeedRecord(row("") & row("", MemoryNeedProbeStatsKey),
        mib64) == rows(1, 0, 0)

    test "without capture or beside a switch: a usage error":
      expect ValueError:
        discard parseGateArgs(["--case=run-64", "--measure=memory-need"])
      expect ValueError:
        discard parseGateArgs(["--case=run-64",
          "--baseline=memory-need,capture", "--switch=memory-cap"])
      expect ValueError:
        discard parseGateArgs(["--case=fleet-ship",
          "--baseline=memory-need"])
      expect ValueError:
        discard parseGateArgs(["--case=run-64", "--measure=memory-need",
          "--baseline=capture,memory-need"])
      # `all` over a baseline that has all it would add.
      var names: seq[string]
      for m in armMeasurementSet(parseGateArgs(["--case=run-64"]), armOn):
        names.add($m)
      expect ValueError:
        discard parseGateArgs(["--case=run-64",
          "--baseline=" & names.join(",")])
      # One less is accepted. Not the first: that is `capture`, which
      # `memory-need` depends on, and `all` has it where a tree can be placed.
      discard parseGateArgs(["--case=run-64",
        "--baseline=" & names[0 .. ^2].join(",")])
      discard parseGateArgs(["--case=run-64", "--measure=memory-need",
        "--baseline=capture"])

    test "each arm has a root of its own, and `all` never drops it silently":
      let all = needConfig()
      let reason = memoryNeedUnavailable(all)
      check (testRoot.len > 0) == (reason.len == 0)
      check not memoryNeedArms(needConfig("--measure=profiles")).active
      check memoryNeedLeftOut(all, stored = true) == reason
      check memoryNeedLeftOut(all, stored = false).len > 0
      check (measureMemoryNeed in armMeasurementSet(all, armOn)) ==
        (memoryNeedLeftOut(all).len == 0)
      # Where no tree can be placed: refused by name, and left out of `all`
      # with a record in the report.
      var nowhere = needConfig()
      nowhere.cgroupParent = "/nonexistent-cgroup"
      check memoryNeedLeftOut(nowhere, stored = true).len > 0
      check measureMemoryNeed notin armMeasurementSet(nowhere, armOn)
      check measureProfiles in armMeasurementSet(nowhere, armOn)
      check not memoryNeedArms(nowhere).active
      var named: seq[string]
      for record in capabilityRecords(nowhere):
        # Which of the two reasons: that no tree can be placed.
        check record["reason"].getStr == memoryNeedLeftOut(nowhere)
        named.add(record["measurement"].getStr & " " &
          record["status"].getStr)
      check named == @["memory-need unavailable"]
      # Reprobuild's engine sends no need, also where a tree can be placed.
      var built = parseGateArgs(["--case=reprobuild-64"])
      built.cgroupParent = all.cgroupParent
      check "engine does not send it" in memoryNeedLeftOut(built)
      check measureMemoryNeed notin armMeasurementSet(built, armOn)
      check not memoryNeedArms(built).active
      check capabilityRecords(built).len == 1
      # A parent that does not hand the memory controller to its children:
      # their directories would have no memory files. Only the file's text
      # is read, so an ordinary directory shows both answers.
      let parent = createTempDir("rqgneedc", "")
      defer: removeDir(parent)
      var bare = needConfig()
      bare.cgroupParent = parent
      writeFile(parent / "cgroup.subtree_control", "cpu\n")
      check "no memory controller" in memoryNeedUnavailable(bare)
      writeFile(parent / "cgroup.subtree_control", "cpu memory\n")
      # What is left is only a kernel whose memory.stat has no known bound.
      var lag = 0'u64
      var unbounded = ""
      discard hostMemoryStatLag(lag, unbounded)
      check memoryNeedUnavailable(bare) == unbounded
      var asked = needConfig(needOn)
      asked.cgroupParent = nowhere.cgroupParent
      expect CaseUnavailable:
        discard memoryNeedArms(asked)
      if reason.len == 0:
        let arms = memoryNeedArms(needConfig(needOn))
        check arms.active
        check arms.wanted == [false, true]
        check arms.captures == [true, true]
        check arms.roots[armOff].len > 0 and arms.roots[armOn].len > 0
        check arms.roots[armOff] != arms.roots[armOn]

    test "through real daemons the gate starts only when a need is recorded":
      if testRoot.len == 0:
        echo "SKIPPED: " & noRoot
        skip()
      else:
        let scratch = createTempDir("rqgneed", "")
        defer: removeDir(scratch)
        var cfg = needConfig(needOn)
        cfg.daemonBin = daemonPath()
        cfg.cliBin = cliPath()
        var gateCase = makeCase(cfg, scratch)
        defer: gateCase.stop()
        # Whether a round ran is what tells a refusal from a late error.
        var rounds = 0
        let run = gateCase.run
        gateCase.run = proc (arm: Arm; round: int): RunCost =
          inc rounds
          run(arm, round)
        var refusal = ""
        try:
          discard runGate(cfg, gateCase, progress = false)
        except CaseUnavailable as err:
          refusal = err.msg
        checkpoint refusal
        let recorded = [
          memoryNeedRecord(readFile(scratch / "memory-need-rows-off.log"),
            MemoryNeedProbeBytes, MemoryNeedProbeStatsKey),
          memoryNeedRecord(readFile(scratch / "memory-need-rows-on.log"),
            MemoryNeedProbeBytes, MemoryNeedProbeStatsKey)]
        checkpoint $recorded
        for arm in Arm:
          # Its own leaf under its own root, by the probe's word.
          let log = readFile(scratch / ("memory-need-probe-" & $arm & ".log"))
          check (memoryNeedArms(cfg).roots[arm].extractFilename & "/") in log
          check ("/" & CapLeafPrefix) in log
        # Both probes reached their daemons' stores.
        check recorded[0].rows == 1 and recorded[1].rows == 1
        check recorded[0].known == 0
        # WHICH OF THE TWO is told by the column, not by the figure: with a
        # column, an ON arm without a need is a defect.
        let stored = "\"need_bytes\"" in
          readFile(scratch / "memory-need-rows-on.log")
        check stored == MemoryNeedStored
        if stored:
          check refusal == ""
          check rounds == 6 # a warm-up pair and two rounds
          check gateCase.details{"memory_need", "on", "covering"}.getInt == 1
        else:
          # A daemon that has no place for a need yet.
          echo "  this daemon records no need: the gate refuses to start"
          check "ON arm recorded no need" in refusal
          check rounds == 0

    test "a round's launchers use their arm's root, with the controller":
      if testRoot.len == 0:
        echo "SKIPPED: " & noRoot
        skip()
      else:
        let scratch = createTempDir("rqgneedp", "")
        defer: removeDir(scratch)
        var cfg = needConfig(needOn)
        cfg.daemonBin = daemonPath()
        cfg.cliBin = cliPath()
        let gateCase = makeCase(cfg, scratch)
        defer: gateCase.stop()
        let roots = memoryNeedArms(cfg).roots
        for arm in Arm:
          check gateCase.details{"cgroup_root", $arm}.getStr == roots[arm]
          discard gateCase.run(arm, 0)
          # The launchers made the root, with the memory controller in it.
          check dirExists(roots[arm])
          check "memory" in readFile(roots[arm] / "cgroup.subtree_control")

when not defined(linux):
  import ../support/reasoned_skip
  platformUnavailable("t_overhead_gate_memory_need", "Linux",
    "a tree's need is read from its Linux cgroup")
