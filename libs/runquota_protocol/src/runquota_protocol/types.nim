import runquota_core
import runquota_core/cpu_profile
import runquota_codec
import runquota_ladder

export cpu_profile

type
  LibraryInfo* = object
    name*: string

  RqspMessageKind* = enum
    rqHello = 1
    rqHelloOk = 2
    rqRegisterSession = 3
    rqSessionRegistered = 4
    rqCloseSession = 5
    rqSessionClosed = 6
    rqRequestLease = 7
    rqLeaseGranted = 8
    rqLeaseDenied = 9
    rqReleaseLease = 10
    rqLeaseReleased = 11
    rqStatusRequest = 12
    rqStatusResponse = 13
    rqError = 14
    rqLeaseStarting = 15
    rqLeaseStartingAck = 16
    rqLeaseRunning = 17
    rqLeaseRunningAck = 18
    rqLeaseFinished = 19
    rqLeaseFinishedAck = 20
    rqOfferCandidates = 21
    rqLeaseDecisionBatch = 22
    rqGrantNext = 23
    rqInspectionRequest = 24
    rqInspectionResponse = 25
    rqLeaseObservation = 26
    rqStatsQuery = 27
    rqStatsResponse = 28
    rqDeferredObservations = 29
    rqDeclareExtension = 30
    rqExtensionDeclared = 31
    rqExtensionRow = 32
    rqReloadHostConfig = 33
      ## Re-read the host budget file. The request carries NO VALUES: the
      ## daemon reads the file it was started with, which only the host's
      ## administrators can write, so any client that may connect may ask --
      ## the answer can only be the budget the operator wrote down.
    rqHostConfigReloaded = 34
    rqDeclarePools = 35
      ## A session states the named pools its own work uses and the capacity
      ## it expects each to have. The daemon admits against a declared pool
      ## only where neither the host file nor a `runquotad` flag sizes it, and
      ## only while a session that declared it is open. Sent only to a daemon
      ## whose `HelloOk` reports protocol minor >= `PoolDeclarationsMinor`:
      ## an older one closes the connection on a kind it does not know, and
      ## the session with it.
    rqPoolsDeclared = 36
    rqRetireDaemon = 37
      ## Ask the daemon to make way for another build of itself: stop taking
      ## connections and exit once no client connection is open, so the next
      ## client starts the runquotad it ships. The request names the image
      ## digest the client would start; a daemon running exactly that image
      ## answers `retirementCurrent` and changes nothing. An empty digest asks
      ## unconditionally (`runquota daemon stop`). Sent only to a daemon whose
      ## `HelloOk` reports protocol minor >= `RetirementMinor`, for the reason
      ## `rqDeclarePools` gives.
    rqDaemonRetirement = 38
    rqUpdateSessionGroup = 39
      ## Change a session group's priority or cache deadline while it runs.
      ## Accepted from any connection whose peer credentials name the group's
      ## owner, with or without a session of its own, so a launcher that holds
      ## no lease can keep its group's attributes current; refused for a group
      ## another owner holds. Sent only to a daemon whose `HelloOk` reports
      ## protocol minor >= `SessionGroupsMinor`, for the reason
      ## `rqDeclarePools` gives.
    rqSessionGroupUpdated = 40
    rqRequestSubLease = 41
      ## Ask for a lease carved out of a lease the caller's process tree
      ## already runs under (`RUNQUOTA_PARENT_LEASE`), instead of from the
      ## host ledger. Answered with `rqLeaseDecisionBatch`, one decision; a
      ## queued sub-lease is delivered by `rqGrantNext`. Sent only to a daemon
      ## whose `HelloOk` reports protocol minor >= `SubLeaseMinor`, for the
      ## reason `rqDeclarePools` gives.
    rqLeaseGrowRequest = 42
      ## The holder of a RESIZABLE lease asks to grow towards a width within
      ## its range. Answered with `rqLeaseResize`; the growth itself happens
      ## in admission passes, in the configured admission order.
    rqLeaseResize = 43
      ## The daemon's answer to `rqLeaseGrowRequest` and `rqLeaseResized`:
      ## the width the lease's jobserver should follow now. RQSP is request
      ## and response, so a target set in an admission pass reaches the
      ## client in the answer to its next report.
    rqLeaseResized = 44
      ## The holder of a resizable lease reports the width its jobserver
      ## holds now (tokens in circulation plus the implicit one). Sent
      ## periodically while the command runs; answered with `rqLeaseResize`.
      ## All three are sent only to a daemon whose `HelloOk` reports protocol
      ## minor >= `NegotiatedWidthsMinor`, for the reason `rqDeclarePools`
      ## gives.
    rqPressureReport = 45
      ## ONE-WAY: an invocation's build-wait pressure since its previous
      ## report (held-up time, the wall time it covers, and its long waits).
      ## Never answered, like `rqLeaseObservation`, so a report adds no
      ## round trip to the build it measures; a refusal is counted by the
      ## daemon instead. Accepted only on the connection that registered the
      ## session it names.
    rqQueryPressure = 46
      ## Read the daemon's pressure figures (host, groups, open sessions).
      ## Answered with `rqPressureAnswer`.
    rqPressureAnswer = 47
      ## Both are sent only to a daemon whose `HelloOk` reports protocol
      ## minor >= `PressureMinor`, for the reason `rqDeclarePools` gives.
    rqQuerySizing = 48
      ## Ask for per-project resource profiles, a sizing replay at N CPUs,
      ## or a page of the sizing export (`QuerySizingMessage.what`).
      ## Answered with `rqSizingAnswer`. Read-only, any connection.
    rqSizingAnswer = 49
      ## Both are sent only to a daemon whose `HelloOk` reports protocol
      ## minor >= `SizingMinor`, for the reason `rqDeclarePools` gives.
    rqRegisterVirtualMachine = 50
      ## Register a virtual machine the caller is about to start: a lease of
      ## the VM's whole shape (its vCPUs and RAM) on a host machine, held
      ## for the VM's life. Answered with `rqLeaseDecisionBatch`, one
      ## decision; a queued registration is delivered by `rqGrantNext`.
    rqVirtualMachineStarted = 51
      ## The registered VM is running: its host process (watched as the
      ## lease's child) and its link address. Answered with
      ## `rqVirtualMachineStartedAck`.
    rqVirtualMachineStartedAck = 52
    rqMachineLink = 53
      ## A guest daemon attaches its host link. Sent only on a link
      ## transport (vsock), never on the rendezvous socket; answered with
      ## `rqMachineLinked`.
    rqMachineLinked = 54
    rqMachineReport = 55
      ## ONE-WAY, on an attached link: what the guest daemon's leases hold
      ## now, and optionally its busy CPU and pressure. The four kinds above
      ## and this one are sent only to a daemon whose `HelloOk` reports
      ## protocol minor >= `VirtualMachinesMinor`.
    rqExpectGrowth = 56
      ## Declare, clear or read a command's expected memory growth
      ## (`runquota expect-growth`): the declared cap the next grants of that
      ## command stats id honour. Answered with `rqGrowthExpectation`. Any
      ## connection: the request names no session, and the declaration is
      ## recorded with the peer's uid. Sent only to a daemon whose `HelloOk`
      ## reports protocol minor >= `MemoryCapMinor`, for the reason
      ## `rqDeclarePools` gives.
    rqGrowthExpectation = 57
    rqLeaseNarrow = 58
      ## The lease holder lowers its own target (`LeaseNarrowMessage`).
      ## Answered with `rqLeaseResize`, under `rqLeaseResized`'s ownership
      ## rules. Sent only to a daemon whose `HelloOk` reports protocol minor
      ## >= `ClientNarrowMinor`.
    rqDeclareLeasePlan = 59
      ## The lease holder states the width it plans to use from now on
      ## (`DeclareLeasePlanMessage`), as advice to predictive admission.
      ## Answered with `rqLeaseResize`; same rules and minor as
      ## `rqLeaseNarrow`.
    rqDeclareIdentity = 60
      ## ONE-WAY, never answered: a repository's or a task's whole content,
      ## sent once per connection before the first finish that names the
      ## task (`IdentityMinor`).
    rqExportSince = 61
      ## The fleet shipper asks for the next artifacts (`FleetExportMinor`,
      ## host administrator only). Answered with `rqExportAnswer`.
    rqExportAnswer = 62
    rqAckExport = 63
      ## The shipper's outcome: the hub committed up to a seq, or the
      ## attempt failed. Answered with `rqExportAcked`.
    rqExportAcked = 64
    rqBackfillJournal = 65
      ## `runquota fleet ship --backfill-since`: journal every row of the
      ## journal's host started since a date (`FleetBackfillMinor`, host
      ## administrator only). Answered with `rqBackfillAnswer`.
    rqBackfillAnswer = 66
    rqShareConsent = 67
      ## `runquota fleet share on|off` (`FleetConsentMinor`): the caller's
      ## own consent, for any owner; the daemon takes the owner from the
      ## peer credentials. Answered with `rqShareAnswer`.
    rqShareAnswer = 68
    rqRecordBenchmark = 69
      ## `RecordBenchmarkMinor`: a benchmark record (a suite's results, the
      ## claimed commit and ref, the job's OIDC token) for the daemon to
      ## stamp with its host, hardware, the caller and the time, and write.
      ## Answered with `rqBenchmarkRecorded`.
    rqBenchmarkRecorded = 70
    rqRunExtensionRow = 71
      ## One row of a RUN-KEYED extension table, attached to the run the
      ## session registered (`RunExtensionMinor`). One-way, like
      ## `rqExtensionRow`.
    rqReleaseLostLease = 72
      ## `runquota leases release`: a host administrator ends a lease whose
      ## client is lost and which the daemon cannot see an end of. Answered
      ## with `rqLostLeaseRelease`. Sent only to a daemon whose `HelloOk`
      ## reports protocol minor >= `LeaseWitnessMinor`, for the reason
      ## `rqDeclarePools` gives.
    rqLostLeaseRelease = 73

  MessageKind* = RqspMessageKind

  FrameHeader* = object
    version*: uint16
    headerLen*: uint16
    messageKind*: RqspMessageKind
    flags*: uint16
    requestId*: uint64
    payloadLen*: uint32

  RqspFrame* = object
    header*: FrameHeader
    payload*: string

  FlowControlLimits* = object
    maxInflightRequests*: uint32
    maxFrameBytes*: uint32
    maxCandidatesPerBatch*: uint32
    maxLeaseDecisionsPerBatch*: uint32

  HelloMessage* = object
    clientName*: string
    clientVersion*: string
    minProtocolMajor*: uint16
    maxProtocolMajor*: uint16
    processId*: uint64
    userId*: uint64
    desiredCapabilities*: string

  HelloOkMessage* = object
    selectedProtocolMajor*: uint16
    selectedProtocolMinor*: uint16
    daemonId*: uint64
    daemonVersion*: string
    capabilities*: CapabilityRecord
    flow*: FlowControlLimits
    connectionClass*: string
      ## The reservation class of the socket this connection arrived on
      ## (`ClassSocketsMinor`), or empty on the shared socket. Sent as an
      ## optional trailing string, only when non-empty -- or always, empty
      ## or not, when ``sendDaemonRunId`` is set.
    daemonRunId*: uint64
      ## The random identifier the daemon took for this run at start
      ## (`DaemonRunMinor`); 0 from a daemon below that minor, which names
      ## no run. A lease reference that crosses a connection carries it.
    sendDaemonRunId*: bool
      ## Encoder: write ``daemonRunId`` (the client announced
      ## `DaemonRunMinor`). Decoder: set when the identifier was present.

  SessionGroupDeclaration* = object
    ## The session group a session joins, and the attributes the group
    ## starts with if this session is the one that creates it.
    ##
    ## AN EMPTY ``name`` MEANS "NO GROUP": the daemon places the session in
    ## its owner's ``interactive`` group and ignores the attributes. It is
    ## also what an older client says by sending nothing, so the two cannot
    ## mean different things.
    ##
    ## THE ATTRIBUTES ARE INITIAL VALUES ONLY. A group outlives any one of its
    ## sessions, and a launcher changes its attributes with
    ## ``UpdateSessionGroup``; every process below the launcher still carries
    ## the launcher's START-UP environment, so a session that joins an
    ## existing group must not reset what the launcher has since set.
    name*: string
    priorityPresent*: bool
    priority*: SessionPriority
    cacheDeadlinePresent*: bool
    cacheDeadlineUnixMillis*: uint64
      ## Absolute UTC time, milliseconds since the Unix epoch, at which the
      ## group's provider prompt cache expires if it keeps waiting.
    className*: string
      ## The group's class (`RUNQUOTA_CLASS`), or empty for none. Like the
      ## attributes, it is applied only by the session that creates the
      ## group. A session that names a class and no group joins its owner's
      ## group named after the class. Travels in its own trailing block of
      ## `RegisterSession`, only to a daemon at `ClassesMinor` or above.

  RunAttribution* = object
    ## A run's attribution, as its client states it. Each field is empty
    ## when not stated, and the daemon then writes NULL, never "".
    workspaceId*: string
      ## A stable id for the workspace, never a path; at most
      ## `MaxAttributionBytes`.
    gitCommit*: string
      ## The commit checked out: 40 or 64 lowercase hex digits.
    gitBranch*: string
      ## The branch checked out, at most `MaxAttributionBytes`; empty on a
      ## detached head.

  RegisterSessionMessage* = object
    name*: string
    version*: string
    metadata*: DynamicMetadata
    group*: SessionGroupDeclaration
      ## Travels as an OPTIONAL TRAILING BLOCK, written only when ``name`` is
      ## not empty and only to a daemon at ``SessionGroupsMinor`` or above:
      ## an older daemon refuses a RegisterSession with trailing bytes.
    project*: string
    entryPoint*: string
      ## Sizing declarations (`SizingMinor`): what project this session works
      ## for and through which entry point (`build`, `test`, a CI job name).
      ## Empty means not declared. Travel as a trailing block after the
      ## group block, written only to a daemon at `SizingMinor` or above.
    attribution*: RunAttribution
      ## What the session's run was built from (`RunAttributionMinor`): the
      ## workspace, commit and branch the daemon writes into the run's
      ## `runs` row. Travels as a trailing block after the class block,
      ## written only to a daemon at `RunAttributionMinor` or above and
      ## only when something is stated.

  SessionRegisteredMessage* = object
    sessionId*: SessionId

  CloseSessionMessage* = object
    sessionId*: SessionId

  SessionClosedMessage* = object
    sessionId*: SessionId

  ClientEstimate* = object
    ## What the CLIENT already believes this work costs, carried with the
    ## request so that admission needs no round trip at the moment of
    ## asking.
    ##
    ## ``supplied`` is a separate field rather than "zero means absent"
    ## because zero is a legitimate estimate and because the whole point of
    ## the field is to distinguish two daemon behaviours: a supplied
    ## estimate is used UNMODIFIED, and the daemon's own learned table is
    ## the FALLBACK WHEN NONE IS SUPPLIED rather than a check on one that
    ## is. A sentinel would have made "none was supplied" unstatable, and
    ## with it the rule.
    ##
    ## The daemon MUST NOT clamp, second-guess, or validate ``memoryBytes``
    ## against its own table. The client may have got it from its own cache
    ## or from the published aggregate table; RunQuota expresses no opinion
    ## about that cache. The trust rests on estimates coming from
    ## cooperating tools, not on containment: the daemon charges the
    ## estimate to the ONE host-wide ledger as declared, so an
    ## under-declared one frees capacity another user may then be granted.
    supplied*: bool
    memoryBytes*: uint64

  ExpectedMemory* = object
    ## The memory the client EXPECTS the work to peak at, for a command
    ## RunQuota has not yet measured (`ExpectedMemoryMinor`). When no
    ## estimate is supplied it sizes admission (the larger of it and the
    ## reservation), whether or not the request's command stats id has a
    ## learned memory figure: the caller's statement about this run wins
    ## over a figure learned from other runs (since 2026-12-10). It is never
    ## a memory cap and never written into the learned table; the learned
    ## figure still sets the cap.
    ##
    ## ``present`` is a separate field rather than "zero means absent" for
    ## the reason `ClientEstimate.supplied` is: "no hint was sent" must be
    ## statable apart from any figure, so the lease can record which it was.
    present*: bool
    bytes*: uint64

  IoChoice* = enum
    ## Who chose a request's I/O class: the client, the daemon's learned
    ## class, or nobody.
    icNone
      ## Nobody: an oblivious client. The daemon applies the class it
      ## learned for the command to a request that arrives as `normal`.
    icDeclared
      ## The client declared ``resources.ioClass`` (`--io-class`), `normal`
      ## included: used as sent, and charged IO slots as before.
    icLearned
      ## The client sends the class it LEARNED (``learnedIoClass``), which
      ## is judged by the I/O pressure gate only and charges no IO slot;
      ## ``resources.ioClass`` stays as declared (normal).

  WidthRange* = object
    ## A request's CPU as a RANGE (negotiated widths). The daemon grants the
    ## widest value in ``minMilli .. preferredMilli`` that is free, at least
    ## ``minMilli``, and the request waits while not even that fits.
    ##
    ## ``present = false`` is a request for exactly its resource vector's
    ## CPU, which is all a peer below ``NegotiatedWidthsMinor`` can say; the
    ## encoders write the range only when it is present, so such a message
    ## is byte-identical to one from before ranges existed.
    ##
    ## ``resizable`` says the client follows a moving width (a jobserver
    ## that issues and withholds tokens): the daemon may then widen the lease
    ## while it runs and narrow it back, with `LeaseResize`.
    present*: bool
    minMilli*: uint32
    preferredMilli*: uint32
    resizable*: bool
    acceptsReclaimed*: bool
      ## The client runs a RECLAIMED grant (one admitted into CPU the
      ## daemon predicts the running leases' tails leave free) at a lower
      ## scheduling weight, and so may be given one. Only a launcher that
      ## lowers the tree's weight may set it; an older daemon ignores it.
    memoryPerSlot*: bool
      ## The request's memory figure is the reservation for EACH WHOLE SLOT
      ## (1000 milli-CPU) of the width, not for the whole lease
      ## (`MemoryPerSlotMinor`). The daemon judges the request at its
      ## minimum width's memory and, at the grant, reserves the memory of
      ## the widest width in the range that memory leaves room for; that
      ## width then caps the range. A daemon below the minor ignores the
      ## bit, so a client sends it only to a daemon at that minor or above.
    preferredDefault*: bool
      ## ``preferredMilli`` is the client's DEFAULT, not a width its caller
      ## chose (`LearnedWidthMinor`): the daemon may put the command's
      ## learned width in its place (`runquota_daemon/learned_width`). A
      ## daemon below the minor ignores the bit and grants within the range
      ## as sent, which is what the client asked for before the bit existed.
    ioChoice*: IoChoice
    learnedIoClass*: IoClass
      ## With ``icLearned``: `normal` or `io-heavy` (a learned class is never
      ## exclusive-io). Both travel in the block's flags (bits 2-3), which a
      ## daemon below `IoMinor` ignores: to it the request is as before.

  LeaseRequestMessage* = object
    sessionId*: SessionId
    label*: string
    commandStatsId*: string
    resources*: ResourceVector
    deadline*: Deadline
    priority*: PriorityClass
    purpose*: LeasePurpose
    metadata*: DynamicMetadata
    estimate*: ClientEstimate
    width*: WidthRange
      ## Optional trailing block (protocol minor ``NegotiatedWidthsMinor``).
    recordRequester*: bool
      ## Record the requesting client's OWN identity as this lease's child in
      ## the lease file from the grant on (`DaemonRunMinor`; see
      ## `RequesterRecordBit`). A trailing flags word after the width block,
      ## which is then always written.
    expectedMemory*: ExpectedMemory
      ## The expected peak (`ExpectedMemoryMinor`; see `ExpectedMemoryBit`):
      ## announced by a bit of the requester flags word, which is then
      ## always written, and carried as one u64 after it.
    stateDependentPeak*: bool
      ## The command's peak depends on state the command does not name (an
      ## incremental tool's persistent output), so the daemon grants it no
      ## learned memory cap (`StateDependentPeakMinor`; see
      ## `StateDependentPeakBit`). A bit of the requester flags word, which is
      ## then always written; no bytes follow it.
    memoryIsDefault*: bool
      ## ``resources.memory`` is the client's built-in default, not a figure
      ## its caller chose (`SizedSubLeaseMinor`; see `MemoryIsDefaultBit`).
    timeLimitMillis*: uint64
      ## The client ends the command when it has run this long
      ## (`TimeLimitMinor`; see `TimeLimitBit`); 0: no limit stated.

  RequestSubLeaseMessage* = object
    ## A lease granted from a PARENT lease's width and memory, never from
    ## the host ledger: the parent already holds that capacity on the host,
    ## and the process asking for it runs inside the tree the parent's
    ## supervisor launched. Asking the host instead is the hold-and-wait the
    ## nested-bridge design removes: once parents fill the host budget, a
    ## child that queues on the host waits for capacity only its own parent
    ## can release.
    ##
    ## THE CPU IS A RANGE. The daemon grants the widest value in
    ## ``cpuMinMilli .. cpuPreferredMilli`` that the parent's CPU not held by
    ## its other sub-leases allows, and queues the request while not even the
    ## minimum fits. ``memoryBytes`` of 0 means "inside the parent's own
    ## reservation": nothing more is held for it.
    sessionId*: SessionId
    parentLeaseId*: LeaseId
    clientCandidateId*: uint64
    label*: string
    commandStatsId*: string
    cpuMinMilli*: uint32
    cpuPreferredMilli*: uint32
    memoryBytes*: uint64
    parentRunId*: uint64
      ## The daemon run the parent lease was granted under
      ## (`DaemonRunMinor`); a reference from another run is refused.
    sendParentRunId*: bool
      ## Encoder: write ``parentRunId`` (the daemon is at `DaemonRunMinor`
      ## or above). Decoder: set when it was present; a daemon at that
      ## minor refuses a request without it, since its parent names no run.
    memoryClampable*: bool
      ## ``memoryBytes`` may be clamped to the parent's FREE memory (the
      ## parent's memory not held by its other sub-leases), 0 included,
      ## instead of the request queueing or being denied for memory
      ## (`FreeMemoryClampMinor`, `SubLeaseMemoryClampBit`). Carried in a
      ## trailing flags word after ``parentRunId``, written only when set
      ## (and so only with ``sendParentRunId``).
    memorySized*: bool
      ## ``memoryBytes`` is what a build action declares, and the sub-lease
      ## holds memory inside its parent (`SizedSubLeaseMinor`,
      ## `SubLeaseSizedBit`). Carried in the same flags word; never set
      ## together with ``memoryClampable``.

  LeaseCandidate* = object
    clientCandidateId*: uint64
    label*: string
    commandStatsId*: string
    resources*: ResourceVector
    deadline*: Deadline
    priority*: PriorityClass
    purpose*: LeasePurpose
    metadata*: DynamicMetadata
    estimate*: ClientEstimate
    width*: WidthRange
      ## Travels in the offer's optional trailing width block, one entry per
      ## candidate, written only when some candidate has a range.
    recordRequester*: bool
      ## As `LeaseRequestMessage.recordRequester`, in the offer's optional
      ## trailing flags block (one word per candidate, after the width block).
    expectedMemory*: ExpectedMemory
      ## As `LeaseRequestMessage.expectedMemory`: its bit in the candidate's
      ## requester flags word, its bytes in the offer's parallel expected-peak
      ## block after the flags block (one u64 per candidate, 0 where absent).
    stateDependentPeak*: bool
      ## As `LeaseRequestMessage.stateDependentPeak`: its bit in the
      ## candidate's requester flags word, and nothing else.
    memoryIsDefault*: bool
      ## As `LeaseRequestMessage.memoryIsDefault`.
    timeLimitMillis*: uint64
      ## As `LeaseRequestMessage.timeLimitMillis`.

  CandidateOfferMessage* = object
    sessionId*: SessionId
    candidates*: seq[LeaseCandidate]

  LeaseDecisionKind* = enum
    leaseDecisionQueued
    leaseDecisionGranted
    leaseDecisionDenied

  LeaseDecision* = object
    clientCandidateId*: uint64
    leaseId*: LeaseId
    kind*: LeaseDecisionKind
    resources*: ResourceVector
    diagnostic*: Diagnostic
    reclaimed*: bool
      ## A grant into predicted slack: the client runs its tree at the
      ## lower weight. Travels in the batch's optional trailing flags block.
    memoryCap*: GrantMemoryCap
      ## The memory cap the daemon computed for a granted host lease
      ## (`MemoryCapMinor`). Travels after the flags block, flagged per
      ## decision; `known` is false when the decision carries none.

  LeaseDecisionBatchMessage* = object
    sessionId*: SessionId
    decisions*: seq[LeaseDecision]

  GrantNextMessage* = object
    sessionId*: SessionId

  LeaseGrantedMessage* = object
    sessionId*: SessionId
    leaseId*: LeaseId
    resources*: ResourceVector
    reclaimed*: bool
      ## See ``LeaseDecision.reclaimed``; an optional trailing flags word.
    memoryCap*: GrantMemoryCap
      ## See ``LeaseDecision.memoryCap``; flagged in the trailing flags
      ## word and carried after it.

  LeaseDeniedMessage* = object
    sessionId*: SessionId
    diagnostic*: Diagnostic

  ReleaseLeaseMessage* = object
    sessionId*: SessionId
    leaseId*: LeaseId

  LeaseReleasedMessage* = object
    sessionId*: SessionId
    leaseId*: LeaseId

  LeaseStartingMessage* = object
    sessionId*: SessionId
    leaseId*: LeaseId

  LeaseStartingAckMessage* = object
    sessionId*: SessionId
    leaseId*: LeaseId

  LeaseRunningMessage* = object
    sessionId*: SessionId
    leaseId*: LeaseId
    childProcessId*: uint64
    processGroupId*: uint64
    cleanupRegistered*: bool
    witnessPath*: string
      ## The cgroup directory the client created for this lease's tree alone,
      ## or "": what tells the daemon that the tree has ended when the client
      ## is lost. Sent only to a daemon at ``LeaseWitnessMinor`` or above.

  LeaseRunningAckMessage* = object
    sessionId*: SessionId
    leaseId*: LeaseId

  KillEvidence* = object
    ## What a supervisor SAW when it says a process was killed.
    ##
    ## A KILL CLAIM WITHOUT EVIDENCE IS THE STATE THIS TYPE ABOLISHES.
    ## The observation store's execution spine requires that a row MUST NOT carry a termination its other columns
    ## contradict, and the pair that cannot both be true is a kill beside
    ## exit status 0 with no signal: the kill says the supervisor ENDED
    ## this process, the clean exit says it ended of its own accord and
    ## succeeded. That row is immutable once written and unfalsifiable, and no
    ## later reader can tell it from a measurement.
    ##
    ## A VARIANT RATHER THAN TWO INTEGERS, so the state is not refused but
    ## ABSENT. Two independent fields make "both zero" statable, and
    ## anything statable eventually gets stated; one field per arm makes
    ## the conjunction impossible to write down. The remaining hole --
    ## naming an arm and leaving its single integer at zero -- is closed
    ## by ``killedBySignal``/``killedWithExitCode``, which are the only
    ## way to name one and refuse zero.
    ##
    ## SIGNAL AND EXIT STATUS ARE STILL BOTH ACCEPTABLE EVIDENCE. A
    ## supervisor on POSIX that reaped its child knows the signal; one
    ## that only holds a status integer (Windows, or a wrapper that
    ## reports 128+N) knows the exit code. Either falsifies the claim,
    ## which is all the spine asks for.
    case bySignal*: bool
    of true:
      signal*: uint32
    of false:
      exitCode*: uint32

  LeaseFinishKind* = enum
    ## The CONCLUSION a supervising client reached about its own
    ## execution. Each arm of ``LeaseFinish`` carries exactly the evidence
    ## its conclusion requires and nothing else.
    ##
    ## ``lfTimedOut`` IS HERE BECAUSE THE SPINE HAS NOWHERE ELSE TO LEARN
    ## IT. The observation store's ``termination`` column names ``timeout``
    ## as one of its five kinds, and no other member could produce it: a
    ## deadline is a POLICY THE CLIENT HOLDS, RunQuota imposes none, and
    ## every fact that reaches the daemon about a timed-out execution -- a
    ## non-zero exit, a kill signal -- is indistinguishable from an
    ## ordinary kill. Without this member a timed-out execution landed on
    ## the spine as ``signalled``, which is true and useless.
    lfSucceeded
    lfFailed
    lfCrashed
    lfOomKilled
    lfCancelled
    lfLaunchFailed
    lfTimedOut
    lfCapExceeded
      ## The tree was killed by the memory cap ITS OWN GRANT carried
      ## (`MemoryCapMinor`). Appended, so every earlier ordinal on the wire
      ## keeps its meaning. ``lfOomKilled`` keeps meaning "killed for memory
      ## by something other than that cap" (a host-wide OOM, an ancestor's
      ## limit). A cap-exceeded finish is an issue to report, never a
      ## measurement of what the command needs, so the daemon learns nothing
      ## from it; it carries kill evidence for the same reason an OOM kill
      ## does, and it is malformed without the finish's memory-cap block.

  LeaseFinish* = object
    ## Why an execution ended, as the supervising client saw it, together
    ## with the evidence for it.
    ##
    ## ONE FIELD NAMES THE CONCLUSION. It replaced four independently
    ## settable ones -- an outcome enum, an exit code, a signal and an
    ## ``hardLimitOrOom`` flag -- whose combinations included states that
    ## cannot be true, and which the daemon therefore had to refuse at
    ## runtime. The refusals are gone because the states are: a defect
    ## that has no representation needs no handling.
    ##
    ## ``lfSucceeded`` CARRIES NOTHING, which is the whole of the second
    ## impossible state. A finish that says the work succeeded cannot also
    ## hand over a kill's evidence or a non-zero exit, because there is no
    ## field to put one in.
    ##
    ## ``lfFailed`` AND ``lfCrashed`` CARRY DIFFERENT THINGS ON PURPOSE. A
    ## process that died of a signal has no exit status at all, so
    ## ``lfCrashed`` names the signal and the spine records ``exit_status
    ## = 0`` meaning "not applicable"; a process that returned a status
    ## names it, and the constructor refuses zero because "failed with
    ## exit status 0" is the same contradiction in a smaller costume.
    case kind*: LeaseFinishKind
    of lfSucceeded:
      discard
    of lfFailed:
      exitCode*: uint32
    of lfCrashed:
      crashSignal*: uint32
    of lfOomKilled, lfTimedOut, lfCapExceeded:
      kill*: KillEvidence
    of lfCancelled, lfLaunchFailed:
      discard

  FinishMemoryFigures* = object
    ## Three memory figures of a tree, for the record: no reservation, cap or
    ## request size is computed from them. Each has a flag of its own,
    ## because one that was not measured is unknown and not 0.
    needKnown*: bool
    needBytes*: uint64
      ## The largest reading of the memory the tree could not have given back:
      ## without the clean page cache that the kernel drops when it needs the
      ## room. What was used only between two readings is not in it.
    needCoversRun*: bool
      ## The readings behind `needBytes` went on to the end of the run;
      ## without it they stopped earlier, and a later need is missing.
    leafPeakKnown*: bool
    leafPeakBytes*: uint64
      ## The `memory.peak` of the tree's own cgroup, page cache included.
    leafSwapPeakKnown*: bool
    leafSwapPeakBytes*: uint64
      ## The `memory.swap.peak` of the same cgroup, which its `memory.peak`
      ## does not count. A known 0 says the tree never swapped.

  LeaseFinishedMessage* = object
    sessionId*: SessionId
    leaseId*: LeaseId
    finish*: LeaseFinish
    peakMemoryBytes*: uint64
    processCount*: uint32
    majorPageFaults*: uint64
    pressureEvents*: uint32
    diagnostic*: Diagnostic
    totals*: FinishTotals
      ## The tree's totals from the launcher's wait for its root. Optional
      ## on the wire (protocol minor `FinishTotalsMinor`): absent, they read
      ## as not known and the spine stores NULL CPU, never zero.
    cpuProfile*: CpuProfile
      ## Optional CPU profile of the tree (`profiles` measurement).
    sizing*: FinishSizing
      ## Optional sizing figures (`sizing-data` measurement, protocol minor
      ## `SizingMinor`): memory profile (bit 3 of the totals block), IO bytes
      ## (bit 4) and the declared `after` lease ids (bit 5).
    wantExpectedDuration*: bool
      ## Ask for the expected uncontended duration in the acknowledgement
      ## (presence bit 2 of the totals block, protocol minor
      ## ``PressureMinor``). Set only towards a daemon at that minor: an
      ## older one refuses an unknown presence bit.
    taskId*: string
      ## The task this execution ran, by its id (`IdentityMinor`, presence
      ## bit 8 of the totals block). Empty: no task. The task must have been
      ## declared (`DeclareIdentity`) on the finishing connection; the
      ## daemon refuses the execution's row otherwise, never the finish.
    memoryCap*: FinishMemoryCap
      ## What a launcher that enforced or measured a memory cap saw: the cap
      ## it applied, its basis, the tree's peak by the cap's own mechanism
      ## and the breach flags (presence bit 6 of the totals block,
      ## `MemoryCapMinor`). Sent only towards a daemon at that minor.
    partialTree*: bool
      ## The peak covers only part of the tree: its root died of a signal,
      ## and the peak holds only what the root had waited for (presence bit 9
      ## of the totals block, `PartialTreeMinor`). It is then a lower bound,
      ## and the execution is recorded `degraded`. `memoryCap` may still
      ## carry the whole tree's peak.
    memoryFigures*: FinishMemoryFigures
      ## What the tree could not give back, and its cgroup's own peaks
      ## (presence bit 10 of the totals block, `MemoryFiguresMinor`).

  LeaseFinishedAckMessage* = object
    sessionId*: SessionId
    leaseId*: LeaseId
    expectedKnown*: bool
      ## Whether the optional trailing field is on the wire. The daemon
      ## writes it only when the finish asked (``wantExpectedDuration``),
      ## so an ack to a client that did not ask is byte-identical to one
      ## from before the field existed.
    expectedUncontendedMillis*: uint64
      ## The learned expected uncontended duration of the lease's command
      ## at its granted width, as the daemon held it BEFORE this finish was
      ## folded in; 0 when none is known.

  DaemonStatusMessage* = object
    activeSessions*: uint32
    activeLeases*: uint32
    queuedLeases*: uint32
    supervisorLostLeases*: uint32
    finishedLeases*: uint32
    totalGranted*: uint64
    totalFinished*: uint64

  ProtocolErrorMessage* = object
    diagnostic*: Diagnostic

  NamedPoolCapWire* = object
    name*: string
    units*: uint32

  DeclarePoolsMessage* = object
    ## `rqDeclarePools`. `pools` is merged into what the session declared
    ## before: a name declared again takes the new capacity.
    sessionId*: SessionId
    pools*: seq[NamedPoolCapWire]

  DeclaredPoolWire* = object
    name*: string
    declared*: uint32
      ## What this session declared.
    inForce*: uint32
      ## The cap the daemon admits against now.
    source*: string
      ## Where `inForce` comes from: `"flag"` (a `runquotad --pool` flag),
      ## `"host-file"` (the host file's `[pools]`), or `"declared"` (the
      ## smallest capacity any open session declared for it).

  PoolsDeclaredMessage* = object
    ## The answer to `rqDeclarePools`: one entry per pool the request named,
    ## in the request's order.
    pools*: seq[DeclaredPoolWire]
    promotedLeases*: uint32
      ## Queued leases granted because the declaration made room for them.

  RetirementDecision* = enum
    ## What a daemon did with a `RetireDaemon` request.
    retirementRetiring = 0
      ## It will exit once no client connection is open, and accepts none
      ## after that moment.
    retirementCurrent = 1
      ## Its running image is the one the request named; nothing changed.
    retirementRefused = 2
      ## It may not be retired by this peer (`detail` says why).
    retirementManaged = 3
      ## A service manager owns its lifetime (the Windows Service Control
      ## Manager), so no client may retire it. Not a skew a client should
      ## report: the installed service is a deliberate choice of daemon.
    retirementDeclined = 4
      ## A handover (a request naming another image) reached a BUSY daemon,
      ## one with another client connection open, and it stays: a busy
      ## daemon is joined, not retired. Sent only to a client that announced
      ## `DeclinedRetirementMinor`; an older one is answered
      ## `retirementRefused`.

  RetireDaemonMessage* = object
    expectedImageDigest*: string
      ## `imageDigestOf` of the runquotad the client would start in this
      ## daemon's place. Empty: retire whatever image is running.
    reason*: string
      ## Free text for the daemon's log: who asked, and why.

  DaemonRetirementMessage* = object
    decision*: RetirementDecision
    daemonProcessId*: uint64
    daemonImageDigest*: string
      ## The digest of the image this daemon was started from, taken at
      ## start; empty when the daemon could not read its own image.
    otherConnections*: uint32
      ## Client connections open besides the requester's own. The daemon
      ## exits when the requester disconnects if this is 0.
    detail*: string

  ReleaseLostLeaseMessage* = object
    leaseId*: LeaseId
    force*: bool
      ## also when the lease's cgroup still holds a process, or nobody can
      ## tell whether its work has ended

  LostLeaseReleaseOutcome* = enum
    lostLeaseReleased = 0
    lostLeaseNotPermitted = 1
      ## the caller is no host administrator; nothing else is said
    lostLeaseUnknown = 2
    lostLeaseStillHeld = 3
      ## its client is there, or it never started
    lostLeaseChildRuns = 4
      ## its child still runs, which an administrator can see and end
    lostLeaseNeedsForce = 5
      ## its work may still run; `force` releases it all the same

  LostLeaseReleaseMessage* = object
    outcome*: LostLeaseReleaseOutcome
    detail*: string

  CacheDeadlineChange* = enum
    ## What an ``UpdateSessionGroup`` does to the group's cache deadline. A
    ## separate "clear" rather than a zero sentinel: a session whose cache
    ## has gone cold has NO deadline, which sorts after every deadline, and
    ## that is a different statement from "the deadline is the epoch".
    cacheDeadlineKeep = 0
    cacheDeadlineSet = 1
    cacheDeadlineClear = 2

  UpdateSessionGroupMessage* = object
    ## `rqUpdateSessionGroup`. ``group`` names a group of the CALLER's owner
    ## uid; the uid is read from peer credentials and is not in the message.
    group*: string
    priorityPresent*: bool
    priority*: SessionPriority
    cacheDeadlineChange*: CacheDeadlineChange
    cacheDeadlineUnixMillis*: uint64
      ## Meaningful only with ``cacheDeadlineSet``.

  LeaseGrowRequestMessage* = object
    ## `rqLeaseGrowRequest`. ``cpuWantedMilli`` is clamped to the lease's
    ## range by the daemon.
    sessionId*: SessionId
    leaseId*: LeaseId
    cpuWantedMilli*: uint32

  LeaseResizedMessage* = object
    ## `rqLeaseResized`: the width the client's jobserver holds now. The
    ## daemon charges the larger of this and the target, and clamps this to
    ## what it charged before (a client cannot raise its own charge).
    sessionId*: SessionId
    leaseId*: LeaseId
    cpuCurrentMilli*: uint32

  LeaseNarrowMessage* = object
    ## `rqLeaseNarrow`: the target the holder lowers its lease to. The
    ## daemon clamps it up to the lease's minimum width and to what its own
    ## sub-leases hold. Below the target in force, it becomes the target,
    ## and the floor (the width the daemon never narrows the lease below)
    ## comes down to it if the floor was higher. At or above the target in
    ## force, the target and the floor stay, and the width the daemon
    ## widens the lease to is capped at it.
    sessionId*: SessionId
    leaseId*: LeaseId
    cpuTargetMilli*: uint32

  LeasePlanPhase* = object
    ## One phase of a declared plan: the width the holder plans to use, for
    ## ``expectedMillis`` (0: until the run ends).
    cpuMilli*: uint32
    expectedMillis*: uint32

  DeclareLeasePlanMessage* = object
    ## `rqDeclareLeasePlan`: the phases from now on, in order, at most
    ## `MaxLeasePlanPhases`. A new declaration replaces the previous one.
    sessionId*: SessionId
    leaseId*: LeaseId
    phases*: seq[LeasePlanPhase]

  LeaseResizeMessage* = object
    ## `rqLeaseResize`: the width the lease should follow now. Widening is
    ## to be reached at once (issue the tokens); narrowing only as tokens
    ## come back -- never by taking one from a running process.
    sessionId*: SessionId
    leaseId*: LeaseId
    cpuTargetMilli*: uint32
    cpuChargedMilli*: uint32
      ## What the ledger charges for the lease after this exchange:
      ## max(target, current). For inspection and tests.

  PressureWaitKind* = enum
    ## What a reported wait was spent on. The ordinals are the wire values.
    pwkQueue = "queue"
      ## Ready, waiting in RunQuota's queue for a lease.
    pwkSlowdown = "slowdown"
      ## Running, for longer than its expected uncontended duration.
    pwkClassQueue = "class-queue"
      ## A pool's job waiting for a slot of a reserved class.

  PressureWait* = object
    startedAtUnixMillis*: uint64
    lengthMillis*: uint64
    kind*: PressureWaitKind

  PressureReportMessage* = object
    ## `rqPressureReport`: what one invocation accumulated since its
    ## previous report. ``wallMicros`` is the wall time the report covers;
    ## ``someMicros`` / ``fullMicros`` the held-up time in it. The daemon
    ## clamps every figure (see the daemon's pressure intake).
    sessionId*: SessionId
    queueOnly*: bool
      ## The client knew no expected uncontended duration for some command
      ## the report covers, so its held-up time is the queue part only.
    wallMicros*: uint64
    someMicros*: uint64
    fullMicros*: uint64
    waits*: seq[PressureWait]
      ## At most ``MaxPressureWaitsPerReport``.

  PressureScope* = enum
    ## The ordinals are the wire values.
    psAll = "all"
    psHost = "host"
    psGroups = "groups"
    psClass = "class"

  QueryPressureMessage* = object
    scope*: PressureScope
    groupName*: string
      ## With ``psAll`` or ``psGroups``: only the groups of this name (any
      ## owner); empty for every group.

  PressureAnswerMessage* = object
    json*: string

  SessionGroupUpdatedMessage* = object
    ## The answer to `rqUpdateSessionGroup`: the attributes now in force. A
    ## refusal is an ``rqError`` instead, and changes nothing.
    group*: string
    ownerUid*: uint64
    priority*: SessionPriority
    cacheDeadlinePresent*: bool
    cacheDeadlineUnixMillis*: uint64
    sessions*: uint32
      ## Open sessions that name the group.

  HostConfigReloadedMessage* = object
    ## The budget in force after a `ReloadHostConfig`. A file that does not
    ## parse is answered with an `rqError` instead, and changes nothing.
    configPath*: string
      ## The file the daemon reads, whether or not it exists.
    sourcePath*: string
      ## The file the budget was read from; empty when there was none, and
      ## the budget is the built-in defaults and the flags.
    memoryBytes*: uint64 ## the local machine's memory budget
    cpuMilli*: uint32 ## the local machine's CPU budget
    pools*: seq[NamedPoolCapWire]
      ## The pools in force for the owner that asked for the reload: the
      ## HOST-WIDE ones (those the file or a flag sizes) and the ones that
      ## owner's own open sessions declared. Another owner's declared pools
      ## are not listed; the `topology` subject lists them, per owner.
    pinnedByFlags*: seq[string]
      ## Host-file keys a `runquotad` flag overrides for this launch, as
      ## `machine.memory_bytes` / `machine.cpu_milli` / `pools.NAME`, or
      ## `machine` when `--machine` pinned the whole topology. The file's
      ## value for these was read and is not in force.
    promotedLeases*: uint32
      ## Queued leases granted because the new budget had room for them.
    memoryInUse*: uint64
    cpuInUse*: uint32
      ## What granted leases hold on the local machine. After a shrink this
      ## can exceed the budget: granted leases are never revoked, and new
      ## ones wait until it falls below.

  LeaseObservationMessage* = object
    ## What a client has MEASURED about one of its own live executions,
    ## while that execution is still running.
    ##
    ## THIS IS THE MESSAGE THAT MAKES ``self_*`` MEAN ANYTHING. Ambient
    ## attribution is by difference — ``foreign = host_total - sum(self)``
    ## — and the daemon deliberately never inspects a client's process
    ## tree, so without an in-flight figure from the client every admitted
    ## execution lands in ``foreign`` and ``self_*`` is a column of zeros.
    ##
    ## MEASURED, never reserved. The figures must come from the client's
    ## own telemetry of its child (``runquota_process`` already samples
    ## exactly this while it waits), never from the lease's requested
    ## resources: a reservation is a number nobody measured, and writing
    ## one here would put an invention into the store this design exists to
    ## keep out of it.
    ##
    ## ONE-WAY: the daemon sends no acknowledgement, so a client pays one
    ## buffered write and no round trip (observation never perturbs, and §"Write Path": "No
    ## observation may introduce an additional round trip").
    sessionId*: SessionId
    leaseId*: LeaseId
    cpuMilliPct*: uint32
      ## Thousandths of one percent of a whole host's CPU capacity, so a
      ## fully busy 16-core box reads 1_600_000. An integer because the
      ## codec has no float and a float on the wire would need an encoding,
      ## a NaN rule and an endianness rule for a quantity that needs none.
    rssBytes*: uint64
    sampledAtUnixMillis*: uint64
      ## When the client took the reading. Carried so a stale report is
      ## recognisable as stale rather than being silently folded in as
      ## current; the daemon refuses one from the future.

  DeferredExecutionRecord* = object
    ## One execution a client ran with NO DAEMON TO ASK, buffered in
    ## memory at the time and carried here afterwards.
    ##
    ## There is no ``leaseId``: nothing granted this execution, and
    ## inventing one would put a lease into the store that no admission
    ## decision ever made.
    label*: string
    commandStatsId*: string
    startedAtUnixMillis*: uint64
    finishedAtUnixMillis*: uint64
    finish*: LeaseFinish
    peakRssBytes*: uint64
    processCount*: uint32
    majorPageFaults*: uint64

  DeferredObservationsMessage* = object
    ## THE SINGLE BEST-EFFORT FLUSH a long-lived standalone client makes
    ## when it exits, and the only way an execution that ran without a
    ## lease can ever reach the store.
    ##
    ## §"Standalone mode": without a daemon, observations are buffered in
    ## memory; a long-lived client MAY make one best-effort flush at exit
    ## and a short-lived one drops them. This message is that flush. It
    ## exists so the flush stays on the SOCKET — a client that wrote the
    ## store itself to compensate for a missing daemon is precisely what
    ## the specification forbids, and giving the honest path no wire form
    ## at all is how an implementer is pushed into the dishonest one.
    ##
    ## ``completeness`` MAY NOT BE ``ccComplete``, and the daemon refuses
    ## the batch when it is. A window nothing drained while it was open is
    ## incomplete by construction, and a thin sample must never
    ## be presentable as a whole one. The verdict is on the message rather
    ## than assumed by the daemon so that the client states it — it is the
    ## only party that knows how much it dropped.
    ##
    ## ONE-WAY, like ``rqLeaseObservation``: nothing is acknowledged. The
    ## client is exiting; a reply is something it would have to wait for.
    tool*: string
    toolVersion*: string
    invocationKind*: string
    completeness*: CaptureCompleteness
    droppedObservations*: uint32
      ## How many observations the buffer had to throw away. Counted
      ## rather than estimated, because honest completeness requires dropped observations
      ## to be counted and a run whose losses are unknown is not a run
      ## whose losses are zero.
    records*: seq[DeferredExecutionRecord]

  # -------------------------------------------------------------------------
  # The read path. ARBITRARY READS GO OVER THE SOCKET, never on the
  # observation ring: the ring is a one-way MPSC write path and a read is
  # request/response with a variable-size result. The one read with a
  # latency budget is the admission estimate, and it is served from the
  # published aggregate table instead.
  #
  # These are WIRE types, deliberately distinct from the store's own query
  # types even though they mirror them. `runquota_client` must be able to
  # ask a question without linking the observation store at all -- that is
  # what makes "runquotad is the only sanctioned reader" enforceable rather
  # than merely intended.
  # -------------------------------------------------------------------------

  StatsSubject* = enum
    ## The two consumers, differing in AGGREGATION rather than in
    ## mechanism: one interface, one set of filters, one transport.
    statsSubjectDistribution = 0
      ## Admission: a resource distribution over a stats key.
    statsSubjectExecutions = 1
      ## Human and agent surfaces: rows.
    statsSubjectRanking = 2
      ## Human and agent surfaces: a ranking.
    statsSubjectExtensionRows = 3
      ## Product-owned extension rows, for the executions the same scope
      ## and span rules select. RunQuota carries the payload and does not
      ## interpret it: the caller names the extension and the
      ## columns, and gets text back.
    statsSubjectExport = 4
      ## Every recorded column of the executions the same scope and span
      ## rules select, as one JSON object per row.
      ##
      ## WHY THIS EXISTS RATHER THAN A QUERY LANGUAGE. The typed subjects
      ## above answer the questions somebody thought of; the next question
      ## is always the one that is not there, and the alternative to
      ## guessing it is either a filter grammar or SQL — both of which are
      ## things a caller has to be taught. A row of JSON is not: every
      ## consumer of this store already has `jq`. So RunQuota answers with
      ## the facts and does no analysis at all.
      ##
      ## THE ANSWER IS OPAQUE TO THE PROTOCOL ON PURPOSE. It travels in
      ## ``extensionRows`` — one entry per execution, ``columns ==
      ## ["row_json"]`` and one value — because that field is already the
      ## generic "text the protocol carries and does not interpret"
      ## carrier, already encoded, already decoded by every existing peer.
      ## Adding a typed field per schema column would put the schema on
      ## the wire, and then every column RunQuota ever adds would be a
      ## protocol change. This way none of them are.
      ##
      ## ADDITIVE, so no version moves. The enum values above keep their
      ## ordinals and no encoded message changes shape; a daemon that
      ## predates this subject fails ``decodeStatsQuery``'s range check and
      ## answers with an error frame, which is a clear refusal rather than
      ## a misread.

  StatsScopeWire* = enum
    ## Whose rows. Mirrors ``runquota_observation_store.StatsScope``; the
    ## daemon asserts the two agree.
    statsScopeWireOwner = 0
    statsScopeWireHost = 1

  ProfileSpanWire* = enum
    profileSpanWireSingle = 0
    profileSpanWireAll = 1

  StatsKnowledgeWire* = enum
    statsKnowledgeWireUnknown = 0
    statsKnowledgeWireKnown = 1

  StatsQueryMessage* = object
    sessionId*: SessionId
    subject*: StatsSubject
    statsKey*: string
      ## OPAQUE TO RUNQUOTA. It stores and matches the key; it does not
      ## interpret or derive it. Empty means "every key".
    scope*: StatsScopeWire
      ## Widening to the whole host is EXPLICIT and must be available -- a
      ## CI administrator asking "what is slow on this machine" is a real
      ## question. The narrow value is the default, and the uid it narrows
      ## to is NOT in this message: it comes from peer credentials.
    span*: ProfileSpanWire
    limit*: uint32
    extensionId*: string
      ## Only meaningful for ``statsSubjectExtensionRows``.
    extensionColumns*: seq[string]
      ## The columns the CALLER wants. RunQuota checks them for being
      ## storable identifiers and for nothing else; it does not know what
      ## any of them mean.

  # -------------------------------------------------------------------------
  # The extension WRITE path. The extension mechanism was first built as a
  # STORE API and gated it against a synthetic extension declared in the
  # daemon's own process; the query interface then gave extension rows a way OUT over the
  # socket but none in. A real client cannot use an in-process API: no
  # client may open the database file, so without these three messages the
  # only way for a product to populate its own extension would be the one
  # thing the boundary forbids.
  #
  # The shapes mirror the store's ``ExtensionDeclaration`` and
  # ``ExtensionRow`` exactly, INCLUDING the four storage classes, so the
  # transport can express everything the mechanism can. A wire that
  # carried only text and integers would have quietly narrowed the
  # mechanism to what its first client happened to need, which is the
  # failure the mechanism's synthetic-extension gate exists to prevent.
  # -------------------------------------------------------------------------

  ExtensionCellKind* = enum
    extCellNull = 0
    extCellText = 1
    extCellInt = 2
    extCellReal = 3

  ExtensionCellWire* = object
    ## One opaque cell. RunQuota knows the storage class because it has to
    ## write a literal; it knows nothing about what the value means.
    ##
    ## A FLAT RECORD RATHER THAN A VARIANT, deliberately: the codec has no
    ## sum type and a variant would need a second encoding rule per arm.
    ## ``real`` travels as the IEEE-754 BIT PATTERN in a ``uint64`` -- the
    ## codec has no float, and a bit pattern needs no NaN rule and no
    ## endianness rule beyond the one the codec already has for integers.
    kind*: ExtensionCellKind
    text*: string
    number*: int64
    realBits*: uint64

  DeclareExtensionMessage* = object
    ## A client registering its own extension. Request/response, and NOT
    ## on the observation path: this happens once per client, carries a
    ## DDL ladder that can be long, and its answer decides whether any
    ## rows may be sent at all.
    sessionId*: SessionId
    extensionId*: string
    owner*: string
    schemaVersion*: uint32
    migrations*: seq[string]
      ## The SQL-text form, from a client that announced a minor below
      ## ``ExtensionSchemaMinor``. The daemon never runs it: such a
      ## declaration is answered ``refused-format``. A client at that minor
      ## or above sends ``steps`` instead (``declarative``).
    declarative*: bool
      ## Whether the payload is the data form (``steps``), which it is
      ## exactly when the client announced ``ExtensionSchemaMinor`` or above.
    steps*: seq[LadderStep]
      ## ``steps[i]`` takes the table from version ``i`` to ``i + 1``;
      ## RunQuota composes the DDL from them.
      ## A release (operation kind 4) is read only from a client that
      ## announced ``LadderReleaseMinor`` or above.

  ExtensionDeclaredMessage* = object
    ## What happened, in the store's own vocabulary.
    ##
    ## ACCEPTANCE IS A SEPARATE BOOLEAN FROM THE OUTCOME NAME, because the
    ## four acceptances and four refusals must never be told apart by a
    ## client parsing a string: a client that misread "accepted-older" as
    ## a refusal would stop writing rows it is entitled to write.
    accepted*: bool
    outcome*: string

  RunExtensionRowMessage* = object
    ## One row of a RUN-KEYED extension table (`RunExtensionMinor`),
    ## attached to the run the session registered. The daemon resolves the
    ## session to its run, as it resolves a lease to its execution; the
    ## client numbers its rows within the run (``rowIndex``), which with
    ## the run is the row's key. One-way.
    sessionId*: SessionId
    rowIndex*: uint32
    extensionId*: string
    schemaVersion*: uint32
    columns*: seq[string]
    values*: seq[ExtensionCellWire]

  ExtensionRowMessage* = object
    ## One extension row, attached to the execution one of this client's
    ## leases produced.
    ##
    ## KEYED BY THE LEASE, NOT BY THE EXECUTION. The execution id is minted
    ## by the daemon when the lease finishes and is never told to the
    ## client, so a client-supplied execution id would be an invention.
    ## The daemon resolves the lease to the execution it recorded.
    ##
    ## ONE-WAY, like ``rqLeaseObservation``: no acknowledgement, no
    ## request id to await, one buffered write. §"Write Path" forbids an
    ## observation from introducing an additional round trip.
    sessionId*: SessionId
    leaseId*: LeaseId
    extensionId*: string
    schemaVersion*: uint32
    columns*: seq[string]
    values*: seq[ExtensionCellWire]

  ProfileIdentityWire* = object
    hostId*: string
    profileIdPresent*: bool
    profileId*: string
    profileHash*: string
    cpuModel*: string
    logicalCores*: uint64

  ResourceDistributionWire* = object
    profile*: ProfileIdentityWire
    knowledge*: StatsKnowledgeWire
    sampleCount*: uint64
    durationMillisMin*: uint64
    durationMillisP50*: uint64
    durationMillisP90*: uint64
    durationMillisMax*: uint64
    peakRssBytesMax*: uint64
    needRuns*: uint64
      ## From `MemoryFiguresMinor`: the runs behind `needBytesMax`, those
      ## whose need was read to their end. 0: unknown, or an older daemon;
      ## never "needs nothing".
    needBytesMax*: uint64

  ExecutionSummaryWire* = object
    executionId*: string
    statsKey*: string
    profile*: ProfileIdentityWire
    ownerUidPresent*: bool
    ownerUid*: uint64
    startedAtUnixMillis*: uint64
    durationMillis*: uint64
    peakRssBytes*: uint64
    exitStatus*: uint64
    termination*: string

  ExtensionRowWire* = object
    hostId*: string
    executionId*: string
    statsKey*: string
    profile*: ProfileIdentityWire
    ownerUidPresent*: bool
    ownerUid*: uint64
    columns*: seq[string]
    values*: seq[string]
      ## Opaque text, one per column, in the order of ``columns``. SQL NULL
      ## arrives as the store's null marker so it stays distinguishable
      ## from the empty string.

  KeyRankingWire* = object
    statsKey*: string
    profile*: ProfileIdentityWire
    sampleCount*: uint64
    totalDurationMillis*: uint64
    maxDurationMillis*: uint64

  StatsResponseMessage* = object
    subject*: StatsSubject
    statsKey*: string
    knowledge*: StatsKnowledgeWire
      ## ``statsKnowledgeWireUnknown`` is NOT "zero". A key with three
      ## zero-duration executions answers KNOWN with zeros; a key with no
      ## history answers UNKNOWN. Callers treat unknown as "use the
      ## declared or default estimate" -- what they would have done before
      ## the store existed.
    scopeApplied*: StatsScopeWire
      ## What the daemon ACTUALLY scoped to, which is not always what was
      ## asked: the estimate path is host-wide by design and says so here
      ## rather than silently.
    spanApplied*: ProfileSpanWire
    ownerUidPresent*: bool
    ownerUid*: uint64
      ## The uid the answer was scoped to, from peer credentials. Absent on
      ## a host-wide answer.
    captureEnabled*: bool
    distributions*: seq[ResourceDistributionWire]
    executions*: seq[ExecutionSummaryWire]
    rankings*: seq[KeyRankingWire]
    extensionRows*: seq[ExtensionRowWire]
    diagnostic*: Diagnostic

  InspectionRequestMessage* = object
    subject*: string
    sessionId*: SessionId
    acceptsParts*: bool
      ## The client joins an answer sent in several parts
      ## (`InspectionPartsMinor`). Sent only to a daemon that reads it.

  InspectionResponseMessage* = object
    json*: string
    inParts*: bool
      ## The answer to a request with `acceptsParts`: `json` is one part,
      ## and `more` says whether another frame follows.
    more*: bool

  CompatibilityResult* = object
    compatible*: bool
    selectedMajor*: uint16
    selectedMinor*: uint16
    diagnostic*: Diagnostic

