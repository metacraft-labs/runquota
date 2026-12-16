## The measurement overhead gate detects an overhead it must detect, passes
## one it must pass, and never passes when it ran out of rounds.
##
## WHAT IS UNDER TEST is the gate's decision procedure as the real gate runs
## it -- `runGate` from `benchmarks/lib/runquota_overhead_gate.nim`, with its
## warm-up pair, its interleaving, its stopping rule and its verdict, and
## `decide` from its `statistics` module -- not a copy of either. Only the
## source of the per-run costs differs between the cases below.
##
## TWO COST SOURCES, AND WHY.
##
## * A SEEDED COST MODEL drives the decision cases (pass, fail, out of
##   rounds). It is a `GateCase` like the gate's own: its `run` returns a
##   `RunCost` per arm and round, and `runGate` cannot tell it from a
##   process. The work of a run is the gate's own synthetic workload
##   (`syntheticIterations`: the base, the injected overhead in the ON arm,
##   the periodic disturbance), turned into seconds at a fixed rate and
##   multiplied by seeded log-normal noise: a level shared by both arms of a
##   round (a slow round is slow for both, which the gate's ratio removes),
##   per-run CPU noise, and extra per-run wall noise on top of it. Per-round
##   log-ratio spreads come out at about 1.4% for CPU and 2% for wall, the
##   spread one-second real children showed on a quiet host, so the gate
##   needs dozens of rounds to reach its precision, as it does for real.
##
##   This is the one mock-like part of the test, and it is here because the
##   real thing cannot answer the question deterministically on the hosts
##   this suite runs on. A real child's WALL time on a shared host under
##   foreign load is decided by the scheduler, not by the child: measured
##   with 32 busy loops on a 32-CPU host, one-second children gave a per-round
##   wall log-ratio spread of about 13% (CPU time: about 1.6%). Reaching
##   +-0.5% at that spread takes thousands of rounds, so a real
##   no-overhead run ends inconclusive however correct the gate is -- which
##   is the gate's honest answer about that host, and says nothing about its
##   decision logic. What these cases must show is the decision logic, so
##   they feed it costs whose distribution is known.
##
## * REAL CHILD PROCESSES drive one case, so the real measurement path is
##   still exercised end to end: the gate's own `synthetic` case, children
##   spawned and timed through the same `wait4` rusage path as the
##   Reprobuild case, with a 2% overhead injected. The gate must reach a
##   FAIL verdict. It can do so on CPU time alone, which stays precise under
##   foreign load (see the spreads above), so this case does not depend on
##   the host being quiet; a host so loaded that even CPU time
##   cannot establish the overhead within the time limit ends inconclusive,
##   and that is the scheduler's verdict on the host, not the gate's.
##
##   So the case judges the run by the noise the run itself met
##   (`judgeRealRun`): a FAIL passes; a PASS is always a red; an
##   INCONCLUSIVE run SKIPS, printing its figures, only when its own CPU
##   interval at the end is still wider than the +-0.7% that resolves 2%
##   (`requiredHalfWidth`), and is a red when the run reached that precision
##   and still did not find the overhead. It once decided instead from a
##   ten-round no-overhead probe before the run, and that forecast did not
##   hold: on a 24-CPU host at load 17-25 a probe measured a 2.05% CPU
##   spread and the run that followed met 13.6%, ended inconclusive and
##   failed the test. A scripted host that turns noisy after the probe's
##   rounds pins this ("a host that turns noisy after the probe is a skip,
##   not a red"). The gate's own bar (`decide`) is the same in every case.
##   Real processes are not used for the no-overhead pass, for the reason
##   given above.
##
## THE INJECTED OVERHEAD. In the ON arm each run does 2% more work. That is
## twice the 1% budget, so the gate must FAIL it.
##
## THE DISTURBANCE. A burst of foreign load lands on whatever happens to be
## running. Both cost sources model one burst every 25 rounds, a 6% slowdown
## of the round's FIRST run, starting with round 0, whose first run is the
## OFF arm. That makes the very first pair show the ON arm about 4% FASTER
## than OFF despite the injected 2%. A gate that compared single runs would
## therefore pass the injected overhead. The interleaved, repeated gate is
## not fooled: the period is odd, so the disturbed arm alternates and the
## bursts cancel in the mean.
##
## FALSIFYING MUTATION: make `decide` (`runquota_overhead_gate/statistics`)
## judge the first round alone -- pass if that pair's on/off ratio is within
## the budget for wall and CPU -- and "a 2% injected overhead fails the
## gate" fails here, for every seed and for the real processes.
##
## SEEDS, NOT ONE LUCKY DRAW. Each decision case runs the gate over many
## seeds and asserts on all of them, so it states a property of the gate
## under this noise rather than of one sequence. The pass case cannot demand
## a pass for every seed, and must not: with no true overhead, the gate stops
## at a half-width of 0.5% and passes only when the upper bound is within
## 1%, so it fails a truly free measurement whenever the mean lands more
## than 1.96 standard errors high -- about 2.5% of runs per metric, by
## design (`statistics.nim`, "LOOKING AFTER EVERY ROUND"). The case
## therefore asserts that every seed reaches a decision, that at least 90%
## of them pass, and that every pass meets the precision and the budget.
## The model is deterministic, so the count is fixed; the threshold states
## what the design promises, with room for the expected few.
##
## TIME. The seeded and scripted cases take seconds. The real-process case
## stops as soon as its CPU lower bound clears 1%, about 15-30 rounds of
## two one-second children, so a minute or two; on a host too noisy for
## that it runs to its four-minute limit and skips.

