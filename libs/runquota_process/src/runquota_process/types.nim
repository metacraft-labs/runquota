import runquota_core/cpu_profile
import runquota_core/memory_cap
import runquota_process/cgroup_placement
import runquota_process/memory_cap_watch
import runquota_process/memory_need

export cpu_profile, cgroup_placement, memory_cap, memory_cap_watch, memory_need

const
  PlacementRequiredExitCode* = 125
    ## The status of a child that ended unplaced, before executing anything,
    ## because its launch required the placement (`requirePlacement`).

type
  LibraryInfo* = object
    name*: string

  ProcessBackendProfile* = object
    name*: string
    launchPrimitive*: string
    outputCapture*: string
    completionWait*: string
    cancellation*: string
    telemetry*: string
    directArgv*: bool
    implicitShell*: bool

  ProcessStdio* = enum
    ## Captured output is bounded; inherited stdio creates no capture pipes.
    captureStdio, inheritStdio

  CommandSpec* = object
    argv*: seq[string]
    cwd*: string
    env*: seq[string]
    inheritEnv*: bool
      ## When true (`commandSpec`'s default) the child starts from the
      ## launcher's environment and `env` is layered over it. When false the
      ## child's environment is EXACTLY `env`: nothing is inherited, so a
      ## caller that must control what a process can observe (a build that
      ## keys an action on the variables it reads) can do so. There is no
      ## other removal channel for an inherited variable: see `unsetEnv`.
      ##
      ## The OS loader may normalize reserved platform variables: Windows x64
      ## emulation sets `PROCESSOR_ARCHITECTURE=AMD64` even for an explicit
      ## block. Declare the target architecture when composing such a block.
    unsetEnv*: seq[string]
      ## The names removed from the INHERITED environment before `env` is
      ## layered over it, so an inheriting child does not see a variable its
      ## launcher has. Layering can replace a variable but never remove one,
      ## which is why this exists: a caller that must keep one variable away
      ## from a child (a build whose compiler choice comes from the ambient
      ## shell, say) names it here. The removal happens first, so a name also
      ## set in `env` takes the `env` value. Names match exactly, and
      ## case-insensitively on Windows where environment names do. The list
      ## is ignored when `inheritEnv` is false: an isolated child inherits
      ## nothing to remove.
    stdoutLimit*: int
    stderrLimit*: int
    createProcessGroup*: bool
    stdio*: ProcessStdio
    niceIncrement*: int
      ## Added to the child's nice value before it executes (POSIX), so
      ## the whole tree it starts inherits the lower scheduling weight. 0
      ## leaves it unchanged. A launcher sets it for a RECLAIMED grant (CPU
      ## admitted into predicted slack), which must yield to the work it
      ## was admitted beside. On Windows any positive value lowers the child
      ## (and so the tree it spawns) to `BELOW_NORMAL_PRIORITY_CLASS`, the
      ## platform's realization of the same lower weight; the Windows
      ## launcher does not read the magnitude, only that it is positive.
    cpuRateCapMilli*: uint32
      ## 0 = no cap. The grant's CPU budget in milli-cores (1000 = one core
      ## busy). The Windows launcher turns this into a hard Job Object CPU-rate
      ## cap on the child's whole tree, so the tree cannot use more CPU than
      ## the lease granted however many threads it spawns. Not applied on POSIX
      ## yet: cap enforcement there is cgroup work (`cpu.max`), out of scope
      ## for the Windows launcher.
    memoryCapBytes*: uint64
      ## The tree's memory cap in bytes; 0 = none. Enforced (or only
      ## measured, per `memoryCapAction`) by the platform's mechanism: a
      ## task leaf's `memory.max` (Linux), the Job Object's job-memory limit
      ## (Windows), the footprint walk (macOS). Only the tree is killed.
    memoryCapAction*: MemoryCapAction
      ## `mcaKill` enforces the cap; `mcaAdvisory` measures and reports a
      ## breach (`ProcessCompletion.capExceeded`) and kills nothing.
    memoryCapMeasure*: bool
      ## Measure the tree's peak with the cap's own mechanism even when
      ## `memoryCapBytes` is 0 (a run whose cap is lifted by
      ## `RUNQUOTA_MEMORY_CAP=off`), so that a success can record it. Implied
      ## by a non-zero `memoryCapBytes`.
    stopEndsLeaf*: bool
      ## Linux: a stop of the LAUNCHER (a SIGTERM or SIGHUP that reached its
      ## forwarding handler, `stop_forwarding`) ends the tree's own leaf
      ## after `stopGraceMillis`, and the launch is settled only once that
      ## leaf reads `populated 0` (`settleOwnLeaf`). Off by default: only a
      ## launcher that forwards its stop signals (`runquota run`, `runquota
      ## acquire`) asks for it.
    stopGraceMillis*: int
      ## How long a stopped tree may take to end before its own leaf is
      ## killed (`--stop-grace`, `RUNQUOTA_STOP_GRACE`; 5000 by default).
    timeLimitMillis*: int
      ## How long the command may run, from its start; 0: no limit. At its
      ## end `waitForCompletion` stops the step as a SIGTERM to the launcher
      ## would (Windows: ends its Job Object) and sets
      ## `LaunchedProcess.timeLimitHit`. On POSIX only for a launch made with
      ## `launchForwarding`, whose stop it uses.
    stopVerb*: string
      ## How the launcher names itself in the leaf guard's line on stderr
      ## (`runquota run`, `runquota acquire`).
    memoryUnmeasured*: bool
      ## The memory-cap mode is OFF for this launch (`RUNQUOTA_MEMORY_CAP=none`
      ## or the host file's `memoryCap = "off"`): nothing is measured. On
      ## Linux a placed tree is otherwise always measured, by a leaf of its
      ## own with the memory controller; this one gets no controller. Inside
      ## its caller's unit it joins its group's shared leaf, unless a CPU cap
      ## gives it a leaf; outside, it has a leaf of its own
      ## (`ownLeafTarget`). So its finish has only what the root had reaped,
      ## an OOM kill does not end the whole tree, and in the shared leaf a
      ## lost lease has no witness. A cap or
      ## `memoryCapMeasure` outranks it. `launchProcess` reads it in ONE place
      ## (`memoryWanted`).
    cgroup*: CgroupTarget
      ## Linux: the cgroup the child joins right after the fork, before it
      ## does anything else (it writes itself into the leaf's
      ## `cgroup.procs`), so its whole tree runs there. The launch prepares
      ## the directories itself, again if another launcher removed them
      ## meanwhile. Empty: not placed. Ignored elsewhere.
    requirePlacement*: bool
      ## Linux: a child that is not in its cgroup when the placement is
      ## settled ends with `PlacementRequiredExitCode` before it executes
      ## anything, instead of running unplaced at `placementFallbackNice`.
      ## For a launcher that must not run the command without the leaf
      ## (`runquota run --cap` under `RUNQUOTA_STRICT`); the launcher sees
      ## the empty `LaunchResult.cgroupPath` and refuses. Off by default.
    placementFallbackNice*: int
      ## Added to the child's nice value INSTEAD of the cgroup when the child
      ## was not placed (no target, or the placement failed): the weaker
      ## stand-in for a lower weight. The larger of this and
      ## `niceIncrement` applies.
    cgroupPriority*: GroupPrioritySource
      ## Where the launch reads the group's priority in force at the last
      ## instant before it is used, instead of before the launch: on Linux a
      ## group target reads it while it holds the cgroup root's shared lock,
      ## for the `cpu.weight` it writes (replacing `cgroup.cpuWeight`) and the
      ## fallback nice (replacing `placementFallbackNice`); on WINDOWS the
      ## same source is read right before the Job Object priority-class limit
      ## is set, for the class a non-reclaimed tree takes (replacing the
      ## placement-time `jobPriorityClass`). Reading it there, not before the
      ## launch, is what keeps a concurrent `session set --priority` from
      ## being overwritten by an older priority (on Linux under
      ## `lockCgroupRoot`; on Windows a single `SetInformationJobObject` call
      ## has no critical section for a set to land inside, so it needs no
      ## lock). Not set: the target's weight / `jobPriorityClass` are used as
      ## given. The source's context must stay valid until `launchProcess`
      ## returns.
    jobPriorityClass*: uint32
      ## Windows: the Win32 priority class the launcher forces on the child's
      ## whole tree through a Job Object priority-class LIMIT, below admission
      ## (`runquota_process/job_priority.jobPriorityClassFor`). 0 = no limit
      ## (the switchable layer off): the tree keeps its unconditional class
      ## (`BELOW_NORMAL_PRIORITY_CLASS` for a reclaimed grant, normal
      ## otherwise). The class resolved at PLACEMENT time from the priority
      ## then known: for a reclaimed tree it is idle and final (reclaimed asks
      ## no priority, so `cgroupPriority` is unset); for a non-reclaimed tree
      ## it is the FALLBACK the launch keeps only if the last-instant read
      ## through `cgroupPriority` cannot answer. A Job Object limit, unlike a
      ## per-process `SetPriorityClass` a child could override, forces every
      ## process in the tree, now and every one it later spawns. Ignored off
      ## Windows.
    qosTier*: uint8
      ## macOS: the priority policy the child applies to itself before it
      ## executes, below admission (`runquota_process/qos_priority`: 0 none,
      ## 1 the background policy), inherited by every
      ## process the tree starts. 0 = the switchable layer off. The tier
      ## resolved at PLACEMENT time is, for a reclaimed tree, final
      ## (`cgroupPriority` is unset); for any other it is the FALLBACK the
      ## launch keeps only if the last-instant read through `cgroupPriority`
      ## cannot answer. Applied by an ordinary fork and execve, so the fork
      ## handlers of preload libraries still run. Ignored off macOS.

  LaunchResult* = object
    processId*: uint64
    processGroupId*: uint64
    running*: bool
    backend*: ProcessBackendProfile
    cgroupPath*: string
      ## The leaf cgroup the child was created in, or "" when it was not
      ## placed.
    witnessPath*: string
      ## That leaf when this launch created it for this tree alone (a cap
      ## leaf), or "": the lease's witness (`runquota_client.markRunning`).
      ## A leaf shared with other trees says nothing about this one.
    cgroupProblem*: string
      ## Why a requested placement did not happen, or "".
    cgroupNote*: string
      ## Something about a placement that did happen that its user should
      ## know (systemd's answer on the caller's cgroup could not be
      ## recorded, so every launcher asks again), or "".
    fallbackNice*: int
      ## The nice the child took in place of its cgroup when it was not
      ## placed (`CommandSpec.placementFallbackNice`, or the one the launch
      ## derived from the priority it read through `cgroupPriority`).
    qosTier*: uint8
      ## macOS: the tier (`runquota_process/qos_priority`) the child applied
      ## to itself before it executed; 0 elsewhere or with the layer off.
    spawnedByClone3*: bool
      ## Linux: the child was created directly in its leaf by
      ## `clone3(CLONE_INTO_CGROUP)`, rather than by an ordinary `fork`
      ## followed by its own write into the leaf's `cgroup.procs`.
    memoryCapApplied*: bool
      ## The launch's memory cap (or its measurement, `memoryCapMeasure`) is
      ## in force: the platform's mechanism is armed for this tree. False when
      ## the launch asked for no cap, and false with `memoryCapProblem` set
      ## when it asked and the mechanism could not be armed.
    memoryCapProblem*: string
      ## Why a cap the launch asked for is not in force, else "".

  ProcessCompletion* = object
    processId*: uint64
    processGroupId*: uint64
    exitCode*: int
    signal*: int
    exited*: bool
    signaled*: bool
    cancelled*: bool
    timedOut*: bool
    stdout*: string
    stderr*: string
    stdoutBytes*: uint64
    stderrBytes*: uint64
    elapsedMillis*: uint64
    peakResidentMemoryBytes*: uint64
      ## The largest SUMMED resident set the tree samples saw while it ran
      ## (`tree-sampling`). 0 when nothing sampled it. See `totals` for the
      ## largest single process, which needs no sampling.
    memoryCapBytes*: uint64
      ## The memory cap the launch applied (`CommandSpec.memoryCapBytes`),
      ## 0 when none.
    memoryCapMeasured*: bool
      ## The tree was measured by the cap's mechanism (a cap was applied, or
      ## `memoryCapMeasure` asked for it): `memoryPeakBytes` and the flags
      ## below are meaningful only when this is true.
    memoryPeakBytes*: uint64
      ## The tree's peak as the cap's mechanism measured it (`memory.peak`,
      ## `PeakJobMemoryUsed`, the footprint walk's largest sum).
    memoryPeakSource*: MemoryPeakSource
    capExceeded*: bool
      ## The tree passed its cap (killed or, in advisory mode, not).
    capKilled*: bool
      ## The tree was killed because it passed its cap.
    capReached*: bool
      ## An allocation was refused at the cap and nothing was killed.
    memoryCapProblem*: string
      ## Why a cap the launch asked for was not in force, else "" (the
      ## launch's `LaunchResult.memoryCapProblem`).
    oomKilledOutsideCap*: bool
      ## A process of the tree was killed for memory by something other than
      ## its cap (a host-wide OOM, an ancestor's limit).
    processCount*: uint32
    telemetrySource*: string
    totals*: FinishTotals
      ## The tree's CPU time, largest single resident set and duration, from
      ## the wait that reaped its root. `totals.known` is false where the
      ## platform gave none.
    leafCpuBeyondTotals*: bool
      ## Linux: the tree's own cgroup leaf counted clearly more CPU than the
      ## `rusage` of its root (`cpuBeyondRusage`), so processes ran that the
      ## root never waited for. Judged before `totals` is raised to the
      ## leaf's figures.
    leafCpuProblem*: string
      ## Linux: why the CPU of the tree's own cgroup leaf could not be read,
      ## else "". `totals` then holds only the root's `rusage`, and nothing
      ## tells whether processes are missing from it. That is not evidence
      ## that some are, so it does not mark the finish, and the run is
      ## recorded `complete`, which then means "not judged".
      ## The reason is kept in one place: the line `runquota run`,
      ## `runquota acquire -- CMD` and `runquota jobserver` print on stderr
      ## (`leafCpuNote`), and so any log that holds it. A launcher without
      ## output of its own, such as a program that uses the library, prints
      ## nothing: there the reason is lost unless it reads this field. The
      ## finish has no field for it yet; a recorded capture reason is where it
      ## belongs.
    cpuProfile*: CpuProfile
      ## The tree's CPU use over time, when the `profiles` measurement is on
      ## and the platform can read the tree (Linux). Otherwise absent.
    memoryProfileMiB*: seq[uint16]
      ## The largest summed resident set per profile interval, in MiB, on
      ## `cpuProfile`'s intervals. Taken by the same tree readings, so it
      ## costs nothing extra; sent as `memoryProfile` when `sizing-data` is
      ## on.
    memoryProfile*: MemoryProfile
      ## The tree's summed resident set per interval (`sizing-data`, Linux
      ## and macOS),
      ## sent with the finish for sizing replay. Absent otherwise.
    ioProfile*: IoProfile
      ## The tree's I/O series and block-I/O wait (`io-series`): Linux
      ## `/proc/<pid>/io` and `delayacct_blkio_ticks`, macOS
      ## `ri_diskio_*`, Windows the Job Object's transfer counts, read at
      ## the profile cadence. Absent otherwise.
    memoryNeed*: MemoryNeed
      ## Linux: what the tree needed, and its leaf's peaks (`memory-need`).
      ## Every flag is false with the switch off, for a tree without a leaf
      ## of its own, and on other systems.
    io*: IoTotals
      ## Storage read and write bytes, measured at the root's exit
      ## (`sizing-data`): on Linux the `ru_inblock` / `ru_oublock` of the
      ## `wait4` that reaped it, times 512 (the root and the descendants it
      ## waited for); on macOS `proc_pid_rusage` of the exited, not yet
      ## reaped root (the root's own bytes only). Not known otherwise.

  LaunchedProcess* = object
    pid*: int
    beforeReap*: proc () {.nimcall, gcsafe, raises: [].}
      ## POSIX: called once by the wait that reaps the root, after the root
      ## has exited and BEFORE it is reaped (its pid is still taken), or
      ## nil. A launcher that forwards signals by number sets
      ## `stop_forwarding.endForwarding` here, so that no forward reaches
      ## a process that reused the number.
    processGroupId*: int
      ## POSIX: the child's process group. That is the LAUNCHER's group
      ## when the launch made none (`ownsProcessGroup` false), so it is
      ## reported, never signalled, then.
    ownsProcessGroup*: bool
      ## POSIX: whether the launch created `processGroupId` for the child
      ## (`CommandSpec.createProcessGroup`). `terminate` and `killNow`
      ## signal the group only then; otherwise they signal what the launch
      ## does own -- the child, and a cap leaf that holds its tree alone --
      ## so a cancel never reaches the launcher, its other children or the
      ## shell job it runs in.
    stdoutFd*: int
    stderrFd*: int
    exitWatchFd*: int
      ## POSIX: a descriptor that becomes readable when the root exits
      ## (`runquota_process/exit_watch`: Linux its pidfd, macOS a kqueue),
      ## which `waitForCompletion` polls so the exit ends the wait at once;
      ## -1 when none could be had, and the wait then looks every 10 ms.
    waitWakeups*: int
      ## How many times `waitForCompletion` woke before the root finished:
      ## one per sample due, per output chunk, and the exit, not one per
      ## 10 ms.
    stdoutLimit*: int
    stderrLimit*: int
    startedSeconds*: float
    runningFlag*: bool
    cancelSent*: bool
    doneFlag*: bool
    # Wall-clock time (epochTime seconds) at which the leased child itself was
    # reaped. Used to bound the final output drain: once the direct child has
    # exited we must declare completion even if forked descendants keep the
    # inherited pipe write-ends open (so the pipes never reach EOF). 0.0 means
    # "not yet reaped".
    doneSeconds*: float
    waitStatus*: int
    stdoutText*: string
    stderrText*: string
    stdoutBytes*: uint64
    stderrBytes*: uint64
    peakResidentMemoryBytes*: uint64
    processCount*: uint32
    telemetrySource*: string
    lastTelemetrySampleSeconds*: float
    treeSampling*: bool
      ## Whether this launch samples its tree's resident memory and process
      ## count while it waits: the `tree-sampling` measurement switch
      ## (`runquota_core/measurement`), read once at launch. Off, the
      ## completion carries no peak memory (0, which every reader already
      ## treats as "not measured") and `telemetrySource` says why.
    profiles*: bool
      ## Whether this launch takes a CPU profile of its tree: the `profiles`
      ## measurement switch, read once at launch, and only where the tree
      ## can be read (Linux `/proc`).
    sizingData*: bool
      ## Whether this launch takes the `sizing-data` figures: a memory
      ## profile (the tree read at the profile cadence, with or without
      ## `profiles`), the tree's summed peak memory, and the root's IO
      ## counters at exit. Read once at launch; Linux and macOS.
    ioSeries*: bool
      ## Whether this launch takes the I/O series (`io-series`), read once
      ## at launch.
    memoryNeed*: bool
      ## Whether this launch reads its tree's need while it waits: the
      ## `memory-need` switch, read once at launch, and only for a tree in a
      ## leaf of its own whose memory is measured.
    needSampler*: NeedSampler
      ## Running when `memoryNeed` is on.
    profileSampler*: CpuProfileSampler
      ## Running when `profiles`, `sizingData` or `ioSeries` is on
      ## (`sampling`).
    ioTotals*: IoTotals
      ## Read at the root's exit, before the reap: every launch.
    procRoot*: string
      ## Where the tree is walked on Linux: `procRootFromEnvironment`, read
      ## once at launch.
    treeWalks*: uint32
      ## How many times this launch has read its process tree while waiting
      ## (POSIX). The cost of `tree-sampling` and `profiles` is this count
      ## times one walk, so the cadence rule -- a walk only when a sample is
      ## due, one walk for both measurements -- is asserted on it rather
      ## than on a stopwatch.
    launchMonoMillis*: int64
      ## The launch on the monotonic clock: the origin of the profile's
      ## intervals and of the totals' duration.
    rusageKnown*: bool
    rusageUserMicros*: uint64
    rusageSysMicros*: uint64
    rusageMaxRssBytes*: uint64
    rusageMajorFaults*: uint64
    reapMonoMillis*: int64
    info*: LaunchResult
    completion*: ProcessCompletion
    # Windows: extra slots store the raw process/pipe/Job Object handles so
    # the rest of the lifecycle (wait/terminate/close) can find them. The
    # fields are present on all platforms (kept simple to avoid case-object
    # constructor noise) but only populated on Windows.
    #
    # These are RAW `HANDLE` values (as `uint64`), not an `osproc.Process`:
    # the launcher calls `CreateProcessW` itself (with a
    # `PROC_THREAD_ATTRIBUTE_JOB_LIST` so the child joins its Job Object at
    # creation, closing the create-then-assign race `AssignProcessToJobObject`
    # had), so there is no `Process` ref for `std/osproc` to hand back and
    # nothing here needs the GC: a `HANDLE` is just a kernel-owned integer,
    # closed exactly once by `close`.
    winProcessHandle*: uint64
    winStdoutHandle*: uint64
      ## The parent-kept read end of the child's stdout pipe (`captureStdio`
      ## only; 0 for `inheritStdio`, which redirects to this process's own
      ## console handles instead and is never drained).
    winStderrHandle*: uint64
    winJobHandle*: uint64
    winMemoryCapThread*: uint64
      ## `kill` mode only: the watcher thread `startMemoryCapWatcher`
      ## started, joined and closed exactly once by `close` (through
      ## `stopMemoryCapWatcher`). 0 when this launch has no watcher.
    winMemoryCapState*: uint64
      ## The watcher's heap state, paired with `winMemoryCapThread`; freed
      ## by `stopMemoryCapWatcher`. 0 when there is no watcher.
    memoryCapBytes*: uint64
      ## Copied from `CommandSpec.memoryCapBytes` at launch, for the
      ## completion to report even after the spec itself is gone (every OS).
    memoryCapAction*: MemoryCapAction
      ## Copied from `CommandSpec.memoryCapAction` at launch (every OS).
    memoryCapMeasuring*: bool
      ## Whether this launch reads the platform mechanism's peak at the end
      ## at all (`memoryCapBytes > 0 or CommandSpec.memoryCapMeasure`).
    memoryCapFinalized*: bool
      ## Set once the watcher (if any) has been stopped and the peak read,
      ## at the done transition in `pollCompletion` / `waitForCompletion` --
      ## never twice, since stopping an already-stopped watcher would
      ## double-close its handles.
    memoryPeakBytesMeasured*: uint64
      ## `PeakJobMemoryUsed`, read once at `memoryCapFinalized`.
    memoryCapKilled*: bool
      ## `stopMemoryCapWatcher`'s answer: this launch's tree was terminated
      ## for crossing its memory cap.
    # Windows: end of input seen on the child's stdout / stderr pipe.
    winStdoutClosed*: bool
    winStderrClosed*: bool
    temporaryLaunchFiles*: seq[string]
    cgroupTarget*: CgroupTarget
      ## The placement this launch made, released (its leaf and group
      ## directory removed when empty) by `close`.
    ownLeafFd*: int
      ## Linux: the tree's own leaf (a cap leaf), opened `O_DIRECTORY |
      ## O_CLOEXEC` when the launch created it and kept until `close`; -1
      ## when the tree has no leaf of its own. Every later kill and every
      ## `populated` read of that leaf goes through it (`own_leaf`), never
      ## through its path, which another launch may have taken by then.
    ownLeafInode*: uint64
      ## The inode `ownLeafFd` named when it was opened; checked before each
      ## use (`own_leaf.namesLeaf`). 0 when there is no own leaf.
    stopEndsLeaf*: bool
      ## `CommandSpec.stopEndsLeaf`, kept only for a tree placed in a leaf
      ## of its own OUTSIDE its caller's unit, whose descriptor was taken: a
      ## tree inside the unit is ended by the unit's own stop.
    ownLeafLost*: bool
      ## Linux: the tree went into a leaf of its own outside its caller, but
      ## the leaf's descriptor could not be taken (a descriptor limit): no
      ## stop can end it, and after a stop its lease is kept (`settleOwnLeaf`).
    stopBaseNs*: int64
      ## CLOCK_MONOTONIC ns when the launch began: a stop grace never starts
      ## before it.
    stopGraceMillis*: int
      ## `CommandSpec.stopGraceMillis`, kept for the wait.
    timeLimitMillis*: int
      ## `CommandSpec.timeLimitMillis`, kept for the wait.
    timeLimitHit*: bool
      ## The command was still running at its time limit and was told to end.
    timeLimitKilled*: bool
      ## It had no cgroup of its own and was killed after the stop grace.
    stopLeafKilled*: bool
      ## The launcher's stop grace ran out and the own leaf was killed.
    stopKilledCount*: int
      ## How many processes the leaf held when it was killed for a stop.
    stopKilledNames*: string
      ## Up to five of them, `pid:command, ...`, for the launcher's line.
    stopByFreeze*: bool
      ## The kernel had no `cgroup.kill`: the leaf was ended by the freeze
      ## fallback (`own_leaf`).
    stopVerb*: string
      ## `CommandSpec.stopVerb`.
    leafGuardPid*: int
      ## Linux: the leaf guard (`startLeafGuard`), 0 when none: a helper
      ## that ends the own leaf if this launcher dies without settling it.
    leafGuardLifeline*: int
      ## The write end of the guard's lifeline this process holds; the guard
      ## acts when it closes. Only meaningful while `leafGuardPid > 0`.
    leafGuardLeaf*: string
      ## The guard's own leaf, beside the step's; "" when it has none.
    memoryCap*: MemoryCapWatch
      ## The launcher's readings and judgement of the tree's memory cap
      ## (macOS; inactive elsewhere and when the launch has no cap).
    memoryCapWanted*: bool
      ## The spec asked for a memory cap or a measurement, or the tree is
      ## placed and the memory cap mode is not off (`memoryUnmeasured`).
    memoryClassify*: bool
      ## Linux: read the leaf's `memory.events.local` and `memory.peak`
      ## once the root is reaped, to classify the end (the tree is in a
      ## memory-capped leaf of its own, and the stage includes the reads).