# ---------------------------------------------------------------------------
# The only way to name a finish
# ---------------------------------------------------------------------------
#
# THE TYPE ABOVE MAKES THE IMPOSSIBLE STATES UNWRITABLE; THESE CLOSE THE
# LAST HOLE IN IT. A variant arm cannot hold a signal AND an exit status,
# so "killed, exit status 0, signal 0" has no representation at all -- but
# an arm holding one integer can still be left at zero, and zero is the
# value that means "no evidence". So no constructor accepts it, and there
# is no other constructor: a caller reaches these or it reaches nothing.
#
# THEY RAISE RATHER THAN RETURNING A SENTINEL, because a sentinel finish
# is a finish, and it would travel. A supervisor that cannot tell what
# happened has an honest thing to say -- ``cancelled()`` -- and
# ``killEvidence`` below is how it finds out that is what it must say.

proc killedBySignal*(signal: uint32): KillEvidence =
  ## A kill the supervisor reaped: it holds the signal number.
  if signal == 0'u32:
    raise newException(ValueError,
      "a kill reported by signal must name a non-zero signal")
  KillEvidence(bySignal: true, signal: signal)

proc killedWithExitCode*(exitCode: uint32): KillEvidence =
  ## A kill the supervisor knows only as a status integer.
  ##
  ## NOT A LESSER FORM OF THE ABOVE. On Windows there are no POSIX
  ## signals and a killed child is reported as a raw exit code, so this is
  ## the ONLY evidence a Windows supervisor can offer for a deadline kill
  ## -- and without it every timed-out execution there would have to
  ## degrade to ``cancelled``.
  if exitCode == 0'u32:
    raise newException(ValueError,
      "a kill reported by exit status must carry a non-zero one")
  KillEvidence(bySignal: false, exitCode: exitCode)

