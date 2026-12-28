## The measurement overhead gate.
##
## WHAT IT ANSWERS. Every figure RunQuota records about a build (the
## observation store's rows, the ambient sampler, the launching client's
## samples of its child tree, its CPU profiles, the capacity metrics file,
## and the pressure reports and sizing data still to come) has a budget:
## with all of them on, a build may take at most 1% more wall time and 1%
## more CPU time than with all of them off. A measurement that misses the budget is off by default.
## This program is the judge: it runs a workload with the measurements off
## and on, repeatedly and interleaved, until the 95% confidence interval of
## the difference is within +-0.5%, and then passes or fails it. The
## statistics, and why they are these, are in
## `runquota_overhead_gate/statistics.nim`.
##
## HOW THE ARMS DIFFER. Only by the measurement switches
## (`runquota_core/measurement`): the OFF arm sets every measurement off, the
## ON arm sets on every measurement that is implemented (or only the one
## named by `--measure`). The same switch text goes to the daemon as
## `runquotad --measurement` and to the client as `RUNQUOTA_MEASUREMENT`. Each
## arm has its own private `runquotad`, started once, and the gate asks each
## daemon which measurements it is taking before the first round and refuses
## to run if the answer is not the arm's configuration: a gate that compared
## two identical daemons would pass every measurement, vacuously.
##
## `memory-need` NEEDS A LEAF TO READ. The launcher reads it from the tree's
## own cgroup, and a measurement run places no tree (`RUNQUOTA_CGROUP_ROOT`
## off, the cap mode off): its two arms would do the same work and pass. So
## with `memory-need` under test every arm is placed, under a root of its
## own and with the cap mode `advisory`, and the arms differ by the readings
## alone. Before the first round each arm runs a probe, and on `run-64` and
## `reprobuild-64` an unmeasured round, and the gate reads the daemon's own
## rows: the ON arm must have recorded a need and the OFF arm none, else the
## case is unavailable (`memoryNeedConfigProblem`). `--measure=memory-need`
## is refused where no tree can be placed. `--measure=all` leaves it out
## there, and on `reprobuild-64`, whose engine does not send the need yet,
## and says so.
##
## THE MEMORY-CAP SWITCH (`--switch=memory-cap[:STAGE]`, `run-64`; plain
## `memory-cap` on `reprobuild-64` too, see that case).
## The per-task memory cap must add no measurable overhead, so it is judged
## one stage of its Linux mechanism at a time (`MemoryCapStage`:
## `controller`, `limits`, `classify`, each including the ones before it;
## `controller-root`, the controller enabled in the root only, is the
## measure of whether its cost grows per level, and like `controller` it is
## compared with no cap). The stage `leaf` has no comparison here: the gate's
## roots lie outside the gate's own unit, and a tree placed there gets a leaf
## of its own at every stage and with the cap mode off, so its two arms would
## do the same. All with cgroup placement ON IN BOTH ARMS so only the cap
## differs. Each arm has a gate-owned cgroup root of its own, because
## enabling the memory controller on a root is itself what the first stage
## costs. The bottom arm is the cap mode off: `RUNQUOTA_MEMORY_CAP=none`,
## which turns the mode off for the run whatever the host file the launching
## client reads says (the cap is on by default on Linux and macOS, so an
## unset variable would cap the bottom arm too). The other arms set
## `RUNQUOTA_MEMORY_CAP` to a per-run cap far above the work's need, and
## `RUNQUOTA_MEMORY_CAP_STAGE`, paired so that each comparison adds exactly
## one stage (`memoryCapArms`). Not `RUNQUOTA_MEMORY_CAP=off`: that LIFTS
## the cap but, where the host file turns the cap on, still measures the
## tree in a leaf of its own. Before the
## first round each arm runs one probe through `runquota run` that reports
## what its own cgroup carries, and the gate refuses to run unless each arm
## is at the level its configuration names (`memoryCapConfigProblem`): an
## ON arm whose launches apply no cap would otherwise compare two identical
## arms and pass, vacuously. The report carries each root's
## `cgroup.stat` `nr_dying_descendants` before the first round and after
## the latest run: a removed leaf whose pages are still charged lingers as
## a dying memory cgroup, which is part of what the `classify` stage costs.
##
## `--switch=memory-cap:default` (Linux) measures the cap's DEFAULT PATH:
## the ON arm leaves `RUNQUOTA_MEMORY_CAP` unset, so each launch resolves the
## platform default narrowed for it, and with placement on and a given
## command id reads the cached verdict on the systemd units above its root
## (one extended-attribute read, a `systemctl show` when the verdict is
## older than ten minutes) before it caps in kill mode at the grant's cap.
## The OFF arm is `none`. Both arms' `run-64` actions name one command id
## (`Run64DefaultStatsKey`), since the id `runquota run` derives narrows
## the default to advisory, which never asks. The gate refuses a host whose
## file names a mode (no launch there takes the default), and the
## configuration check refuses an ON arm that caps in advisory mode (units
## where a kill is unsafe).
##
## WHAT ITS ROUNDS CONTAIN, as production does. The ON daemon learns the
## actions' peak in the warm-up, so its rounds run under the learned cap
## (the factor times that peak, a few MiB for a shell loop) rather than the
## budget, and its admission charges the learned figure; the OFF arm measures
## nothing and learns nothing. A tree killed at that cap fails its round,
## and the run is reported unmeasured (exit 5), never a pass. Each action is
## a new process, so the unit check costs one extended-attribute read per
## launch; the probe and the warm-up pay the first `systemctl show`, so no
## round carries it, except when the cached verdict ages past ten minutes
## during a run (then the launches of one ON round may each ask once), or on
## a host where neither the unit's cgroup nor the user's runtime directory
## can hold the verdict (then every launch asks).
##
## THE MEMORY-FIT SWITCH (`--switch=memory-fit`, `run-64`, Linux and macOS).
## The memory-heavy grant rule (the scheduler's memory pressure feedback)
## reads the host's memory once per admission pass that judges a memory-heavy
## request, and, like every enforcement mechanism, its cost is measured by
## this gate. Both arms' daemons count EVERY request as memory-heavy
## (`--memory-pressure-heavy-bytes 1`), so every `run-64` admission takes the
## heavy branch; the OFF arm's source is `unavailable` (the branch without
## the rule), the ON arm's is `host` (the rule, with its sample). The ON
## arm's host file sets `[memory] floor_bytes = 0` and both levels to 100, so
## the rule samples and judges every request and holds none: the arms differ
## by the rule's cost, not by waits on this host's memory. Before the first
## round each arm runs one probe action and the gate refuses to run unless
## the ON daemon reports a sample taken and the OFF daemon reports no fit
## rule (`memoryFitConfigProblem`): otherwise the arms could be identical and
## the gate would pass, vacuously.
##
## WINDOWS has a different mechanism and no stages: one job-wide hard limit
## (`JOB_OBJECT_LIMIT_JOB_MEMORY`, set at process creation alongside atomic
## job placement, `PROC_THREAD_ATTRIBUTE_JOB_LIST`), not several cgroup
## placement steps, so `--switch=memory-cap:STAGE` is refused there and the
## plain switch judges the whole mechanism against none, the same shape as
## Linux's own plain switch. The OFF arm sets `RUNQUOTA_MEMORY_CAP=none`;
## the ON arm sets it to the same per-run cap Linux uses, far above the
## work's need, so the limit applies and is never reached. Before the first
## round each arm runs its own probe (`--win-memcap-probe`, this binary's
## own cargo-style self-reinvocation) that reads its own job's
## `JOB_OBJECT_LIMIT_JOB_MEMORY` back (`QueryInformationJobObject` with a
## NULL job handle: "the calling process's own job"), and the gate refuses
## to run unless each arm shows the limit its configuration names, for the
## same reason the Linux probe exists: an ON arm whose launches apply no cap
## would otherwise compare two identical arms and pass, vacuously. The
## actions themselves are this binary's own `--run64-spin` worker (also
## cargo-style), launched and joined without a POSIX shell
## (`process_cost.runMeasuredFanOut`, `WaitForMultipleObjects`) since
## `run64Script`'s shell `&`/`wait` fan-out has no portable Windows
## equivalent.
##
## ON MACOS the cap is one mechanism, the launcher's own readings of the
## tree (a kqueue that keeps its members, read every 100 ms), so only plain
## `--switch=memory-cap` exists there: no cap against a 1 GiB cap in kill
## mode, both arms unplaced. Nothing inside a tree shows the readings, so
## the configuration check is behavioural: each arm's probe touches 1.25
## GiB, and the ON arm's must be killed and reported for it while the OFF
## arm's must survive (`memoryCapProbeLevelMacos`). The gate warns when its
## own environment sets `DYLD_INSERT_LIBRARIES` (`dyldInsertWarning`).
##
## THE CASES.
##
## * `reprobuild-64`: a 64-action Reprobuild build
##   (`benchmarks/fixtures/reprobuild-64-actions`) against a private
##   `runquotad`, the engine run in-process (`REPRO_DAEMON=off`) so the
##   client-side switch reaches the process that launches the actions. On
##   macOS and Linux it also judges plain `--switch=memory-cap`: Reprobuild
##   caps its own actions, and the engine's build header says with what,
##   which the case checks against each arm every round
##   (`reprobuildMemoryCapLevel`); on Linux each arm's engine has a
##   gate-owned cgroup root of its own.
## * `fleet-ship` (Linux and macOS): the cost of shipping to the fleet
##   store, on `run-64`'s workload. The journal's appends run in the daemon
##   writer's transaction and the export runs in the daemon, and the
##   `fleet-ship` measurement switch covers both, so the arms differ by it
##   alone: capture is on in both (the journal is kept only where the store
##   is), and only the ON arm has `fleet-ship=on` and a host file with a
##   `[fleet]` table (`FleetShipHub`, a loopback hub nothing listens on, and
##   the gate's uid in `share-owners`, so the workload's rows are
##   journaled). While the ON arm's workload runs, a thread of the gate does
##   the shipper's daemon-side load every `--fleet-ship-cadence` seconds (30)
##   of ON run time: `ExportSince`, `AckExport` and deleting the artifacts,
##   without the HTTP, which the real shipper does at idle priority in a
##   process of its own. Before the first round each arm runs one probe
##   action, the ON arm exports it, and the gate refuses to run unless the
##   ON daemon's fleet state shows the journal on and that export
##   acknowledged and the OFF daemon's shows no shipping
##   (`fleetShipConfigProblem`): two arms that both journal, or neither,
##   would pass vacuously. A cost over the budget is a defect in shipping to
##   find and fix, not a reason to turn it off.
## * `cargo-jobserver`: a wide cargo test under `runquota jobserver`. Each
##   round builds and tests, from an empty target directory, 16 independent
##   crates that use the standard library alone, with cargo's jobs taken
##   from the bridge's tokens (`--cpu-milli` / 1000 slots). Every round must
##   show that cargo took its tokens from that jobserver and from nowhere
##   else, and the configuration check shows first that the witness can see
##   a cargo that does not (the case's own header, `cargoCase`).
## * `synthetic`: the gate's own instrument check. Each run is a child that
##   burns a fixed number of iterations, with an optional injected overhead
##   in the ON arm and an optional periodic disturbance standing in for a
##   burst of foreign load on a shared host. Its only purpose is to show that
##   the gate detects an overhead it should detect and passes one it should
##   pass.
##
## WHAT A RUN PRINTS. A JSON report (to `--out` and to stdout) with the
## verdict, both estimates and intervals, every round's figures, the switch
## text of each arm, the measurements not yet implemented (named, so nobody
## reads their absence as "free"), host load at start and end, and the
## elapsed time. Exit status: 0 pass, 1 fail, 2 usage, 3 inconclusive,
## 4 case unavailable, 5 a run could not be measured (a build failed, a
## daemon would not start).
##
## Linux is the platform this has run on most; `run-64` (plain and with
## `--switch=memory-cap`) has also run on Windows, end to end against real
## `runquota`/`runquotad` binaries. The macOS code paths compile but have
## not been run.
##
## THE CPU PRESSURE INPUT IS PINNED. Every arm's daemon reads a zero-pressure
## file in its own arm directory through the daemon's supported
## `--cpu-pressure-file` override (`tests/support/pinned_cpu_pressure`), so
## neither arm's admission, and so no verdict, depends on the shared host's
## own CPU pressure. The I/O pressure input (`--io-pressure-file`) and the
## memory pressure input (`--memory-psi-file`) read the same file. An arm's
## `extraArgs` come later and win.

import std/[algorithm, cpuinfo, json, locks, monotimes, options, os, strutils, tempfiles, times]
import std/osproc except Process, countProcessors

when defined(posix):
  # `std/posix` on a non-POSIX target falls back to `posix_other` (its
  # generic "every other OS" arm), which still DECLARES `Pid` and a long
  # list of POSIX procs with `importc`/`header` pragmas naming headers
  # Windows does not have -- harmless at `nim check` (a pragma alone needs
  # no header), fatal at C codegen the moment anything using them is
  # reachable. Importing it only here, instead of unconditionally as
  # before, is what keeps `Pid` resolving to `process_cost.Pid` alone on
  # Windows (imported below) instead of two ambiguous types.
  import std/posix

import runquota_client
import runquota_core/measurement
import runquota_core
import runquota_process
import runquota_daemon/host_config
import runquota_daemon/memory_pressure
from runquota_ipc import endpointForPath
from runquota_protocol import AckExportMessage

import runquota_overhead_gate/process_cost
import runquota_overhead_gate/statistics
import pinned_cpu_pressure

type
  Arm* = enum
    armOff = "off"
    armOn = "on"

  CaseRun* = proc (arm: Arm; round: int): RunCost {.closure.}
  CaseStop* = proc () {.closure.}
  CasePrepare* = proc () {.closure.}
    ## A check to make once, after the case is set up and before its first
    ## run. It raises `CaseUnavailable` to refuse the case.

  GateCase* = object
    name*: string
    prepare*: CasePrepare
      ## nil when the case has nothing left to check.
    run*: CaseRun
    stop*: CaseStop
    details*: JsonNode

  GateConfig* = object
    caseName*: string
    policy*: GatePolicy
    maxSeconds*: float
    measure*: string            ## "all" or one measurement name
    switch*: string
      ## "" (the arms differ by measurements) or an ENFORCEMENT switch the
      ## arms differ by instead (`cgroups`); the measurements are then the
      ## baseline in both arms.
    cliBin*: string
      ## The `runquota` CLI, for the `run-64` case.
    actionTurns*: int
      ## `--action-turns` (`run-64`): each action's loop count, the same in
      ## both arms. The default (`run64LoopTurns`) runs about 0.3 s per
      ## action, under the profile's first interval (1 s), so a
      ## measurement read at that cadence (`profiles`, `io-series`) is
      ## never taken in it and is judged VACUOUSLY; ten times the default
      ## runs each action past it.
    actionIoClass*: string
      ## `--io-class` (`run-64`): every action declares this I/O class, in
      ## both arms, and both daemons get `--io-slots 64` so the class's slot
      ## charge holds nothing back. With `io-heavy` the ON arm's daemon reads
      ## the I/O pressure signal (`--measure=io-pressure`) in every pass
      ## that judges one; with no class it never would, vacuously.
    cliOffBin*: string
      ## `--cli-off`: another `runquota` CLI for the OFF arm's `run-64`
      ## actions, so the arms differ only by the launcher build (both arms
      ## take the baseline measurements, with one daemon build). "" runs
      ## both arms with `cliBin`.
    baseline*: MeasurementSet
      ## Measurements on in BOTH arms (`--baseline`), so the one under test
      ## is judged on top of them. Needed for a measurement that only has
      ## something to do when another is on: ambient sampling writes into
      ## the observation store, so it samples only where capture is on.
    cgroupParent*: string
      ## Where the arms' cgroup roots go when `memory-need` places them; ""
      ## is this user's delegated subtree. A test that runs inside a limited
      ## cgroup, where the gate takes no root of its own, names one.
    outPath*: string
    # synthetic
    burnIterations*: int
    disturbancePercent*: float
    disturbanceEvery*: int
    syntheticChild*: string
      ## The executable that serves `--synthetic-child=N`; empty means this
      ## program. The gate's test points it at the test binary itself.
    injectPercent*: float
    # reprobuild
    daemonBin*: string
    engineBin*: string
    fixtureDir*: string
    cpuMilli*: int
    memoryBytes*: uint64
    keepScratch*: bool
    # fleet-ship
    cargoBin*: string
      ## `--cargo` (`cargo-jobserver`): the cargo to run; "" takes the first
      ## on PATH that is not Reprobuild's recording shim (`findRealCargo`).
    shipCadenceSeconds*: float
      ## `--fleet-ship-cadence`: the shipper's period, in seconds of the ON
      ## arm's run time (`FleetShipDefaultCadenceSeconds`). A test shortens
      ## it so a short run still exports.

  GateResult* = object
    decision*: GateDecision
    rounds*: seq[RoundSample]
    elapsedSeconds*: float
    report*: JsonNode

  CaseUnavailable* = object of CatchableError
    ## The case cannot run on this tree yet. Never a pass.

const
  exitPass* = 0
  exitFail* = 1
  exitUsage* = 2
  exitInconclusive* = 3
  exitUnavailable* = 4
  exitError* = 5

# ---------------------------------------------------------------------------
# The memory-cap switch: the arms' configuration and its check
# ---------------------------------------------------------------------------

type
  MemoryCapLevel* = enum
    ## How much of the memory cap a launched tree's own cgroup shows, as
    ## the probe run inside it sees it. `classify` adds only reads at the
    ## end of the tree, invisible from inside, so it shows as `limits`.
    mclNone = "none"
      ## No memory controller on the tree's cgroup.
    mclControllerRoot = "controller-root"
      ## No memory controller on the tree's cgroup, but one on the group
      ## directory above it, which it is charged to.
    mclController = "controller"
      ## The memory controller, in the group's shared leaf. No arm of the
      ## gate names it: a tree outside its launcher's unit has a leaf of its
      ## own, and one in the shared leaf comes from a launcher that does not
      ## do what the gate measures (an older one, given by `--cli`).
    mclLeaf = "leaf"
      ## The memory controller, in a `cap-` leaf of the tree's own,
      ## `memory.max` = max: what the stages `controller` and `leaf` show.
    mclLimits = "limits"
      ## A `cap-` leaf with `memory.max` = the gate's cap and
      ## `memory.oom.group` = 1.
    mclTracked = "tracked"
      ## macOS: the launcher reads the tree against the gate's cap in kill
      ## mode. The probe that allocates past the cap is killed for it and
      ## reported (`memoryCapProbeLevelMacos`); macOS has no cgroup to show.
      ## `reprobuild-64` (macOS and Linux): the engine's build header says
      ## its actions ran under the gate's cap in kill mode, enforced
      ## (`reprobuildMemoryCapLevel`).
    mclUnknown = "unknown"
      ## Anything else (the probe failed, or another cap was applied).

  MemoryCapArm* = object
    ## One arm of a memory-cap comparison.
    cap*: string
      ## `RUNQUOTA_MEMORY_CAP` for the arm's clients (`GateNoMemoryCap` for
      ## the bottom arm). "" is the same as `GateNoMemoryCap`: every gate
      ## client runs with the cap off unless its arm names one (`runEnv`).
    stage*: string
      ## `RUNQUOTA_MEMORY_CAP_STAGE`; "" leaves it unset (the whole
      ## mechanism).
    level*: MemoryCapLevel
      ## What the configuration check must observe in the arm.

const
  GateMemoryCap* = "1G"
    ## The ON arm's per-run cap: far above what one `run-64` action (a shell
    ## loop) needs, so the cap is applied and never reached.
  GateMemoryCapBytes* = 1'u64 shl 30
  GateNoMemoryCap* = "none"
    ## The bottom arm's `RUNQUOTA_MEMORY_CAP`: the cap mode off for the run,
    ## no cap and no measurement, whatever the host file says.
  GateDefaultMemoryCap* = "default"
    ## Not a value of the variable: an arm whose `cap` is this leaves
    ## `RUNQUOTA_MEMORY_CAP` UNSET, so its launches take the platform
    ## default narrowed for each launch, the launch-time unit check and its
    ## cached verdict included (`memory-cap:default`).
  MemoryCapDefaultName* = "default"
    ## `--switch=memory-cap:default`.
  Run64DefaultStatsKey* = "gate.run64-default"
    ## The `run-64` actions' command id under `memory-cap:default`, in both
    ## arms. An explicit id is what takes the default to `kill` and through
    ## the unit check; the id `runquota run` would derive narrows it to
    ## advisory, which never asks.
  MemoryCapSwitch* = "memory-cap"
  MemoryFitSwitch* = "memory-fit"
  MemoryFitHostConfig* = "schema = \"runquota.host-config.v1\"\n" &
    "[memory]\nfloor_bytes = 0\nwarning = \"100\"\ncritical = \"100\"\n"
    ## Both arms' host file under `--switch=memory-fit`: the rule judges
    ## every request and holds none, whatever this host's memory.

proc memoryFitDaemonArgs*(arm: Arm): seq[string] =
  ## The flags that make the two `memory-fit` arms differ: every request is
  ## memory-heavy in both, and only the ON arm's source applies the rule.
  result = @["--memory-pressure-heavy-bytes", "1"]
  if arm == armOff:
    result.add(["--memory-pressure-source", "unavailable"])
  else:
    result.add(["--memory-pressure-source", "host"])

proc memoryFitConfigProblem*(pressure: array[Arm, JsonNode]): string =
  ## "" when each arm's daemon, after the probe action, reports what its
  ## configuration names: the ON arm the fit rule with at least one sample
  ## taken, the OFF arm no fit rule. Otherwise why not.
  let on = pressure[armOn]
  let off = pressure[armOff]
  if on.isNil or not on{"fit_rule"}.getBool(false):
    return "the ON arm's daemon does not apply the memory-fit rule " &
      "(its pressure report: " & $on & ")"
  if on{"samples"}.getInt(0) < 1:
    return "the ON arm's daemon took no host memory sample for the probe " &
      "action (its pressure report: " & $on & ")"
  if not on{"available"}.getBool(false):
    return "the ON arm's host memory sample could not be taken (its " &
      "pressure report: " & $on & ")"
  if off.isNil or off{"fit_rule"}.getBool(false):
    return "the OFF arm's daemon applies the memory-fit rule (its pressure " &
      "report: " & $off & ")"
  ""

proc isMemoryCapSwitch*(switch: string): bool =
  switch == MemoryCapSwitch or switch.startsWith(MemoryCapSwitch & ":")