const
  PartialTreeCpuFloorMicros* = 100_000'u64
    ## The least CPU a leaf must count beyond its root's `rusage` before the
    ## finish is taken as partly counted.
  PartialTreeCpuShare* = 20'u64
    ## ...and it must also exceed 1/20 (5%) of the `rusage`.

func cpuBeyondRusage*(leafMicros, rusageMicros: uint64): bool =
  ## Whether a tree's leaf counted more CPU (user + system) than its root's
  ## `rusage` by more than the larger of 100 ms and 5% of the `rusage`. The
  ## two are read by different clocks at slightly different instants, so a
  ## small excess says nothing.
  leafMicros > rusageMicros and
    leafMicros - rusageMicros > max(PartialTreeCpuFloorMicros,
      rusageMicros div PartialTreeCpuShare)

func raiseTotalsToLeaf*(completion: var ProcessCompletion;
                        leafUserMicros, leafSysMicros: uint64) =
  ## Raises the totals' CPU to what the tree's own leaf counted. A leaf with
  ## clearly more CPU than the `rusage` also says that the peak misses those
  ## processes, so that is judged first. Without an `rusage` (`totals` not
  ## known) there is nothing to compare or raise.
  if not completion.totals.known:
    return
  completion.leafCpuBeyondTotals = cpuBeyondRusage(
    leafUserMicros + leafSysMicros,
    completion.totals.cpuUserMicros + completion.totals.cpuSysMicros)
  completion.totals.cpuUserMicros =
    max(completion.totals.cpuUserMicros, leafUserMicros)
  completion.totals.cpuSysMicros =
    max(completion.totals.cpuSysMicros, leafSysMicros)