proc killEvidence*(exitCode, signal: uint32; kill: var KillEvidence): bool =
  ## The evidence a supervisor actually holds, or ``false`` when it holds
  ## none.
  ##
  ## THE ONE PLACE EVERY CLIENT DEGRADES THE SAME WAY. A client that
  ## cannot evidence a kill must not claim one, and the alternative it
  ## must fall back to (``cancelled()``) is the same everywhere; writing
  ## that decision once keeps two supervisors from disagreeing about what
  ## an unevidenced deadline is.
  ##
  ## THE SIGNAL WINS WHEN BOTH ARE PRESENT: it is the kernel's own record
  ## of the kill, while a status integer is at best a convention over it.
  if signal != 0'u32:
    kill = KillEvidence(bySignal: true, signal: signal)
    true
  elif exitCode != 0'u32:
    kill = KillEvidence(bySignal: false, exitCode: exitCode)
    true
  else:
    false

proc succeeded*(): LeaseFinish = LeaseFinish(kind: lfSucceeded)

proc failed*(exitCode: uint32): LeaseFinish =
  if exitCode == 0'u32:
    raise newException(ValueError,
      "a failed finish must carry a non-zero exit status")
  LeaseFinish(kind: lfFailed, exitCode: exitCode)

proc crashed*(signal: uint32): LeaseFinish =
  if signal == 0'u32:
    raise newException(ValueError,
      "a crashed finish must name the signal it died of")
  LeaseFinish(kind: lfCrashed, crashSignal: signal)