proc memoryCapArms*(switch: string; macos = defined(macosx)):
    array[Arm, MemoryCapArm] =
  ## The two arms of `--switch=memory-cap[:STAGE]`. Each comparison adds
  ## EXACTLY ONE stage, except the plain switch, which is the whole
  ## mechanism against none of it:
  ##
  ##   switch                  OFF arm                  ON arm
  ##   memory-cap              none                     cap 1G, all stages
  ##   memory-cap:controller-root none                  cap 1G, controller-root
  ##   memory-cap:controller   none                     cap 1G, controller
  ##   memory-cap:limits       cap 1G, leaf             cap 1G, limits
  ##   memory-cap:classify     cap 1G, limits           cap 1G, classify
  ##   memory-cap:default      none                     unset (the default)
  ##
  ## "none" is the cap mode off for the run (`RUNQUOTA_MEMORY_CAP=none`):
  ## whatever the host file's `memoryCap`, the tree is placed exactly as
  ## without the feature. A per-run size is a cap in the host file's mode,
  ## kill when the file turns the cap off or is silent. The configuration
  ## check (`memoryCapConfigProblem`) refuses a host where either arm does
  ## not show its level. ValueError for an unknown stage, and for `leaf`:
  ## every tree of the gate has a leaf of its own already at `controller`
  ## (see the header), so that comparison would pass a cost of nothing.
  ##
  ## ON MACOS (`macos`) the cap has one mechanism, the launcher's own
  ## readings of the tree, so there is one comparison: plain `memory-cap`,
  ## no cap against a 1 GiB cap in kill mode, whose ON arm must show
  ## `mclTracked`. The stages are the Linux cgroup mechanism's and are a
  ## usage error there.
  ##
  ## `memory-cap:default` measures the DEFAULT PATH: the ON arm leaves the
  ## variable unset, so each launch resolves the narrowed default and, on
  ## Linux with placement on and a given command id, reads the cached
  ## verdict on the systemd units above its root before it caps in kill
  ## mode at the grant's cap. Its level is `mclLimits` at whatever cap the
  ## daemon granted (`armCapBytes` 0). Linux only: the unit check is
  ## Linux's, and elsewhere the default is only a choice of mode.
  let none = MemoryCapArm(cap: GateNoMemoryCap, stage: "", level: mclNone)
  if macos:
    if switch == MemoryCapSwitch:
      return [none, MemoryCapArm(cap: GateMemoryCap, stage: "",
        level: mclTracked)]
    raise newException(ValueError, "--switch=" & switch & ": the memory-cap " &
      "stages, and the default path's unit check, are the Linux cgroup " &
      "mechanism's; on macOS the cap is judged as a whole, with " &
      "--switch=memory-cap")
  proc capped(stage: MemoryCapStage): MemoryCapArm =
    MemoryCapArm(cap: GateMemoryCap, stage: $stage, level:
      case stage
      of mcsControllerRoot: mclControllerRoot
      of mcsController: mclLeaf
      of mcsLeaf: mclLeaf
      of mcsLimits, mcsClassify: mclLimits)
  if switch == MemoryCapSwitch:
    return [none, MemoryCapArm(cap: GateMemoryCap, stage: "",
      level: mclLimits)]
  if not isMemoryCapSwitch(switch):
    raise newException(ValueError, "not a memory-cap switch: " & switch)
  let name = switch[MemoryCapSwitch.len + 1 .. ^1]
  if name == MemoryCapDefaultName:
    return [none, MemoryCapArm(cap: GateDefaultMemoryCap, stage: "",
      level: mclLimits)]
  var stage: MemoryCapStage
  if name.len == 0 or not parseMemoryCapStage(name, stage):
    raise newException(ValueError, "unknown memory-cap stage '" & name &
      "'; expected controller-root, controller, limits, classify or " &
      "default")
  case stage
  of mcsControllerRoot: [none, capped(mcsControllerRoot)]
  of mcsController: [none, capped(mcsController)]
  of mcsLeaf:
    raise newException(ValueError, "--switch=" & switch & " compares " &
      "nothing: the gate's trees have a leaf of their own at the stage " &
      "'controller' too, so both arms would do the same; measure " &
      "controller, or limits against leaf")
  of mcsLimits: [capped(mcsLeaf), capped(mcsLimits)]
  of mcsClassify: [capped(mcsLimits), capped(mcsClassify)]

const memoryCapProbeScript* =
  "p=$(sed -n 's/^0:://p' /proc/self/cgroup); d=/sys/fs/cgroup$p; " &
  "echo \"cgroup=$p\"; if [ -e \"$d/memory.max\" ]; then echo memory=1; " &
  "echo \"max=$(cat \"$d/memory.max\")\"; " &
  "echo \"oomgroup=$(cat \"$d/memory.oom.group\")\"; else echo memory=0; fi; " &
  "if [ -e \"${d%/*}/memory.max\" ]; then echo parentmemory=1; " &
  "else echo parentmemory=0; fi"
  ## Run as the action of one `runquota run`: what the tree's own cgroup
  ## carries, one `key=value` per line, and whether the directory above it
  ## has the memory files (`parentmemory`, which tells `controller-root`
  ## from no memory controller at all).

const memoryCapProbeScriptMacos* =
  "perl -e '$x = \"a\"; $x x= 1280 * 1024 * 1024; sleep 1; " &
  "print \"survived\\n\"'"
  ## macOS: run as the action of one `runquota run`. It touches 1.25 GiB,
  ## past the gate's 1 GiB cap, and holds it for a second, ten readings: a
  ## launch that applies the cap in kill mode kills it and reports the
  ## breach; one that applies none lets it print `survived`. The string is
  ## grown in place (`x=`): `"a" x N` builds it and then copies it, which
  ## peaks at twice the size (measured: 2.5 GiB against 1.25 GiB).

const MemoryCapProbeStatsKey* = "gate.memory-cap-probe"
  ## The probe's own command stats key. Without it the probe shares the
  ## rounds' key (`run/sh@<work dir>`: both run `sh` in the arm's work
  ## directory), and the OFF arm's surviving probe teaches its daemon a
  ## learned memory figure that admission then charges to every action of
  ## every round, which runs that arm less parallel than the other.

proc memoryCapProbeArgv*(cli, script: string): seq[string] =
  ## The probe's `runquota run`: under its own stats key, and on macOS
  ## `--verbose`, whose line about the memory cap is what the macOS check
  ## reads (`memoryCapProbeLevelMacos`).
  result = @[cli, "run", "--width", "1", "--adapter", "none",
    "--stats-key", MemoryCapProbeStatsKey]
  when defined(macosx):
    result.add("--verbose")
  result.add(["--", "/bin/sh", "-c", script])

proc memoryCapProbeLevelMacos*(probeOutput: string; exitStatus: int;
                               capBytes = GateMemoryCapBytes):
    MemoryCapLevel =
  ## The level `memoryCapProbeScriptMacos` shows, from the `runquota run
  ## --verbose` output and its exit status. The CLI's own statement of the
  ## cap it applied is required either way, so an OFF arm that is in fact
  ## capped (a host file that turns the cap on gives it the grant's cap,
  ## which the probe survives) is not mistaken for one with no cap:
  ##
  ## * `mclNone`: the CLI says "memory cap none: memory cap off", and the
  ##   probe survived and exited 0;
  ## * `mclTracked`: the CLI says it applied `capBytes` in kill mode, and the
  ##   probe was killed with the CLI's breach report;
  ## * `mclUnknown`: anything else.
  ## The probe's own `survived` is a line by itself: the CLI's breach
  ## report echoes the command, whose text contains the word.
  var survived = false
  for line in probeOutput.splitLines():
    if line.strip() == "survived":
      survived = true
  let reported = "runquota: memory cap exceeded:" in probeOutput
  let statedOff = "runquota run: memory cap none: memory cap off" in
    probeOutput
  let statedCap = "runquota run: memory cap " & $capBytes & " bytes (" in
    probeOutput and "mcaKill)" in probeOutput
  if exitStatus == 0 and survived and statedOff and not statedCap and
      not reported:
    return mclNone
  if exitStatus != 0 and statedCap and not statedOff and reported and
      "killed" in probeOutput and not survived:
    return mclTracked
  mclUnknown

proc capReportText*(arm: MemoryCapArm): string =
  ## The arm's `RUNQUOTA_MEMORY_CAP` as the report states it: the value, or
  ## for the default path that the variable is unset (`GateDefaultMemoryCap`
  ## is the gate's marker, not a value the variable takes).
  if arm.cap == GateDefaultMemoryCap: "unset (the default path)"
  elif arm.cap.len == 0: GateNoMemoryCap
  else: arm.cap

proc armCapBytes*(arm: MemoryCapArm): uint64 =
  ## The cap the arm's probe must show: the gate's `GateMemoryCapBytes`, or
  ## 0 for the default path, whose cap is the grant's (`memoryCapProbeLevel`
  ## then takes any numeric cap).
  if arm.cap == GateDefaultMemoryCap: 0'u64 else: GateMemoryCapBytes

proc memoryCapProbeLevel*(probeOutput: string; capBytes: uint64):
    MemoryCapLevel =
  ## The level `memoryCapProbeScript`'s output shows (`MemoryCapLevel`).
  ## `capBytes` 0 accepts any numeric cap at `mclLimits` (the default
  ## path's grant), never `max`.
  var cgroup, memory, max, oomGroup, parentMemory = ""
  var seen = false
  for line in probeOutput.splitLines():
    let eq = line.find('=')
    if eq <= 0:
      continue
    let value = line[eq + 1 .. ^1].strip()
    case line[0 ..< eq]
    of "cgroup":
      cgroup = value
      seen = true
    of "memory": memory = value
    of "max": max = value
    of "oomgroup": oomGroup = value
    of "parentmemory": parentMemory = value
    else: discard
  if not seen or cgroup.len == 0:
    return mclUnknown
  if memory == "0":
    # The group directory above the leaf carries the memory files only when
    # the root enabled the controller for it (`controller-root`).
    # Without the probe's `parentmemory` line (an older probe) nothing is
    # claimed about the parent, and the tree reads as uncapped.
    # Only a placed tree counts: a leaf of its own, or the shared one, in a
    # group (or reclaimed) directory. A tree left in the launcher's own
    # cgroup (placement refused) also has a parent with memory files, a
    # systemd slice's.
    let parentName = cgroup.parentDir.extractFilename
    let leafName = cgroup.extractFilename
    let placed = (leafName == SharedLeafName or
      leafName.startsWith(CapLeafPrefix)) and
      (parentName.startsWith(GroupDirPrefix) or
       parentName == ReclaimedDirName)
    if parentMemory == "1" and placed:
      return mclControllerRoot
    if parentMemory in ["0", ""]:
      return mclNone
    return mclUnknown
  if memory != "1":
    return mclUnknown
  let ownLeaf = cgroup.extractFilename.startsWith(CapLeafPrefix)
  if not ownLeaf:
    return (if max == "max": mclController else: mclUnknown)
  if max == "max":
    return mclLeaf
  let capMatches =
    if capBytes == 0'u64: max.len > 0 and max.allCharsInSet(Digits)
    else: max == $capBytes
  if capMatches and oomGroup == "1":
    return mclLimits
  mclUnknown

proc memoryCapConfigProblem*(arms: array[Arm, MemoryCapArm];
                             observed: array[Arm, MemoryCapLevel]): string =
  ## "" when each arm's probe showed the level its configuration names;
  ## otherwise why the gate refuses to run. An ON arm that applies no cap
  ## (the CLI ignores the variable, the cap is off, there is no cgroup
  ## root) is the case this exists for: it would make the arms identical,
  ## and the gate would pass a cost it never measured.
  for arm in Arm:
    if observed[arm] != arms[arm].level:
      return "the " & $arm & " arm (" & MemoryCapEnvVar &
        (if arms[arm].cap == GateDefaultMemoryCap:
          " unset, the default path"
         elif arms[arm].cap.len > 0: "=" & arms[arm].cap
         else: " unset") & (if arms[arm].stage.len > 0: " " &
          MemoryCapStageEnvVar & "=" & arms[arm].stage else: "") &
        ") was configured for the memory cap at '" & $arms[arm].level &
        "' but its launch showed '" & $observed[arm] & "'" &
        (if arm == armOn and observed[arm] == mclNone:
          ": its launches apply no cap, so the comparison would be vacuous"
         elif arms[arm].cap == GateDefaultMemoryCap and
             observed[arm] == mclLeaf:
          ": its launches cap in advisory mode, so the default was " &
            "narrowed (a systemd unit above the root where a kill is " &
            "unsafe; `runquota status` says which) and the unit check's " &
            "kill path is not what would be measured"
         else: "")
  ""

proc envValue(env: openArray[string]; key: string): string =
  ## The value of `key` in a `KEY=VALUE` environment list, or "".
  for entry in env:
    if entry.startsWith(key & "="):
      return entry[key.len + 1 .. ^1]
  ""

proc hostPreloadSet*(): bool =
  ## Whether this host preloads libraries into every program
  ## (`/etc/ld.so.preload` names one): the launchers then keep the fork path,
  ## as under `LD_PRELOAD` (ld.so(8)). Always false off Linux.
  when defined(linux): preloadFileSet("/etc/ld.so.preload")
  else: false

proc memoryCapSpawnPath*(arm: MemoryCapArm; launcherEnv: openArray[string]):
    string =
  ## How the arm's launchers create a placed tree, from the environment
  ## they run with: `clone3` (into its leaf) for every placed tree, capped
  ## or not and at every stage; `fork` (and the child's own join into the
  ## leaf) when `LD_PRELOAD` is set in the launcher's environment, because
  ## a raw clone3 skips the C library's fork handlers that preload shims
  ## rely on. Every arm of the memory-cap switch is placed, so the arm
  ## itself does not change it. Derived, not observed: a kernel or seccomp
  ## filter that refuses clone3 also falls back to fork, which the tree
  ## cannot see from inside.
  discard arm
  if envValue(launcherEnv, "LD_PRELOAD").len > 0 or hostPreloadSet(): "fork"
  else: "clone3"

proc dyldInsertWarning*(gateEnv: openArray[string]): string =
  ## macOS's counterpart of `ldPreloadWarning`: the warning the gate prints
  ## when its own environment sets `DYLD_INSERT_LIBRARIES` (an agent
  ## harness's command-trace shim, for one). Every non-platform process of
  ## both arms then runs with it, which adds a cost the cap did not cause
  ## and can hide one it did. "" when it is not set.
  let inserted = envValue(gateEnv, "DYLD_INSERT_LIBRARIES")
  if inserted.len == 0:
    return ""
  "WARNING: DYLD_INSERT_LIBRARIES is set in the gate's environment (" &
    inserted & "); every process of both arms runs with it, so measure " &
    "outside the session that sets it"

proc ldPreloadWarning*(gateEnv: openArray[string]): string =
  ## The warning the gate prints when its own environment sets
  ## `LD_PRELOAD` (an agent harness's command-trace shim, for one): its
  ## clients inherit it, so their placed trees take the fork path and pay
  ## the migration into their leaf, and a placement or memory-cap verdict
  ## is then a verdict on the fork, not on clone3. "" when it is not set.
  let preload = envValue(gateEnv, "LD_PRELOAD")
  if preload.len == 0:
    return ""
  "WARNING: LD_PRELOAD is set in the gate's environment (" & preload &
    "); the launchers inherit it and create placed trees with the " &
    "ordinary fork instead of clone3, so a placement or memory-cap " &
    "verdict from this run is a verdict on the fork path"

proc nrDyingDescendants*(root: string): int =
  ## `nr_dying_descendants` of `root`'s `cgroup.stat`, -1 when unreadable.
  try:
    for line in readFile(root / "cgroup.stat").splitLines():
      let fields = line.splitWhitespace()
      if fields.len == 2 and fields[0] == "nr_dying_descendants":
        return parseInt(fields[1])
  except IOError, OSError, ValueError:
    discard
  -1

# ---------------------------------------------------------------------------
# The arms' measurement switches
# ---------------------------------------------------------------------------

proc armMeasurements*(measure: string; arm: Arm;
                      baseline: MeasurementSet = {}): MeasurementSet =
  ## OFF: the baseline (nothing by default). ON: the baseline plus every
  ## implemented measurement, or plus only `measure`.
  if arm == armOff:
    return baseline
  if measure == "all":
    return baseline + implementedMeasurements()
  var m: Measurement
  if not parseMeasurementName(measure, m):
    raise newException(ValueError, "unknown measurement '" & measure &
      "'; expected all, " & measurementNames())
  if not measurementRegistry[m].implemented:
    raise newException(CaseUnavailable, "measurement '" & measure &
      "' is not implemented yet, so it has no cost to measure")
  baseline + {m}

const MemoryNeedStored* = true
  ## Whether this tree's daemon stores the need. With a daemon that does not,
  ## no ON arm could show one, and under `--measure=all` the check would refuse
  ## the whole run, the other measurements with it.
  ## `t_overhead_gate_memory_need` fails when this and the store disagree.

proc memoryNeedUnavailable*(cfg: GateConfig): string
  ## Why no tree's need can be read here, or "".

proc memoryNeedLeftOut*(cfg: GateConfig; stored = MemoryNeedStored): string =
  ## Why `--measure=all` runs without `memory-need`, or "" when it takes it
  ## (or is not what is asked for). The report says so
  ## (`capabilityRecords`).
  if cfg.measure != "all" or cfg.switch.len > 0 or cfg.cliOffBin.len > 0 or
      measureMemoryNeed in cfg.baseline:
    return ""
  if not stored:
    return "the store does not keep it yet"
  if cfg.caseName == "reprobuild-64":
    # The engine finishes its actions' leases itself, without the figures. So
    # the ON arm would record no need, and the check before the first round
    # would refuse the whole run.
    return "Reprobuild's engine does not send it yet"
  memoryNeedUnavailable(cfg)

proc armMeasurementSet*(cfg: GateConfig; arm: Arm): MeasurementSet =
  ## The measurements `arm` takes: the measurement under test on top of the
  ## baseline in the ON arm, or, when the gate judges an enforcement switch
  ## (`--switch`) or a launcher build (`--cli-off`), the baseline in both
  ## arms.
  if cfg.switch.len > 0 or cfg.cliOffBin.len > 0:
    return cfg.baseline
  result = armMeasurements(cfg.measure, arm, cfg.baseline)
  if memoryNeedLeftOut(cfg).len > 0:
    result.excl(measureMemoryNeed)
  # The daemon refuses `memory-pressure` off Linux (it reads Linux PSI
  # only), so `--measure=all` there runs without it (`capabilityRecords`).
  if cfg.measure == "all" and memoryPressureRefusal(hostOS).len > 0:
    result.excl(measureMemoryPressure)

proc fleetTable*(owner: string): string
proc fleetShipHostConfig*(owner: string): string

proc armHostConfig*(cfg: GateConfig; arm: Arm; base = ""): string =
  ## The host file of `arm`'s daemon: `base` (a case's own, "" for none),
  ## plus the fleet-ship case's `[fleet]` table when the arm takes
  ## `fleet-ship`. Fleet shipping is on only with that table, so an arm
  ## that takes it without one -- the ON arm under `--measure=all` -- would
  ## run with it off: a daemon whose report is checked against its arm
  ## (`verifyDaemonMeasurements`) is refused, and one whose report is not
  ## would measure less than the arm says.
  ##   tests/integration/t_overhead_gate_all_takes_fleet_ship.nim
  if measureFleetShip notin armMeasurementSet(cfg, arm):
    return base
  let owner =
    when defined(posix): $getuid()
    else: ""
  if base.len == 0: fleetShipHostConfig(owner)
  else: base & "\n" & fleetTable(owner)
proc armSwitchText*(cfg: GateConfig; arm: Arm): string =
  ## `armMeasurementSet` as the switch text the arm's daemon and clients
  ## are given.
  formatMeasurementSwitches(armMeasurementSet(cfg, arm))

proc firstArm*(round: int): Arm =
  ## Which arm a round runs first: OFF in even rounds, ON in odd ones, so an
  ## order effect (a cache warmed by whichever ran first) cancels over pairs
  ## of rounds.
  if round mod 2 == 0: armOff else: armOn

proc notImplemented(): seq[string] =
  for m in Measurement:
    if not measurementRegistry[m].implemented:
      result.add($m)

proc capabilityRecords*(cfg: GateConfig): seq[JsonNode] =
  ## A measurement this OS cannot take is reported as such, in the
  ## report and on stderr, so a verdict for "all" is never read as covering
  ## it. The CPU profile sampler reads the launcher's descendants from
  ## `/proc` on Linux and through libproc on macOS; on any other OS its
  ## switch is inert, so "all" there does not measure it.
  when not (defined(linux) or defined(macosx)):
    result.add(%*{"measurement": "profiles", "os": hostOS,
      "status": "unavailable",
      "reason": "CPU profiles are taken from /proc (Linux) or libproc " &
        "(macOS); the switch is inert on this OS, so no cost was measured " &
        "for it"})
    stderr.writeLine "capability: profiles is unavailable on " & hostOS &
      " (Linux and macOS only); not covered by this verdict"
  let reason = memoryNeedLeftOut(cfg)
  if reason.len > 0:
    result.add(%*{"measurement": $measureMemoryNeed, "os": hostOS,
      "status": "unavailable", "reason": reason})
    stderr.writeLine "capability: " & $measureMemoryNeed &
      " is unavailable: " & reason & "; not covered by this verdict"
  let psiRefusal = memoryPressureRefusal(hostOS)
  if cfg.measure == "all" and psiRefusal.len > 0:
    result.add(%*{"measurement": $measureMemoryPressure, "os": hostOS,
      "status": "unavailable", "reason": psiRefusal})
    stderr.writeLine "capability: " & $measureMemoryPressure &
      " is unavailable: " & psiRefusal & "; not covered by this verdict"

# ---------------------------------------------------------------------------
# Synthetic case
# ---------------------------------------------------------------------------

proc burn*(iterations: int): uint64 =
  ## The synthetic child's work: a xorshift loop the optimiser cannot fold.
  var x = 0x9E3779B97F4A7C15'u64
  for _ in 0 ..< iterations:
    x = x xor (x shl 13)
    x = x xor (x shr 7)
    x = x xor (x shl 17)
  x

proc disturbed*(cfg: GateConfig; round: int; arm: Arm): bool =
  ## Whether the synthetic run of `round`/`arm` is hit by a disturbance: the
  ## arm that runs FIRST in every `disturbanceEvery`-th round, starting with
  ## round 0. A burst of foreign load lands on whatever is running, and the
  ## first run of a round is the one a burst that started between rounds
  ## catches. `disturbanceEvery` should be odd: the first arm alternates
  ## from round to round, so an odd period alternates the disturbed arm too
  ## and the disturbances cancel in the mean while still widening the
  ## interval, as real noise does.
  if cfg.disturbancePercent == 0 or cfg.disturbanceEvery <= 0 or round < 0:
    return false
  round mod cfg.disturbanceEvery == 0 and arm == firstArm(round)

