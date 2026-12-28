import std/[options, os, strutils]

import runquota_client
import runquota_core
import runquota_exec/types as execTypes
import runquota_exec/memory_cap_launch
import runquota_process
import runquota_protocol

export execTypes, memory_cap_launch

const libraryName* = "runquota_exec"

proc reclaimedNice*(lease: RunQuotaLease): int =
  ## The nice increment a tree launched under `lease` must run with,
  ## whether or not it is placed in a cgroup: a RECLAIMED grant was admitted
  ## into CPU the daemon predicts the running leases' tails leave free, so
  ## when a tail turns out wider than predicted the job that was granted
  ## first must keep priority (`ReclaimedNiceIncrement`, nice +10). In its
  ## cgroup (`runquota.slice/reclaimed`, weight 1) the nice also ranks it
  ## inside its leaf; without one, the nice is the whole of the lower weight.
  if lease.reclaimed: ReclaimedNiceIncrement else: 0

type
  TreePlacement* = object
    ## Where a tree launched under one lease runs below admission
    ## (`runquota_process/cgroup_placement`).
    target*: CgroupTarget
      ## The cgroup to create the tree in; empty when there is none.
    fallbackNice*: int
      ## The nice the tree takes if it is not placed after all.
    jobPriorityClass*: uint32
      ## Windows: the Win32 priority class to force on the tree's Job Object
      ## below admission (`runquota_process/job_priority`), when job-priority
      ## enforcement is on. 0 = off (the switchable layer does nothing; the
      ## tree keeps its unconditional class). Independent of `target`: Windows
      ## has no cgroups, so `target` is always empty there.
    qosTier*: uint8
      ## macOS: the priority tier to apply to the tree below admission
      ## (`runquota_process/qos_priority`), when qos enforcement is on. 0 =
      ## off (the switchable layer does nothing; a reclaimed tree keeps its
      ## unconditional nice +10). Independent of `target`: macOS has no
      ## cgroups, so `target` is always empty there.
    rootProblem*: string
      ## Why there is no target: placement off or unavailable on this host.
    prioritySource*: GroupPrioritySource
      ## For a group target: where the launch reads the group's priority in
      ## force, under the cgroup root's lock, for the weight it writes and
      ## the fallback nice (`CommandSpec.cgroupPriority`). It points at the
      ## session `treePlacement` was called on, which must outlive the
      ## launch.

proc readSessionGroupPriority(context: pointer;
                              priority: var SessionPriority): bool {.
    nimcall, gcsafe, raises: [].} =
  ## `GroupPrioritySource.read` over a `RunQuotaSession` (the context): the
  ## group's priority asked from the daemon now. Never raises: a daemon that
  ## cannot answer leaves the launch with the weight it already chose
  ## (nothing here may fail a launch).
  if context.isNil:
    return false
  try:
    priority = cast[ptr RunQuotaSession](context)[].groupPriorityNow()
    true
  except CatchableError:
    false

proc groupPrioritySource*(session: var RunQuotaSession): GroupPrioritySource =
  ## The source of the priority in force of `session`'s group, for a launch
  ## (or a weight rewrite) to read at the moment it writes the weight. Valid
  ## for as long as `session` is.
  GroupPrioritySource(read: readSessionGroupPriority,
    context: cast[pointer](addr session))

type
  GroupPriorityQuery* = object
    ## A group named without a session (`runquota session set` holds none):
    ## the client to ask through and the group's name.
    client*: ptr RunQuotaClient
    group*: string

proc readQueriedGroupPriority(context: pointer;
                              priority: var SessionPriority): bool {.
    nimcall, gcsafe, raises: [].} =
  if context.isNil:
    return false
  let query = cast[ptr GroupPriorityQuery](context)
  if query[].client.isNil:
    return false
  try:
    query[].client[].currentGroupPriority(query[].group, priority)
  except CatchableError:
    false

proc groupPrioritySource*(query: var GroupPriorityQuery): GroupPrioritySource =
  ## The source of the priority in force of `query.group`. Valid for as long
  ## as `query` and its client are.
  GroupPrioritySource(read: readQueriedGroupPriority,
    context: cast[pointer](addr query))