proc oomKilled*(kill: KillEvidence): LeaseFinish =
  LeaseFinish(kind: lfOomKilled, kill: kill)

proc capExceeded*(kill: KillEvidence): LeaseFinish =
  ## The tree was killed by its own memory cap. Kill evidence as for an
  ## OOM kill: the kernel's signal, or the non-zero status a parent that
  ## reported its child's kill returned.
  LeaseFinish(kind: lfCapExceeded, kill: kill)

proc timedOut*(kill: KillEvidence): LeaseFinish =
  LeaseFinish(kind: lfTimedOut, kill: kill)

proc cancelled*(): LeaseFinish = LeaseFinish(kind: lfCancelled)

proc launchFailed*(): LeaseFinish = LeaseFinish(kind: lfLaunchFailed)

# ---------------------------------------------------------------------------
# What a finish puts on the wire, and what it puts in the spine's column
# ---------------------------------------------------------------------------
#
# TWO DIFFERENT NUMBERS, AND THEY MUST NOT BE ONE FUNCTION. The WIRE
# carries the finish itself, so it needs the arms' own fields back
# unchanged or ``leaseFinishFromWire`` cannot rebuild the value it
# encoded. The SPINE carries a single ``exit_status`` integer that a SQL
# reader will compare against 0, so it needs a RENDERING of the finish in
# the one convention such readers already share. Conflating them is
# caught: a frame built from the spine's column does not decode.