proc syntheticIterations*(cfg: GateConfig; round: int; arm: Arm): int =
  ## The work of one synthetic run: the base, scaled by a disturbance when
  ## one hits it and by the injected overhead in the ON arm.
  var scale = 1.0
  if cfg.disturbed(round, arm):
    scale *= 1 + cfg.disturbancePercent / 100
  if arm == armOn:
    scale *= 1 + cfg.injectPercent / 100
  int(float(cfg.burnIterations) * scale)

proc currentEnv(): seq[string] =
  for key, value in envPairs():
    result.add(key & "=" & value)

proc syntheticCase(cfg: GateConfig; scratch: string): GateCase =
  let self = if cfg.syntheticChild.len > 0: cfg.syntheticChild
             else: getAppFilename()
  let log = scratch / "synthetic.log"
  let env = currentEnv()
  result.name = "synthetic"
  result.run = proc (arm: Arm; round: int): RunCost =
    let iterations = syntheticIterations(cfg, round, arm)
    runMeasured([self, "--synthetic-child=" & $iterations], env, "", log)
  result.stop = proc () = discard
  result.details = %*{
    "burn_iterations": cfg.burnIterations,
    "disturbance_percent": cfg.disturbancePercent,
    "disturbance_every": cfg.disturbanceEvery,
    "inject_percent": cfg.injectPercent,
  }

# ---------------------------------------------------------------------------
# Reprobuild case
# ---------------------------------------------------------------------------

type
  PrivateDaemon* = object
    pid: Pid
    socket: string
    log: string

proc socketPath*(daemon: PrivateDaemon): string =
  ## The daemon's private endpoint, for a client environment (`runEnv`).
  daemon.socket

proc daemonEnv(): seq[string] =
  ## The daemon's environment: this one, minus anything that would point it
  ## at another endpoint or change its lifetime, plus the explicit private
  ## endpoint policy and "stop when the gate exits".
  const isolation = ["RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_ENDPOINT_OWNER_UID",
    "RUNQUOTA_ENDPOINT_GROUP", "RUNQUOTA_SOCKET", "RUNQUOTA_USER_ENDPOINT_DIR",
    "RUNQUOTA_EXIT_WITH_PARENT", "RUNQUOTA_EXIT_WITH_PARENT_PID",
    "RUNQUOTA_MEASUREMENT", "LISTEN_PID", "LISTEN_FDS", "LISTEN_FDNAMES",
    "RUNQUOTA_PROC_ROOT"]
  for key, value in envPairs():
    if key notin isolation:
      result.add(key & "=" & value)
  when not defined(windows):
    # Windows has no `private` endpoint scope; `startDaemon`'s named-pipe
    # socket name already gives each arm's daemon the same isolation this
    # gives on POSIX (`runquota_ipc`: "private RunQuota endpoints require
    # POSIX").
    result.add("RUNQUOTA_ENDPOINT_SCOPE=private")
  result.add("RUNQUOTA_EXIT_WITH_PARENT=1")

proc inspectObservations(socket: string): JsonNode =
  ## Ask the daemon at `socket` for its observation report. Uses a real
  ## Hello exchange: a bare connect-and-close is not a client.
  let previousSocket = getEnv("RUNQUOTA_SOCKET", "")
  let hadScope = existsEnv("RUNQUOTA_ENDPOINT_SCOPE")
  let previousScope = getEnv("RUNQUOTA_ENDPOINT_SCOPE", "")
  putEnv("RUNQUOTA_SOCKET", socket)
  when not defined(windows):
    # No `private` scope on Windows; `socket` is already a named pipe
    # unique to this arm (`startDaemon`), so the default `host` scope gives
    # the same isolation.
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  defer:
    putEnv("RUNQUOTA_SOCKET", previousSocket)
    if hadScope: putEnv("RUNQUOTA_ENDPOINT_SCOPE", previousScope)
    else: delEnv("RUNQUOTA_ENDPOINT_SCOPE")
  var client = connectDefault()
  defer: client.close()
  parseJson(client.inspectionJson("observations"))

proc inspectPressure*(socket: string): JsonNode =
  ## The daemon's `pressure` inspection subject (its `pressure` member), the
  ## same way `inspectObservations` asks for the observation report.
  let previousSocket = getEnv("RUNQUOTA_SOCKET", "")
  let hadScope = existsEnv("RUNQUOTA_ENDPOINT_SCOPE")
  let previousScope = getEnv("RUNQUOTA_ENDPOINT_SCOPE", "")
  putEnv("RUNQUOTA_SOCKET", socket)
  when not defined(windows):
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  defer:
    putEnv("RUNQUOTA_SOCKET", previousSocket)
    if hadScope: putEnv("RUNQUOTA_ENDPOINT_SCOPE", previousScope)
    else: delEnv("RUNQUOTA_ENDPOINT_SCOPE")
  var client = connectDefault()
  defer: client.close()
  parseJson(client.inspectionJson("pressure")){"pressure"}

proc stopDaemon*(daemon: PrivateDaemon) =
  ## Ends a daemon THIS GATE started, by its pid: a soft terminate (SIGTERM
  ## on POSIX; Windows has no softer-than-`TerminateProcess` signal, so
  ## `daemonTerminate`/`daemonKillNow` do the same thing there), then a
  ## hard one if it has not exited within 20 s, and reaps it. A pid of 0
  ## (never started, or already reaped) is nothing to stop. Raises nothing,
  ## so it is safe in a `finally` that must not mask the exception being
  ## propagated.
  if daemon.pid <= 0:
    return
  daemonTerminate(daemon.pid)
  let deadline = getMonoTime() + initDuration(seconds = 20)
  while getMonoTime() < deadline:
    if daemonTryReap(daemon.pid):
      return
    sleep(50)
  daemonKillNow(daemon.pid)
  daemonReapBlocking(daemon.pid)

const DaemonReadyMillis* = 60_000
  ## How long `startDaemon` waits for a daemon to answer by default.

proc startDaemon*(cfg: GateConfig; root: string; arm: Arm; switches: string;
                  readyBudgetMillis = DaemonReadyMillis;
                  extraArgs: seq[string] = @[];
                  hostConfigText = ""): PrivateDaemon =
  ## Starts the arm's private `runquotad` in `root / $arm` and returns it
  ## once it answers an observation inspection, waiting at most
  ## `readyBudgetMillis` (a parameter so a test can drive the real daemon
  ## past its deadline).
  ##
  ## THE HELPER OWNS THE DAEMON UNTIL IT RETURNS. The caller receives the
  ## pid only from the return value, so a daemon this proc has spawned and
  ## then leaves by an exception -- the wait running out while it is still
  ## starting, a refused inspection, or a Defect -- is stopped here, and the
  ## arm directory, which this proc created and only the daemon has used, is
  ## removed. Before this, the wait raised with the daemon still running and
  ## nobody holding its pid; a harness stops every process it starts, on
  ## every exit path. A `finally` guarded by a flag rather than
  ## `except CatchableError`, so a Defect is covered too, and nothing in the
  ## cleanup raises over the exception being propagated.
  let dir = root / $arm
  let createdDir = not dirExists(dir)
  var handedBack = false
  try:
    createDir(dir)
    when defined(windows):
      # Windows has no `private` endpoint scope (`runquota_ipc`: "private
      # RunQuota endpoints require POSIX") -- the transport there is a
      # named pipe under the default `host` scope instead of a filesystem
      # socket, isolated the way `tests/support/windows_daemon_fixture.nim`
      # isolates one: a name no concurrent run collides with.
      result.socket = r"\\.\pipe\runquota-gate-" & $getCurrentProcessId() &
        "-" & $arm & "-" & $getMonoTime().ticks
    else:
      # The daemon refuses an endpoint directory anyone else could enter.
      setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
      result.socket = dir / "rq.sock"
      if result.socket.len > 100:
        raise newException(ValueError, "socket path too long for a Unix " &
          "socket (" & $result.socket.len & " bytes): " & result.socket &
          "; set TMPDIR to a shorter directory")
    result.log = dir / "runquotad.log"
    # Always a file, only the schema for the defaults: a file `--host-config`
    # names must exist.
    writeFile(dir / "host.toml", (if hostConfigText.len > 0: hostConfigText
      else: "schema = \"runquota.host-config.v1\"\n"))
    var args = @[cfg.daemonBin,
      "--socket", result.socket,
      "--host-config", dir / "host.toml",
      "--host-identity-file", dir / "host-id",
      "--observation-db", dir / "observations.sqlite3",
      "--estimate-db", dir / "estimates.sqlite3",
      "--cpu-milli", $cfg.cpuMilli,
      "--memory-bytes", $cfg.memoryBytes,
      "--measurement", switches]
    let pinned = pinnedCpuPressureArgs(dir)
    args.add(pinned)
    # THE I/O PRESSURE INPUT IS PINNED TOO, to the same zero-pressure PSI
    # file (it carries both lines). An arm that takes `io-pressure` reads it
    # in every pass that judges an io-heavy request, at the cost of reading
    # `/proc/pressure/io`, and a busy shared disk cannot hold that arm's
    # actions and pass for overhead.
    # `pinned` is two pairs, the pressure file first and the load file second.
    doAssert pinned[0] == "--cpu-pressure-file"
    args.add(["--io-pressure-file", pinned[1]])
    # And the memory pressure input (`memory-pressure`, read for its `full`
    # line), so a host stalling on memory cannot hold that arm's actions.
    args.add(["--memory-psi-file", pinned[1]])
    args.add(extraArgs)
    # `metrics-export` writes a file only where one is named, and refuses an
    # `=on` that names none; the arm that takes it writes into its own
    # directory, at the daemon's default cadence.
    var parsed: MeasurementSet
    if applyMeasurementSwitches(switches, parsed) == "" and
        measureMetricsExport in parsed:
      args.add(["--metrics-textfile", dir / "runquota.prom"])
    result.pid = spawnChild(args, daemonEnv(), dir, result.log)
    let deadline = getMonoTime() +
      initDuration(milliseconds = readyBudgetMillis)
    var lastError = ""
    while getMonoTime() < deadline:
      if daemonTryReap(result.pid):
        # Reaped here: the pid is no longer this daemon's, and the cleanup
        # below must not signal whatever process reuses it.
        result.pid = 0
        raise newException(OSError, "runquotad (" & $arm & ") exited " &
          "during start-up; log " & result.log & ":\n" & readFile(result.log))
      try:
        discard inspectObservations(result.socket)
        handedBack = true
        return
      except CatchableError as err:
        lastError = err.msg
        sleep(50)
    raise newException(OSError, "runquotad (" & $arm & ") did not answer at " &
      result.socket & " within " & $readyBudgetMillis & " ms: " & lastError)
  finally:
    if not handedBack:
      stopDaemon(result)
      # Reaped now. Should the compiler have built `result` in the caller's
      # own location (a return-value optimisation), the caller must not find
      # this pid there and signal whatever process reuses it.
      result.pid = 0
      if createdDir:
        try: removeDir(dir)
        except CatchableError: discard

proc verifyDaemonMeasurements(daemon: PrivateDaemon; arm: Arm;
                              wanted: MeasurementSet): JsonNode =
  ## The daemon's own account of the measurements it takes must be the
  ## arm's, for every implemented daemon-side measurement.
  let report = inspectObservations(daemon.socket)
  let reported = report{"observations", "measurements"}
  if reported.isNil:
    raise newException(OSError, "runquotad (" & $arm & ") does not report " &
      "its measurements; it predates the measurement switches")
  for m in Measurement:
    let info = measurementRegistry[m]
    if not info.implemented or info.side != measuredByDaemon:
      continue
    let expected = if m in wanted: "on" else: "off"
    let actual = reported{$m}.getStr("")
    if actual != expected:
      raise newException(OSError, "runquotad (" & $arm & ") reports " & $m &
        "=" & actual & ", the arm configured " & expected)
  reported

proc settledDaemonCpuSeconds(pid: Pid): float =
  ## The daemon's CPU once it has finished the work this run gave it.
  ##
  ## THE DAEMON'S TAIL BELONGS TO THE RUN. The build exits once its finishes
  ## are acknowledged, but the daemon writes their rows and republishes their
  ## aggregates on background threads after that. Read at the build's exit,
  ## that tail would land in the window of whichever arm runs next, where
  ## nobody counts it (each arm reads only its own daemon), and the gate
  ## would undercount exactly the cost it exists to find. So the reading is
  ## taken once the daemon's CPU counter has stood still for
  ## `quietMillis`, which is many times the aggregate publisher's cadence;
  ## an idle daemon reaches that at once, so the wait costs nothing in the
  ## OFF arm. A daemon that never goes quiet (it should: the gate's
  ## daemons serve nobody else) is read at `capMillis`, and the run counts
  ## everything it did until then.
  const
    pollMillis = 50
    quietMillis = 500
    capMillis = 10_000
  var last = processCpuSeconds(pid)
  var quietFor = 0
  var waited = 0
  while quietFor < quietMillis and waited < capMillis:
    sleep(pollMillis)
    waited += pollMillis
    let now = processCpuSeconds(pid)
    if now == last:
      quietFor += pollMillis
    else:
      quietFor = 0
      last = now
  last

proc engineHonoursClientSwitch(engine: string): bool =
  ## Whether the engine binary carries the client-side switch's variable
  ## name. An engine built against a RunQuota older than the switches
  ## ignores `RUNQUOTA_MEASUREMENT`, and its ON and OFF arms would take the
  ## same client-side measurements: the gate refuses that rather than
  ## reporting a client-side cost of zero.
  try:
    readFile(engine).contains(measurementEnvVar)
  except IOError:
    false

proc copyFixture(source, dest: string) =
  createDir(dest)
  for kind, path in walkDir(source):
    if kind == pcFile:
      copyFile(path, dest / path.extractFilename)

proc reprobuildEnv*(root: string; arm: Arm; socket, switches: string;
                   memoryCap = ""; cgroupRoot = ""): seq[string] =
  ## The engine's environment. Everything it would share with the user's
  ## own builds -- the build daemon, the stores, the action cache, the
  ## RunQuota endpoint -- is redirected into this arm's scratch.
  ## `memoryCap` is the arm's `RUNQUOTA_MEMORY_CAP`; "" is
  ## `GateNoMemoryCap`, the cap off (see `runEnv`). `cgroupRoot` is the
  ## arm's `RUNQUOTA_CGROUP_ROOT` (Linux, `--switch=memory-cap`: where the
  ## engine places a capped action's memory-only leaf); "" sets none.
  ##
  ## Never inherited: a memory cap or a parent lease from whoever started
  ## the gate. An inherited cap would cap both arms' actions; a parent
  ## lease names a lease of another daemon than the arm's, and an engine
  ## that sees one applies no cap of its own to its actions (it takes them
  ## to be inside a capped tree already).
  const dropped = ["RUNQUOTA_SOCKET", "RUNQUOTA_MEASUREMENT",
    "RUNQUOTA_ENDPOINT_SCOPE", "REPRO_DAEMON", "REPROBUILD_NO_RUNQUOTA",
    "REPROBUILD_AUTO_RUNQUOTA", "REPROBUILD_WORK_ROOT",
    "REPROBUILD_ACTION_CACHE_ROOT", "REPROBUILD_STORE_ROOT",
    "REPRO_STORE_ROOT", "REPRO_LOCAL_STORE", "REPRO_CACHE_DISABLE",
    "RUNQUOTA_PARENT_LEASE", MemoryCapEnvVar, MemoryCapStageEnvVar,
    "RUNQUOTA_CGROUP_ROOT"]
  for key, value in envPairs():
    if key notin dropped:
      result.add(key & "=" & value)
  let dir = root / $arm
  result.add("RUNQUOTA_SOCKET=" & socket)
  if cgroupRoot.len > 0:
    result.add("RUNQUOTA_CGROUP_ROOT=" & cgroupRoot)
  result.add(MemoryCapEnvVar & "=" &
    (if memoryCap.len > 0: memoryCap else: GateNoMemoryCap))
  when not defined(windows):
    result.add("RUNQUOTA_ENDPOINT_SCOPE=private")
  result.add("RUNQUOTA_MEASUREMENT=" & switches)
  # IN-PROCESS. A persistent build daemon keeps the environment it was
  # started with, so the client-side switch would never reach the process
  # that launches the actions; and it would never auto-spawn a daemon of
  # its own, which would leave the arm's daemon unmeasured.
  result.add("REPRO_DAEMON=off")
  result.add("REPROBUILD_AUTO_RUNQUOTA=0")
  result.add("REPRO_CACHE_DISABLE=1")
  result.add("REPROBUILD_WORK_ROOT=" & dir / "work")
  result.add("REPROBUILD_ACTION_CACHE_ROOT=" & dir / "action-cache")
  for key in ["REPROBUILD_STORE_ROOT", "REPRO_STORE_ROOT",
              "REPRO_LOCAL_STORE"]:
    result.add(key & "=" & dir / "store")

const fixtureActionCount = 64
  ## `benchmarks/fixtures/reprobuild-64-actions/repro.nim`'s `actionCount`.

const ReprobuildGateMemoryCap* = "4G"
  ## The ON arm's per-run cap on `reprobuild-64`. Not `GateMemoryCap`: the
  ## cap applies to every action of the build, Reprobuild's own included,
  ## and the interface extraction of the fixture's `repro.nim` (a Nim
  ## compile) peaks at about 1 GiB, which `GateMemoryCap` kills (measured
  ## on m1-mini, 2026-11-29). 4 GiB is applied and never reached.

const reprobuildMemoryCapMarker = "their memory cap: "
  ## Where the engine's build header (`runQuota enforcement: ...`) states
  ## the memory cap its actions ran under.

proc reprobuildMemoryCapState*(log: string): string =
  ## The engine's own statement of the memory cap of the build's actions,
  ## from its build header: "off (...)", "kill at 1G (RUNQUOTA_MEMORY_CAP=1G),
  ## enforced: ...", and so on; "" when the log has no such header (an
  ## engine that predates the cap on Reprobuild's actions).
  for line in log.splitLines():
    let at = line.find(reprobuildMemoryCapMarker)
    if at < 0:
      continue
    var state = line[at + reprobuildMemoryCapMarker.len .. ^1]
    let tail = state.find("; for RunQuota's launchers")
    if tail >= 0:
      state = state[0 ..< tail]
    return state.strip()
  ""

proc reprobuildMemoryCapLevel*(state: string;
                               cap = ReprobuildGateMemoryCap): MemoryCapLevel =
  ## `reprobuildMemoryCapState` classified against the gate's arms (macOS
  ## and Linux):
  ## `mclNone` for a cap that is off; `mclTracked` for kill mode at `cap`, with the engine saying an action ran with it in place
  ## ("enforced", not "will be enforced", which it says before any has);
  ## otherwise `mclUnknown`, which matches no arm: a cap the host file
  ## turned on, another size, advisory mode, a cap not enforced or not
  ## applied, or no statement at all.
  if state == "off" or state.startsWith("off ("):
    return mclNone
  let gateCap = "kill at " & cap & " (" & MemoryCapEnvVar & "=" & cap &
    "), enforced: "
  if state.startsWith(gateCap):
    return mclTracked
  mclUnknown

const GateCgroupPrefix* = "runquota-gate-"
  ## Every cgroup root a gate makes is named `runquota-gate-<pid>.slice` or
  ## `runquota-gate-<pid>-<what>.slice`, `<pid>` being the gate's own, so a
  ## later gate can tell whose it is (`sweepDeadGateCgroups`).

const
  MemoryNeedCap* = "advisory"
    ## Every arm's `RUNQUOTA_MEMORY_CAP` when `memory-need` is under test:
    ## each tree gets a leaf of its own, and nothing is enforced.
  MemoryNeedProbeStatsKey* = "gate.memory-need-probe"
    ## The probe's own command id, so the rounds' key learns nothing from it.
  MemoryNeedProbeBytes* = 64'u64 shl 20
  memoryNeedProbeScript* = "cat /proc/self/cgroup >&2; { head -c 67108864 /dev/zero; sleep 1; } | " &
    "tail -c 67108864 >/dev/null"
    ## Says which cgroup it runs in, then holds 64 MiB for a second: `tail`
    ## keeps the last bytes of a pipe in its own memory until the pipe ends.
  MemoryNeedRoundActions* = 58
    ## How many of a round's 64 actions (`run-64`, `reprobuild-64`) must have
    ## a need of their own. Not all: a launcher that gets no CPU for the length of a short
    ## action never reads it.
  memoryNeedRowsWaitMillis = 15_000
    ## How long the check waits for rows: the daemon writes them on a thread
    ## of its own.
  memoryNeedCaptureOpenMillis = 60_000

type
  MemoryNeedArms* = object
    ## How `memory-need` is laid out over the arms. `active` false: no arm
    ## takes it, and the case places its trees as it otherwise would.
    active*: bool
    wanted*: array[Arm, bool]
    captures*: array[Arm, bool]
      ## The arm's daemon writes rows, so its record can be read back.
    roots*: array[Arm, string]

  MemoryNeedRecord* = object
    ## What an arm's daemon recorded.
    rows*: int
    known*: int
      ## Rows with a need.
    covered*: int
      ## Rows whose need covers the run and reaches the floor.

proc memoryNeedRecord*(exportText: string; floorBytes: uint64;
                       statsKey = ""): MemoryNeedRecord =
  ## The rows in the output of `runquota stats export`, one JSON object a
  ## line (its status goes to stderr, so other lines are skipped); with
  ## `statsKey`, that command's only, without it all but the probe's. A daemon that records no need has rows
  ## without the field.
  for line in exportText.splitLines():
    if not line.startsWith("{"):
      continue
    let row = try: parseJson(line) except ValueError: continue
    let key = row{"command_stats_id"}.getStr("")
    if (if statsKey.len > 0: key != statsKey
        else: key == MemoryNeedProbeStatsKey):
      continue
    if row{"peak_rss_bytes"}.isNil:
      continue
    inc result.rows
    let need = row{"need_bytes"}
    if need.isNil or need.kind != JInt:
      continue
    inc result.known
    let covers = row{"need_covers_run"}
    let coversRun = not covers.isNil and
      ((covers.kind == JBool and covers.getBool()) or
       (covers.kind == JInt and covers.getInt() == 1))
    if coversRun and need.getBiggestInt() >= int64(floorBytes):
      inc result.covered

proc memoryNeedConfigProblem*(arms: MemoryNeedArms;
                              records: array[Arm, MemoryNeedRecord];
                              minCovered: int): string =
  ## "" when each arm's daemon recorded what its configuration names: an arm
  ## that takes `memory-need` at least `minCovered` needs, the other none.
  ## Otherwise why not: arms that both read, or neither, would make the
  ## comparison vacuous.
  for arm in Arm:
    let name = "the " & ($arm).toUpperAscii & " arm"
    if not arms.captures[arm]:
      if arms.wanted[arm]:
        return name & " takes memory-need without capture, so nothing " &
          "shows that it does"
      continue
    let got = records[arm]
    if got.rows == 0:
      return name & "'s daemon recorded no run of the probe"
    if arms.wanted[arm] and got.covered < minCovered:
      return name & " recorded no need (" & $got.covered & " of " &
        $minCovered & " in " & $got.rows & " rows): its launchers read " &
        "nothing, its actions end before the first reading, or its daemon " &
        "does not record it, and the comparison would be vacuous"
    if not arms.wanted[arm] and got.known > 0:
      return name & " recorded a need, so the arms do not differ by it"
  ""

