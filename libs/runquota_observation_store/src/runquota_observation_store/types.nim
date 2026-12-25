## Row and status types for the RunQuota observation store.
##
## These mirror the execution-spine schema (``runs``, ``executions``).
## Columns the RunQuota protocol cannot yet supply are modelled as
## ``Option`` and stored as SQL ``NULL`` rather than as a zero, because a
## zero would be indistinguishable from a measured zero.

import std/options

# `CaptureCompleteness` LIVES IN `runquota_core` and is re-exported here.
# A standalone client has to say "this window is incomplete" without
# linking the store library, so the enum cannot live in the store; it is
# re-exported so every `import runquota_observation_store` still sees it.
import runquota_core/types as coreTypes
export coreTypes.CaptureCompleteness

const
  maxBenchmarkResults* = 1024
    ## Results per benchmark record.
  maxBenchmarkTextBytes* = 256
    ## A result's metric, unit, shape, verdict or condition gap; a record's
    ## commit, ref and id.
  maxBenchmarkExtraBytes* = 4096
    ## A result's `extra`.
  maxBenchmarkTokenBytes* = 8192
    ## A record's OIDC token.

type
  LibraryInfo* = object
    name*: string

  Termination* = enum
    ## Failure modes a bare exit status conflates.
    tExited = "exited"
    tSignalled = "signalled"
    tTimeout = "timeout"
    tOomKilled = "oom_killed"
    tRefused = "refused"
    tCapExceeded = "cap_exceeded"
      ## Killed by the memory cap its own grant carried (schema version 9).
      ## A row with it is NEVER a measurement of the command's need: the
      ## tree was stopped on its way past a ceiling, so its peak is a floor
      ## of what it would have used.

  DiskClass* = enum
    dcNvme = "nvme"
    dcSsd = "ssd"
    dcHdd = "hdd"
    dcNetwork = "network"
    dcUnknown = "unknown"

  StoreStatus* = enum
    ## Why capture is or is not running. Only ``ssOpen`` enables capture;
    ## every other value degrades to no capture and MUST NOT fail a build
    ## or a test run.
    ssOpen = "open"
    ssDisabled = "disabled"
    ssNoSqliteTool = "degraded-no-sqlite-tool"
    ssCorrupt = "degraded-corrupt"
    ssUnwritable = "degraded-unwritable"
    ssRefusedNewer = "refused-newer-schema"
    ssVerifying = "verifying"
      ## The store has not been opened YET: its open-time integrity check
      ## is still running. Capture is off exactly as for every other
      ## non-``ssOpen`` value -- nothing may be written into, or read out
      ## of, a file whose check has not returned -- but it is not a
      ## degradation, and it is replaced by the check's own verdict.

  HostRow* = object
    hostId*: string
    createdAtUnixMillis*: int64
    lastBootId*: string

  HardwareProfile* = object
    ## The descriptive half of a ``host_profiles`` row: what the machine
    ## is, with nothing about which row records it or when that row was
    ## current. ``profileHash`` digests exactly these fields, which is why
    ## they are a separate type rather than a comment on ``HostProfileRow``
    ## — a field added to the row that must not change the hash cannot be
    ## added here by accident.
    cpuModel*: string
    physicalCores*: int64
    logicalCores*: int64
    ramBytes*: int64
    swapBytes*: int64
    diskClass*: DiskClass
    fsType*: string
    arch*: string
    os*: string
    osVersion*: string
    kernelVersion*: string
    virtualization*: string
    cpuShareGroup*: string

  HardwareIdentityRow* = object
    ## One ``hardware_identities`` row (schema 12): a machine's hardware,
    ## recorded once whatever host has it, under its content address
    ## ``hardwareId`` (= ``profileHash(hardware)``). No host and no
    ## validity interval: which hardware a host had is ``host_hardware``.
    hardwareId*: string
    hardware*: HardwareProfile

  HostHardwareRow* = object
    ## One (host, hardware) pair a host has had (schema 12). Never closed
    ## in place: a host that changes hardware gains a pair, and which pair
    ## is current is known only to the daemon, which detects it.
    hostId*: string
    hardwareId*: string
    firstSeenAtUnixMillis*: int64

  RepositoryRow* = object
    ## One ``repositories`` row (schema 12). ``canonicalRemote`` is the
    ## remote canonicalized by rule version 1 (``runquota_core``
    ## ``identity_ids``), ``local:<root commit>``, or empty for the empty
    ## repository.
    repositoryId*: string
    canonicalRemote*: string

  TaskRow* = object
    ## One ``tasks`` row (schema 12): the client's stable name for a task,
    ## of a kind, in a repository.
    taskId*: string
    repositoryId*: string
    kind*: string
    name*: string

  ProjectRow* = object
    ## One ``projects`` row (schema 12).
    projectId*: string
    name*: string

  TaskIdentity* = object
    ## A task's whole content, as a client declared it: what an execution
    ## that names the task carries to the writer, so the task's and its
    ## repository's rows are written with it (insert-or-ignore) and never
    ## depend on what the store already holds. Its ids are computed from
    ## it (``taskIdentityIds``).
    canonicalRemote*: string
    kind*: string
    name*: string

  BenchmarkMode* = enum
    ## Policy § 6: only `measure` records are compared.
    bmMeasure = "measure"
    bmCorrectness = "correctness"

  BenchmarkDirection* = enum
    ## Which way is better, per metric.
    bdSmaller = "smaller"
    bdBigger = "bigger"

  BenchmarkRecord* = object
    ## One `runquota bench record` call (schema 18, `benchmark_records`):
    ## the suite, the claimed commit and ref, the job's token, stamped by
    ## the daemon with its host, hardware, the caller and the time.
    recordId*: string
    hostId*: string
    hardwareId*: string
    ownerUid*: int64
    task*: TaskIdentity
      ## The suite, a task of kind `bench` in its repository.
    runId*: Option[string]
    gitCommit*: Option[string]
    gitRef*: Option[string]
    mode*: BenchmarkMode
    recordedAtUnixMillis*: int64
    oidcJwt*: Option[string]
      ## The GitHub Actions OIDC token, verified by the fleet hub only.
    oidcJti*: Option[string]
      ## Its `jti`: the store accepts a token once.

  BenchmarkResult* = object
    ## One metric of a record (`benchmark_results`): an entry of the
    ## benchmark interchange JSON.
    metric*: string
    unit*: string
    value*: float64
    direction*: BenchmarkDirection
    samples*: int64
    shape*: string
    verdict*: Option[string]
    conditionGap*: Option[string]
    extra*: Option[string]

  RunRow* = object
    runId*: string
    hostId*: string
    tool*: string
    toolVersion*: string
    invocationKind*: string
    startedAtUnixMillis*: int64
    finishedAtUnixMillis*: Option[int64]
    exitStatus*: Option[int64]
    workspaceId*: Option[string]
    profile*: Option[string]
    gitCommit*: Option[string]
    gitBranch*: Option[string]
    captureCompleteness*: CaptureCompleteness
    droppedObservations*: int64
    project*: Option[string]
      ## The session's project NAME. Written as ``runs.project_id`` (schema
      ## 12), with an insert-or-ignore of its ``projects`` row; read back
      ## through that row. ``none``: not declared.
    entryPoint*: Option[string]
      ## Sizing declarations of the session (schema 8). ``none``: not
      ## declared.
    projectId*: Option[string]
      ## ``runs.project_id`` as read back. Ignored on write, where the id
      ## is computed from ``project``.
    ownerUid*: Option[int64]
      ## The owner of the session that registered the run (schema 11),
      ## from peer credentials, never client-declared. ``none`` (NULL, never
      ## 0) where the transport reported none. A run has one whether or not
      ## it has executions.

  ExecutionRow* = object
    executionId*: string
    hostId*: string
    hardwareId*: Option[string]
      ## The hardware identity current when this ran (schema 12; it
      ## replaced ``host_profile_id``). Stamped by the daemon, never taken
      ## from a client. ``none`` exactly where no profile was known; such a
      ## row is excluded from estimates.
    runId*: string
    commandStatsId*: string
    leaseId*: Option[int64]
    startedAtUnixMillis*: int64
    finishedAtUnixMillis*: int64
    durationMillis*: int64
    exitStatus*: int64
    termination*: Termination
    attempt*: int64
    retryOf*: Option[string]
    peakRssBytes*: int64
    cpuUserMillis*: Option[int64]
    cpuSysMillis*: Option[int64]
    maxProcesses*: int64
    majorPageFaults*: int64
    ioReadBytes*: Option[int64]
    ioWriteBytes*: Option[int64]
    captureCompleteness*: CaptureCompleteness
    droppedObservations*: int64
    ownerUid*: Option[int64]
      ## The owner id whose lease this execution ran under -- the uid on
      ## POSIX, the SID's hash on Windows (``runquota_core/owner_id``) --
      ## taken by the daemon from the connection's peer credentials and
      ## NEVER from anything the client declares. ``none`` means the
      ## transport could not report them; it does not mean root. A value
      ## must have a ``users`` row: the schema refuses the insert otherwise.
    cpuProfileIntervalMillis*: int64
      ## The execution's CPU profile (``execution_cpu_profiles``): the
      ## sample interval, 0 when the execution has no profile.
    cpuProfileSamples*: seq[uint16]
      ## Milli-CPUs per interval, at most 256.
    requestedAtUnixMillis*: Option[int64]
      ## When the daemon received the lease request (schema 8).
    cpuGrantedMilli*: Option[int64]
      ## The lease's CPU width at its finish (schema 8).
    afterExecutionIds*: Option[seq[string]]
      ## Execution ids of the same run this one declared it waited on
      ## (schema 8). ``none``: not declared; ``some(@[])``: declared empty.
    memoryProfileIntervalMillis*: int64
      ## The execution's memory profile (``execution_memory_profiles``): the
      ## interval, 0 when it has none.
    memoryProfileSamples*: seq[uint16]
      ## MiB per interval, at most 256.
    needBytes*: Option[int64]
      ## The largest reading of what the tree could not give back (schema 19),
      ## from its launcher. ``none``: not measured, never "needs nothing".
      ## Recorded and shown; nothing sizes, caps or admits by it.
    needCoversRun*: bool
      ## The readings behind ``needBytes`` went on to the end of the run;
      ## false: they stopped earlier. Means nothing without ``needBytes``, and is NULL then.
    leafPeakBytes*: Option[int64]
      ## The peak of the tree's own cgroup, page cache included (schema 19).
      ## ``none``: it had none, or it was not read.
    leafSwapPeakBytes*: Option[int64]
      ## The swap peak of the same cgroup, which its peak does not count
      ## (schema 19). ``some(0)``: it never swapped; ``none``: not read.
    statedMemoryBytes*: Option[int64]
      ## The size its caller stated for this run (schema 19): the larger of
      ## the lease's memory and its expected peak. ``none``: none was stated.
      ## Not the size granted, and not a command's declared growth.
    captureReason*: Option[string]
      ## Why ``captureCompleteness`` is not complete (schema 19). ``none``:
      ## no reason is stated.
    task*: Option[TaskIdentity]
      ## The task this execution ran, as declared on its connection
      ## (schema 12). On write it sets ``executions.task_id`` and carries
      ## the task's and its repository's insert-or-ignore in the same queue
      ## entry. ``none``: no task declared; the row is keyed by its stats
      ## key alone.
    taskId*: Option[string]
      ## ``executions.task_id`` as read back. Ignored on write, where the id
      ## is computed from ``task``.

  CpuProfileRow* = object
    ## One row of ``execution_cpu_profiles``, as read back.
    hostId*: string
    executionId*: string
    intervalMillis*: int64
    samples*: seq[uint16]
    source*: string

  AmbientSampleRow* = object
    hostId*: string
    sampledAtUnixMillis*: int64
    cpuBusyPct*: float64
    memAvailableBytes*: int64
    swapInRate*: float64
    ioQueueDepth*: float64
    loadAvg1m*: float64
    selfCpuPct*: float64
    selfRssBytes*: int64
    foreignCpuPct*: float64
    foreignRssBytes*: int64
    hardwareId*: Option[string]
      ## The daemon's hardware identity when it took the sample (schema
      ## 12). ``none`` only on a sample written before version 12: the
      ## writer refuses a new one without it.

  ExtensionRegistryRow* = object
    extensionId*: string
    schemaVersion*: int64
    owner*: string
    tableName*: string
    registeredAtUnixMillis*: int64
    ladder*: string
      ## The registered ladder's steps up to ``schemaVersion``, in the one
      ## byte form of ``runquota_ladder.encodeLadder`` (schema version 13).
      ## Empty when none is recorded: an extension registered while ladders
      ## were SQL text, until a data-form declaration of it records one.
    ladderDigest*: string
      ## ``sha256:`` and the 64 lowercase hex digits of the SHA-256 of
      ## ``ladder``; empty exactly when ``ladder`` is.

  PrincipalKind* = enum
    ## What a ``users`` row's owner id was derived from.
    pkUid = "uid"
      ## A POSIX uid; ``principal`` is the uid in decimal.
    pkSid = "sid"
      ## A Windows SID; ``principal`` is its string form and the owner id
      ## its hash (``runquota_core/owner_id``).

  UserRow* = object
    ## One owner, recorded once. ``executions.owner_uid`` references it.
    ownerUid*: int64
    principalKind*: PrincipalKind
    principal*: string
      ## The preimage of ``ownerUid``. Immutable: a different principal
      ## under an existing id is a collision and is refused.
    name*: Option[string]
      ## For display only -- ``DOMAIN\user`` or the login name. ``none``
      ## means it has never been resolved; a name that stops resolving is
      ## KEPT rather than cleared.
    firstSeenAtUnixMillis*: int64
    nameUpdatedAtUnixMillis*: Option[int64]
      ## When ``name`` last took its current value. ``none`` exactly when
      ## ``name`` is.