const SignalledExitStatusBase* = 128'u32
  ## What the spine's ``exit_status`` adds to a signal number.
  ##
  ## THE SHELL CONVENTION, BECAUSE THE COLUMN IS READ BY THINGS THAT
  ## ALREADY SPEAK IT. ``exit_status`` is one integer and has to represent
  ## two kinds of ending; every shell, CI system and process supervisor
  ## renders "died of signal N" as 128 + N, and a reader who knows nothing
  ## about RunQuota still reads 139 as "killed", never as "fine".
  ##
  ## AND IT IS LOSSLESS, which a bare 0 was not. The signal arrives on the
  ## wire and the store has no column for it, so writing 0 discarded it
  ## irrecoverably; ``exit_status - 128`` gives it back.
  ##
  ## THIS IS WHY IT IS NOT 0. The observation store's execution spine
  ## requires that a row MUST NOT carry a termination its other
  ## columns contradict. A row reading ``termination = signalled`` beside
  ## ``exit_status = 0`` asserts both that a signal ended this process and
  ## that it exited of its own accord, successfully -- the same
  ## unfalsifiable pairing this whole type exists to abolish, reintroduced
  ## one layer down. A docstring calling that zero "not applicable" does
  ## not reach the SQL reader the column exists for.

proc wireExitCode*(finish: LeaseFinish): uint32 =
  ## The exit code THIS ARM CARRIES, and 0 when it carries none. For the
  ## codec only: it is what ``leaseFinishFromWire`` expects to read back.
  case finish.kind
  of lfSucceeded: 0'u32
  of lfFailed: finish.exitCode
  of lfCrashed: 0'u32
  of lfOomKilled, lfTimedOut, lfCapExceeded:
    if finish.kill.bySignal: 0'u32 else: finish.kill.exitCode
  of lfCancelled, lfLaunchFailed: 0'u32