when defined(posix):
  import std/[json, math, os, random, strutils, tempfiles, unittest]

  import ../../benchmarks/lib/runquota_overhead_gate
  import ../../benchmarks/lib/runquota_overhead_gate/process_cost
  import ../../benchmarks/lib/runquota_overhead_gate/statistics

  # This binary is also the synthetic case's child.
  if serveSyntheticChild(commandLineParams()):
    quit 0

  const
    burnIterations = 800_000_000
      ## About one second of CPU per real child.
    seeds = 1 .. 60
    secondsPerIteration = 1.25e-9
      ## The seeded model's rate: about one second per run, like the real
      ## children. Only ratios matter to the gate; this keeps the figures in
      ## its report plausible.
    roundLevelSigma = 0.05
      ## A round's common level, shared by both arms: the gate's ratio must
      ## remove it, and does.
    requiredHalfWidth = 0.007
      ## The CPU precision at which a run resolves a 2% overhead: detecting
      ## 2% against a 1% budget needs the CPU interval's lower bound above
      ## 1%, i.e. a half-width under 1% around a mean near 2%; 0.7% leaves
      ## room for the mean landing a little low. A real-child run that ends
      ## inconclusive with its CPU interval narrower than this resolved 2%
      ## and did not find it, which is a red; one wider than this met more
      ## noise than its time limit could average away, which is a skip.
    runSigma = 0.01
      ## Per-run CPU noise; wall carries it plus as much again of its own.

  proc syntheticConfig(injectPercent: float; maxRounds: int;
                       maxMinutes = 3.0): GateConfig =
    result = parseGateArgs(["--case=synthetic",
      "--burn-iterations=" & $burnIterations,
      "--inject-percent=" & $injectPercent,
      "--disturbance-percent=6", "--disturbance-every=25",
      "--max-rounds=" & $maxRounds, "--max-minutes=" & $maxMinutes])
    result.syntheticChild = getAppFilename()

  proc seededCase(cfg: GateConfig; seed: int64): GateCase =
    ## The seeded cost model (header). The work comes from the gate's own
    ## `syntheticIterations`, so the injection and the disturbance are the
    ## real case's; only the conversion to seconds is modelled.
    var rng = initRand(seed)
    var levelRound = int.low
    var level = 0.0
    result.name = "synthetic-seeded"
    result.run = proc (arm: Arm; round: int): RunCost =
      if round != levelRound:
        levelRound = round
        level = rng.gauss(0, roundLevelSigma)
      let work = float(cfg.syntheticIterations(round, arm)) *
        secondsPerIteration
      let cpuNoise = rng.gauss(0, runSigma)
      let wallNoise = cpuNoise + rng.gauss(0, runSigma)
      result.cpuSeconds = work * exp(level + cpuNoise)
      result.wallSeconds = work * exp(level + wallNoise)
    result.stop = proc () = discard
    result.details = newJNull()

  proc runSeeded(cfg: GateConfig; seed: int64): GateResult =
    let gateCase = seededCase(cfg, seed)
    defer: gateCase.stop()
    runGate(cfg, gateCase, progress = false)

  proc runReal(cfg: GateConfig): GateResult =
    ## The gate over real children of this binary (the `synthetic` case).
    let scratch = createTempDir("rqgate-test", "")
    defer: removeDir(scratch)
    let gateCase = makeCase(cfg, scratch)
    defer: gateCase.stop()
    result = runGate(cfg, gateCase, progress = false)

  proc describe(outcome: GateResult): string =
    $outcome.decision.verdict & ": " & outcome.decision.reason & " after " &
      $outcome.rounds.len & " rounds"

  type
    RealJudgement = enum
      ## What the real-child case makes of one gate run (header, "REAL CHILD
      ## PROCESSES").
      realDetected = "detected"
        ## FAIL: the gate found the injected overhead. The case passes.
      realUnresolved = "unresolved"
        ## INCONCLUSIVE, and the run's own CPU interval never got narrow
        ## enough to resolve 2%: the host's noise, reported as a skip.
      realMissed = "missed"
        ## Anything else: PASS, INCONCLUSIVE at a precision that does
        ## resolve 2%, or costs that are not costs. The case fails.

    GateRunner = proc (cfg: GateConfig): GateResult
      ## Runs the gate over one cost source with `cfg`. The real case passes
      ## real children; the reproduction below passes a scripted host.

  proc judgeRealRun(cfg: GateConfig; outcome: GateResult;
                    bar = requiredHalfWidth): tuple[judgement: RealJudgement;
                                                    why: string] =
    ## The real-child case's judgement of one gate run with a 2% injected
    ## overhead (header, "REAL CHILD PROCESSES"). It rests on the noise the
    ## run itself met, never on a forecast: only a run whose own CPU
    ## interval is still wider than `bar` at its end may be excused, and
    ## then as a skip. The gate's own bar (`decide`) is not touched.
    let cpu = outcome.decision.estimates[metricCpu]
    let figures = describe(outcome) & "; cpu overhead " &
      formatFloat(cpu.overhead * 100, ffDecimal, 2) & "% [" &
      formatFloat(cpu.lower * 100, ffDecimal, 2) & "%, " &
      formatFloat(cpu.upper * 100, ffDecimal, 2) & "%], +-" &
      formatFloat(cpu.halfWidth * 100, ffDecimal, 2) & "% against the +-" &
      formatFloat(bar * 100, ffDecimal, 2) & "% that resolves 2%"
    for r in outcome.rounds:
      # Costs that are not costs are a broken measurement path, which no
      # amount of host noise excuses.
      if not (r.offWall > 0 and r.onWall > 0 and r.offCpu > 0 and
              r.onCpu > 0):
        return (realMissed, "a round measured a cost that is not " &
          "positive: " & figures)
    case outcome.decision.verdict
    of verdictFail:
      if outcome.rounds.len >= cfg.policy.minRounds:
        (realDetected, figures)
      else:
        (realMissed, "failed before the minimum rounds: " & figures)
    of verdictInconclusive:
      # Two rounds at least, so there is an interval to judge: a run that
      # measured less than that in its time limit did not meet noise, it
      # did not run.
      if outcome.rounds.len >= 2 and cpu.halfWidth > bar:
        (realUnresolved, figures)
      else:
        (realMissed, "the run resolved 2% and still did not find it: " &
          figures)
    of verdictPass:
      (realMissed, "the gate passed a 2% overhead: " & figures)
    of verdictContinue:
      (realMissed, "the gate stopped without a verdict: " & figures)

  proc realChildCase(cfg: GateConfig; run: GateRunner):
      tuple[judgement: RealJudgement; why: string] =
    ## The real-child case's procedure: run the gate once, with the 2%
    ## injected overhead, and judge that run. There is no probe: a short
    ## measurement before the run does not predict the noise the run will
    ## meet on a shared host (the run's own spread was measured at 13.6%
    ## right after a probe saw 2.05%), so a pass/skip decision taken from
    ## one would turn the host's noise into a red.
    judgeRealRun(cfg, run(cfg))

  proc driftingHost(seed: int64; quietRuns: int; noisySigma: float):
      GateRunner =
    ## A scripted host whose CPU-time noise is quiet for its first
    ## `quietRuns` runs, across every gate run started on it, and
    ## `noisySigma` per run after that -- the host of the issue, whose probe
    ## saw a 2% spread and whose run met 13.6%. Each arm's work is the gate's
    ## own `syntheticIterations`, so the injected overhead is the real case's.
    var rng = initRand(seed)
    var runs = 0
    result = proc (cfg: GateConfig): GateResult =
      var gateCase: GateCase
      gateCase.name = "synthetic-drifting"
      gateCase.run = proc (arm: Arm; round: int): RunCost =
        let sigma = if runs < quietRuns: runSigma else: noisySigma
        inc runs
        let work = float(cfg.syntheticIterations(round, arm)) *
          secondsPerIteration
        let noise = rng.gauss(0, sigma)
        result.cpuSeconds = work * exp(noise)
        result.wallSeconds = work * exp(noise + rng.gauss(0, sigma))
      gateCase.stop = proc () = discard
      gateCase.details = newJNull()
      runGate(cfg, gateCase, progress = false)

  suite "measurement overhead gate":
    test "--cli-off compares two launcher builds on run-64 alone":
      # The arms then differ only by the OFF arm's CLI: both take the
      # baseline measurements (not the measurement under test), and a switch
      # or another case is refused. Mutation: armMeasurementSet ignoring
      # --cli-off (the ON arm would add every measurement).
      let cfg = parseGateArgs(["--case=run-64", "--cli=/new/runquota",
        "--cli-off=/old/runquota"])
      check cfg.cliOffBin == "/old/runquota"
      check armMeasurementSet(cfg, armOff) == armMeasurementSet(cfg, armOn)
      check armMeasurementSet(cfg, armOn) == cfg.baseline
      check "/old/runquota" in run64Script(cfg.cliOffBin)
      for bad in [@["--case=run-64", "--cli-off=/x", "--switch=cgroups"],
                  @["--case=synthetic", "--cli-off=/x"]]:
        expect ValueError:
          discard parseGateArgs(bad)

    test "the first round alone would hide the injected overhead":
      # The premise of the falsifying mutation, checked rather than assumed:
      # in round 0 the OFF arm runs first and is disturbed, so the ON arm
      # does less work than OFF despite the injection.
      let cfg = syntheticConfig(2, 500)
      check firstArm(0) == armOff
      check cfg.disturbed(0, armOff)
      check not cfg.disturbed(0, armOn)
      let off0 = cfg.syntheticIterations(0, armOff)
      let on0 = cfg.syntheticIterations(0, armOn)
      check float(on0) / float(off0) < 0.97
      # The disturbed arm alternates, so bursts cancel over the run.
      check cfg.disturbed(25, armOn)
      check not cfg.disturbed(25, armOff)
      # And in the seeded model the noise does not undo that: round 0's
      # measured ratio is within the budget for both metrics, for every
      # seed, so judging it alone would pass every one of them.
      for seed in seeds:
        let outcome = runSeeded(cfg, seed)
        let r = outcome.rounds[0]
        check r.onWall / r.offWall <= 1 + cfg.policy.budget
        check r.onCpu / r.offCpu <= 1 + cfg.policy.budget

    test "a 2% injected overhead fails the gate, for every seed":
      let cfg = syntheticConfig(2, 500)
      for seed in seeds:
        let outcome = runSeeded(cfg, seed)
        checkpoint "seed " & $seed & ": " & describe(outcome)
        check outcome.decision.verdict == verdictFail
        check outcome.rounds.len >= cfg.policy.minRounds

    test "no injected overhead passes the gate":
      let cfg = syntheticConfig(0, 500)
      var passes = 0
      for seed in seeds:
        let outcome = runSeeded(cfg, seed)
        checkpoint "seed " & $seed & ": " & describe(outcome)
        # Never undecided: the noise allows the precision well within the
        # round limit.
        check outcome.decision.verdict in {verdictPass, verdictFail}
        if outcome.decision.verdict == verdictPass:
          inc passes
          # The precision, not the minimum, ended the run.
          check outcome.rounds.len > cfg.policy.minRounds
          for metric in GateMetric:
            check outcome.decision.estimates[metric].halfWidth <= 0.005
            check outcome.decision.estimates[metric].upper <= 0.01
      echo "    ", passes, " of ", seeds.len, " seeds passed"
      check passes * 10 >= seeds.len * 9

    test "running out of rounds is inconclusive, never a pass":
      let cfg = syntheticConfig(0, 10)
      for seed in seeds:
        let outcome = runSeeded(cfg, seed)
        checkpoint "seed " & $seed & ": " & describe(outcome)
        check outcome.rounds.len == 10
        check outcome.decision.verdict == verdictInconclusive
        check exitStatusFor(outcome.decision.verdict) == exitInconclusive
        # The reason names both intervals, and that either lower bound can
        # fail the run: naming only the widest read as if wall time had to
        # resolve before CPU time could fail it.
        let reason = outcome.decision.reason
        check "wall " in reason and "cpu " in reason
        check "either lower bound" in reason

    test "a host that turns noisy after the probe is a skip, not a red":
      # The issue's host: quiet while the probe measured it (CPU spread
      # about 1.4%), 13.6% while the run did, and out of time after 73
      # rounds. A 2% overhead cannot be resolved at that noise, so the case
      # must skip, whatever the gate's verdict; it may never come out red.
      let cfg = syntheticConfig(2, 73)
      var unresolved = 0
      for seed in seeds:
        # Quiet for 22 runs: the warm-up pair and the ten rounds the case
        # once spent on a probe, so a probe would have seen a quiet host.
        let host = driftingHost(seed, quietRuns = 22,
          noisySigma = 0.136 / sqrt(2.0))
        let (judgement, why) = realChildCase(cfg, host)
        checkpoint "seed " & $seed & ": " & $judgement & ": " & why
        check judgement in {realDetected, realUnresolved}
        if judgement == realUnresolved:
          inc unresolved
      echo "    ", unresolved, " of ", seeds.len, " seeds unresolved"
      # Not vacuous: the noise really does leave most runs unresolved.
      check unresolved * 2 >= seeds.len

    test "the real-child judgement: detected, unresolved or missed":
      # The judgement the real-child case rests on, pinned on rounds whose
      # verdicts `decide` itself reaches. Mutation: judging every
      # inconclusive run unresolved (the case would then skip a run that
      # resolved 2% and missed it), or every run that is not a FAIL missed
      # (the issue's red on a noisy host).
      let cfg = syntheticConfig(2, 20)
      proc outcomeOf(cpuMean, cpuStep, wallMean, wallStep: float;
                     n = 20): GateResult =
        for i in 0 ..< n:
          let sign = if i mod 2 == 0: 1.0 else: -1.0
          result.rounds.add RoundSample(
            offWall: 1, onWall: exp(wallMean + sign * wallStep),
            offCpu: 1, onCpu: exp(cpuMean + sign * cpuStep))
        result.decision = decide(result.rounds, cfg.policy,
          exhausted = true)
      # FAIL on CPU alone, with wall unresolved: detected.
      let detected = outcomeOf(0.02, 0.002, 0.02, 0.10)
      check detected.decision.verdict == verdictFail
      check judgeRealRun(cfg, detected).judgement == realDetected
      # PASS: a 2% overhead passed is always a red.
      let passed = outcomeOf(0.0, 0.001, 0.0, 0.001)
      check passed.decision.verdict == verdictPass
      check judgeRealRun(cfg, passed).judgement == realMissed
      # INCONCLUSIVE with the run's own CPU interval at about +-5%: the
      # host's noise, a skip.
      let noisy = outcomeOf(0.02, 0.10, 0.02, 0.10)
      check noisy.decision.verdict == verdictInconclusive
      check noisy.decision.estimates[metricCpu].halfWidth > requiredHalfWidth
      check judgeRealRun(cfg, noisy).judgement == realUnresolved
      # INCONCLUSIVE with CPU at about +-0.2% around 0.5%: the run could
      # resolve 2% and did not find it. A red, whatever wall did.
      let blind = outcomeOf(0.005, 0.002, 0.02, 0.10)
      check blind.decision.verdict == verdictInconclusive
      check blind.decision.estimates[metricCpu].halfWidth < requiredHalfWidth
      check judgeRealRun(cfg, blind).judgement == realMissed
      # One round in the whole time limit is not noise met; it is a case
      # that did not run.
      let stalled = outcomeOf(0.02, 0.10, 0.02, 0.10, n = 1)
      check stalled.decision.verdict == verdictInconclusive
      check judgeRealRun(cfg, stalled).judgement == realMissed
      # A cost that is not positive is a broken path, never excused.
      var broken = outcomeOf(0.02, 0.10, 0.02, 0.10)
      broken.rounds[3].onCpu = 0
      check judgeRealRun(cfg, broken).judgement == realMissed

    test "real child processes: a 2% injected overhead fails the gate":
      # Header, "REAL CHILD PROCESSES": FAIL passes, PASS fails, and an
      # inconclusive run is a skip only when its own CPU interval shows the
      # host could not resolve 2% in the time limit.
      let cfg = syntheticConfig(2, 500, maxMinutes = 4)
      let (judgement, why) = realChildCase(cfg, runReal)
      echo "    ", judgement, ": ", why
      case judgement
      of realDetected:
        discard
      of realUnresolved:
        echo "    SKIPPED: the host was too noisy during the run to ",
          "establish a 2% overhead within ", cfg.maxSeconds, " s (", why,
          "); the seeded cases above still judge the decision logic"
        skip()
      of realMissed:
        checkpoint why
        fail()

when not defined(posix):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_overhead_gate_detects_overhead", "POSIX",
    "its real-process case times children through the POSIX wait4 rusage path")