proc treePlacement*(session: var RunQuotaSession; lease: RunQuotaLease;
                    capMilli = 0'u64;
                    root = currentCgroupRoot();
                    parent = parentLeaseFromEnvironment();
                    jobPriorityOn = false;
                    qosOn = false): TreePlacement =
  ## The placement of a tree started under `lease`: its session group's
  ## cgroup with the weight of the group's priority in force, or the
  ## reclaimed subtree for a reclaimed grant; with `capMilli > 0` a leaf of
  ## its own whose `cpu.max` is that width (named after this process and
  ## the lease, which the daemon numbers uniquely).
  ##
  ## THE PRIORITY IS READ BY THE LAUNCH, NOT HERE. For a group target the
  ## placement carries a source of the group's priority (`prioritySource`,
  ## over `session`), and the launch reads it while it holds the cgroup
  ## root's shared lock, right before it writes the weight; the weight and
  ## fallback nice set here (from the priority last known, else the declared
  ## one) are what the launch keeps only if the daemon cannot answer then.
  ## Read here, a `session set --priority` landing between this call and the
  ## launch's weight write would be overwritten by the older value. A
  ## reclaimed target needs no priority (weight 1, nice +10) and asks
  ## nothing. Where placement is unavailable the daemon is asked here once
  ## per session (`groupPriorityInForce`) for the fallback nice.
  ##
  ## WINDOWS (`jobPriorityOn`) is the same late-binding read on the other
  ## layer: a non-reclaimed tree carries the SAME `prioritySource`, and the
  ## launch reads it right before it sets the Job Object priority-class limit
  ## (`SetInformationJobObject`), mapping the priority in force onto the class
  ## (`jobPriorityClassFor`). The class set here, from the priority last known
  ## (else declared), is the fallback the launch keeps only if the daemon
  ## cannot answer then; a reclaimed grant is idle whatever its group and asks
  ## nothing. No lock: a single `SetInformationJobObject` call has no critical
  ## section a concurrent set can land inside.
  ##
  ## MACOS (`qosOn`) is the same late-binding read on a third layer: a
  ## non-reclaimed tree carries the SAME `prioritySource`, and the launch
  ## reads it right before the fork, mapping the priority in force onto the
  ## tier (`qosTierFor`); the tier set here, from the priority last known
  ## (else declared), is the fallback the launch keeps only if the daemon
  ## cannot answer then. A reclaimed grant is background whatever its group
  ## and asks nothing.
  ##
  ## THE OUTERMOST LAUNCHER PLACES. A launcher that itself runs inside a
  ## leased tree (`RUNQUOTA_PARENT_LEASE` set: a `runquota jobserver` under
  ## `runquota run`, say) leaves its tree where its parent put it -- for both
  ## layers. Moving it to a group cgroup would take it out of the parent's,
  ## and out of a parent's cap with it; forcing its priority class would do
  ## the same below admission.
  if parent.isSome:
    result.rootProblem = "inside the tree of lease " & $parent.get.id.value &
      ", which its own launcher placed"
    return
  let cgroupOff = root.state == crsOff
  if cgroupOff and not jobPriorityOn and not qosOn:
    # Both layers off: nothing below admission changes (a reclaimed tree
    # keeps its nice +10 / unconditional below-normal class through
    # `reclaimedNice`), and the daemon is not asked for the group's priority.
    result.rootProblem = root.reason
    return
  if jobPriorityOn:
    # Windows: the switchable layer forces the tree's Job Object to the class
    # of the group's priority. Like the Linux weight, the class is read AT THE
    # LAST INSTANT by the launch through `prioritySource`
    # (`CommandSpec.cgroupPriority`), right before the `SetInformationJobObject`
    # call; the class set here, from the priority last known (else declared),
    # is the fallback the launch keeps only if the daemon cannot answer then.
    # A reclaimed grant is idle whatever its group and asks nothing.
    let known =
      if session.groupPriorityKnown: session.groupPriority
      else: session.declaredGroupPriority
    result.jobPriorityClass = jobPriorityClassFor(known, lease.reclaimed)
    if not lease.reclaimed:
      result.prioritySource = session.groupPrioritySource()
  if qosOn:
    let known =
      if session.groupPriorityKnown: session.groupPriority
      else: session.declaredGroupPriority
    result.qosTier = qosTierFor(known, lease.reclaimed)
    if not lease.reclaimed:
      result.prioritySource = session.groupPrioritySource()
  if cgroupOff:
    result.rootProblem = root.reason
    return
  if not root.usable:
    result.fallbackNice = fallbackNice(session.groupPriorityInForce(),
      lease.reclaimed)
    result.rootProblem = root.reason
    return
  let known =
    if session.groupPriorityKnown: session.groupPriority
    else: session.declaredGroupPriority
  result.fallbackNice = fallbackNice(known, lease.reclaimed)
  result.target = targetFor(root, session.groupName, known,
    lease.reclaimed, capMilli, launcherPid = getCurrentProcessId(),
    capSequence = int(lease.id.value))
  if not lease.reclaimed:
    result.prioritySource = session.groupPrioritySource()

