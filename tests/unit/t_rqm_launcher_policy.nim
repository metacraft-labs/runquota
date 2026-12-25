## The launcher's memory-cap policy, shared by every launcher
## (`runquota_exec/memory_cap_launch`), over plain values: which cap a launch
## applies, what its finish says, and how a breach is reported.
##
## WHAT IS GUARDED.
##
## * `resolveMemoryCap`, EXHAUSTIVELY over the host file's three modes, the
##   variable's forms (unset, `off`, a size, `advisory`, `kill`, garbage), a
##   grant with and without a cap, and nested or not: the table in the switch
##   section of the memory-cap design, one assertion per cell. Mutations:
##   ignoring the variable (every `off`/size/mode row goes red), treating a
##   nested launcher like an outer one, and capping a lifted run.
## * `memoryCapNotEnforced`: a cap that applies and that the platform layer
##   did not put in place is said ("memory cap not enforced: <why>", the
##   launch's reason or the platform's missing mechanism); nothing is said
##   when it was applied or nothing applied, nor for an advisory cap, which
##   asks for no enforcement. Mutations: answer "" always (the state every
##   launcher was in before this note existed); ignore the action (an
##   advisory launch then says "not enforced" on every lease).
## * `finishOutcome`: a cap kill with kill evidence is `lfCapExceeded`, an
##   outside OOM kill is `lfOomKilled`, either without evidence is not
##   stated, and a cap kill the launch did not measure is not named a cap
##   kill (the daemon would refuse it without its block).
## * `finishMemoryCap`: present only for a measured tree, with the
##   resolution's basis and the flags split as the protocol defines them.
## * `memoryCapReport`: the exact text shapes of the reporting section --
##   learned (f × the corroborated peak P, the floor tested against P, and
##   the largest successful peak from a daemon that sends no P; both
##   declaration forms, "killed"), advisory, `capReached`,
##   declared and run-size derivations, and the budget form that says "not a
##   regression" -- and no report without a breach.
## * `parseByteSize` / `formatBinaryBytes`: binary and decimal units, refusals, one
##   decimal.
## * `narrowedDefaultMemoryCapMode`, the default for one launch when the
##   host file sets no mode, one assertion per rule: off where the platform
##   default is off; off on Linux without placement; advisory for a derived
##   command id; advisory on Linux below an unsafe unit; kill otherwise.
##   Mutations: dropping the placement rule (a Linux launch without a root
##   is then kill, and says "not enforced" on every launch), dropping the
##   derived-key rule (`make help` then caps `make all` with a kill), and
##   dropping the unit rule (a kill below `OOMPolicy=stop`). And
##   `narrowsDefault`: unset and `off` take the narrowed default; a size,
##   a mode or `none` is the run's own. Mutation: narrowing a size.
##
## NO MOCKS: pure functions over values.

import std/[options, strutils, unittest]

import runquota_core
import runquota_core/byte_sizes
import runquota_exec
import runquota_process
import runquota_protocol
import runquota_cli_support/run_command
import runquota_daemon/host_config

const
  MiB = 1024'u64 * 1024'u64
  GiB = 1024'u64 * MiB

let learnedGrant = GrantMemoryCap(known: true, capBytes: 2'u64 * GiB,
  basis: mcbLearned, previousMaxBytes: 1'u64 * GiB, factorMilli: 2_000'u32,
  budgetBytes: 16'u64 * GiB, corroboratedPeakBytes: 1'u64 * GiB)
let noGrant = GrantMemoryCap(known: false)