proc wireSignal*(finish: LeaseFinish): uint32 =
  ## The signal THIS ARM NAMES, and 0 when it names none. For the codec
  ## only, like ``wireExitCode``.
  case finish.kind
  of lfCrashed: finish.crashSignal
  of lfOomKilled, lfTimedOut, lfCapExceeded:
    if finish.kill.bySignal: finish.kill.signal else: 0'u32
  else: 0'u32

proc exitStatus*(finish: LeaseFinish): uint32 =
  ## The spine's ``exit_status`` column for this finish.
  ##
  ## ZERO APPEARS TWICE HERE AND MEANS TWO DIFFERENT THINGS, so the two
  ## are worth telling apart:
  ##
  ## * ``lfSucceeded`` -- the process ran and returned 0. A measurement.
  ## * ``lfCancelled`` / ``lfLaunchFailed`` -- NO PROCESS PRODUCED A
  ##   STATUS. These are the two kinds whose ``termination`` is
  ##   ``refused``, the word for work that never ran, so the column is
  ##   making no claim about a process at all and 0 cannot be mistaken
  ##   for one.
  ##
  ## EVERY KIND THAT DESCRIBES A PROCESS WHICH RAN AND WAS ENDED BY
  ## SOMETHING RETURNS NON-ZERO -- by its own status where it has one,
  ## and by ``128 + signal`` where a signal ended it.
  case finish.kind
  of lfSucceeded: 0'u32
  of lfFailed: finish.exitCode
  of lfCrashed: SignalledExitStatusBase + finish.crashSignal
  of lfOomKilled, lfTimedOut, lfCapExceeded:
    if finish.kill.bySignal:
      SignalledExitStatusBase + finish.kill.signal
    else:
      finish.kill.exitCode
  of lfCancelled, lfLaunchFailed: 0'u32