proc applyPlacement*(spec: var CommandSpec; placement: TreePlacement) =
  ## Put `placement` on a launch: the cgroup, and the nice to take instead
  ## when the child cannot be placed. A capped launch first removes the
  ## empty cap leaves of launchers that are gone.
  spec.cgroup = placement.target
  spec.placementFallbackNice = placement.fallbackNice
  spec.cgroupPriority = placement.prioritySource
  spec.jobPriorityClass = placement.jobPriorityClass
  spec.qosTier = placement.qosTier
  # Stale cap leaves of dead launchers are swept by the launch itself, which
  # is the one that creates a cap leaf (CPU- or memory-capped alike).

proc placementNote*(placement: TreePlacement; launch: LaunchResult): string =
  ## One phrase for a launcher's verbose output: the cgroup the tree runs
  ## in, or why it runs without one and at which nice; on macOS it also
  ## says that there are no cgroups and no hard CPU cap (what a `--cap` that
  ## is not enforced reports) and which priority policy the tree took.
  if launch.cgroupPath.len > 0:
    result = "cgroup " & launch.cgroupPath
    if launch.cgroupNote.len > 0:
      result.add(" (" & launch.cgroupNote & ")")
  else:
    let why =
      if launch.cgroupProblem.len > 0: launch.cgroupProblem
      elif placement.rootProblem.len > 0: placement.rootProblem
      else: "no cgroup"
    result = "not in a cgroup (" & why & "), nice +" & $launch.fallbackNice
    when defined(macosx):
      result.add("; macOS has no cgroups and no hard CPU cap for a process " &
        "tree; priority policy: " & qosTierName(launch.qosTier))

proc libraryInfo*(): execTypes.LibraryInfo =
  execTypes.LibraryInfo(name: libraryName)

proc finishOutcome*(completion: ProcessCompletion): LeaseFinish =
  ## What this supervisor saw, said in the vocabulary the spine records.
  ##
  ## THE SIGNAL IS TESTED BEFORE THE CANCEL, WHICH REVERSES THE OLD ORDER
  ## AND PRESERVES THE OLD ANSWER. ``terminate()`` sets ``cancelSent``, so
  ## a child killed by SIGTERM arrives here with BOTH ``cancelled`` and
  ## ``signaled`` set; the old code reported ``leaseFinishCancelled`` and
  ## put the signal in its own independent field, and the daemon's
  ## mapping -- which tested that field before it read the outcome --
  ## recorded ``signalled``. Now that the finish carries its evidence
  ## instead of trailing it, ``cancelled()`` has no signal to hand over,
  ## so the same execution must be named ``crashed`` here to land on the
  ## same word there.
  ##
  ## AND A CANCEL THE CHILD HONOURED IS STILL ``cancelled``: it exits of
  ## its own accord, no signal is recorded, and this falls through.
  ##
  ## A KILL FOR MEMORY IS NAMED BEFORE ANYTHING ELSE, because the same
  ## signal or status reads as a crash or a failure otherwise. The launcher
  ## that applied the cap knows which killed the tree
  ## (`completion.capKilled` / `oomKilledOutsideCap`, classified by the
  ## platform's mechanism), and each conclusion needs kill evidence: a
  ## signal, or the non-zero status a parent that reported its child's kill
  ## returned. Without evidence the conclusion is not stated. A cap kill is
  ## named only with the measurement that goes with it
  ## (`memoryCapMeasured`), because a cap-exceeded finish without the
  ## memory-cap block is refused by the daemon and would strand the lease.
  let signal =
    if completion.signaled: uint32(max(completion.signal, 0)) else: 0'u32
  let status =
    if completion.exited and completion.exitCode > 0:
      uint32(completion.exitCode)
    else: 0'u32
  var kill: KillEvidence
  if (completion.capKilled or completion.oomKilledOutsideCap) and
      killEvidence(status, signal, kill):
    if completion.capKilled and completion.memoryCapMeasured:
      return capExceeded(kill)
    return oomKilled(kill)
  if signal != 0'u32:
    crashed(signal)
  elif completion.cancelled or completion.timedOut:
    cancelled()
  elif completion.exited and completion.exitCode > 0:
    failed(uint32(completion.exitCode))
  elif completion.exited:
    succeeded()
  else:
    # NEITHER EXITED NOR SIGNALLED NOR CANCELLED: the wait returned
    # without a verdict. Nothing here evidences an exit status, so the
    # honest statement is that the supervisor stopped without one. The
    # old code called this ``leaseFinishFailed`` with exit status 0 --
    # a clean exit reported as a failure, which is the same shape of
    # untruth this type exists to prevent.
    cancelled()