suite "resolveMemoryCap":
  test "unset: the host file decides, with the grant's cap":
    let off = resolveMemoryCap(learnedGrant, mcmOff, "", nested = false)
    check off.error.len == 0
    check off.capBytes == 0'u64 and not off.measure and not off.applies
    check off.modeOff
    check off.basis == mcbNone
    check "off" in off.reason
    let advisory = resolveMemoryCap(learnedGrant, mcmAdvisory, "", false)
    check advisory.capBytes == 2'u64 * GiB and advisory.measure
    check advisory.action == mcaAdvisory and advisory.basis == mcbLearned
    check not advisory.modeOff
    # Kill mode: the learned cap warns, and the kill is at the budget (this
    # grant carries no kill figure: an older daemon's, so the machine's).
    let kill = resolveMemoryCap(learnedGrant, mcmKill, "", false)
    check kill.capBytes == 16'u64 * GiB and kill.measure
    check kill.warnBytes == 2'u64 * GiB
    check kill.action == mcaKill and kill.basis == mcbLearned
    check kill.reason.len == 0

  test "a grant without a cap leaves nothing to apply, and says why":
    for mode in [mcmAdvisory, mcmKill]:
      let r = resolveMemoryCap(noGrant, mode, "", false)
      check r.error.len == 0 and not r.applies
      check r.reason == "the daemon granted no memory cap"
      # No cap, but the mode is on: a placed tree is still measured.
      check not r.modeOff
    for value in ["advisory", "kill"]:
      let r = resolveMemoryCap(noGrant, mcmOff, value, false)
      check not r.applies
      check r.reason == "the daemon granted no memory cap"
    # A zero cap would kill on the first page: none instead.
    let zero = GrantMemoryCap(known: true, capBytes: 0'u64, basis: mcbBudget)
    check not resolveMemoryCap(zero, mcmKill, "", false).applies

  test "off lifts the cap, still measured where the host file has it on":
    for (mode, measured, action) in [(mcmOff, false, mcaKill),
        (mcmAdvisory, true, mcaAdvisory), (mcmKill, true, mcaKill)]:
      checkpoint($mode)
      for grant in [learnedGrant, noGrant]:
        let r = resolveMemoryCap(grant, mode, "off", false)
        check r.error.len == 0
        check r.capBytes == 0'u64
        check r.basis == mcbRunLifted
        check r.measure == measured
        check r.modeOff != measured
        check r.action == action
        check "lifted" in r.reason

  test "a size is this run's cap, in the host file's mode or kill":
    for (mode, action) in [(mcmOff, mcaKill), (mcmAdvisory, mcaAdvisory),
        (mcmKill, mcaKill)]:
      checkpoint($mode)
      for grant in [learnedGrant, noGrant]:
        let r = resolveMemoryCap(grant, mode, "3G", false)
        check r.error.len == 0
        check r.capBytes == 3'u64 * GiB
        check r.basis == mcbRunSize
        check r.measure and r.action == action
        check not r.modeOff
    check resolveMemoryCap(learnedGrant, mcmKill, " 512M ", false).capBytes ==
      512'u64 * MiB
    check resolveMemoryCap(learnedGrant, mcmKill, "1048576", false).capBytes ==
      1'u64 * MiB
    check resolveMemoryCap(learnedGrant, mcmKill, "2T", false).capBytes ==
      2'u64 * 1024'u64 * GiB

  test "advisory and kill set the mode for this run, whatever the file says":
    for mode in [mcmOff, mcmAdvisory, mcmKill]:
      checkpoint($mode)
      let advisory = resolveMemoryCap(learnedGrant, mode, "advisory", false)
      check advisory.capBytes == 2'u64 * GiB and advisory.measure
      check advisory.action == mcaAdvisory and advisory.basis == mcbLearned
      let kill = resolveMemoryCap(learnedGrant, mode, "kill", false)
      check kill.capBytes == 16'u64 * GiB and kill.action == mcaKill
      check kill.warnBytes == 2'u64 * GiB
      check kill.basis == mcbLearned

  test "none turns the cap mode off for this run, whatever the file says":
    # The cap is on by default on Linux and macOS, so a run that must have
    # no cap mechanism at all (the overhead gate's bottom arm) says so.
    # Unlike `off`, nothing is measured. Mutation: `none` lifts like `off`
    # (measured where the file has the cap on) -> `measure` is true for
    # kill and advisory.
    for mode in [mcmOff, mcmAdvisory, mcmKill]:
      checkpoint($mode)
      for grant in [learnedGrant, noGrant]:
        let r = resolveMemoryCap(grant, mode, "none", false)
        check r.error.len == 0
        check r.capBytes == 0'u64 and not r.measure and not r.applies
        check r.modeOff
        check r.basis == mcbNone
        check r.reason == "memory cap off for this run (" & MemoryCapEnvVar &
          "=none)"
        check r.reason.startsWith("memory cap off")
    check resolveMemoryCap(learnedGrant, mcmKill, " none ", false).reason ==
      "memory cap off for this run (" & MemoryCapEnvVar & "=none)"
    check "none" in resolveMemoryCap(learnedGrant, mcmKill, "NONE", false).error

  test "a size is read as every size option reads it":
    for (value, bytes) in [("2G", 2'u64 * GiB), ("2gib", 2'u64 * GiB),
        ("2GB", 2_000_000_000'u64)]:
      checkpoint(value)
      let r = resolveMemoryCap(learnedGrant, mcmKill, value, false)
      check r.error.len == 0
      check r.applies and r.capBytes == bytes

  test "anything else is refused, naming the variable":
    for value in ["on", "OFF", "Kill", "0", "-1G", "1.5G", "2 GB", "lots", "1K2"]:
      checkpoint(value)
      for mode in [mcmOff, mcmKill]:
        for nested in [false, true]:
          let r = resolveMemoryCap(learnedGrant, mode, value, nested)
          check r.error.len > 0
          check MemoryCapEnvVar in r.error
          check value in r.error
          check not r.applies

  test "a nested launcher applies no cap, whatever the file and the variable":
    for mode in [mcmOff, mcmAdvisory, mcmKill]:
      for value in ["", "off", "none", "advisory", "kill", "4G"]:
        checkpoint($mode & " " & value)
        let r = resolveMemoryCap(learnedGrant, mode, value, nested = true)
        check r.error.len == 0
        check not r.applies and r.capBytes == 0'u64
        check "parent lease" in r.reason

  test "applyMemoryCap puts the resolution on the launch":
    var spec = commandSpec(@["true"])
    spec.applyMemoryCap(resolveMemoryCap(learnedGrant, mcmAdvisory, "", false))
    check spec.memoryCapBytes == 2'u64 * GiB
    check spec.memoryCapAction == mcaAdvisory
    check spec.memoryCapMeasure
    var lifted = commandSpec(@["true"])
    lifted.applyMemoryCap(resolveMemoryCap(learnedGrant, mcmKill, "off", false))
    check lifted.memoryCapBytes == 0'u64 and lifted.memoryCapMeasure

suite "memoryCapNotEnforced":
  test "a cap the platform did not apply is said, with the reason":
    let capped = resolveMemoryCap(learnedGrant, mcmKill, "", false)
    let given = memoryCapNotEnforced(capped,
      LaunchResult(memoryCapApplied: false, memoryCapProblem: "no cgroup root"))
    check given == "memory cap not enforced: no cgroup root"
    # A reason that already names what failed is said once.
    check memoryCapNotEnforced(capped, LaunchResult(memoryCapApplied: false,
      memoryCapProblem: "memory cap not applied: memory.max: EACCES")) ==
      "memory cap not enforced: memory.max: EACCES"
    let unsaid = memoryCapNotEnforced(capped, LaunchResult())
    check unsaid.startsWith("memory cap not enforced: ")
    when defined(windows):
      check unsaid == "memory cap not enforced: this build's launcher did not apply it"
    # A lifted run that is not measured says that instead.
    let lifted = resolveMemoryCap(learnedGrant, mcmKill, "off", false)
    check memoryCapNotEnforced(lifted, LaunchResult()).startsWith(
      "memory cap not measured: ")

  test "an advisory cap is never said to be not enforced":
    # Advisory asks for no enforcement, so a launch that could not put the
    # cap in place has failed at nothing: neither the caller's choice
    # (`RUNQUOTA_MEMORY_CAP=advisory`) nor the host file's mode says so.
    let noRoot = LaunchResult(memoryCapApplied: false,
      memoryCapProblem: "no cgroup root")
    for r in [resolveMemoryCap(learnedGrant, mcmKill, "advisory", false),
              resolveMemoryCap(learnedGrant, mcmAdvisory, "", false),
              resolveMemoryCap(learnedGrant, mcmAdvisory, "1G", false),
              resolveMemoryCap(learnedGrant, mcmAdvisory, "off", false)]:
      check r.action == mcaAdvisory
      check r.applies
      check memoryCapNotEnforced(r, noRoot) == ""
      check memoryCapNotEnforced(r, LaunchResult()) == ""
    # The same grant in kill mode, chosen the same way, is still said.
    check memoryCapNotEnforced(
      resolveMemoryCap(learnedGrant, mcmAdvisory, "kill", false), noRoot) ==
      "memory cap not enforced: no cgroup root"

  test "nothing to say when it was applied, or when nothing applied":
    let capped = resolveMemoryCap(learnedGrant, mcmKill, "", false)
    check memoryCapNotEnforced(capped,
      LaunchResult(memoryCapApplied: true)) == ""
    for r in [resolveMemoryCap(learnedGrant, mcmOff, "", false),
              resolveMemoryCap(noGrant, mcmKill, "", false),
              resolveMemoryCap(learnedGrant, mcmKill, "", nested = true),
              resolveMemoryCap(learnedGrant, mcmKill, "bogus", false)]:
      check memoryCapNotEnforced(r, LaunchResult()) == ""

proc completion(exitCode = 0; signal = 0; measured = true;
                capKilled = false; outside = false; reached = false;
                exceeded = false; peak = 0'u64): ProcessCompletion =
  result = ProcessCompletion(exited: signal == 0, exitCode: exitCode,
    signaled: signal != 0, signal: signal, memoryCapBytes: 2'u64 * GiB,
    memoryCapMeasured: measured, memoryPeakBytes: peak,
    memoryPeakSource: mpsCgroup, capKilled: capKilled,
    oomKilledOutsideCap: outside, capReached: reached,
    capExceeded: exceeded or capKilled)

suite "finishOutcome and finishMemoryCap":
  test "a cap kill with evidence is cap-exceeded; from outside, an OOM kill":
    let bySignal = finishOutcome(completion(signal = 9, capKilled = true))
    check bySignal.kind == lfCapExceeded and bySignal.kill.signal == 9'u32
    let byStatus = finishOutcome(completion(exitCode = 137, capKilled = true))
    check byStatus.kind == lfCapExceeded and not byStatus.kill.bySignal
    check byStatus.kill.exitCode == 137'u32
    let outside = finishOutcome(completion(signal = 9, outside = true))
    check outside.kind == lfOomKilled and outside.kill.signal == 9'u32

  test "without kill evidence no kill is stated":
    check finishOutcome(completion(capKilled = true)).kind == lfSucceeded
    check finishOutcome(completion(outside = true)).kind == lfSucceeded

  test "a cap kill the launch did not measure is an OOM kill":
    let unmeasured = finishOutcome(completion(signal = 9, capKilled = true,
      measured = false))
    check unmeasured.kind == lfOomKilled

  test "ordinary endings are unchanged":
    check finishOutcome(completion()).kind == lfSucceeded
    check finishOutcome(completion(exitCode = 3)).kind == lfFailed
    check finishOutcome(completion(signal = 11)).kind == lfCrashed

  test "the block: present for a measured tree, flags as the protocol says":
    let resolution = resolveMemoryCap(learnedGrant, mcmAdvisory, "", false)
    let advisory = completion(measured = true, exceeded = true,
      peak = 3'u64 * GiB).finishMemoryCap(resolution)
    check advisory.present and advisory.exceededAdvisory
    check not advisory.capReached
    check advisory.basis == mcbLearned
    check advisory.treePeakBytes == 3'u64 * GiB
    check advisory.capBytes == 2'u64 * GiB
    check advisory.peakSource == mpsCgroup
    let killed = completion(signal = 9, capKilled = true,
      peak = 2'u64 * GiB).finishMemoryCap(resolution)
    check killed.present and not killed.breached # the kill is the conclusion
    # A tree reported killed for its cap whose ROOT ended cleanly first
    # (macOS: the breach read from the root's zombie, the rest of the tree
    # killed) has no kill evidence, so its finish is the root's own
    # success. The breach must then ride in the block, or the daemon takes
    # a peak above the cap for a clean measured success and learns it.
    # Mutation: flags from `capKilled` alone -> no flag, learned.
    let cleanRoot = completion(exitCode = 0, capKilled = true,
      peak = 3'u64 * GiB)
    check finishOutcome(cleanRoot).kind == lfSucceeded
    let cleanBlock = cleanRoot.finishMemoryCap(resolution)
    check cleanBlock.present and cleanBlock.exceededAdvisory
    check cleanBlock.breached
    let reached = completion(reached = true,
      peak = 2'u64 * GiB).finishMemoryCap(resolution)
    check reached.capReached and reached.breached
    check not completion(measured = false).finishMemoryCap(resolution).present
    let none = resolveMemoryCap(learnedGrant, mcmOff, "", false)
    check not completion().finishMemoryCap(none).present

suite "memoryCapReport":
  test "a learned cap exceeded and killed: the regression report":
    let killedBlock = FinishMemoryCap(present: true, capBytes: 2'u64 * GiB,
      basis: mcbLearned, treePeakBytes: 2'u64 * GiB, peakSource: mpsCgroup)
    let report = memoryCapReport("cc big.c", "cc-big", learnedGrant,
      killedBlock, killed = true)
    check report ==
      "runquota: memory cap exceeded: cc big.c (command id cc-big)\n" &
      "  cap 2.0 GiB = 2 × the corroborated peak P, 1.0 GiB (the second-largest of the last runs); the largest successful peak was 1.0 GiB (not recorded); peak 2.0 GiB; killed\n" &
      "  If this growth is expected:\n" &
      "    for one run:     RUNQUOTA_MEMORY_CAP=off   (or RUNQUOTA_MEMORY_CAP=<size>)\n" &
      "    from now on:     runquota expect-growth cc-big --to <size>\n" &
      "  Otherwise it is a memory regression: report it to the project that owns\n" &
      "  this command.\n"

  test "a learned cap names the run its peak came from":
    var grant = learnedGrant
    grant.provenanceKnown = true
    grant.previousMaxUnixMillis = 1_796_332_440_000'u64 # 2026-12-03 21:14 UTC
    grant.previousMaxSession = "build-once"
    let killedBlock = FinishMemoryCap(present: true, capBytes: 2'u64 * GiB,
      basis: mcbLearned, treePeakBytes: 2'u64 * GiB, peakSource: mpsCgroup)
    let report = memoryCapReport("cc big.c", "cc-big", grant, killedBlock,
      killed = true)
    checkpoint report
    check "the largest successful peak was 1.0 GiB (recorded 2026-12-03 21:14 UTC by session `build-once`); peak 2.0 GiB" in report

  test "advisory and capReached replace only the outcome":
    let advisory = memoryCapReport("x", "k", learnedGrant, FinishMemoryCap(
      present: true, capBytes: 2'u64 * GiB, basis: mcbLearned,
      treePeakBytes: 3'u64 * GiB, exceededAdvisory: true), killed = false)
    check "memory cap exceeded: x (command id k)" in advisory
    check "; peak 3.0 GiB; not killed (advisory)\n" in advisory
    check "runquota expect-growth k --to <size>" in advisory
    let reached = memoryCapReport("x", "k", learnedGrant, FinishMemoryCap(
      present: true, capBytes: 2'u64 * GiB, basis: mcbLearned,
      treePeakBytes: 2'u64 * GiB, capReached: true), killed = false)
    check "memory cap reached: x (command id k)" in reached
    check "; an allocation was refused at the cap\n" in reached

  test "a factor that is not whole, a declared cap and a run's size":
    var grant = learnedGrant
    grant.factorMilli = 1_500'u32
    grant.capBytes = 1536'u64 * MiB
    let fractional = memoryCapReport("x", "k", grant, FinishMemoryCap(
      present: true, capBytes: 1536'u64 * MiB, basis: mcbLearned,
      treePeakBytes: 1600'u64 * MiB), killed = true)
    check "cap 1.5 GiB = 1.5 × the corroborated peak P, 1.0 GiB" in
      fractional
    let declared = memoryCapReport("x", "k", learnedGrant, FinishMemoryCap(
      present: true, capBytes: 8'u64 * GiB, basis: mcbDeclared,
      treePeakBytes: 8'u64 * GiB), killed = true)
    check "cap 8.0 GiB = the declared growth (runquota expect-growth)" in
      declared
    let sized = memoryCapReport("x", "k", noGrant, FinishMemoryCap(
      present: true, capBytes: 512'u64 * MiB, basis: mcbRunSize,
      treePeakBytes: 512'u64 * MiB), killed = true)
    check "cap 512.0 MiB = RUNQUOTA_MEMORY_CAP for this run" in sized

  test "a budget cap: not a regression":
    let grant = GrantMemoryCap(known: true, capBytes: 6656'u64 * MiB,
      basis: mcbBudget, factorMilli: 2_000'u32, budgetBytes: 16'u64 * GiB)
    let report = memoryCapReport("make", "make-all", grant, FinishMemoryCap(
      present: true, capBytes: 6656'u64 * MiB, basis: mcbBudget,
      treePeakBytes: 6656'u64 * MiB), killed = true)
    check report ==
      "runquota: stopped at the memory free when it started: make (command id make-all)\n" &
      "  cap 6.5 GiB = the host budget 16.0 GiB minus 9.5 GiB granted to other work;\n" &
      "  no successful run of this command is recorded yet, so it had no learned\n" &
      "  cap. This is not a regression. The next run waits for more free memory.\n" &
      "  Declare its memory until it has a successful run: runquota run --expect-mem 13GiB (twice the 6.5 GiB it reached; use its real peak plus a quarter if you know it).\n"

  test "the figure a kill asks to declare is typeable and never low":
    # Mutation: rounding down, or printing the byte count.
    check expectMemFigure(1'u64) == "64MiB"
    check expectMemFigure(13'u64 * GiB) == "13GiB"
    check expectMemFigure(1300'u64 * MiB) == "1344MiB"
    check expectMemFigure(615'u64 * MiB + 1'u64) == "640MiB"

  test "a budget cap that only warned asks for no declaration":
    let grant = GrantMemoryCap(known: true, capBytes: 6656'u64 * MiB,
      basis: mcbBudget, factorMilli: 2_000'u32, budgetBytes: 16'u64 * GiB)
    let report = memoryCapReport("make", "make-all", grant, FinishMemoryCap(
      present: true, capBytes: 6656'u64 * MiB, basis: mcbBudget,
      treePeakBytes: 7000'u64 * MiB, exceededAdvisory: true), killed = false)
    checkpoint report
    check "--expect-mem" notin report

  test "a budget cap over a recorded peak does not say nothing is recorded":
    # A state-dependent lease, or one whose row is not yet armed, is capped
    # from the budget although its row holds a largest successful peak;
    # saying "no successful run is recorded" would contradict
    # `runquota expect-growth`. Mutation: the old single sentence.
    let grant = GrantMemoryCap(known: true, capBytes: 6656'u64 * MiB,
      basis: mcbBudget, factorMilli: 2_000'u32, budgetBytes: 16'u64 * GiB,
      previousMaxBytes: 25'u64 * MiB)
    let report = memoryCapReport("cargo", "engine-cargo", grant,
      FinishMemoryCap(present: true, capBytes: 6656'u64 * MiB,
        basis: mcbBudget, treePeakBytes: 6656'u64 * MiB), killed = true)
    check report ==
      "runquota: stopped at the memory free when it started: cargo (command id engine-cargo)\n" &
      "  cap 6.5 GiB = the host budget 16.0 GiB minus 9.5 GiB granted to other work;\n" &
      "  its largest successful peak, 25.0 MiB, set no cap for it (too few runs\n" &
      "  recorded, or its peak depends on state outside the command).\n" &
      "  This is not a regression. The next run waits for more free memory.\n" &
      "  Declare its memory until it has a successful run: runquota run --expect-mem 13GiB (twice the 6.5 GiB it reached; use its real peak plus a quarter if you know it).\n"

  test "a learned cap the floor raised says so, not 2 × the peak":
    # The floor is tested against P, which the cap is computed from, not
    # against M: here M is 3 GiB, so 2 × M is far above the floor, and the
    # cap is the floor because 2 × P is below it. Mutations: the old
    # derivation, "2 × ... 65.0 MiB" for a 1.0 GiB cap; the floor tested
    # against M (the report then says "2 × the corroborated peak" of a cap
    # that the floor set).
    var grant = learnedGrant
    grant.corroboratedPeakBytes = 65'u64 * MiB
    grant.previousMaxBytes = 3'u64 * GiB
    grant.capBytes = MinLearnedMemoryCapBytes
    let report = memoryCapReport("x", "k", grant, FinishMemoryCap(
      present: true, capBytes: MinLearnedMemoryCapBytes, basis: mcbLearned,
      treePeakBytes: 1100'u64 * MiB), killed = true)
    checkpoint report
    check "cap 1.0 GiB = the 1.0 GiB floor (2 × the corroborated peak P, 65.0 MiB (the second-largest of the last runs), is less); the largest successful peak was 3.0 GiB (not recorded); peak" in
      report

  test "a learned cap from a daemon that sends no P names M":
    # A daemon below `CorroboratedPeakMinor` computed its learned cap from
    # the largest successful peak, and the report says so. Mutation:
    # naming P (0 bytes) for such a grant.
    var grant = learnedGrant
    grant.corroboratedPeakBytes = 0'u64
    let report = memoryCapReport("x", "k", grant, FinishMemoryCap(
      present: true, capBytes: 2'u64 * GiB, basis: mcbLearned,
      treePeakBytes: 2'u64 * GiB), killed = true)
    checkpoint report
    check "cap 2.0 GiB = 2 × the largest successful peak, 1.0 GiB (not recorded); peak" in
      report
    check "corroborated" notin report

  test "a control character in a key or a session name never reaches it":
    const Raw = "k\nrunquota: forged\x1b[2J\xc2\x9b"
    const Shown = "k\\x0Arunquota: forged\\x1B[2J\\x9B"
    var grant = learnedGrant
    grant.provenanceKnown = true
    grant.previousMaxUnixMillis = 1_796_332_440_000'u64
    grant.previousMaxSession = Raw
    for budgetKill in [false, true]:
      let stopped = FinishMemoryCap(present: true, capBytes: grant.capBytes,
        basis: (if budgetKill: mcbBudget else: mcbLearned),
        treePeakBytes: 2'u64 * grant.capBytes, peakSource: mpsCgroup,
        capReached: true)
      let report = memoryCapReport("cc big.c", Raw, grant, stopped,
        killed = true)
      let plain = memoryCapReport("cc big.c", "key", grant, stopped,
        killed = true)
      checkpoint report
      check "(command id " & Shown & ")" in report
      check "by session `" & Shown & "`" in report
      check budgetKill or "expect-growth " & Shown & " --to" in report
      # No line of the report is the key's or the name's.
      check report.count('\n') == plain.count('\n')
      for c in report:
        check c == '\n' or (c >= ' ' and c != '\x7F')

  test "no breach, no report":
    check memoryCapReport("x", "k", learnedGrant, FinishMemoryCap(
      present: true, capBytes: 2'u64 * GiB, basis: mcbLearned,
      treePeakBytes: 1'u64 * GiB), killed = false) == ""
    check memoryCapReport("x", "k", learnedGrant,
      FinishMemoryCap(present: false), killed = false) == ""

suite "warn first, kill at the budget":
  # The operator's decision of 2026-12-07: a learned or declared cap is a
  # warning; a kill-mode launch enforces the grant's kill figure K (the
  # memory admission had not promised to others), and reports a tree past
  # the warning with `exceededAdvisory`. Mutations: enforcing the learned
  # cap (the first test), ignoring K from the grant, and reporting a
  # warning breach as a clean success (the daemon would then learn it).
  let warnGrant = GrantMemoryCap(known: true, capBytes: 2'u64 * GiB,
    basis: mcbLearned, previousMaxBytes: 1'u64 * GiB,
    factorMilli: 2_000'u32, budgetBytes: 16'u64 * GiB,
    killBytes: 10'u64 * GiB, corroboratedPeakBytes: 1'u64 * GiB)

  proc ended(capBytes, peak: uint64; signal = 0; capKilled = false;
             reached = false; exitCode = 0;
                 exceeded = false): ProcessCompletion =
    ProcessCompletion(exited: signal == 0, exitCode: exitCode,
      signaled: signal != 0, signal: signal, memoryCapBytes: capBytes,
      memoryCapMeasured: true, memoryPeakBytes: peak,
      memoryPeakSource: mpsCgroup, capKilled: capKilled,
      capReached: reached, capExceeded: capKilled or exceeded)

  test "kill mode enforces K and warns at a learned or declared cap":
    let kill = resolveMemoryCap(warnGrant, mcmKill, "", false)
    check kill.capBytes == 10'u64 * GiB
    check kill.warnBytes == 2'u64 * GiB
    check kill.action == mcaKill and kill.measure
    check kill.basis == mcbLearned
    var declared = warnGrant
    declared.basis = mcbDeclared
    let declaredKill = resolveMemoryCap(declared, mcmKill, "", false)
    check declaredKill.capBytes == 10'u64 * GiB
    check declaredKill.warnBytes == 2'u64 * GiB
    check declaredKill.basis == mcbDeclared

  test "advisory mode, a budget cap and a run's size are unchanged":
    let advisory = resolveMemoryCap(warnGrant, mcmAdvisory, "", false)
    check advisory.capBytes == 2'u64 * GiB and advisory.warnBytes == 0'u64
    check advisory.action == mcaAdvisory
    let budget = GrantMemoryCap(known: true, capBytes: 6'u64 * GiB,
      basis: mcbBudget, factorMilli: 2_000'u32, budgetBytes: 16'u64 * GiB)
    let budgetKill = resolveMemoryCap(budget, mcmKill, "", false)
    check budgetKill.capBytes == 6'u64 * GiB and budgetKill.warnBytes == 0'u64
    let sized = resolveMemoryCap(warnGrant, mcmKill, "3G", false)
    check sized.capBytes == 3'u64 * GiB and sized.warnBytes == 0'u64
    check sized.action == mcaKill and sized.basis == mcbRunSize

  test "an older daemon's learned cap is killed only past the machine budget":
    var older = warnGrant
    older.killBytes = 0'u64
    let kill = resolveMemoryCap(older, mcmKill, "", false)
    check kill.capBytes == 16'u64 * GiB
    check kill.warnBytes == 2'u64 * GiB
    check kill.action == mcaKill

  test "a tree past the warning and under K: its own ending, flagged":
    let resolution = resolveMemoryCap(warnGrant, mcmKill, "", false)
    let past = ended(10'u64 * GiB, 3'u64 * GiB)
    check finishOutcome(past).kind == lfSucceeded
    let blk = past.finishMemoryCap(resolution)
    check blk.present and blk.exceededAdvisory and not blk.capReached
    check blk.capBytes == 2'u64 * GiB and blk.basis == mcbLearned
    check blk.treePeakBytes == 3'u64 * GiB
    let under = ended(10'u64 * GiB, 1536'u64 * MiB).finishMemoryCap(resolution)
    check under.present and not under.breached
    check under.capBytes == 2'u64 * GiB and under.basis == mcbLearned

  test "a kill or a refusal at K is a breach of the budget":
    let resolution = resolveMemoryCap(warnGrant, mcmKill, "", false)
    let killedAt = ended(10'u64 * GiB, 10'u64 * GiB, signal = 9,
      capKilled = true)
    check finishOutcome(killedAt).kind == lfCapExceeded
    let killedBlock = killedAt.finishMemoryCap(resolution)
    check killedBlock.present and not killedBlock.breached
    check killedBlock.capBytes == 10'u64 * GiB
    check killedBlock.basis == mcbBudget
    let refused = ended(10'u64 * GiB, 10'u64 * GiB, reached = true)
      .finishMemoryCap(resolution)
    check refused.capReached and refused.basis == mcbBudget
    check refused.capBytes == 10'u64 * GiB
    # macOS: the poll saw the tree past K and it was gone before the kill
    # landed. It still took memory promised to others: a budget breach,
    # not a warning. Mutation: only `capKilled`/`capReached` -> learned.
    let pastK = ended(10'u64 * GiB, 11'u64 * GiB, exceeded = true)
    check finishOutcome(pastK).kind == lfSucceeded
    let pastBlock = pastK.finishMemoryCap(resolution)
    check pastBlock.basis == mcbBudget and pastBlock.exceededAdvisory
    check pastBlock.capBytes == 10'u64 * GiB

  test "the warning report names K; the kill report names the warning":
    let resolution = resolveMemoryCap(warnGrant, mcmKill, "", false)
    let warning = memoryCapReport("cc big.c", "cc-big", warnGrant,
      ended(10'u64 * GiB, 3'u64 * GiB).finishMemoryCap(resolution),
      killed = false, killBytes = resolution.warnFirstKillBytes)
    check warning ==
      "runquota: memory cap passed (warning): cc big.c (command id cc-big)\n" &
      "  cap 2.0 GiB = 2 × the corroborated peak P, 1.0 GiB (the second-largest of the last runs); the largest successful peak was 1.0 GiB (not recorded); peak 3.0 GiB; not killed: a warning; killed only past 10.0 GiB, the memory not promised to other work\n" &
      "  If this growth is expected:\n" &
      "    for one run:     RUNQUOTA_MEMORY_CAP=off   (or RUNQUOTA_MEMORY_CAP=<size>)\n" &
      "    from now on:     runquota expect-growth cc-big --to <size>\n" &
      "  Otherwise it is a memory regression: report it to the project that owns\n" &
      "  this command.\n"
    let killedAt = ended(10'u64 * GiB, 10'u64 * GiB, signal = 9,
      capKilled = true)
    let killReport = memoryCapReport("cc big.c", "cc-big", warnGrant,
      killedAt.finishMemoryCap(resolution), killed = true,
      killBytes = resolution.warnFirstKillBytes)
    check killReport ==
      "runquota: stopped at the memory free when it started: cc big.c (command id cc-big)\n" &
      "  cap 10.0 GiB = the host budget 16.0 GiB minus 6.0 GiB granted to other work;\n" &
      "  it passed its learned cap of 2.0 GiB first (2 × the corroborated peak P, 1.0 GiB (the second-largest of the last runs); the largest successful peak was 1.0 GiB (not recorded)), which only warns. The next run waits for more free memory.\n"
    # K was the cap itself: killed at it, and the report does not say the
    # cap only warns. Mutation: the one shape for every K.
    var busy = warnGrant
    busy.killBytes = 2'u64 * GiB
    let busyResolution = resolveMemoryCap(busy, mcmKill, "", false)
    let busyReport = memoryCapReport("cc big.c", "cc-big", busy,
      ended(2'u64 * GiB, 2'u64 * GiB, signal = 9, capKilled = true)
      .finishMemoryCap(busyResolution), killed = true,
      killBytes = busyResolution.warnFirstKillBytes)
    check busyReport ==
      "runquota: stopped at the memory free when it started: cc big.c (command id cc-big)\n" &
      "  cap 2.0 GiB = its learned cap (2 × the corroborated peak P, 1.0 GiB (the second-largest of the last runs); the largest successful peak was 1.0 GiB (not recorded)):\n" &
      "  other work held the rest of the host budget 16.0 GiB, so the cap could not only warn.\n" &
      "  The next run waits for more free memory.\n"
    # An older daemon: K is the whole budget, and nothing is "granted to
    # other work" that this client could know of.
    var older = warnGrant
    older.killBytes = 0'u64
    let olderResolution = resolveMemoryCap(older, mcmKill, "", false)
    let olderReport = memoryCapReport("cc big.c", "cc-big", older,
      ended(16'u64 * GiB, 16'u64 * GiB, signal = 9, capKilled = true)
      .finishMemoryCap(olderResolution), killed = true,
      killBytes = olderResolution.warnFirstKillBytes)
    check "  cap 16.0 GiB = the host budget 16.0 GiB;\n  it passed its learned cap of 2.0 GiB first" in
      olderReport
    check "granted to other work" notin olderReport
    # In advisory mode the outcome stays the advisory one.
    let advisory = resolveMemoryCap(warnGrant, mcmAdvisory, "", false)
    check advisory.warnFirstKillBytes == 0'u64

suite "the default narrowed for one launch":
  proc narrowed(os: string; explicitKey = true; placementOff = false;
                unitUnsafe = ""; placementReason = ""): MemoryCapModeChoice =
    narrowedDefaultMemoryCapMode(MemoryCapDefaultFacts(os: os,
      explicitStatsKey: explicitKey, placementOff: placementOff,
      unitUnsafe: unitUnsafe, placementReason: placementReason))

  test "kill for a given command id where a kill is safe":
    for os in ["linux", "macos"]:
      checkpoint(os)
      let choice = narrowed(os)
      check choice.mode == mcmKill
      check choice.reason == ""

  test "off where the platform default is off, whatever else holds":
    for os in ["windows", "freebsd"]:
      checkpoint(os)
      check narrowed(os).mode == mcmOff
      check narrowed(os, explicitKey = false).mode == mcmOff

  test "Linux without placement: off, quietly, with the reason":
    let choice = narrowed("linux", placementOff = true,
      placementReason = "turned off by RUNQUOTA_CGROUP_ROOT=off")
    check choice.mode == mcmOff
    check "follows placement, which is turned off by RUNQUOTA_CGROUP_ROOT=off" in
      choice.reason
    check narrowed("linux", explicitKey = false, placementOff = true).mode ==
      mcmOff
    # macOS has no placement to follow.
    check narrowed("macos", placementOff = true).mode == mcmKill

  test "a derived command id: advisory, on Linux and macOS":
    for os in ["linux", "macos"]:
      checkpoint(os)
      let choice = narrowed(os, explicitKey = false)
      check choice.mode == mcmAdvisory
      check "derived command id" in choice.reason

  test "Linux below an unsafe unit: advisory, naming why":
    let choice = narrowed("linux",
      unitUnsafe = "user@1000.service: OOMPolicy=stop")
    check choice.mode == mcmAdvisory
    check "OOMPolicy=stop" in choice.reason
    # A unit is a Linux fact; macOS ignores one.
    check narrowed("macos", unitUnsafe = "x").mode == mcmKill

  test "only an unset or `off` variable takes the narrowed default":
    for value in ["", "  ", "off", " off "]:
      checkpoint(value)
      check narrowsDefault(value)
    for value in ["none", "kill", "advisory", "1G", "512M", "junk"]:
      checkpoint(value)
      check not narrowsDefault(value)

suite "the placement switch a launcher reads":
  test "the variable, else the file, else the default by default":
    # Mutations: passing byDefault false for a silent file (a default the
    # host cannot have would then be reported unavailable, not off); a
    # broken file treated as silent (it would turn placement on).
    var read = 0
    proc silent(problem: var string): Option[bool] =
      inc read
      none(bool)
    proc fileOn(problem: var string): Option[bool] = some(true)
    proc fileOff(problem: var string): Option[bool] = some(false)
    proc broken(problem: var string): Option[bool] =
      problem = "cannot parse"
      none(bool)
    check placementSwitch("/sys/fs/cgroup/x", silent) == (false, false, "")
    check placementSwitch("off", silent) == (false, false, "")
    check read == 0 # the variable decides alone
    check placementSwitch("", silent) == (DefaultCgroupsOn, true, "")
    check placementSwitch("  ", silent) == (DefaultCgroupsOn, true, "")
    check placementSwitch("", fileOn) == (true, false, "")
    check placementSwitch("", fileOff) == (false, false, "")
    check placementSwitch("", broken) == (false, false, "cannot parse")

suite "sizes":
  test "parseByteSize takes bytes and the named units, and nothing else":
    var value = 0'u64
    for (text, bytes) in [("1", 1'u64), ("4K", 4'u64 * 1024'u64),
        ("4KiB", 4'u64 * 1024'u64), ("3M", 3'u64 * MiB), ("3MiB", 3'u64 * MiB),
        ("2G", 2'u64 * GiB), ("2GiB", 2'u64 * GiB),
        ("1T", 1024'u64 * GiB), ("1TiB", 1024'u64 * GiB),
        ("39G", 39'u64 * GiB), ("39g", 39'u64 * GiB), ("2gib", 2'u64 * GiB),
        ("2GIB", 2'u64 * GiB), ("7kB", 7_000'u64), ("7KB", 7_000'u64),
        ("64MB", 64_000_000'u64), ("1gb", 1_000_000_000'u64),
        ("1TB", 1_000_000_000_000'u64), (" 5M\t", 5'u64 * MiB),
        ("16777215T", 16777215'u64 * 1024'u64 * GiB)]:
      checkpoint(text)
      check parseByteSize(text, value) and value == bytes
    for text in ["", "0", "0G", "G", "-1", "+1", "1.5G", "1 G", "iB",
        "1B", "1GiBs", "1Gi", "1E", "lots", "1_000", "0x10",
        "99999999999999999999", "20000000T", "16777216T"]:
      checkpoint(text)
      value = 7'u64
      check not parseByteSize(text, value)
      check value == 7'u64

  test "formatBinaryBytes: the largest unit, one decimal":
    check formatBinaryBytes(512'u64) == "512 bytes"
    check formatBinaryBytes(1536'u64) == "1.5 KiB"
    check formatBinaryBytes(1'u64 * GiB) == "1.0 GiB"
    check formatBinaryBytes(6656'u64 * MiB) == "6.5 GiB"
    check formatBinaryBytes(1023'u64 * MiB) == "1023.0 MiB"
    check formatBinaryBytes(2'u64 * GiB - 1'u64) == "2.0 GiB"
    check formatBinaryBytes(high(uint64)) == "16777216.0 TiB"
