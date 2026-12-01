const DefaultMachineId* = "local"

type
  SessionId* = distinct uint64
  LeaseId* = distinct uint64
  MilliCpu* = distinct uint32
  Bytes* = distinct uint64
  DeadlineMillis* = distinct uint64
  MonotonicMillis* = distinct uint64

  IoClass* = enum
    ## A request's I/O weight (reprobuild-pm Build-Engine-And-Scheduler.md,
    ## § Resource Vectors). The string is the one spelling of the CLI's
    ## `--io-class` and of inspection output. The wire carries the ordinal.
    ioNormal = "normal"
    ioHeavy = "io-heavy"
      ## Charged one IO slot when declared; held by a closed I/O pressure
      ## gate whether declared or learned.
    ioExclusive = "exclusive-io"
      ## Charged every IO slot when declared; held like io-heavy.

  CaptureCompleteness* = enum
    ## Per-run and per-row honesty about whether the observation window is
    ## whole (OS-2). ``ccDegraded`` means observations were lost.
    ##
    ## HERE RATHER THAN IN THE STORE LIBRARY, and the move is load-bearing
    ## rather than tidiness. A standalone client — one running with no
    ## ``runquotad`` at all — has to be able to STATE that its window is
    ## incomplete, and it must do so without linking the observation store:
    ## `runquota_client` naming that library is a boundary violation the
    ## repository already checks by inspection
    ## (``tests/unit/t_observation_store_reader_boundary.nim``). Duplicating
    ## the enum on the client side would have been the other way out, and it
    ## would mean the verdict a client sends and the verdict a store records
    ## are two types that merely look alike.
    ##
    ## ``runquota_observation_store`` re-exports it, so every existing
    ## spelling still resolves.
    ccComplete = "complete"
    ccSampled = "sampled"
    ccDegraded = "degraded"

  PriorityClass* = enum
    priorityNormal
    priorityInteractive
    priorityBackground

  LeasePurpose* = enum
    leasePurposeWork
    leasePurposeBenchmark

  SessionPriority* = enum
    ## The priority of a SESSION GROUP: every RunQuota session started under
    ## one agent session (or one user's terminal) belongs to one group, and
    ## the group's launcher sets this level while it runs.
    ##
    ## NOT ``PriorityClass``. That one ranks the requests of ONE invocation
    ## against each other (a build's critical-path link before its tests);
    ## this one ranks whole groups against each other on a shared host. The
    ## two never compare: admission orders groups by this level first, and
    ## only within a group does a request's own class matter.
    ##
    ## THE ORDINALS ARE THE WIRE VALUES AND THE ORDER, lowest first, so
    ## ``a > b`` reads "a goes first". Never reorder or renumber them.
    sessionPriorityLow = 0
    sessionPriorityNormal = 1
    sessionPriorityHigh = 2
    sessionPriorityUrgent = 3

  DeadlineKind* = enum
    deadlineNone
    deadlineTimeout
    deadlineAbsolute

  Deadline* = object
    kind*: DeadlineKind
    millis*: DeadlineMillis

  DiagnosticCode* = enum
    diagOk
    diagUnavailable
    diagUnsupportedVersion
    diagDenied
    diagCancelled
    diagProtocol
    diagInvalidArgument
    diagInternal
    diagUnsupportedMessage
      ## RQSP's `UnsupportedMessage`: the daemon read a whole frame whose
      ## `msg_type` it does not know, answered that one request with this
      ## code, and kept the connection. APPENDED, NOT INSERTED: the code
      ## travels as its ordinal, so every earlier code keeps its number. A
      ## peer built before it cannot decode it, and never needs to -- only a
      ## client that sent a kind the daemon does not know is sent it, and a
      ## client gates every newer kind on `protocolMinor`.

  MemoryLimitMode* = enum
    memoryLimitAdvisory
    memoryLimitEnforced

  MemoryPressureLevel* = enum
    pressureUnavailable
    pressureLow
    pressureWarning
    pressureCritical

  HostMemoryPressureSample* = object
    level*: MemoryPressureLevel
    available*: bool
    required*: bool
    source*: string
    diagnostic*: Diagnostic

  HostAvailableMemorySample* = object
    ## ONE READING OF HOW MUCH MEMORY THIS HOST HAS FREE, taken for a
    ## memory-heavy grant decision (reprobuild-pm
    ## `spec/Build-Engine-And-Scheduler.md` § "Memory pressure feedback", the
    ## 2026-11-28 amendment). Filled by the platform backends
    ## (`sampleLinuxAvailableMemory`, `sampleMacosAvailableMemory`) and
    ## judged by the daemon; a backend never decides anything itself.
    ok*: bool
      ## False when the figures could not be read; `detail` says why and
      ## every figure is 0.
    source*: string
      ## `linux-proc-meminfo` or `macos-host-statistics`.
    totalBytes*: uint64
      ## Physical memory (`MemTotal`; `hw.memsize`).
    availableBytes*: uint64
      ## What the fit rule calls available: `baseAvailableBytes` plus
      ## `reclaimableCacheBytes`.
    baseAvailableBytes*: uint64
      ## The kernel's own figure: `MemAvailable` on Linux; free, inactive
      ## and purgeable pages times the page size on macOS.
    reclaimableCacheBytes*: uint64
      ## Linux with ZFS: the ARC's shrinkable part, `size` minus `c_min`
      ## of `/proc/spl/kstat/zfs/arcstats`, which `MemAvailable` does not
      ## count although the ARC gives it back under pressure. 0 elsewhere.
    detail*: string

  HostProcessTreeTelemetrySample* = object
    rootProcessId*: uint64
    rootAlive*: bool
    processCount*: uint32
    residentMemoryBytes*: uint64
    cpuTimeMicros*: uint64
      ## CPU time of the processes alive in the tree now, each counting
      ## only itself.
    cumulativeCpuTimeMicros*: uint64
      ## CPU time the tree has used so far: every live process's own time
      ## PLUS what it has collected from the descendants it reaped. Unlike
      ## ``cpuTimeMicros`` this does not fall when a process exits and is
      ## reaped inside the tree, so differences of it are the tree's CPU
      ## use between two readings. Meaningful only when
      ## ``cumulativeCpuKnown``.
    cumulativeCpuKnown*: bool
    ioBytes*: uint64
      ## Storage bytes the tree has read and written so far, summed over the
      ## live members, each counting itself and (Linux) the descendants it
      ## reaped. Read only when the launcher takes the I/O series
      ## (`io-series`); meaningful only when ``ioKnown``.
    ioKnown*: bool
    ioWaitMicros*: uint64
      ## Time the tree's live members have waited on block I/O (Linux
      ## `delayacct_blkio_ticks`); meaningful only when ``ioWaitKnown``,
      ## which needs the kernel's task delay accounting on.
    ioWaitKnown*: bool
    footprintBytes*: uint64
      ## The physical footprint of the processes alive in the tree now,
      ## summed: what the operating system charges each process for its
      ## memory, compressed pages included (macOS `ri_phys_footprint`). It is
      ## the figure a memory cap compares. Meaningful only when
      ## ``footprintKnown``.
    maxProcessFootprintBytes*: uint64
      ## The largest lifetime high-water mark of any ONE process alive in the
      ## tree now (macOS `ri_lifetime_max_phys_footprint`), kept by the
      ## kernel, so a peak of a single process between two readings is not
      ## missed. It is not a peak of the tree: two processes' marks may come
      ## from different moments, so they are never summed. Meaningful only
      ## when ``footprintKnown``.
    footprintKnown*: bool
    source*: string
    diagnostic*: Diagnostic

  Diagnostic* = object
    code*: DiagnosticCode
    message*: string
    detail*: string

  CapabilityRecord* = object
    protocolMajor*: uint16
    protocolMinor*: uint16
    platform*: string
    transport*: string
    maxFrameBytes*: uint32
    maxInflightRequests*: uint32
    cpuSlots*: MilliCpu
    memoryBytes*: Bytes
    hardMemoryLimitEnforced*: bool
    hardMemoryLimitMode*: MemoryLimitMode
    processTelemetry*: bool
    memoryPressureAvailable*: bool
    memoryPressureRequired*: bool

  NamedPoolDemand* = object
    name*: string
    units*: uint32

  ResourceVector* = object
    machineId*: string
    cpu*: MilliCpu
    memory*: Bytes
    hardMemoryLimit*: Bytes
    ioClass*: IoClass
    processCount*: uint32
    namedPools*: seq[NamedPoolDemand]