proc parentLeaseEnvEntry*(lease: RunQuotaLease): string =
  ## `RUNQUOTA_PARENT_LEASE=<id>@<run>` for the tree launched under `lease`
  ## (`parentLeaseValue`): a client in that tree asks for a sub-lease of it
  ## instead of queueing on the host behind its own parent, and a daemon of
  ## another run refuses the reference rather than reading it as one of its
  ## own leases.
  ParentLeaseEnvVar & "=" & lease.parentLeaseValue()

const
  StopGraceEnvVar* = "RUNQUOTA_STOP_GRACE"
    ## Seconds a stopped step may take to end before its own leaf is killed,
    ## for a launcher given no `--stop-grace` (protocol spec, "A step ends
    ## with its launcher's stop").
  DefaultStopGraceMillis* = 5000
    ## Fits inside a systemd unit's default stop timeout (90 s) and a kit's
    ## short one alike.
  MaxStopGraceSeconds = 3600.0

proc parseStopGrace*(text: string): int =
  ## Milliseconds for a `--stop-grace` / `RUNQUOTA_STOP_GRACE` text: a
  ## number of seconds from 0 to 3600, whole or decimal; -1 when it is not.
  try:
    let seconds = parseFloat(text.strip())
    if seconds != seconds or seconds < 0.0 or seconds > MaxStopGraceSeconds:
      -1
    else:
      int(seconds * 1000.0)
  except ValueError:
    -1

proc stopGraceMillisFor*(given: int; problem: var string): int =
  ## The stop grace a launcher uses: `given` (from `--stop-grace`) when it is
  ## 0 or more; else `RUNQUOTA_STOP_GRACE`; else the default. A variable that
  ## is not a number of seconds leaves the default, with `problem` saying so.
  problem = ""
  if given >= 0:
    return given
  let text = getEnv(StopGraceEnvVar)
  if text.strip().len == 0:
    return DefaultStopGraceMillis
  let millis = parseStopGrace(text)
  if millis < 0:
    problem = StopGraceEnvVar & "='" & text & "' is not a number of " &
      "seconds (0 to 3600); the default " & $(DefaultStopGraceMillis div 1000) &
      " s applies"
    return DefaultStopGraceMillis
  millis

proc graceText(millis: int): string =
  if millis mod 1000 == 0: $(millis div 1000) & " s"
  else: formatFloat(float(millis) / 1000.0, ffDecimal, 1) & " s"

proc leafSettleLines*(verb: string; settle: LeafSettle;
                      graceMillis: int; verbose = false): seq[string] =
  ## The launcher's stderr lines for what `settleOwnLeaf` found (protocol
  ## spec, "A step ends with its launcher's stop", What a user sees): a stop
  ## whose grace ran out, and a normal end that left processes behind.
  ## Nothing when the step ended within its grace, or left nothing.
  if settle.leafLost:
    result.add(verb & ": the step's own cgroup could not be opened, so a " &
      "stop of this launcher cannot end it")
  if settle.stopped and settle.killedCount > 0:
    result.add(verb & ": stopped; " & $settle.killedCount &
      " processes of the step were still running after the " &
      graceText(graceMillis) & " stop grace and were ended (" &
      settle.killedNames & ")")
  if settle.leftoverCount > 0:
    result.add(verb & ": the command exited and left " &
      $settle.leftoverCount & " processes running (" & settle.leftoverNames &
      "); they go on without a lease")
  if verbose and settle.byFreeze:
    result.add(verb & ": this kernel has no cgroup.kill; the step's " &
      "cgroup was frozen and its processes killed one by one")
  if not settle.leafEmpty:
    result.add(verb & ": the step's cgroup still holds processes after " &
      "the stop; the lease stays held until they end")

