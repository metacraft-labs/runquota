import std/[options, sets, tables]

import runquota_admission
import runquota_core
import runquota_ipc
import runquota_observation_store
import runquota_persistence
import runquota_persistence/crash_recovery
import runquota_protocol
import runquota_stats_table/publisher
import ./lease_use
import ./owners
import ./untouched_memory
import ./cpu_shape
import ./capacity_metrics
import ./admission_counters
import ./cpu_pressure
import ./io_pressure
import ./memory_pressure
import ./host_load
import ./peer_namespaces
import ./vm_records
import ./host_config
import ./child_identity
import ./log_budget
import ./inside_lease

export cpu_shape
export vm_records
export cpu_pressure
export io_pressure
export memory_pressure
export host_load
export capacity_metrics
export admission_counters
export peer_namespaces

export owners
export crash_recovery

const
  MaxRunExtensionRowsPerRun* = 1_048_576
    ## The most RUN-KEYED extension rows (`RunExtensionRow`) the daemon
    ## queues for one run, over every extension. A run is never pruned
    ## (Observation Store § Retention), so its rows live as long as the
    ## store; without a cap one session could write 2^32 row indexes into
    ## its run and grow the store without bound. A row past the cap is
    ## refused and counted (`run_extension_rows_capped`), and charged to
    ## the run as a loss. Sized well above one row per distinct action of
    ## a large build.
  MaxRunExtensionRowsPerRunExtension* = 262_144
    ## The most rows of ONE run-keyed extension the daemon queues for one
    ## run, so that one extension cannot take the whole run's allowance.
    ## Refused and counted as the per-run cap is.