func leafCpuNote*(completion: ProcessCompletion): string =
  ## What a launcher says when the leaf's CPU could not be read, else "".
  if completion.leafCpuProblem.len == 0: ""
  else: "the CPU of the command's cgroup could not be read, so processes " &
    "it did not wait for may be missing from the recorded figures: " &
    completion.leafCpuProblem

func figuresCoverPartOfTree*(completion: ProcessCompletion): bool =
  ## Whether the completion's own peak may cover only part of the tree.
  ##
  ## The wait for the root counts a descendant only once its parent reaped
  ## it, and a root that dies of a signal has usually reaped none, so a
  ## multi-GB tree then reads as the few MB of its root. The tree's own
  ## cgroup leaf counted every process, but its `memory.peak` includes page
  ## cache and stays in `memoryPeakBytes`: the peak that is recorded is
  ## still only the root's part. A Job Object's accounting covers the tree.
  ## The macOS footprint walk sees only the instants it looks at.
  ##
  ## A root that exits by itself while descendants still run, or after other
  ## processes reaped them (a `timeout` that fired), is told by the CPU its
  ## leaf counted beyond its `rusage` (`leafCpuBeyondTotals`).
  ##
  ## NOT SEEN HERE: such descendants when they used little CPU, when the
  ## tree had no leaf of its own, when the memory cap mode was off (nothing
  ## is measured then), or when its CPU could not be read (`leafCpuProblem`).
  (completion.signaled or completion.leafCpuBeyondTotals) and
    completion.memoryPeakSource != mpsJob