proc gateCgroupRoot(): string
proc removeGateCgroups(root: string)
proc runEnv*(socket, switches, cgroupRoot: string; qos = "";
            memoryCap = MemoryCapArm()): seq[string]
proc waitForCaptureOpen*(socket: string; budgetMillis: int): string

proc memoryNeedRoot(cfg: GateConfig): string =
  ## The gate-owned root the arms' roots are named after, or "".
  if cfg.cgroupParent.len > 0:
    if not dirExists(cfg.cgroupParent):
      return ""
    cfg.cgroupParent / (GateCgroupPrefix & $getCurrentProcessId() & ".slice")
  else:
    gateCgroupRoot()

proc memoryNeedUnavailable*(cfg: GateConfig): string =
  when defined(linux):
    if memoryNeedRoot(cfg).len == 0:
      return "it needs a delegated cgroup v2 subtree for this user, and " &
        "there is none, or the gate itself runs in a limited cgroup"
    # The arms' roots are made beside this one, and have memory files only
    # where their parent enables the controller for its children.
    let controllers = try: readFile(memoryNeedRoot(cfg).parentDir /
        "cgroup.subtree_control")
      except IOError: ""
    if "memory" notin controllers.splitWhitespace():
      return "the cgroup subtree delegated to this user has no memory " &
        "controller"
    var lag = 0'u64
    var unbounded = ""
    if not hostMemoryStatLag(lag, unbounded):
      return unbounded
    ""
  else:
    "a tree's need is read from its Linux cgroup"

proc memoryNeedArms*(cfg: GateConfig): MemoryNeedArms =
  ## `cfg`'s arms, and a cgroup root for each when one takes `memory-need`.
  if cfg.switch.len > 0:
    return     # `parseGateArgs` refuses `memory-need` beside a switch.
  for arm in Arm:
    let taken = armMeasurementSet(cfg, arm)
    result.wanted[arm] = measureMemoryNeed in taken
    result.captures[arm] = measureCapture in taken
    if result.wanted[arm]: result.active = true
  if not result.active:
    return
  let reason = memoryNeedUnavailable(cfg)
  if reason.len > 0:
    raise newException(CaseUnavailable, "memory-need: " & reason)
  for arm in Arm:
    result.roots[arm] = memoryNeedRoot(cfg).changeFileExt("") & "-need-" &
      $arm & ".slice"

proc cap(arms: MemoryNeedArms): MemoryCapArm =
  ## The cap setting of both arms' launchers.
  if arms.active: MemoryCapArm(cap: MemoryNeedCap) else: MemoryCapArm()

proc removeRoots(arms: MemoryNeedArms) =
  for arm in Arm: removeGateCgroups(arms.roots[arm])

proc checkMemoryNeed(arms: MemoryNeedArms; clis: array[Arm, string];
                     daemons: array[Arm, PrivateDaemon];
                     envs: array[Arm, seq[string]]; scratch: string;
                     floorBytes: uint64; statsKey: string; minCovered: int;
                     exercise: proc (arm: Arm) {.closure.}): JsonNode =
  ## THE CONFIGURATION CHECK: `exercise` makes an arm launch something, and
  ## its daemon's rows must show what the arm's configuration names.
  var records: array[Arm, MemoryNeedRecord]
  for arm in Arm:
    if arms.captures[arm]:
      let notOpen = waitForCaptureOpen(daemons[arm].socket,
        memoryNeedCaptureOpenMillis)
      if notOpen.len > 0:
        raise newException(CaseUnavailable, "memory-need configuration " &
          "check: the " & $arm & " arm's daemon: " & notOpen)
    exercise(arm)
    if not arms.captures[arm]:
      continue
    var argv = @[clis[arm], "stats", "export"]
    if statsKey.len > 0: argv.add(statsKey)
    argv.add(["--limit", "500"])
    let log = scratch / ("memory-need-rows-" & $arm & ".log")
    let expected = max(1, minCovered)
    let deadline = getMonoTime() +
      initDuration(milliseconds = memoryNeedRowsWaitMillis)
    while true:
      discard runMeasured(argv, envs[arm], scratch, log)
      records[arm] = memoryNeedRecord(
        (try: readFile(log) except IOError: ""), floorBytes, statsKey)
      # Rows of other launches do not end the wait for the ones that count.
      let there = if arms.wanted[arm]: records[arm].covered
                  else: records[arm].rows
      if there >= expected or getMonoTime() >= deadline:
        break
      sleep(200)
  let problem = memoryNeedConfigProblem(arms, records, minCovered)
  if problem.len > 0:
    raise newException(CaseUnavailable, "memory-need configuration check: " &
      problem)
  result = newJObject()
  for arm in Arm:
    result[$arm] = %*{"taken": arms.wanted[arm],
      "checked": arms.captures[arm], "rows": records[arm].rows,
      "needs": records[arm].known, "covering": records[arm].covered}

proc probeMemoryNeed(arms: MemoryNeedArms; clis: array[Arm, string];
                     daemons: array[Arm, PrivateDaemon];
                     envs: array[Arm, seq[string]]; scratch: string;
                     launcher: openArray[string]): JsonNode =
  ## `checkMemoryNeed` with one launch per arm that holds
  ## `MemoryNeedProbeBytes`, by `launcher`: the CLI verb the case measures,
  ## with its flags. The probe must also have run in a leaf of its own under
  ## its arm's root, in BOTH arms: only then do they differ by the readings
  ## alone.
  let verb = @launcher
  checkMemoryNeed(arms, clis, daemons, envs, scratch, MemoryNeedProbeBytes,
    MemoryNeedProbeStatsKey, 1, proc (arm: Arm) =
      let log = scratch / ("memory-need-probe-" & $arm & ".log")
      let cost = runMeasured(@[clis[arm]] & verb & @["--stats-key",
        MemoryNeedProbeStatsKey, "--", "/bin/sh", "-c",
        memoryNeedProbeScript], envs[arm], scratch, log)
      if cost.exitStatus != 0:
        raise newException(CaseUnavailable, "memory-need probe action " &
          "failed in the " & $arm & " arm (exit " & $cost.exitStatus &
          "); log " & log)
      let root = "0::" & arms.roots[arm]["/sys/fs/cgroup".len .. ^1] & "/"
      var placed = false
      for line in readFile(log).splitLines():
        if line.startsWith(root) and
            line.extractFilename.startsWith(CapLeafPrefix):
          placed = true
      if not placed:
        raise newException(CaseUnavailable, "memory-need configuration " &
          "check: the " & $arm & " arm's probe did not run in a leaf of " &
          "its own under " & arms.roots[arm] & "; log " & log))

proc reprobuildCase(cfg: GateConfig; scratch: string): GateCase =
  let memoryCapOn = isMemoryCapSwitch(cfg.switch)
  if cfg.switch.len > 0 and not memoryCapOn:
    # Reprobuild's per-action launches do not place their trees for CPU or
    # set their priority, so both arms would run the same build and the
    # gate would pass a cost it never measured.
    raise newException(CaseUnavailable, "the reprobuild-64 case cannot " &
      "judge --switch=" & cfg.switch & ": Reprobuild's actions are not " &
      "placed in cgroups or given a priority policy; use --case=run-64")
  # THE MEMORY CAP IS REPROBUILD'S OWN to apply to its actions (each capped
  # action's tree measured by RunQuota's launch library), so this case can
  # judge it, on macOS and Linux. The WHOLE MECHANISM only: Reprobuild's
  # per-action launches have no stages to compare (on Linux a capped action
  # gets a memory-only leaf of its own under the root and an uncapped one
  # stays in the build's cgroup; on macOS the launcher's own readings), so
  # `memory-cap:STAGE` and `memory-cap:default` are refused here. Windows's
  # engine path is untried; it judges the cap with run-64.
  when defined(windows):
    if memoryCapOn:
      raise newException(CaseUnavailable, "the reprobuild-64 case judges " &
        "--switch=memory-cap on macOS and Linux; use --case=run-64")
  if memoryCapOn:
    # An unknown stage, or a stage on macOS, is a usage error, as on run-64.
    discard memoryCapArms(cfg.switch)
  if memoryCapOn and cfg.switch != MemoryCapSwitch:
    raise newException(CaseUnavailable, "the reprobuild-64 case judges " &
      "the whole memory cap (--switch=memory-cap): Reprobuild's per-action " &
      "launches have no stages to compare, and its default path is not the " &
      "launchers' (use --case=run-64 for --switch=" & cfg.switch & ")")
  var memoryArms: array[Arm, MemoryCapArm]
  if memoryCapOn:
    memoryArms = [MemoryCapArm(cap: GateNoMemoryCap, stage: "",
      level: mclNone), MemoryCapArm(cap: ReprobuildGateMemoryCap, stage: "",
      level: mclTracked)]
  let need = memoryNeedArms(cfg)
  if need.active and (cfg.cliBin.len == 0 or not fileExists(cfg.cliBin)):
    raise newException(CaseUnavailable, "memory-need on reprobuild-64 " &
      "reads the arms' rows with the runquota CLI: --cli is missing: '" &
      cfg.cliBin & "'")
  if need.active:
    # An action has a leaf of its own only with a cap mode on.
    for arm in Arm: memoryArms[arm] = need.cap
  # LINUX: each arm's engine gets a gate-owned cgroup root of its own, as
  # run-64's arms do, so a capped action's memory-only leaf is placed (the
  # engine says "not enforced: no cgroup root" without one, and the check
  # refuses the arm). The OFF arm's engine places nothing (its cap is off,
  # so its policy never resolves a root), but every build's header reads
  # the root for its enforcement record, probing the cgroups above it and,
  # with the host file silent, the systemd units: the OFF arm gets a root
  # too, so both arms pay that and differ only by the cap.
  var engineRoots: array[Arm, string]
  when defined(linux):
    if memoryCapOn:
      let gateRoot = gateCgroupRoot()
      if gateRoot.len == 0:
        raise newException(CaseUnavailable, "--switch=memory-cap on " &
          "reprobuild-64 needs a delegated cgroup v2 subtree for this user, " &
          "and there is none")
      for arm in Arm:
        engineRoots[arm] = (gateRoot.changeFileExt("") & "-engine-" & $arm &
          ".slice")
    if need.active:
      engineRoots = need.roots
  for (label, path) in [("runquotad", cfg.daemonBin),
                        ("reprobuild engine", cfg.engineBin)]:
    if path.len == 0 or not fileExists(path):
      raise newException(CaseUnavailable, "the " & label &
        " binary is missing: '" & path & "'")
  if not fileExists(cfg.fixtureDir / "repro.nim"):
    raise newException(CaseUnavailable, "no fixture at " & cfg.fixtureDir)
  let clientSide = block:
    var any = false
    for m in armMeasurementSet(cfg, armOn):
      if measurementRegistry[m].side == measuredByClient:
        any = true
    any
  if clientSide and not engineHonoursClientSwitch(cfg.engineBin):
    raise newException(CaseUnavailable, cfg.engineBin & " does not read " &
      measurementEnvVar & ": it was built against a RunQuota without the " &
      "measurement switches. Rebuild it with RUNQUOTA_SRC pointing at this " &
      "checkout")
  var daemons: array[Arm, PrivateDaemon]
  # THE CASE OWNS ITS DAEMONS UNTIL IT RETURNS. `main` stops a case only
  # once `makeCase` has handed it back, so a failure after the first arm's
  # daemon is up -- the second arm's start-up, a refused measurement check, a
  # fixture copy -- stops every daemon already started before it propagates.
  # An arm that never started holds pid 0, which `stopDaemon` skips.
  # A `defer` (a `finally` over the rest of the proc), so a Defect is
  # covered too.
  var handedBack = false
  defer:
    if not handedBack:
      for arm in Arm:
        stopDaemon(daemons[arm])
      try:
        for arm in Arm: removeGateCgroups(engineRoots[arm])
      except CatchableError: discard
  var reported = newJObject()
  var switches: array[Arm, string]
  var projects: array[Arm, string]
  for arm in Arm:
    switches[arm] = armSwitchText(cfg, arm)
    daemons[arm] = startDaemon(cfg, scratch, arm, switches[arm],
      hostConfigText = armHostConfig(cfg, arm))
    reported[$arm] = verifyDaemonMeasurements(daemons[arm], arm,
      armMeasurementSet(cfg, arm))
    projects[arm] = scratch / $arm / "project"
    copyFixture(cfg.fixtureDir, projects[arm])
  let engine = cfg.engineBin
  # The engine's statement of each arm's cap, from its last round (a ref:
  # the report written after the rounds reads what they left).
  let engineCapStates = newJObject()
  result.name = "reprobuild-64"
  result.run = proc (arm: Arm; round: int): RunCost =
    let daemon = daemons[arm]
    let before = processCpuSeconds(daemon.pid)
    let log = scratch / $arm / "build.log"
    result = runMeasured(
      [engine, "build", "--tool-provisioning=path", "--log=summary"],
      reprobuildEnv(scratch, arm, daemon.socket, switches[arm],
        memoryArms[arm].cap, engineRoots[arm]),
      projects[arm], log)
    let after = settledDaemonCpuSeconds(daemon.pid)
    result.daemonCpuSeconds = after - before
    result.cpuSeconds += result.daemonCpuSeconds
    # A BUILD THAT RAN NOTHING IS NOT A MEASUREMENT. A cache hit, or a
    # recipe that lowered to fewer actions, would compare two cheap runs and
    # call the difference the measurements' cost; the scheduler's own count
    # is the check.
    var ranAll = false
    try:
      ranAll = ("scheduler: actions=" & $fixtureActionCount) in readFile(log)
    except IOError:
      discard
    if result.exitStatus == 0 and not ranAll:
      raise newException(OSError, "the " & $arm & " build (round " &
        $round & ") did not schedule " & $fixtureActionCount &
        " actions; see " & log)
    # THE CONFIGURATION CHECK, EVERY ROUND: the engine's own statement of
    # the cap its actions ran under must be the arm's. An ON arm whose
    # engine ignores the variable, sees a parent lease or failed to put the
    # cap in place, or an OFF arm a host file caps, would make the arms
    # identical, and the gate would pass a cost it never measured.
    if memoryCapOn and result.exitStatus == 0:
      let state =
        try: reprobuildMemoryCapState(readFile(log))
        except IOError: ""
      var observed: array[Arm, MemoryCapLevel] =
        [memoryArms[armOff].level, memoryArms[armOn].level]
      observed[arm] = reprobuildMemoryCapLevel(state)
      let problem = memoryCapConfigProblem(memoryArms, observed)
      if problem.len > 0:
        raise newException(OSError, problem & " (round " & $round &
          "; the engine's build header: '" & state & "'; see " & log & ")")
      engineCapStates[$arm] = %state
      # The header's "enforced" is evidence from the launches themselves:
      # the engine says it only once an action's launch reported its cap in
      # place (before that, "will be enforced", which the check refuses).
      # The leaves cannot be checked after the round: the engine removes
      # its `memory-capped` directory when the build ends.
    if result.exitStatus != 0:
      var tail = ""
      try:
        let lines = readFile(log).splitLines()
        tail = lines[max(0, lines.len - 30) .. ^1].join("\n")
      except IOError:
        discard
      raise newException(OSError, "the " & $arm & " build (round " & $round &
        ") exited " & $result.exitStatus & "; " & log & ":\n" & tail)
  result.stop = proc () =
    for arm in Arm:
      stopDaemon(daemons[arm])
    try:
      for arm in Arm: removeGateCgroups(engineRoots[arm])
    except CatchableError: discard
  result.details = %*{
    "engine": cfg.engineBin,
    "daemon": cfg.daemonBin,
    "fixture": cfg.fixtureDir,
    "cpu_milli": cfg.cpuMilli,
    "memory_bytes": $cfg.memoryBytes,
    "daemon_reported_measurements": reported,
  }
  if need.active:
    # The engine makes the launches, so an unmeasured build per arm is the
    # probe. The engine may lease more than the fixture's actions, so this
    # counts needs, and does not say which action each belongs to.
    let build = result.run
    let details = result.details
    result.prepare = proc () =
      var envs: array[Arm, seq[string]]
      for arm in Arm:
        envs[arm] = runEnv(daemons[arm].socket, switches[arm], "off")
      details["memory_need"] = checkMemoryNeed(need,
        [cfg.cliBin, cfg.cliBin], daemons, envs, scratch, 1'u64, "",
        MemoryNeedRoundActions, proc (arm: Arm) = discard build(arm, -2))
  if memoryCapOn:
    result.details["memory_cap"] = %*{
      "arms": {
        "off": {"cap": memoryArms[armOff].cap,
                "level": $memoryArms[armOff].level},
        "on": {"cap": memoryArms[armOn].cap,
               "level": $memoryArms[armOn].level}},
      "checked": "every round, from the engine's build header",
      "engine_state": engineCapStates,
      "cgroup_root":
        when defined(linux):
          %*{"off": engineRoots[armOff], "on": engineRoots[armOn]}
        else: newJNull()}
  handedBack = true

# ---------------------------------------------------------------------------
# run-64: the same 64 actions, each through `runquota run`
# ---------------------------------------------------------------------------
#
# WHY. Cgroup placement is done by RunQuota's own launchers (`runquota run`,
# `acquire -- CMD`, `jobserver`), not by Reprobuild's per-action launches,
# so the Reprobuild case never exercises it. This case runs the Reprobuild
# fixture's work -- 64 actions of the same shell loop -- with each action
# launched by `runquota run`, all 64 started at once and queued by the arm's
# daemon against the case's budget, so every action pays the whole launcher
# path, placement included when it is on.

const
  run64ActionCount = 64
  run64LoopTurns = 150_000
    ## `benchmarks/fixtures/reprobuild-64-actions/repro.nim`'s `iterations`.
  migrationProbeSamples = 300

proc run64Script*(cli: string; statsKey = ""; turns = run64LoopTurns;
                  ioClass = ""): string =
  ## The driver: start 64 `runquota run` processes, wait for each, fail if
  ## any failed. Each action writes its loop count to `out-N.txt`, which the
  ## case counts and removes after the run. `statsKey` gives every action
  ## that command id (`memory-cap:default`); "" lets each derive its own.
  let keyArgs =
    (if statsKey.len > 0: " --stats-key " & quoteShell(statsKey) else: "") &
    (if ioClass.len > 0: " --io-class " & quoteShell(ioClass) else: "")
  "fail=0; pids=''; i=0; while [ $i -lt " & $run64ActionCount & " ]; do " &
    quoteShell(cli) & " run --width 1 --adapter none" & keyArgs &
    " -- sh -c " &
    quoteShell("j=0; while [ $j -lt " & $turns &
      " ]; do j=$((j+1)); done; echo $j > out-$0.txt") & " $i & " &
    "pids=\"$pids $!\"; i=$((i+1)); done; " &
    "for p in $pids; do wait $p || fail=1; done; exit $fail"

const MigrationProbeGroup* = "migration-probe"
  ## The session group `migrationProbe` places its children in.

when defined(linux):
  proc defaultCgroupRoot(): CgroupRoot =
    ## The root a launcher here would place under by default, resolved as a
    ## launcher would (with the agent session's marker, so a gate run from
    ## an agent session keeps its root), read-only: no manager is asked.
    let own = try: readFile("/proc/self/cgroup") except IOError, OSError: ""
    resolveCgroupRoot("", own, int(getuid()),
      hostSwitchOn = true, agentScope = getEnv(AgentSessionScopeEnvVar).strip(),
      mayAsk = false)

proc gateCgroupRoot(): string =
  ## A gate-owned cgroup root below this user's delegated subtree, beside
  ## `runquota.slice`, or "". cgroup v2 is Linux-only; callers already treat
  ## "" (no root) as a reason to refuse `--switch=cgroups`
  ## (`CaseUnavailable`) or, for `--switch=memory-cap`, as "this OS enforces
  ## the cap by a different mechanism" (Windows: a Job Object). Nothing is
  ## created here. A gate under another limited cgroup would have its
  ## clients' trees held inside that cgroup, not beside `runquota.slice`, so
  ## it gets no root.
  when defined(linux):
    let default = defaultCgroupRoot()
    if not default.usable or default.holder.len > 0:
      return ""
    default.path.parentDir / (GateCgroupPrefix & $getpid() & ".slice")
  else:
    ""

proc gateCgroupOwner*(name: string): int =
  ## The pid in a gate root's name (`GateCgroupPrefix`), or 0 when `name`
  ## is not one.
  if not (name.startsWith(GateCgroupPrefix) and name.endsWith(".slice")):
    return 0
  var digits = 0
  let start = GateCgroupPrefix.len
  while start + digits < name.len and name[start + digits] in Digits:
    inc digits
  if digits == 0 or digits > 9:
    return 0
  let next = name[start + digits]
  if next != '-' and next != '.':
    return 0
  parseInt(name[start ..< start + digits])

proc sweepDeadGateCgroups*(parent: string): seq[string] =
  ## Remove, from `parent`, the gate roots of gate processes that no longer
  ## exist, as a launcher sweeps a dead launcher's cap leaves
  ## (`sweepStaleCapLeaves`): a gate that was killed outright (SIGKILL, a
  ## lost host) never ran its clean-up. Only empty cgroups go, deepest first
  ## -- the kernel refuses a populated one, so a tree still running in a
  ## dead gate's root keeps it -- and only those of a pid that is gone, so a
  ## running gate's root is never taken from under it. Returns the roots
  ## removed. Linux only; elsewhere there is nothing to sweep.
  when defined(linux):
    if parent.len == 0 or not dirExists(parent):
      return
    var stale: seq[string]
    try:
      for kind, name in walkDir(parent, relative = true):
        if kind != pcDir:
          continue
        let pid = gateCgroupOwner(name)
        if pid <= 0 or pid == int(getpid()):
          continue
        if posix.kill(Pid(pid), 0) == 0 or errno != ESRCH:
          continue
        stale.add(parent / name)
    except OSError:
      return
    for root in stale:
      removeEmptyDescendants(root)
      if removeEmptyCgroup(root):
        result.add(root)