type
  LibraryInfo* = object
    name*: string

  DaemonState* = enum
    dsStarting
    dsServing
    dsStopping

  LeaseLifecycleState* = enum
    leaseStateQueued
    leaseStateGranted
    leaseStateStarting
    leaseStateRunning
    leaseStateFinished
    leaseStateSupervisorLost

  PressureSourceKind* = enum
    pressureSourceHost
    pressureSourceDeterministicFile
    pressureSourceUnavailable

  MachineCapacity* = object
    id*: string
    cpuSlots*: MilliCpu
    memoryBytes*: Bytes
    ioSlots*: uint32
    cpuShareGroup*: string

  CpuShareGroup* = object
    id*: string
    cpuSlots*: MilliCpu

  SocketActivation* = object
    ## What `takeSocketActivation` read from systemd's `LISTEN_*` variables
    ## ([`sd_listen_fds(3)`](https://www.freedesktop.org/software/systemd/man/latest/sd_listen_fds.html)).
    ## The default value -- `requested` false -- is an ordinary start, which
    ## binds its own endpoint.
    requested*: bool
      ## `LISTEN_PID` named this process: the descriptors are addressed to
      ## it, so it must serve them or refuse, never bind a second socket.
    fd*: int
      ## The shared socket's descriptor when `refusal` is empty: 3
      ## (`SD_LISTEN_FDS_START`) for a single descriptor, else the one not
      ## named `class-<class>`.
    classFds*: seq[tuple[className: string, fd: int]]
      ## The class sockets systemd created, one per `class-<class>`
      ## descriptor name (`LISTEN_FDNAMES`, the socket unit's
      ## `FileDescriptorName=`), in hand-over order. `serve` checks them
      ## against the classes the host file declares.
    refusal*: string
      ## Non-empty when the hand-over is unusable (no descriptor, several
      ## without names, two shared ones); `serve` prints it and exits
      ## `endpointRefusedExitCode`.

  BudgetFlags* = object
    ## The budget the COMMAND LINE pinned. A reload re-reads the host file and
    ## changes everything else, but never these: a flag is the operator's
    ## statement for this launch (flags take precedence over the host file,
    ## and the file over built-in defaults), and a reload that
    ## let a file edit override it would make the flag mean "until someone
    ## edits the file".
    memoryBytes*: Option[Bytes] ## `--memory-bytes`
    cpuSlots*: Option[MilliCpu] ## `--cpu-milli`
    pools*: Table[string, uint32] ## `--pool NAME=UNITS`
    machines*: bool
      ## `--machine` was given: the topology is the command line's. The
      ## file's `[machine]` keys have nothing to size only when one of them
      ## names the `local` machine (`localMachinePinned`); otherwise they
      ## are still the local budget, under `--cpu-milli`/`--memory-bytes`.
    cpuShareGroups*: HashSet[string] ## `--cpu-share-group ID=...`
    admissionMaxWaitMillis*: Option[int64]
      ## `--admission-max-wait-millis`, over the file's `admission.max-wait`.
    loadLimit*: Option[float64]
      ## `--load-limit`, over the file's `admission.load-limit`. A flag for
      ## it because CLIENTS READ THE HOST FILE TOO: one that is older than
      ## the key refuses the whole file, its enforcement keys included.

  DaemonConfig* = object
    endpoint*: Endpoint
    daemonId*: uint64
    daemonPath*: string
      ## This daemon's own executable, as `getAppFilename()` reported it at
      ## start. ONE runquotad SERVES THE WHOLE HOST, so the daemon that
      ## refuses a lease is routinely another checkout's, started with
      ## another budget -- and the remedy differs by whose it is (lower the
      ## request, or raise the budget of a daemon somebody else started).
      ## Every denial names it, because establishing it otherwise means
      ## finding the process and reading its command line. Empty when the
      ## platform would not report it.
    cpuSlots*: MilliCpu
    memoryBytes*: Bytes
    ioSlots*: uint32
    machines*: Table[string, MachineCapacity]
    cpuShareGroups*: Table[string, CpuShareGroup]
    namedPoolCaps*: Table[string, uint32]
      ## The HOST-WIDE pools: those the host file's `[pools]` or a `--pool`
      ## flag sizes (`recomputePoolCaps`). One pool per name for every owner
      ## on the host. A pool only sessions declare is not here; it is in
      ## `declaredPools`, once per owner.
    version*: string
    pressureSource*: PressureSourceKind
    pressureFile*: string
    pressureRequired*: bool
    memoryPressureHeavyBytes*: Bytes
    procRoot*: string
      ## The procfs root host memory is read from, chosen once by
      ## `defaultDaemonConfig` (`runquota_host.procRootFromEnvironment`) and
      ## used by the memory budget and by every sample alike. Empty means
      ## `/proc`.
    memoryFloorBytes*: uint64
      ## `[memory] floor_bytes` (default 2 GiB): with the host pressure
      ## source on Linux and macOS, a memory-heavy request is granted only
      ## while the host's available memory is at least its memory plus this.
    memoryWarningPct*: float64
    memoryCriticalPct*: float64
      ## `[memory] warning` / `critical` (default 70 / 85): the share of
      ## memory in use from which the host's level is warning, and above
      ## which it is critical. Either level stops memory-heavy grants; they
      ## differ only in what status and metrics report.
    estimateDbPath*: string
    estimateQueueCapacity*: int
    observationDbPath*: string
      ## An EXPLICIT store path, or empty for the host's default one.
      ## Naming a path does not turn capture on: whether rows are written
      ## is ``captureOn`` (and ``writeStatsDisabled``) below.
    captureOn*: bool
      ## Whether the ``capture`` measurement is on: execution rows,
      ## extension rows and self-report intake. Off by default (the
      ## ``capture`` row of ``runquota_core/measurement``'s registry): it
      ## costs more than the measurement budget allows. Turned on by
      ## ``runquotad --measurement capture=on``.
    writeStatsDisabled*: bool
      ## The operator's explicit off switch (``runquotad --no-write-stats``,
      ## the older spelling of ``capture=off``). It wins over ``captureOn``,
      ## and it is kept apart from it so that "off, deliberately" stays
      ## distinguishable from "off by default" in the startup report and so
      ## that an explicit ``capture=on`` against it can be refused as a
      ## contradiction rather than settled by argument order.
    observationQueueCapacity*: int
    hostIdentityFilePath*: string
      ## Where this machine's ``host_id`` is kept. Empty means the
      ## per-user default; tests point it at a scratch directory so they
      ## neither read nor write the operator's real machine identity.
    profileUncontendedPct*: float64
      ## The most of the host's CPU that everything other than an execution
      ## may have used over its run for the run to count as uncontended and
      ## be folded into its command's learned duration and CPU shape
      ## (``cpu_shape``). `runquotad --profile-uncontended-pct`.
    ambientSampleIntervalMillis*: int
      ## The FIXED cadence of ambient load sampling, independent of
      ## execution boundaries. Zero or negative turns ambient sampling off
      ## while leaving execution capture on.
    metricsTextfilePath*: string
      ## Where the capacity figures are written in Prometheus text format
      ## (`runquotad --metrics-textfile`), for node-exporter's textfile
      ## collector. Empty, the default, writes nothing: it is the
      ## `metrics-export` measurement, and the only thing that turns it on.
    metricsIntervalMillis*: int
      ## How often that file is rewritten; `DefaultMetricsIntervalMillis`.
    pressureLongWaitMillis*: uint64
      ## `pressure.long-wait`: a reported wait at least this long is counted
      ## as long. `runquotad --pressure-long-wait-millis`;
      ## `DefaultLongWaitMillis`.
    retentionPolicy*: RetentionPolicy
      ## The bounds the scheduled retention pass enforces. The retention work built them
      ## and nothing called them; this is what a daemon carries so that a
      ## store which captures is also BOUNDED by default, whether capture
      ## was turned on by a switch or, once it passes the overhead gate,
      ## by default: a store that grows forever is a promise nobody meant
      ## to make.
    retentionSweepIntervalMillis*: int
      ## Cadence of that pass. Zero or negative turns retention off while
      ## leaving capture on — the same shape as
      ## ``ambientSampleIntervalMillis`` above and for the same reason:
      ## "off" has to be a state an operator can name, in the config, in
      ## the startup report, and in a test.
    hostConfigPath*: string
      ## The host budget file this daemon reads at start and on every
      ## `ReloadHostConfig`: `hostConfigPath` from
      ## `runquota_daemon/host_config` unless `runquotad --host-config PATH`
      ## named another (a test's private file). Empty: no file, and a reload
      ## re-applies the built-in defaults and the flags.
    hostConfigNamed*: bool
      ## `runquotad --host-config PATH` was given, whatever the path. A file
      ## the flag names must exist: missing, the daemon does not start and a
      ## reload changes nothing, as for a file that does not parse. Without
      ## the flag a missing host file is the empty one.
    builtinMemoryBytes*: Bytes
    builtinCpuSlots*: MilliCpu
      ## The defaults the file is laid over -- 75% of physical memory and
      ## one core per logical processor -- kept so a reload can recompute the
      ## budget from the bottom (defaults, then file, then flags) rather than
      ## from whatever the last file left. Zero means "not recorded" (a
      ## config built by hand), and the current value stands in for it.
    budgetFlags*: BudgetFlags
    hostFilePools*: Table[string, uint32]
      ## The `[pools]` of the host file in force (the last one that parsed).
      ## Kept apart from `namedPoolCaps` so a pool declaration can recompute
      ## the caps without re-reading the file.
    declaredPools*: Table[string, Table[string, uint32]]
      ## Owner key (`ownerKeyOf`, from peer credentials) to the pools that
      ## owner's open sessions declared (`DeclarePools`), each at the
      ## smallest capacity any of those sessions declared. The bottom layer
      ## of the pool caps, and SCOPED TO ITS OWNER: two owners that declare
      ## one name have two pools. A name the file or a flag sizes is one
      ## host-wide pool instead, and its entry here is ignored while that
      ## lasts (`poolCapFor`).
    hostConfigSource*: string
      ## The file the budget in force was read from; empty when none existed.
      ## Set at start by `runquotad` and by every reload.
    hostConfigIgnored*: string
      ## Not empty when the host file existed but was ignored because another
      ## account could have changed it (`HostConfig.ignoredReason`): the
      ## budget in force is the built-in one. Set with `hostConfigSource`.
    hostConfigSkipped*: seq[SkippedHostKey]
      ## Keys and tables of the host file the reader does not model, skipped
      ## (`HostConfig.skipped`). Set with `hostConfigSource`; shown in
      ## `status` as warnings.
    retentionMaxDeferredSweeps*: int
      ## How many consecutive sweeps a live lease may defer before one
      ## runs anyway. A prune competes for the disk the work runs on, so
      ## waiting for a quiet tick is right; waiting for one forever is not
      ## a bound, and a machine that is never idle is the one whose store
      ## grows fastest.
    exitWithParentPid*: int
      ## The parent this daemon stops with, as `takeExitWithParentRequest`
      ## requested by `RUNQUOTA_EXIT_WITH_PARENT=1`, optionally recorded
      ## before spawning with `RUNQUOTA_EXIT_WITH_PARENT_PID`; 0 (the
      ## default, and always on Windows) means no watch. `serve` starts the
      ## watch once SIGTERM is armed, and the watch stops the daemon through
      ## that same orderly SIGTERM path. See `runquota_daemon/parent_watch`.
    idleExitAfterSeconds*: int
      ## `runquotad --idle-exit-after N`: begin the orderly shutdown once no
      ## client connection has been open for N seconds, counted from start-up
      ## or from the moment the last connection closed. 0, the default, never
      ## idles out -- the provisioned service's behaviour, unchanged. The
      ## decision is the retirement decision, made by the daemon itself.
    socketActivation*: SocketActivation
      ## Set by `runquotad` from `takeSocketActivation` at start. See
      ## `runquota_daemon/socket_activation`.
    benchmarkAllowedUsers*: seq[string]
    benchmarkAllowedGroups*: seq[string]
      ## Who may take a `purpose = benchmark` lease besides the daemon's own
      ## user and root (host file `[benchmark]`).
    benchmarkMaxQueueWaitMillis*: int64
    benchmarkMaxHoldMillis*: int64
      ## The two bounds on how long a benchmark may stop everyone else's
      ## admission: queued (denied after) and granted (stops gating after).
    admissionMaxWaitMillis*: int64
      ## The starvation bound in force (`runquotad
      ## --admission-max-wait-millis`, else the host file's
      ## `admission.max-wait`, else `DefaultMaxWaitMillis`, 120 s;
      ## `resolveBudget` decides): a queued request that has waited this long
      ## without being granted goes before the requests the keys after
      ## `starvation` would rank, and capacity is held for it. Zero or
      ## negative turns the bound off, and so does an order without
      ## `starvation`.
    admissionOrder*: seq[AdmissionKey]
      ## The admission order in force: the host file's `admission.order`, or
      ## `DefaultAdmissionOrder`. Never empty once `resolveBudget` ran.
    shareBetweenUsers*: ShareBetweenUsers
      ## The host file's `admission.share-between-users`, default `drf`.
    writeBytesPerSec*: int64
      ## `[machine] write_bytes_per_sec` of the host file, 0 when it sets
      ## none. Reported (`status`, `profile`, `sizing`), never admitted
      ## against.
    memoryCapFactorMilli*: uint32
      ## `[enforcement] memoryCapFactor` in thousandths (default
      ## `DefaultMemoryCapFactorMilli`, never below
      ## `MinMemoryCapFactorMilli`): a learned memory cap is this factor
      ## times the command's largest successful tree peak. Recomputed on
      ## every reload.
    oversubscriptionPermille*: uint32
      ## `admission.oversubscription` in thousandths: CPU grants may reach
      ## each machine's and CPU share group's budget x (1 + this / 1000).
      ## Memory is never oversubscribed. 0 by default.
    reservations*: OrderedTable[string, ClassReservation]
      ## `[reservation.<class>]` of the host file, recomputed on every
      ## reload. They govern the `local` machine's budget.
    smallJobsPass*: bool
      ## The host file's `admission.small-jobs-pass`, off by default: a
      ## small job known to be short may be granted past the held request
      ## beyond its backfill limits (`smallJobMayPass`).
    predictiveAdmission*: bool
      ## The host file's `admission.predictive`, off by default: admit a
      ## queued request's minimum width into CPU the running leases' learned
      ## shapes predict free (a RECLAIMED grant), for clients that accept one.
    admissionHorizonMillis*: int64
      ## `admission.horizon`, default 10 s: how far ahead a reclaimed
      ## grant's CPU must be predicted free.
    pressureHighPct*: float64
    pressureLowPct*: float64
      ## `admission.pressure-high` / `pressure-low` (percent of CPU *some*
      ## pressure): the CPU pressure gate closes above the first and opens
      ## below the second (`cpu_pressure`).
    pressureFloorMilli*: uint32
      ## `admission.pressure-floor`: while the gate is closed, host leases
      ## are still granted while the CPU charged to running host leases is
      ## below it. 0: the default, a quarter of the CPU budget, at least one
      ## slot (`effectivePressureFloorMilli`).
    pressureMaxHoldMillis*: int64
      ## `admission.pressure-max-hold` (`DefaultPressureMaxHoldMillis`): how
      ## long a request the gate holds waits before it may be granted anyway.
    pressureHoldGrantsLimit*: uint32
      ## `admission.pressure-hold-grants`: how many requests may go past the
      ## closed gate on their timer in one `pressure-max-hold` interval,
      ## host-wide. 0: the default, one per `PressureHoldGrantsPerSlots` CPU
      ## slots of the budget, at least `MinPressureHoldGrants`
      ## (`effectivePressureHoldGrants`).
    cpuPressureFile*: string
      ## Where the CPU pressure signal is read (`--cpu-pressure-file`,
      ## default `/proc/pressure/cpu`).
    loadLimit*: float64
      ## `admission.load-limit` (`host_load.DefaultLoadLimit`): no new host
      ## lease while the host's one-minute load is above this multiple of its
      ## logical processors. `LoadLimitOff` (0, also what an object built
      ## without it holds): no ceiling.
    loadFile*: string
      ## Where the host's one-minute load is read (`--load-file`, default
      ## `/proc/loadavg`, which on macOS and Windows means the platform's own
      ## reader). Empty: never readable, so no ceiling applies.
    ioPressureHighPct*: float64
    ioPressureLowPct*: float64
      ## `admission.io-pressure-high` / `io-pressure-low` (defaults 60 and
      ## 30): the I/O pressure gate closes above the first and opens below
      ## the second (`io_pressure`), separately from the CPU gate.
    ioPressureFile*: string
      ## Where the I/O pressure signal is read (`--io-pressure-file`, read
      ## as PSI text; the default `/proc/pressure/io` means the platform's
      ## native signal, `io_pressure.IoPressureReader`).
    ioHeavyRateBytes*: uint64
      ## `admission.io-heavy-rate` (default 64 MiB/s): a command whose
      ## learned I/O rate is above it is learned `io-heavy`.
    ioPressureOn*: bool
      ## Whether the `io-pressure` measurement is on. Off, the I/O signal
      ## is never read and the I/O gate holds nothing.
    leaseCpuOn*: bool
      ## `--measurement lease-cpu=on`: read each lease's CPU time once a
      ## minute (`lease_use`).
    memoryPressureOn*: bool
      ## Whether the `memory-pressure` measurement is on (Linux only). Off,
      ## the memory PSI is never read and the memory-pressure gate holds
      ## nothing.
    memoryPsiFile*: string
      ## Where the memory pressure signal is read (`--memory-psi-file`,
      ## read as PSI text, its `full` line; default `/proc/pressure/memory`).
    memoryPressureHighPct*: float64
    memoryPressureLowPct*: float64
      ## `admission.memory-pressure-high` / `memory-pressure-low` (defaults
      ## 40 and 15): the memory-pressure gate closes above the first and
      ## opens below the second (`memory_pressure`).
    memoryPressureMinHoldMillis*: int64
      ## `admission.memory-pressure-min-hold` (default 30 s): the smallest
      ## closed time, and the opening window's length.
    memoryPressureMaxHoldMillis*: int64
      ## `admission.memory-pressure-max-hold` (default 300 s): closed this
      ## long, the oldest waiting request may be granted, one per window.
    memoryPressureOpenStepMillis*: int64
      ## `admission.memory-pressure-open-step` (default 10 s): in the
      ## opening window, at most one new top-level grant per this.
    fleetShipOn*: bool
      ## Whether the `fleet-ship` measurement is on (default on). It keeps
      ## the ship journal only where `fleetConfigured` is true as well.
    fleetConfigured*: bool
      ## The host file has a `[fleet]` table: this host ships to the fleet
      ## store (re-read on reload).
    fleetShareOwners*: seq[string]
    fleetAgentOwners*: seq[string]
      ## `[fleet] share-owners` and `agent-owners`: whose rows an export
      ## ships as the service and agent class.
    fleetHub*: string
    fleetTokenFile*: string
    fleetHubCaFile*: string
      ## `[fleet] hub`, `token-file` and `hub-ca-file`: the shipper's, which
      ## the daemon only reports (`runquota fleet status --json`).
    fleetDeferWhileLeased*: bool
      ## `[fleet] defer-while-leased`: ExportSince defers while a lease is
      ## live, for at most a day (`fleet.deferExport`).
    hostBusyFile*: string
      ## `--host-cpu-busy-file`: where predictive admission reads the host's
      ## busy CPU share (a percentage) instead of the ambient sampler's
      ## latest reading. Empty (the default): the sampler. For tests, which
      ## cannot control what other tenants of a shared host keep busy.
    vmLinkVsockPort*: uint32
      ## `--vm-link-vsock-port`: the vsock port on which this (host) daemon
      ## accepts links from guest daemons of registered virtual machines.
      ## 0, the default, accepts none: every registered VM is then charged
      ## its full shape.
    linkHostCid*: uint32
    linkHostPort*: uint32
      ## `--link-host vsock[:CID]:PORT`: this (guest) daemon links to the
      ## host daemon at that vsock address. Port 0, the default: no link.
    linkSampleMillis*: int
      ## `--link-sample-millis`: also send the guest's busy CPU and CPU
      ## pressure every N ms. 0, the default, sends only on changes of the
      ## granted CPU, so nothing periodic runs.
    linkName*: string
      ## `--link-name`: a name the guest gives itself on the link, shown by
      ## the host. Informational only.

  SessionRow* = object
    id*: SessionId
    name*: string
    version*: string
    supervisorProcessId*: uint64
    supervisorUserId*: uint64
    peer*: PeerIdentity
    foreignPidNamespace*: bool
      ## The client runs in a pid namespace other than the daemon's -- a
      ## container's client reaching the host daemon through a forwarded
      ## socket -- by the kernel's evidence, or by the client's claim where
      ## the kernel cannot contradict it (`peer_namespaces`). The pids it reports then name processes the daemon cannot
      ## see, and a child it reports is watched through the connection's
      ## peer process instead (LeaseRunning).
    groupKey*: string
      ## The key of the session group this session joined
      ## (`sessionGroupKey`). Empty for a row built without one, which
      ## admission treats as an interactive group of its own.
    registeredAtMillis*: int64
      ## Monotonic milliseconds of registration: bounds the total wall time
      ## and each wait length this session's pressure reports may claim.
    pressure*: PressureFigures
      ## What this session (one invocation) reported, so its own figures are
      ## readable while it runs. Goes with the row.
    project*: string
    entryPoint*: string
      ## Sizing declarations from `RegisterSession` (`SizingMinor`); empty
      ## when none was made. Written into the session's `runs` row.
    attribution*: RunAttribution
      ## What the session stated its run was built from
      ## (`RunAttributionMinor`); each field empty when not stated.
      ## Written into the session's `runs` row, NULL for an empty field.

  SessionGroupRow* = object
    ## A session group: every session that named it (or, for the per-user
    ## `interactive` group, every session of one owner that named none).
    ##
    ## A GROUP BELONGS TO ITS OWNER. The key is the owner, read from peer
    ## credentials, together with the name, so two users who use the same
    ## name have two groups, and only the owner's connections may change a
    ## group's attributes.
    ##
    ## IT LIVES AS LONG AS A SESSION NAMES IT. The attributes and the counters
    ## are forgotten when the last such session closes.
    key*: string
    name*: string
    ownerKnown*: bool
    ownerUid*: int64
      ## Meaningful when `ownerKnown`; a transport that reports no credentials
      ## leaves the owner unknown, and nobody may then update the group.
    priority*: SessionPriority
    cacheDeadlinePresent*: bool
    cacheDeadlineUnixMillis*: uint64
    className*: string
      ## The class the group belongs to (`RUNQUOTA_CLASS`), set by the
      ## session that created the group and never changed afterwards; empty
      ## for none. A class may hold a reservation in the host file.
    sessions*: int
      ## Open sessions that name the group.
    busySince*: uint64
      ## One past the queue position of the request with which the group last
      ## became busy (had a lease queued or holding capacity after having
      ## none); its place in arrival order. Zero until its first request. It
      ## is not cleared when the group goes idle: the group's next request
      ## finds it idle and takes a new place then.
    grantsTotal*: uint64
      ## Leases granted to the group since it was created.
    grantedCpuMilliMillis*: uint64
      ## The CPU the group's leases held, integrated over the time they held
      ## it (milli-CPU x milliseconds), for leases that have released it.
      ## Reservations, not measurement: the daemon does not watch process
      ## trees.
    waitsTotalMillis*: uint64
    waitMaxMillis*: uint64
      ## How long the group's granted leases had been queued: the total and
      ## the longest single wait.
    heldCpuMilli*: uint64
      ## What the group's granted leases reserve now, kept current by every
      ## grant and release (`applyLeaseResourceUsage`).
    recentCpu*: float64
    recentCpuAtMillis*: int64
      ## The group's decayed past CPU (`runquota_admission.decayedCpu`,
      ## milli-CPU x seconds) as of the monotonic time `recentCpuAtMillis`.
      ## Brought forward whenever `heldCpuMilli` changes, and on reading, so
      ## the held CPU is constant over every interval it integrates. What
      ## `fair-share` orders by, with what the group holds now.

  LeaseRow* = object
    id*: LeaseId
    sessionId*: SessionId
    label*: string
    commandStatsId*: string
    clientCandidateId*: uint64
    resources*: ResourceVector
    priority*: PriorityClass
    purpose*: LeasePurpose
    queueOrder*: uint64
    delivered*: bool
    state*: LeaseLifecycleState
    supervisorProcessId*: uint64
    supervisorUserId*: uint64
    peer*: PeerIdentity
    foreignPidNamespace*: bool
      ## The client runs in a pid namespace other than the daemon's -- a
      ## container's client reaching the host daemon through a forwarded
      ## socket -- by the kernel's evidence, or by the client's claim where
      ## the kernel cannot contradict it (`peer_namespaces`). The pids it reports then name processes the daemon cannot
      ## see, and a child it reports is watched through the connection's
      ## peer process instead (LeaseRunning).
    childProcessId*: uint64
    childStartStamp*: uint64
      ## The child's start stamp, read by the daemon itself when
      ## ``LeaseRunning`` named ``childProcessId``; 0 when it could not be
      ## read. The pid alone stops naming the child the moment the child
      ## exits, so this is what lets the lost-lease reaper tell the child
      ## from a later process that inherited its pid
      ## (``runquota_daemon/child_identity``).
    processGroupId*: uint64
    cleanupRegistered*: bool
    finish*: LeaseFinish
    finishDiagnostic*: Diagnostic
    peakMemoryBytes*: uint64
    processCount*: uint32
    majorPageFaults*: uint64
    pressureEvents*: uint32
    queueDiagnostic*: Diagnostic
    grantSeq*: uint64
      ## The daemon's grant count when this lease was granted (1 for the
      ## first grant); 0 while queued. Orders grants for the set-aside.
    nestedAtMillis*: int64
      ## When a nested lease was last granted under this one (monotonic
      ## milliseconds); 0: never. For the report on what leases use only.
    starvedRecorded*: bool
    starvedGrantSeq*: uint64
      ## A queued memory-heavy request: whether it has been seen starved,
      ## and the grant count at that moment. Only leases granted by then
      ## (`grantSeq <= starvedGrantSeq`) count as memory it can wait for:
      ## a lease granted after it starved was admitted because nothing was
      ## set aside, and would make an outside-memory shortfall look curable.
    heldBySetAsideSinceMillis*: int64
      ## A queued request below the memory-heavy threshold: the first pass a
      ## set-aside held it (monotonic ms; 0: never). It is held by
      ## set-asides for at most one `admission.max-wait` in all, whichever
      ## leases and requests they were for; after that it is judged against
      ## the sample alone, so new leases granted while a set-aside stands
      ## cannot chain the hold.
    curedSinceMillis*: int64
      ## A granted lease: the first pass that counted its memory as curing
      ## memory for a set-aside (monotonic ms; 0: never). It cures for at
      ## most one `admission.max-wait` from then, however many requests wait
      ## on it, so light work is held behind it for at most that long.
    groupKey*: string
      ## The session group of the session that made the request, copied at
      ## request time: a lease whose supervisor was lost outlives its session
      ## and still holds capacity on that group's behalf.
    className*: string
      ## The class of that group, copied at request time for the same
      ## reason: what the lease holds is counted against this class until
      ## it is released, whatever happens to the group.
    benchmarkGateReleased*: bool
      ## A benchmark lease held past `benchmarkMaxHoldMillis`: it still holds
      ## its resources but no longer gates other grants.
    queuedAtMillis*: int64
    grantedAtMillis*: int64
      ## Monotonic milliseconds (`monoMillis`) at which the request was queued
      ## and granted; what the starvation bound and the group counters are
      ## measured from.
    queuedAtMicros*: int64
      ## Monotonic microseconds (`monoMicros`) at which the request was
      ## queued: what `total_wait_micros` and the lease-wait histogram
      ## (`admission_counters`) are measured from. Separate from
      ## `queuedAtMillis` because a millisecond clock reads 0 for every
      ## lease granted within the millisecond it asked, and most are.
    requestedAtUnixMillis*: int64
      ## When the daemon received the request (Unix ms): the execution's
      ## ready time for sizing replay. 0 when unknown.
    startedAtUnixMillis*: int64
      ## When the client reported the lease as starting. Observation only:
      ## the daemon does not watch the process tree, so this is the lease
      ## window it was told about, not a measurement it took.
    fileSlot*: int
      ## This lease's slot in the lease file, plus one; 0 when it has none
      ## (a queued lease, a sub-lease, or a daemon whose file records
      ## nothing). Taken when a host lease is granted, committed before
      ## `LeaseRunningAck`, freed when the lease stops holding capacity
      ## (`runquota_persistence/crash_recovery`).
    recordRequester*: bool
      ## The client asked (`RequesterRecordBit`) that from the grant on the
      ## lease file name the client itself as this lease's child, for the
      ## next daemon only: this run keeps the lease granted and releases it
      ## with the connection, as any granted lease.
    insideLease*: InsideAnswer
      ## Whether this host-lease request came from inside a running lease's
      ## own tree while naming no parent (`inside_lease`), decided once,
      ## when it was queued. Shown only; admission never reads it. A
      ## sub-lease keeps the default and is shown with no answer.
    expectedMemoryBytes*: uint64
      ## The expected peak the request sent (`ExpectedMemoryBit`), 0 when it
      ## sent none. Kept for inspection only (`runquota leases --json` and
      ## `runquota explain`):
      ## admission already folded it into `resources.memory`, and it is
      ## never written into the learned table.
    statedMemoryBytes*: uint64
      ## The size the request stated for this run (`statedMemory`), 0 when
      ## it stated none. For the run's row (`stated_memory_bytes`) only.
    timeLimitMillis*: uint64
      ## The time after which the client ends the command, as the request
      ## stated it (`TimeLimitBit`), 0 when it stated none. Read by
      ## `admission.small-jobs-pass`; the daemon enforces nothing.
    stateDependentPeak*: bool
      ## The request said the command's peak depends on state the command
      ## does not name (`StateDependentPeakBit`): its grant's memory cap is
      ## computed as for a command with no recorded maximum
      ## (`memory_caps.grantMemoryCap`). Its finishes are learned as any
      ## other's.
    expectedMemoryApplied*: bool
      ## Whether that expected peak DECIDED the effective memory: no
      ## estimate was supplied and the hint exceeded the reservation
      ## (`effectiveResources`; the learned figure is not consulted then).
    fileSlotCommitted*: bool
      ## Whether `fileSlot` holds a committed record (the child's identity).
      ## A committed record whose child changes is moved to a fresh slot, never
      ## rewritten in place (`commitFileSlot`).
    recharged*: bool
      ## Reloaded from the lease file at start: a lease an earlier daemon
      ## run granted whose child was still recorded as running. It belongs
      ## to no session of this run, so no client can release, resize or
      ## sub-lease it; it ends only by the orphan policy's verdict.
    witness*: LeaseWitness
      ## The cgroup of this lease's tree, as its client registered it and the
      ## daemon checked it; none for a sub-lease, whose parent carries the
      ## charge, and for a client in another pid namespace. A lost lease is
      ## held while it holds a process. Kept across a restart.
    witnessProblem*: string
      ## Why the lease has no witness although one was named, or "".
    vmEntryProblem*: string
      ## Why the VM entry (kind 2) of this recharged lease's record was not
      ## used: it did not decode, or did not bind to the lease. The lease is
      ## then charged as any lease at its recorded charge, and no guest can
      ## link to it. "" when there was none or it was used.
    fileEntries*: seq[LeaseEntry]
      ## The entries of the lease-file record this lease was recharged from,
      ## less those this build reads, written again with every record of it. A
      ## recharged lease's child never changes, so what they say about it
      ## stays true.
    fileEntryProblem*: string
      ## Why that record's entries were not used, or "".
    rechargedFrom*: string
      ## Which lease of which run it was ("lease 7 of run 0123..."), for
      ## inspection.
    originRunId*: uint64
    originLeaseId*: uint64
      ## For a recharged lease, its ORIGIN: the daemon run and lease id it
      ## was GRANTED under, which is the pair every `RUNQUOTA_PARENT_LEASE`
      ## naming it carries. Kept in its lease-file record across every
      ## restart, so a nested client of the recharged tree is granted from
      ## this lease however many restarts it outlived
      ## (`resolveSubLeaseParent`). 0 for a lease of this run, whose origin
      ## is this run and its own id (`originOf`).
    parentLeaseId*: uint64
      ## 0 for a host lease. Otherwise this is a SUB-LEASE, granted from the
      ## named parent's width and memory and never from the host ledger
      ## (`RequestSubLease`): it is invisible to host admission -- no machine
      ## or share-group usage, no active-lease count, no group held CPU, no
      ## fairness load, no benchmark or pressure gate -- because the parent
      ## already passed all of them for the whole tree it supervises.
    subCpuMinMilli*: uint32
      ## A queued sub-lease's minimum width. Its `resources.cpu` holds the
      ## preferred width until the grant, which narrows it to what fits.
    subMemoryClampable*: bool
      ## A queued sub-lease whose memory its client marked clampable
      ## (`SubLeaseMemoryClampBit`): its `resources.memory` holds what was
      ## asked until the grant, which lowers it to the parent's free memory
      ## then, 0 included. Such a sub-lease never waits for memory.
    subMemorySized*: bool
      ## A build engine's sub-lease (`SubLeaseSizedBit`): it holds
      ## `subSizedBytes` of its parent, or all the parent has when that is
      ## less, and waits until that much is free.
    subSizedBytes*: uint64
      ## A sized sub-lease's figure: the larger of what the action declared
      ## and what the daemon learned of its command. Fixed at the request;
      ## the limit to the parent's memory is applied at the grant.
    subLargerThanParent*: string
      ## For a sized sub-lease whose figure is above its parent's memory: the
      ## sentence that says so, sent with its decision. Empty otherwise.
    memoryIsFigure*: bool
      ## Whether this lease's memory is a REAL FIGURE, so that sized
      ## sub-leases of it are held to it: its request stated it, or the
      ## daemon raised it to a learned figure, and for a sized sub-lease,
      ## it was granted more than 0. False for a client's built-in default,
      ## for a client that cannot say which it is (below
      ## `SizedSubLeaseMinor`), and for a lease recharged after a restart,
      ## whose record does not say.
    subHeldCpuMilli*: uint32
    subHeldMemoryBytes*: uint64
      ## What this lease's granted sub-leases hold of it. Maintained on the
      ## parent by `applyLeaseResourceUsage`, the one place every grant and
      ## every release passes, for the reason the host aggregates are.
    cpuMinMilli*: uint32
    cpuPreferredMilli*: uint32
      ## A host lease's CPU range (negotiated widths). A request with one CPU
      ## value has both equal to it. While QUEUED, `resources.cpu` holds the
      ## preferred width; the grant narrows it to the widest value that fits.
    preferredWidthLearned*: bool
    preferredWidthSentMilli*: uint32
      ## The request marked its preferred width as the client's default
      ## (`WidthRange.preferredDefault`) and the command's learned width was
      ## put in its place (`learned_width`): `cpuPreferredMilli` is the
      ## width chosen, and this is the one the client sent.
    memoryPerSlotBytes*: uint64
      ## A ranged request's memory PER WHOLE SLOT (`WidthRange.memoryPerSlot`,
      ## `MemoryPerSlotMinor`); 0 when the request stated one total, or
      ## supplied an estimate (taken as sent, so never scaled). While QUEUED
      ## `resources.memory` holds the minimum width's memory; the grant
      ## raises it to the memory of the widest width that memory leaves room
      ## for (`memoryForSlots`), and caps `cpuPreferredMilli` there.
    memoryMinimumBytes*: uint64
      ## With `memoryPerSlotBytes`: the effective memory at the minimum width
      ## (the learned estimate may have raised it). No width is reserved less.
    resizable*: bool
      ## The client follows a moving width (a jobserver): the daemon may
      ## widen the lease above its grant while nothing waits, and narrow it
      ## back towards the grant when something does.
    grantCpuMilli*: uint32
      ## The width the lease was granted, as recorded and inspected. It never
      ## changes after the grant; the floor below is what narrowing respects.
    floorCpuMilli*: uint32
      ## The width RunQuota never narrows the lease below: its grant, until
      ## the holder gives width back itself (`LeaseNarrow`), which lowers the
      ## floor to the target it asked for when that is below it
      ## (min(floor, target)); it never rises. Only width above the floor is
      ## lent, and only that is taken back for a waiter.
    plan*: seq[LeasePlanPhase]
    planDeclaredAtMillis*: int64
      ## The phases the holder declared (`DeclareLeasePlan`), clamped to the
      ## lease's range, and when (monotonic milliseconds). Advice to
      ## predictive admission only; empty when none was declared.
    cpuTargetMilli*: uint32
    cpuCurrentMilli*: uint32
      ## The width the jobserver should follow, and the width it last said it
      ## holds. A granted resizable lease charges max(target, current) --
      ## that is its `resources.cpu` -- so a narrowing frees slots only as
      ## tokens come back, and a widening is charged at once.
    growWantedMilli*: uint32
      ## The width the lease grows towards: its preferred width, or less
      ## when its client asked for less (`LeaseGrowRequest`).
    growOrder*: uint64
      ## Arrival order among growth candidates: taken from the queue-order
      ## counter when the lease last fell below the width it grows towards.
    capRoomWaitMillis*: int64
      ## How long the room for its memory cap was the ONLY thing that kept
      ## this request from being granted, added up over the passes
      ## (`noteCapRoomWait`). What the wait for a recorded peak is bounded
      ## by: time spent waiting for CPU, for its turn or behind a held
      ## request is not in it.
    gateHeldSinceMillis*: int64
      ## When a pressure gate (CPU or I/O, ONE time per request whichever
      ## held it) first held this queued request (monotonic; 0: not held).
      ## Kept per request, so fairness reordering the queue does not
      ## restart anyone's wait; restarted when it predates the latest
      ## closure of the gates that hold it (`gateTimerDue`).
    grantedOnGateTimer*: bool
      ## Granted past a closed pressure gate (CPU or I/O) because it had
      ## waited `pressure-max-hold` (inspection says so).
    effectiveIoClass*: IoClass
      ## The I/O class the I/O pressure gate judges this request by: the
      ## class the client sent, or, for one sent as `normal` by a client
      ## that chose none, the class learned for its command stats key.
    ioClassLearned*: bool
      ## Whether ``effectiveIoClass`` was learned. A learned class is judged
      ## only by the I/O gate and charges no IO slot (``resources.ioClass``
      ## stays as the client sent it); a class the client sent keeps the IO
      ## slot charge.
    chargeSinceMillis*: int64
      ## Monotonic milliseconds since which `resources.cpu` has been the
      ## charge; the group's CPU-time counter integrates each charge over
      ## its own interval.
    acceptsReclaimed*: bool
      ## The client runs a reclaimed grant at a lower weight, so admission
      ## may grant this request into predicted slack.
    reclaimed*: bool
      ## Granted into predicted slack rather than free capacity. Charged to
      ## the ledger like any grant; predicted at its charge thereafter.
    memoryCap*: GrantMemoryCap
      ## The memory cap computed when the lease was granted
      ## (`computeMemoryCap`), fixed from then on: leases that end later do
      ## not raise it and leases granted later do not lower it. Kept on the
      ## row so every path that reports the grant (`leaseDecision`, a
      ## `GrantNext`, the `LeaseGranted` answer) carries the same figure.
      ## Not known for a queued lease, a sub-lease (it runs inside its
      ## parent's tree and cap) or a lease with no memory dimension.

  DeclaredTask* = tuple[repositoryId, kind, name: string]
    ## A task as declared on a connection (``declaredTasks``).

  ConnectionContext* = object
    socketClass*: string
      ## The reservation class of the socket the connection arrived on, ""
      ## for the shared socket. Fixed at accept: a connection claims the
      ## class of its socket and no other (`runquota_daemon/class_claims`).
    supervisorProcessId*: uint64
    supervisorUserId*: uint64
    peer*: PeerIdentity
    foreignPidNamespace*: bool
      ## The client runs in a pid namespace other than the daemon's -- a
      ## container's client reaching the host daemon through a forwarded
      ## socket -- by the kernel's evidence, or by the client's claim where
      ## the kernel cannot contradict it (`peer_namespaces`). The pids it reports then name processes the daemon cannot
      ## see, and a child it reports is watched through the connection's
      ## peer process instead (LeaseRunning).
    sessionIds*: seq[SessionId]
    clientMinor*: uint16
      ## The protocol minor the client announced in its `Hello`
      ## (`runquota_protocol.ClientMinorToken`), 0 for a client that
      ## announced none. Decides which optional blocks the daemon may add to
      ## what it SENDS on this connection: a grant's memory cap only at
      ## `MemoryCapMinor` or above, since an older client refuses the bytes.
    declaredRepositories*: Table[string, string]
      ## Repository id -> canonical remote, as declared on this connection
      ## (`DeclareIdentity`, `IdentityMinor`). Kept for the connection's
      ## lifetime: a finish naming a task is written with its task's and
      ## repository's rows, from this content, and only on this connection.
    declaredTasks*: Table[string, DeclaredTask]
      ## Task id -> its content, naming its repository by id, as declared
      ## on this connection. The remote is looked up in
      ## ``declaredRepositories`` when a finish names the task rather than
      ## copied into every task: a remote is up to 512 bytes, its id 71,
      ## and a connection may declare thousands of tasks of one repository.
      ## Together with
      ## ``declaredRepositories`` at most
      ## ``MaxDeclaredIdentitiesPerConnection`` entries.
    insideAnswer*: InsideAnswer
      ## The `inside_lease` answer for the host-lease request frame being
      ## handled, walked on this connection's worker BEFORE the frame took
      ## the daemon-wide lock. Set and consumed by the same frame.
    insideStored*: seq[uint64]
      ## The leases this frame stored an `inside_lease` answer on, counted
      ## and logged once the frame's admission pass has run, under the same
      ## hold of the lock (`noteSelfWaits`).
    peerStartStamp*: uint64
      ## The peer's start stamp, read at `Hello`, so the walk starts only
      ## from the process that said it; 0 when it could not be read.
    preparedDeclaration*: PreparedDeclaration
      ## The store half of the `DeclareExtension` frame being handled, done
      ## on this connection's worker BEFORE the request took the daemon-wide
      ## lock. Set and consumed by the same frame; empty between frames.

  PreparedDeclaration* = object
    ## What a `DeclareExtension`'s store work produced when it ran OUTSIDE
    ## the daemon-wide lock (`prepareDeclaration` in runquota_daemon.nim).
    ##
    ## A declaration that creates or migrates a table runs a
    ## `begin immediate` script, which waits on SQLite's busy timeout for a
    ## retention pass's delete, and nothing that can wait on a pass may run
    ## under the daemon-wide lock (it would stall every other client's
    ## lease for the length of the prune). So the script runs first, on the
    ## connection's worker, and the locked handler only publishes what it
    ## did.
    present*: bool
    requestId*: uint64
      ## The frame this was prepared for; any other frame ignores it.
    outcome*: ExtensionOutcome
    registryReads*: int64
      ## Registry reads the preparation made, added to the daemon's store
      ## counter so `extension_registry_reads` still counts every one.
    learned*: seq[ExtensionRegistryRow]
      ## Every registry entry the preparation read or wrote. The locked
      ## handler merges them into the daemon's `knownExtensions`, keeping
      ## the higher version, so the declaration's authoritative read still
      ## furnishes the row path as it did when it ran under the lock.
    lastError*: string
    status*: StoreStatus
    report*: string
      ## The preparation's handle after its write. A write that failed
      ## without being a rejection degrades a store; the daemon's own store
      ## is degraded the same way under the lock, as it was when the write
      ## ran there.

  HelloPeer* = object
    ## What the daemon learned about a connection's peer BEFORE taking the
    ## daemon-wide lock: its credentials, and the display name of the
    ## principal they name. Resolving a name can block -- ``getpwuid_r`` may
    ## ask NSS/LDAP, ``LookupAccountSidW`` a domain controller -- so it is
    ## done on the connection's own worker and handed in, never done under
    ## the lock every lease decision waits behind.
    identity*: PeerIdentity
    ownerName*: Option[string]
    namespaces*: PeerNamespaces
      ## The kernel's evidence for the peer's pid and user namespaces
      ## (`peer_namespaces`), read from procfs on the same worker.

  SessionPoolDeclaration* = object
    ## What one session declared (`DeclarePools`): the owner it declared as,
    ## read from the peer credentials of the connection that registered it,
    ## and its pools. The owner is recorded with the pools rather than looked
    ## up later, because the session row may already be gone when the
    ## declaration is dropped.
    owner*: string
    pools*: Table[string, uint32]

  MachineUsage* = object
    cpu*: uint32
    memory*: uint64
    ioSlots*: uint32

  ClassFigures* = object
    ## One class's queue time and reported pressure. Inspection output: the
    ## daemon decides nothing from it.
    grants*: uint64
    waitTotalMillis*: uint64
    waitMaxMillis*: uint64
      ## The class's host leases granted, and how long they had been queued
      ## (total and longest), measured by the daemon.
    pressure*: PressureFigures
      ## Build-wait pressure its sessions reported, including the
      ## `class-queue` waits a pool reports for its jobs.

  HostMemoryPass* = object
    ## The host memory sample of ONE ADMISSION PASS (`tryPromoteQueued`):
    ## taken the first time the pass judges a memory-heavy request, and not
    ## again within it. Every lease the pass grants is added to
    ## `grantedBytes` and judged as gone from the sample, because none of
    ## those trees has started yet: without that, one sample could admit
    ## two heavy requests into the same free memory.
    active*: bool
      ## Inside `tryPromoteQueued`. Outside a pass every judgement samples.
    benchmarkKnown*: bool
    benchmarkId*: uint64
      ## The queued benchmark every other request waits for (0: none), found
      ## once for the pass. Not known outside a pass, and no more once the
      ## pass granted a benchmark.
    sampled*: bool
    sample*: HostAvailableMemorySample
    grantedBytes*: uint64
    held*: Table[uint64, Diagnostic]
      ## Leases the rule held in this pass, with why: their waiting
      ## diagnostic, without a second read.
    setAsideBytes*: uint64
      ## Memory set aside, before the pass's grants, for every queued
      ## memory-heavy request that is starved, that the ledger would grant,
      ## and whose shortfall RunQuota can cure: their request plus the
      ## floor. Every grant in the pass, a light one included, is judged
      ## against the sample less this (less its own share, for a request
      ## that holds one), and a request granted gives its share back.
    setAsideFor*: OrderedTable[uint64, uint64]
      ## Lease id -> its request's memory set aside in this pass. One floor
      ## for all of them is part of `setAsideBytes` (`setAsideFloorBytes`).
    setAsideFloorBytes*: uint64
      ## The one floor included in `setAsideBytes` while anything is set
      ## aside; 0 otherwise.
    reached*: HashSet[uint64]
      ## Leases this pass's plans yielded. A queued lease the pass did not
      ## reach (the decision limit) keeps the reason of the pass that last
      ## judged it.
    startGrantSeq*: uint64
      ## `totalGranted` when the pass began. A lease granted in this pass
      ## (a higher `grantSeq`) is already in `grantedBytes`, so it is left
      ## out of the untouched memory, which would count it twice.

  RunExtensionRowTally* = object
    ## The run-keyed rows one run has had queued, in all and per extension
    ## id (`MaxRunExtensionRowsPerRun`, `MaxRunExtensionRowsPerRunExtension`).
    ## A repeated row index counts again: the daemon does not know whether
    ## the store will ignore it.
    total*: int
    perExtension*: Table[string, int]

  PressureFileCache* = object
    path*: string
    mtimeUnix*: int64
    sizeBytes*: int64
    raw*: string

  RunQuotaDaemon* = object
    config*: DaemonConfig
    state*: DaemonState
    namespaces*: ClientNamespaces
      ## The daemon's own pid and user namespaces, read once at start and
      ## compared with each client's (`runquota_protocol/client_namespaces`).
    imageDigest*: string
      ## `imageDigestOf` this daemon's own executable, taken on a thread
      ## `serve` starts before an installer can rename the file aside, and
      ## filled in by the first `RetireDaemon` request. Compared
      ## with the digest a `RetireDaemon` request names. Empty when the image
      ## could not be read, which proves nothing either way.
    nextSessionId*: uint64
    nextLeaseId*: uint64
    nextQueueOrder*: uint64
    totalGranted*: uint64
    totalFinished*: uint64
    sessions*: Table[uint64, SessionRow]
    sessionGroups*: Table[string, SessionGroupRow]
      ## Open session groups by `sessionGroupKey`.
    leases*: Table[uint64, LeaseRow]
    estimates*: Table[string, LearnedEstimateRow]
    estimateScopes*: HashSet[string]
      ## Every scope (launching session name) `estimates` holds a learned
      ## row in, so a per-command question is one lookup per scope rather
      ## than a walk of every row (`growthExpectation`).
    declarationCount*: int
      ## Growth declarations held in `estimates` (`DeclarationScope`),
      ## bounded by `MaxDeclarations`.
    declarationsByUid*: Table[uint64, int]
      ## Of those, how many each declaring uid holds, so a uid other than
      ## root is bounded by `MaxDeclarationsPerUid`. A uid holding none has
      ## no entry.
    cpuEstimateTeachers*: Table[string, seq[int64]]
      ## Per CPU estimate key, the owners whose finishes taught it, ascending
      ## and distinct: as `LearnedEstimateRow.taughtBy` is for a memory row,
      ## and held in memory as the CPU estimates are. `estimatesJson` names
      ## the key's scope only to them and to an administrator.
    cpuEstimates*: Table[string, CpuShapeEstimate]
      ## The learned CPU estimate per estimate key: totals, uncontended
      ## durations per width and the CPU shape (``cpu_shape``). In memory
      ## only, like the hot-path half of ``estimates``.
    estimateStore*: EstimateStore
    observationStore*: ObservationStore
    owners*: OwnerLedger
      ## Every owner this daemon has seen or found in its store, with the
      ## principal each id was derived from (``owners.nim``). What lets a
      ## Hello whose id another principal already holds be refused, and a
      ## known user connect without rewriting its ``users`` row unless the
      ## name changed.
    observationHostId*: string
    observationHardwareId*: string
      ## The hardware identity current for this daemon's host (schema 12:
      ## its content address). Every ``executions`` and ambient row it
      ## writes references this and nothing else, so
      ## a profile transition mid-life would need a restart to be picked
      ## up — a deliberate deferral of the host-identity work. Reported as
      ## ``hardware_id`` in the daemon's status (a ``sha256:`` id); empty
      ## when detection established none.
    observationIdentityReport*: string
    observationBootId*: string
    observationRunIds*: Table[uint64, string]
      ## Session id to the ``runs`` row it opened.
    observationRunsOwed*: Table[string, string]
    observationRunsHeld*: Table[string, Option[OwnerPrincipal]]
      ## Runs whose ``runs`` row names an owner and was held back, owed and
      ## unwritten, because the owner ledger was unread (``owners.unread``),
      ## with the principal that owns each. After a good read the row is
      ## written ahead of the run's next row, unless that principal was
      ## refused, in which case nothing of the run is ever written.
      ## Run id to the ``runs`` statement still OWED to the store: refused
      ## by the writer queue when it was offered, or given up by the writer
      ## after its batches rolled back (``takeAbandonedRuns``). Queued again
      ## ahead of the run's next row (``runRowQueued``); every later row of
      ## the run names it, and ``executions``' foreign key to ``runs`` would
      ## refuse each one and its whole batch. Only owed runs have an entry,
      ## and an entry goes when its run ends.
    observationRunOwners*: Table[string, Option[int64]]
      ## The owner each OPEN run's ``runs`` row names (schema 11), by run id.
      ## The writer hands an abandoned run statement back opaque, and a run
      ## row naming an owner the store has no ``users`` row for is refused
      ## by ``runs_owner_is_a_user`` with its whole batch, so every re-offer
      ## of an owed row queues that owner's owed row first
      ## (``recordOwedOwner``). Forgotten with the run.
    observationRunLosses*: Table[uint64, int64]
      ## Session id to the observations of its run this daemon lost where
      ## it can see them: refused by the writer queue, or refused as a
      ## frame. Written into the run's end record when the session ends,
      ## with the rows a rolled-back batch took, which the writer counts.
      ## Only sessions that lost something have an entry.
    observationLostLeases*: HashSet[uint64]
      ## Leases already charged to their run as a lost execution, so that
      ## one execution is charged once: a ``LeaseFinished`` refused as
      ## contradictory leaves its lease running, and the release or reclaim
      ## that follows must not charge it again. An entry goes with its
      ## lease (``removeLeaseFromTable``).
    observationExecutionIds*: Table[uint64, tuple[executionId: string,
        sessionId: uint64]]
      ## Lease id to the ``executions`` row it produced, and to the session
      ## that owned the lease (for extension rows).
      ##
      ## THE ONLY WAY AN EXTENSION ROW CAN BE JOINED TO THE SPINE. The
      ## execution id is minted here when the lease finishes and is never
      ## sent to the client, so a client-supplied key would be an
      ## invention; the client names the LEASE it was granted, and this
      ## table is what turns that into the row's key.
      ##
      ## THE SESSION IS REMEMBERED BESIDE IT, AND IS THE OWNERSHIP CHECK.
      ## It cannot be `daemon.leases`: a client releases a lease as soon as
      ## its process exits, which deletes the row, whereas the facts a
      ## build knows about that action -- its output sizes, its dependency
      ## evidence -- are not complete until much later. Checking a table
      ## the client has already been told to empty would refuse every
      ## honest row and accept none.
      ##
      ## BOUNDED, and the bound is what makes a late row a DROP rather
      ## than a leak: a build that runs a million actions must not grow a
      ## million-entry map for rows most of its clients will never send.
      ## The oldest entries go first, and a row arriving after its entry
      ## was evicted is counted as a rejected observation like any other
      ## loss.
    observationExecutionOrder*: seq[uint64]
      ## Insertion order for the bound above. A sequence rather than a
      ## timestamp because eviction is by AGE OF ENTRY, and two leases
      ## finishing in the same millisecond must still evict in a defined
      ## order or two runs of the same build could differ.
    observationExtensionRows*: uint64
      ## Extension rows admitted and queued for the writer.
    observationExtensionRowsRefused*: uint64
      ## Extension rows refused, for any reason — a payload that would not
      ## decode, a lease this connection does not own, a lease whose
      ## execution has been evicted, or a row the store would not admit.
      ## Counted rather than reported, because the message is one-way and
      ## a reply is the round trip it exists to avoid.
    observationRunExtensionRowsCapped*: uint64
      ## Run-keyed extension rows refused because their run already had
      ## ``runExtensionRowCapPerRun`` of them, or
      ## ``runExtensionRowCapPerExtension`` of that extension's. Also
      ## counted in ``observationExtensionRowsRefused``.
    observationRunExtensionRowTally*: Table[uint64, RunExtensionRowTally]
      ## Session id to the run-keyed rows its run has had queued, for the
      ## caps above. Forgotten when the run ends (``endObservationRun``):
      ## nothing of the run can be recorded after it.
    runExtensionRowCapPerRun*: int
      ## ``MaxRunExtensionRowsPerRun``, or lower under the test knob.
    runExtensionRowCapPerExtension*: int
      ## ``MaxRunExtensionRowsPerRunExtension``, or lower under the test
      ## knob.
    observationsAccepted*: uint64
      ## In-flight ``LeaseObservation`` reports folded into ``self_*``.
    pressureReportsRefused*: uint64
    identityDeclarationsRefused*: uint64
      ## `DeclareIdentity` frames refused: unreadable, on a connection that
      ## does not own the session, an id that is not its content's, content
      ## that is not canonical or out of bounds, a task whose repository was
      ## not declared first, a redeclaration with other content, or past the
      ## per-connection bound. One-way, so this count is the only report.
    identityReferencesRefused*: uint64
      ## Finishes naming a task not declared on their connection. The
      ## execution's row is not written (and is charged to its run as a
      ## lost observation); the finish itself is acknowledged.
      ## ``PressureReport`` messages refused (unreadable, or naming a session
      ## this connection did not register). Counted rather than answered:
      ## the message is one-way.
    selfWaitsTotal*: uint64
      ## Host-lease requests answered `inside` a running lease that waited,
      ## since this daemon started (`self_waits_total`); each counts once.
    selfWaitsLogged*: Table[uint64, HashSet[uint64]]
      ## Per lease, the requesting sessions already written to the log, so
      ## each pair is logged once. Only a lease in the table gets an entry,
      ## and it goes when the lease leaves the table, so this holds live
      ## leases only.
    observationsRejected*: uint64
      ## Reports refused, for any reason. Every lost
      ## observation must be COUNTED, and a refusal is a loss: the client believes
      ## it reported and the store disagrees, so the number has to be
      ## readable somewhere. It is one counter rather than one per reason
      ## because the reason is already in the daemon's own view and the
      ## count is what a reader needs to distrust a window.
    deferredBatchesAccepted*: uint64
      ## Exit flushes from standalone clients that were recorded. A
      ## batch, not a row: one long-lived client that ran without a daemon
      ## produces exactly one of these however many executions it buffered.
    deferredBatchesRefused*: uint64
      ## Exit flushes refused — a batch that would not decode, or one
      ## claiming a COMPLETE capture window, which a client that ran with
      ## nothing draining it cannot have had. Counted here because the
      ## message is one-way: the client is exiting and is never told.
    deferredExecutionsRecorded*: uint64
      ## Rows written out of accepted batches, so "the flush landed" and
      ## "the flush arrived empty" are distinguishable from outside.
    connectionsFailed*: uint64
      ## Connections that never became a session: one that ended before its
      ## ``Hello`` completed — the peer vanished, or its opening frame was
      ## refused — or one that got past ``Hello`` and then raised instead of
      ## completing. The daemon survives each — it is host-wide, and a single
      ## client must not be able to stop it — so this is the only place such
      ## a failure is visible. A non-zero value with a healthy lease count is
      ## usually peers that connect and vanish; a value tracking the lease
      ## count is a real defect in the connection path.
      ##
      ## THE PRE-HELLO HALF IS WHY THIS IS NOT "raised". A peer that connects
      ## and drops provokes no exception anywhere, so a counter fed only from
      ## ``except`` arms read zero through exactly the population the sentence
      ## above describes.
    observationsContradictory*: uint64
      ## Executions whose finish carried a termination its own exit could
      ## not support — a resource-limit or deadline kill reported beside a
      ## clean exit — and which therefore produced NO row.
      ##
      ## A SEPARATE COUNTER FROM ``observationsRejected``, which is about
      ## in-flight self-reports and about nothing else. These are whole
      ## executions the store does not hold and the client believes it
      ## reported, so a reader deciding whether a window is thinned needs
      ## them counted apart from a refused sample of a live one.
      ##
      ## Counted rather than reported, for the reason ``captureObservation``
      ## gives: the alternative is failing a ``LeaseFinished``, which
      ## strands the lease.
    statsPublisher*: StatsPublisher
      ## The published aggregate table. WRITE-ONLY FROM HERE: nothing in
      ## the daemon ever reads it back, and no daemon decision depends on
      ## it. It is published output living in a host-wide segment, and a
      ## decision that consulted it would be a decision that depends on
      ## memory outside the daemon's own address space — which the
      ## transport spec's §"Trust and the privilege boundary" forbids.
      ##
      ## Started AFTER the rendezvous directory exists, by
      ## ``startStatsPublisher``, because the table lives beside the socket.
      ## A daemon that cannot publish keeps serving: the socket is the
      ## answer of record and this only removes a round trip from it.
    runId*: uint64
      ## A random identifier of this daemon run (`newRunId`), reported in
      ## `HelloOk` and carried by every lease reference that crosses a
      ## connection: a reference from another run is refused.
    leaseFile*: LeaseFile
      ## The running leases, recorded for the next daemon on this endpoint
      ## (§ Running Leases Across A Daemon Restart). Off for an in-process
      ## daemon; mapped by `serve` once the endpoint is bound.
    leaseFileRecharged*: int
      ## Leases reloaded from the previous run's file at start.
    leaseFileReleasedAtLoad*: int
      ## Slots the previous run had taken and never committed: released.
    leaseFileBrokenTree*: int
      ## Sub-lease records reloaded as host leases at their recorded charge
      ## because their parent chain did not reach a host record of the file
      ## (a missing parent, a self-parent, a cycle).
    leaseFileDiscarded*: string
      ## Why the file found at start was not read ("another boot"), or "".
    leaseFileUnrecorded*: uint64
      ## Grants that could not be recorded although the file is open (a
      ## record whose machine id and class do not fit a slot). Each is a
      ## lease the next daemon would not charge, so it is counted.
    selfReportsReaped*: uint64
      ## Live self-reports dropped on behalf of a client that did not end
      ## them itself — a supervisor whose connection died mid-execution.
      ## Non-zero means the crash exit fired, which is the only evidence
      ## that the leak the ambient-sampler work recorded is actually closed rather than merely
      ## unreachable in the happy path.
    refusedReleaseLines*: RefusalLog
      ## Refused requests to release a lost lease, as the log takes them.
    lostLeasesReaped*: uint64
    sessionPools*: Table[uint64, SessionPoolDeclaration]
      ## Session id to the pools that session declared (`DeclarePools`) and
      ## the owner it declared them as. Removed with the session, orderly or
      ## not; `declaredPools` in the config is recomputed from what remains.
    pendingDenials*: Table[uint64, seq[LeaseDecision]]
      ## Session id to the denials a reload decided for its queued leases,
      ## delivered on that session's next `GrantNext`. The leases themselves
      ## have already left the table (`reloadHostConfig`).
    hostConfigReloads*: uint64
      ## `ReloadHostConfig` requests that changed the budget in force (or
      ## re-applied an unchanged one): the file parsed.
    hostConfigReloadsRefused*: uint64
      ## Reloads refused because the file did not parse or could not be read.
      ## The budget in force is then the previous one, unchanged.
      ## ``supervisor_lost`` leases released because their child process is
      ## provably gone.
      ##
      ## A lease whose supervisor died keeps its resources accounted, on
      ## purpose: the child it launched may still be running, and dropping
      ## the reservation would let the daemon hand the same CPU and memory
      ## to someone else while the orphan still holds them. What that
      ## reasoning does not supply is an END. Nothing ever asked whether the
      ## orphan had exited, so the reservation outlived the process by the
      ## daemon's whole lifetime and the capacity was gone until a restart.
      ##
      ## The failure that follows is silent and total: requests that no
      ## longer fit are QUEUED rather than denied, so a host with enough
      ## leaked leases stops admitting work while reporting itself healthy.
      ## Non-zero here is the evidence that the end exists.
    activeLeaseCount*: uint32
    activeBenchmarkCount*: uint32
    machineUsage*: Table[string, MachineUsage]
    cpuShareGroupUsage*: Table[string, uint32]
    classUsage*: Table[string, MachineUsage]
      ## What each class's granted host leases on the `local` machine charge
      ## now (CPU charge, memory), kept by the same paths as `machineUsage`.
      ## The reservations are judged against it.
    classesWaiting*: HashSet[string]
      ## Classes with a queued host lease, as of the current admission
      ## pass: a lending class's idle reservation is held for it only while
      ## it waits.
    classFigures*: Table[string, ClassFigures]
      ## Per class: the daemon's own queue-time counters of its leases and
      ## the build-wait pressure its sessions reported (class-queue waits
      ## among them). Bounded by `MaxTrackedClasses`.
    classesUntracked*: uint64
      ## Times a class's figures were not kept because `MaxTrackedClasses`
      ## classes the host file does not name were kept already.
    namedPoolUsage*: Table[string, uint32]
      ## Units held per pool name, over every owner: what a HOST-WIDE pool
      ## (`namedPoolCaps`) is measured against.
    ownerPoolUsage*: Table[string, uint32]
      ## Units held per (owner, pool name), keyed `ownerPoolKey`: what a
      ## DECLARED pool, which is its owner's alone, is measured against. Both
      ## tables are kept for every lease, so a reload that moves a name
      ## between the two scopes finds the right figure already counted.
    pressureFileCache*: PressureFileCache
    memoryPass*: HostMemoryPass
      ## The current admission pass's host memory sample (see the type).
    lastMemorySample*: HostAvailableMemorySample
    lastMemorySampleMillis*: int64
      ## The last host memory sample a memory-heavy grant decision took, and
      ## when (monotonic milliseconds); reported by status. 0: none yet.
    lastMemorySampleUnixMillis*: int64
      ## The same moment in Unix time, for the metrics' timestamp.
    leaseCpuWindows*: Table[uint64, LeaseCpuWindow]
      ## By lease id: the CPU readings of the running leases (`lease-cpu`).
    leaseUseRead*: LeaseUseAnswer
      ## The last reading of what the leases use, kept for
      ## `LeaseUseKeptMillis` so that repeated questions walk no tree.
    memoryProcRoot*: string
      ## Where the Linux sampler reads `meminfo` and `arcstats`:
      ## `host_memory.memoryProcRoot` of the daemon's environment, fixed at start.
    memoryCgroupFs*: string
      ## The cgroup v2 filesystem a placement leaf's `memory.current` is
      ## read from (`/sys/fs/cgroup`; a test's own only in a private-scope
      ## daemon), fixed at start.
    lastUntouched*: UntouchedMemory
      ## The untouched memory of the held leases, taken with the last host
      ## memory sample (`untouched_memory`); reported by status.
    hostMemoryTotalBytes*: uint64
      ## The host's total memory: `MemTotal` at start, then each pass's
      ## sample's (0: unreadable). A memory-heavy request whose memory plus
      ## the floor exceeds it can never fit, and is refused when offered.
    memoryTotalShrunk*: bool
      ## A sample showed a smaller total than the one before: queued
      ## requests that can no longer fit with their floor are refused at the
      ## end of the pass.
    passesRun*: uint64
      ## Admission passes run since start (`tryPromoteQueuedOnce`).
    pollPassDueMicros*: int64
      ## From when on (monotonic) a waiting client's poll runs an admission
      ## pass of its own (`pollPassDue`). 0: at once, because the last pass
      ## stopped at its decision limit.
    passesAbandoned*: uint64
      ## Times `runRequestedPasses` stopped with a pass still requested;
      ## reported in `status --json` and the metrics file.
    passRequested*: bool
      ## An admission pass was asked for while one was running; it runs as
      ## soon as that one ends (`runRequestedPasses`).
    memorySamples*: uint64
      ## Host memory samples taken since start: one per admission pass in
      ## which the ledger would grant a memory-heavy request, none for
      ## lighter requests or for requests still waiting for the budget.
    cpuPressure*: CpuPressureGate
      ## The CPU pressure gate (reclaimed admission, widening, and since the
      ## 2026-12-01 amendment declared-width grants above the floor).
    ioPressure*: CpuPressureGate
      ## The I/O pressure gate: the same hysteresis on the I/O signal, with
      ## its own thresholds. It holds only io-heavy and exclusive-io work.
    ioPressureReader*: IoPressureReader
      ## What reads the I/O signal (it keeps state between reads on macOS
      ## and Windows, whose figures are rates).
    memoryPressure*: MemoryPressureGate
      ## The memory-pressure gate: Linux PSI memory `full` avg10, with its
      ## smallest closed time, opening window and max hold. It holds new
      ## top-level requests, never sub-leases of running leases.
    hostLoad*: HostLoadCeiling
      ## The host-load ceiling over every host grant: the last reading of
      ## the one-minute load, and whether the last pass applied it.
    hostLoadReader*: HostLoadReader
      ## What reads the load (it keeps the damped average on Windows).
    loadHeldIds*: HashSet[uint64]
      ## The requests the last admission pass held for the host-load
      ## ceiling, so their queue diagnostic says why they wait.
    capRoomHeld*: Table[uint64, Diagnostic]
      ## The requests the last admission pass held ONLY because the room for
      ## their `budget` memory cap was below what they need
      ## (`noteCapRoomWait`), with the reason each waits.
    capRoomHeldBefore*: HashSet[uint64]
      ## The same for the pass before the one running, less those whose time
      ## since then is already counted (`creditCapRoomWait`).
    capRoomPassMillis*: int64
    capRoomSinceLastPassMillis*: int64
      ## When the last pass began (monotonic), and how long after the one
      ## before it.
    gateTimerGrantTimes*: seq[int64]
      ## When a pressure gate (CPU or I/O: the timer is SHARED) let requests
      ## through on their timer
      ## (monotonic), the last `pressure-max-hold` of them and no older: a
      ## SLIDING window, so at most `pressure-hold-grants` such grants fall
      ## in any `pressure-max-hold` (a fixed interval would let nearly twice
      ## that through across its boundary, before the signal shows them),
      ## and pressure that never lifts still admits that many per interval.
    gateHeldInLastPass*: uint64
      ## Requests the gate held in the last admission pass.
    gateHeldIds*: HashSet[uint64]
      ## Which they were, so their queue diagnostic says why they wait.
      ## Held by the CPU gate.
    ioGateHeldIds*: HashSet[uint64]
      ## Held by the I/O gate in the last pass (a request can be in both).
    memoryGateHeldIds*: Table[uint64, MemoryGateHold]
      ## Held by the memory-pressure gate in the last pass (the reserved and
      ## the ordinary pass), with how, so the queue diagnostic gives its
      ## wait line. Such a request reaches neither the CPU nor the I/O
      ## gate in that pass.
    memoryGateOldestId*: uint64
      ## The oldest waiting top-level request at the start of the last pass
      ## (0: none): the one the memory-pressure gate's max hold may let
      ## through.
    memoryGatePassedOver*: HashSet[uint64]
      ## Requests the last pass passed over for the benchmark gate or host
      ## memory (its pressure level before the memory-pressure gate, or the
      ## host-memory fit after it). The next pass does not choose one of
      ## them as the oldest, so a request that cannot be granted for a
      ## reason no grant cures cannot keep the max hold from letting the
      ## next one through.
    backfillHeldId*: uint64
      ## THE HELD REQUEST of `starvation` (0: none): the first starved
      ## request the last admission pass could not grant. Requests behind
      ## it are granted only within its backfill room
      ## (`fitsBackfillRoom`; the `starvation` rule since 2026-12-09).
    backfillHeldSinceMillis*: int64
    backfillHeldSinceUnixMillis*: int64
      ## When the hold on `backfillHeldId` began (monotonic, and the wall
      ## clock for `status`); 0 with no hold. Shown only: no decision reads
      ## them.
    backfillFreeCpu*: uint64
    backfillFreeMemory*: uint64
    backfillFreeIo*: uint64
      ## What the held request's machine had free at the end of the last
      ## admission pass (less what other classes' reservations keep from
      ## it), so `status` shows the free capacity, the allowance and the
      ## queue diagnostics of ONE pass. 0 with no hold. Shown only.
    backfillBehindIds*: HashSet[uint64]
      ## The requests the last admission pass found fitting the free
      ## capacity but not the held request's backfill room or allowance,
      ## so their queue diagnostic names the request the room is kept for.
      ## Recorded only: no decision reads it.
    backfillGrantedPast*: HashSet[uint64]
      ## The leases granted past that hold, while it stood. What they still
      ## hold comes off the room, so backfill never takes what the held
      ## request needs. Cleared when the hold ends or moves to another
      ## request.
    smallJobsGranted*: HashSet[uint64]
      ## `admission.small-jobs-pass`: the running leases that rule granted
      ## past a held request.
    heldTurns*: Table[uint64, HashSet[uint64]]
      ## Waiting requests whose turn has come while they were held, each
      ## with the small jobs that ran then: what is granted past it after
      ## them must leave it room (`noteHeldTurn`, `smallJobMayPass`).
    backfillAllowanceCpu*: uint64
    backfillAllowanceMemory*: uint64
    backfillAllowanceIo*: uint64
      ## THE BACKFILL ALLOWANCE on the held request's machine: what was free
      ## there when the hold began, less every grant made past it since
      ## (never given back). Capacity freed while the request is held is
      ## COLLECTED for it, so backfill takes only what was already free.
    urgentRun*: Table[string, uint32]
    urgentRunReserved*: Table[string, uint32]
      ## `AdmissionPolicy.urgentRun` between passes, for the ordinary pass
      ## and for the reserved one.
    usageAtLastPass*: Table[string, MachineUsage]
    groupUsageAtLastPass*: Table[string, uint32]
      ## Each machine's and CPU group's usage at the end of the last
      ## admission pass: a hold that begins in a pass collects what was
      ## released since (`startBackfillHold`).
    gateTimerGrants*: uint64
      ## Requests granted since start because they had waited
      ## `pressure-max-hold` under a closed gate.
    reclaimedGranted*: uint64
      ## Reclaimed grants made since start.
    lastReclaimDecision*: string
      ## Why the last reclaim-eligible request was or was not admitted into
      ## predicted slack, with the figures it was judged by, and what held
      ## it when the CPU was there (inspection).
    virtualMachines*: Table[uint64, VirtualMachineRow]
      ## Lease id to the registered VM it holds (`RegisterVirtualMachine`).
      ## Removed with the lease, however the lease ends.
    vmProcessStampReader*: proc (processId: uint64): uint64 {.nimcall.}
      ## Reads a VM process's start stamp for `VirtualMachineStarted` and
      ## for restoring a VM: `processStartStamp` when nil. Tests set it to
      ## stand for a process the daemon may not read (stamp 0).
    nextLinkId*: uint64
    vmLinksAccepted*: uint64
    vmLinksRefused*: uint64
    vmLinksTimedOut*: uint64
      ## Links closed because no `MachineLink` attached them within the
      ## handshake deadline (`vmLinkHandshakeMillis`).
    vmReportsAccepted*: uint64
    vmReportsRefused*: uint64
      ## Host-link counters: links attached and refused, reports applied and
      ## dropped (a report on a link whose VM is gone, or that did not
      ## decode).
    vmLinkListening*: bool
    vmLinkError*: string
      ## Whether the vsock listener is up, or why it could not start.
    admission*: AdmissionCounters
      ## Lease requests refused, by reason, and how long granted leases
      ## waited (`admission_counters`): `total_rejected`, `rejected`,
      ## `total_wait_micros` and `lease_wait_histogram` in
      ## `runquota status --json`.
    capacity*: CapacityLedger
      ## The per-host and per-session-group counters capacity tools read
      ## (`capacity_metrics`): CPU used by finished leases, grants and
      ## waits. Kept whether or not the text file is written, because
      ## `runquota status --json` carries them too.