proc parseIoClassName*(text: string; io: var IoClass): bool =
  ## `normal`, `io-heavy` or `exclusive-io`, exactly (the one spelling of
  ## `--io-class` and of inspection output). False for anything else.
  for candidate in IoClass:
    if text == $candidate:
      io = candidate
      return true
  false

proc resourceVector*(cpu: MilliCpu; memory: Bytes): ResourceVector =
  ResourceVector(
    machineId: DefaultMachineId,
    cpu: cpu,
    memory: memory,
    hardMemoryLimit: Bytes(0),
    ioClass: ioNormal,
    processCount: 1'u32,
    namedPools: @[]
  )

proc namedPoolDemand*(name: string; units: SomeInteger): NamedPoolDemand =
  NamedPoolDemand(name: name, units: uint32(units))

proc withNamedPool*(resources: ResourceVector; name: string;
                    units: SomeInteger): ResourceVector =
  result = resources
  result.namedPools.add(namedPoolDemand(name, units))

proc forMachine*(resources: ResourceVector; machineId: string): ResourceVector =
  result = resources
  if machineId.len == 0:
    result.machineId = DefaultMachineId
  else:
    result.machineId = machineId

proc sessionId*(value: uint64): SessionId =
  SessionId(value)

proc leaseId*(value: uint64): LeaseId =
  LeaseId(value)

proc milliCpu*(value: SomeInteger): MilliCpu =
  MilliCpu(uint32(value))

proc bytes*(value: SomeInteger): Bytes =
  Bytes(uint64(value))

proc deadlineMillis*(value: SomeInteger): DeadlineMillis =
  DeadlineMillis(uint64(value))

proc monotonicMillis*(value: SomeInteger): MonotonicMillis =
  MonotonicMillis(uint64(value))

proc timeoutDeadline*(millis: DeadlineMillis): Deadline =
  Deadline(kind: deadlineTimeout, millis: millis)

proc noDeadline*(): Deadline =
  Deadline(kind: deadlineNone, millis: DeadlineMillis(0))

proc diagnostic*(code: DiagnosticCode; message: string;
    detail = ""): Diagnostic =
  Diagnostic(code: code, message: message, detail: detail)

proc okDiagnostic*(): Diagnostic =
  diagnostic(diagOk, "ok")

proc value*(id: SessionId): uint64 =
  uint64(id)

proc value*(id: LeaseId): uint64 =
  uint64(id)

proc value*(cpu: MilliCpu): uint32 =
  uint32(cpu)

proc value*(memory: Bytes): uint64 =
  uint64(memory)

proc value*(deadline: DeadlineMillis): uint64 =
  uint64(deadline)

proc value*(instant: MonotonicMillis): uint64 =
  uint64(instant)

proc `$`*(id: SessionId): string =
  $uint64(id)

proc `$`*(id: LeaseId): string =
  $uint64(id)