proc removeGateCgroups(root: string) =
  ## Remove the gate's root, deepest first. Everything in it is this gate's
  ## (its arms' trees, its probe's children), so whatever is still running
  ## there -- a tree a stopped run's launcher left, which no signal to the
  ## run reached -- is ended first (`cgroup.kill`, Linux 5.14:
  ## https://docs.kernel.org/admin-guide/cgroup-v2.html#core-interface-files).
  ## A cgroup that still cannot be removed is said on stderr, never left
  ## in silence.
  if root.len == 0 or not dirExists(root):
    return
  try:
    writeFile(root / "cgroup.kill", "1")
  except IOError:
    discard
  var dirs: seq[string]
  for path in walkDirRec(root, yieldFilter = {pcDir}, followFilter = {pcDir}):
    dirs.add(path)
  dirs.sort(proc (a, b: string): int = cmp(b.len, a.len))
  dirs.add(root)
  for dir in dirs:
    var removed = false
    for _ in 0 ..< 200:
      if removeEmptyCgroup(dir):
        removed = true
        break
      sleep(50)
    if not removed:
      stderr.writeLine("overhead gate: cannot remove " & dir &
        "; remove it by hand once it is empty")

proc migrationProbe*(root: string): JsonNode =
  ## The migration alone: fork `migrationProbeSamples` children, one at a
  ## time, each writing itself into a gate-owned leaf's `cgroup.procs` and
  ## timing that one write (the step that takes the kernel's cgroup
  ## threadgroup lock for writing), reported to the parent on a pipe.
  ## cgroup v2 is Linux-only; `--switch=cgroups` (this proc's only caller)
  ## already refuses on every other OS for want of a delegated subtree
  ## (`CaseUnavailable`), so the non-Linux arm below should never run --
  ## it exists so the file compiles everywhere, not to be reached.
  when defined(linux):
    let target = targetFor(CgroupRoot(state: crsExplicit, path: root),
      MigrationProbeGroup, sessionPriorityNormal, reclaimed = false)
    var problem = ""
    if not prepareTarget(target, problem):
      raise newException(OSError, "migration probe: " & problem)
    var samples: seq[int64]
    for i in 0 ..< migrationProbeSamples:
      let fd = posix.open(cstring(target.leafPath / "cgroup.procs"),
        O_WRONLY or O_CLOEXEC)
      if fd < 0:
        raise newException(OSError, "migration probe: cannot open the leaf")
      var fds: array[0..1, cint]
      if pipe(fds) != 0:
        raise newException(OSError, "migration probe: pipe")
      let pid = fork()
      if pid == 0:
        let t0 = getMonoTime().ticks
        let ok = posix.write(fd, cstring("0"), 1) == 1
        var elapsed = getMonoTime().ticks - t0
        if not ok: elapsed = -1
        discard posix.write(fds[1], addr elapsed, sizeof(elapsed))
        exitnow(0)
      discard posix.close(fds[1])
      discard posix.close(fd)
      # A stop signal interrupts these waits (`armStopSignals` installs
      # its handler without `SA_RESTART`); the child is quick, so each is
      # retried, and the stop is taken after the child is reaped.
      var elapsed = -1'i64
      while posix.read(fds[0], addr elapsed, sizeof(elapsed)) < 0 and
          errno == EINTR:
        discard
      discard posix.close(fds[0])
      var status: cint
      while waitpid(pid, status, 0) < 0 and errno == EINTR:
        discard
      raiseIfStopped()
      if elapsed < 0:
        raise newException(OSError, "migration probe: a child could not join")
      samples.add(elapsed)
    discard removeEmptyCgroup(target.leafPath)
    discard removeEmptyCgroup(target.dirPath)
    samples.sort()
    var total = 0'i64
    for x in samples: total += x
    proc at(q: float): int64 = samples[min(samples.high, int(q * float(samples.len)))]
    %*{"samples": samples.len, "unit": "microseconds",
       "mean": float(total) / float(samples.len) / 1000.0,
       "median": float(at(0.5)) / 1000.0, "p90": float(at(0.9)) / 1000.0,
       "p99": float(at(0.99)) / 1000.0, "max": float(samples[^1]) / 1000.0}
  else:
    raise newException(OSError,
      "migration probe: cgroup v2 is Linux-only (reached on " & hostOS & ")")

proc runEnv*(socket, switches, cgroupRoot: string; qos = "";
            memoryCap = MemoryCapArm()): seq[string] =
  ## A `runquota run` client's environment for one arm: the arm's daemon,
  ## its measurement switches and its cgroup root, for `--switch=qos` the
  ## macOS priority-policy switch (`RUNQUOTA_QOS`: `off` / `on`), and for
  ## `--switch=memory-cap` the arm's per-run cap and stage; no session
  ## group, parent lease, or memory-cap setting inherited from whoever
  ## started the gate.
  const dropped = ["RUNQUOTA_SOCKET", "RUNQUOTA_MEASUREMENT",
    "RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_CGROUP_ROOT", "RUNQUOTA_QOS",
    "RUNQUOTA_SESSION",
    "RUNQUOTA_SESSION_PRIORITY", "RUNQUOTA_SESSION_CACHE_TTL",
    "RUNQUOTA_PARENT_LEASE", MemoryCapEnvVar, MemoryCapStageEnvVar]
  for key, value in envPairs():
    if key notin dropped:
      result.add(key & "=" & value)
  result.add("RUNQUOTA_SOCKET=" & socket)
  when not defined(windows):
    result.add("RUNQUOTA_ENDPOINT_SCOPE=private")
  result.add("RUNQUOTA_MEASUREMENT=" & switches)
  result.add("RUNQUOTA_CGROUP_ROOT=" & cgroupRoot)
  if qos.len > 0:
    result.add("RUNQUOTA_QOS=" & qos)
  # THE CAP IS OFF UNLESS THE ARM NAMES ONE. It is on by default on Linux
  # and macOS, so leaving the variable unset would put it in both arms of
  # every other switch (`cgroups`, `qos`, `memory-fit`, the baseline) and
  # mix its cost into theirs, which earlier verdicts did not carry.
  # `memory-cap:default`'s ON arm is the exception: it leaves the variable
  # unset, which is the path it measures.
  if memoryCap.cap != GateDefaultMemoryCap:
    result.add(MemoryCapEnvVar & "=" &
      (if memoryCap.cap.len > 0: memoryCap.cap else: GateNoMemoryCap))
  if memoryCap.stage.len > 0:
    result.add(MemoryCapStageEnvVar & "=" & memoryCap.stage)

proc probeMemoryCapLevel*(cli: string; env: seq[string]; dir: string;
                          capBytes = GateMemoryCapBytes):
    tuple[level: MemoryCapLevel, output: string] =
  ## One `runquota run` of `memoryCapProbeScript` in an arm's environment:
  ## the level its tree's cgroup showed, and the probe's output.
  let log = dir / "memory-cap-probe.log"
  let script =
    when defined(macosx): memoryCapProbeScriptMacos else: memoryCapProbeScript
  let cost = runMeasured(memoryCapProbeArgv(cli, script), env, dir, log)
  result.output = try: readFile(log) except IOError, OSError: ""
  result.level =
    when defined(macosx):
      memoryCapProbeLevelMacos(result.output, cost.exitStatus, capBytes)
    else:
      if cost.exitStatus != 0: mclUnknown
      else: memoryCapProbeLevel(result.output, capBytes)

proc winMemoryCapProbeLevel(probeOutput: string; capBytes: uint64):
    MemoryCapLevel =
  ## `serveWinMemCapProbe`'s output, read the way `memoryCapProbeLevel`
  ## reads the Linux probe's: one `key=value` per line.
  var hasLimit = false
  var limitBytes = 0'u64
  var seenHasLimit = false
  for line in probeOutput.splitLines():
    let eq = line.find('=')
    if eq <= 0:
      continue
    let value = line[eq + 1 .. ^1].strip()
    case line[0 ..< eq]
    of "has_limit":
      hasLimit = value == "1"
      seenHasLimit = true
    of "limit_bytes":
      limitBytes = try: parseBiggestUInt(value) except ValueError: 0'u64
    else: discard
  if not seenHasLimit:
    return mclUnknown
  if not hasLimit:
    return mclNone
  if limitBytes == capBytes: mclLimits else: mclUnknown

proc probeMemoryCapLevelWindows(cli, self: string; env: seq[string];
                                dir: string):
    tuple[level: MemoryCapLevel; output: string] =
  ## One `runquota run` of `--win-memcap-probe` in an arm's environment:
  ## the level its own job showed, and the probe's output -- the Windows
  ## sibling of `probeMemoryCapLevel`.
  let log = dir / "memory-cap-probe.log"
  let cost = runMeasured([cli, "run", "--width", "1", "--adapter", "none",
    "--", self, "--win-memcap-probe"], env, dir, log)
  result.output = try: readFile(log) except IOError, OSError: ""
  result.level =
    if cost.exitStatus != 0: mclUnknown
    else: winMemoryCapProbeLevel(result.output, GateMemoryCapBytes)

proc run64RunWindows(cfg: GateConfig; arm: Arm; daemon: PrivateDaemon;
                     env: seq[string]; dir, self: string): RunCost =
  ## `run64CaseWindowsMemoryCap`'s one round: `run64ActionCount` actions,
  ## each this binary's own `--run64-spin` worker launched by `runquota
  ## run`, started together and joined (`process_cost.runMeasuredFanOut`)
  ## -- `run64Script`'s shell `&`/`wait` fan-out, without a POSIX shell.
  var argvs: seq[seq[string]]
  for i in 0 ..< run64ActionCount:
    var argv = @[cfg.cliBin, "run", "--width", "1", "--adapter", "none"]
    if cfg.actionIoClass.len > 0:
      argv.add(["--io-class", cfg.actionIoClass])
    argv.add(["--", self, "--run64-spin", $cfg.actionTurns,
      dir / ("out-" & $i & ".txt")])
    argvs.add(argv)
  let before = processCpuSeconds(daemon.pid)
  # `runMeasuredFanOut` exists on Windows only; this round is reached only
  # from `run64Case`'s Windows branch, and the guard keeps the gate
  # compiling everywhere else.
  when defined(windows):
    result = runMeasuredFanOut(argvs, env, dir, dir)
  else:
    raise newException(OSError, "run64RunWindows is the Windows driver; " &
      "it is never reached on " & hostOS)
  let after = settledDaemonCpuSeconds(daemon.pid)
  result.daemonCpuSeconds = after - before
  result.cpuSeconds += result.daemonCpuSeconds
  var ran = 0
  for kind, path in walkDir(dir):
    if kind == pcFile and path.extractFilename.startsWith("out-"):
      if readFile(path).strip() == $cfg.actionTurns: inc ran
      removeFile(path)
  if result.exitStatus != 0 or ran != run64ActionCount:
    raise newException(OSError, "the " & $arm & " run had " &
      $result.exitStatus & " failing action(s) and " & $ran & " of " &
      $run64ActionCount & " actions done; logs under " & dir)

proc run64CaseWindowsMemoryCap(cfg: GateConfig; scratch: string): GateCase =
  ## `--switch=memory-cap` on Windows. No stages: the mechanism has none --
  ## one job-wide hard limit, set or not, not several cgroup-placement
  ## steps -- so this judges the whole mechanism in one comparison. The OFF
  ## arm sets `RUNQUOTA_MEMORY_CAP=none`; the ON arm sets it to
  ## `GateMemoryCap`, far above what one run-64 action needs, so the cap
  ## applies (`JOB_OBJECT_LIMIT_JOB_MEMORY`) and is never reached -- the
  ## same "applied, never breached" shape the Linux arms use (module
  ## header, THE MEMORY-CAP SWITCH).
  let memoryArms = memoryCapArms(MemoryCapSwitch)
  var daemons: array[Arm, PrivateDaemon]
  var handedBack = false
  defer:
    if not handedBack:
      for arm in Arm: stopDaemon(daemons[arm])
  var switches: array[Arm, string]
  var dirs: array[Arm, string]
  let self = getAppFilename()
  for arm in Arm:
    switches[arm] = armSwitchText(cfg, arm)
    daemons[arm] = startDaemon(cfg, scratch, arm, switches[arm])
    dirs[arm] = scratch / $arm / "work"
    createDir(dirs[arm])
  proc armEnv(arm: Arm): seq[string] =
    runEnv(daemons[arm].socket, switches[arm], "", "", memoryArms[arm])
  # THE MEMORY-CAP CONFIGURATION CHECK, before the first round: as on
  # Linux, each arm's launch must show the level its configuration names,
  # or the run is refused -- never a pass (an ON arm applying no cap would
  # compare two identical arms).
  var observed: array[Arm, MemoryCapLevel]
  var outputs: array[Arm, string]
  for arm in Arm:
    (observed[arm], outputs[arm]) = probeMemoryCapLevelWindows(cfg.cliBin,
      self, armEnv(arm), dirs[arm])
  let problem = memoryCapConfigProblem(memoryArms, observed)
  if problem.len > 0:
    raise newException(CaseUnavailable, "memory-cap configuration check: " &
      problem & "; probe output: off: " &
      outputs[armOff].strip().replace("\n", " ") & " | on: " &
      outputs[armOn].strip().replace("\n", " "))
  result.name = "run-64"
  result.run = proc (arm: Arm; round: int): RunCost =
    try:
      run64RunWindows(cfg, arm, daemons[arm], armEnv(arm), dirs[arm], self)
    except OSError as err:
      raise newException(OSError, "round " & $round & ": " & err.msg)
  result.stop = proc () =
    for arm in Arm: stopDaemon(daemons[arm])
  result.details = %*{
    "cli": cfg.cliBin,
    "daemon": cfg.daemonBin,
    "actions": run64ActionCount,
    "loop_turns_per_action": cfg.actionTurns,
    "action_io_class": cfg.actionIoClass,
    "mechanism": "windows-job-object",
    "memory_cap": {
      "cap": {"off": capReportText(memoryArms[armOff]),
        "on": capReportText(memoryArms[armOn])},
      "observed_has_limit": {"off": $(observed[armOff] != mclNone),
        "on": $(observed[armOn] != mclNone)},
      "probe_output": {"off": outputs[armOff], "on": outputs[armOn]}}}
  handedBack = true

proc run64PosixRound(arm: Arm; round: int; daemon: PrivateDaemon;
                      script: string; env: seq[string]; dir, log: string;
                      turns: int; beforeRun: proc () {.closure.} = nil;
                      afterRun: proc () {.closure.} = nil):
    RunCost =
  ## One POSIX round of the `run-64` workload (`run64Script` under
  ## `/bin/sh`) in one arm: its cost, the arm daemon's CPU until it has
  ## gone quiet included (`settledDaemonCpuSeconds`), and a refusal when any
  ## action failed or did not run. `beforeRun` runs once the daemon's
  ## starting CPU is read, `afterRun` once the workload has exited (even
  ## when the run raised), both before the daemon's settled CPU is read, so
  ## whatever a hook starts or stops in the daemon is counted in this
  ## round. Used by `run-64` and `fleet-ship`.
  let before = processCpuSeconds(daemon.pid)
  if beforeRun != nil:
    beforeRun()
  try:
    result = runMeasured(["/bin/sh", "-c", script], env, dir, log)
  finally:
    if afterRun != nil:
      afterRun()
  let after = settledDaemonCpuSeconds(daemon.pid)
  result.daemonCpuSeconds = after - before
  result.cpuSeconds += result.daemonCpuSeconds
  var ran = 0
  for kind, path in walkDir(dir):
    if kind == pcFile and path.extractFilename.startsWith("out-"):
      if readFile(path).strip() == $turns: inc ran
      removeFile(path)
  if result.exitStatus != 0 or ran != run64ActionCount:
    var tail = ""
    try:
      let lines = readFile(log).splitLines()
      tail = lines[max(0, lines.len - 30) .. ^1].join("\n")
    except IOError:
      discard
    raise newException(OSError, "the " & $arm & " run (round " & $round &
      ") exited " & $result.exitStatus & " with " & $ran & " of " &
      $run64ActionCount & " actions done; " & log & ":\n" & tail)