const LostDaemonGraceMillis* = 2000
  ## How long a child whose `LeaseRunning` went unanswered is given to end
  ## on SIGTERM before it is killed. The bridges' leftover grace, so every
  ## launcher ends such a child on the same schedule.

proc endChildOfUnansweredLease*(child: var LaunchedProcess) =
  ## End a child whose `LeaseRunning` a lost daemon did not answer, and wait
  ## for it.
  ##
  ## WHY THE LAUNCHER, AND NOT THE DAEMON. The daemon records a running lease
  ## in its lease file before it acknowledges `LeaseRunning`, so a lease the
  ## next daemon charges is exactly one that was acknowledged (the user book's
  ## "Running leases across a restart"). A child whose report went unanswered
  ## may not be in the file, and nothing would charge it: the launcher has not
  ## reaped it (§ Supervisor-Lost Orphan Policy), so it still owns it and
  ## ends it. `runquotad` never signals a client's tree.
  ##
  ## SIGTERM first, then SIGKILL after `LostDaemonGraceMillis`, also for what
  ## the child left in a cgroup of its own: no lease covers it. On Windows
  ## both are the Job Object's termination. Never raises.
  try:
    discard child.cancelTree(LostDaemonGraceMillis,
      boundMillis = LostDaemonGraceMillis)
    if child.running:
      child.killNow()
      discard child.waitForCompletion(LostDaemonGraceMillis)
  except CatchableError:
    discard

proc parentCpuEnvEntry*(lease: RunQuotaLease): string =
  ## `RUNQUOTA_PARENT_CPU_MILLI=<granted CPU>`, set wherever
  ## `parentLeaseEnvEntry` is: a nested client clamps its minimum to it.
  ParentCpuMilliEnvVar & "=" & $lease.resources.cpu.value

proc parentMemoryEnvEntry*(lease: RunQuotaLease): string =
  ## `RUNQUOTA_PARENT_MEMORY_BYTES=<granted memory>`, set wherever
  ## `parentCpuEnvEntry` is: a nested client clamps its memory to it.
  ParentMemoryBytesEnvVar & "=" & $lease.resources.memory.value

proc memoryCapFromEnvironment*(): string =
  ## `RUNQUOTA_MEMORY_CAP` as this process inherited it, "" when unset.
  getEnv(MemoryCapEnvVar)

proc launchCommand*(signals: TerminationHooks;
                    spec: CommandSpec): LaunchedProcess =
  ## Launches `spec` through the caller's hook, or plainly without one.
  if signals.launch.isNil: launchProcess(spec)
  else: signals.launch(spec)