type
  SizingWhat* = enum
    ## What a `QuerySizing` asks for.
    swProfile = 0
      ## `runquota profile`: per project, entry point and host profile.
    swSizing = 1
      ## `runquota sizing`: the replay at each asked N.
    swExport = 2
      ## `runquota observations export --format sizing`: one page of the
      ## NDJSON records.

  SizingRedaction* = enum
    ## The export's redaction policy. The first is the default, and it is
    ## the safe member of the set: an export nobody chose a policy for is the
    ## one that crosses a trust boundary by accident.
    srDefault = 0
    srStrict = 1
    srNone = 2

  QuerySizingMessage* = object
    what*: SizingWhat
    project*: string
      ## Empty: every project (`profile`), required for `sizing`/`export`.
    entryPoint*: string
      ## Empty: every entry point.
    cpus*: seq[uint32]
      ## The N to replay at (`sizing`), at most `MaxSizingCpuCounts`.
    quantilePpm*: uint32
      ## The quantile in parts per million; 0 asks for the default 0.99.
    sinceMillis*: uint64
      ## How far back runs are taken from; 0 asks for the default 30 days.
    allProfiles*: bool
      ## Every host profile, listed, instead of the current one only.
    allUsers*: bool
      ## Every owner's rows instead of the caller's.
    redaction*: SizingRedaction
    offset*: uint32
      ## Export only: the first record of the page.

  SizingAnswerMessage* = object
    json*: string