proc run64Case*(cfg: GateConfig; scratch: string): GateCase =
  for (label, path) in [("runquotad", cfg.daemonBin), ("runquota", cfg.cliBin)]:
    if path.len == 0 or not fileExists(path):
      raise newException(CaseUnavailable, "the " & label &
        " binary is missing: '" & path & "'")
  let memoryCapOn = isMemoryCapSwitch(cfg.switch)
  let memoryFitOn = cfg.switch == MemoryFitSwitch
  if cfg.switch.len > 0 and cfg.switch notin ["cgroups", "qos"] and
      not memoryCapOn and not memoryFitOn:
    raise newException(ValueError, "unknown --switch: " & cfg.switch &
      "; expected cgroups, qos, memory-cap, memory-cap:STAGE, " &
      "memory-cap:default or memory-fit")
  when not (defined(linux) or defined(macosx)):
    if memoryFitOn:
      raise newException(CaseUnavailable, "--switch=memory-fit judges the " &
        "memory-heavy grant rule, which applies on Linux and macOS only, " &
        "and this is " & hostOS)
  when not defined(macosx):
    if cfg.switch == "qos":
      raise newException(CaseUnavailable, "--switch=qos judges the macOS " &
        "priority policy and this is not macOS")
  when not defined(linux):
    if cfg.switch == "cgroups":
      raise newException(CaseUnavailable, "--switch=cgroups judges Linux " &
        "cgroup v2 placement and this is not Linux")
  when defined(windows):
    if memoryCapOn:
      if cfg.switch == MemoryCapSwitch & ":" & MemoryCapDefaultName:
        raise newException(CaseUnavailable, "--switch=" & cfg.switch &
          " is Linux only: it measures the default path's check of the " &
          "systemd units above a cgroup root, and the memory cap is off by " &
          "default on Windows")
      if cfg.switch != MemoryCapSwitch:
        raise newException(CaseUnavailable, "--switch=" & cfg.switch &
          " names a cgroup stage, and Windows's memory cap has none (one " &
          "job-wide limit, not several placement steps); use " &
          "--switch=memory-cap")
      return run64CaseWindowsMemoryCap(cfg, scratch)
  when not defined(linux) and not defined(windows) and
      not defined(macosx):
    if memoryCapOn:
      raise newException(CaseUnavailable, "--switch=memory-cap is " &
        "implemented for Linux, macOS and Windows only, and this is " & hostOS)
  var memoryArms: array[Arm, MemoryCapArm]
  if memoryCapOn:
    memoryArms = memoryCapArms(cfg.switch)   # ValueError: a usage error
  let defaultPath = memoryCapOn and
    memoryArms[armOn].cap == GateDefaultMemoryCap
  if defaultPath:
    # The default path runs only where the host file names no mode; a
    # launch on a host whose file names one applies that mode, and the arm
    # would measure the explicit path instead.
    var problem = ""
    let setting = enforcementMemoryCapSetting(problem)
    if problem.len > 0:
      # Every launcher would fall back to the default and warn in its log;
      # the gate says it once where it is seen.
      stderr.writeLine("overhead gate: warning: cannot read " &
        hostConfigPath & " (" & problem & "); its launchers take the " &
        "memory cap's default, as this arm intends, and each warns so")
    if setting.isSome:
      raise newException(CaseUnavailable, "--switch=" & cfg.switch &
        " measures the memory cap's default, and this host's file (" &
        hostConfigPath & ") sets [enforcement] memoryCap = \"" &
        $setting.get & "\", so no launch here takes the default")
  var cgroupRoots: array[Arm, string] = ["off", "off"]
  var probe = newJNull()
  var placementSpawnPath = ""
    ## `--switch=cgroups`: how the ON arm's launchers create placed trees.
  let gateRoot =
    if cfg.switch == "cgroups" or memoryCapOn: gateCgroupRoot() else: ""
  # The memory-cap switch places BOTH arms, each under a root of its own:
  # the first stage is the memory controller on the root, and a root
  # shared by the arms would give the OFF arm the ON arm's controller.
  let need = memoryNeedArms(cfg)
  if need.active:
    cgroupRoots = need.roots
  var armRoots: array[Arm, string]
  if memoryCapOn and gateRoot.len > 0:
    for arm in Arm:
      armRoots[arm] = gateRoot.changeFileExt("") & "-" & $arm & ".slice"
  var daemons: array[Arm, PrivateDaemon]
  # THE CASE OWNS WHAT IT SET UP UNTIL IT RETURNS: the daemons of the arms
  # already started, and the gate's cgroup root, which the migration probe
  # populates. `main` calls `stop` only on a case `makeCase` handed back, so
  # a failure on the way -- the probe, the second arm's start-up, a work
  # directory -- undoes both here before it propagates.
  # A `defer` (a `finally` over the rest of the proc), so a Defect is
  # covered too; the cleanup raises nothing over the propagating exception.
  var handedBack = false
  defer:
    if not handedBack:
      for arm in Arm:
        stopDaemon(daemons[arm])
      try:
        removeGateCgroups(gateRoot)
        for arm in Arm: removeGateCgroups(armRoots[arm])
        need.removeRoots()
      except CatchableError: discard
  if cfg.switch == "cgroups":
    if gateRoot.len == 0:
      raise newException(CaseUnavailable, "--switch=cgroups needs a " &
        "delegated cgroup v2 subtree for this user, and there is none")
    cgroupRoots[armOn] = gateRoot
    probe = migrationProbe(gateRoot)
    # The ON arm's launchers create their placed trees by clone3, unless
    # they inherit LD_PRELOAD from the gate (then by fork and the
    # migration the probe above times): said, and recorded below.
    let placementWarning = ldPreloadWarning(@["LD_PRELOAD=" &
      getEnv("LD_PRELOAD")])
    if placementWarning.len > 0:
      stderr.writeLine(placementWarning)
    placementSpawnPath =
      if getEnv("LD_PRELOAD").len > 0 or hostPreloadSet(): "fork"
      else: "clone3"
  # macOS has no cgroups: both arms run unplaced, and only the cap differs.
  when defined(linux):
    if memoryCapOn:
      if gateRoot.len == 0:
        raise newException(CaseUnavailable, "--switch=" & cfg.switch &
          " needs a delegated cgroup v2 subtree for this user, and there " &
          "is none")
      cgroupRoots = armRoots
  var switches: array[Arm, string]
  var dirs: array[Arm, string]
  for arm in Arm:
    switches[arm] = armSwitchText(cfg, arm)
    let ioArgs =
      if cfg.actionIoClass.len > 0: @["--io-slots", "64"] else: @[]
    if memoryFitOn:
      daemons[arm] = startDaemon(cfg, scratch, arm, switches[arm],
        extraArgs = memoryFitDaemonArgs(arm) & ioArgs,
        hostConfigText = armHostConfig(cfg, arm, MemoryFitHostConfig))
    else:
      daemons[arm] = startDaemon(cfg, scratch, arm, switches[arm],
        extraArgs = ioArgs, hostConfigText = armHostConfig(cfg, arm))
    dirs[arm] = scratch / $arm / "work"
    createDir(dirs[arm])
  when defined(windows):
    let self = getAppFilename()
  else:
    # The OFF arm's actions use `--cli-off` when it is given (a launcher
    # build A/B); otherwise both arms use the same CLI.
    let scripts: array[Arm, string] = [
      run64Script((if cfg.cliOffBin.len > 0: cfg.cliOffBin else: cfg.cliBin),
        (if defaultPath: Run64DefaultStatsKey else: ""), cfg.actionTurns,
        cfg.actionIoClass),
      run64Script(cfg.cliBin, (if defaultPath: Run64DefaultStatsKey else: ""),
        cfg.actionTurns, cfg.actionIoClass)]
  proc armEnv(arm: Arm): seq[string] =
    runEnv(daemons[arm].socket, switches[arm], cgroupRoots[arm],
      (if cfg.switch == "qos": (if arm == armOn: "on" else: "off") else: ""),
      (if memoryCapOn: memoryArms[arm] else: need.cap))
  # THE MEMORY-CAP CONFIGURATION CHECK, before the first round: each arm's
  # launch must show the level its configuration names, or the run is
  # refused (never a pass).
  var memoryCapJson = newJNull()
  if memoryCapOn:
    var gateEnv: seq[string]
    for key, value in envPairs():
      gateEnv.add(key & "=" & value)
    let warning =
      when defined(macosx): dyldInsertWarning(gateEnv)
      else: ldPreloadWarning(gateEnv)
    if warning.len > 0:
      stderr.writeLine(warning)
    var observed: array[Arm, MemoryCapLevel]
    var outputs: array[Arm, string]
    for arm in Arm:
      (observed[arm], outputs[arm]) = probeMemoryCapLevel(cfg.cliBin,
        armEnv(arm), dirs[arm], armCapBytes(memoryArms[arm]))
    let problem = memoryCapConfigProblem(memoryArms, observed)
    if problem.len > 0:
      raise newException(CaseUnavailable, "memory-cap configuration " &
        "check: " & problem & "; probe output: off: " &
        outputs[armOff].strip().replace("\n", " ") & " | on: " &
        outputs[armOn].strip().replace("\n", " "))
    memoryCapJson = %*{
      "cap": {"off": capReportText(memoryArms[armOff]),
        "on": capReportText(memoryArms[armOn])},
      "stage": {"off": memoryArms[armOff].stage,
        "on": memoryArms[armOn].stage},
      "observed_level": {"off": $observed[armOff], "on": $observed[armOn]},
      "spawn_path":
        when defined(macosx): %*{"off": "fork", "on": "fork"}
        else: %*{
          "off": memoryCapSpawnPath(memoryArms[armOff], armEnv(armOff)),
          "on": memoryCapSpawnPath(memoryArms[armOn], armEnv(armOn))},
      "spawn_path_basis":
        when defined(macosx): "macOS launchers create every tree with fork"
        else: "derived from each arm's stage and its " &
          "launchers' LD_PRELOAD; a kernel that refuses clone3 also falls " &
          "back to fork, which this does not see",
      "warning": warning,
      "nr_dying_descendants":
        when defined(macosx): newJNull()   # no cgroups on macOS
        else: %*{
          "before": {"off": nrDyingDescendants(cgroupRoots[armOff]),
            "on": nrDyingDescendants(cgroupRoots[armOn])},
          "after": {"off": -1, "on": -1}}}
  # THE MEMORY-FIT CONFIGURATION CHECK, before the first round: one probe
  # action per arm, then each daemon's own pressure report must show its
  # arm's configuration, or the run is refused (never a pass).
  var memoryFitJson = newJNull()
  if memoryFitOn:
    var reports: array[Arm, JsonNode]
    for arm in Arm:
      let log = dirs[arm] / "memory-fit-probe.log"
      let cost = runMeasured([cfg.cliBin, "run", "--width", "1", "--adapter",
        "none", "--", "/bin/sh", "-c", "true"], armEnv(arm), dirs[arm], log)
      if cost.exitStatus != 0:
        raise newException(CaseUnavailable, "memory-fit probe action " &
          "failed in the " & $arm & " arm (exit " & $cost.exitStatus &
          "); log " & log)
      reports[arm] = inspectPressure(daemons[arm].socket)
    let problem = memoryFitConfigProblem(reports)
    if problem.len > 0:
      raise newException(CaseUnavailable, "memory-fit configuration " &
        "check: " & problem)
    memoryFitJson = %*{
      "daemon_args": {"off": memoryFitDaemonArgs(armOff),
        "on": memoryFitDaemonArgs(armOn)},
      "host_config": MemoryFitHostConfig,
      "probe_pressure": {"off": reports[armOff], "on": reports[armOn]}}
  let dying = memoryCapJson
  result.name = "run-64"
  result.run = proc (arm: Arm; round: int): RunCost =
    when defined(windows):
      # `run64Script`'s shell `&`/`wait` fan-out has no portable Windows
      # equivalent (there is no `/bin/sh`); `run64RunWindows` is the same
      # driver `run64CaseWindowsMemoryCap` uses, without a POSIX shell
      # (`process_cost.runMeasuredFanOut`). It does its own "ran" counting
      # and raises its own `OSError` on a short or failing round, so this
      # branch only adds the round number to that message.
      try:
        result = run64RunWindows(cfg, arm, daemons[arm], armEnv(arm),
          dirs[arm], self)
      except OSError as err:
        raise newException(OSError, "round " & $round & ": " & err.msg)
      if dying.kind == JObject and
          dying["nr_dying_descendants"].kind == JObject:
        dying["nr_dying_descendants"]["after"][$arm] =
          %nrDyingDescendants(cgroupRoots[arm])
    else:
      result = run64PosixRound(arm, round, daemons[arm], scripts[arm],
        armEnv(arm), dirs[arm], scratch / $arm / "run.log", cfg.actionTurns,
        afterRun = proc () =
          if dying.kind == JObject and
              dying["nr_dying_descendants"].kind == JObject:
            # After the latest run of this arm: the report is built from
            # these details once the rounds end, so it carries the last
            # reading.
            dying["nr_dying_descendants"]["after"][$arm] =
              %nrDyingDescendants(cgroupRoots[arm]))
  result.stop = proc () =
    for arm in Arm:
      stopDaemon(daemons[arm])
    removeGateCgroups(gateRoot)
    for arm in Arm:
      removeGateCgroups(armRoots[arm])
    need.removeRoots()
  result.details = %*{
    "cli": cfg.cliBin,
    "daemon": cfg.daemonBin,
    "actions": run64ActionCount,
    "loop_turns_per_action": cfg.actionTurns,
    "action_io_class": cfg.actionIoClass,
    "cpu_milli": cfg.cpuMilli,
    "cgroup_root": {"off": cgroupRoots[armOff], "on": cgroupRoots[armOn]},
    "cli_off": (if cfg.cliOffBin.len > 0: %cfg.cliOffBin else: newJNull()),
    "migration_probe": probe,
    "migration_probe_basis": "the fork path's own migration, timed alone; " &
      "placed launches take it only without clone3 (with LD_PRELOAD)",
    "placement_spawn_path":
      (if placementSpawnPath.len > 0: %placementSpawnPath else: newJNull()),
    "memory_cap": memoryCapJson,
    "memory_fit": memoryFitJson,
  }
  if need.active:
    let details = result.details
    let round = result.run
    result.prepare = proc () =
      let clis = [(if cfg.cliOffBin.len > 0: cfg.cliOffBin else: cfg.cliBin),
        cfg.cliBin]
      let envs = [armEnv(armOff), armEnv(armOn)]
      details["memory_need"] = probeMemoryNeed(need, clis, daemons, envs,
        scratch, ["run", "--width", "1", "--adapter", "none"])
      # The probe lasts a second. The round's own actions must be long
      # enough to be read as well.
      details["memory_need_round"] = checkMemoryNeed(need, clis, daemons,
        envs, scratch, 1'u64, "", MemoryNeedRoundActions,
        proc (arm: Arm) = discard round(arm, -2))
  handedBack = true

# ---------------------------------------------------------------------------
# fleet-ship: run-64's workload, with the ship journal and a shipper's load
# in the ON arm
# ---------------------------------------------------------------------------
#
# WHAT IS COSTED, AND WHERE. Shipping to the fleet store costs the host in
# two places (docs/database.md, "Shipping to the fleet store"): the journal's
# appends, made by an insert trigger in the daemon writer's own transaction,
# and the export, which the daemon runs when the shipper asks for it
# (`ExportSince`, then `AckExport`). The shipper's own work (compressing
# and POSTing the artifacts) runs at idle priority in a process of its own
# and is not what this case judges; the daemon-side half of it is. So the ON
# arm's daemon has a `[fleet]` table and `fleet-ship=on`, and while its
# workload runs a thread of this gate plays the shipper's part against it at
# the shipper's cadence: export, acknowledge, delete the artifacts. The OFF
# arm's daemon has no `[fleet]` table and `fleet-ship=off`. Capture is on in
# BOTH arms (the journal is kept only where the store is), so the arms differ
# by shipping alone.
#
# THE CADENCE RUNS ON THE ON ARM'S CLOCK. The shipper's timer fires every
# `--fleet-ship-cadence` seconds (30 by default) of the ON arm's run time,
# not of wall time: an export the daemon ran while the OFF arm was being
# measured would fall in nobody's window (each arm reads only its own
# daemon), and the gate would undercount the cost it exists to find. Rounds
# are seconds long, so with the default cadence an export lands in about one
# ON run of every ten or more, which is the same share of a long build a
# real shipper's timer takes. An export in flight when the ON arm's workload
# exits is waited for, and the daemon's CPU is read once it has gone quiet
# after it (`settledDaemonCpuSeconds`), so the whole export is counted in the
# round it started in.

const
  FleetShipCaseName* = "fleet-ship"
  FleetShipDefaultCadenceSeconds* = 30.0
    ## The shipper's cadence (`runquota fleet ship` on a timer).
  FleetShipHub* = "http://127.0.0.1:9"
    ## The ON arm's `[fleet] hub`: a valid loopback hub (the host file
    ## accepts plain http only on loopback) that nothing listens on. Nothing
    ## in this case sends to it; the daemon only needs one configured to
    ## ship.
  FleetShipProbeStatsKey* = "gate.fleet-ship-probe"
    ## The configuration check's probe action's own command id, so the
    ## rounds' key learns nothing from it (`MemoryCapProbeStatsKey`).
  fleetShipProbeWaitMillis = 15_000
    ## How long the configuration check waits for the probe's rows to be
    ## written and exported: the daemon writes them on a drain thread.
  fleetShipCaptureOpenMillis = 60_000
    ## How long the case waits for each arm's store to open (its open-time
    ## check), before refusing the run.
  shipperTickMillis = 50
  shipperMaxBatches = 100
    ## `ExportSince` calls per wake-up at most. Above the shipper's own bound
    ## (20 a run), so a wake-up here drains what the workload wrote since the
    ## last one: every export the cadence owes is counted in this arm.

proc fleetTable*(owner: string): string =
  ## A `[fleet]` table whose `share-owners` names `owner` (the gate's uid),
  ## so the workload's rows are journaled and exported in the service class.
  "[fleet]\nhub = \"" & FleetShipHub & "\"\nshare-owners = [\"" & owner &
    "\"]\n"

proc fleetShipHostConfig*(owner: string): string =
  ## The ON arm's host file: the schema line and `fleetTable`.
  "schema = \"runquota.host-config.v1\"\n\n" & fleetTable(owner)

type
  ShipTotals* = object
    ## What one or more shipper wake-ups exported.
    wakeups*: int
    exports*: int
      ## `ExportSince` calls answered.
    artifacts*: int
    rows*: uint64
    bytes*: uint64
    lastSeq*: uint64
      ## The last `seq` acknowledged; 0 while nothing was.

  ShipperState = object
    ## The shipper thread's state, in shared memory. `socket` and
    ## `cadenceMillis` are written before the thread starts and only read
    ## after; everything else is under `lock`.
    lock: Lock
    thread: Thread[ptr ShipperState]
    started: bool
    socket: string
    cadenceMillis: int64
    active: bool
      ## The ON arm's workload is running: the cadence's clock runs.
    stopping: bool
    activeMillis: int64
      ## ON run time since the last wake-up.
    totals: ShipTotals
    error: string
      ## The first failure; the thread exports nothing after one.

proc add(total: var ShipTotals; more: ShipTotals) =
  total.wakeups += more.wakeups
  total.exports += more.exports
  total.artifacts += more.artifacts
  total.rows += more.rows
  total.bytes += more.bytes
  if more.lastSeq > 0:
    total.lastSeq = more.lastSeq

proc shipOnce*(socket: string): ShipTotals =
  ## One shipper wake-up's daemon-side work, as `runquota fleet ship` does
  ## it: `ExportSince` until nothing remains, each batch acknowledged
  ## (`AckExport`) and its artifacts deleted, without the HTTP between.
  ## The connection is made from the path with the endpoint policy of this
  ## process's environment (`RUNQUOTA_ENDPOINT_SCOPE`), which the case sets
  ## for its whole life. Raises `RunQuotaClientError` on a refusal.
  var client = connect(endpointForPath(socket), "runquota-overhead-gate")
  defer: client.close()
  result.wakeups = 1
  for _ in 0 ..< shipperMaxBatches:
    let answer = client.exportSince()
    inc result.exports
    for artifact in answer.artifacts:
      inc result.artifacts
      result.rows += artifact.rows
      result.bytes += artifact.sizeBytes
      try: removeFile(artifact.path)
      except OSError: discard
    if answer.lastSeq > 0:
      client.ackExport(AckExportMessage(seq: answer.lastSeq))
      result.lastSeq = answer.lastSeq
    if not answer.remaining:
      break

proc shipperLoop(state: ptr ShipperState) {.thread.} =
  ## The shipper's timer: every `cadenceMillis` of ON run time, one
  ## `shipOnce`, holding the lock so that `setShipperActive(false)` waits
  ## for an export in flight. Ticks while the arm is idle advance nothing.
  {.cast(gcsafe).}:
    var last = getMonoTime()
    while true:
      sleep(shipperTickMillis)
      acquire(state.lock)
      try:
        if state.stopping:
          break
        let now = getMonoTime()
        if state.active:
          state.activeMillis += (now - last).inMilliseconds
        last = now
        if state.active and state.error.len == 0 and
            state.activeMillis >= state.cadenceMillis:
          state.activeMillis -= state.cadenceMillis
          try:
            state.totals.add(shipOnce(state.socket))
          except CatchableError as err:
            state.error = err.msg
      finally:
        release(state.lock)

proc stopShipper(state: ptr ShipperState)