proc runWithGrantedLease*(session: var RunQuotaSession;
                          lease: var RunQuotaLease; commandStatsId: string;
                          command: CommandSpec; releaseAfterFinish = true;
                          exportParentLease = true;
                          placeTree = true;
                          cgroupRoot = currentCgroupRoot();
                          jobPriorityOn = currentJobPriorityOn();
                          qosOn = currentQosOn();
                          memoryCapMode = mcmOff;
                          memoryCapEnv = memoryCapFromEnvironment();
                          memoryCapModeReason = "";
                          signals = TerminationHooks()):
    LeaseExecutionResult =
  ## `runWithLease` for a lease the caller already holds: a sub-lease of an
  ## inherited parent, say, which is not asked for with a `ResourceRequest`.
  ## The parameters are `runWithLease`'s; `commandStatsId` is the key the
  ## lease was requested under, which the memory-cap report names.
  ##
  ## A DAEMON LOST AFTER THE COMMAND ENDED DOES NOT UNDO IT. Once the
  ## command was reported running and has ended, its completion (status and
  ## captured output) is the result whatever happens to the finish and the
  ## release: a transport error from either -- a client error, or the
  ## socket's own such as EPIPE -- is recorded in `daemonLost` and does not
  ## raise. The command ran under a lease that was granted and reported
  ## running, so losing the daemon afterwards loses only the record of the
  ## run, as for the jobserver bridge (docs/book-isonim usage guide, `cli.md`
  ## § `runquota acquire`). Before the command ended, a lost daemon still
  ## raises: the command never ran, or was ended because its report went
  ## unanswered.
  ##
  ## `signals` is for a launcher that passes its own termination signals on to
  ## the command (`TerminationHooks`). The wait for the command has no limit,
  ## and the lease is given back only after it.
  result = LeaseExecutionResult(
    state: esWaitingForLease
  )
  result.leaseId = lease.id.value
  var commandEnded = false
  try:
    # Resolved before the lease is marked starting, so a refused variable
    # releases a lease that never started anything (the `finally` below).
    let cap = resolveMemoryCap(lease.memoryCap, memoryCapMode, memoryCapEnv,
      nested = parentLeaseFromEnvironment().isSome,
      modeReason = memoryCapModeReason)
    if cap.error.len > 0:
      raise newException(ValueError, cap.error)
    if not signals.beforeLaunch.isNil:
      result.stoppedBySignal = signals.beforeLaunch()
      if result.stoppedBySignal != 0:
        return # the `finally` below gives the lease back
    result.state = esStarting
    lease.markStarting()
    var spec = command
    # A reclaimed grant runs at the lower weight, whatever the caller asked.
    spec.niceIncrement = max(spec.niceIncrement, lease.reclaimedNice())
    spec.applyMemoryCap(cap)
    if placeTree:
      spec.applyPlacement(session.treePlacement(lease, root = cgroupRoot,
        jobPriorityOn = jobPriorityOn, qosOn = qosOn))
    if exportParentLease:
      spec.env.add(lease.parentLeaseEnvEntry())
      spec.env.add(lease.parentCpuEnvEntry())
      spec.env.add(lease.parentMemoryEnvEntry())
    var graceProblem = ""
    if signals.stopEndsLeaf:
      spec.stopEndsLeaf = true
      spec.stopVerb = "runquota acquire"
      spec.stopGraceMillis = stopGraceMillisFor(signals.stopGraceGiven,
        graceProblem)
      if graceProblem.len > 0:
        result.leafLines.add("runquota acquire: " & graceProblem)
    var child = signals.launchCommand(spec)
    result.memoryCapNote = cap.memoryCapNotEnforced(child.info)
    result.backend = child.info.backend
    result.cgroupPath = child.info.cgroupPath
    result.cgroupProblem = child.info.cgroupProblem
    result.state = esRunning
    try:
      lease.markRunning(
        childProcessId = child.info.processId,
        processGroupId = child.info.processGroupId,
        cleanupRegistered = true,
        witnessPath = child.info.witnessPath
      )
    except CatchableError:
      # THE DAEMON DID NOT ANSWER THE REPORT: the child may be in no lease
      # file, so nothing would charge it. It is ended, and the error goes on.
      child.endChildOfUnansweredLease()
      child.close()
      raise
    let completion = child.waitForCompletion()
    # The own leaf, settled before the lease is finished (`settleOwnLeaf`).
    let settle = child.settleOwnLeaf()
    # Retired at once: from here the launcher settled the leaf itself.
    when defined(linux):
      child.stopLeafGuard()
    result.leafLines.add(leafSettleLines("runquota acquire", settle,
      child.stopGraceMillis))
    child.close()
    # The command's verdict, settled before anything that talks to the
    # daemon: a daemon lost at the finish must not change it.
    let outcome = finishOutcome(completion)
    let capBlock = completion.finishMemoryCap(cap)
    result.memoryCapReport = memoryCapReport(command.argv.join(" "),
      commandStatsId, lease.memoryCap, capBlock,
      killed = outcome.kind == lfCapExceeded,
        killBytes = cap.warnFirstKillBytes)
    result.process = completion
    result.stdoutBytes = completion.stdoutBytes
    result.stderrBytes = completion.stderrBytes
    commandEnded = true
    if not settle.leafEmpty:
      # Not finished: the daemon holds the lease while the leaf it was told
      # of (the witness) still has processes.
      result.leafHeld = true
      return
    try:
      lease.finish(
        outcome = outcome,
        peakMemoryBytes = completion.peakResidentMemoryBytes,
        processCount = completion.processCount,
        totals = completion.totals,
        cpuProfile = completion.cpuProfile,
        sizing = completion.finishSizing(),
        memoryCap = capBlock,
        partialTree = completion.figuresCoverPartOfTree(),
        memoryFigures = completion.finishMemoryFigures()
      )
    except CatchableError as lost:
      result.daemonLost = lost.msg
      return
    result.leaseFinishedSent = true
    result.state = esFinished
  except CatchableError:
    if lease.active and lease.state == leaseClientStarting:
      lease.finish(outcome = launchFailed())
      result.leaseFinishedSent = true
      result.state = esFinished
    raise
  finally:
    # Nothing is released over a connection already lost at the finish.
    # Nor a lease whose stopped step still has processes in its leaf.
    if releaseAfterFinish and lease.active and result.daemonLost.len == 0 and
        not result.leafHeld:
      if commandEnded:
        try:
          lease.release()
          result.leaseReleased = true
          result.state = esReleased
        except CatchableError as lost:
          result.daemonLost = lost.msg
      else:
        lease.release()
        result.leaseReleased = true
        result.state = esReleased