const
  MaxSizingCpuCounts* = 16
    ## The most N one `QuerySizing` asks for. The replay costs the daemon
    ## work per N on its request path, so the list is short.
  MaxSizingDeclarationBytes* = 128
    ## The longest project or entry point a session may declare.
  MaxAttributionBytes* = 256
    ## The longest workspace id or branch a session may state
    ## (`RunAttributionMinor`).

type
  ExpectGrowthAction* = enum
    ## What a `runquota expect-growth` request does to the command's
    ## declaration.
    egQuery = 0
      ## Change nothing; answer with the figures.
    egSet = 1
      ## Set the declared cap to `sizeBytes`.
    egReset = 2
      ## Remove the declaration.

  IdentityKind* = enum
    ## What a `DeclareIdentity` declares. The wire value is the ordinal.
    ikRepository = 0
    ikTask = 1

  ExportSinceMessage* = object
    ## `rqExportSince` (`FleetExportMinor`).
    maxEntries*: uint32
      ## Journal entries to cover at most; 0 is the daemon's default.

  ExportArtifactWire* = object
    ## One artifact an export wrote, in `ExportAnswerMessage`.
    consentClass*: string
      ## `service` or `person`.
    policy*: string
      ## The redaction policy it was written under.
    path*: string
    sizeBytes*: uint64
    digest*: string
      ## `sha256:` and 64 lowercase hex digits.
    rows*: uint64
      ## Event rows it carries.

  ExportAnswerMessage* = object
    ## `rqExportAnswer`: the range covered, whether entries remain, the
    ## artifacts written and the pruned counts per table.
    firstSeq*: uint64
    lastSeq*: uint64
    remaining*: bool
    artifacts*: seq[ExportArtifactWire]
    unshippedPruned*: seq[(string, uint64)]

  AckExportMessage* = object
    ## `rqAckExport` (`FleetExportMinor`).
    seq*: uint64
      ## The hub committed everything up to here (ignored when `failed`).
    failed*: bool
    error*: string
    nextAttemptAtUnixMillis*: uint64
      ## When the shipper will try again, after a failure; 0 when unknown.

  BackfillJournalMessage* = object
    ## `rqBackfillJournal` (`FleetBackfillMinor`).
    sinceUnixMillis*: int64
      ## Rows started at or after this instant are journaled.

  BackfillAnswerMessage* = object
    ## `rqBackfillAnswer`: what the backfill journaled.
    entries*: uint64
      ## The journal entries appended.
    oldestStartedAtUnixMillis*: int64
      ## The earliest start of a run or an execution of the journal's host
      ## the store still holds (how far back a backfill reaches); 0 when it
      ## holds none.

  ShareConsentMessage* = object
    ## `rqShareConsent` (`FleetConsentMinor`). Names no owner: the daemon
    ## acts on the caller's, from the peer credentials.
    on*: bool
      ## Open an interval (`on`), or close it and record the erasure of the
      ## caller's rows that started before now (`off`).

  ShareAnswerMessage* = object
    ## `rqShareAnswer`: the caller's consent after the request.
    sharing*: bool
    sinceUnixMillis*: int64
      ## The open interval's start; 0 when none is open.
    erasurePending*: bool
      ## An erasure is recorded that the hub has not acknowledged.

  BenchmarkResultWire* = object
    ## One metric of a `RecordBenchmark` (the benchmark interchange JSON's
    ## entry).
    metric*: string
    unit*: string
    value*: float64
    bigger*: bool
      ## The direction: `bigger` is better, else `smaller`.
    samples*: uint64
    shape*: string
    verdict*: string
      ## "" for none, as `conditionGap` and `extra`.
    conditionGap*: string
    extra*: string

  RecordBenchmarkMessage* = object
    ## `rqRecordBenchmark` (`RecordBenchmarkMinor`). Names no host,
    ## hardware or owner: the daemon stamps them. The suite is a task of
    ## kind `bench` declared on this connection (`DeclareIdentity`).
    taskId*: string
    runId*: string
      ## "" for none, as `gitCommit`, `gitRef` and `oidcJwt`.
    gitCommit*: string
    gitRef*: string
    correctness*: bool
      ## The policy's `correctness` mode; else `measure`.
    oidcJwt*: string
    results*: seq[BenchmarkResultWire]

  BenchmarkRecordedMessage* = object
    ## `rqBenchmarkRecorded`: what the daemon wrote.
    recordId*: string
    hostId*: string
    hardwareId*: string
    attestable*: bool
      ## A token came with the record and passed the daemon's checks; the
      ## hub decides whether it attests.

  DeclareIdentityMessage* = object
    ## `rqDeclareIdentity` (`IdentityMinor`): an identity's content and the
    ## id the client computed from it (a content address,
    ## `runquota_core/identity_ids`). The daemon recomputes the id and keeps
    ## the content for the connection's lifetime, so a finish can name the
    ## task by id and the store still writes the task's and its
    ## repository's rows from content declared on that connection.
    sessionId*: SessionId
    id*: string
    case kind*: IdentityKind
    of ikRepository:
      canonicalRemote*: string
    of ikTask:
      repositoryId*: string
      taskKind*: string
      name*: string

  ExpectGrowthMessage* = object
    ## `rqExpectGrowth` (`MemoryCapMinor`).
    commandStatsId*: string
    action*: ExpectGrowthAction
    sizeBytes*: uint64
      ## The declared cap for `egSet`; 0 otherwise.

  GrowthExpectationMessage* = object
    ## `rqGrowthExpectation`: the command's cap figures after the request
    ## was applied. Every figure is 0 when the daemon knows nothing of the
    ## command.
    found*: bool
      ## Whether the daemon holds any figure for the command (a learned row
      ## or a declaration).
    maxObservedPeakBytes*: uint64
      ## The largest tree peak of a successful finish measured by the cap's
      ## own mechanism (the figure the learned cap multiplies).
    declaredCapBytes*: uint64
    declaredByUid*: uint64
    declaredUnixMillis*: uint64
      ## The declaration in force, who made it and when; all 0 when none.
    lastBreachCapBytes*: uint64
    lastBreachPeakBytes*: uint64
    lastBreachUnixMillis*: uint64
      ## The last time a run passed its cap: the cap, the peak and the time;
      ## all 0 when none is recorded.
    conservativeMemoryBytes*: uint64
      ## The admission figure (what a lease of the command reserves when its
      ## client supplies no estimate).
    factorMilli*: uint32
      ## The factor in force, in thousandths.