proc startShipper(socket: string; cadenceSeconds: float): ptr ShipperState =
  result = createShared(ShipperState)
  initLock(result.lock)
  result.socket = socket
  result.cadenceMillis = max(1'i64, int64(cadenceSeconds * 1000))
  try:
    createThread(result.thread, shipperLoop, result)
  except CatchableError:
    stopShipper(result)
    raise
  result.started = true

proc setShipperActive(state: ptr ShipperState; active: bool) =
  ## Starts or stops the cadence's clock. Stopping waits for an export in
  ## flight, so it is counted in the run that is ending.
  acquire(state.lock)
  state.active = active
  release(state.lock)

proc shipperReport(state: ptr ShipperState): tuple[totals: ShipTotals,
                                                   error: string] =
  acquire(state.lock)
  result = (state.totals, state.error)
  release(state.lock)

proc stopShipper(state: ptr ShipperState) =
  ## Ends the thread and frees its state. Raises nothing; nil is nothing.
  if state == nil:
    return
  if state.started:
    acquire(state.lock)
    state.stopping = true
    release(state.lock)
    joinThread(state.thread)
  deinitLock(state.lock)
  state.socket = ""
  state.error = ""
  freeShared(state)

proc fleetShipConfigProblem*(fleet: array[Arm, JsonNode];
                             probeArtifacts: int): string =
  ## "" when each arm's daemon, after the probe action and (in the ON arm)
  ## one shipper wake-up, reports what its configuration names (its `fleet`
  ## object, what `runquota fleet status --json` prints): the ON arm
  ## configured to ship, the journal on, something exported and acknowledged
  ## and the probe's rows in an artifact; the OFF arm not shipping and its
  ## journal off. Otherwise why not: two arms that both journal, or neither,
  ## would make the comparison vacuous.
  let on = fleet[armOn]
  let off = fleet[armOff]
  if on.isNil or on.kind != JObject:
    return "the ON arm's daemon reports no fleet state (it predates the " &
      "fleet store)"
  if not on{"configured"}.getBool(false):
    return "the ON arm's daemon does not see its [fleet] table (its fleet " &
      "state: " & $on & ")"
  if not on{"fleet_ship"}.getBool(false):
    return "the ON arm's daemon has fleet-ship off (its fleet state: " &
      $on & ")"
  if not on{"journal_on"}.getBool(false):
    return "the ON arm's ship journal is off (its fleet state: " & $on & ")"
  let store = on{"store"}
  if store.isNil or store.kind != JObject:
    return "the ON arm's daemon has no observation store (capture is off), " &
      "so there is nothing to journal (its fleet state: " & $on & ")"
  let exported = store{"last_exported_seq"}.getBiggestInt(0)
  if exported <= 0:
    return "the ON arm's daemon exported nothing after the probe action " &
      "(its fleet state: " & $on & ")"
  if store{"acked_seq"}.getBiggestInt(0) != exported:
    return "the ON arm's export was not acknowledged (its fleet state: " &
      $on & ")"
  if probeArtifacts < 1:
    return "the ON arm's export carried the probe action's rows in no " &
      "artifact, so the workload's owner is not shipped (its fleet state: " &
      $on & ")"
  if off.isNil or off.kind != JObject:
    return "the OFF arm's daemon reports no fleet state"
  if off{"configured"}.getBool(false) or off{"fleet_ship"}.getBool(false) or
      off{"journal_on"}.getBool(false):
    return "the OFF arm's daemon ships or journals (its fleet state: " &
      $off & ")"
  let offStore = off{"store"}
  if not offStore.isNil and offStore.kind == JObject and
      offStore{"last_exported_seq"}.getBiggestInt(0) != 0:
    return "the OFF arm's daemon has exported (its fleet state: " & $off & ")"
  ""

proc requirePosixFanOut(caseName: string) =
  ## The run-64 workload's shell fan-out needs `/bin/sh`; on Windows run-64
  ## has its own driver, which the fleet-ship case does not use.
  when not defined(posix):
    raise newException(CaseUnavailable, "the " & caseName & " case runs " &
      "run-64's POSIX workload (a shell fan-out of `runquota run`), and " &
      "this is " & hostOS)

proc waitForCaptureOpen*(socket: string; budgetMillis: int): string =
  ## "" once the daemon at `socket` reports capture on; otherwise its
  ## `store_status` when `budgetMillis` ran out. A daemon binds its endpoint
  ## BEFORE its store's open-time check ends (`store_status` "verifying"),
  ## and an action run or an export in that window finds no store: the
  ## action is not captured and the export is refused as not ready.
  let deadline = getMonoTime() + initDuration(milliseconds = budgetMillis)
  var status = ""
  while true:
    let observations = inspectObservations(socket){"observations"}
    if not observations.isNil and observations.kind == JObject:
      if observations{"capture_enabled"}.getBool(false):
        return ""
      status = observations{"store_status"}.getStr("")
    if getMonoTime() >= deadline:
      return "capture is not on (store_status '" & status & "')"
    sleep(50)

proc fleetShipCase*(cfg: GateConfig; scratch: string): GateCase =
  requirePosixFanOut(FleetShipCaseName)
  for (label, path) in [("runquotad", cfg.daemonBin), ("runquota", cfg.cliBin)]:
    if path.len == 0 or not fileExists(path):
      raise newException(CaseUnavailable, "the " & label &
        " binary is missing: '" & path & "'")
  let owner =
    when defined(posix): $getuid()
    else: ""
  let hostText = fleetShipHostConfig(owner)
  # THE ENDPOINT POLICY FOR THE CASE'S WHOLE LIFE. The shipper thread
  # connects by the daemon's path, under the policy this process's
  # environment selects, and a variable written by one thread while another
  # reads it is a data race; so the private scope is set here, before the
  # thread exists, and the inspections below (which set and restore it)
  # leave it as it is. Restored when the case stops.
  let hadScope = existsEnv("RUNQUOTA_ENDPOINT_SCOPE")
  let previousScope = getEnv("RUNQUOTA_ENDPOINT_SCOPE", "")
  proc restoreScope() =
    if hadScope: putEnv("RUNQUOTA_ENDPOINT_SCOPE", previousScope)
    else: delEnv("RUNQUOTA_ENDPOINT_SCOPE")
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  var daemons: array[Arm, PrivateDaemon]
  var shipper: ptr ShipperState = nil
  # THE CASE OWNS WHAT IT SET UP UNTIL IT RETURNS (`run64Case`).
  var handedBack = false
  defer:
    if not handedBack:
      stopShipper(shipper)
      for arm in Arm:
        stopDaemon(daemons[arm])
      restoreScope()
  var reported = newJObject()
  var switches: array[Arm, string]
  var dirs: array[Arm, string]
  var scripts: array[Arm, string]
  let ioArgs = if cfg.actionIoClass.len > 0: @["--io-slots", "64"] else: @[]
  for arm in Arm:
    switches[arm] = armSwitchText(cfg, arm)
    daemons[arm] = startDaemon(cfg, scratch, arm, switches[arm],
      extraArgs = ioArgs,
      hostConfigText = (if arm == armOn: hostText else: ""))
    reported[$arm] = verifyDaemonMeasurements(daemons[arm], arm,
      armMeasurementSet(cfg, arm))
    # Capture is on in both arms, and the probe below must be captured.
    let notOpen = waitForCaptureOpen(daemons[arm].socket,
      fleetShipCaptureOpenMillis)
    if notOpen.len > 0:
      raise newException(CaseUnavailable, "fleet-ship configuration " &
        "check: the " & $arm & " arm's daemon: " & notOpen)
    dirs[arm] = scratch / $arm / "work"
    createDir(dirs[arm])
    scripts[arm] = run64Script(cfg.cliBin, "", cfg.actionTurns,
      cfg.actionIoClass)
  proc armEnv(arm: Arm): seq[string] =
    runEnv(daemons[arm].socket, switches[arm], "off")
  # THE CONFIGURATION CHECK, before the first round: one probe action per
  # arm; in the ON arm, shipper wake-ups until its rows are exported (the
  # daemon writes them on a drain thread, so they are not in the store the
  # instant the action ends); then each daemon's fleet state must be its
  # arm's, or the run is refused (never a pass).
  var fleet: array[Arm, JsonNode]
  var probeTotals: ShipTotals
  for arm in Arm:
    let log = dirs[arm] / "fleet-ship-probe.log"
    let cost = runMeasured([cfg.cliBin, "run", "--width", "1", "--adapter",
      "none", "--stats-key", FleetShipProbeStatsKey, "--", "/bin/sh", "-c",
      "true"], armEnv(arm), dirs[arm], log)
    if cost.exitStatus != 0:
      raise newException(CaseUnavailable, "fleet-ship probe action failed " &
        "in the " & $arm & " arm (exit " & $cost.exitStatus & "); log " & log)
    if arm == armOn:
      let deadline = getMonoTime() +
        initDuration(milliseconds = fleetShipProbeWaitMillis)
      while true:
        try:
          probeTotals.add(shipOnce(daemons[arm].socket))
        except CatchableError as err:
          raise newException(CaseUnavailable, "fleet-ship configuration " &
            "check: the ON arm's daemon refused the export: " & err.msg)
        if probeTotals.artifacts > 0 or getMonoTime() >= deadline:
          break
        sleep(100)
    fleet[arm] = inspectObservations(daemons[arm].socket){"observations"}{
      "fleet"}
  let problem = fleetShipConfigProblem(fleet, probeTotals.artifacts)
  if problem.len > 0:
    raise newException(CaseUnavailable, "fleet-ship configuration check: " &
      problem)
  shipper = startShipper(daemons[armOn].socket, cfg.shipCadenceSeconds)
  let shipperJson = %*{
    "cadence_seconds": cfg.shipCadenceSeconds,
    "clock": "the ON arm's run time",
    "wakeups": 0, "exports": 0, "artifacts": 0, "rows": 0, "bytes": 0,
    "last_acked_seq": 0}
  result.name = FleetShipCaseName
  result.run = proc (arm: Arm; round: int): RunCost =
    let log = scratch / $arm / "run.log"
    if arm == armOff:
      return run64PosixRound(arm, round, daemons[arm], scripts[arm],
        armEnv(arm), dirs[arm], log, cfg.actionTurns)
    result = run64PosixRound(arm, round, daemons[arm], scripts[arm],
      armEnv(arm), dirs[arm], log, cfg.actionTurns,
      beforeRun = proc () = setShipperActive(shipper, true),
      afterRun = proc () = setShipperActive(shipper, false))
    let (totals, error) = shipperReport(shipper)
    shipperJson["wakeups"] = %totals.wakeups
    shipperJson["exports"] = %totals.exports
    shipperJson["artifacts"] = %totals.artifacts
    shipperJson["rows"] = %totals.rows
    shipperJson["bytes"] = %totals.bytes
    shipperJson["last_acked_seq"] = %totals.lastSeq
    # A SHIPPER THAT FAILED leaves an ON arm that no longer exports, which
    # is not the configuration being judged: the run is not a measurement.
    if error.len > 0:
      raise newException(OSError, "the fleet-ship shipper failed (round " &
        $round & "): " & error)
  result.stop = proc () =
    stopShipper(shipper)
    shipper = nil
    for arm in Arm:
      stopDaemon(daemons[arm])
    restoreScope()
  result.details = %*{
    "cli": cfg.cliBin,
    "daemon": cfg.daemonBin,
    "actions": run64ActionCount,
    "loop_turns_per_action": cfg.actionTurns,
    "action_io_class": cfg.actionIoClass,
    "cpu_milli": cfg.cpuMilli,
    "daemon_reported_measurements": reported,
    "host_config": {"off": newJNull(), "on": hostText},
    "config_check": {
      "fleet": {"off": fleet[armOff], "on": fleet[armOn]},
      "probe_export": {"exports": probeTotals.exports,
        "artifacts": probeTotals.artifacts, "rows": probeTotals.rows,
        "acked_seq": probeTotals.lastSeq}},
    "shipper": shipperJson,
  }
  handedBack = true

# ---------------------------------------------------------------------------
# cargo-jobserver case
# ---------------------------------------------------------------------------
#
# The requirement's second workload: a wide cargo test under `runquota
# jobserver`. Every round builds and tests, from an empty target directory, a
# workspace of `cargoCrateCount` independent crates that use the standard
# library alone (`writeCargoWorkspace`: no dependency, no registry, cargo
# `--offline` with a `CARGO_HOME` of the arm's own). cargo is a jobserver
# client: the bridge serves it the lease's slots as tokens, and the arm's
# measurement switches reach the bridge, the launching client, as they reach
# `runquota run` in run-64.
#
# CARGO REALLY TOOK ITS TOKENS FROM THE JOBSERVER, in every round, or the
# round is not a measurement (exit 5). The gate's own binary is cargo's
# `RUSTC_WRAPPER` (`serveRustcWrapper`, the same in both arms): it runs the
# real rustc with the real arguments and logs, on the system-wide monotonic
# clock, when each real compile starts and ends. From that log and the
# bridge's `--verbose` lines (`cargoRoundProblem`), a round must show:
#   - the bridge's grant: width W >= 2 and W - 1 tokens served;
#   - every token back at the end ("returned T of T");
#   - every expected compile run;
#   - at most W compiles at once: no more than the lease, so cargo took no
#     job slot from anywhere but this jobserver;
#   - at least 2 at once: cargo ran a job beyond its implicit token, which
#     it can only do by taking a token.
# The width cap alone would pass a cargo that ignored the jobserver and ran
# one job at a time, and concurrency alone would pass a cargo that ran its
# own `-j`. The two bounds together leave only the jobserver.
#
# THE WITNESS IS SHOWN TO SEE OVER-SUBSCRIPTION before the first round (the
# configuration check): the same build with the jobserver removed from
# cargo's environment and `-j cargoCrateCount` must log more than W
# compiles at once. A witness that could never see more than W would make
# the upper bound above vacuous; the case is refused instead (exit 4).
#
# No `sleep` in the wrapper: a sleep would add wall time and no CPU to both
# arms and dilute the wall-time overhead the gate judges. The crates are
# sized (`cargoFunctionsPerCrate`) so that their real compiles overlap.

const
  CargoJobserverCaseName* = "cargo-jobserver"
  cargoCrateCount* = 16
  cargoFunctionsPerCrate* = 2560
    ## Sized for about 10 s per round at width 4, the order of
    ## `reprobuild-64`'s rounds (arch, 2026-12-24, 32 CPUs): 160 functions
    ## gave 1.7 s and 6 CPU-s a round, mostly cargo's own start-up; 960 gave
    ## 4.4 s and 17 CPU-s.
  cargoTestsPerCrate* = 4
  RustcLogEnvVar* = "RUNQUOTA_GATE_RUSTC_LOG"
    ## Set in cargo's environment only: the log `serveRustcWrapper` writes.
  cargoDroppedEnv = ["MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS",
    "RUNQUOTA_JOBSERVER_FIFO", "RUNQUOTA_BRIDGE_LEASE", "RUSTC_WRAPPER",
    "RUSTC_WORKSPACE_WRAPPER", "CARGO_BUILD_RUSTC_WRAPPER",
    "CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER", "CARGO_BUILD_JOBS",
    "CARGO_TARGET_DIR", "CARGO_BUILD_TARGET_DIR", "CARGO_HOME",
    "CARGO_INCREMENTAL", "RUST_TEST_THREADS", "REPRO_CARGO_RECORD",
    RustcLogEnvVar]
    ## Anything from whoever started the gate that would hand cargo another
    ## jobserver, another wrapper, another job count or another directory.

proc cargoCrateSource*(crate, functions, tests: int): string =
  ## One crate's `src/lib.rs`: `functions` integer functions, each a short
  ## loop for the compiler to lower and optimise, and `tests` unit tests
  ## that call every function once. Standard library only.
  result = "#![allow(dead_code)]\n"
  for i in 0 ..< functions:
    result.add "pub fn f" & $i & "(x: u64) -> u64 {\n" &
      "    let mut a = x ^ " & $(crate * 100_000 + i) & ";\n" &
      "    for j in 0..(" & $(i mod 7 + 3) & "u64) {\n" &
      "        a = a.rotate_left(" & $(i mod 31 + 1) &
      ").wrapping_mul(0x9E37_79B9_7F4A_7C15).wrapping_add(j);\n" &
      "    }\n" &
      "    a\n" &
      "}\n"
  result.add "\n#[cfg(test)]\nmod tests {\n    use super::*;\n"
  for t in 0 ..< tests:
    result.add "\n    #[test]\n    fn t" & $t & "() {\n" &
      "        let mut s = " & $t & "u64;\n"
    for i in countup(t, functions - 1, tests):
      result.add "        s = s.wrapping_add(f" & $i & "(s));\n"
    result.add "        std::hint::black_box(s);\n    }\n"
  result.add "}\n"

proc writeCargoWorkspace*(dir: string; crates = cargoCrateCount;
                          functions = cargoFunctionsPerCrate;
                          tests = cargoTestsPerCrate) =
  ## The fixture: a workspace of `crates` independent library crates, none
  ## with a dependency, so every crate's compile can run beside every other.
  createDir(dir)
  var members: seq[string] = @[]
  for k in 0 ..< crates:
    let name = "gate_c" & $k
    members.add "\"" & name & "\""
    createDir(dir / name / "src")
    writeFile(dir / name / "Cargo.toml",
      "[package]\nname = \"" & name & "\"\nversion = \"0.1.0\"\n" &
      "edition = \"2021\"\npublish = false\n\n" &
      "[lib]\npath = \"src/lib.rs\"\ndoctest = false\n\n[dependencies]\n")
    writeFile(dir / name / "src" / "lib.rs",
      cargoCrateSource(k, functions, tests))
  writeFile(dir / "Cargo.toml", "[workspace]\nresolver = \"2\"\n" &
    "members = [" & members.join(", ") & "]\n")

proc isRealCompile*(rustcArgs: openArray[string]): bool =
  ## A compile of a crate, not one of cargo's probes (`rustc -vV`, and the
  ## target-information run, whose crate is named `___`).
  for i in 0 ..< rustcArgs.len - 1:
    if rustcArgs[i] == "--crate-name":
      return rustcArgs[i + 1] != "___"
  false

proc appendRustcMark(log: string; mark: char) =
  ## One short line in append mode: one `write`, so the lines of concurrent
  ## compiles do not interleave.
  let f = open(log, fmAppend)
  try:
    f.write(mark & " " & $getMonoTime().ticks & "\n")
  finally:
    f.close()

proc serveRustcWrapper*(args: openArray[string]; status: var int): bool =
  ## If invoked as cargo's `RUSTC_WRAPPER` (`RUNQUOTA_GATE_RUSTC_LOG` set,
  ## and cargo's `<rustc> ARGS...` as the arguments), run the real rustc
  ## with the real arguments, log `+ ticks` / `- ticks` around a real
  ## compile, set `status` to rustc's exit status and return true.
  let log = getEnv(RustcLogEnvVar)
  if log.len == 0 or args.len == 0 or
      not args[0].extractFilename.startsWith("rustc"):
    return false
  let compile = isRealCompile(args[1 .. ^1])
  if compile:
    appendRustcMark(log, '+')
  let child = osproc.startProcess(args[0], args = args[1 .. ^1],
    options = {poParentStreams, poUsePath})
  status = child.waitForExit()
  child.close()
  if compile:
    appendRustcMark(log, '-')
  true

proc rustcConcurrency*(logText: string): tuple[peak, jobs: int] =
  ## The deepest overlap of the logged compiles. An end sorts before a start
  ## on a tie, so back-to-back compiles do not count as overlapping.
  var events: seq[(int64, int)] = @[]
  for line in logText.splitLines():
    let parts = line.splitWhitespace()
    if parts.len != 2: continue
    let stamp = try: parseBiggestInt(parts[1]) except ValueError: continue
    if parts[0] == "+":
      events.add((int64(stamp), 1))
      inc result.jobs
    elif parts[0] == "-":
      events.add((int64(stamp), -1))
  events.sort(proc (a, b: (int64, int)): int =
    if a[0] != b[0]: cmp(a[0], b[0]) else: cmp(a[1], b[1]))
  var depth = 0
  for (_, delta) in events:
    depth += delta
    result.peak = max(result.peak, depth)

type
  BridgeTokens* = object
    width*: int      ## the lease's width, 0 when the grant line is missing
    served*: int     ## tokens served at the grant
    returned*: int   ## tokens back at the end, -1 when the line is missing
    returnedOf*: int

proc bridgeTokens*(bridgeLog: string): BridgeTokens =
  ## The bridge's `--verbose` lines: `runquota jobserver: lease ID width W,
  ## S tokens at FIFO: COMMAND` and `runquota jobserver: returned R of S
  ## tokens`.
  result.returned = -1
  for line in bridgeLog.splitLines():
    const grant = "runquota jobserver: lease "
    const back = "runquota jobserver: returned "
    if line.startsWith(grant):
      let words = line[grant.len .. ^1].splitWhitespace()
      # ID width W, S tokens ...
      if words.len >= 5 and words[1] == "width" and words[4].startsWith("tokens"):
        try:
          result.width = parseInt(words[2].strip(chars = {','}))
          result.served = parseInt(words[3])
        except ValueError:
          discard
    elif line.startsWith(back):
      let words = line[back.len .. ^1].splitWhitespace()
      # R of S tokens
      if words.len >= 4 and words[1] == "of":
        try:
          result.returned = parseInt(words[0])
          result.returnedOf = parseInt(words[2])
        except ValueError:
          discard

proc cargoRoundProblem*(tokens: BridgeTokens; compiles: tuple[peak, jobs: int];
                        expectedJobs: int): string =
  ## "" when a round shows that cargo took its job slots from the bridge's
  ## jobserver and from nowhere else (the case header); otherwise what is
  ## missing.
  if tokens.width < 2:
    return "the bridge reported no grant of two or more slots (width " &
      $tokens.width & "); a one-slot lease serves no token to take"
  if tokens.served != tokens.width - 1:
    return "the bridge served " & $tokens.served & " tokens for width " &
      $tokens.width & ", not " & $(tokens.width - 1)
  if tokens.returned < 0:
    return "the bridge did not report its tokens returned"
  if tokens.returned != tokens.returnedOf:
    return "the bridge got " & $tokens.returned & " of " &
      $tokens.returnedOf & " tokens back"
  if compiles.jobs != expectedJobs:
    return $compiles.jobs & " compiles logged, " & $expectedJobs & " expected"
  if compiles.peak > tokens.width:
    return $compiles.peak & " compiles ran at once under a " &
      $tokens.width & "-slot lease: cargo took job slots from somewhere " &
      "other than the bridge's jobserver"
  if compiles.peak < 2:
    return "at most one compile ran at a time: cargo never took a token " &
      "from the bridge's jobserver"
  ""

proc cargoEnv*(base: openArray[string]; armDir, wrapper: string):
    seq[string] =
  ## cargo's environment in one arm: `base` (the arm's client environment)
  ## without anything in `cargoDroppedEnv`, plus the wrapper, its log and
  ## the arm's own cargo home and target directory.
  for entry in base:
    let eq = entry.find('=')
    let key = if eq < 0: entry else: entry[0 ..< eq]
    if key notin cargoDroppedEnv:
      result.add(entry)
  result.add("RUSTC_WRAPPER=" & wrapper)
  result.add(RustcLogEnvVar & "=" & armDir / "rustc.log")
  result.add("CARGO_HOME=" & armDir / "cargo-home")
  result.add("CARGO_TARGET_DIR=" & armDir / "target")
  result.add("CARGO_INCREMENTAL=0")
  result.add("CARGO_TERM_COLOR=never")
  # The test binaries run one after another (cargo's order) and each on
  # one thread, so the test phase never runs wider than the lease either.
  result.add("RUST_TEST_THREADS=1")
  # Reprobuild's cargo shim, if one is reached, records nothing.
  result.add("REPRO_CARGO_RECORD=0")

proc findRealCargo*(): string =
  ## The first `cargo` on PATH that is not Reprobuild's recording shim
  ## (`libexec/repro-cargo-shim/cargo`, which the development shell puts
  ## first on Linux): the gate measures cargo, not the shim.
  for dir in getEnv("PATH").split(PathSep):
    if dir.len == 0 or dir.extractFilename == "repro-cargo-shim":
      continue
    let candidate = dir / addFileExt("cargo", ExeExt)
    if fileExists(candidate):
      return candidate
  ""

proc toolVersion(tool: string): string =
  try:
    let (output, code) = osproc.execCmdEx(quoteShell(tool) & " --version")
    if code == 0: output.strip() else: ""
  except OSError:
    ""

proc cargoCase*(cfg: GateConfig; scratch: string): GateCase =
  requirePosixFanOut(CargoJobserverCaseName)
  for (label, path) in [("runquotad", cfg.daemonBin), ("runquota", cfg.cliBin)]:
    if path.len == 0 or not fileExists(path):
      raise newException(CaseUnavailable, "the " & label &
        " binary is missing: '" & path & "'")
  let cargo = if cfg.cargoBin.len > 0: cfg.cargoBin else: findRealCargo()
  if cargo.len == 0 or not fileExists(cargo):
    raise newException(CaseUnavailable, "no cargo (it is in the " &
      "development shell; or name one with --cargo): '" & cargo & "'")
  let rustcVersion = toolVersion("rustc")
  if rustcVersion.len == 0:
    raise newException(CaseUnavailable, "no rustc on PATH (it is in the " &
      "development shell)")
  let width = cfg.cpuMilli div 1000
  if width < 2:
    raise newException(ValueError, "--case=" & CargoJobserverCaseName &
      " needs --cpu-milli of 2000 or more: a one-slot lease serves no " &
      "token, and the case could not show that cargo takes one")
  let wrapper = getAppFilename()
  let need = memoryNeedArms(cfg)
  var daemons: array[Arm, PrivateDaemon]
  # THE CASE OWNS WHAT IT SET UP UNTIL IT RETURNS (`run64Case`).
  var handedBack = false
  defer:
    if not handedBack:
      for arm in Arm:
        stopDaemon(daemons[arm])
      try: need.removeRoots()
      except CatchableError: discard
  var reported = newJObject()
  var switches: array[Arm, string]
  var dirs: array[Arm, string]
  var workspaces: array[Arm, string]
  # An arm that takes fleet-ship gets the [fleet] table (`armHostConfig`).
  var hostConfigs: array[Arm, string]
  for arm in Arm:
    switches[arm] = armSwitchText(cfg, arm)
    let wanted = armMeasurementSet(cfg, arm)
    hostConfigs[arm] = armHostConfig(cfg, arm)
    daemons[arm] = startDaemon(cfg, scratch, arm, switches[arm],
      hostConfigText = hostConfigs[arm])
    reported[$arm] = verifyDaemonMeasurements(daemons[arm], arm, wanted)
    dirs[arm] = scratch / $arm
    workspaces[arm] = dirs[arm] / "workspace"
    writeCargoWorkspace(workspaces[arm])
  proc armEnv(arm: Arm): seq[string] =
    cargoEnv(runEnv(daemons[arm].socket, switches[arm],
      (if need.active: need.roots[arm] else: "off"),
      memoryCap = need.cap), dirs[arm], wrapper)
  let argv = @[cfg.cliBin, "jobserver", "--width", $width, "--verbose",
    "--", cargo, "test", "--offline", "--workspace"]
  proc resetArm(arm: Arm) =
    removeDir(dirs[arm] / "target")
    removeFile(dirs[arm] / "rustc.log")
  proc rustcLogText(arm: Arm): string =
    let path = dirs[arm] / "rustc.log"
    if fileExists(path): readFile(path) else: ""
  # THE CONFIGURATION CHECK, before the first round.
  # 1. The witness sees over-subscription: the jobserver removed from
  #    cargo's environment, its own `-j cargoCrateCount`, no bridge.
  let controlLog = dirs[armOff] / "negative-control.log"
  resetArm(armOff)
  let control = runMeasured(@[cargo, "test", "--offline", "--workspace",
    "--no-run", "-j", $cargoCrateCount], armEnv(armOff), workspaces[armOff],
    controlLog)
  let controlCompiles = rustcConcurrency(rustcLogText(armOff))
  if control.exitStatus != 0:
    raise newException(CaseUnavailable, "cargo-jobserver configuration " &
      "check: the negative control's build failed (exit " &
      $control.exitStatus & "); log " & controlLog)
  if controlCompiles.peak <= width:
    raise newException(CaseUnavailable, "cargo-jobserver configuration " &
      "check: with the jobserver removed and -j " & $cargoCrateCount &
      ", the witness saw at most " & $controlCompiles.peak &
      " compiles at once, not more than the lease's " & $width &
      "; it could not tell a cargo that ignores the jobserver from one " &
      "that takes its tokens, so the case would pass vacuously")
  # 2. One unmeasured round per arm: it must pass the round's own check,
  #    and it fixes the number of compiles a round runs.
  var expectedJobs = -1
  var probes = newJObject()
  for arm in Arm:
    resetArm(arm)
    let log = dirs[arm] / "probe.log"
    let probe = runMeasured(argv, armEnv(arm), workspaces[arm], log)
    let compiles = rustcConcurrency(rustcLogText(arm))
    let tokens = bridgeTokens(readFile(log))
    if probe.exitStatus != 0:
      raise newException(CaseUnavailable, "cargo-jobserver configuration " &
        "check: the " & $arm & " arm's probe build exited " &
        $probe.exitStatus & "; log " & log)
    if expectedJobs < 0:
      expectedJobs = compiles.jobs
    let problem = cargoRoundProblem(tokens, compiles, expectedJobs)
    if problem.len > 0:
      raise newException(CaseUnavailable, "cargo-jobserver configuration " &
        "check, the " & $arm & " arm's probe: " & problem & "; log " & log)
    probes[$arm] = %*{"width": tokens.width, "tokens": tokens.served,
      "compiles": compiles.jobs, "peak_compiles": compiles.peak,
      "wall_seconds": probe.wallSeconds}
  if expectedJobs < cargoCrateCount:
    raise newException(CaseUnavailable, "cargo-jobserver configuration " &
      "check: a round logs " & $expectedJobs & " compiles, fewer than the " &
      $cargoCrateCount & " crates")
  var peaks = newJObject()
  for arm in Arm:
    peaks[$arm] = newJArray()
  result.name = CargoJobserverCaseName
  result.run = proc (arm: Arm; round: int): RunCost =
    resetArm(arm)
    let log = dirs[arm] / "run.log"
    let before = processCpuSeconds(daemons[arm].pid)
    result = runMeasured(argv, armEnv(arm), workspaces[arm], log)
    let after = settledDaemonCpuSeconds(daemons[arm].pid)
    result.daemonCpuSeconds = after - before
    result.cpuSeconds += result.daemonCpuSeconds
    let compiles = rustcConcurrency(rustcLogText(arm))
    let tokens = bridgeTokens(readFile(log))
    var problem =
      if result.exitStatus != 0: "the build exited " & $result.exitStatus
      else: cargoRoundProblem(tokens, compiles, expectedJobs)
    if problem.len > 0:
      raise newException(OSError, "the " & $arm & " run (round " & $round &
        "): " & problem & "; log " & log)
    peaks[$arm].add(%compiles.peak)
  result.stop = proc () =
    for arm in Arm:
      stopDaemon(daemons[arm])
    need.removeRoots()
  result.details = %*{
    "cli": cfg.cliBin,
    "daemon": cfg.daemonBin,
    "cargo": cargo,
    "cargo_version": toolVersion(cargo),
    "rustc_version": rustcVersion,
    "crates": cargoCrateCount,
    "functions_per_crate": cargoFunctionsPerCrate,
    "tests_per_crate": cargoTestsPerCrate,
    "dependencies": 0,
    "width": width,
    "compiles_per_round": expectedJobs,
    "cpu_milli": cfg.cpuMilli,
    "daemon_reported_measurements": reported,
    "host_config": {"off": hostConfigs[armOff], "on": hostConfigs[armOn]},
    "config_check": {
      "negative_control": {"jobs_flag": cargoCrateCount,
        "peak_compiles": controlCompiles.peak,
        "compiles": controlCompiles.jobs},
      "probes": probes},
    "peak_compiles_per_round": peaks,
  }
  if need.active:
    let details = result.details
    result.prepare = proc () =
      details["memory_need"] = probeMemoryNeed(need,
        [cfg.cliBin, cfg.cliBin], daemons, [armEnv(armOff), armEnv(armOn)],
        scratch, ["jobserver", "--width", $width])
  handedBack = true

# ---------------------------------------------------------------------------
# The loop
# ---------------------------------------------------------------------------

proc estimateJson(e: MetricEstimate): JsonNode =
  %*{"rounds": e.rounds, "overhead": e.overhead, "lower": e.lower,
     "upper": e.upper, "half_width": e.halfWidth}

proc runGate*(cfg: GateConfig; gateCase: GateCase;
              progress = true): GateResult =
  ## Run interleaved rounds of `gateCase` until `decide` stops, a warm-up
  ## pair first (discarded: the first build of each arm compiles and caches
  ## what every later one reuses).
  let started = getMonoTime()
  let loadStart = loadAverage()
  let psiStart = cpuPressureSomeAvg10()
  if gateCase.prepare != nil:
    gateCase.prepare()
  discard gateCase.run(armOff, -1)
  discard gateCase.run(armOn, -1)
  var rounds: seq[RoundSample]
  var daemonCpu: seq[tuple[off, on: float]]
  var decision: GateDecision
  while true:
    raiseIfStopped()
    var costs: array[Arm, RunCost]
    let first = firstArm(rounds.len)
    let order = [first, (if first == armOff: armOn else: armOff)]
    for arm in order:
      costs[arm] = gateCase.run(arm, rounds.len)
    rounds.add(RoundSample(
      offWall: costs[armOff].wallSeconds, onWall: costs[armOn].wallSeconds,
      offCpu: costs[armOff].cpuSeconds, onCpu: costs[armOn].cpuSeconds))
    daemonCpu.add((off: costs[armOff].daemonCpuSeconds,
      on: costs[armOn].daemonCpuSeconds))
    let elapsed = float((getMonoTime() - started).inMilliseconds) / 1000
    let exhausted = rounds.len >= cfg.policy.maxRounds or
      (cfg.maxSeconds > 0 and elapsed >= cfg.maxSeconds)
    decision = decide(rounds, cfg.policy, exhausted)
    if progress and (rounds.len mod 10 == 0 or
        decision.verdict != verdictContinue):
      let w = decision.estimates[metricWall]
      let c = decision.estimates[metricCpu]
      stderr.writeLine("round " & $rounds.len & ": wall " &
        formatFloat(w.overhead * 100, ffDecimal, 2) & "% +-" &
        formatFloat(w.halfWidth * 100, ffDecimal, 2) & ", cpu " &
        formatFloat(c.overhead * 100, ffDecimal, 2) & "% +-" &
        formatFloat(c.halfWidth * 100, ffDecimal, 2))
    if decision.verdict != verdictContinue:
      break
  result.decision = decision
  result.rounds = rounds
  result.elapsedSeconds =
    float((getMonoTime() - started).inMilliseconds) / 1000
  var roundsJson = newJArray()
  for i, r in rounds:
    roundsJson.add(%*{"off_wall": r.offWall, "on_wall": r.onWall,
      "off_cpu": r.offCpu, "on_cpu": r.onCpu,
      "off_daemon_cpu": daemonCpu[i].off,
      "on_daemon_cpu": daemonCpu[i].on})
  result.report = %*{
    "gate": "runquota-measurement-overhead",
    "case": gateCase.name,
    "verdict": $decision.verdict,
    "reason": decision.reason,
    "wall": estimateJson(decision.estimates[metricWall]),
    "cpu": estimateJson(decision.estimates[metricCpu]),
    "policy": {"budget": cfg.policy.budget,
      "precision_half_width": cfg.policy.precision,
      "confidence": cfg.policy.confidence,
      "min_rounds": cfg.policy.minRounds,
      "max_rounds": cfg.policy.maxRounds,
      "max_seconds": cfg.maxSeconds},
    "measure": cfg.measure,
    "baseline": formatMeasurementSwitches(cfg.baseline),
    "switch": cfg.switch,
    "switches": {
      "off": armSwitchText(cfg, armOff),
      "on": armSwitchText(cfg, armOn)},
    "not_implemented_not_measured": notImplemented(),
    "capabilities": capabilityRecords(cfg),
    "host": {"cpus": countProcessors(), "os": hostOS, "arch": hostCPU,
      "load_start": loadStart, "load_end": loadAverage(),
      "cpu_psi_some_avg10_start": psiStart,
      "cpu_psi_some_avg10_end": cpuPressureSomeAvg10()},
    "started_unix": unixNow(),
    "elapsed_seconds": result.elapsedSeconds,
    "case_details": gateCase.details,
    "rounds": roundsJson,
  }

proc exitStatusFor*(verdict: GateVerdict): int =
  case verdict
  of verdictPass: exitPass
  of verdictFail: exitFail
  of verdictInconclusive, verdictContinue: exitInconclusive

# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------

const usageText = """
runquota_overhead_gate --case=reprobuild-64|run-64|fleet-ship|cargo-jobserver|synthetic [options]

  --measure=all|NAME          ON arm: every implemented measurement, or one
  --baseline=NAME[,NAME...]   on in BOTH arms (e.g. capture, under which
                              ambient-sampling has a store to write to;
                              memory-need requires it)
  --switch=cgroups|qos        judge an ENFORCEMENT switch instead: the arms
                              differ only by the client's RUNQUOTA_CGROUP_ROOT
                              (off / a gate-owned root), or, for qos (macOS),
                              by its RUNQUOTA_QOS (off / on); run-64 only
  --switch=memory-cap[:STAGE] judge the memory cap (Linux, macOS and
                              Windows) on run-64; plain memory-cap also on
                              reprobuild-64 (below). Linux: placement on in both
                              arms, the whole mechanism against none, or
                              STAGE (controller-root|controller|limits|classify)
                              against the stage before it (controller-root
                              and controller against none), or :default
                              (Linux): RUNQUOTA_MEMORY_CAP unset in the ON
                              arm, the default narrowed per launch through
                              the cached systemd-unit check, against none,
                              both arms under one --stats-key. Windows has no
                              stages (one job-wide limit, not several
                              placement steps): :STAGE is refused, and the
                              plain switch judges the whole mechanism
                              against none, the same as Linux's own plain
                              switch. macOS: plain memory-cap only, on
                              run-64 or reprobuild-64. reprobuild-64 takes
                              plain memory-cap on macOS and Linux (the
                              engine's own actions capped, checked every
                              round from its build header; on Linux each
                              arm's engine has a gate-owned cgroup root)
  --budget-percent=1          allowed overhead
  --precision-percent=0.5     required 95% interval half-width
  --min-rounds=10 --max-rounds=200 --max-minutes=90
  --out=PATH                  also write the JSON report here
  --keep-scratch              keep the scratch directory

  reprobuild-64:
    --daemon=PATH --engine=PATH --fixture=DIR
    --cli=PATH       reads the rows back; needed when memory-need is taken
    --cpu-milli=4000 --memory-bytes=8589934592

  run-64:
    --daemon=PATH --cli=PATH --cpu-milli=4000 --memory-bytes=8589934592
    --cli-off=PATH   the OFF arm's actions run this runquota CLI instead
                     of --cli: a launcher build against another (no
                     --switch; both arms take the baseline measurements)
    --action-turns=N each action's loop count, both arms (default 150000,
                     about 0.3 s: under the profile's first interval, so a
                     measurement taken at that cadence needs more)
    --io-class=CLASS every action declares this I/O class, both arms, with
                     64 IO slots (io-heavy makes io-pressure read)

  fleet-ship (Linux, macOS): run-64's workload and options (no --switch,
  no --cli-off); capture on in both arms, and the ON arm's daemon with a
  [fleet] table, fleet-ship on, and the gate exporting from it as the
  shipper does
    --fleet-ship-cadence=30  seconds of the ON arm's run time between the
                             shipper's wake-ups

  cargo-jobserver (Linux, macOS): 16 std-only crates, `cargo test` under
  `runquota jobserver --width (cpu-milli / 1000)`, from an empty target
  directory every round
    --daemon=PATH --cli=PATH --cpu-milli=4000 --memory-bytes=8589934592
    --cargo=PATH     the cargo to run (default: the first on PATH that is
                     not Reprobuild's recording shim)

  synthetic:
    --burn-iterations=N --inject-percent=0
    --disturbance-percent=0 --disturbance-every=25

exit: 0 pass, 1 fail, 2 usage, 3 inconclusive, 4 case unavailable,
      5 error (a run could not be measured)
"""

proc parseGateArgs*(args: openArray[string]): GateConfig =
  result = GateConfig(policy: defaultGatePolicy(), maxSeconds: 90 * 60,
    measure: "all", burnIterations: 200_000_000, disturbanceEvery: 25,
    cpuMilli: 4000, memoryBytes: 8'u64 shl 30, actionTurns: run64LoopTurns,
    shipCadenceSeconds: FleetShipDefaultCadenceSeconds)
  for arg in args:
    let eq = arg.find('=')
    let key = if eq < 0: arg else: arg[0 ..< eq]
    let value = if eq < 0: "" else: arg[eq + 1 .. ^1]
    case key
    of "--case": result.caseName = value
    of "--measure": result.measure = value
    of "--switch": result.switch = value
    of "--cli": result.cliBin = value
    of "--action-turns": result.actionTurns = parseInt(value)
    of "--io-class": result.actionIoClass = value
    of "--cli-off": result.cliOffBin = value
    of "--baseline":
      for name in value.split(','):
        var m: Measurement
        if not parseMeasurementName(name.strip(), m):
          raise newException(ValueError, "unknown measurement '" & name &
            "' in --baseline")
        result.baseline.incl(m)
    of "--budget-percent": result.policy.budget = parseFloat(value) / 100
    of "--precision-percent":
      result.policy.precision = parseFloat(value) / 100
    of "--min-rounds": result.policy.minRounds = parseInt(value)
    of "--max-rounds": result.policy.maxRounds = parseInt(value)
    of "--max-minutes": result.maxSeconds = parseFloat(value) * 60
    of "--out": result.outPath = value
    of "--keep-scratch": result.keepScratch = true
    of "--daemon": result.daemonBin = value
    of "--engine": result.engineBin = value
    of "--fixture": result.fixtureDir = value
    of "--cpu-milli": result.cpuMilli = parseInt(value)
    of "--memory-bytes": result.memoryBytes = parseBiggestUInt(value)
    of "--burn-iterations": result.burnIterations = parseInt(value)
    of "--disturbance-percent":
      result.disturbancePercent = parseFloat(value)
    of "--disturbance-every": result.disturbanceEvery = parseInt(value)
    of "--inject-percent": result.injectPercent = parseFloat(value)
    of "--fleet-ship-cadence": result.shipCadenceSeconds = parseFloat(value)
    of "--cargo": result.cargoBin = value
    else:
      raise newException(ValueError, "unknown argument: " & arg)
  if result.caseName.len == 0:
    raise newException(ValueError, "--case is required")
  if result.cliOffBin.len > 0 and
      (result.caseName != "run-64" or result.switch.len > 0):
    raise newException(ValueError, "--cli-off compares two launcher " &
      "builds on --case=run-64 alone: no --switch with it, so the arms " &
      "differ only by the build")
  let needInBaseline = measureMemoryNeed in result.baseline
  if needInBaseline and (result.switch.len > 0 or
      result.caseName == FleetShipCaseName):
    raise newException(ValueError, "--baseline=memory-need needs both arms " &
      "placed in cgroups, which --switch and --case=" & FleetShipCaseName &
      " decide themselves")
  if (needInBaseline or (result.measure == $measureMemoryNeed and
      result.switch.len == 0 and result.cliOffBin.len == 0)) and
      measureCapture notin result.baseline:
    raise newException(ValueError, "memory-need is checked against what " &
      "each arm's daemon recorded: add --baseline=capture")
  if result.switch.len == 0 and result.cliOffBin.len == 0 and
      result.caseName notin [FleetShipCaseName, "synthetic"]:
    # An unknown or unimplemented name is reported where it is used.
    let same =
      try: armMeasurementSet(result, armOn) == armMeasurementSet(result, armOff)
      except ValueError, CaseUnavailable: false
    if same:
      raise newException(ValueError, "--measure=" & result.measure &
        " adds nothing to --baseline here, and the gate would compare two " &
        "identical arms")
  if result.caseName == FleetShipCaseName:
    # THE CASE JUDGES ONE MEASUREMENT, ON TOP OF CAPTURE. The journal is
    # kept only where the store is, so capture is on in both arms; the ON
    # arm adds fleet-ship and nothing else (`armMeasurements`).
    if result.measure == "all":
      result.measure = $measureFleetShip
    elif result.measure != $measureFleetShip:
      raise newException(ValueError, "--case=" & FleetShipCaseName &
        " judges --measure=" & $measureFleetShip & " alone, not '" &
        result.measure & "'")
    if result.switch.len > 0:
      raise newException(ValueError, "--case=" & FleetShipCaseName &
        " judges a measurement; it takes no --switch")
    if measureFleetShip in result.baseline:
      raise newException(ValueError, "--baseline=" & $measureFleetShip &
        " would ship in both arms, and the case would compare two " &
        "identical arms")
    result.baseline.incl(measureCapture)
    if not (result.shipCadenceSeconds > 0):
      raise newException(ValueError, "--fleet-ship-cadence must be a " &
        "positive number of seconds")
  if result.policy.minRounds < 2 or
      result.policy.maxRounds < result.policy.minRounds:
    raise newException(ValueError,
      "need 2 <= --min-rounds <= --max-rounds")

proc makeCase*(cfg: GateConfig; scratch: string): GateCase =
  case cfg.caseName
  of "synthetic": syntheticCase(cfg, scratch)
  of "reprobuild-64": reprobuildCase(cfg, scratch)
  of "run-64": run64Case(cfg, scratch)
  of FleetShipCaseName: fleetShipCase(cfg, scratch)
  of CargoJobserverCaseName: cargoCase(cfg, scratch)
  else:
    raise newException(ValueError, "unknown case: " & cfg.caseName)

proc serveSyntheticChild*(args: openArray[string]): bool =
  ## If invoked as the synthetic case's child (`--synthetic-child=N`), burn
  ## N iterations, print the result so the loop is not dead code, and
  ## return true; the caller then exits.
  for arg in args:
    if arg.startsWith("--synthetic-child="):
      echo burn(parseInt(arg[len("--synthetic-child=") .. ^1]))
      return true
  false

proc serveRun64Child*(args: openArray[string]): bool =
  ## If invoked as `run64CaseWindowsMemoryCap`'s own action
  ## (`--run64-spin TURNS OUTPATH`), burn TURNS iterations and write TURNS
  ## to OUTPATH -- the same contract `run64Script`'s shell loop keeps on
  ## POSIX (`run64Case`'s own check reads the file back and compares it
  ## against `run64LoopTurns`). Cargo-style self-reinvocation, like
  ## `serveSyntheticChild`; not gated to Windows, since nothing about it is
  ## platform-specific, but POSIX's `run64Case` never invokes it.
  ##
  ## Uses `burn` (the synthetic case's own anti-optimiser loop), not a
  ## plain counting loop: a plain `for _ in 0 ..< turns: inc counted` has
  ## no effect the optimiser cannot prove equals `counted = turns`, so
  ## `-d:release` folded it away entirely -- 2 BILLION claimed iterations
  ## measured at 31 ms, the same as 150,000 (confirmed by timing both
  ## directly). The shell loop this mirrors on Linux has no such
  ## shortcut (every iteration is a real, interpreted arithmetic
  ## evaluation), so the dead Windows loop understated every action's own
  ## work relative to its POSIX counterpart -- not what the recorded
  ## memory-cap overhead verdicts assumed.
  ## `burn`'s own fold-resistance needs its result to be OBSERVED
  ## (`serveSyntheticChild` echoes it); a first attempt here that
  ## `discard`ed it instead was folded away exactly the same way, for the
  ## same reason -- the whole loop became a provably-dead computation the
  ## moment nothing could see its result.
  if args.len == 3 and args[0] == "--run64-spin":
    let turns = try: parseInt(args[1]) except ValueError: -1
    if turns < 0:
      return false
    echo burn(turns)
    writeFile(args[2], $turns)
    return true
  false

proc serveWinMemCapProbe*(args: openArray[string]): bool =
  ## If invoked as `run64CaseWindowsMemoryCap`'s configuration-check probe
  ## (`--win-memcap-probe`), print this process's own job's memory-cap
  ## limit as `key=value` lines -- the platform analogue of
  ## `memoryCapProbeScript` reading `/proc/self/cgroup` and `memory.max` on
  ## Linux. Atomic placement (`PROC_THREAD_ATTRIBUTE_JOB_LIST`) means any
  ## cap the launcher set is already in force by the time this runs. Only
  ## reachable on Windows (`readOwnJobMemoryCapLimit` exists only there);
  ## defined everywhere so the file compiles on every OS.
  if args.len == 1 and args[0] == "--win-memcap-probe":
    when defined(windows):
      let (hasLimit, limitBytes) = readOwnJobMemoryCapLimit()
      echo "has_limit=" & (if hasLimit: "1" else: "0")
      echo "limit_bytes=" & $limitBytes
      return true
    else:
      return false
  false

proc stopOrError(err: ref CatchableError): string =
  ## The line `main` prints for an exception that ended the gate early. One
  ## raised while a stop signal is being honoured -- a wait it interrupted,
  ## a run it ended -- is the stop's doing, and reported as the stop.
  let sig = stopRequested()
  if sig != 0:
    "STOPPED: stopped by signal " & $sig & "; cleaning up" &
      (if err of GateStopped: "" else: " (" & err.msg & ")")
  else:
    "ERROR: " & err.msg

proc main(): int =
  let args = commandLineParams()
  # cargo's RUSTC_WRAPPER in the cargo-jobserver case: before anything else,
  # so a compile pays for nothing of the gate's own start-up.
  var rustcStatus = 0
  if serveRustcWrapper(args, rustcStatus):
    return rustcStatus
  if serveSyntheticChild(args):
    return 0
  if serveRun64Child(args):
    return 0
  if serveWinMemCapProbe(args):
    return 0
  var cfg: GateConfig
  try:
    cfg = parseGateArgs(args)
  except ValueError as err:
    stderr.writeLine(err.msg & "\n" & usageText)
    return exitUsage
  # A STOP SIGNAL IS A REQUEST, from here on (`process_cost`'s header):
  # the run in flight is ended and the gate unwinds through the `finally`
  # below, which stops the case (its daemons and cgroup roots) and removes
  # the scratch directory. Armed before anything that needs undoing exists.
  armStopSignals()
  # Roots that a gate killed outright left behind; this run's own are
  # named by its pid, which no other live gate has.
  when defined(linux):
    let defaultRoot = defaultCgroupRoot()
    if defaultRoot.usable:
      for root in sweepDeadGateCgroups(defaultRoot.path.parentDir):
        stderr.writeLine("overhead gate: removed " & root &
          ", left by a gate that no longer runs")
  let scratch = createTempDir("rqgate", "")
  proc unavailable(reason: string): int =
    let report = %*{"gate": "runquota-measurement-overhead",
      "case": cfg.caseName, "verdict": "unavailable", "reason": reason}
    echo report.pretty
    if cfg.outPath.len > 0:
      writeFile(cfg.outPath, report.pretty & "\n")
    stderr.writeLine("UNAVAILABLE: " & reason)
    exitUnavailable
  var gateCase: GateCase
  var started = false
  try:
    try:
      gateCase = makeCase(cfg, scratch)
      started = true
    except CatchableError as err:
      # A stop first: whatever a stop interrupted is reported as the stop,
      # never as a usage error or an unavailable case.
      if stopRequested() != 0 or not (err of ValueError or
          err of CaseUnavailable):
        stderr.writeLine(stopOrError(err))
        return exitError
      if err of ValueError:
        stderr.writeLine(err.msg & "\n" & usageText)
        return exitUsage
      return unavailable(err.msg)
    var outcome: GateResult
    try:
      outcome = runGate(cfg, gateCase)
    except CatchableError as err:
      # Refused by the case's own check before its first round.
      if err of CaseUnavailable and stopRequested() == 0:
        return unavailable(err.msg)
      stderr.writeLine(stopOrError(err))
      return exitError
    echo outcome.report.pretty
    if cfg.outPath.len > 0:
      writeFile(cfg.outPath, outcome.report.pretty & "\n")
    stderr.writeLine(($outcome.decision.verdict).toUpperAscii & ": " &
      outcome.decision.reason & " (" & $outcome.rounds.len & " rounds, " &
      formatFloat(outcome.elapsedSeconds, ffDecimal, 1) & " s)")
    return exitStatusFor(outcome.decision.verdict)
  finally:
    if started:
      gateCase.stop()
    if cfg.keepScratch:
      stderr.writeLine("scratch kept at " & scratch)
    else:
      # A stopped daemon's own log file can still be held by the kernel for
      # a short while after `gateCase.stop()` returns (observed on
      # Windows, after `TerminateProcess`: `GetExitCodeProcess` can stop
      # reporting STILL_ACTIVE slightly before every one of the process's
      # handles is released) -- `removeDir` right away can then fail with
      # "being used by another process" on a run that otherwise completed
      # (or failed) correctly. The same wait-and-retry
      # `removeGateCgroups` already uses for cgroup v2's own "not empty
      # yet" lag.
      for attempt in 0 ..< 20:
        try:
          removeDir(scratch)
          break
        except OSError:
          if attempt == 19: raise
          sleep(50)

when isMainModule:
  let status = main()
  # Stopped by a signal: end by it, now that the clean-up has run.
  exitByStopSignal()
  quit status