proc runWithLease*(session: var RunQuotaSession; request: ResourceRequest;
                   command: CommandSpec; releaseAfterFinish = true;
                   waitForQueued = false;
                   exportParentLease = true;
                   placeTree = true;
                   cgroupRoot = currentCgroupRoot();
                   jobPriorityOn = currentJobPriorityOn();
                   qosOn = currentQosOn();
                   memoryCapMode = mcmOff;
                   memoryCapEnv = memoryCapFromEnvironment();
                   memoryCapModeReason = "";
                   signals = TerminationHooks()):
    LeaseExecutionResult =
  ## `exportParentLease` gives the child `RUNQUOTA_PARENT_LEASE` naming the
  ## lease it runs under. It is layered over `command.env`, so it also
  ## replaces a value the launcher itself inherited: the nearest supervisor
  ## is the one whose capacity the tree runs in.
  ##
  ## `placeTree` creates the tree in its session group's cgroup (or the
  ## reclaimed subtree) under `cgroupRoot` when placement is on there
  ## (`treePlacement`); a caller that placed `command` itself passes false.
  ## The default root reads only the environment, so placement is on only
  ## when `RUNQUOTA_CGROUP_ROOT` names a root; a launcher that honours the
  ## host file's switch passes the root it resolved with it.
  ##
  ## `memoryCapMode` is the host file's `[enforcement] memoryCap`, read by
  ## the caller (this library reads no host file), and `memoryCapEnv` the
  ## per-run override: together with the grant they decide the tree's memory
  ## cap (`resolveMemoryCap`). A value of the variable that is not one raises
  ## before anything is launched, and the lease is released. Its default is
  ## OFF, which measures nothing: a caller that places trees and wants their
  ## whole memory and CPU passes the host's mode.
  ## `memoryCapModeReason` says why the mode is what it is when the caller
  ## narrowed a default (`MemoryCapModeChoice.reason`).
  var lease =
    if waitForQueued:
      session.requestLeaseWaiting(request)
    else:
      session.requestLease(request)
  session.runWithGrantedLease(lease, request.commandStatsId, command,
    releaseAfterFinish = releaseAfterFinish,
    exportParentLease = exportParentLease, placeTree = placeTree,
    cgroupRoot = cgroupRoot, jobPriorityOn = jobPriorityOn, qosOn = qosOn,
    memoryCapMode = memoryCapMode, memoryCapEnv = memoryCapEnv,
    memoryCapModeReason = memoryCapModeReason, signals = signals)

proc runWithLease*(session: var RunQuotaSession; request: ResourceRequest;
                   argv: openArray[string]; cwd = ""; env: openArray[string] = [];
                   stdoutLimit = DefaultOutputLimit;
                   stderrLimit = DefaultOutputLimit;
                   waitForQueued = false;
                   cgroupRoot = currentCgroupRoot();
                   jobPriorityOn = currentJobPriorityOn();
                   qosOn = currentQosOn();
                   memoryCapMode = mcmOff;
                   memoryCapEnv = memoryCapFromEnvironment();
                   memoryCapModeReason = "";
                   signals = TerminationHooks()):
    LeaseExecutionResult =
  session.runWithLease(
    request,
    commandSpec(
      argv,
      cwd = cwd,
      env = env,
      stdoutLimit = stdoutLimit,
      stderrLimit = stderrLimit
    ),
    waitForQueued = waitForQueued,
    cgroupRoot = cgroupRoot,
    jobPriorityOn = jobPriorityOn,
    qosOn = qosOn,
    memoryCapMode = memoryCapMode,
    memoryCapEnv = memoryCapEnv,
    memoryCapModeReason = memoryCapModeReason,
    signals = signals
  )
