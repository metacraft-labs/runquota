import std/[algorithm, atomics, cpuinfo, locks, monotimes, options, os, sets,
  strutils, tables, times]

when defined(posix):
  # `getuid` for the host-state-directory ownership check below.
  import std/posix
  # A served connection's descriptor (`servedDescriptor`, `closeServed`).
  from std/nativesockets import osInvalidSocket
  from std/net import getFd

import runquota_daemon/types as daemonTypes
# The Service Control Manager host. Imported unconditionally -- the POSIX
# arm of that module answers "not a service" to every question -- so `serve`
# below reads the same on both platforms and the contract is compiled on
# every leg rather than only on the one that uses it.
import runquota_daemon/windows_service
import runquota_daemon/host_config
import runquota_daemon/benchmark_policy
import runquota_daemon/host_administrator
import runquota_daemon/store_files
import runquota_daemon/host_memory
import runquota_daemon/reload_report
import runquota_daemon/child_identity
import runquota_daemon/log_budget
import runquota_daemon/lease_use
import runquota_daemon/inside_lease
import runquota_daemon/parent_watch
import runquota_daemon/socket_activation
import runquota_daemon/class_claims
import runquota_daemon/class_sockets
import runquota_daemon/prediction
import runquota_daemon/host_link
import runquota_daemon/memory_caps
import runquota_daemon/learned_width
import runquota_daemon/memory_fit
import runquota_daemon/label_text
import runquota_admission
import runquota_codec
import runquota_core
import runquota_core/process_owned
import runquota_core/jwt
import runquota_core/sqlite_inproc
import runquota_core/image_digest
import runquota_core/measurement
import runquota_host
import runquota_host_macos
when defined(linux):
  # The memory-heavy grant's sample on Linux (`sampleLinuxAvailableMemory`).
  import runquota_host_linux
when defined(windows):
  # Windows: pull in the Windows host backend so configuredPressureSample()
  # below can route to GlobalMemoryStatusEx instead of the macOS stub (which
  # always returns "unavailable" off-macOS).
  import runquota_host_windows
  # `createFileW` for the stop wake -- the named-pipe analogue of the POSIX
  # arm's `connect` to its own socket. See the Windows branch of the
  # shutdown-handler triple below.
  import std/winlean
import runquota_ipc
when defined(linux):
  import runquota_ipc/vsock
import runquota_observation_store
import runquota_persistence
import runquota_protocol
import runquota_stats_table/publisher as statsPublisherLib

export daemonTypes
# Re-exported so `apps/runquotad` can adopt the SCM protocol through the
# one library it already imports. `serve` owns the RUNNING report and the
# stop watch; the entry point owns the dispatcher connection and the
# stdio redirection, because both have to happen before `serve` prints
# its first line.
export windows_service
export reload_report
# `runquotad` reads `RUNQUOTA_EXIT_WITH_PARENT` through this, at start.
export parent_watch
# And systemd's `LISTEN_*` hand-over through this one.
export socket_activation
# The class-socket rule, for tests and for the platform legs that reuse it.
export class_claims

const libraryName* = "runquota_daemon"

proc libraryInfo*(): daemonTypes.LibraryInfo =
  daemonTypes.LibraryInfo(name: libraryName)

const DefaultAdmissionHorizonMillis* = 10_000'i64
  ## `admission.horizon`: how far ahead a reclaimed grant's CPU must be
  ## predicted free.

proc defaultDaemonConfig*(endpoint = defaultEndpoint();
                          procRoot = memoryProcRootFromEnvironment()):
    DaemonConfig =
  ## The built-in budget is proportional to the host: one core per logical
  ## processor, and `DefaultMemoryBudgetPercent` (75%) of physical memory --
  ## the flat 16 GiB it replaced (`FallbackMemoryBudgetBytes`) survives only
  ## for a host whose memory cannot be read. A constant is too
  ## small for a workstation and too large for a laptop, and a host file
  ## remains the way to say anything else.
  let cpu = milliCpu(max(1, countProcessors()) * 1000)
  # THE ONE ROOT, chosen here and kept in the config: the budget below and
  # every sample the daemon takes read it (`initDaemon`).
  let memory = bytes(defaultMemoryBudgetBytes(hostPhysicalMemoryBytes(procRoot)))
  # THE DAEMON'S OWN EXECUTABLE, read once here so every denial can name it
  # (`refusedByText`). A DIAGNOSTIC MUST NEVER BE THE THING THAT FAILS: a
  # platform that will not answer leaves the path empty and the denial names
  # the pid alone, rather than taking the whole daemon down over a clause in
  # an error message.
  let ownPath =
    try:
      getAppFilename()
    except OSError:
      ""
    except CatchableError:
      ""
  DaemonConfig(
    endpoint: endpoint,
    daemonId: uint64(getCurrentProcessId()),
    daemonPath: ownPath,
    cpuSlots: cpu,
    memoryBytes: memory,
    hostConfigPath: host_config.hostConfigPath,
    builtinMemoryBytes: memory,
    builtinCpuSlots: cpu,
    ioSlots: 1'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "0.1.0",
    pressureSource: pressureSourceHost,
    pressureFile: "",
    pressureRequired: false,
    memoryPressureHeavyBytes: bytes(512'u64 * 1024'u64 * 1024'u64),
    procRoot: procRoot,
    memoryFloorBytes: DefaultMemoryFloorBytes,
    memoryWarningPct: DefaultMemoryWarningPct,
    memoryCriticalPct: DefaultMemoryCriticalPct,
    estimateDbPath: "",
    estimateQueueCapacity: 128,
    observationDbPath: "",
    captureOn: measureCapture in defaultMeasurements(),
    writeStatsDisabled: false,
    observationQueueCapacity: 1024,
    hostIdentityFilePath: "",
    ambientSampleIntervalMillis: defaultAmbientCadenceMillis,
    metricsTextfilePath: "",
    metricsIntervalMillis: DefaultMetricsIntervalMillis,
    pressureLongWaitMillis: DefaultLongWaitMillis,
    profileUncontendedPct: DefaultUncontendedOtherCpuPct,
    retentionPolicy: defaultRetentionPolicy(),
    retentionSweepIntervalMillis: defaultRetentionSweepIntervalMillis,
    retentionMaxDeferredSweeps: defaultMaxDeferredSweeps,
    benchmarkMaxQueueWaitMillis: DefaultBenchmarkMaxQueueWaitMillis,
    benchmarkMaxHoldMillis: DefaultBenchmarkMaxHoldMillis,
    admissionMaxWaitMillis: DefaultMaxWaitMillis,
    admissionOrder: @DefaultAdmissionOrder,
    shareBetweenUsers: sbuDrf,
    smallJobsPass: false,
    predictiveAdmission: false,
    admissionHorizonMillis: DefaultAdmissionHorizonMillis,
    pressureHighPct: DefaultPressureHighPct,
    pressureMaxHoldMillis: DefaultPressureMaxHoldMillis,
    pressureHoldGrantsLimit: 0'u32,
    pressureLowPct: DefaultPressureLowPct,
    cpuPressureFile: DefaultCpuPressureFile,
    loadLimit: DefaultLoadLimit,
    loadFile: DefaultLoadFile,
    ioPressureHighPct: DefaultIoPressureHighPct,
    ioPressureLowPct: DefaultIoPressureLowPct,
    ioHeavyRateBytes: DefaultIoHeavyRateBytes,
    ioPressureFile: DefaultIoPressureFile,
    ioPressureOn: measureIoPressure in defaultMeasurements(),
    memoryPressureOn: measureMemoryPressure in defaultMeasurements(),
    leaseCpuOn: measureLeaseCpu in defaultMeasurements(),
    memoryPsiFile: DefaultMemoryPressureFile,
    memoryPressureHighPct: DefaultMemoryPressureHighPct,
    memoryPressureLowPct: DefaultMemoryPressureLowPct,
    memoryPressureMinHoldMillis: DefaultMemoryPressureMinHoldMillis,
    memoryPressureMaxHoldMillis: DefaultMemoryPressureMaxHoldMillis,
    memoryPressureOpenStepMillis: DefaultMemoryPressureOpenStepMillis,
    fleetShipOn: measureFleetShip in defaultMeasurements(),
    hostBusyFile: ""
  )

proc admissionOrderOf(host: HostConfig): seq[AdmissionKey] =
  ## The file's `admission.order`, or the default. The reader has already
  ## refused an empty, unknown or repeated key, so a refusal here would mean
  ## the two key lists drifted apart; it is reported, never ignored.
  if host.admissionOrder.isNone:
    return @DefaultAdmissionOrder
  var error = ""
  if not parseAdmissionOrder(host.admissionOrder.get, result, error):
    raise newException(HostConfigError, host.sourcePath & ": " & error)

proc shareBetweenUsersOf(host: HostConfig): ShareBetweenUsers =
  result = sbuDrf
  if host.shareBetweenUsers.isSome and
      not parseShareBetweenUsers(host.shareBetweenUsers.get, result):
    raise newException(HostConfigError, host.sourcePath &
      ": unknown share-between-users `" & host.shareBetweenUsers.get & "`")


proc daemonMeasurements*(config: DaemonConfig): MeasurementSet =
  ## The daemon-side measurements this configuration takes, derived from the
  ## fields that actually govern them rather than kept beside them, so the
  ## reported state cannot drift from the behaviour.
  if config.captureOn and not config.writeStatsDisabled:
    result.incl(measureCapture)
  if config.ambientSampleIntervalMillis > 0:
    result.incl(measureAmbientSampling)
  if config.metricsTextfilePath.len > 0:
    result.incl(measureMetricsExport)
  if config.ioPressureOn:
    result.incl(measureIoPressure)
  if config.memoryPressureOn:
    result.incl(measureMemoryPressure)
  if config.leaseCpuOn:
    result.incl(measureLeaseCpu)
  # Reported on only where it does something: a `[fleet]` table and capture.
  if config.fleetShipOn and config.fleetConfigured and
      measureCapture in result:
    result.incl(measureFleetShip)

proc memoryPressureNamedOn(switches: openArray[string]): bool =
  ## Whether the switches turn `memory-pressure` on BY NAME (the last entry
  ## that names it says `on`); `all=on` does not count. The switches have
  ## already been accepted by `applyMeasurementSwitches`.
  for text in switches:
    for rawEntry in text.strip().split(','):
      let entry = rawEntry.strip()
      let eq = entry.find('=')
      if eq > 0 and entry[0 ..< eq].strip() == $measureMemoryPressure:
        result = entry[eq + 1 .. ^1].strip() == "on"

proc applyDaemonMeasurementSwitches*(config: var DaemonConfig;
                                     switches: openArray[string]): string =
  ## Apply every `runquotad --measurement` value, in order, onto `config`.
  ## Returns "" on success or why the switches were refused; on refusal
  ## `config` is unchanged.
  ##
  ## THE OLDER SPELLINGS STAY, AND OFF IS NEVER A MATTER OF ORDER.
  ## `--no-write-stats` and `--ambient-sample-interval-millis 0` already turn
  ## two of these off. A switch that turns one off agrees with them; a switch
  ## that explicitly turns one ON while the older flag turned it off is a
  ## contradiction, and is refused rather than resolved by whichever came
  ## last on the command line.
  ##
  ## Client-side measurements are accepted and ignored here, so one value can
  ## be handed to the daemon and to the client alike. Measurements that are
  ## not implemented yet are accepted and do nothing.
  if switches.len == 0:
    return ""
  var measurements = daemonMeasurements(config)
  var namedOn, namedOff: MeasurementSet
  for text in switches:
    let problem = applyMeasurementSwitches(text, measurements, namedOn,
      namedOff)
    if problem.len > 0:
      return problem
  if measureCapture in namedOn and config.writeStatsDisabled:
    return "--measurement capture=on contradicts --no-write-stats"
  if measureAmbientSampling in namedOn and
      config.ambientSampleIntervalMillis <= 0:
    return "--measurement ambient-sampling=on contradicts " &
      "--ambient-sample-interval-millis " &
      $config.ambientSampleIntervalMillis
  # `metrics-export` has no older OFF flag but needs a destination: with no
  # `--metrics-textfile` there is nowhere to write, and an `=on` that did
  # nothing would read as an export that is running.
  if measureMetricsExport in namedOn and config.metricsTextfilePath.len == 0:
    return "--measurement metrics-export=on needs --metrics-textfile PATH"
  # `memory-pressure` reads Linux PSI and nothing else: on another OS an
  # `=on` by name would read as a gate that is running, so it is refused;
  # `all=on` there leaves it off and starts, as it did before the gate.
  var memoryPressureOn = measureMemoryPressure in measurements
  if memoryPressureOn:
    let refusal = memoryPressureRefusal(hostOS)
    if refusal.len > 0:
      if memoryPressureNamedOn(switches):
        return "--measurement memory-pressure=on: " & refusal
      memoryPressureOn = false
  config.captureOn = measureCapture in measurements
  config.ioPressureOn = measureIoPressure in measurements
  config.memoryPressureOn = memoryPressureOn
  config.leaseCpuOn = measureLeaseCpu in measurements
  if measureFleetShip in namedOn:
    config.fleetShipOn = true
  if measureFleetShip in namedOff:
    config.fleetShipOn = false
  if measureAmbientSampling notin measurements:
    config.ambientSampleIntervalMillis = 0
  if measureMetricsExport notin measurements:
    config.metricsTextfilePath = ""
  ""

proc applyPredictiveKeys(config: var DaemonConfig; host: HostConfig) =
  ## `admission.predictive`, `horizon`, `pressure-high` and `pressure-low`:
  ## the file's value or the default, recomputed whole on every reload so
  ## an unset key goes back to its default. No flag names them, except
  ## `--load-limit`, which wins over the file here and on every reload.
  config.predictiveAdmission = host.admissionPredictive.get(false)
  config.smallJobsPass = host.admissionSmallJobsPass.get(false)
  # Recomputed with the other file-only keys, so an unset key goes back to
  # "none" on reload.
  config.writeBytesPerSec = int64(host.writeBytesPerSec.get(0'u64))
  config.admissionHorizonMillis =
    host.admissionHorizonMillis.get(DefaultAdmissionHorizonMillis)
  config.pressureHighPct = host.pressureHighPct.get(DefaultPressureHighPct)
  config.pressureFloorMilli = host.pressureFloorMilli.get(0'u32)
  config.pressureMaxHoldMillis =
    host.pressureMaxHoldMillis.get(DefaultPressureMaxHoldMillis)
  config.pressureHoldGrantsLimit = host.pressureHoldGrantsLimit.get(0'u32)
  config.pressureLowPct = host.pressureLowPct.get(DefaultPressureLowPct)
  config.loadLimit = config.budgetFlags.loadLimit.get(
    host.loadLimit.get(DefaultLoadLimit))
  config.ioPressureHighPct =
    host.ioPressureHighPct.get(DefaultIoPressureHighPct)
  config.ioPressureLowPct = host.ioPressureLowPct.get(DefaultIoPressureLowPct)
  config.ioHeavyRateBytes = host.ioHeavyRateBytes.get(DefaultIoHeavyRateBytes)
  # The memory-pressure gate's keys, likewise.
  config.memoryPressureHighPct =
    host.memoryPressureHighPct.get(DefaultMemoryPressureHighPct)
  config.memoryPressureLowPct =
    host.memoryPressureLowPct.get(DefaultMemoryPressureLowPct)
  config.memoryPressureMinHoldMillis =
    host.memoryPressureMinHoldMillis.get(DefaultMemoryPressureMinHoldMillis)
  config.memoryPressureMaxHoldMillis =
    host.memoryPressureMaxHoldMillis.get(DefaultMemoryPressureMaxHoldMillis)
  config.memoryPressureOpenStepMillis =
    host.memoryPressureOpenStepMillis.get(DefaultMemoryPressureOpenStepMillis)
  # `[memory]`, the memory-heavy grant rule's floor and levels: file-only
  # keys like the ones above, recomputed on every reload.
  config.memoryFloorBytes = host.memoryFloorBytes.get(DefaultMemoryFloorBytes)
  config.memoryWarningPct = host.memoryWarningPct.get(DefaultMemoryWarningPct)
  config.memoryCriticalPct =
    host.memoryCriticalPct.get(DefaultMemoryCriticalPct)

proc memoryPressureLimits(config: DaemonConfig): MemoryPressureLimits =
  ## The memory-pressure gate's settings in force (`[admission]
  ## memory-pressure-*`, recomputed on every reload).
  MemoryPressureLimits(highPct: config.memoryPressureHighPct,
    lowPct: config.memoryPressureLowPct,
    minHoldMillis: config.memoryPressureMinHoldMillis,
    maxHoldMillis: config.memoryPressureMaxHoldMillis,
    openStepMillis: config.memoryPressureOpenStepMillis)

proc applyBenchmarkPolicy(config: var DaemonConfig; host: HostConfig) =
  ## `[benchmark]` of the host file, or the built-in bounds. Used by start
  ## and by every reload (`resolveBudget`), so an absent key returns to its
  ## default.
  config.benchmarkAllowedUsers = host.benchmarkAllowedUsers
  config.benchmarkAllowedGroups = host.benchmarkAllowedGroups
  config.benchmarkMaxQueueWaitMillis =
    host.benchmarkMaxQueueWaitMillis.get(DefaultBenchmarkMaxQueueWaitMillis)
  config.benchmarkMaxHoldMillis =
    host.benchmarkMaxHoldMillis.get(DefaultBenchmarkMaxHoldMillis)

proc applyFleetPolicy(config: var DaemonConfig; host: HostConfig) =
  ## `[fleet]` of the host file. Used by start and by every reload
  ## (`resolveBudget`): removing the table stops the journal.
  config.fleetConfigured = host.fleetConfigured
  config.fleetShareOwners = host.fleetShareOwners
  config.fleetAgentOwners = host.fleetAgentOwners
  config.fleetHub = host.fleetHub
  config.fleetTokenFile = host.fleetTokenFile
  config.fleetHubCaFile = host.fleetHubCaFile
  config.fleetDeferWhileLeased = host.fleetDeferWhileLeased

proc applyHostConfig*(config: var DaemonConfig; host: HostConfig) =
  ## Overlay the host budget file (`runquota_daemon/host_config`) onto
  ## `defaultDaemonConfig`. `runquotad` applies its flags after this, which is
  ## what makes a flag win for one launch.
  if host.memoryBytes.isSome:
    config.memoryBytes = bytes(host.memoryBytes.get)
  if host.cpuMilli.isSome:
    config.cpuSlots = milliCpu(host.cpuMilli.get)
  for name, units in host.pools:
    config.namedPoolCaps[name] = units
  if host.admissionMaxWaitMillis.isSome:
    config.admissionMaxWaitMillis = host.admissionMaxWaitMillis.get
  config.admissionOrder = admissionOrderOf(host)
  config.shareBetweenUsers = shareBetweenUsersOf(host)
  config.applyPredictiveKeys(host)
  config.applyBenchmarkPolicy(host)
  config.applyFleetPolicy(host)

proc recomputePoolCaps*(config: var DaemonConfig) =
  ## The pool caps from the bottom up: what open sessions declared
  ## (`declaredPools`), then the host file's `[pools]` (`hostFilePools`), then
  ## the `--pool` flags. Run by `resolveBudget` (start, reload) and whenever a
  ## declaration is added or leaves with its session.
  ##
  ## `namedPoolCaps` holds the two HOST-WIDE layers only. A declared pool
  ## stays in `declaredPools`, per owner, and `poolCapFor` reads the layers
  ## for one owner: a name the file or a flag sizes is that one host-wide
  ## figure for everybody, any other name is the owner's own declaration.
  ##
  ## WHY A DECLARATION IS ITS OWNER'S. The daemon serves the whole host, and
  ## a pool name is a recipe's word, not a host resource: two users' builds
  ## that both say `serial` or `compile` mean their own work. Kept host-wide,
  ## any user who declared `compile = 1` throttled everyone's compiles, and a
  ## declaration below another user's queued demand got that lease denied.
  ## The owner, not the session, is the scope because one build spreads its
  ## pooled work over several sessions -- reprobuild's out-of-process helper
  ## opens one per action -- and `serial = 1` must still serialise those. A
  ## genuinely host-wide device (a GPU, the host's PTYs) is named in the host
  ## file, which makes it one pool for every user.
  ##
  ## A DECLARATION IS THE BOTTOM LAYER, NOT A FLAG. It is the client's account
  ## of the shape of its own work -- reprobuild declares the pools its build
  ## graph uses -- so the operator's file overrides it, a reload re-reads the
  ## file over it, and `runquota config unset pools.NAME` takes the pool back
  ## to what the sessions declared. A flag-like channel would have pinned the
  ## pool for the daemon's whole life, which is exactly how a
  ## `runquota config set pools.compile 4` used to do nothing to a daemon
  ## reprobuild had started with `--pool compile=8`.
  var pools = initTable[string, uint32]()
  for name, units in config.hostFilePools:
    pools[name] = units
  for name, units in config.budgetFlags.pools:
    pools[name] = units
  config.namedPoolCaps = pools

proc isHostWidePool*(config: DaemonConfig; name: string): bool =
  ## Does the host file or a `--pool` flag size `name`? Then it is one pool
  ## for every owner on the host (`recomputePoolCaps`).
  config.namedPoolCaps.hasKey(name)

proc poolCapFor*(config: DaemonConfig; owner, name: string): uint32 =
  ## The cap in force for `name` as `owner` sees it: the host-wide figure
  ## when the file or a flag sizes it, otherwise the smallest capacity
  ## `owner`'s own open sessions declared. Zero when neither names it.
  if config.namedPoolCaps.hasKey(name):
    return config.namedPoolCaps[name]
  if config.declaredPools.hasKey(owner):
    return config.declaredPools[owner].getOrDefault(name, 0'u32)
  0'u32

proc poolCapSource*(config: DaemonConfig; name: string; owner = ""): string =
  ## Which layer the cap in force for `name`, as `owner` sees it, comes from,
  ## in the spelling the `topology` subject and `PoolsDeclared` use. Empty
  ## when no layer names it for that owner.
  if config.budgetFlags.pools.hasKey(name): "flag"
  elif config.hostFilePools.hasKey(name): "host-file"
  elif config.declaredPools.hasKey(owner) and
      config.declaredPools[owner].hasKey(name): "declared"
  else: ""

proc reservationProblem*(reservations: OrderedTable[string, ClassReservation];
                         cpuSlots: MilliCpu; memoryBytes: Bytes): string =
  ## Why the reservations cannot be put in force under this budget, or "".
  ## A reservation is capacity the class is promised, so the reservations
  ## together must fit the budget itself: the oversubscription target does
  ## not count, and no memory is ever oversubscribed.
  var cpu = 0'u64
  var memory = 0'u64
  var parts: seq[string] = @[]
  for name, reservation in reservations.pairs:
    # SATURATING: the file's figures are any non-negative 64-bit integers,
    # and a sum that wrapped would let reservations far above the budget
    # look as if they fit.
    cpu =
      if reservation.cpuMilli > high(uint64) - cpu: high(uint64)
      else: cpu + reservation.cpuMilli
    memory =
      if reservation.memoryBytes > high(uint64) - memory: high(uint64)
      else: memory + reservation.memoryBytes
    parts.add(name & " " & $reservation.cpuMilli & "m CPU, " &
      humanBytes(reservation.memoryBytes))
  if cpu > uint64(cpuSlots.value):
    return "the class reservations hold " & $cpu & "m CPU in all (" &
      parts.join("; ") & "), above the CPU budget of " &
      $cpuSlots.value & "m; reserved CPU must be real capacity, so the " &
      "reservations together must fit the budget (the oversubscription " &
      "target does not count)"
  if memory > memoryBytes.value:
    return "the class reservations hold " & humanBytes(memory) &
      " of memory in all (" & parts.join("; ") &
      "), above the memory budget of " & humanBytes(memoryBytes.value) &
      "; memory is never oversubscribed"
  ""

proc applyClassKeys(config: var DaemonConfig; host: HostConfig) =
  ## `admission.oversubscription` and the `[reservation.<class>]` tables:
  ## the file's or none, recomputed whole on every reload, so a table the
  ## file dropped is no reservation any more. No flag names them.
  config.oversubscriptionPermille = host.oversubscriptionPermille.get(0'u32)
  config.reservations = host.reservations
  # `[enforcement] memoryCapFactor`, the file's or the default, recomputed
  # on every reload like the keys above: unsetting it takes the factor back
  # to 2. The mode (`memoryCap`) is the launchers' to read, not the daemon's.
  config.memoryCapFactorMilli =
    host.memoryCapFactorMilli.get(DefaultMemoryCapFactorMilli)

proc localMachinePinned*(config: DaemonConfig): bool =
  ## Whether a `--machine local=...` flag pinned the local machine. Only
  ## then are its figures the budget in force and the file's `[machine]`
  ## keys without effect: a `--machine` that names other machines leaves the
  ## local budget to `--cpu-milli`, `--memory-bytes`, the file and the
  ## defaults. (`normalizeTopology` adds a `local` machine only when no
  ## `--machine` was given, so with the flag set a `local` entry is the
  ## flag's.)
  config.budgetFlags.machines and config.machines.hasKey(DefaultMachineId)

proc resolveBudget*(config: var DaemonConfig; host: HostConfig) =
  ## The budget from the bottom up: the built-in defaults, then `host`, then
  ## the flags in `config.budgetFlags`. Used at start and by every reload, so
  ## the two cannot disagree about precedence -- and a reload is computed
  ## from the defaults rather than from whatever the previous file left,
  ## which is what lets `runquota config unset` take a key back to its
  ## default under a running daemon.
  ##
  ## Pools are the pools open sessions declared, then the file's `[pools]`,
  ## then the `--pool` flags (`recomputePoolCaps`). A pool none of the three
  ## names any more is gone (its cap is 0, so new demands for it are refused
  ## and leases already granted in it keep running).
  ##
  ## The admission policy follows the same rule: `admission.order` and
  ## `admission.share-between-users` from the file or the default, and
  ## `admission.max-wait` from the flag, the file or the default.
  # Read before anything is assigned, so a file whose order cannot be used
  # raises with `config` untouched.
  let order = admissionOrderOf(host)
  let share = shareBetweenUsersOf(host)
  if config.builtinMemoryBytes.value == 0:
    config.builtinMemoryBytes = config.memoryBytes
  if config.builtinCpuSlots.value == 0:
    config.builtinCpuSlots = config.cpuSlots
  let flags = config.budgetFlags
  config.memoryBytes =
    if flags.memoryBytes.isSome: flags.memoryBytes.get
    elif host.memoryBytes.isSome: bytes(host.memoryBytes.get)
    else: config.builtinMemoryBytes
  config.cpuSlots =
    if flags.cpuSlots.isSome: flags.cpuSlots.get
    elif host.cpuMilli.isSome: milliCpu(host.cpuMilli.get)
    else: config.builtinCpuSlots
  # A `--machine local=...` flag pins the local machine whole: its figures
  # are the budget in force (`normalizeTopology` copies them over this
  # budget at start), and the file's `[machine]` keys size nothing
  # (`pinnedKeys` reports `machine`). Taken here, so the reservations below
  # are judged against the budget the daemon will admit against, at start
  # and on reload alike. A `--machine` that names other machines only
  # leaves the local budget to the flags, the file and the defaults above.
  if config.localMachinePinned:
    let local = config.machines[DefaultMachineId]
    config.cpuSlots = local.cpuSlots
    config.memoryBytes = local.memoryBytes
  # RESERVATIONS MUST FIT THE BUDGET IN FORCE, judged against the budget
  # this resolution arrives at (a flag may pin it below the file's). A file
  # whose reservations do not fit is refused like a file that does not
  # parse: the daemon does not start, and a reload changes nothing (its
  # caller resolves into a copy, so a raise here leaves the daemon's
  # configuration as it was).
  let reservationRefusal = reservationProblem(host.reservations,
    config.cpuSlots, config.memoryBytes)
  if reservationRefusal.len > 0:
    raise newException(HostConfigError, host.sourcePath & ": " &
      reservationRefusal)
  config.hostFilePools = initTable[string, uint32]()
  for name, units in host.pools:
    config.hostFilePools[name] = units
  config.recomputePoolCaps()
  # THE ADMISSION POLICY, from the bottom like the budget: the defaults, the
  # file's `[admission]`, then the one flag that names a key of it.
  config.admissionMaxWaitMillis =
    if flags.admissionMaxWaitMillis.isSome: flags.admissionMaxWaitMillis.get
    elif host.admissionMaxWaitMillis.isSome: host.admissionMaxWaitMillis.get
    else: DefaultMaxWaitMillis
  config.admissionOrder = order
  config.shareBetweenUsers = share
  config.applyPredictiveKeys(host)
  config.applyBenchmarkPolicy(host)
  config.applyFleetPolicy(host)
  config.applyClassKeys(host)

proc machineCapacity*(id: string; cpuSlots: MilliCpu; memoryBytes: Bytes;
                      ioSlots: uint32; cpuShareGroup = ""): MachineCapacity =
  MachineCapacity(
    id: if id.len == 0: DefaultMachineId else: id,
    cpuSlots: cpuSlots,
    memoryBytes: memoryBytes,
    ioSlots: ioSlots,
    cpuShareGroup: if cpuShareGroup.len == 0: (if id.len ==
        0: DefaultMachineId else: id) else: cpuShareGroup
  )

proc cpuShareGroup*(id: string; cpuSlots: MilliCpu): CpuShareGroup =
  CpuShareGroup(
    id: if id.len == 0: DefaultMachineId else: id,
    cpuSlots: cpuSlots
  )

proc normalizeTopology(config: var DaemonConfig) =
  if config.machines.len == 0:
    config.machines[DefaultMachineId] = machineCapacity(
      DefaultMachineId,
      config.cpuSlots,
      config.memoryBytes,
      config.ioSlots,
      DefaultMachineId
    )
  var machineIds: seq[string] = @[]
  for id in config.machines.keys:
    machineIds.add(id)
  for id in machineIds:
    var machine = config.machines[id]
    if machine.id.len == 0:
      machine.id = id
    if machine.cpuShareGroup.len == 0:
      machine.cpuShareGroup = machine.id
    config.machines[id] = machine
    if not config.cpuShareGroups.hasKey(machine.cpuShareGroup):
      config.cpuShareGroups[machine.cpuShareGroup] = cpuShareGroup(
        machine.cpuShareGroup,
        machine.cpuSlots
      )
  if config.machines.hasKey(DefaultMachineId):
    let local = config.machines[DefaultMachineId]
    config.cpuSlots = local.cpuSlots
    config.memoryBytes = local.memoryBytes
    config.ioSlots = local.ioSlots

proc localCpuShareGroup(config: DaemonConfig): string =
  ## The share group of the machine this daemon *is*, for the hardware
  ## profile. ``cpu_share_group`` is not detectable — it is RunQuota's own
  ## machine-model grouping, and carrying it into the profile is what lets
  ## a merged database tell a pinned VM from a co-tenant guest.
  if config.machines.hasKey(DefaultMachineId):
    let group = config.machines[DefaultMachineId].cpuShareGroup
    if group.len > 0:
      return group
  DefaultMachineId

proc hostStateDirectoryRefusal(config: DaemonConfig): string =
  ## The host-wide state directory's OWNER AND MODE, verified on
  ## every daemon start.
  ##
  ## Its EXISTENCE was already checked, in `resolveHostIdentity`, and
  ## existence alone is the same half-check the scope enforcement closed for the rendezvous
  ## and left open here: a `/var/db/runquota` owned by the wrong uid is
  ## accepted for as long as the daemon can still write in it. Exploiting
  ## that needs root, since `/var/db` is root-owned `0755` -- but the
  ## realistic failure needs nobody at all. An operator runs `sudo mkdir
  ## -p` and forgets the `chown`, or leaves the directory `0777`, and then
  ## any local user can replace `host-id` and thereby fork this machine's
  ## history into two or merge it with another machine's. Both are
  ## invisible at the point of use, which is why they are refused rather
  ## than logged.
  ##
  ## HERE RATHER THAN IN `identity.nim`: `runquota_daemon` already imports
  ## both libraries, so this needs no new library edge and no new export,
  ## and "verified on every daemon start" is a statement about the daemon.
  ##
  ## The required mode is `0755` for the DEFAULT host-wide directory --
  ## what `nix/host-state.nix`, the NixOS module and the by-hand runbook
  ## all write -- and, for a directory an operator named explicitly with
  ## `--host-identity-file`, only the invariant: owned by this daemon and
  ## never group- or other-writable. The exact mode of a path an operator
  ## chose is their decision; who can replace what lives in it is not.
  when defined(posix):
    let identityPath =
      if config.hostIdentityFilePath.len > 0: config.hostIdentityFilePath
      else: defaultHostIdentityFile()
    let directory = identityPath.parentDir
    if directory.len == 0:
      return ""
    let trust = inspectPath(directory, wantDirectory = true,
      requiredMode =
      (if directory == hostWideStateDir: hostStateDirectoryMode else: -1),
      expectedOwnerUid = int64(getuid()),
      label = "host state directory")
    # `trustMissing` is NOT refused here: `resolveHostIdentity` already
    # reports an unprovisioned host, with the command that provisions it,
    # and two reports for one condition would be one report too many.
    if trust.reason in {trustOk, trustMissing}: "" else: trust.message
  elif defined(windows):
    # THE SAME INVARIANT, ON A DACL. Windows has no mode to read; what the
    # kernel checks is the directory's owner and its ACL, so that is what
    # is verified (`inspectDirectoryAcl`; the rule is written down in
    # `docs/database.md` beside the POSIX table). This arm used to return
    # "" -- trusted, without looking -- on a platform where the documented
    # `mkdir C:\ProgramData\runquota` produces exactly the directory the
    # rule exists to refuse: `C:\ProgramData` hands every child
    # `BUILTIN\Users:(CI)(WD,AD,WEA,WA)`, so any local user could plant
    # `host-id` there first.
    #
    # The owner expected is the account this process runs as -- SYSTEM
    # under the shipped service -- read from its own token, as the POSIX
    # arm reads `getuid()`.
    let identityPath =
      if config.hostIdentityFilePath.len > 0: config.hostIdentityFilePath
      else: defaultHostIdentityFile()
    let directory = identityPath.parentDir
    if directory.len == 0:
      return ""
    let trust = inspectDirectoryAcl(directory, processUserSid(),
      label = "host state directory")
    case trust.reason
    of trustOk, trustMissing:
      ""
    of trustBadAcl:
      # The repair is one line, and it is the one the install step should
      # have run, so the refusal carries it -- with this daemon's own
      # account filled in, as the provisioning refusal does.
      trust.message & " -- tighten it with: " &
        restrictHostStateDirCommand(directory)
    else:
      trust.message
  else:
    ""

proc estimateTableKey(scope, commandStatsId: string): string =
  scope & "\0" & commandStatsId

proc sessionScope(session: SessionRow): string =
  "session:" & session.name

proc addOwner(owners: var seq[int64]; owner: Option[int64]) =
  ## Adds ``owner`` to an ascending, distinct list; nothing for a peer the
  ## transport could not identify.
  if owner.isNone:
    return
  let at = owners.lowerBound(owner.get)
  if at < owners.len and owners[at] == owner.get:
    return
  owners.insert(owner.get, at)

proc effectiveObservationDbPath*(config: DaemonConfig): string =
  ## Where this daemon's observation store lives, given its configuration.
  ##
  ## CAPTURE IS ON WITHOUT A SWITCH. It is the ``capture`` measurement,
  ## on by default (``runquota_core/measurement``); ``--measurement
  ## capture=off`` turns it off. An empty path is what every downstream
  ## component reads as "capture off".
  ##
  ## Four states, and the order matters:
  ##
  ## 1. ``writeStatsDisabled`` — the operator said no. It wins over
  ##    everything else, so ``--observation-db X --no-write-stats`` is off
  ##    rather than ambiguous.
  ## 2. ``captureOn`` false — capture was turned off. Naming a store
  ##    file does not turn it back on: the measurement has one switch.
  ## 3. an explicit ``observationDbPath`` — the operator named a file.
  ## 4. otherwise the host default, beside the host identity file.
  if config.writeStatsDisabled or not config.captureOn:
    return ""
  if config.observationDbPath.len > 0:
    return config.observationDbPath
  observationDbBeside(config.hostIdentityFilePath)

proc statsTablePath*(config: DaemonConfig): string =
  ## Where this daemon publishes its aggregate table, or "" for not at all.
  ##
  ## ``RUNQUOTA_STATS_TABLE=off`` turns the fast path off entirely, and that
  ## switch is not only a test affordance: "can be dropped, resized, or
  ## skipped in a degraded mode without any correctness argument at all" is
  ## the property the table is supposed to have, and an option nobody can
  ## exercise is a claim rather than a property.
  if getEnv("RUNQUOTA_STATS_TABLE") == "off":
    return ""
  let overridePath = getEnv("RUNQUOTA_STATS_TABLE_PATH")
  if overridePath.len > 0:
    return overridePath
  defaultStatsTablePath(config.endpoint)

proc startStatsPublisher*(daemon: var RunQuotaDaemon) =
  ## Called AFTER the rendezvous directory exists, because the table lives
  ## in it. Failure is not an error: the socket answers everything the table
  ## can, so a daemon that cannot publish serves exactly as before, one
  ## round trip slower on the admission read.
  ##
  ## ``segmentHostWide``, and it is the one segment that is: the table is
  ## written only by `runquotad`, so a page no client can write cannot be
  ## used by one user to perturb another. ``requiredSegmentMode`` is asked
  ## rather than ``0640`` written out, so a blanket per-segment ``0600``
  ## cannot silently make the host-wide table unreadable by every user but
  ## one.
  let path = statsTablePath(daemon.config)
  if path.len == 0:
    return
  daemon.statsPublisher = createStatsPublisher(path, DefaultStatsSlotCount,
    requiredSegmentMode(segmentHostWide))

type
  CaptureSetup* = object
    ## Everything opening the observation store decides, gathered WITHOUT
    ## the daemon lock so that it can be computed while the daemon serves,
    ## and handed over in one step by ``installCapture``.
    store*: ObservationStore
    hostId*: string
    hardwareId*: string
      ## The daemon's hardware identity (its content address), stamped on
      ## every row it writes; empty when detection established none.
    identityReport*: string
    users*: seq[UserRow]
    usersRead*: bool
      ## The owner table was read. False with ``capture`` on means the read
      ## FAILED, which is not the same as a table with no rows: the owner
      ## ledger then starts unread (``OwnerLedger.unread``).
    usersFailure*: ReadFailure

const OwnerReadPauseEnvVar* = "RUNQUOTA_TEST_OWNER_READ_PAUSE"
  ## TEST ONLY. Names a file `P`. ``ownerReadPausePoint`` then creates
  ## `P.reached` and waits until `P` exists, so a test can change the store
  ## between the open-time check and the first read of the owner table, the
  ## one window in which that read can fail while the store opened. Unset,
  ## the pause point does nothing. The wait is bounded (60 s): a test that
  ## never releases it gets a daemon that goes on by itself.

const OwnerReadRetryEnvVar* = "RUNQUOTA_TEST_OWNER_READ_RETRY_MS"
  ## TEST ONLY. The least time between two reads of an owner table that
  ## failed, in milliseconds, in place of ``DefaultOwnerReadRetryMillis``,
  ## so a test of the spacing does not take 30 s a round.

const RoutePauseEnvVar* = "RUNQUOTA_TEST_ROUTE_PAUSE"
  ## TEST KNOB, gated like ``OwnerReadPauseEnvVar``: holds the first
  ## extension declaration that passes the frame loop's gate BETWEEN the gate
  ## and its route, so a test can make a refusal fall in that window
  ## (``routeRefusal``). Writes ``<path>.reached``, waits for ``<path>`` at
  ## most 60 s, then continues on its own.

var routePauseUsed: Atomic[bool]

proc routePausePoint() =
  let path = getEnv(RoutePauseEnvVar)
  if path.len == 0 or routePauseUsed.exchange(true):
    return
  stderr.writeLine("runquotad: test knob " & RoutePauseEnvVar & " is set: " &
    "pausing one declaration between the gate and its route")
  writeFile(path & ".reached", "")
  var waited = 0
  while not fileExists(path) and waited < 60_000:
    sleep(20)
    waited += 20

proc ownerReadPausePoint() =
  ## See ``OwnerReadPauseEnvVar``.
  let gate = getEnv(OwnerReadPauseEnvVar)
  if gate.len == 0:
    return
  stderr.writeLine("runquotad: test knob " & OwnerReadPauseEnvVar &
    " is set: pausing before the first read of the owner table")
  writeFile(gate & ".reached", $getCurrentProcessId() & "\n")
  var waited = 0
  while not fileExists(gate) and waited < 60_000:
    sleep(20)
    waited += 20

var ownerLedgerUnread: Atomic[bool]
  ## Mirrors ``owners.unread`` so that a connection worker can see, without
  ## the daemon lock, whether a retry of the owner-table read may be due.
var ownerPrincipalsRefused: Atomic[bool]
  ## Set once a read after an unread spell refused a principal
  ## (``owners.refusedPrincipals``): from then on every frame asks
  ## ``collidedPrincipalRefusal`` before any route does any work. Until then
  ## nothing can be refused, and no frame pays for the lock.

proc ownerReadRetryMillis*(): int64 =
  ## See ``OwnerReadRetryEnvVar``.
  let knob = getEnv(OwnerReadRetryEnvVar)
  if knob.len > 0:
    try:
      let millis = parseBiggestInt(knob)
      if millis > 0:
        return millis
    except ValueError:
      discard
  DefaultOwnerReadRetryMillis

proc openCapture*(config: DaemonConfig; createParent: bool;
                  bootId: string): CaptureSetup =
  ## Opens the observation store -- including its open-time
  ## ``pragma quick_check``, which reads the WHOLE file -- resolves the host
  ## identity and hardware profile, and starts the writer, sampler and
  ## sweeper threads that write into it. Touches no daemon state, so it can
  ## run on any thread; ``config`` must be the daemon's effective config
  ## (``observationDbPath`` already resolved).
  ##
  ## NOTHING IS WRITTEN INTO THE STORE BEFORE ITS CHECK HAS PASSED: every
  ## writer is started below, and only on the ``captureEnabled`` arm.
  result = CaptureSetup(store: nil, hostId: "", hardwareId: "",
    identityReport: "", users: @[])
  # Degrade, never fail: a store that will not open is reported and then ignored. The
  # daemon keeps serving leases; only capture is lost.
  #
  # An explicitly named store may have its directory made for it; the
  # DEFAULT one lives in the provisioned host-state directory, which the
  # daemon must never create (see `openObservationStore`).
  # THE FILES ARE THE DAEMON'S ALONE (`store_files`): the store is created
  # with mode 0600 before SQLite opens it, and the store, `-wal` and `-shm`
  # are narrowed to it once open. A file that cannot be narrowed turns
  # capture off, so no row is written where another user can read it.
  #
  # NARROWED BEFORE IT OPENS as well as after: a store that then fails to
  # open (corrupt, newer than this build, no SQLite library) still holds
  # every row it ever recorded, and must not stay readable by others.
  var exposed = ""
  let dbPath = config.observationDbPath
  if dbPath.len > 0:
    let parent = dbPath.parentDir
    if parent.len > 0 and not dirExists(parent):
      let grandparent = parent.parentDir
      # Allowed to create the store's own directory in two cases: an
      # explicitly named store (createParent), or -- the default path,
      # now its own subdirectory below the host-wide state directory
      # (`identity.observationDbDirName`) -- when that ALREADY-PROVISIONED
      # directory exists. The host-wide directory itself is still never
      # created by this code (see `openObservationStore`): only a
      # directory one level below something already there is.
      if createParent or (grandparent.len > 0 and dirExists(grandparent)):
        # Made here, so the store file below is created with its mode
        # rather than by SQLite with the umask's. On Windows, BORN with
        # an inheritable owner-and-LocalSystem-only DACL
        # (narrowStoreDirectory), so whatever SQLite creates under it
        # later -- the store file and, eventually, -wal/-shm -- is
        # narrow from its own first instant, never the directory's
        # wider ambient default. NEVER for an ALREADY-EXISTING
        # directory: that may be the host-wide state directory
        # `hostStateDirectoryRefusal` below verifies and refuses rather
        # than silently repairs, and narrowing it here first would
        # erase the evidence that check exists to act on -- which is
        # exactly why this directory, one level below it, is what gets
        # created fresh instead of the host-wide one itself.
        when defined(windows):
          let madeNarrow = narrowStoreDirectory(parent)
          if madeNarrow.len > 0:
            exposed = madeNarrow
        else:
          try: createDir(parent)
          except OSError: discard
    if exposed.len == 0 and not createParent and dirExists(parent):
      # AN ALREADY-PROVISIONED HOST'S STORE MAY STILL BE AT THE OLD,
      # PRE-SUBDIRECTORY LOCATION -- directly beside the identity file,
      # where every version before this one put it. Checked on every
      # default-path start, not only the one that just created the
      # subdirectory above: the legacy file can arrive (an operator's
      # own copy, or a daemon that predates this fix) after the
      # subdirectory already exists. Never for an explicitly named
      # store: an operator who passed --observation-db chose that exact
      # file, which nothing here moves.
      let legacyPath = parent.parentDir / extractFilename(dbPath)
      let migrated = migrateLegacyObservationDb(legacyPath, dbPath)
      if migrated.len > 0:
        exposed = migrated
    when defined(posix):
      # A STORE ANOTHER ACCOUNT LEFT is renamed aside before the fresh one
      # is created, rather than refused below (`setAsideStoreNotOwnedBy`).
      if exposed.len == 0 and dbPath.len > 0:
        let aside = setAsideStoreNotOwnedBy(dbPath, int(getuid()))
        if aside.refusal.len > 0:
          exposed = aside.refusal
        elif aside.report.len > 0:
          stderr.writeLine("runquotad: observation store: " & aside.report)
    if exposed.len == 0 and (parent.len == 0 or dirExists(parent)):
      let created = createStoreFile(dbPath)
      if created.len > 0:
        exposed = created
      if exposed.len == 0:
        exposed = narrowStoreFiles(dbPath)
  result.store = openObservationStore(dbPath, createParent = createParent)
  if exposed.len == 0 and dbPath.len > 0:
    exposed = narrowStoreFiles(dbPath)
  if exposed.len > 0 and result.store.captureEnabled:
    result.store.degradeCapture(
      "runquota observation store: " & exposed & "; capture disabled")
  elif exposed.len > 0:
    stderr.writeLine("runquotad: observation store: " & exposed)
  if result.store.captureEnabled:
    # Identity first, and from the machine rather than from the database:
    # `host_id` is not derived from the hostname, the address, or anything
    # else that two machines can share, because statistics are only
    # meaningful qualified by the host they were measured on.
    #
    # The directory is verified BEFORE the identity is read out of it. An
    # id minted into, or read from, a directory somebody else can write is
    # an id somebody else chose.
    let stateRefusal = hostStateDirectoryRefusal(config)
    let identity =
      if stateRefusal.len > 0:
        HostIdentity(hostId: "", persisted: false, report: stateRefusal,
          path:
            if config.hostIdentityFilePath.len > 0:
              config.hostIdentityFilePath
            else:
              defaultHostIdentityFile())
      else:
        resolveHostIdentity(config.hostIdentityFilePath)
    result.hostId = identity.hostId
    if not identity.persisted:
      # AN IDENTITY THAT CANNOT BE PERSISTED IS A REFUSAL. The daemon
      # says which path and why, and records nothing; `resolveHostIdentity`
      # has already declined to invent an id, so `observationHostId` is
      # empty and `observationCaptureEnabled` is false for the process's
      # whole life.
      #
      # CAPTURE OFF RATHER THAN REFUSING TO START, and the reason is what
      # RunQuota is FOR. Admission is the mission: a daemon that cannot
      # record history can still keep a machine from thrashing itself to
      # death, and refusing to admit anything because a statistics
      # directory is missing would let an advisory subsystem take out the
      # host's whole build capacity. It is also the response the
      # degrade-never-fail rule already
      # gives to the neighbouring failure -- a store that will not open
      # degrades to no capture and the daemon carries on -- and two
      # different answers to two indistinguishable operator-visible
      # failures would be the surprising design, not this one.
      result.identityReport =
        "runquota observation store " & result.store.path &
          ": capture disabled, no host identity; " & identity.report
    elif result.store.ensureHostRow(identity.hostId,
        bootId):
      # The disk that matters to a build's duration is the one the work
      # happens on, and the store lives beside it.
      #
      # DETECTION HAPPENS HERE AND NOWHERE ELSE. The host-identity work
      # left "the profile is detected once at startup and never again" for
      # the ambient load sampler to revisit, and the sampler's answer is
      # that it stays that way ON PURPOSE.
      # Re-detecting on the sampler's cadence would buy almost nothing --
      # adding RAM, swapping a disk, or upgrading the kernel all restart
      # the machine and therefore this daemon -- and it would cost a
      # `diskutil` process spawn per tick plus a standing invitation to
      # the one residual the host-identity work recorded: `swap_bytes` is quantized, not
      # stable, so a macOS host whose dynamic pager crosses a GiB boundary
      # forks its hardware profile, and periodic re-detection is precisely
      # what would make that happen repeatedly. What this leaves uncovered
      # is a daemon that outlives a hardware change without a restart --
      # a live-migrated guest, in practice.
      let hardware = detectHardwareProfile(
        result.store.path.parentDir,
        localCpuShareGroup(config))
      result.hardwareId =
        result.store.ensureHostHardware(identity.hostId, hardware)
      startObservationWriter(result.store.path,
        config.observationQueueCapacity)
      ownerReadPausePoint()
      let usersRead = result.store.readUsersChecked()
      result.users = usersRead.rows
      result.usersRead = usersRead.ok
      result.usersFailure = usersRead.failure
      if not usersRead.ok:
        # The database's own text, which can name the file, goes to the log
        # only; status shows the kind.
        stderr.writeLine("runquotad: observation store: the owner table " &
          "could not be read (" & $usersRead.failure & "): " & usersRead.error &
          "; no row that names an owner is recorded until a read works")
      # Ambient load sampling. Host-wide totals only: the
      # daemon is a lease authority and does not inspect client process
      # trees, so `self_*` comes from what clients report about themselves
      # and `foreign_*` is the residual.
      var ambientReport = "ambient sampling off"
      if config.ambientSampleIntervalMillis > 0:
        startAmbientSampler(result.store.path, identity.hostId,
          result.hardwareId, config.ambientSampleIntervalMillis)
        if ambientSamplerActive():
          ambientReport = "ambient sampling every " &
            $config.ambientSampleIntervalMillis &
            "ms while a lease is live"
      # RETENTION IS SCHEDULED HERE, AND THIS IS THE WHOLE OF WHAT RETENTION
      # WAS MISSING. The bounds, the cascade and the crash-safe prune all
      # existed and NOTHING CALLED THEM, so a daemon that ran for a year
      # kept a year of rows, which is a promise nobody meant to make.
      #
      # AFTER the writer and the sampler, and deliberately: the sweeper's
      # idle gate reads the live-lease count `setAmbientLiveLeaseCount`
      # publishes, and starting it before the components that produce the
      # rows it bounds would put the one thread that deletes ahead of
      # every thread that writes.
      var retentionReport = "retention off"
      if config.retentionSweepIntervalMillis > 0:
        startRetentionSweeper(result.store.path, identity.hostId,
          config.retentionPolicy,
          config.retentionSweepIntervalMillis,
          config.retentionMaxDeferredSweeps)
        if retentionSweeperActive():
          retentionReport = "retention every " &
            $config.retentionSweepIntervalMillis & "ms when idle (" &
            describe(config.retentionPolicy) & ")"
      # WINDOWS ONLY (`store_files`'s own doc comment): `-wal`/`-shm` take
      # the directory's inherited DACL, not the narrowed one
      # `narrowStoreFiles` already applied above, whenever SQLite creates
      # them -- which includes the FIRST write after this daemon started,
      # not only a later recreation. The startup narrow calls run before
      # either file exists, so they never catch this on their own. A FIXED
      # SHORT interval, independent of retention's own (which defaults to
      # an hour -- long enough to leave every fresh store exposed from its
      # first write until retention's first pass): this is three small
      # files' DACLs, cheap enough to check every second for as long as
      # capture stays on.
      when defined(windows):
        const storeFileNarrowIntervalMillis = 1_000
        startStoreFileNarrower(dbPath, storeFileNarrowIntervalMillis,
          result.store)
      result.identityReport =
        "runquota observation store " & result.store.path &
          ": host " & identity.hostId & "; hardware profile " &
          (if result.hardwareId.len > 0: result.hardwareId
            else: "unavailable") & "; " & ambientReport & "; " &
          retentionReport & "; " & identity.report
    else:
      result.hostId = ""
      result.identityReport =
        "runquota observation store " & result.store.path &
          ": the host row could not be written; executions are not recorded"
  elif config.writeStatsDisabled:
    # NAMED AS A DECISION, not as an accident. Capture being off because
    # the operator asked and capture being off because the store would not
    # open are the same state to every consumer and completely different
    # facts to the person reading the log, so the two must not print the
    # same line. `openObservationStore("")` says "no path configured",
    # which is true and useless here.
    result.store.report =
      "runquota observation store: capture disabled by --no-write-stats; " &
        "no observations are recorded and no store file is opened"
    result.identityReport =
      "runquota observation store: host identity and hardware profile not " &
        "recorded; capture disabled by --no-write-stats"
  elif not config.captureOn:
    # TURNED OFF, said as such: a reader of the log must be able to tell
    # "the operator turned it off" from "the store would not open", and
    # must be told the switch.
    result.store.report =
      "runquota observation store: capture off (--measurement capture=off; " &
        "it is on by default); no observations are recorded and no store " &
        "file is opened"
    result.identityReport =
      "runquota observation store: host identity and hardware profile not " &
        "recorded; capture off"
  else:
    result.identityReport =
      "runquota observation store " & config.observationDbPath &
        ": host identity and hardware profile not recorded; capture disabled"

proc noteDeclarationsHeld(daemon: var RunQuotaDaemon; uid: uint64;
    delta: int) =
  ## Moves `uid`'s count of held growth declarations by `delta`, dropping
  ## the entry at zero so the table holds only uids that hold one.
  let held = daemon.declarationsByUid.getOrDefault(uid) + delta
  if held > 0:
    daemon.declarationsByUid[uid] = held
  else:
    daemon.declarationsByUid.del(uid)

proc recordOwedOwner(daemon: var RunQuotaDaemon; ownerId: int64)

proc openObservationRun(daemon: var RunQuotaDaemon; session: SessionRow)
  ## Defined with the rest of the run bookkeeping, below.

proc monoMillis(): int64
  ## Defined with the clocks below; declared here for ``installCapture``.

proc refreshMemoryPressure(daemon: var RunQuotaDaemon; now: int64)
  ## Defined beside the other pressure reads; declared here for
  ## ``initDaemon``, which takes the first reading.

proc installCapture*(daemon: var RunQuotaDaemon; setup: sink CaptureSetup) =
  ## Hands the result of ``openCapture`` to the daemon. The caller holds
  ## whatever lock guards ``daemon``. From here on
  ## ``observationCaptureEnabled`` answers with the store's real verdict;
  ## before it, the store is ``ssVerifying`` and nothing is captured.
  daemon.observationStore = setup.store
  daemon.observationHostId = setup.hostId
  daemon.observationHardwareId = setup.hardwareId
  daemon.observationIdentityReport = setup.identityReport
  # The owner ledger learns what earlier daemons recorded. A Hello answered
  # while the store was still being verified was judged against only the
  # owners seen by THIS daemon; see `docs/database.md`, "When the endpoint
  # appears".
  #
  # A READ THAT FAILED IS NOT AN EMPTY TABLE. Seeding from it would let any
  # principal take any id; the ledger starts unread instead and is
  # recovered by a later read (`retryOwnerRead`).
  if setup.store.captureEnabled and not setup.usersRead:
    daemon.owners.markUnread(setup.usersFailure, monoMillis())
    ownerLedgerUnread.store(true)
  else:
    daemon.owners.seed(setup.users)
  # AND EVERY OWNER IT SAW BEFORE THEN IS STILL OWED ITS ROW. A Hello
  # answered while the store was being verified remembered its principal
  # but could write nothing; that connection may now register sessions and
  # finish leases without ever saying Hello again.
  for ownerId in daemon.owners.unrecorded():
    daemon.recordOwedOwner(ownerId)
  # AND EVERY SESSION REGISTERED BEFORE THEN IS STILL OWED ITS RUN. A
  # session registered while the store was being verified got none
  # (`openObservationRun` returns while capture is off), and without one
  # every finish it makes from now on would have no run to name. Opened in
  # registration order, each dated from its registration, not from now.
  var waiting: seq[uint64] = @[]
  for id in daemon.sessions.keys:
    if not daemon.observationRunIds.hasKey(id):
      waiting.add(id)
  waiting.sort()
  for id in waiting:
    daemon.openObservationRun(daemon.sessions[id])
  # THE SAMPLER STARTED FROM ZERO LIVE LEASES (`startAmbientSampler`), but
  # `serve` grants leases while the store opens, so leases may already be
  # live. Republish the count here, under the same lock as every grant and
  # release, or a lease granted before the hand-over is never covered: no
  # ambient sample over its run, its finish unjudged, and its key learns no
  # uncontended duration (`t_lease_live_before_capture_is_sampled`).
  setAmbientLiveLeaseCount(int(daemon.activeLeaseCount))

when defined(runquotaTestKnobs):
  const RunExtensionRowCapsTestVar = "RUNQUOTA_TEST_RUN_EXTENSION_ROW_CAPS"
    ## Test-only, and compiled only into a test build (`-d:runquotaTestKnobs`,
    ## which `scripts/run_tests.sh` asks `scripts/build_apps.sh` for):
    ## `PER_RUN,PER_RUN_PER_EXTENSION`, caps on a run's run-keyed rows the
    ## daemon takes instead of `MaxRunExtensionRowsPerRun` and
    ## `MaxRunExtensionRowsPerRunExtension` when they are lower, so a test
    ## can reach them without writing a million rows. Said on stderr when
    ## applied; a shipped binary ignores it.

  proc applyRunExtensionRowCapsTestKnob(daemon: var RunQuotaDaemon) =
    let text = getEnv(RunExtensionRowCapsTestVar).strip()
    if text.len == 0:
      return
    try:
      let parts = text.split(',')
      if parts.len != 2:
        raise newException(ValueError, "not two caps")
      let perRun = parseInt(parts[0].strip())
      let perExtension = parseInt(parts[1].strip())
      if perRun < 1 or perExtension < 1:
        raise newException(ValueError, "out of range")
      daemon.runExtensionRowCapPerRun =
        min(perRun, MaxRunExtensionRowsPerRun)
      daemon.runExtensionRowCapPerExtension =
        min(perExtension, MaxRunExtensionRowsPerRunExtension)
      stderr.writeLine("runquotad: test knob " & RunExtensionRowCapsTestVar &
        "=" & text & " applied")
    except ValueError:
      stderr.writeLine("runquotad: test knob " & RunExtensionRowCapsTestVar &
        "=" & text & " ignored: not two positive row counts")

proc initDaemon*(config: DaemonConfig; deferCapture = false): RunQuotaDaemon =
  ## ``deferCapture`` leaves the observation store UNOPENED (``ssVerifying``,
  ## capture off) for the caller to open with ``openCapture`` and hand over
  ## with ``installCapture``. ``serve`` does exactly that, on a thread of
  ## its own, so that the store's open-time integrity check -- seconds to
  ## minutes on a large host store -- is not on the path to the endpoint.
  ## The default opens it here, synchronously, as it always has.
  var effectiveConfig = config
  effectiveConfig.normalizeTopology()
  # Resolved ONCE, here, and written back into the config the daemon keeps.
  # Every later reader — the store, the writer thread, the sampler, the
  # startup report — then sees one path rather than re-deriving it, which
  # is what stops "the default" from meaning two different files in two
  # places.
  effectiveConfig.observationDbPath = effectiveObservationDbPath(config)
  result = RunQuotaDaemon(
    config: effectiveConfig,
    ioPressureReader: initIoPressureReader(effectiveConfig.ioPressureFile),
    hostLoadReader: initHostLoadReader(effectiveConfig.loadFile),
    state: dsStarting,
    namespaces: currentNamespaces(),
    nextSessionId: 1'u64,
    nextLeaseId: 1'u64,
    nextQueueOrder: 1'u64,
    totalGranted: 0'u64,
    totalFinished: 0'u64,
    sessions: initTable[uint64, SessionRow](),
    leases: initTable[uint64, LeaseRow](),
    estimates: initTable[string, LearnedEstimateRow](),
    cpuEstimates: initTable[string, CpuShapeEstimate](),
    estimateStore: startEstimateStore(effectiveConfig.estimateDbPath,
        effectiveConfig.estimateQueueCapacity),
    activeLeaseCount: 0'u32,
    activeBenchmarkCount: 0'u32,
    machineUsage: initTable[string, MachineUsage](),
    cpuShareGroupUsage: initTable[string, uint32](),
    namedPoolUsage: initTable[string, uint32](),
    ownerPoolUsage: initTable[string, uint32](),
    pressureFileCache: PressureFileCache(
      path: "", mtimeUnix: 0, sizeBytes: 0, raw: ""
    ),
    # Not opened here: see `openCapture`, and `serve` for why the open is
    # not on the path to the endpoint.
    observationStore: pendingObservationStore(
      effectiveConfig.observationDbPath),
    owners: initOwnerLedger(),
    observationHostId: "",
    observationHardwareId: "",
    observationIdentityReport: "",
    observationBootId: opaqueId("boot-"),
    observationRunIds: initTable[uint64, string](),
    observationRunsOwed: initTable[string, string](),
    observationRunsHeld: initTable[string, Option[OwnerPrincipal]](),
    observationRunOwners: initTable[string, Option[int64]](),
    observationRunLosses: initTable[uint64, int64](),
    observationRunExtensionRowTally:
      initTable[uint64, RunExtensionRowTally](),
    runExtensionRowCapPerRun: MaxRunExtensionRowsPerRun,
    runExtensionRowCapPerExtension: MaxRunExtensionRowsPerRunExtension,
    observationLostLeases: initHashSet[uint64](),
    observationsAccepted: 0'u64,
    observationsRejected: 0'u64,
    deferredBatchesAccepted: 0'u64,
    deferredBatchesRefused: 0'u64,
    deferredExecutionsRecorded: 0'u64,
    selfReportsReaped: 0'u64,
    lostLeasesReaped: 0'u64,
    # THIS RUN'S IDENTIFIER, taken once (§ Running Leases Across A Daemon
    # Restart). The lease file stays off until `serve` has bound the
    # endpoint: an in-process daemon records nothing.
    runId: newRunId(),
    leaseFile: LeaseFile(state: lfsOff)
  )
  when defined(runquotaTestKnobs):
    result.applyRunExtensionRowCapsTestKnob()
  # THE HOST MEMORY THE FIT RULE READS: the procfs root (a test's only in
  # a private-scope daemon), and the total, read once.
  block:
    # `RUNQUOTA_PROC_ROOT` only with `RUNQUOTA_ENDPOINT_SCOPE=private`
    # (`host_memory.memoryProcRoot`): a positive signal, the same one the
    # memory budget's `hostPhysicalMemoryBytes` takes. The total is
    # `MemTotal` alone (no arcstats read at start); every pass's sample
    # replaces it.
    result.memoryProcRoot =
      if effectiveConfig.procRoot.len > 0: effectiveConfig.procRoot
      else: "/proc"
    result.memoryCgroupFs = memoryCgroupFsFromEnvironment()
    result.hostMemoryTotalBytes = hostPhysicalMemoryBytes(result.memoryProcRoot)
  # THE MEMORY PRESSURE SIGNAL, read once at start when it is measured, so
  # a host without it is told so (once) before the first request, and
  # `status` has a reading to show.
  result.refreshMemoryPressure(monoMillis())
  for row in loadLearnedEstimates(effectiveConfig.estimateDbPath):
    # A cleared declaration is no declaration: a reset deletes its row, and
    # one written as zeros by an earlier build is not loaded, so it neither
    # counts against `MaxDeclarations` nor costs a lookup.
    if row.scope == DeclarationScope and row.declaredCapBytes == 0'u64:
      continue
    var loaded = row
    # The width runs as `noteWidth` keeps them, whatever the file holds.
    loaded.widthHistory.boundHistory()
    result.estimates[estimateTableKey(row.scope, row.commandStatsId)] = loaded
    if row.scope == DeclarationScope:
      inc result.declarationCount
      result.noteDeclarationsHeld(row.declaredByUid, 1)
    else:
      result.estimateScopes.incl(row.scope)
  if not deferCapture:
    result.installCapture(openCapture(effectiveConfig,
      createParent = config.observationDbPath.len > 0,
      bootId = result.observationBootId))
    # The ship journal follows the store, as on the deferred path
    # (`captureOpenerMain`). Nothing else holds this daemon yet, so it is
    # applied here directly.
    if result.observationStore.captureEnabled and
        result.observationHostId.len > 0:
      let on = result.config.fleetShipOn and result.config.fleetConfigured
      discard result.observationStore.setJournalHost(
        if on: result.observationHostId else: "") and
        (not on or result.observationStore.ensureExtensionJournalTriggers())

proc countLeases(daemon: RunQuotaDaemon; state: LeaseLifecycleState): uint32 =
  for lease in daemon.leases.values:
    if lease.state == state:
      inc result

proc isResourceActive(state: LeaseLifecycleState): bool =
  state in {leaseStateGranted, leaseStateStarting, leaseStateRunning, leaseStateSupervisorLost}

proc countActiveLeases(daemon: RunQuotaDaemon): uint32 =
  daemon.activeLeaseCount

proc status*(daemon: RunQuotaDaemon): DaemonStatusMessage =
  DaemonStatusMessage(
    activeSessions: uint32(daemon.sessions.len),
    activeLeases: daemon.countActiveLeases(),
    queuedLeases: daemon.countLeases(leaseStateQueued),
    supervisorLostLeases: daemon.countLeases(leaseStateSupervisorLost),
    finishedLeases: daemon.countLeases(leaseStateFinished),
    totalGranted: daemon.totalGranted,
    totalFinished: daemon.totalFinished
  )

const DefaultAnswerTimeoutMillis = 60_000
  ## How long a client may leave an answer unread before its connection is
  ## closed. An answer is written whole into the socket's buffer unless the
  ## client is that far behind, so only one that stopped reading gets here.

proc answerTimeoutFromEnvironment(): int =
  ## `RUNQUOTA_ANSWER_TIMEOUT_MS`, else the default; a value that is not a
  ## positive number of milliseconds is not used.
  try:
    let value = parseInt(getEnv("RUNQUOTA_ANSWER_TIMEOUT_MS"))
    if value > 0: return value
  except ValueError:
    discard
  DefaultAnswerTimeoutMillis

let answerTimeoutMillis = answerTimeoutFromEnvironment()
  ## Read once, at start.

proc sendAnswer(connection: var LocalConnection; frame: string) =
  ## Write an answer, or keep it while the connection collects
  ## (`answerCollected`). Raises when the client did not take it in time:
  ## the connection is then closed, and its sessions end as those of any
  ## client that went away.
  if connection.collecting:
    connection.collected.add(frame)
  else:
    connection.sendFrame(frame, timeoutMs = answerTimeoutMillis)

proc writeCollected(connection: var LocalConnection) =
  ## Write what was collected under the daemon's lock, in that order. Call it
  ## with the lock RELEASED: a client that reads slowly then delays only its
  ## own next request. What it can make the daemon keep is the answers to ONE
  ## request, since the next is not read before these are written.
  connection.collecting = false
  var frames: seq[string]
  swap(frames, connection.collected)
  for frame in frames:
    connection.sendAnswer(frame)

proc sendError(connection: var LocalConnection; requestId: uint64;
    diagnostic: Diagnostic) =
  let payload = encodeProtocolError(ProtocolErrorMessage(
      diagnostic: diagnostic))
  connection.sendAnswer(encodeFrame(rqError, FrameFlagResponse or
      FrameFlagError, requestId, payload))

proc sendResponse(connection: var LocalConnection; kind: RqspMessageKind;
                  requestId: uint64; payload: string) =
  ## AN ANSWER LARGER THAN A FRAME IS REFUSED HERE, NOT SENT. The client
  ## would refuse the frame unread and could only say that the connection
  ## ended; this way it learns why, and the connection stays usable.
  if payload.len > int(DefaultMaxFrameBytes):
    connection.sendError(requestId, diagnostic(diagProtocol,
      "the answer is " & $payload.len & " bytes and one frame carries at " &
      "most " & $DefaultMaxFrameBytes,
      "ask for less, or use a newer runquota client, which reads large " &
      "inspection answers in parts"))
    return
  connection.sendAnswer(encodeFrame(kind, FrameFlagResponse, requestId, payload))

proc receiveFrameOrDiagnostic(connection: var LocalConnection;
    frame: var RqspFrame; afterHello = true): bool =
  ## The next frame of a kind this daemon knows, or false when the
  ## connection must end.
  ##
  ## AFTER HELLO, A FRAME OF AN UNKNOWN KIND DOES NOT END THE CONNECTION
  ## (RQSP minor ``UnsupportedMessageMinor``). It is read whole and the next
  ## frame is read, so the other sessions and leases on the connection are
  ## untouched. A request -- the request flag set and a non-zero
  ## `request_id` -- is answered under its own id with `UnsupportedMessage`;
  ## any other frame is skipped without a reply, since nobody waits on one.
  ## Every earlier daemon failed to decode the header and returned false
  ## here, which closed the connection and every session on it. Tested by
  ## `tests/integration/t_unknown_message_kind_keeps_the_connection.nim`.
  ##
  ## BEFORE HELLO (``afterHello = false``) it still ends the connection,
  ## after answering the request with `UnsupportedMessage`: a peer that has
  ## not said Hello holds no session to protect, and must not be able to
  ## keep the daemon reading frames it will never serve.
  ##
  ## What always ends the connection is a frame this daemon cannot find the
  ## end of -- a header whose layout is invalid, or a payload longer than
  ## the flow-control limit -- and the end of input.
  while true:
    var frameDiagnostic = okDiagnostic()
    var kindKnown = false
    var kindRaw = 0'u16
    if not connection.receiveFrameOfAnyKind(frame, frameDiagnostic,
        kindKnown, kindRaw):
      if frameDiagnostic.code != diagOk and frame.header.requestId != 0'u64:
        connection.sendError(frame.header.requestId, frameDiagnostic)
      return false
    if kindKnown:
      return true
    if (frame.header.flags and FrameFlagRequest) != 0'u16 and
        frame.header.requestId != 0'u64:
      connection.sendError(frame.header.requestId, diagnostic(
        diagUnsupportedMessage, "unknown RQSP message kind",
        "msg_type=" & $kindRaw))
    if not afterHello:
      return false

proc ioSlots(resources: ResourceVector; cap: uint32): uint32 =
  case resources.ioClass
  of ioNormal:
    0'u32
  of ioHeavy:
    1'u32
  of ioExclusive:
    cap

proc priorityRank(priority: PriorityClass): int =
  case priority
  of priorityInteractive: 0
  of priorityNormal: 1
  of priorityBackground: 2

proc resolvedMachineId(resources: ResourceVector): string =
  if resources.machineId.len == 0:
    DefaultMachineId
  else:
    resources.machineId

proc machineFor(daemon: RunQuotaDaemon; machineId: string;
                machine: var MachineCapacity): bool =
  let id = if machineId.len == 0: DefaultMachineId else: machineId
  if not daemon.config.machines.hasKey(id):
    return false
  machine = daemon.config.machines[id]
  true

proc cpuShareGroupFor(daemon: RunQuotaDaemon;
    machine: MachineCapacity): CpuShareGroup =
  let groupId =
    if machine.cpuShareGroup.len == 0:
      machine.id
    else:
      machine.cpuShareGroup
  if daemon.config.cpuShareGroups.hasKey(groupId):
    daemon.config.cpuShareGroups[groupId]
  else:
    cpuShareGroup(groupId, machine.cpuSlots)

proc monoMillis(): int64 =
  ## Monotonic milliseconds: what queue waits are measured in. Never the wall
  ## clock, which an NTP step can move backwards under a waiting request.
  getMonoTime().ticks div 1_000_000

proc elapsedSince(start: int64): uint64 =
  let now = monoMillis()
  if now > start: uint64(now - start) else: 0'u64

proc monoMicros(): int64 =
  ## Monotonic microseconds, on the same clock as `monoMillis`: what the
  ## lease-wait counter and histogram are measured in.
  getMonoTime().ticks div 1_000

proc elapsedMicrosSince(start: int64): uint64 =
  let now = monoMicros()
  if now > start: uint64(now - start) else: 0'u64

proc ownerKeyOf(peer: PeerIdentity): string =
  ## The owner as admission keys it: the owner id from peer credentials, or
  ## `?` for a transport that reported none. Never the uid a client declared.
  let owner = ownerIdOf(peer)
  if owner.isSome: $owner.get else: "?"

proc poolOwnerId(key: string): Option[int64] =
  ## The owner id an ``ownerKeyOf`` key names; none for `?`, an owner the
  ## transport could not identify.
  try:
    some(int64(parseBiggestInt(key)))
  except ValueError:
    none(int64)

proc sessionGroupKey(peer: PeerIdentity; name: string): string =
  ## A group is the pair (owner, name). The owner key holds no `/`, so the
  ## first `/` separates the two whatever the name contains.
  ownerKeyOf(peer) & "/" & name

proc ownerPoolKey(owner, name: string): string =
  ## The (owner, pool) key of `ownerPoolUsage`. As in `sessionGroupKey`, the
  ## owner key holds no `/`, so the first `/` separates the two.
  owner & "/" & name

proc poolUsedBy(daemon: RunQuotaDaemon; owner, name: string): uint32 =
  ## The units held in `name` as `owner`'s cap counts them: every owner's
  ## for a host-wide pool, `owner`'s alone for a declared one.
  if daemon.config.isHostWidePool(name):
    daemon.namedPoolUsage.getOrDefault(name, 0'u32)
  else:
    daemon.ownerPoolUsage.getOrDefault(ownerPoolKey(owner, name), 0'u32)

proc groupFor(daemon: RunQuotaDaemon; key: string): SessionGroupRow =
  ## The group `key` names, or -- for a lease whose group has gone, or a
  ## session row built without one -- the attributes of an interactive group,
  ## which is what such work would have been placed in.
  if key.len > 0 and daemon.sessionGroups.hasKey(key):
    return daemon.sessionGroups[key]
  SessionGroupRow(key: key, name: InteractiveSessionGroup,
    priority: sessionPriorityNormal)

proc sessionClass(daemon: RunQuotaDaemon; id: SessionId): string =
  ## The class of the session's group, which its leases are admitted under.
  if daemon.sessions.hasKey(id.value):
    daemon.groupFor(daemon.sessions[id.value].groupKey).className
  else:
    ""

proc liveLeaseFigures(daemon: RunQuotaDaemon; now: int64): seq[LeaseFigure] =
  ## What the capacity figures need of every host lease that is queued or
  ## holds capacity. Sub-leases are left out: they hold part of their
  ## parent, which is counted already.
  for lease in daemon.leases.values:
    if lease.parentLeaseId != 0'u64:
      continue
    if lease.state == leaseStateQueued:
      result.add(LeaseFigure(groupKey: lease.groupKey, queued: true,
        waitedMillis: uint64(max(0'i64, now - lease.queuedAtMillis))))
    elif lease.state.isResourceActive:
      result.add(LeaseFigure(groupKey: lease.groupKey, queued: false,
        cpuMilli: uint64(lease.resources.cpu.value),
        memoryBytes: lease.resources.memory.value))

proc pruneCapacityGroups(daemon: var RunQuotaDaemon; now: int64) =
  ## Forget the session groups that have dropped out of the capacity
  ## figures (`pruneIdleGroups`). Run on a thread that serves requests,
  ## never on the text file's writer: the ledger's memory is allocated here,
  ## and the writer only reads it.
  var working = initHashSet[string]()
  for figure in daemon.liveLeaseFigures(now):
    working.incl(figure.groupKey)
  daemon.capacity.pruneIdleGroups(working, now)

const CapacityPruneIntervalMillis = 60_000'i64
  ## How often, at most, a new session prunes idle groups: the idle limit is
  ## an hour, so a minute's lateness is immaterial, and the prune walks the
  ## lease table.

proc noteCapacityActivity(daemon: var RunQuotaDaemon; key: string) =
  ## A session is joining group `key`. The group's entry is created now so
  ## the group shows from its first session, and this is where idle groups
  ## are forgotten: a new entry is the only way the ledger grows, so pruning
  ## here bounds it -- at once when it holds more than
  ## `MaxRetainedIdleGroups` entries, otherwise at most once a minute.
  let now = monoMillis()
  if not daemon.capacity.groups.hasKey(key) and
      (daemon.capacity.groups.len >= MaxRetainedIdleGroups or
       now - daemon.capacity.lastPruneMillis >= CapacityPruneIntervalMillis):
    daemon.pruneCapacityGroups(now)
  daemon.capacity.touchGroup(key, now)

proc joinSessionGroup(daemon: var RunQuotaDaemon; peer: PeerIdentity;
                      declaration: SessionGroupDeclaration): string =
  ## Place a new session in its group and return the group's key. The first
  ## session of a group creates it with the attributes it declared; a session
  ## joining an existing group leaves the attributes alone, because the
  ## launcher may have changed them since the environment it inherited was
  ## written (see `SessionGroupDeclaration`).
  # A SESSION THAT NAMES A CLASS AND NO GROUP joins its owner's group named
  # after the class: the user's `interactive` group is shared by every
  # terminal of that user, so putting one CI job's class on it would put
  # them all in the class.
  let name =
    if declaration.name.len > 0: declaration.name
    elif declaration.className.len > 0: declaration.className
    else: InteractiveSessionGroup
  result = sessionGroupKey(peer, name)
  daemon.noteCapacityActivity(result)
  if daemon.sessionGroups.hasKey(result):
    inc daemon.sessionGroups[result].sessions
    return
  let owner = ownerIdOf(peer)
  var group = SessionGroupRow(
    key: result,
    name: name,
    ownerKnown: owner.isSome,
    ownerUid: (if owner.isSome: owner.get else: 0'i64),
    priority: sessionPriorityNormal,
    sessions: 1)
  # The catch-all `interactive` group keeps the default `normal`: it pools
  # every session of the user that declared no group (ssh-started steps,
  # gates run by hand), and at `high` it went ahead of every registered
  # lane of the same uid (2026-12-10: a lane had no grant all afternoon).
  if declaration.name.len > 0:
    if declaration.priorityPresent:
      group.priority = declaration.priority
    if declaration.cacheDeadlinePresent:
      group.cacheDeadlinePresent = true
      group.cacheDeadlineUnixMillis = declaration.cacheDeadlineUnixMillis
  # THE CLASS, LIKE THE ATTRIBUTES, IS THE CREATING SESSION'S. A session
  # that joins an existing group neither sets nor changes it: a group is one
  # body of work, and its leases cannot be in two classes.
  group.className = declaration.className
  daemon.sessionGroups[result] = group

proc leaveSessionGroup(daemon: var RunQuotaDaemon; key: string) =
  ## A session closed, orderly or not. The group and everything it counted
  ## go with its last session.
  if key.len == 0 or not daemon.sessionGroups.hasKey(key):
    return
  daemon.capacity.touchGroup(key, monoMillis())
  dec daemon.sessionGroups[key].sessions
  if daemon.sessionGroups[key].sessions <= 0:
    daemon.sessionGroups.del(key)

proc groupIsBusy(daemon: RunQuotaDaemon; key: string; excluding: uint64): bool =
  ## Whether a lease of group `key` other than `excluding` is queued or holds
  ## capacity.
  for id, lease in daemon.leases.pairs:
    if id != excluding and lease.groupKey == key and
        lease.parentLeaseId == 0'u64 and
        (lease.state == leaseStateQueued or lease.state in
          {leaseStateGranted, leaseStateStarting, leaseStateRunning,
           leaseStateSupervisorLost}):
      return true
  false

proc recentCpuNow(group: SessionGroupRow; now: int64): float64 =
  ## The group's decayed past CPU brought forward to `now`.
  decayedCpu(group.recentCpu, group.heldCpuMilli,
    max(0'i64, now - group.recentCpuAtMillis))

proc changeHeldCpu(group: var SessionGroupRow; delta: int64) =
  ## Record that the group's granted leases now reserve `delta` milli-CPU
  ## more (or less). The decayed figure is brought forward FIRST, so the
  ## interval it integrates was held at the old figure throughout.
  let now = monoMillis()
  group.recentCpu = group.recentCpuNow(now)
  group.recentCpuAtMillis = now
  if delta >= 0:
    group.heldCpuMilli += uint64(delta)
  else:
    let less = uint64(-delta)
    group.heldCpuMilli =
      if group.heldCpuMilli >= less: group.heldCpuMilli - less else: 0'u64

var vmLinkWakeFd = cint(-1)
  ## The write end of the host link listener's wake pipe, -1 while no
  ## listener runs. Written when a registered VM is forgotten, so its link
  ## is closed at once rather than at the guest's next report.

proc wakeVmLinkListener() =
  when defined(posix):
    if vmLinkWakeFd >= 0:
      var b = 'w'
      discard posix.write(vmLinkWakeFd, addr b, 1)

proc totalGrantedCpuMilli(daemon: RunQuotaDaemon): uint32 =
  ## What this daemon's host leases hold now, over every machine: what a
  ## GUEST daemon reports to its host over the link.
  for usage in daemon.machineUsage.values:
    result += usage.cpu

proc applySubLeaseUsage(daemon: var RunQuotaDaemon; lease: LeaseRow;
                        add: bool) =
  ## A sub-lease holds part of its PARENT, and nothing of the host. A parent
  ## that has left the table (released) has nothing left to charge: the
  ## sub-lease's tree outlived its supervisor, and its release frees nothing.
  if not daemon.leases.hasKey(lease.parentLeaseId):
    return
  var parent = daemon.leases[lease.parentLeaseId]
  let cpu = lease.resources.cpu.value
  let memory = lease.resources.memory.value
  if add:
    parent.subHeldCpuMilli += cpu
    parent.subHeldMemoryBytes += memory
  else:
    parent.subHeldCpuMilli =
      if parent.subHeldCpuMilli >= cpu: parent.subHeldCpuMilli - cpu else: 0'u32
    parent.subHeldMemoryBytes =
      if parent.subHeldMemoryBytes >= memory: parent.subHeldMemoryBytes - memory
      else: 0'u64
  daemon.leases[lease.parentLeaseId] = parent

proc applyLeaseResourceUsage(daemon: var RunQuotaDaemon; lease: LeaseRow;
                             add: bool) =
  if lease.parentLeaseId != 0'u64:
    daemon.applySubLeaseUsage(lease, add)
    return
  # Maintains live aggregates so fitsNow/countActiveLeases/hasActiveBenchmark
  # avoid a full leases-table walk per admission decision. Skips silently when
  # the lease targets an unknown machine: possible() rejects such leases before
  # they enter the queue, so the resources field is harmless here.
  var machine: MachineCapacity
  if not daemon.machineFor(lease.resources.resolvedMachineId(), machine):
    return
  let groupId =
    if machine.cpuShareGroup.len == 0: machine.id else: machine.cpuShareGroup
  let cpuDelta = lease.resources.cpu.value
  let memDelta = lease.resources.memory.value
  let ioDelta = lease.resources.ioSlots(machine.ioSlots)
  var usage = daemon.machineUsage.getOrDefault(machine.id, MachineUsage())
  if add:
    usage.cpu += cpuDelta
    usage.memory += memDelta
    usage.ioSlots += ioDelta
    daemon.machineUsage[machine.id] = usage
    daemon.cpuShareGroupUsage[groupId] =
      daemon.cpuShareGroupUsage.getOrDefault(groupId, 0'u32) + cpuDelta
    let owner = ownerKeyOf(lease.peer)
    for demand in lease.resources.namedPools:
      daemon.namedPoolUsage[demand.name] =
        daemon.namedPoolUsage.getOrDefault(demand.name, 0'u32) + demand.units
      let key = ownerPoolKey(owner, demand.name)
      daemon.ownerPoolUsage[key] =
        daemon.ownerPoolUsage.getOrDefault(key, 0'u32) + demand.units
    if lease.className.len > 0 and machine.id == DefaultMachineId:
      var held = daemon.classUsage.getOrDefault(lease.className,
        MachineUsage())
      held.cpu += cpuDelta
      held.memory += memDelta
      daemon.classUsage[lease.className] = held
    inc daemon.activeLeaseCount
    if lease.purpose == leasePurposeBenchmark:
      inc daemon.activeBenchmarkCount
      # It is queued no more: the pass looks for the next one again.
      daemon.memoryPass.benchmarkKnown = false
    if lease.groupKey.len > 0 and daemon.sessionGroups.hasKey(lease.groupKey):
      daemon.sessionGroups[lease.groupKey].changeHeldCpu(int64(cpuDelta))
  else:
    usage.cpu = (if usage.cpu >= cpuDelta: usage.cpu - cpuDelta else: 0'u32)
    usage.memory = (if usage.memory >= memDelta: usage.memory -
        memDelta else: 0'u64)
    usage.ioSlots = (if usage.ioSlots >= ioDelta: usage.ioSlots -
        ioDelta else: 0'u32)
    daemon.machineUsage[machine.id] = usage
    let prevGroup = daemon.cpuShareGroupUsage.getOrDefault(groupId, 0'u32)
    daemon.cpuShareGroupUsage[groupId] =
      if prevGroup >= cpuDelta: prevGroup - cpuDelta else: 0'u32
    let owner = ownerKeyOf(lease.peer)
    for demand in lease.resources.namedPools:
      let prevPool = daemon.namedPoolUsage.getOrDefault(demand.name, 0'u32)
      daemon.namedPoolUsage[demand.name] =
        if prevPool >= demand.units: prevPool - demand.units else: 0'u32
      let key = ownerPoolKey(owner, demand.name)
      let prevOwned = daemon.ownerPoolUsage.getOrDefault(key, 0'u32)
      if prevOwned > demand.units:
        daemon.ownerPoolUsage[key] = prevOwned - demand.units
      else:
        # Dropped at zero, so the table holds one key per pool an owner is
        # USING, not one per pool any owner ever used.
        daemon.ownerPoolUsage.del(key)
    if lease.className.len > 0 and machine.id == DefaultMachineId and
        daemon.classUsage.hasKey(lease.className):
      var held = daemon.classUsage[lease.className]
      held.cpu = (if held.cpu >= cpuDelta: held.cpu - cpuDelta else: 0'u32)
      held.memory =
        if held.memory >= memDelta: held.memory - memDelta else: 0'u64
      if held.cpu == 0'u32 and held.memory == 0'u64:
        daemon.classUsage.del(lease.className)
      else:
        daemon.classUsage[lease.className] = held
    if daemon.activeLeaseCount > 0'u32:
      dec daemon.activeLeaseCount
    # Capacity came back: should the caller run no pass, the next poll does,
    # without waiting for its interval (`pollPassDue`).
    daemon.pollPassDueMicros = 0'i64
    # The group was working until now: its idle time starts here.
    daemon.capacity.touchGroup(lease.groupKey, monoMillis())
    # What the group held, for how long, counted when it stops holding it.
    if lease.groupKey.len > 0 and daemon.sessionGroups.hasKey(lease.groupKey):
      let since =
        if lease.chargeSinceMillis != 0'i64: lease.chargeSinceMillis
        else: lease.grantedAtMillis
      daemon.sessionGroups[lease.groupKey].grantedCpuMilliMillis +=
        uint64(cpuDelta) * elapsedSince(since)
      daemon.sessionGroups[lease.groupKey].changeHeldCpu(-int64(cpuDelta))
    if lease.purpose == leasePurposeBenchmark and
        not lease.benchmarkGateReleased and
        daemon.activeBenchmarkCount > 0'u32:
      dec daemon.activeBenchmarkCount
  # AMBIENT SAMPLING IS GATED ON THIS. The sampler writes no row over an
  # interval in which no lease was live, so the count has to be published
  # from the one place that maintains it -- here, where every add and every
  # release passes -- rather than sampled from the lease table on a
  # cadence, which would be the same walk this aggregate exists to avoid.
  setAmbientLiveLeaseCount(int(daemon.activeLeaseCount))
  # A guest daemon's link reports every change of what its leases hold; a
  # no-op without a link.
  noteHostLinkGranted(daemon.totalGrantedCpuMilli())

proc recordedCpuMilli(daemon: RunQuotaDaemon; id: uint64;
                      charge: uint32): uint32 =
  ## The CPU a lease's RECORD charges. A virtual machine's is its full
  ## shape: its lowered charge is what its LINKED guest holds, and the link
  ## ends with this daemon, so the next one must charge the VM unlinked --
  ## at its shape -- until the guest links again. Every other lease's record
  ## charges what the lease charges.
  if daemon.virtualMachines.hasKey(id):
    daemon.virtualMachines[id].shapeCpuMilli
  else:
    charge

proc setLeaseCharge(daemon: var RunQuotaDaemon; id: uint64;
                    charge: uint32) =
  ## Change what a granted host lease charges the ledger, in place: the
  ## machine's and shared group's CPU usage, its session group's held CPU,
  ## and the group's CPU-time counter for the interval at the old charge.
  ## A resize is the one way a running lease's charge moves; every other
  ## change goes through `applyLeaseResourceUsage` at grant and release.
  var lease = daemon.leases[id]
  let old = lease.resources.cpu.value
  if charge == old or not lease.state.isResourceActive or
      lease.parentLeaseId != 0'u64:
    return
  if charge < old:
    # As for a release (`applyLeaseResourceUsage`).
    daemon.pollPassDueMicros = 0'i64
  var machine: MachineCapacity
  if not daemon.machineFor(lease.resources.resolvedMachineId(), machine):
    return
  let groupId =
    if machine.cpuShareGroup.len == 0: machine.id else: machine.cpuShareGroup
  var usage = daemon.machineUsage.getOrDefault(machine.id, MachineUsage())
  let shared = daemon.cpuShareGroupUsage.getOrDefault(groupId, 0'u32)
  if charge > old:
    let more = charge - old
    usage.cpu += more
    daemon.cpuShareGroupUsage[groupId] = shared + more
  else:
    let less = old - charge
    usage.cpu = (if usage.cpu >= less: usage.cpu - less else: 0'u32)
    daemon.cpuShareGroupUsage[groupId] =
      if shared >= less: shared - less else: 0'u32
  daemon.machineUsage[machine.id] = usage
  if lease.className.len > 0 and machine.id == DefaultMachineId:
    # The class's charge moves with the lease's: a widened lease holds more
    # of its class, a linked VM whose guest got busy too.
    var held = daemon.classUsage.getOrDefault(lease.className, MachineUsage())
    if charge > old:
      held.cpu += charge - old
    else:
      held.cpu = (if held.cpu >= old - charge: held.cpu - (old - charge)
        else: 0'u32)
    daemon.classUsage[lease.className] = held
  let since =
    if lease.chargeSinceMillis != 0'i64: lease.chargeSinceMillis
    else: lease.grantedAtMillis
  if lease.groupKey.len > 0 and daemon.sessionGroups.hasKey(lease.groupKey):
    daemon.sessionGroups[lease.groupKey].grantedCpuMilliMillis +=
      uint64(old) * elapsedSince(since)
    daemon.sessionGroups[lease.groupKey].changeHeldCpu(
      int64(charge) - int64(old))
  lease.chargeSinceMillis = monoMillis()
  lease.resources.cpu = milliCpu(charge)
  # The record charges what the lease charges: one atomic store, so a
  # crash between two resizes leaves a valid record.
  if lease.fileSlot != 0:
    daemon.leaseFile.setSlotCharge(lease.fileSlot - 1,
      daemon.recordedCpuMilli(id, charge))
  daemon.leases[id] = lease
  noteHostLinkGranted(daemon.totalGrantedCpuMilli())

proc applyVmCharge(daemon: var RunQuotaDaemon; id: uint64) =
  ## Bring a registered VM's lease charge to what its row says now
  ## (`vmCpuCharge`): the full shape without a link, the guest's use with
  ## one. Through `setLeaseCharge`, the path a resizable lease's charge
  ## takes, so the machine, its CPU share group and the session group move
  ## together. A rise never revokes anything: it only leaves less for the
  ## next admission decision.
  if daemon.virtualMachines.hasKey(id) and daemon.leases.hasKey(id):
    daemon.setLeaseCharge(id, daemon.virtualMachines[id].chargeMilli)

proc resizeCharge(lease: LeaseRow): uint32 =
  ## What a resizable lease charges: the larger of the width its jobserver
  ## should follow and the width it last said it holds -- and never less
  ## than its own granted sub-leases hold. Those are carved from the
  ## lease's charge (`subLeaseFit`), so a report below them would leave CPU
  ## that sub-leases run on missing from the host ledger.
  max(max(lease.cpuTargetMilli, lease.cpuCurrentMilli),
    lease.subHeldCpuMilli)

# ---------------------------------------------------------------------------
# The lease file (§ Running Leases Across A Daemon Restart).
#
# A host lease takes a slot when it is granted and frees it when it stops
# holding capacity -- the same two moments `applyLeaseResourceUsage` charges
# and uncharges it, so the file and the ledger cannot disagree about which
# leases hold capacity. The slot is COMMITTED, with the child's identity,
# before `LeaseRunningAck` (and before a VM's `VirtualMachineStarted` is
# accepted). A SUB-LEASE TAKES A SLOT TOO, naming its parent: it charges
# nothing of the host (its parent's record carries the charge), but the next
# daemon must rebuild the tree, or a client naming the sub-lease would match
# nothing after a restart and queue behind its own recharged root.
# ---------------------------------------------------------------------------

proc originOf(daemon: RunQuotaDaemon; lease: LeaseRow): (uint64, uint64) =
  ## The run and lease id `lease` was GRANTED under: what a
  ## `RUNQUOTA_PARENT_LEASE` naming it carries.
  if lease.recharged and lease.originRunId != 0'u64:
    (lease.originRunId, lease.originLeaseId)
  else:
    (daemon.runId, lease.id.value)

proc leaseRecordOf(daemon: RunQuotaDaemon; lease: LeaseRow): LeaseRecord =
  ## What the next daemon needs to charge `lease`, to know when its child is
  ## gone, to find it by the reference its tree carries (its origin), and
  ## for a sub-lease, to hang it under its parent again.
  let (originRun, originLease) = daemon.originOf(lease)
  result = LeaseRecord(
    originRunId: originRun,
    originLeaseId: originLease,
    parentLeaseId: lease.parentLeaseId,
    leaseId: lease.id.value,
    sessionId: lease.sessionId.value,
    childPid: lease.childProcessId,
    childStartStamp: lease.childStartStamp,
    cpuMilli: daemon.recordedCpuMilli(lease.id.value,
      lease.resources.cpu.value),
    memoryBytes: lease.resources.memory.value,
    hardMemoryLimit: lease.resources.hardMemoryLimit.value,
    ownerId: lease.peer.userId,
    ownerKind: uint8(ord(lease.peer.kind)),
    ioClass: lease.resources.ioClass,
    purpose: lease.purpose,
    priority: lease.priority,
    processCount: lease.resources.processCount,
    machineId: lease.resources.machineId,
    className: lease.className,
    label: lease.label,
    entries: lease.fileEntries)
  if lease.witness.path.len > 0:
    result.entries.add(LeaseEntry(kind: WitnessEntryKind,
      bytes: lease.witness.encodeWitness))
  for demand in lease.resources.namedPools:
    result.pools.add(PoolCharge(name: demand.name, units: demand.units))
  # A VM's row, as its kind-2 entry, written from the row: the row is its
  # only source (`rechargeRecord` takes the entry it read out of
  # `fileEntries`). ONLY ONCE THE VM HAS STARTED: before that the lease's
  # child is its holder, not a VM's process, and a restored row would name
  # the holder as the VM. A lease whose VM never started comes back as a
  # plain lease at its recorded charge.
  if daemon.virtualMachines.hasKey(lease.id.value) and
      daemon.virtualMachines[lease.id.value].started:
    let bytes = encodeVmEntry(daemon.virtualMachines[lease.id.value])
    if bytes.len > 0:
      result.entries.add(LeaseEntry(kind: EntryVirtualMachine, bytes: bytes))

proc takeFileSlot(daemon: var RunQuotaDaemon; lease: var LeaseRow) =
  if lease.fileSlot != 0 or not daemon.leaseFile.recording:
    return
  if not daemon.leaseRecordOf(lease).fitsRecord:
    inc daemon.leaseFileUnrecorded
    return
  if lease.parentLeaseId != 0'u64:
    # EVERY SUB-LEASE IS RECORDED, a reporting-only one included: its
    # shape (one thousandth of a slot, no memory) is also what real work
    # asks for (`acquire --cpu 1` under a parent, a client clamped by
    # `RUNQUOTA_PARENT_CPU_MILLI`), and one left out deadlocks its
    # grandchild after a restart. A sub-lease is granted whether or not a
    # slot is free (it charges nothing of the host, so admission does not
    # wait for one); without one it is counted as unrecorded.
    if not daemon.leaseFile.hasFreeSlot:
      inc daemon.leaseFileUnrecorded
      return
  let slot = daemon.leaseFile.takeSlot(lease.id.value)
  if slot >= 0:
    lease.fileSlot = slot + 1
  else:
    # A host lease: admission checks for a free slot before it grants
    # (`tryPromoteQueuedOnce`), so this is a grant no path should make.
    inc daemon.leaseFileUnrecorded

proc freeFileSlot(daemon: var RunQuotaDaemon; lease: var LeaseRow) =
  if lease.fileSlot != 0:
    daemon.leaseFile.freeSlot(lease.fileSlot - 1)
    lease.fileSlot = 0
    lease.fileSlotCommitted = false

proc commitFileSlot(daemon: var RunQuotaDaemon; lease: var LeaseRow) =
  ## Record `lease`'s child: called after its identity is known and BEFORE
  ## the answer that tells the client it is running. The caller stores the
  ## row afterwards.
  ##
  ## A RECORD ALREADY COMMITTED IS NEVER REWRITTEN IN PLACE. A VM restarted
  ## in place names a new process while its old one may still be ending;
  ## rewriting the slot would leave an instant in which neither identity is
  ## committed, and a crash then would let the next daemon grant on top of
  ## the running VM. So the new identity is committed in a FRESH slot (the
  ## spare `SpareSlots` guarantees one), and only then is the old slot
  ## freed: at every instant a committed record names the process.
  if lease.fileSlot == 0:
    return
  if not lease.fileSlotCommitted:
    daemon.leaseFile.commitSlot(lease.fileSlot - 1,
      daemon.leaseRecordOf(lease))
    lease.fileSlotCommitted = true
    return
  let fresh = daemon.leaseFile.takeSlot(lease.id.value, spare = true)
  if fresh < 0:
    # Unreachable while the file is open (the spare is kept for this); the
    # in-place write is the fallback, and it is counted.
    inc daemon.leaseFileUnrecorded
    daemon.leaseFile.commitSlot(lease.fileSlot - 1,
      daemon.leaseRecordOf(lease))
    return
  daemon.leaseFile.commitSlot(fresh, daemon.leaseRecordOf(lease))
  daemon.leaseFile.freeSlot(lease.fileSlot - 1)
  lease.fileSlot = fresh + 1

proc transitionLeaseState(daemon: var RunQuotaDaemon; lease: var LeaseRow;
                          newState: LeaseLifecycleState) =
  let oldActive = lease.state.isResourceActive
  let newActive = newState.isResourceActive
  lease.state = newState
  if not oldActive and newActive:
    daemon.applyLeaseResourceUsage(lease, true)
    daemon.takeFileSlot(lease)
  elif oldActive and not newActive:
    daemon.applyLeaseResourceUsage(lease, false)
    daemon.freeFileSlot(lease)

proc forgetSelfWaitsInside(daemon: var RunQuotaDaemon; id: uint64) =
  ## Drops the logged sessions of a lease that leaves the table, so
  ## `selfWaitsLogged` holds live leases only. A session asking again from
  ## inside the same live lease is still logged once.
  daemon.selfWaitsLogged.del(id)

proc removeLeaseFromTable(daemon: var RunQuotaDaemon; id: uint64) =
  if not daemon.leases.hasKey(id):
    return
  var lease = daemon.leases[id]
  if lease.state.isResourceActive:
    daemon.applyLeaseResourceUsage(lease, false)
  if lease.purpose == leasePurposeBenchmark:
    daemon.memoryPass.benchmarkKnown = false
  # WHATEVER WAITED FOR THIS ROW MAY BE POSSIBLE NOW: its capacity, its slot
  # in the lease file, or its place as the queued benchmark. The handlers run
  # a pass themselves; one that did not leaves it to the next poll, at once.
  daemon.pollPassDueMicros = 0'i64
  daemon.freeFileSlot(lease)
  daemon.leases.del(id)
  daemon.observationLostLeases.excl(id)
  daemon.forgetSelfWaitsInside(id)
  # A REGISTERED VM GOES WITH ITS LEASE, however the lease ended (released,
  # finished, reaped after its holder was lost and the VM process exited, or
  # its session lost before the grant). Its link, if any, is closed by the
  # listener once woken.
  if daemon.virtualMachines.hasKey(id):
    let linked = daemon.virtualMachines[id].linked
    daemon.virtualMachines.del(id)
    if linked:
      wakeVmLinkListener()

proc leaseFilePath*(config: DaemonConfig): string =
  ## Where this daemon keeps its lease file: beside the endpoint, or for a
  ## Windows pipe named outright in the state directory (the directory of
  ## the host identity file). "" for an endpoint with no file system.
  let identityPath =
    if config.hostIdentityFilePath.len > 0: config.hostIdentityFilePath
    else: defaultHostIdentityFile()
  defaultLeaseFilePath(config.endpoint, identityPath.parentDir)

proc rechargeRecord(daemon: var RunQuotaDaemon; record: LeaseRecord;
                    previousRun: uint64): LeaseRow =
  ## A lease the previous run recorded as running, as a lease of this run:
  ## `supervisor_lost` (no supervisor of this run holds it), in no session,
  ## charged against the budget until the orphan policy finds its child gone.
  let id = daemon.nextLeaseId
  inc daemon.nextLeaseId
  var resources = ResourceVector(
    machineId: record.machineId,
    cpu: milliCpu(record.cpuMilli),
    memory: bytes(record.memoryBytes),
    hardMemoryLimit: bytes(record.hardMemoryLimit),
    ioClass: record.ioClass,
    processCount: record.processCount)
  for pool in record.pools:
    resources.namedPools.add(namedPoolDemand(pool.name, pool.units))
  # A MACHINE THIS RUN DOES NOT KNOW (the topology changed between the two
  # runs) is charged to the local machine rather than to nothing: the child
  # still runs on this host, and an uncharged lease is the over-admission
  # this whole file exists to prevent.
  var machine: MachineCapacity
  if not daemon.machineFor(resources.resolvedMachineId(), machine):
    resources.machineId = DefaultMachineId
  let kind =
    if int(record.ownerKind) <= ord(high(PeerIdentityKind)):
      PeerIdentityKind(record.ownerKind)
    else: peerIdentityUnavailable
  # THE ORIGIN: as recorded (record version 2), or for a version-1 record,
  # which carries none, the previous run and the record's own id -- what
  # such a record named before origins were kept.
  let (originRun, originLease) =
    if record.originRunId != 0'u64:
      (record.originRunId, record.originLeaseId)
    else:
      (previousRun, record.leaseId)
  let origin = "lease " & $originLease & " of run " & runIdText(originRun)
  # THE WITNESS, read back into the row; what it names is checked against its
  # inode each time it is asked.
  var witness = LeaseWitness()
  var witnessProblem = ""
  var carried: seq[LeaseEntry] = @[]
  for entry in record.entries:
    if entry.kind == EntryVirtualMachine:
      # Read by `restoreVirtualMachine`; written again from the VM's row.
      continue
    if entry.kind != WitnessEntryKind:
      carried.add(entry)
    elif not decodeWitness(entry.bytes, witness):
      witnessProblem = "the lease file's entry for it holds no cgroup"
  # A file an older daemon wrote may hold a label cut inside a character, or
  # one never checked: it is repaired here, never a reason to refuse the file.
  let label = repairedUtf8(record.label)
  LeaseRow(
    id: leaseId(id),
    sessionId: sessionId(0),
    label: label,
    resources: resources,
    priority: record.priority,
    purpose: record.purpose,
    delivered: true,
    state: leaseStateSupervisorLost,
    peer: PeerIdentity(kind: kind, userId: record.ownerId),
    childProcessId: record.childPid,
    childStartStamp: record.childStartStamp,
    finish: cancelled(),
    finishDiagnostic: diagnostic(diagCancelled,
      "recharged from the lease file: " & origin,
      "a lease of an earlier daemon run whose child was recorded as running"),
    queueDiagnostic: okDiagnostic(),
    className: record.className,
    grantedAtMillis: monoMillis(),
    chargeSinceMillis: monoMillis(),
    cpuMinMilli: record.cpuMilli,
    cpuPreferredMilli: record.cpuMilli,
    grantCpuMilli: record.cpuMilli,
    cpuTargetMilli: record.cpuMilli,
    cpuCurrentMilli: record.cpuMilli,
    recharged: true,
    rechargedFrom: origin,
    witness: witness,
    witnessProblem: witnessProblem,
    fileEntries: carried,
    fileEntryProblem: record.entryProblem,
    originRunId: originRun,
    originLeaseId: originLease)

proc vmProcessStamp(daemon: RunQuotaDaemon; processId: uint64): uint64 =
  ## The start stamp of the VM process `processId` now, 0 when unreadable.
  if daemon.vmProcessStampReader.isNil: processStartStamp(processId)
  else: daemon.vmProcessStampReader(processId)

proc restoreVirtualMachine(daemon: var RunQuotaDaemon; row: var LeaseRow;
                           record: LeaseRecord) =
  ## A recharged lease whose record carries a VM's entry gets its VM row
  ## back, under the lease's NEW id: unlinked, so it is charged its full
  ## shape (the record's charge), and found by its CID when its guest links
  ## again. The lease's child (the VM's process, with its start stamp) is the
  ## record's own, so the orphan policy releases the lease -- and with it
  ## this row -- once that process is gone, as for any recharged lease.
  ##
  ## THE ENTRY MUST BIND TO ITS LEASE, or it is not used: the lease stays a
  ## plain lease at its recorded charge, which no guest can link to, and
  ## `vmEntryProblem` says why. The entry never changes the charge, in either
  ## direction. It binds when it decodes, its shape IS the record's CPU
  ## charge (a VM's record charges its full shape), the record names the
  ## VM's process and that process still runs (the same process: its start
  ## stamp, which must be known both in the record and now), and no VM
  ## restored before it has its CID, or its name under
  ## the same owner. `startLeaseFile` restores the latest-started process
  ## first, so of two records that claim one CID or name, the VM that
  ## started last binds. The binding uses no lease or run id: a reload
  ## gives new ones.
  let bytes = record.entryOf(EntryVirtualMachine)
  if bytes.isNone: return
  var vm = VirtualMachineRow()
  if not decodeVmEntry(bytes.get, vm):
    row.vmEntryProblem = "the VM entry cannot be read"
    return
  if vm.shapeCpuMilli != record.cpuMilli:
    row.vmEntryProblem = "the VM entry's shape (" & $vm.shapeCpuMilli &
      " milli-CPU) is not the record's charge (" & $record.cpuMilli & ")"
    return
  if record.childPid == 0'u64:
    row.vmEntryProblem = "the record names no VM process"
    return
  # THE VM'S PROCESS MUST STILL RUN, as the same process (its start stamp).
  # A record whose VM is gone -- the older of two records one restart in
  # place can leave -- binds nothing, so it cannot take the CID or the name
  # from the VM that runs.
  case childVerdict(record.childPid, record.childStartStamp)
  of cvAlive:
    # Alive by its pid. With a start stamp missing on either side that is
    # all it is: another process given the same id would pass too. The
    # stamp is read ONCE here and must equal the record's, so a process
    # replaced after childVerdict looked cannot pass either.
    let current = daemon.vmProcessStamp(record.childPid)
    let unstamped = unstampedProcessProblem(record.childPid,
      record.childStartStamp, current)
    if unstamped.len > 0:
      row.vmEntryProblem = unstamped
      return
    if current != record.childStartStamp:
      row.vmEntryProblem = "the VM's process " & $record.childPid &
        " was replaced by another process of that id"
      return
  of cvPidReused:
    row.vmEntryProblem = "the VM's process " & $record.childPid &
      " was replaced by another process of that id"
    return
  else:
    row.vmEntryProblem = "the VM's process " & $record.childPid &
      " is gone"
    return
  let owner = ownerKeyOf(row.peer)
  for other in daemon.virtualMachines.values:
    if vm.linkKind == vmLinkVsock and other.linkKind == vmLinkVsock and
        other.vsockCid == vm.vsockCid:
      row.vmEntryProblem = "another restored VM has vsock CID " &
        $vm.vsockCid
      return
    if other.ownerKey == owner and other.name == vm.name:
      row.vmEntryProblem = "another restored VM of the same owner is " &
        "named " & vm.name
      return
  vm.leaseId = row.id.value
  vm.ownerKey = owner
  vm.memoryBytes = record.memoryBytes
  vm.started = true
  vm.processId = record.childPid
  daemon.virtualMachines[row.id.value] = vm

proc startLeaseFile*(daemon: var RunQuotaDaemon) =
  ## Read what the previous daemon on this endpoint recorded, charge it, and
  ## start recording. Called by `serve` AFTER the endpoint is bound and
  ## before any connection is served, so one endpoint has one writer and no
  ## grant precedes the charge (§ Running Leases Across A Daemon Restart).
  ##
  ## * no file, or one of another boot: start empty (no lease survives a
  ##   reboot);
  ## * a file it reads: each committed record becomes a `supervisor_lost`
  ##   lease of this run, charged now; the orphan policy releases the ones
  ##   whose child is gone at the first admission decision. Records the
  ##   previous run took and never committed hold no child: released;
  ## * a file it cannot read: left exactly as found, and nothing is granted
  ##   until it is removed (`retryRefusedLeaseFile`) or a release that reads
  ##   it replaces this daemon;
  ## * nothing at the file's directory (an unprovisioned host): no file, and
  ##   grants go on (`lfsOff`, the reason naming the directory).
  ##
  ## The file is then REPLACED by this run's own (`createLeaseFile`), with
  ## the recharged records renumbered into this run, so the next daemon reads
  ## one run's file and never a mix.
  let path = daemon.config.leaseFilePath()
  if path.len == 0:
    daemon.leaseFile = LeaseFile(state: lfsOff, runId: daemon.runId,
      reason: "the endpoint has no directory to keep a lease file in")
    return
  # NOTHING AT THE DIRECTORY'S PATH: an unprovisioned host, so run without a
  # lease file, as every daemon did before the file existed. This happens on
  # Windows, where a daemon on a pipe named outright keeps the file in the
  # host state directory (`C:\ProgramData\runquota`). Only the install step
  # creates that directory, with the owner and DACL decided there; a daemon
  # that created it would leave it with the owner and ACL of whichever
  # account started a daemon first (`docs/database.md`). A CI runner that
  # starts its own daemon on a host never provisioned has no such directory,
  # and refusing every grant over a file it was never meant to be able to
  # create stops that host's builds outright. No earlier file can be there
  # either, so nothing goes uncharged that the file would have charged.
  # Anything else that stops the create (a file in the directory's place,
  # permission, space) is NOT this case: it stays `lfsUnavailable`.
  let directory = path.parentDir
  if directory.len > 0 and not dirExists(directory) and
      not fileExists(directory) and not symlinkExists(directory):
    daemon.leaseFile = LeaseFile(state: lfsOff, runId: daemon.runId,
      reason: "its directory " & directory & " does not exist: this host " &
        "is not provisioned, and a daemon does not create that directory, " &
        "so a restart will not charge leases still running")
    return
  let load = loadLeaseFile(path)
  if load.verdict == lfvRefused:
    daemon.leaseFile = refusedLeaseFile(path, daemon.runId, load)
    return
  var records: seq[LeaseRecord] = @[]
  var rows: seq[LeaseRow] = @[]
  case load.verdict
  of lfvOtherBoot:
    daemon.leaseFileDiscarded = "it was recorded on another boot"
  of lfvRead:
    daemon.leaseFileReleasedAtLoad = load.uncommitted
    # Every record is renumbered into this run first, so a sub-lease's
    # record can name its parent by the parent's new id.
    var newIdOf = initTable[uint64, uint64]()
    var loaded: seq[(LeaseRow, LeaseRecord)] = @[]
    for record in load.records:
      let row = daemon.rechargeRecord(record, load.previousRunId)
      # A duplicated id names its FIRST copy (`subLeaseTreeTops`).
      if not newIdOf.hasKey(record.leaseId):
        newIdOf[record.leaseId] = row.id.value
      loaded.add((row, record))
    # THE VMs' ROWS, from the entries `rechargeRecord` took out of the
    # carried ones; this run's records write them again from the rows. THE
    # LATEST-STARTED PROCESS FIRST: of two records that claim one CID, or
    # one name under one owner (a crash between the two writes of a restart
    # in place leaves both), the VM that started last is the one that runs,
    # and binds; a tie keeps the file's order.
    var byStart: seq[(uint64, int)] = @[]
    for index, (_, record) in loaded:
      byStart.add((record.childStartStamp, index))
    byStart.sort(proc (a, b: (uint64, int)): int =
      result = cmp(b[0], a[0])
      if result == 0: result = cmp(a[1], b[1]))
    for (_, index) in byStart:
      daemon.restoreVirtualMachine(loaded[index][0], loaded[index][1])
    # A BROKEN TREE IS CUT AT ITS TOP. A record whose chain never reaches a
    # host record (a missing parent, a self-parent, a cycle) cannot say what
    # it belonged to, and loaded as a sub-lease it would charge nothing
    # while its process still runs. The top of each broken subtree -- the
    # record naming a missing parent, or a cycle's lowest id -- is reloaded
    # as a HOST lease at its recorded charge (too much errs the way a
    # duplicate lease id already does, where nothing would over-admit), and
    # what is below it stays its sub-lease, so the capacity is charged once
    # (`subLeaseTreeTops`, one linear pass).
    let tops = subLeaseTreeTops(load.records)
    for index, (loadedRow, record) in loaded:
      var row = loadedRow
      if record.parentLeaseId != 0'u64:
        # A top, or (never expected: a top covers it) a parent with no
        # reloaded row: a host lease at its recorded charge.
        if index in tops or not newIdOf.hasKey(record.parentLeaseId):
          inc daemon.leaseFileBrokenTree
        else:
          row.parentLeaseId = newIdOf[record.parentLeaseId]
      var renumbered = daemon.leaseRecordOf(row)
      renumbered.flags = record.flags
      records.add(renumbered)
      row.fileSlot = records.len
      row.fileSlotCommitted = true
      rows.add(row)
  else:
    discard
  daemon.leaseFile = createLeaseFile(path, daemon.runId, records)
  daemon.leaseFile.foundVersion = load.foundVersion
  # Every row in the table before any is charged: a sub-lease is charged
  # against its parent (`applySubLeaseUsage`), which must be there.
  for row in rows.mitems:
    if not daemon.leaseFile.recording:
      row.fileSlot = 0
      row.fileSlotCommitted = false
    daemon.leases[row.id.value] = row
  for row in rows:
    daemon.applyLeaseResourceUsage(row, true)
  daemon.leaseFileRecharged = rows.len

proc leaseFileReport*(daemon: RunQuotaDaemon): string

proc recreateLeaseFile(daemon: var RunQuotaDaemon) =
  ## Create this run's file afresh, holding every lease that holds host
  ## capacity with a child recorded (while grants are refused those are the
  ## leases recharged at start), and give each its slot.
  var ids: seq[uint64] = @[]
  var records: seq[LeaseRecord] = @[]
  for id, lease in daemon.leases.pairs:
    if lease.state in {leaseStateRunning, leaseStateSupervisorLost}:
      ids.add(id)
      records.add(daemon.leaseRecordOf(lease))
  let found = daemon.leaseFile.foundVersion
  daemon.leaseFile = createLeaseFile(daemon.leaseFile.path, daemon.runId,
    records)
  daemon.leaseFile.foundVersion = found
  for i, id in ids:
    var row = daemon.leases[id]
    if daemon.leaseFile.recording:
      row.fileSlot = i + 1
      row.fileSlotCommitted = true
    else:
      row.fileSlot = 0
      row.fileSlotCommitted = false
    daemon.leases[id] = row

proc retryRefusedLeaseFile(daemon: var RunQuotaDaemon) =
  ## While grants are refused: over a file that cannot be read, once it is
  ## gone (an administrator removed it); over a file this daemon could not
  ## create or map, at every decision, so space or permission coming back is
  ## enough. Either way the daemon grants again without a restart.
  let file = daemon.leaseFile
  case file.state
  of lfsRefused:
    if not file.fileIsGone: return
  of lfsUnavailable:
    discard
  else:
    return
  let previous = file.state
  daemon.recreateLeaseFile()
  if daemon.leaseFile.recording:
    echo "runquotad: lease file " & file.path &
      (if previous == lfsRefused: " was removed" else: " is created") &
      "; granting again"
    flushFile(stdout)
  elif previous == lfsRefused:
    # Said once, on the change; a failed retry at every decision is not.
    echo "runquotad: " & daemon.leaseFileReport()
    flushFile(stdout)

proc leaseFileReport*(daemon: RunQuotaDaemon): string =
  ## One clause for the listening line (whose line count readers rely on):
  ## where the lease file is and what this daemon made of it.
  let file = daemon.leaseFile
  case file.state
  of lfsOff:
    "no lease file" & (if file.reason.len > 0: " (" & file.reason & ")"
      else: "")
  of lfsOpen:
    "lease file: " & file.path & " slots=" & $file.slotCount &
      " recharged=" & $daemon.leaseFileRecharged &
      (if daemon.leaseFileBrokenTree > 0:
        " (" & $daemon.leaseFileBrokenTree & " sub-lease record(s) with " &
          "no host lease above them charged as host leases)"
      else: "") &
      (if daemon.leaseFileDiscarded.len > 0:
        " (the previous file was discarded: " & daemon.leaseFileDiscarded &
          ")"
      else: "") & " run=" & runIdText(daemon.runId)
  of lfsRefused:
    "LEASE FILE REFUSED: " & file.path & " format version " &
      $file.foundVersion & ": " & file.reason & "; no lease is granted " &
      "until a runquotad that reads it starts, or it is removed once no " &
      "process leased under it is still running"
  of lfsUnavailable:
    "LEASE FILE UNAVAILABLE: " & file.path & ": " & file.reason &
      "; no lease is granted until it can be created, which each " &
      "admission decision retries"

proc leaseFileEntriesJson(daemon: RunQuotaDaemon; viewer: Viewer): string =
  ## The leases whose record lacks an entry, by name, and why: each is
  ## charged as its fixed fields and strings give, but what the entry would
  ## have told the next daemon (or this one) is not known, and that explains
  ## how the lease is then treated. `affected` counts every such lease; one
  ## of another owner is not named (`host_administrator.sees`).
  const MostNamed = 16
  var affected = 0
  var named: seq[string] = @[]
  for lease in daemon.leases.values:
    if lease.fileEntryProblem.len == 0 and lease.fileEntries.len == 0 and
        lease.witness.path.len == 0 and lease.vmEntryProblem.len == 0 and
        not daemon.virtualMachines.hasKey(lease.id.value):
      continue
    let leftOut = daemon.leaseRecordOf(lease).entriesLeftOut
    if leftOut.len == 0 and lease.fileEntryProblem.len == 0 and
        lease.vmEntryProblem.len == 0:
      continue
    inc affected
    if named.len < MostNamed and viewer.sees(ownerIdOf(lease.peer)):
      var problems: seq[string] = @[]
      if lease.fileEntryProblem.len > 0:
        problems.add(lease.fileEntryProblem)
      if lease.vmEntryProblem.len > 0:
        problems.add(lease.vmEntryProblem)
      if leftOut.len > 0:
        problems.add("no room in the lease's record")
      named.add("{\"lease_id\":" & $lease.id.value &
        ",\"kinds_left_out\":[" & leftOut.join(",") & "]" &
        ",\"problem\":" & jsonEscape(problems.join("; ")) & "}")
  "{\"affected\":" & $affected & ",\"leases\":[" & named.join(",") & "]}"

proc observationCaptureEnabled(daemon: RunQuotaDaemon): bool
  ## Defined with the ledger's writers below.

proc storeWarning(daemon: RunQuotaDaemon): string =
  ## That this daemon records nothing although it was asked to, or "". Leases
  ## are granted without a store as with one, so nothing else shows it: after
  ## a return to a release that does not know the store's schema it could go
  ## on for months. An operator who turned recording off needs no warning, and
  ## a check still running has no verdict yet.
  if daemon.observationStore.isNil or daemon.observationCaptureEnabled:
    return ""
  case daemon.observationStore.status
  of ssDisabled, ssVerifying: ""
  of ssOpen:
    # The store is fine, but no row can say which host it is from: the host's
    # identity or its row could not be written.
    "nothing is recorded by this daemon: " & daemon.observationIdentityReport
  of ssNoSqliteTool, ssCorrupt, ssUnwritable, ssRefusedNewer:
    "this daemon cannot use its observation store, so nothing is recorded: " &
      observationStoreReport(daemon.observationStore)

proc warningsJson(daemon: RunQuotaDaemon): string =
  ## `warnings`: what the caller should be told whatever it asked for. A
  ## host-file key the reader skipped is one: the budget in force is not the
  ## one the file says, and only these lines say so.
  var items: seq[string] = @[]
  let store = daemon.storeWarning()
  if store.len > 0:
    items.add(jsonEscape(store))
  for entry in daemon.config.hostConfigSkipped:
    items.add(jsonEscape("host file " & entry.skippedText()))
  "[" & items.join(",") & "]"

proc hostConfigSkippedJson(daemon: RunQuotaDaemon): string =
  ## `host_config_skipped`: the same entries, one object each.
  result = "["
  for i, entry in daemon.config.hostConfigSkipped:
    if i > 0:
      result.add(",")
    result.add("{\"path\":" & jsonEscape(entry.path) &
      ",\"line\":" & $entry.line &
      ",\"section\":" & jsonEscape(entry.section) &
      ",\"key\":" & (if entry.key.len > 0: jsonEscape(entry.key) else: "null") &
      "}")
  result.add("]")

proc leaseFileJson(daemon: RunQuotaDaemon; viewer: Viewer): string =
  let file = daemon.leaseFile
  let state =
    case file.state
    of lfsOff: "off"
    of lfsOpen: "open"
    of lfsRefused: "refused"
    of lfsUnavailable: "unavailable"
  "{\"path\":" & jsonEscape(file.path) &
    ",\"state\":" & jsonEscape(state) &
    ",\"format_version\":" & $LeaseFileFormatVersion &
    ",\"record_version\":" & $LeaseRecordVersion &
    ",\"found_version\":" & $file.foundVersion &
    ",\"reason\":" & jsonEscape(file.reason) &
    ",\"slots\":" & $file.slotCount &
    ",\"slots_used\":" & $file.slotsUsed &
    ",\"recharged\":" & $daemon.leaseFileRecharged &
    ",\"released_at_load\":" & $daemon.leaseFileReleasedAtLoad &
    ",\"charged_as_host\":" & $daemon.leaseFileBrokenTree &
    ",\"discarded\":" & jsonEscape(daemon.leaseFileDiscarded) &
    ",\"unrecorded\":" & $daemon.leaseFileUnrecorded &
    ",\"entries_missing\":" & daemon.leaseFileEntriesJson(viewer) & "}"

proc milliCpuText(cpu: MilliCpu): string =
  ## CPU in the ONE spelling the product uses for it: milli-CPU with an `m`
  ## suffix, as `runquotad --cpu-milli` takes it and as the specification's
  ## §"Resource Model" writes it. A denial that said "12 cores" would be read
  ## back against a flag that does not take cores.
  $cpu.value & "m"

proc countText(count: uint32; noun: string): string =
  ## `1 slot`, `4 units`, `0 slots`. The noun travels with the number because
  ## a bare count sitting beside a budget of some other kind reads as bytes
  ## or as milli-CPU to anybody who did not write the line.
  $count & " " & noun & (if count == 1'u32: "" else: "s")

const MaxTrackedClasses = 64
  ## The most classes the daemon keeps figures for that the host file does
  ## not name. A class is a client-chosen word, so its figures must be
  ## bounded; a configured class (one with a reservation) is always kept.

proc oversubscribed(daemon: RunQuotaDaemon; slots: uint32): uint32 =
  ## A CPU budget with the oversubscription target applied: what the CPU
  ## grants on it may sum to. Memory budgets are never scaled.
  let scaled = uint64(slots) *
    uint64(1000'u32 + daemon.config.oversubscriptionPermille) div 1000'u64
  uint32(min(scaled, uint64(high(uint32))))

proc reserves(daemon: RunQuotaDaemon; className: string): bool =
  ## Whether `className` holds a reservation of any CPU or memory.
  className.len > 0 and daemon.config.reservations.hasKey(className) and
    (daemon.config.reservations[className].cpuMilli > 0'u64 or
     daemon.config.reservations[className].memoryBytes > 0'u64)

proc protectedFrom(daemon: RunQuotaDaemon; className: string;
                   cpu, memory: var uint64) =
  ## What the OTHER classes' reservations keep from a request of
  ## `className` (empty: work outside every class) on the `local` machine,
  ## beyond what those classes already hold.
  ##
  ## * MEMORY IS NEVER LENT: a class's reserved memory it does not hold is
  ##   kept from every other request, whether or not the class is waiting.
  ## * CPU: a class that does not lend (`lend = false`) keeps its unused
  ##   reserved CPU always; a class that lends keeps it only while it has a
  ##   request waiting (`classesWaiting`). Otherwise the idle reservation is
  ##   lent, and the CPU comes back as the borrowers' leases finish: while
  ##   the class waits, every CPU freed up to its reservation stays free for
  ##   it. Nothing is revoked.
  cpu = 0'u64
  memory = 0'u64
  for name, reservation in daemon.config.reservations.pairs:
    if name == className:
      continue
    let held = daemon.classUsage.getOrDefault(name, MachineUsage())
    if reservation.memoryBytes > held.memory:
      memory += reservation.memoryBytes - held.memory
    if reservation.cpuMilli > uint64(held.cpu) and
        (not reservation.lend or name in daemon.classesWaiting):
      cpu += reservation.cpuMilli - uint64(held.cpu)

proc reservedElsewhere(daemon: RunQuotaDaemon; className: string;
                       cpuNeverLent, memory: var uint64) =
  ## What the other classes' reservations keep from `className` for good:
  ## all their reserved memory, and the reserved CPU of those that do not
  ## lend. A request larger than the budget less this can never be granted.
  cpuNeverLent = 0'u64
  memory = 0'u64
  for name, reservation in daemon.config.reservations.pairs:
    if name == className:
      continue
    memory += reservation.memoryBytes
    if not reservation.lend:
      cpuNeverLent += reservation.cpuMilli

proc withinReservation(daemon: RunQuotaDaemon; className: string;
                       minimum: ResourceVector): bool =
  ## Whether a request of `className` at `minimum` fits what its class has
  ## left of its own reservation, in each dimension the class reserves.
  ## Such a request is served by the reserved pass, ahead of the order.
  if not daemon.reserves(className) or
      minimum.resolvedMachineId() != DefaultMachineId:
    return false
  let reservation = daemon.config.reservations[className]
  let held = daemon.classUsage.getOrDefault(className, MachineUsage())
  if reservation.cpuMilli > 0'u64 and
      uint64(held.cpu) + uint64(minimum.cpu.value) > reservation.cpuMilli:
    return false
  if reservation.memoryBytes > 0'u64 and
      held.memory + minimum.memory.value > reservation.memoryBytes:
    return false
  true

proc hostFitRuleApplies(daemon: RunQuotaDaemon): bool =
  ## The memory-heavy grant rule (`memory_fit`) is in force: the host
  ## pressure source on Linux or macOS. Windows keeps its `GlobalMemoryStatusEx` load
  ## sampler without the rule; the deterministic-file and unavailable
  ## sources apply no fit rule.
  when defined(linux) or defined(macosx):
    daemon.config.pressureSource == pressureSourceHost
  else:
    false


proc possible(daemon: RunQuotaDaemon; resources: ResourceVector;
    owner: string; reason: var string; className = ""): bool =
  ## Can this request EVER fit the budget in force -- as opposed to fitting
  ## right now, which is `fitsNow` and a queue rather than a refusal.
  ##
  ## EVERY REFUSAL NAMES THE SCOPE, THE AMOUNT ASKED FOR AND THE BUDGET IN
  ## FORCE, in that budget's own unit. Which of the two numbers is wrong is the whole of the remedy --
  ## lower the request, or raise a budget -- and the request is the EFFECTIVE
  ## vector, which a client cannot read back off its own call because a
  ## learned estimate may have raised it. Printing the scope alone, which is
  ## all this did until 2026-10-14, left the reader with neither.
  var machine: MachineCapacity
  if not daemon.machineFor(resources.resolvedMachineId(), machine):
    # NOT A BUDGET REFUSAL: nothing was measured against anything, so there
    # is no pair of amounts to name. The id is the whole of the fault.
    reason = "lease request targets unknown machine: " &
        resources.resolvedMachineId()
    return false
  let group = daemon.cpuShareGroupFor(machine)
  if resources.cpu.value == 0 or resources.memory.value == 0:
    # BOTH HALVES, not only the missing one: a client that asked for CPU and
    # forgot memory has to see that its CPU figure did arrive, or the obvious
    # reading is that the request was lost on the way.
    reason = "lease request must reserve CPU and memory (requested " &
        milliCpuText(resources.cpu) & " CPU and " &
        humanBytes(resources.memory.value) & ")"
    return false
  if resources.cpu.value > machine.cpuSlots.value:
    reason = "lease request exceeds machine CPU budget: " & machine.id &
        " (requested " & milliCpuText(resources.cpu) & ", budget " &
        milliCpuText(machine.cpuSlots) & ")"
    return false
  if resources.cpu.value > group.cpuSlots.value:
    # The GROUP's budget, not the machine's: a request can fit its machine
    # and not the socket that machine shares, and naming the machine's figure
    # here would send the reader to raise a budget that is not refusing.
    reason = "lease request exceeds shared CPU budget: " & group.id &
        " (requested " & milliCpuText(resources.cpu) & ", budget " &
        milliCpuText(group.cpuSlots) & ")"
    return false
  if resources.memory.value > machine.memoryBytes.value:
    # `humanBytes` is the spelling `runquota config` already uses -- `96 GiB`,
    # `512 MiB`, else the byte count -- and it abbreviates only exact
    # multiples, so neither figure is rounded away. A reader comparing a
    # request against a budget has to be able to trust both to the byte.
    reason = "lease request exceeds machine memory budget: " & machine.id &
        " (requested " & humanBytes(resources.memory.value) & ", budget " &
        humanBytes(machine.memoryBytes.value) & ")"
    return false
  if daemon.hostFitRuleApplies() and machine.id == DefaultMachineId and
      daemon.hostMemoryTotalBytes > 0'u64 and
      resources.memory.value >= daemon.config.memoryPressureHeavyBytes.value and
      (resources.memory.value > daemon.hostMemoryTotalBytes or
       daemon.config.memoryFloorBytes >
         daemon.hostMemoryTotalBytes - resources.memory.value):
    # THE FIT RULE CAN NEVER ADMIT IT: the request plus the floor is more
    # than the host has, however much of it frees up. Refused like a
    # request larger than the budget, rather than left to wait forever.
    reason = "lease request exceeds host memory with its floor: " &
        machine.id & " (requested " & humanBytes(resources.memory.value) &
        " + floor " & humanBytes(daemon.config.memoryFloorBytes) &
        ", host memory " & humanBytes(daemon.hostMemoryTotalBytes) & ")"
    return false
  if machine.id == DefaultMachineId and daemon.config.reservations.len > 0:
    # OTHER CLASSES' RESERVATIONS that this request can never use: their
    # memory (never lent) and the CPU of those that do not lend. Waiting
    # could not end, so it is a refusal, naming both figures and the share
    # reserved for others.
    var cpuNeverLent, reservedMemory: uint64
    daemon.reservedElsewhere(className, cpuNeverLent, reservedMemory)
    let cpuRoom = uint64(daemon.oversubscribed(machine.cpuSlots.value))
    if cpuNeverLent > 0'u64 and
        uint64(resources.cpu.value) + cpuNeverLent > cpuRoom:
      reason = "lease request exceeds what other classes' reservations " &
        "leave of the machine CPU budget: " & machine.id & " (requested " &
        milliCpuText(resources.cpu) & ", budget " &
        milliCpuText(milliCpu(uint32(cpuRoom))) & " of which " &
        $cpuNeverLent & "m is reserved for other classes and not lent" &
        (if className.len > 0: "; class " & className else: "; no class") &
        ")"
      return false
    if reservedMemory > 0'u64 and
        resources.memory.value + reservedMemory > machine.memoryBytes.value:
      reason = "lease request exceeds what other classes' reservations " &
        "leave of the machine memory budget: " & machine.id &
        " (requested " & humanBytes(resources.memory.value) & ", budget " &
        humanBytes(machine.memoryBytes.value) & " of which " &
        humanBytes(reservedMemory) & " is reserved for other classes" &
        (if className.len > 0: "; class " & className else: "; no class") &
        ")"
      return false
  if resources.ioSlots(machine.ioSlots) > machine.ioSlots:
    # REACHED ONLY BY A MACHINE WITH NO IO BUDGET AT ALL: `ioSlots` maps an
    # exclusive request to the cap ITSELF and a heavy one to a single slot,
    # so the demand can exceed nothing but a cap of zero. The reason says the
    # budget is zero for that reason -- a reader who is not told cannot tell
    # this from a request that was simply too large.
    reason = "lease request exceeds machine IO budget: " & machine.id &
        " (requested " &
        countText(resources.ioSlots(machine.ioSlots), "slot") & ", budget " &
        countText(machine.ioSlots, "slot") & ")"
    return false
  for demand in resources.namedPools:
    if demand.units == 0:
      # NAMED, like every other scope here: the loop walks each pool the
      # request declares, and a reason that named none of them leaves the
      # reader unable to tell which demand is at fault.
      reason = "named-pool demand must be non-zero: " & demand.name
      return false
    # `owner`'s view of the pool: the host-wide figure, or what that owner's
    # own sessions declared (`poolCapFor`).
    let cap = daemon.config.poolCapFor(owner, demand.name)
    if cap == 0:
      # ITS OWN CLAUSE, because the remedy is a different one. A cap of zero
      # means NOTHING SIZES THE POOL -- neither the host file's `[pools]`,
      # nor a `--pool` flag, nor an open session of this owner declares it -- so
      # the fix is to name it in one of the three. `budget 0 units` would
      # read as a budget somebody set to zero on purpose and send the reader
      # to edit a number that does not exist.
      reason = "lease request exceeds named-pool budget: " & demand.name &
          " (requested " & countText(demand.units, "unit") &
          ", no layer sizes this pool)"
      return false
    if demand.units > cap:
      reason = "lease request exceeds named-pool budget: " & demand.name &
          " (requested " & countText(demand.units, "unit") & ", budget " &
          countText(cap, "unit") & ")"
      return false
  true

proc refusedByText(daemon: RunQuotaDaemon): string =
  ## WHO REFUSED, in the `detail` of every denial `possible` produces --
  ## every budget one, which the specification requires, and the
  ## unknown-machine one beside them, which it permits: that refusal is
  ## decided by the same static check, and which daemon's topology lacks the
  ## machine is the same fact a reader needs.
  ##
  ## ONE runquotad SERVES THE WHOLE HOST, so the daemon that refused a lease
  ## is routinely another checkout's, started by somebody else with a budget
  ## this workspace never set -- and the remedy differs by whose it is.
  ## Establishing it otherwise means finding the process and reading its
  ## command line, which is what a refused user had to do before denials
  ## carried their amounts.
  ##
  ## UNCONDITIONAL, and not only when the client did not start this daemon. A
  ## daemon cannot know who started it: nothing on the wire says so, and
  ## `Hello` carries the client's identity rather than its intentions. The
  ## distinction is the client's to draw, and suppressing the identity here
  ## would need every client to draw it. It costs one clause on a message
  ## that is already a failure.
  ##
  ## It points at `topology` rather than restating where the budget came
  ## from, because that subject already reports `host_config.source` and
  ## `pinned_by_flags`. The pid is always there -- it is the `daemonId` the
  ## handshake already carries -- and the path is dropped when the platform
  ## would not report this daemon's own executable.
  result = "refused by runquotad pid " & $daemon.config.daemonId
  if daemon.config.daemonPath.len > 0:
    result.add(" at " & daemon.config.daemonPath)
  result.add("; one runquotad serves the whole host, so this may be another " &
    "workspace's daemon and another workspace's budget -- " &
    "`runquota topology --json` reports the budget in force and where it " &
    "came from")

proc readDeterministicPressureRaw(daemon: var RunQuotaDaemon;
                                  raw: var string): bool =
  # Cache the deterministic pressure file by (path, mtime, size) so the
  # admission hot path can skip readFile() when the file is unchanged.
  # getFileInfo is much cheaper than readFile and avoids touching disk pages.
  let path = daemon.config.pressureFile
  if path.len == 0 or not fileExists(path):
    daemon.pressureFileCache = PressureFileCache(
      path: "", mtimeUnix: 0, sizeBytes: 0, raw: ""
    )
    return false
  var info: FileInfo
  try:
    info = getFileInfo(path)
  except OSError:
    return false
  let mtimeUnix = info.lastWriteTime.toUnix()
  let sizeBytes = info.size
  if daemon.pressureFileCache.path == path and
      daemon.pressureFileCache.mtimeUnix == mtimeUnix and
      daemon.pressureFileCache.sizeBytes == sizeBytes:
    raw = daemon.pressureFileCache.raw
    return true
  let contents =
    try:
      readFile(path).strip().toLowerAscii()
    except IOError, OSError:
      return false
  daemon.pressureFileCache = PressureFileCache(
    path: path, mtimeUnix: mtimeUnix, sizeBytes: sizeBytes, raw: contents
  )
  raw = contents
  true

proc configuredPressureSample(daemon: var RunQuotaDaemon): HostMemoryPressureSample =
  case daemon.config.pressureSource
  of pressureSourceHost:
    when defined(windows):
      # Windows: route host pressure through GlobalMemoryStatusEx-backed sampler.
      sampleWindowsMemoryPressure(daemon.config.pressureRequired)
    else:
      # Linux and macOS judge memory-heavy requests by the fit rule
      # (`hostFitRuleApplies`), which never comes here; this arm answers
      # only for a platform with no host backend at all.
      unavailablePressureSample("host", daemon.config.pressureRequired,
        "no host memory backend on this platform")
  of pressureSourceUnavailable:
    unavailablePressureSample("configured-unavailable",
        daemon.config.pressureRequired)
  of pressureSourceDeterministicFile:
    var raw = ""
    if not daemon.readDeterministicPressureRaw(raw):
      return unavailablePressureSample(
        "deterministic-file",
        daemon.config.pressureRequired,
        "pressure file is missing"
      )
    case raw
    of "low", "normal", "ok":
      lowPressureSample("deterministic-file", daemon.config.pressureRequired)
    of "warning", "warn":
      HostMemoryPressureSample(
        level: pressureWarning,
        available: true,
        required: daemon.config.pressureRequired,
        source: "deterministic-file",
        diagnostic: diagnostic(diagDenied, "host memory pressure is warning", "deterministic pressure file")
      )
    of "critical", "crit":
      HostMemoryPressureSample(
        level: pressureCritical,
        available: true,
        required: daemon.config.pressureRequired,
        source: "deterministic-file",
        diagnostic: diagnostic(diagDenied, "host memory pressure is critical", "deterministic pressure file")
      )
    of "unavailable", "missing":
      unavailablePressureSample("deterministic-file",
          daemon.config.pressureRequired, "deterministic unavailable")
    else:
      unavailablePressureSample("deterministic-file",
          daemon.config.pressureRequired, "unknown level: " & raw)

proc heldLeaseMemory(daemon: RunQuotaDaemon): seq[HeldLeaseMemory] =
  ## The leases whose reservation may be partly untouched: resource-active
  ## top-level host leases with memory (a sub-lease is carved from its
  ## parent's charge). Inside a pass, the leases this pass granted are left
  ## out: `grantedBytes` already takes them off the sample. A lease counts
  ## its child once it has reported one (`LeaseRunning` records it); before
  ## that it has used nothing. One of an earlier daemon run (no grant number)
  ## is left out: this run does not know its age.
  let since =
    if daemon.memoryPass.active: daemon.memoryPass.startGrantSeq
    else: high(uint64)
  let now = monoMillis()
  for id, lease in daemon.leases.pairs:
    if lease.state.isResourceActive and lease.parentLeaseId == 0'u64 and
        lease.grantSeq > 0'u64 and lease.grantSeq <= since and
        lease.resources.resolvedMachineId() == DefaultMachineId and
        lease.resources.memory.value > 0'u64:
      result.add(HeldLeaseMemory(leaseId: id,
        reservedBytes: lease.resources.memory.value,
        childPid: lease.childProcessId,
        old: now - lease.grantedAtMillis >= UntouchedYoungMillis))

proc passMemorySample(daemon: var RunQuotaDaemon): HostAvailableMemorySample =
  ## The sample a memory-heavy grant decision is judged by. Within an
  ## admission pass it is taken once, by the first decision that needs it,
  ## and reused by the rest of the pass (the grants it made are taken off it
  ## in `judgeMemoryFit`); outside a pass every call samples. Nothing samples
  ## between decisions.
  if daemon.memoryPass.active and daemon.memoryPass.sampled:
    return daemon.memoryPass.sample
  result = sampleHostMemory(daemon.memoryProcRoot)
  # WITH THE SAMPLE, AND ONLY WITH IT: the held leases' reserved but not
  # yet used memory, which the sample counts as free (`untouched_memory`).
  # A pass that reads no sample reads no process tree either.
  daemon.lastUntouched =
    if result.ok:
      untouchedMemory(daemon.heldLeaseMemory(), daemon.memoryProcRoot,
        daemon.memoryCgroupFs)
    else: UntouchedMemory()
  if result.ok and result.totalBytes > 0'u64:
    # The newest total: a VM's memory can be resized under the daemon. A
    # smaller one is re-checked against the queue at the end of the pass.
    if daemon.hostMemoryTotalBytes > 0'u64 and
        result.totalBytes < daemon.hostMemoryTotalBytes:
      daemon.memoryTotalShrunk = true
    daemon.hostMemoryTotalBytes = result.totalBytes
  inc daemon.memorySamples
  daemon.lastMemorySample = result
  daemon.lastMemorySampleMillis = max(1'i64, monoMillis())
  daemon.lastMemorySampleUnixMillis = int64(epochTime() * 1000.0)
  if daemon.memoryPass.active:
    daemon.memoryPass.sampled = true
    daemon.memoryPass.sample = result

proc noteGrantInPass(daemon: var RunQuotaDaemon; memoryBytes: uint64) =
  ## A lease this pass granted: its tree has not started, so a sample taken
  ## in this pass still counts its memory as available.
  if daemon.memoryPass.active:
    let total = daemon.memoryPass.grantedBytes
    daemon.memoryPass.grantedBytes =
      if total > high(uint64) - memoryBytes: high(uint64)
      else: total + memoryBytes

proc configuredPressureAvailable(daemon: var RunQuotaDaemon): bool =
  case daemon.config.pressureSource
  of pressureSourceHost:
    when defined(macosx) or defined(windows) or defined(linux):
      true
    else:
      false
  of pressureSourceUnavailable:
    false
  of pressureSourceDeterministicFile:
    var raw = ""
    if not daemon.readDeterministicPressureRaw(raw):
      return false
    raw in ["low", "normal", "ok", "warning", "warn", "critical", "crit"]

proc setAsideText(daemon: RunQuotaDaemon): string =
  ## "lease 12 (8.00 GiB), lease 15 (3.00 GiB) and one floor of 2.00 GiB":
  ## what a light request held by the set-aside waits behind.
  var parts: seq[string] = @[]
  for id, bytes in daemon.memoryPass.setAsideFor.pairs:
    parts.add("lease " & $id & " (" & gib(bytes) & ")")
  parts.join(", ") & " and one floor of " &
    gib(daemon.memoryPass.setAsideFloorBytes)

proc hostMemoryAllows(daemon: var RunQuotaDaemon; leaseId: uint64;
                      resources: ResourceVector;
                      withinReservation = false): bool =
  ## THE MEMORY-HEAVY GRANT RULE, asked only of a request the ledger would
  ## grant now (`tryPromoteQueued` calls it after `fitsNow` or a reclaim
  ## width, never before): that is the grant decision the spec charges one
  ## sample to. A request that waits for the budget reads nothing, however
  ## many passes it waits through. A request held here is recorded in the
  ## pass (`memoryPass.held`), so its waiting diagnostic is this decision's
  ## and costs no second read.
  ##
  ## STARVATION (`computeSetAside`, before the grants): memory set aside for
  ## starved memory-heavy requests is taken off every judgement in the pass
  ## -- a request below the threshold too, which then reads the sample
  ## already taken -- except a request's own share. Otherwise lighter
  ## requests could keep taking the memory it waits for.
  ##
  ## `withinReservation`: a grant within its class's reservation (the
  ## reserved pass) is not held by a set-aside.
  if not daemon.hostFitRuleApplies():
    return true
  if resources.memory.value < daemon.config.memoryPressureHeavyBytes.value:
    # A light request reads nothing, unless memory is set aside in this pass
    # (and then the sample is already read).
    if daemon.memoryPass.setAsideBytes == 0'u64 or withinReservation:
      return true
    # ONE MAX-WAIT OF HOLDING IN ALL: once set-asides have held it that
    # long, whichever leases and requests they were for, it is judged
    # against the sample alone. New leases granted while a set-aside stands
    # (a class's, within its reservation) start fresh cures of their own,
    # and would otherwise chain the hold.
    let now = monoMillis()
    let maxWait = daemon.config.admissionMaxWaitMillis
    var row = daemon.leases.getOrDefault(leaseId)
    let heldTooLong = row.heldBySetAsideSinceMillis > 0'i64 and
      maxWait > 0 and now - row.heldBySetAsideSinceMillis >= maxWait
    let light =
      if heldTooLong:
        judgeLightFit(daemon.memoryPass.sample, resources.memory.value,
          daemon.memoryPass.grantedBytes, 0'u64, "", heldTooLong = true,
          untouched = daemon.lastUntouched)
      else:
        judgeLightFit(daemon.memoryPass.sample, resources.memory.value,
          daemon.memoryPass.grantedBytes, daemon.memoryPass.setAsideBytes,
          daemon.setAsideText(), untouched = daemon.lastUntouched)
    if light.allowed:
      return true
    if row.heldBySetAsideSinceMillis == 0'i64 and
        daemon.leases.hasKey(leaseId):
      row.heldBySetAsideSinceMillis = max(1'i64, now)
      daemon.leases[leaseId] = row
    daemon.memoryPass.held[leaseId] = diagnostic(diagDenied,
      "waiting on host memory", light.detail)
    return false
  let memory = daemon.passMemorySample()
  if not memory.ok:
    # The figures could not be read: an unavailable signal, judged as every
    # unavailable pressure signal is.
    if daemon.config.pressureRequired:
      daemon.memoryPass.held[leaseId] = diagnostic(
        diagDenied,
        "waiting on host memory pressure",
        "required memory-pressure signal unavailable from " &
          memory.source & ": " & memory.detail
      )
      return false
    return true
  let own = daemon.memoryPass.setAsideFor.getOrDefault(leaseId, 0'u64)
  # The OTHER requests' memory set aside that this one is judged against.
  # The floor is not among it: this request's own judgement adds the floor
  # once (one floor for all). A request that is itself set aside is judged
  # against the shares of set-aside requests THIS PASS HAS ALREADY REACHED
  # (and held), never those it has not: the table's order is the set-aside
  # order computed before the grants, and the pass's own order can differ
  # (fair shares re-rank owners after each grant, and the reserved pass
  # changes the loads), so a request the pass reaches first must not wait
  # on one it reaches later. Any other request is judged against every
  # share.
  var others = 0'u64
  if not withinReservation:
    for id, share in daemon.memoryPass.setAsideFor.pairs:
      if id == leaseId:
        continue
      if own > 0'u64 and id notin daemon.memoryPass.reached:
        continue
      others = if others > high(uint64) - share: high(uint64)
               else: others + share
  let verdict = judgeMemoryFit(memory, resources.memory.value,
    daemon.memoryPass.grantedBytes, daemon.config.memoryFloorBytes,
    daemon.config.memoryWarningPct, daemon.config.memoryCriticalPct,
    others, untouched = daemon.lastUntouched)
  if verdict.allowed:
    # It is granted next (every caller grants on true): its share of the
    # set-aside becomes a grant of the pass instead.
    if own > 0'u64:
      daemon.memoryPass.setAsideFor.del(leaseId)
      if daemon.memoryPass.setAsideFor.len == 0:
        daemon.memoryPass.setAsideBytes = 0'u64
        daemon.memoryPass.setAsideFloorBytes = 0'u64
      else:
        daemon.memoryPass.setAsideBytes -= min(own,
          daemon.memoryPass.setAsideBytes)
    return true
  daemon.memoryPass.held[leaseId] = diagnostic(diagDenied,
    "waiting on host memory", verdict.detail)
  false

proc pressureAllows(daemon: var RunQuotaDaemon; resources: ResourceVector;
                    diagOut: var Diagnostic): bool =
  if resources.memory.value < daemon.config.memoryPressureHeavyBytes.value:
    diagOut = okDiagnostic()
    return true
  if daemon.hostFitRuleApplies():
    # Judged by `hostMemoryAllows`, once the ledger would grant the request.
    diagOut = okDiagnostic()
    return true
  let sample = daemon.configuredPressureSample()
  if not sample.available:
    if daemon.config.pressureRequired:
      diagOut = diagnostic(
        diagDenied,
        "waiting on host memory pressure",
        "required memory-pressure signal unavailable from " & sample.source &
        ": " &
          sample.diagnostic.detail
      )
      return false
    diagOut = okDiagnostic()
    return true
  case sample.level
  of pressureWarning, pressureCritical:
    diagOut = diagnostic(
      diagDenied,
      "waiting on host memory pressure",
      "pressure=" & $sample.level & " source=" & sample.source
    )
    false
  else:
    diagOut = okDiagnostic()
    true

proc fitsNow(daemon: RunQuotaDaemon; resources: ResourceVector;
             owner: string; judgeCpu = true; className = ""): bool =
  ## Whether `resources` fit the ledger now, for `owner`'s pools. With
  ## `judgeCpu = false` every dimension but CPU is judged: the question
  ## asked for a request whose CPU is decided elsewhere (a reclaimed grant,
  ## which is admitted against predicted CPU; a narrowing, which is what
  ## frees CPU). Leaving CPU out matters, not only `resources.cpu = 0`: a
  ## ledger already above its CPU budget (a reclaimed grant is charged to
  ## it) would otherwise read as "memory, IO or a pool does not fit" when
  ## nothing but CPU is short.
  var machine: MachineCapacity
  if not daemon.machineFor(resources.resolvedMachineId(), machine):
    return false
  let group = daemon.cpuShareGroupFor(machine)
  let usage = daemon.machineUsage.getOrDefault(machine.id, MachineUsage())
  let usedSharedCpu = daemon.cpuShareGroupUsage.getOrDefault(group.id, 0'u32)
  # THE CPU BUDGETS WITH THE OVERSUBSCRIPTION TARGET, AND WHAT OTHER
  # CLASSES' RESERVATIONS KEEP (`protectedFrom`), on the local machine.
  var protectedCpu, protectedMemory: uint64
  if machine.id == DefaultMachineId:
    daemon.protectedFrom(className, protectedCpu, protectedMemory)
  if judgeCpu and uint64(usage.cpu) + uint64(resources.cpu.value) +
      protectedCpu > uint64(daemon.oversubscribed(machine.cpuSlots.value)):
    return false
  if judgeCpu and uint64(usedSharedCpu) + uint64(resources.cpu.value) +
      protectedCpu > uint64(daemon.oversubscribed(group.cpuSlots.value)):
    return false
  if usage.memory + resources.memory.value + protectedMemory >
      machine.memoryBytes.value:
    return false
  if usage.ioSlots + resources.ioSlots(machine.ioSlots) > machine.ioSlots:
    return false
  for demand in resources.namedPools:
    let cap = daemon.config.poolCapFor(owner, demand.name)
    let used = daemon.poolUsedBy(owner, demand.name)
    if used + demand.units > cap:
      return false
  true

proc minimumResources(lease: LeaseRow): ResourceVector

proc budgetCapRoomFor(daemon: RunQuotaDaemon; lease: LeaseRow;
                      room, budget: var uint64): uint64

proc heldStillQueued(daemon: RunQuotaDaemon): bool =
  ## Whether the held request (`backfillHeldId`) is still waiting: a hold
  ## whose request was granted, refused or withdrawn after the pass that
  ## held it is shown nowhere (`status`, the queue diagnostics).
  daemon.backfillHeldId != 0'u64 and daemon.backfillHeldId in daemon.leases and
    daemon.leases[daemon.backfillHeldId].state == leaseStateQueued

proc fitsBackfillRoom(daemon: RunQuotaDaemon; resources: ResourceVector;
                      owner: string): bool =
  ## Whether a request behind the held request (`backfillHeldId`) may take
  ## `resources` without delaying it. Two limits, on each dimension the
  ## held request asks for (the `starvation` rule since 2026-12-09):
  ##
  ## * THE ALLOWANCE: what was free when the hold began, less every grant
  ##   made past it since, never given back. Capacity freed while the
  ##   request is held is collected for it, never backfilled.
  ## * THE ROOM: the budget, less everything other classes' reservations
  ##   can keep from the held request (all their memory, all their CPU: a
  ##   lending class takes its CPU back when it asks), less the held
  ##   request's minimum, less what the leases granted past the hold still
  ##   hold. So once the leases that held the capacity when it was held
  ##   have ended, it fits.
  ##
  ## CPU is judged on the held request's machine and on its shared CPU
  ## group, which other machines may share; memory and I/O slots on its
  ## machine; named pools for its owner. Anything else is not limited.
  ## With no hold, or a held request that is no longer queued, everything
  ## fits.
  let heldId = daemon.backfillHeldId
  if heldId == 0'u64 or heldId notin daemon.leases:
    return true
  let held = daemon.leases[heldId]
  if held.state != leaseStateQueued:
    return true
  var need = held.minimumResources()
  # A held request that waits for ROOM FOR ITS MEMORY CAP needs that room,
  # not only its reservation (`budgetCapRoomFor`): backfill counted against
  # the reservation alone could keep the room from ever forming.
  var heldRoom, heldBudget: uint64
  let roomNeeded = daemon.budgetCapRoomFor(held, heldRoom, heldBudget)
  if roomNeeded > need.memory.value:
    need.memory = bytes(roomNeeded)
  let heldOwner = ownerKeyOf(held.peer)
  var heldMachine, machine: MachineCapacity
  if not daemon.machineFor(need.resolvedMachineId(), heldMachine):
    return true
  let heldGroup = daemon.cpuShareGroupFor(heldMachine)
  let hasMachine = daemon.machineFor(resources.resolvedMachineId(), machine)
  let sameMachine = hasMachine and machine.id == heldMachine.id
  let sameGroup = hasMachine and
    daemon.cpuShareGroupFor(machine).id == heldGroup.id
  # What the leases granted past the hold still hold.
  var pastMachineCpu, pastGroupCpu, pastMemory, pastIo: uint64
  var pastPools = initTable[string, uint64]()
  for id in daemon.backfillGrantedPast:
    if id notin daemon.leases:
      continue
    let past = daemon.leases[id]
    if not isResourceActive(past.state):
      continue
    var pastOn: MachineCapacity
    if daemon.machineFor(past.resources.resolvedMachineId(), pastOn):
      if pastOn.id == heldMachine.id:
        pastMachineCpu += uint64(past.resources.cpu.value)
        pastMemory += past.resources.memory.value
        pastIo += uint64(past.resources.ioSlots(heldMachine.ioSlots))
      if daemon.cpuShareGroupFor(pastOn).id == heldGroup.id:
        pastGroupCpu += uint64(past.resources.cpu.value)
    if ownerKeyOf(past.peer) == heldOwner:
      for demand in past.resources.namedPools:
        pastPools[demand.name] = pastPools.getOrDefault(demand.name, 0'u64) +
          uint64(demand.units)
  # Saturating: a room the minimum and the past grants already fill reads
  # as none, never as a wrap.
  proc room(budget, kept, needed, taken: uint64): uint64 =
    let used = kept + needed + taken
    if used >= budget: 0'u64 else: budget - used
  var keptCpu, keptMemory: uint64
  if heldMachine.id == DefaultMachineId:
    for name, reservation in daemon.config.reservations.pairs:
      if name != held.className:
        keptCpu += reservation.cpuMilli
        keptMemory += reservation.memoryBytes
  let askCpu = uint64(resources.cpu.value)
  if need.cpu.value > 0'u32 and askCpu > 0'u64 and (sameMachine or sameGroup):
    if sameMachine and askCpu > room(
        uint64(daemon.oversubscribed(heldMachine.cpuSlots.value)), keptCpu,
        uint64(need.cpu.value), pastMachineCpu):
      return false
    if askCpu > room(uint64(daemon.oversubscribed(heldGroup.cpuSlots.value)),
        keptCpu, uint64(need.cpu.value), pastGroupCpu):
      return false
    if askCpu > daemon.backfillAllowanceCpu:
      return false
  if sameMachine:
    if need.memory.value > 0'u64 and resources.memory.value > 0'u64:
      if resources.memory.value > room(heldMachine.memoryBytes.value,
          keptMemory, need.memory.value, pastMemory):
        return false
      if resources.memory.value > daemon.backfillAllowanceMemory:
        return false
    let needIo = need.ioSlots(heldMachine.ioSlots)
    let askIo = uint64(resources.ioSlots(heldMachine.ioSlots))
    if needIo > 0'u32 and askIo > 0'u64:
      if askIo > room(uint64(heldMachine.ioSlots), 0'u64, uint64(needIo),
          pastIo):
        return false
      if askIo > daemon.backfillAllowanceIo:
        return false
  if owner == heldOwner:
    for demand in need.namedPools:
      let cap = uint64(daemon.config.poolCapFor(heldOwner, demand.name))
      var asked = 0'u64
      for other in resources.namedPools:
        if other.name == demand.name:
          asked += uint64(other.units)
      if asked > room(cap, 0'u64, uint64(demand.units),
          pastPools.getOrDefault(demand.name, 0'u64)):
        return false
  true

const
  SmallJobCpuMilli* = 4000'u32
  SmallJobMemoryBytes* = 8'u64 * 1024'u64 * 1024'u64 * 1024'u64
  SmallJobMillis* = 600_000'u64
  SmallJobKnownRuns* = 3
    ## `admission.small-jobs-pass`: what counts as a small job, how long it
    ## may be known to run, and how many remembered runs make that known.

proc heldFitsBeside(daemon: RunQuotaDaemon; ending: HashSet[uint64];
                    cpuMilli = 0'u64; memoryBytes = 0'u64): bool =
  ## Whether the held request would fit once the leases in `ending` have
  ## ended, with `cpuMilli` and `memoryBytes` taken besides. Every other
  ## lease counts as staying, and so does one in `ending` that has run for
  ## longer than `SmallJobMillis` or lost its supervisor: nothing says any
  ## more that it ends soon. Additions only, so nothing can wrap.
  let held = daemon.leases[daemon.backfillHeldId]
  var need = held.minimumResources()
  # As in `fitsBackfillRoom`: a first run is held until there is room for
  # its memory cap, not only for its reservation.
  var heldRoom, heldBudget: uint64
  need.memory = bytes(max(need.memory.value,
    daemon.budgetCapRoomFor(held, heldRoom, heldBudget)))
  var machine: MachineCapacity
  if not daemon.machineFor(need.resolvedMachineId(), machine):
    return false
  let group = daemon.cpuShareGroupFor(machine)
  var freedCpu, freedGroupCpu, freedMemory: uint64
  let now = monoMillis()
  for id in ending:
    if id notin daemon.leases or
        not isResourceActive(daemon.leases[id].state) or
        daemon.leases[id].state == leaseStateSupervisorLost or
        now - daemon.leases[id].grantedAtMillis > int64(SmallJobMillis):
      continue
    let lease = daemon.leases[id].resources
    var leaseOn: MachineCapacity
    if not daemon.machineFor(lease.resolvedMachineId(), leaseOn):
      continue
    if leaseOn.id == machine.id:
      freedCpu += uint64(lease.cpu.value)
      freedMemory += lease.memory.value
    if daemon.cpuShareGroupFor(leaseOn).id == group.id:
      freedGroupCpu += uint64(lease.cpu.value)
  var protectedCpu, protectedMemory: uint64
  if machine.id == DefaultMachineId:
    daemon.protectedFrom(held.className, protectedCpu, protectedMemory)
  let usage = daemon.machineUsage.getOrDefault(machine.id, MachineUsage())
  let groupCpu = uint64(daemon.cpuShareGroupUsage.getOrDefault(group.id, 0'u32))
  let takenCpu = cpuMilli + uint64(need.cpu.value) + protectedCpu
  uint64(usage.cpu) + takenCpu <=
      uint64(daemon.oversubscribed(machine.cpuSlots.value)) + freedCpu and
    groupCpu + takenCpu <=
      uint64(daemon.oversubscribed(group.cpuSlots.value)) + freedGroupCpu and
    usage.memory + memoryBytes + need.memory.value + protectedMemory <=
      machine.memoryBytes.value + freedMemory

proc noteHeldTurn(daemon: var RunQuotaDaemon) =
  ## THE HELD REQUEST'S TURN comes once it would fit if only the small jobs
  ## granted past it (`smallJobsGranted`) ended. Remembered with those jobs,
  ## per request and for as long as it waits: a hold that moves to another
  ## request and back does not make it forget.
  let id = daemon.backfillHeldId
  if not daemon.config.smallJobsPass or id notin daemon.leases or
      daemon.leases[id].state != leaseStateQueued or id in daemon.heldTurns:
    return
  if daemon.heldFitsBeside(daemon.smallJobsGranted):
    daemon.heldTurns[id] = daemon.smallJobsGranted

proc pruneSmallJobs(daemon: var RunQuotaDaemon) =
  ## Forget the small jobs that have ended and the turns of requests that no
  ## longer wait.
  var ended: seq[uint64]
  for id in daemon.smallJobsGranted:
    if id notin daemon.leases or not isResourceActive(daemon.leases[id].state):
      ended.add(id)
  for id in ended: daemon.smallJobsGranted.excl(id)
  ended.setLen(0)
  for id in daemon.heldTurns.keys:
    if id notin daemon.leases or daemon.leases[id].state != leaseStateQueued:
      ended.add(id)
  for id in ended: daemon.heldTurns.del(id)

proc refreshIoPressure(daemon: var RunQuotaDaemon; now: int64)

proc smallJobsDiskHold(daemon: RunQuotaDaemon): string =
  ## Why no small job passes a held request on account of the disk, or "".
  ## Another job on a disk that is the bottleneck makes everything on the
  ## host slower, WHATEVER ITS I/O CLASS: a class is declared or learned, and
  ## most requests have neither. So one passes only with a reading, and one
  ## below `admission.io-pressure-low`, the threshold under which the I/O
  ## gate would open again.
  if not daemon.config.ioPressureOn:
    "the io-pressure measurement is off"
  elif not daemon.ioPressure.read:
    "the disk's I/O pressure has not been read yet"
  elif not daemon.ioPressure.lastSample.available:
    "the disk's I/O pressure cannot be read: " &
      daemon.ioPressure.lastSample.detail
  elif daemon.ioPressure.lastSample.someAvg10Pct >=
      daemon.config.ioPressureLowPct:
    "the disk is busy: I/O pressure " &
      $daemon.ioPressure.lastSample.someAvg10Pct & "%, not below " &
      $daemon.config.ioPressureLowPct & "%"
  else:
    ""

proc commandLongNow(daemon: RunQuotaDaemon; lease: LeaseRow; now: int64): bool =
  ## Whether a run of `lease`'s command has been going for longer than
  ## `SmallJobMillis` at this moment. It is in no record yet, and the next
  ## one may be like it: one stats key can stand for very different work. A
  ## lease that lost its supervisor has lost its session too, and is matched
  ## by the key alone. One of an earlier daemon run carries no key.
  if lease.commandStatsId.len == 0:
    return false
  let scope = daemon.sessions[lease.sessionId.value].sessionScope()
  for other in daemon.leases.values:
    if other.state.isResourceActive and other.parentLeaseId == 0'u64 and
        other.commandStatsId == lease.commandStatsId and
        now - other.grantedAtMillis > int64(SmallJobMillis) and
        (other.sessionId.value notin daemon.sessions or
         daemon.sessions[other.sessionId.value].sessionScope() == scope):
      return true

proc smallJobMayPass(daemon: var RunQuotaDaemon; lease: LeaseRow;
                     minimum: ResourceVector): bool =
  ## `admission.small-jobs-pass`: whether `lease`, which the free capacity
  ## fits but the held request's backfill limits refuse, may be granted past
  ## it all the same. It must be small, on the held request's machine, and
  ## end within `SmallJobMillis`: by its stated time limit, or known from its
  ## record. A range whose memory grows with
  ## its width (`memoryPerSlotBytes`) is judged small at no single figure,
  ## and does not pass.
  ##
  ## THE HELD REQUEST KEEPS ITS TURN (`noteHeldTurn`). Once it has come, a
  ## small job is granted only if the held request would fit beside it AND
  ## beside everything else that runs, apart from the small jobs granted
  ## before the turn. Judged alone, each of two overlapping jobs could leave
  ## it room and both together none, and such jobs could follow one another
  ## for ever. A lease granted within the ordinary limits counts as staying:
  ## nothing says that it ends soon.
  if not daemon.config.smallJobsPass or
      minimum.cpu.value > SmallJobCpuMilli or
      minimum.memory.value > SmallJobMemoryBytes or
      (lease.memoryPerSlotBytes > 0'u64 and
        lease.cpuPreferredMilli > lease.cpuMinMilli) or
      minimum.namedPools.len > 0 or
      lease.sessionId.value notin daemon.sessions or
      daemon.backfillHeldId notin daemon.leases:
    return false
  let held = daemon.leases[daemon.backfillHeldId]
  var machine: MachineCapacity
  if held.state != leaseStateQueued or
      held.resources.resolvedMachineId() != minimum.resolvedMachineId() or
      not daemon.machineFor(minimum.resolvedMachineId(), machine) or
      minimum.ioSlots(machine.ioSlots) > 0'u32:
    return false
  # SHORT: its client ends it in time, or its command is known to end so. A
  # limit above the bound says nothing against a record of shorter runs.
  if lease.timeLimitMillis == 0'u64 or
      lease.timeLimitMillis > uint64(SmallJobMillis):
    let key = estimateTableKey(
      daemon.sessions[lease.sessionId.value].sessionScope(),
      lease.commandStatsId)
    if lease.commandStatsId.len == 0 or key notin daemon.cpuEstimates or
        not daemon.cpuEstimates[key].knownToEndWithin(minimum.cpu.value,
          SmallJobMillis, SmallJobKnownRuns):
      return false
    if daemon.commandLongNow(lease, monoMillis()):
      return false
  daemon.refreshIoPressure(monoMillis())
  if daemon.smallJobsDiskHold().len > 0:
    return false
  daemon.noteHeldTurn()
  if held.id.value notin daemon.heldTurns:
    return true
  daemon.heldFitsBeside(daemon.heldTurns[held.id.value],
    uint64(minimum.cpu.value), minimum.memory.value)

proc clearBackfillHold(daemon: var RunQuotaDaemon) =
  daemon.backfillHeldId = 0'u64
  daemon.backfillGrantedPast.clear()
  daemon.backfillAllowanceCpu = 0'u64
  daemon.backfillAllowanceMemory = 0'u64
  daemon.backfillAllowanceIo = 0'u64
  daemon.backfillHeldSinceMillis = 0'i64
  daemon.backfillHeldSinceUnixMillis = 0'i64

proc heldMachineFree(daemon: RunQuotaDaemon; held: LeaseRow;
                     machine: var MachineCapacity;
                     cpu, memory, io: var uint64): bool =
  ## What `held`'s machine has free now, less what other classes'
  ## reservations keep from it: CPU on the machine and on its shared CPU
  ## group (the smaller), memory and I/O slots on the machine. False when
  ## its machine is unknown.
  if not daemon.machineFor(held.resources.resolvedMachineId(), machine):
    return false
  var protectedCpu, protectedMemory: uint64
  if machine.id == DefaultMachineId:
    daemon.protectedFrom(held.className, protectedCpu, protectedMemory)
  let usage = daemon.machineUsage.getOrDefault(machine.id, MachineUsage())
  let group = daemon.cpuShareGroupFor(machine)
  let usedGroup = uint64(daemon.cpuShareGroupUsage.getOrDefault(group.id,
    0'u32))
  proc left(budget, used: uint64): uint64 =
    if used >= budget: 0'u64 else: budget - used
  cpu = min(
    left(uint64(daemon.oversubscribed(machine.cpuSlots.value)),
      uint64(usage.cpu) + protectedCpu),
    left(uint64(daemon.oversubscribed(group.cpuSlots.value)),
      usedGroup + protectedCpu))
  memory = left(machine.memoryBytes.value, usage.memory + protectedMemory)
  io = left(uint64(machine.ioSlots), uint64(usage.ioSlots))
  true

proc snapshotBackfillFree(daemon: var RunQuotaDaemon) =
  ## The free capacity `status` shows beside the allowance, taken at the
  ## end of a pass (`backfillFreeCpu`).
  daemon.backfillFreeCpu = 0'u64
  daemon.backfillFreeMemory = 0'u64
  daemon.backfillFreeIo = 0'u64
  if daemon.backfillHeldId == 0'u64 or
      daemon.backfillHeldId notin daemon.leases:
    return
  var machine: MachineCapacity
  var cpu, memory, io: uint64
  if daemon.heldMachineFree(daemon.leases[daemon.backfillHeldId], machine,
      cpu, memory, io):
    daemon.backfillFreeCpu = cpu
    daemon.backfillFreeMemory = memory
    daemon.backfillFreeIo = io

proc startBackfillHold(daemon: var RunQuotaDaemon; heldId: uint64) =
  ## A request becomes the held request: nothing was granted past it yet,
  ## and its allowance is what its machine has free now (less what other
  ## classes' reservations keep from it now), LESS WHAT WAS RELEASED SINCE
  ## THE LAST PASS. A pass runs on events, so the first pass that sees a
  ## request starved is usually the one a release triggered; that release
  ## happened while it was starved and is collected for it, not backfilled.
  daemon.clearBackfillHold()
  daemon.backfillHeldId = heldId
  daemon.backfillHeldSinceMillis = monoMillis()
  daemon.backfillHeldSinceUnixMillis = int64(epochTime() * 1000.0)
  if heldId notin daemon.leases:
    return
  let held = daemon.leases[heldId]
  var machine: MachineCapacity
  var freeCpu, freeMemory, freeIo: uint64
  if not daemon.heldMachineFree(held, machine, freeCpu, freeMemory, freeIo):
    return
  let usage = daemon.machineUsage.getOrDefault(machine.id, MachineUsage())
  let before = daemon.usageAtLastPass.getOrDefault(machine.id, usage)
  let group = daemon.cpuShareGroupFor(machine)
  let usedGroup = uint64(daemon.cpuShareGroupUsage.getOrDefault(group.id,
    0'u32))
  let groupBefore = daemon.groupUsageAtLastPass.getOrDefault(group.id,
    uint32(usedGroup))
  proc left(budget, used: uint64): uint64 =
    if used >= budget: 0'u64 else: budget - used
  proc released(before, now: uint64): uint64 =
    if before > now: before - now else: 0'u64
  let releasedCpu = max(released(uint64(before.cpu), uint64(usage.cpu)),
    released(uint64(groupBefore), usedGroup))
  daemon.backfillAllowanceCpu = left(freeCpu, releasedCpu)
  daemon.backfillAllowanceMemory = left(freeMemory,
    released(before.memory, usage.memory))
  daemon.backfillAllowanceIo = left(freeIo,
    released(uint64(before.ioSlots), uint64(usage.ioSlots)))

proc chargeBackfill(daemon: var RunQuotaDaemon; id: uint64) =
  ## A lease granted past the hold: it counts against the room while it
  ## holds capacity, and its grant comes off the allowance for good (CPU
  ## when it shares the held request's CPU group, memory and I/O slots
  ## when it is on the held request's machine).
  daemon.backfillGrantedPast.incl(id)
  if id notin daemon.leases or daemon.backfillHeldId notin daemon.leases:
    return
  let granted = daemon.leases[id].resources
  var heldMachine, machine: MachineCapacity
  let heldMachineId =
    daemon.leases[daemon.backfillHeldId].resources.resolvedMachineId()
  if not daemon.machineFor(heldMachineId, heldMachine) or
      not daemon.machineFor(granted.resolvedMachineId(), machine):
    return
  proc less(value, taken: uint64): uint64 =
    if taken >= value: 0'u64 else: value - taken
  if daemon.cpuShareGroupFor(machine).id ==
      daemon.cpuShareGroupFor(heldMachine).id:
    daemon.backfillAllowanceCpu = less(daemon.backfillAllowanceCpu,
      uint64(granted.cpu.value))
  if machine.id == heldMachine.id:
    daemon.backfillAllowanceMemory = less(daemon.backfillAllowanceMemory,
      granted.memory.value)
    daemon.backfillAllowanceIo = less(daemon.backfillAllowanceIo,
      uint64(granted.ioSlots(heldMachine.ioSlots)))

proc freeCpuFor(daemon: RunQuotaDaemon; resources: ResourceVector;
                className = ""): uint32 =
  ## The CPU a lease on `resources`' machine could still be granted now: the
  ## smaller of what the machine's and its shared CPU group's budgets have
  ## left. Saturating, so a ledger that is over its budget (a reload shrank
  ## it under running leases) reads as nothing free, never as a wrap.
  var machine: MachineCapacity
  if not daemon.machineFor(resources.resolvedMachineId(), machine):
    return 0'u32
  let group = daemon.cpuShareGroupFor(machine)
  let usage = daemon.machineUsage.getOrDefault(machine.id, MachineUsage())
  let usedShared = daemon.cpuShareGroupUsage.getOrDefault(group.id, 0'u32)
  var protectedCpu, protectedMemory: uint64
  if machine.id == DefaultMachineId:
    daemon.protectedFrom(className, protectedCpu, protectedMemory)
  let machineCap = uint64(daemon.oversubscribed(machine.cpuSlots.value))
  let groupCap = uint64(daemon.oversubscribed(group.cpuSlots.value))
  let machineUsed = uint64(usage.cpu) + protectedCpu
  let groupUsed = uint64(usedShared) + protectedCpu
  let machineFree =
    if machineCap > machineUsed: machineCap - machineUsed else: 0'u64
  let groupFree = if groupCap > groupUsed: groupCap - groupUsed else: 0'u64
  uint32(min(machineFree, groupFree))

const SlotMilli = 1000'u32
  ## Widths above a range's minimum move in whole slots: a jobserver serves
  ## tokens, and a tool given `-j` or `--test-threads` takes a whole number,
  ## so a fraction of a slot granted above the minimum would be held and
  ## never used.

proc rangedWidth(minimum, preferred, free: uint32): uint32 =
  ## The widest value in `minimum .. preferred` within `free`, moving above
  ## the minimum in whole slots; 0 when not even the minimum fits.
  if minimum > free:
    return 0'u32
  let widest = min(preferred, free)
  if widest == preferred:
    return preferred
  max(minimum, widest - widest mod SlotMilli)

proc minimumResources(lease: LeaseRow): ResourceVector =
  ## What a queued host lease needs in order to be granted at all: its
  ## resources at its minimum width. Fitting, backfill and the starvation
  ## hold are decided on this, so a ranged request is admitted exactly when
  ## a fixed request of its minimum would be.
  result = lease.resources
  if lease.cpuMinMilli > 0'u32:
    result.cpu = milliCpu(lease.cpuMinMilli)

proc slotsOf(milli: uint32): uint64 =
  ## Whole slots a width occupies: a part of a slot counts as one.
  (uint64(milli) + 999'u64) div 1000'u64

proc perSlotTotal(perSlot, slots: uint64): uint64 =
  ## `perSlot` for `slots` slots, saturating: the figure comes off the wire.
  if slots > 0'u64 and perSlot > high(uint64) div slots: high(uint64)
  else: perSlot * slots

proc perSlotRequested(requested: ResourceVector;
                      width: WidthRange): ResourceVector =
  ## A request whose memory is stated PER SLOT (`MemoryPerSlotMinor`) as the
  ## reservation of its MINIMUM width: what it is judged by (`possible`,
  ## fitting, the learned raise), exactly as a fixed request of that width
  ## and that memory would be. The grant reserves more when memory leaves
  ## room for a wider width (`fitMemoryWidth`).
  result = requested
  if width.present and width.memoryPerSlot:
    result.memory = bytes(perSlotTotal(requested.memory.value,
      slotsOf(width.minMilli)))

proc memoryPerSlotOf(msgResources: ResourceVector; width: WidthRange;
                     estimate: ClientEstimate): uint64 =
  ## The per-slot figure a queued lease scales by, or 0. A supplied estimate
  ## is the effective memory exactly as sent (§ Client Estimate And Learned
  ## Estimate, case 1), so it is never scaled.
  if width.present and width.memoryPerSlot and not estimate.supplied:
    msgResources.memory.value
  else: 0'u64

proc memoryForSlots(lease: LeaseRow; slots: uint64): uint64 =
  ## A per-slot lease's memory at `slots` whole slots: the per-slot figure
  ## times the slots, never below the minimum width's effective memory
  ## (which a learned estimate may have raised).
  max(perSlotTotal(lease.memoryPerSlotBytes, slots), lease.memoryMinimumBytes)

proc fitMemoryWidth(daemon: var RunQuotaDaemon; id: uint64;
                    reserved = false): bool =
  ## THE HOST-MEMORY JUDGEMENT OF A GRANT, and for a per-slot request
  ## (`memoryPerSlotBytes`) the memory it is granted: called once the
  ## ledger would grant the request's minimum, in place of
  ## `hostMemoryAllows` on its resources. True means grant it now.
  ##
  ## A request with one memory total is judged on it, as ever. A per-slot
  ## one is fitted against memory AS ITS RANGE IS FITTED AGAINST CPU: the
  ## widest whole-slot width up to its preferred one whose memory the ledger
  ## has room for (with its class's reservation, in the reserved pass), and
  ## then the widest of those the host-memory rule allows, down to the
  ## minimum. The lease reserves that width's memory, and its range is
  ## capped at that width (`cpuPreferredMilli`, `growWantedMilli`): a lease
  ## never runs wider than the memory it holds, and its memory never moves
  ## after the grant.
  var lease = daemon.leases[id]
  if lease.memoryPerSlotBytes == 0'u64:
    return daemon.hostMemoryAllows(id, lease.resources,
      withinReservation = reserved)
  let minimum = lease.minimumResources()
  let owner = ownerKeyOf(lease.peer)
  let lowest = slotsOf(lease.cpuMinMilli)
  let highest = max(lowest, slotsOf(lease.cpuPreferredMilli))
  proc at(slots: uint64): ResourceVector =
    result = minimum
    result.memory = bytes(lease.memoryForSlots(slots))
  proc ledgerFits(daemon: RunQuotaDaemon; slots: uint64): bool =
    let resources = at(slots)
    daemon.fitsNow(resources, owner, judgeCpu = false,
      className = lease.className) and
      (not reserved or daemon.withinReservation(lease.className, resources))
  # The ledger: memory fits monotonically in the width, so the widest that
  # fits is found by bisection. The minimum fits (the caller asked).
  var fits = lowest
  var above = highest + 1'u64
  while above - fits > 1'u64:
    let middle = fits + (above - fits) div 2'u64
    if daemon.ledgerFits(middle): fits = middle
    else: above = middle
  # Host memory: one sample per pass, so stepping down costs arithmetic.
  var slots = fits
  while not daemon.hostMemoryAllows(id, at(slots),
      withinReservation = reserved):
    if slots == lowest:
      return false
    dec slots
  # A wider width it was held at does not make the grant a wait.
  daemon.memoryPass.held.del(id)
  # Re-read: a refusal above may have recorded on the row
  # (`heldBySetAsideSinceMillis`), and the copy taken before is stale.
  lease = daemon.leases[id]
  lease.resources.memory = bytes(lease.memoryForSlots(slots))
  let capped = max(lease.cpuMinMilli,
    uint32(min(uint64(lease.cpuPreferredMilli), slots * 1000'u64)))
  lease.cpuPreferredMilli = capped
  lease.growWantedMilli = min(lease.growWantedMilli, capped)
  daemon.leases[id] = lease
  true

proc earliestQueuedBenchmarkId(daemon: RunQuotaDaemon): uint64 =
  ## The queued benchmark that is next, or 0. It walks every lease, so an
  ## admission pass finds it once (`HostMemoryPass.benchmarkId`) and not once
  ## for each queued request. `values`, not `pairs`: `pairs` copies each row.
  if daemon.memoryPass.active and daemon.memoryPass.benchmarkKnown:
    return daemon.memoryPass.benchmarkId
  var bestPriority = high(int)
  var bestOrder = high(uint64)
  for lease in daemon.leases.values:
    if lease.state == leaseStateQueued and lease.purpose == leasePurposeBenchmark:
      let rank = priorityRank(lease.priority)
      if rank < bestPriority or (rank == bestPriority and lease.queueOrder < bestOrder):
        result = lease.id.value
        bestPriority = rank
        bestOrder = lease.queueOrder

proc hasActiveBenchmark(daemon: RunQuotaDaemon): bool =
  daemon.activeBenchmarkCount > 0'u32

proc benchmarkGateAllows(daemon: RunQuotaDaemon; lease: LeaseRow): bool =
  let benchmarkId = daemon.earliestQueuedBenchmarkId()
  if lease.purpose == leasePurposeBenchmark:
    return benchmarkId == lease.id.value and daemon.countActiveLeases() == 0'u32
  if daemon.hasActiveBenchmark():
    return false
  benchmarkId == 0'u64

proc leaseFileRefusalDiagnostic(file: LeaseFile): Diagnostic =
  ## Why nothing is granted while the lease file cannot be read, or cannot
  ## be created: the file, the version found or the system's error, and the
  ## ways out.
  if file.state == lfsUnavailable:
    return diagnostic(diagDenied, "waiting: the lease file " & file.path &
      " cannot be created (" & file.reason & ")",
      "runquotad grants nothing it cannot record before it answers: an " &
      "unrecorded lease would not be charged by the next daemon. Free space " &
      "or permission on that directory; the next admission decision " &
      "creates the file and grants")
  diagnostic(diagDenied, "waiting: the lease file " & file.path &
    " cannot be read (format version " & $file.foundVersion & ": " &
    file.reason & ")",
    "runquotad grants nothing while the leases an earlier daemon recorded " &
    "cannot be read: they may hold capacity still in use. Start a runquotad " &
    "that reads this version, or remove the file once no process leased " &
    "under it is still running; the next admission decision then grants")

proc waitingDiagnostic(daemon: var RunQuotaDaemon;
    lease: LeaseRow): Diagnostic =
  if daemon.leaseFile.refusesGrants:
    return leaseFileRefusalDiagnostic(daemon.leaseFile)
  if not daemon.leaseFile.hasFreeSlot:
    return diagnostic(diagDenied, "waiting for a lease file slot",
      "every slot of " & daemon.leaseFile.path & " holds a granted lease (" &
      $daemon.leaseFile.slotCount & "); a grant waits for one to be " &
      "released, as a grant that does not fit the budget waits")
  if not daemon.benchmarkGateAllows(lease):
    if lease.purpose == leasePurposeBenchmark:
      return diagnostic(
        diagDenied,
        "waiting for benchmark isolation",
        "benchmark candidate waits for all active leases to finish"
      )
    return diagnostic(
      diagDenied,
      "waiting for benchmark isolation",
      "benchmark lease is queued or active"
    )
  var pressureDiagnostic: Diagnostic
  if not daemon.pressureAllows(lease.resources, pressureDiagnostic):
    return pressureDiagnostic
  if daemon.memoryPass.held.hasKey(lease.id.value):
    # Held by the memory-heavy grant rule in this pass: its figures.
    return daemon.memoryPass.held[lease.id.value]
  if daemon.capRoomHeld.hasKey(lease.id.value):
    # Fits the ledger; held until its memory cap has room.
    return daemon.capRoomHeld[lease.id.value]
  if lease.id.value in daemon.loadHeldIds:
    # Held by the host-load ceiling: the host runs more threads than this
    # host is set to bear, whoever runs them.
    let sample = daemon.hostLoad.lastSample
    let ceiling = limitLoad(daemon.config.loadLimit,
      daemon.hostLoad.logicalProcessors)
    return diagnostic(diagDenied, "waiting on host load (" &
      formatFloat(sample.load1, ffDecimal, 2) & " > " &
      formatFloat(ceiling, ffDecimal, 2) & ")",
      "the host's one-minute load is above admission.load-limit (" &
      loadLimitText(daemon.config.loadLimit) & ") x its " &
      $daemon.hostLoad.logicalProcessors & " logical processors; no new " &
      "lease is granted, within the pressure floor, on the gate's timer or " &
      "within a class reservation, until it is at or below that")
  if daemon.memoryGateHeldIds.hasKey(lease.id.value):
    # Held by the memory-pressure gate: every task on the host stalls on
    # memory, and new work would add to the stall.
    let hold = daemon.memoryGateHeldIds[lease.id.value]
    let limits = daemon.config.memoryPressureLimits()
    let gate = daemon.memoryPressure
    let why =
      case hold
      of mghNextRequest:
        "this is the oldest waiting request: closed for " &
          "admission.memory-pressure-max-hold, the gate lets it through " &
          "if every other rule admits it, one request per window"
      of mghOpening:
        "the gate opened below admission.memory-pressure-low; for " &
          "admission.memory-pressure-min-hold (" &
          memorySecondsText(limits.minHoldMillis) & "s) after it opens it " &
          "grants one new request per admission.memory-pressure-open-step"
      else:
        "the gate closed above admission.memory-pressure-high (" &
          memoryPctText(limits.highPct) & "%) and opens below " &
          "admission.memory-pressure-low (" & memoryPctText(limits.lowPct) &
          "%) once closed for admission.memory-pressure-min-hold (" &
          memorySecondsText(limits.minHoldMillis) & "s)"
    return diagnostic(diagDenied,
      gate.waitLine(limits, hold, monoMillis()),
      "Linux PSI memory full avg10 last read " &
      memoryPctText(gate.lastSample.someAvg10Pct) & "%; " & why &
      "; a sub-lease of a running lease is not held")
  if lease.id.value in daemon.gateHeldIds and
      lease.id.value in daemon.ioGateHeldIds:
    # Held by both gates: the one timer lets it through past both.
    return diagnostic(diagDenied, "waiting on CPU and I/O pressure",
      "the CPU pressure gate is closed (last reading " &
      $daemon.cpuPressure.lastSample.someAvg10Pct & "%) and so is the I/O " &
      "pressure gate (last reading " &
      $daemon.ioPressure.lastSample.someAvg10Pct & "%, and this request is " &
      $lease.effectiveIoClass & (if lease.ioClassLearned: ", learned" else: "") &
      "); a request held for admission.pressure-max-hold is let through, " &
      "admission.pressure-hold-grants of them per interval")
  if lease.id.value in daemon.ioGateHeldIds:
    # Held by the I/O pressure gate: the disk is saturated and this request
    # would add to its queue. Work that is not I/O-heavy goes ahead.
    return diagnostic(diagDenied, "waiting on I/O pressure",
      "the I/O pressure gate is closed (it closed above " &
      "admission.io-pressure-high and opens below admission.io-pressure-low; " &
      "last reading " & $daemon.ioPressure.lastSample.someAvg10Pct &
      "%) and this request is " & $lease.effectiveIoClass &
      (if lease.ioClassLearned: " (learned for its command)" else: "") &
      "; a request held for admission.pressure-max-hold is let through, " &
      "admission.pressure-hold-grants of them per interval")
  if lease.id.value in daemon.gateHeldIds:
    # Fits the ledger, held by the CPU pressure gate.
    return diagnostic(diagDenied, "waiting on CPU pressure",
      "the CPU pressure gate is closed (it closed above " &
      "admission.pressure-high and opens below admission.pressure-low; " &
      "last reading " & $daemon.cpuPressure.lastSample.someAvg10Pct &
      "%) and RunQuota's leases hold at least admission.pressure-floor; " &
      "a request held for admission.pressure-max-hold is let through, " &
      "admission.pressure-hold-grants of them per interval")
  if daemon.memoryPass.active and
      lease.id.value notin daemon.memoryPass.reached and
      lease.queueDiagnostic.message in ["waiting on host memory",
        "waiting on host memory pressure"]:
    # Not reached by this pass (its decision limit): the last pass that
    # judged it held it on host memory, and nothing since says otherwise.
    return lease.queueDiagnostic
  if lease.id.value in daemon.backfillBehindIds and
      daemon.heldStillQueued():
    # It fits the free capacity, behind a held request whose backfill room
    # or allowance it does not fit (the `starvation` rule).
    return diagnostic(diagDenied, "waiting behind a held request",
      "fits, but room is being kept for request " & $daemon.backfillHeldId &
      ": it is starved and held, freed capacity is collected for it, and " &
      "work behind it is granted only within its backfill room and " &
      "allowance (runquota status shows them)")
  if lease.id.value == daemon.backfillHeldId and daemon.heldStillQueued():
    return diagnostic(diagDenied, "held for: waiting for resource budget",
      "starved and held: it does not fit the free CPU, memory, IO or pool " &
      "budget yet; capacity freed from now on is collected for it, and " &
      "work behind it is granted only within its backfill room and " &
      "allowance (runquota status shows them)")
  diagnostic(diagDenied, "waiting for resource budget", "candidate does not fit current CPU, memory, IO, or pool budget")

proc stateName(state: LeaseLifecycleState): string =
  case state
  of leaseStateQueued: "queued"
  of leaseStateGranted: "granted"
  of leaseStateStarting: "starting"
  of leaseStateRunning: "running"
  of leaseStateFinished: "finished"
  of leaseStateSupervisorLost: "supervisor_lost"

proc purposeName(purpose: LeasePurpose): string =
  case purpose
  of leasePurposeWork: "work"
  of leasePurposeBenchmark: "benchmark"

proc queuedDiagnostic(lease: LeaseRow): Diagnostic =
  ## Why a request waits, with the sentence about a sized sub-lease larger
  ## than its parent when there is one, and the one about a request from
  ## inside its own ancestor's lease. The `message` is never changed, so a
  ## client that matches on it keeps working.
  result = lease.queueDiagnostic
  if lease.subLargerThanParent.len > 0:
    if result.detail.len > 0:
      result.detail.add "; "
    result.detail.add lease.subLargerThanParent
  let inside = lease.insideLease.insideLeaseSentence
  if inside.len > 0:
    if result.detail.len > 0:
      result.detail.add "; "
    result.detail.add inside

proc runningLeaseChildren(daemon: RunQuotaDaemon;
                          requester: PeerIdentity): seq[LeaseChild] =
  ## The children of the running host leases of the requester's owner, as
  ## recorded at `LeaseRunning`, copied for the walk (`inside_lease`). A
  ## lease whose client runs in another pid namespace is left out: its pid
  ## names nothing here. A lease HELD IN-PROCESS, whose client reported
  ## itself as the child, is copied with `inProcess`: the walk skips it at
  ## hop 0 only, since a request that process makes is not made from inside
  ## any of the leases it holds, but a process it launched is in its tree.
  let owner = ownerKeyOf(requester)
  for id, lease in daemon.leases.pairs:
    if lease.state == leaseStateRunning and lease.childProcessId != 0'u64 and
        not lease.foreignPidNamespace and ownerKeyOf(lease.peer) == owner:
      result.add(LeaseChild(leaseId: id, processId: lease.childProcessId,
        startStamp: lease.childStartStamp,
        inProcess: lease.childProcessId == lease.peer.processId))

proc insideStillHolds(daemon: RunQuotaDaemon; answer: InsideAnswer): bool =
  ## An `inside` answer holds while the lease it names is still in the table
  ## and running with the child it matched.
  answer.kind == iaInside and daemon.leases.hasKey(answer.leaseId) and
    daemon.leases[answer.leaseId].state == leaseStateRunning and
    daemon.leases[answer.leaseId].childProcessId == answer.childProcessId and
    daemon.leases[answer.leaseId].childStartStamp == answer.childStartStamp

proc currentInside(daemon: RunQuotaDaemon; answer: InsideAnswer): InsideAnswer =
  ## The answer as it reads NOW: an `inside` whose lease has left, or no
  ## longer runs with that child, reads `unknown` / `gone`, and is neither
  ## shown as inside nor counted.
  if answer.kind == iaInside and not daemon.insideStillHolds(answer):
    unknownAnswer(iuGone)
  else:
    answer

proc storeInsideLease(daemon: var RunQuotaDaemon; id: uint64;
                      answer: InsideAnswer) =
  ## Stores a host-lease request's `inside_lease` answer. The walk ran
  ## outside the lock, so an `inside` answer is accepted only while the
  ## lease it names is still in the table and running with the child it
  ## matched; otherwise it is `unknown` / `gone`, never `not-inside`. Never
  ## read by admission; counted and logged by `noteSelfWaits`.
  var stored = daemon.currentInside(answer)
  if stored.kind == iaInside:
    stored.label = daemon.leases[stored.leaseId].label
  daemon.leases[id].insideLease = stored

proc noteSelfWaits(daemon: var RunQuotaDaemon; ids: openArray[uint64]) =
  ## Counts each request of `ids` answered `inside` that WAITS: still queued
  ## after the admission pass of the frame that made it, in the same hold of
  ## the lock. A request granted at once waited for nothing. Logs each
  ## (lease, requesting session) the first time; the line names no command,
  ## environment or path.
  for id in ids:
    if not daemon.leases.hasKey(id):
      continue
    let request = daemon.leases[id]
    let named = request.insideLease.leaseId
    if request.state != leaseStateQueued or
        not daemon.insideStillHolds(request.insideLease):
      continue
    inc daemon.selfWaitsTotal
    let session = request.sessionId.value
    let logged = addr daemon.selfWaitsLogged.mgetOrPut(named,
      initHashSet[uint64]())
    if session notin logged[]:
      logged[].incl(session)
      stderr.writeLine("runquotad: session " & $session & " asks the host " &
        "from inside lease " & $named & " (label " &
        jsonEscape(request.insideLease.label) & ", stats key " &
        jsonEscape(daemon.leases[named].commandStatsId) &
        ") and names no parent: it waits for capacity its own ancestor holds")

proc selfWaitCounts(daemon: RunQuotaDaemon): tuple[inside, unknown: int] =
  ## Queued host-lease requests answered `inside`, and those `unknown`, as
  ## they read now (`currentInside`).
  for lease in daemon.leases.values:
    if lease.state == leaseStateQueued and lease.parentLeaseId == 0'u64:
      let inside = daemon.currentInside(lease.insideLease)
      if inside.kind == iaInside:
        inc result.inside
      elif inside.isUnknown:
        inc result.unknown

proc leaseDecision(lease: LeaseRow; kind: LeaseDecisionKind;
                   diagnostic = okDiagnostic()): LeaseDecision =
  LeaseDecision(
    clientCandidateId: lease.clientCandidateId,
    leaseId: lease.id,
    kind: kind,
    resources: lease.resources,
    diagnostic:
    if kind == leaseDecisionQueued: lease.queuedDiagnostic
      elif kind == leaseDecisionGranted and lease.subLargerThanParent.len > 0:
        # Said with the grant, for the engine to print: code `ok`.
        diagnostic(diagOk, lease.subLargerThanParent)
      else: diagnostic,
    reclaimed: kind == leaseDecisionGranted and lease.reclaimed,
    memoryCap:
    if kind == leaseDecisionGranted: lease.memoryCap
      else: GrantMemoryCap(known: false)
  )

proc sendsMemoryCap(context: ConnectionContext): bool =
  ## Whether this connection's client decodes a grant's memory-cap block: it
  ## announced `MemoryCapMinor` or later in its `Hello`. An older client
  ## refuses a grant with bytes after its flags, so it is sent none.
  context.clientMinor >= MemoryCapMinor

proc capFor(context: ConnectionContext; cap: GrantMemoryCap): GrantMemoryCap =
  ## The cap block this connection's client decodes: none below
  ## `MemoryCapMinor`, without the provenance below `CapProvenanceMinor`
  ## (an older client refuses bytes after the cap block), and below
  ## `WarnFirstMinor` with the kill figure as a `budget` cap
  ## (`capForClientMinor`): such a client kills at the cap it is sent.
  if not context.sendsMemoryCap(): return GrantMemoryCap(known: false)
  result = capForClientMinor(cap, context.clientMinor)
  if context.clientMinor < CapProvenanceMinor:
    result.provenanceKnown = false
    result.previousMaxUnixMillis = 0'u64
    result.previousMaxSession = ""

proc encodeDecisionsFor(context: ConnectionContext;
                        msg: LeaseDecisionBatchMessage): string =
  ## `encodeLeaseDecisionBatch`, with every decision's memory cap dropped for
  ## a client that cannot decode it (`sendsMemoryCap`). The caps stay on the
  ## lease rows either way; only what goes on this connection changes.
  var stripped = msg
  for decision in stripped.decisions.mitems:
    decision.memoryCap = context.capFor(decision.memoryCap)
  encodeLeaseDecisionBatch(stripped)

proc sessionsJson(daemon: RunQuotaDaemon; viewer: Viewer): string =
  ## Every open session. ANOTHER OWNER'S SESSION is shown by capacity only
  ## (`host_administrator.sees`): it is counted, and its name, version and
  ## group are not shown to anybody but its owner or a host administrator.
  var ids: seq[uint64] = @[]
  for id in daemon.sessions.keys:
    ids.add(id)
  ids.sort()
  result = "{\"sessions\":["
  for i, id in ids:
    if i > 0:
      result.add(",")
    let session = daemon.sessions[id]
    if not viewer.sees(ownerIdOf(session.peer)):
      result.add("{\"other_owner\":true}")
      continue
    result.add("{" &
      "\"id\":" & $session.id.value & "," &
      "\"name\":" & jsonEscape(session.name) & "," &
      "\"version\":" & jsonEscape(session.version) & "," &
      "\"session_group\":" &
        jsonEscape(daemon.groupFor(session.groupKey).name) &
    "}")
  result.add("]}")

proc sessionGroupsJson(daemon: RunQuotaDaemon; viewer: Viewer): string =
  ## Per-group grant, usage and wait counters, for `runquota status`.
  ## INSPECTION OUTPUT ONLY: nothing reads it back, and it is not wire or
  ## persistent state.
  ##
  ## "held" is what the group's granted leases reserve now; "granted
  ## cpu-milli-seconds" integrates the reservations of leases that have
  ## released theirs. Both are reservations: the daemon does not measure
  ## process trees.
  var keys: seq[string] = @[]
  for key in daemon.sessionGroups.keys:
    keys.add(key)
  keys.sort()
  let now = monoMillis()
  result = "["
  for i, key in keys:
    let group = daemon.sessionGroups[key]
    var queued = 0
    var active = 0
    var heldCpu = 0'u64
    var heldMemory = 0'u64
    var oldestWait = 0'i64
    for lease in daemon.leases.values:
      # A sub-lease holds part of its parent, which is counted already.
      if lease.groupKey != key or lease.parentLeaseId != 0'u64:
        continue
      if lease.state == leaseStateQueued:
        inc queued
        oldestWait = max(oldestWait, now - lease.queuedAtMillis)
      elif lease.state.isResourceActive:
        inc active
        heldCpu += uint64(lease.resources.cpu.value)
        heldMemory += lease.resources.memory.value
    if i > 0:
      result.add(",")
    # ANOTHER OWNER'S GROUP is shown by its counters only: no name, no
    # owner (`host_administrator.sees`).
    let visible = viewer.sees(
      if group.ownerKnown: some(group.ownerUid) else: none(int64))
    result.add("{" &
      (if visible:
        "\"name\":" & jsonEscape(group.name) & "," &
        "\"owner_uid\":" &
          (if group.ownerKnown: $group.ownerUid else: "null") & ","
      else: "\"other_owner\":true,") &
      "\"priority\":" & jsonEscape(sessionPriorityName(group.priority)) & "," &
      "\"class\":" &
        (if group.className.len > 0: jsonEscape(group.className)
          else: "null") & "," &
      "\"cache_deadline_unix_millis\":" &
        (if group.cacheDeadlinePresent: $group.cacheDeadlineUnixMillis
          else: "null") & "," &
      "\"sessions\":" & $max(0, group.sessions) & "," &
      "\"queued_leases\":" & $queued & "," &
      "\"active_leases\":" & $active & "," &
      "\"held_cpu_milli\":" & $heldCpu & "," &
      "\"held_memory_bytes\":" & $heldMemory & "," &
      "\"grants_total\":" & $group.grantsTotal & "," &
      "\"granted_cpu_milli_seconds\":" &
        $(group.grantedCpuMilliMillis div 1000'u64) & "," &
      # The decayed figure `fair-share` orders by, without the committed
      # term for what the group holds now (that is `held_cpu_milli`).
      "\"recent_cpu_milli_seconds\":" &
        $int64(group.recentCpuNow(now)) & "," &
      "\"wait_total_millis\":" & $group.waitsTotalMillis & "," &
      "\"wait_max_millis\":" & $group.waitMaxMillis & "," &
      "\"oldest_queued_wait_millis\":" & $max(0'i64, oldestWait) &
    "}")
  result.add("]")

var
  metricsWrites: Atomic[int64]
  metricsFailures: Atomic[int64]
    ## The text file writer's record (`metricsWriterMain`): files written,
    ## and attempts that failed. Atomics, so `runquota status` can read them
    ## under the daemon lock without the writer ever taking that lock for
    ## its own bookkeeping.
  metricsErrorLock: Lock
  metricsLastError: array[512, char]
  metricsLastErrorLen = 0
    ## Why the latest attempt failed, or empty once one succeeds. A fixed
    ## buffer rather than a string: the writer thread fills it and request
    ## threads read it, and a string allocated on one thread and freed on
    ## another outlives its allocator's region when the writer stops (see
    ## `runquota_core/process_owned`). It is reported in `runquota status`
    ## rather than printed: the daemon's startup output is a fixed number
    ## of lines, and the first write happens while it is still printing.

initLock(metricsErrorLock)

proc setMetricsError(message: string) =
  acquire(metricsErrorLock)
  try:
    metricsLastErrorLen = min(message.len, metricsLastError.len)
    for i in 0 ..< metricsLastErrorLen:
      metricsLastError[i] = message[i]
  finally:
    release(metricsErrorLock)

proc metricsError(): string =
  acquire(metricsErrorLock)
  try:
    result = newString(metricsLastErrorLen)
    for i in 0 ..< metricsLastErrorLen:
      result[i] = metricsLastError[i]
  finally:
    release(metricsErrorLock)

proc classFiguresFor(daemon: var RunQuotaDaemon;
                     className: string): ptr ClassFigures =
  ## The figures kept for `className`, created on first use; nil for no
  ## class, or for a class the host file does not name once
  ## `MaxTrackedClasses` such classes are kept (a client-chosen word must
  ## not grow the daemon without bound).
  if className.len == 0:
    return nil
  if not daemon.classFigures.hasKey(className):
    if not daemon.config.reservations.hasKey(className):
      var unconfigured = 0
      for name in daemon.classFigures.keys:
        if not daemon.config.reservations.hasKey(name):
          inc unconfigured
      if unconfigured >= MaxTrackedClasses:
        inc daemon.classesUntracked
        return nil
    daemon.classFigures[className] = ClassFigures()
  addr daemon.classFigures[className]

proc applyPressureReport(daemon: var RunQuotaDaemon;
                         msg: PressureReportMessage) =
  ## Fold one report, from a connection that owns its session, into the
  ## session's, its group's and the host's figures. EVERY FIGURE IS
  ## CLIENT-SENT and is clamped before it is added: the wall time so that
  ## the session's credited wall time never exceeds its age (plus a
  ## second), *some* to the wall time, *full* to *some*, and each wait to the
  ## session's age; every addition saturates. A client can misstate its own
  ## pressure but cannot claim more held-up time than it has been connected,
  ## however many reports it sends.
  let now = monoMillis()
  var session = addr daemon.sessions[msg.sessionId.value]
  let sample = clampReport(msg.wallMicros, msg.someMicros, msg.fullMicros,
    remainingWallMicros(now - session.registeredAtMillis,
      session.pressure.wallMicros), msg.queueOnly)
  session.pressure.noteReport(sample, now)
  daemon.capacity.notePressureReport(session.groupKey, sample, now)
  # AND THE CLASS'S, when the session's group has one: what a class's
  # sessions report -- a pool's `class-queue` waits for its jobs among it --
  # is published per class beside the per-group figures.
  let groupKey = session.groupKey
  let registeredAt = session.registeredAtMillis
  let classFigures =
    daemon.classFiguresFor(daemon.groupFor(groupKey).className)
  if not classFigures.isNil:
    classFigures.pressure.noteReport(sample, now)
  for wait in msg.waits:
    let kind = PressureWaitKindIndex(ord(wait.kind))
    let length = clampWaitMillis(wait.lengthMillis, now - registeredAt)
    daemon.sessions[msg.sessionId.value].pressure.noteWait(kind, length,
      daemon.config.pressureLongWaitMillis)
    daemon.capacity.notePressureWait(groupKey, kind, length,
      daemon.config.pressureLongWaitMillis)
    if not classFigures.isNil:
      classFigures.pressure.noteWait(kind, length,
        daemon.config.pressureLongWaitMillis)

proc expectedUncontendedMillis(daemon: RunQuotaDaemon;
    lease: LeaseRow): uint64 =
  ## The learned expected uncontended duration of `lease`'s command at its
  ## granted width (`cpu_shape`), or 0 when none is known: no key, or no
  ## uncontended run at that width that the daemon could judge.
  if lease.commandStatsId.len == 0 or
      not daemon.sessions.hasKey(lease.sessionId.value):
    return 0'u64
  let scope = daemon.sessions[lease.sessionId.value].sessionScope()
  let key = estimateTableKey(scope, lease.commandStatsId)
  if not daemon.cpuEstimates.hasKey(key):
    return 0'u64
  daemon.cpuEstimates[key].expectedDurationMillis(lease.grantCpuMilli)

proc capacityCopy(daemon: RunQuotaDaemon): CapacityCopy =
  ## What the capacity figures are computed from, copied. READ-ONLY: the
  ## text file's writer calls this under the daemon lock from a thread that
  ## must not change daemon-owned memory, and does the rest after releasing
  ## the lock.
  let now = monoMillis()
  result = daemon.capacity.copyFor(daemon.liveLeaseFigures(now),
    uint64(daemon.config.cpuSlots.value), now)
  var names: seq[string] = @[]
  for name in daemon.config.reservations.keys: names.add(name)
  for name in daemon.classFigures.keys:
    if name notin names: names.add(name)
  names.sort()
  for name in names:
    result.classes.add((name: name, pressure:
      daemon.classFigures.getOrDefault(name, ClassFigures()).pressure))
  result.passesAbandoned = daemon.passesAbandoned
  if daemon.hostFitRuleApplies() and daemon.lastMemorySampleMillis > 0 and
      daemon.lastMemorySample.ok:
    let sample = daemon.lastMemorySample
    var usedPct = 0.0
    let level = memoryLevel(sample.totalBytes, sample.availableBytes,
      daemon.config.memoryWarningPct, daemon.config.memoryCriticalPct, usedPct)
    result.hostMemory = HostMemoryFigures(sampled: true,
      totalBytes: sample.totalBytes, availableBytes: sample.availableBytes,
      level: (case level
      of pressureWarning: 1
      of pressureCritical: 2
      else: 0),
      sampleUnixMillis: daemon.lastMemorySampleUnixMillis)

proc capacitySnapshot(copy: CapacityCopy): CapacitySnapshot =
  ## The capacity figures, with the ambient sampler's latest reading (taken
  ## under the sampler's lock, not the daemon's).
  result = snapshot(copy)
  var ambient = AmbientFigures()
  ambient.available = latestAmbientCpu(ambient.busyPct, ambient.foreignPct,
    ambient.atUnixMillis)
  result.ambient = ambient

proc namesLeases(msg: QueryPressureMessage): bool =
  ## Whether the answer carries `lease_use`: the whole one alone. One for a
  ## group or a class stays what it was.
  msg.scope == psAll and msg.groupName.len == 0

proc leaseUseSources(daemon: RunQuotaDaemon): seq[LeaseUseSource] =
  ## The running top-level host leases, and where each is read. A lease of a
  ## client in another pid namespace is listed without a process: the one the
  ## daemon watches for it is not the command (`watchedChildProcessId`).
  var nestedNow: HashSet[uint64]
  for lease in daemon.leases.values:
    if lease.state.isResourceActive and lease.parentLeaseId != 0'u64:
      nestedNow.incl(lease.parentLeaseId)
  for id, lease in daemon.leases.pairs:
    if lease.state.isResourceActive and lease.parentLeaseId == 0'u64 and
        lease.resources.resolvedMachineId() == DefaultMachineId:
      result.add(LeaseUseSource(leaseId: id, grantSeq: lease.grantSeq,
        childPid:
        if lease.foreignPidNamespace: 0'u64 else: lease.childProcessId,
        childStartStamp: lease.childStartStamp,
        witnessPath: lease.witness.path, witnessInode: lease.witness.inode,
        nestedNow: id in nestedNow, nestedAtMillis: lease.nestedAtMillis))

proc readLeaseUse(shared: var RunQuotaDaemon; lock, readers: var Lock) =
  ## What the leases use now, unless that was read a moment ago. THE FILES ARE
  ## READ WITHOUT THE DAEMON'S LOCK, because large process trees must not hold
  ## up admission. `readers` lets one connection read at a time; the others
  ## then find its reading.
  when defined(linux):
    withLock readers:
      let now = max(1'i64, monoMillis())
      var sources: seq[LeaseUseSource]
      var windows: Table[uint64, LeaseCpuWindow]
      var procRoot, cgroupFs = ""
      var cpuOn = false
      withLock lock:
        if shared.leaseUseRead.atMillis > 0 and
            now - shared.leaseUseRead.atMillis < LeaseUseKeptMillis:
          return
        sources = shared.leaseUseSources()
        windows = shared.leaseCpuWindows
        procRoot = shared.memoryProcRoot
        cgroupFs = shared.memoryCgroupFs
        cpuOn = shared.config.leaseCpuOn
      var answer: LeaseUseAnswer
      for source in sources:
        let window = windows.getOrDefault(source.leaseId)
        answer.uses.add((source, source.look(procRoot, cgroupFs).useOf(
          if window.source.sameTree(source): window.readings else: @[], cpuOn,
          monoMillis())))
      # When it ENDED: a reading that took longer than it is kept would
      # otherwise be repeated by every connection that waits for it.
      answer.atMillis = max(1'i64, monoMillis())
      withLock lock:
        shared.leaseUseRead = answer

proc leaseUseJson(daemon: RunQuotaDaemon; viewer: Viewer): string =
  ## `lease_use` of `runquota pressure`: the largest unused memory first.
  ## Another owner's lease is shown by its id and figures only.
  when not defined(linux):
    return "null"
  else:
    type Row = tuple[unused: uint64; id: uint64; json: string]
    var rows: seq[Row]
    let now = monoMillis()
    for (source, use) in daemon.leaseUseRead.uses:
      let id = source.leaseId
      if id notin daemon.leases or daemon.leases[id].grantSeq !=
          source.grantSeq:
        continue
      let lease = daemon.leases[id]
      let reserved = lease.resources.memory.value
      let used = use.usedBytes.get(reserved)
      var json = "{\"lease_id\":" & $id
      if viewer.sees(ownerIdOf(lease.peer)):
        json.add(",\"label\":" & jsonEscape(lease.label) &
          ",\"stats_key\":" & jsonEscape(lease.commandStatsId) &
          ",\"session_group\":" &
          (if lease.groupKey.len > 0 and
              daemon.sessionGroups.hasKey(lease.groupKey):
            jsonEscape(daemon.sessionGroups[lease.groupKey].name)
          else: "null"))
      else:
        json.add(",\"other_owner\":true")
      # A lease of an earlier daemon run is older than this one knows.
      json.add(",\"age_millis\":" & (if lease.recharged: "null"
        else: $max(0'i64, now - lease.grantedAtMillis)) &
        ",\"reserved_bytes\":" & $reserved & ",\"used_bytes\":" &
        (if use.usedBytes.isSome: $use.usedBytes.get() else: "null") &
        (if use.cpu.kind == cuKnown:
          ",\"cpu_millis\":" & $use.cpu.cpuMillis &
          ",\"cpu_window_millis\":" & $use.cpu.windowMillis &
          ",\"cpu_whole\":" & $use.cpu.whole
        else: ",\"cpu_millis\":null,\"cpu_window_millis\":null," &
          "\"cpu_whole\":null") &
        ",\"state\":" & jsonEscape($use.word) & "}")
      let unused = if reserved > used: reserved - used else: 0'u64
      rows.add((unused, id, json))
    rows.sort(proc (a, b: Row): int =
      result = cmp(b.unused, a.unused)
      if result == 0: result = cmp(a.id, b.id))
    result = "{\"cpu_measured\":" & $daemon.config.leaseCpuOn &
      ",\"leases\":["
    for i, row in rows:
      if i > 0: result.add(",")
      result.add(row.json)
    result.add("]}")

proc pressureJson(daemon: RunQuotaDaemon; scope: PressureScope;
                  groupName: string; viewer: Viewer;
                  leaseUse = false): string =
  ## The `QueryPressure` answer, and the `pressure` member of `status
  ## --json`: the host, the groups that have reported (optionally only those
  ## named `groupName`), the open sessions that have reported, and the
  ## classes (none exist yet). `groupName` limits both the groups and the
  ## sessions to those of a group so named. Averages are decayed to now.
  ## `leaseUse` adds what the leases use, as `readLeaseUse` last read it.
  let snap = capacitySnapshot(daemon.capacityCopy())
  let now = snap.nowMillis
  result = "{\"long_wait_millis\":" & $daemon.config.pressureLongWaitMillis &
    ",\"reports_refused\":" & $daemon.pressureReportsRefused &
    ",\"scope\":" & jsonEscape($scope)
  if scope in {psAll, psHost}:
    result.add(",\"host\":{" & pressureFiguresJson(snap.hostPressure, now) &
      "}")
  if scope in {psAll, psGroups}:
    result.add(",\"groups\":[")
    var first = true
    for group in snap.groups:
      if not group.pressure.hasReports:
        continue
      if groupName.len > 0 and group.name != groupName:
        continue
      if not first:
        result.add(",")
      first = false
      # Another owner's group is named only to that owner or a host
      # administrator; anybody else gets its figures.
      if viewer.sees(
          if group.ownerKnown: some(group.ownerUid) else: none(int64)):
        result.add("{\"owner_uid\":" &
          (if group.ownerKnown: $group.ownerUid else: "null") &
          ",\"name\":" & jsonEscape(group.name) & "," &
          pressureFiguresJson(group.pressure, now) & "}")
      else:
        result.add("{\"other_owner\":true," &
          pressureFiguresJson(group.pressure, now) & "}")
    result.add("]")
  if scope == psAll:
    var ids: seq[uint64]
    for id, session in daemon.sessions.pairs:
      if not session.pressure.hasReports:
        continue
      if groupName.len > 0:
        # The same filter as the groups': only sessions of a group so named.
        var ownerKnown: bool
        var ownerUid: int64
        var name: string
        groupKeyParts(session.groupKey, ownerKnown, ownerUid, name)
        if name != groupName:
          continue
      ids.add(id)
    ids.sort()
    result.add(",\"sessions\":[")
    for i, id in ids:
      let session = daemon.sessions[id]
      if i > 0:
        result.add(",")
      var ownerKnown: bool
      var ownerUid: int64
      var name: string
      groupKeyParts(session.groupKey, ownerKnown, ownerUid, name)
      if not viewer.sees(ownerIdOf(session.peer)):
        result.add("{\"other_owner\":true," &
          pressureFiguresJson(session.pressure, now) & "}")
        continue
      result.add("{\"session_id\":" & $id & ",\"name\":" &
        jsonEscape(session.name) & ",\"group\":" & jsonEscape(name) &
        ",\"owner_uid\":" & (if ownerKnown: $ownerUid else: "null") & "," &
        pressureFiguresJson(session.pressure, now) & "}")
    result.add("]")
  if scope in {psAll, psClass}:
    # PER CLASS, beside the groups: the pressure the class's sessions
    # reported (a pool's `class-queue` waits for its jobs among it), and
    # the class's lease queue time as the daemon measured it. Every class
    # the host file reserves for is listed, reported or not.
    result.add(",\"classes\":[")
    var names: seq[string] = @[]
    for name in daemon.config.reservations.keys: names.add(name)
    for name in daemon.classFigures.keys:
      if name notin names: names.add(name)
    names.sort()
    for i, name in names:
      let figures = daemon.classFigures.getOrDefault(name, ClassFigures())
      if i > 0: result.add(",")
      result.add("{\"name\":" & jsonEscape(name) &
        ",\"configured\":" & $daemon.config.reservations.hasKey(name) &
        ",\"lease_waits\":{\"grants\":" & $figures.grants &
          ",\"wait_total_millis\":" & $figures.waitTotalMillis &
          ",\"wait_max_millis\":" & $figures.waitMaxMillis & "}," &
        pressureFiguresJson(figures.pressure, now) & "}")
    result.add("]")
  if leaseUse:
    result.add(",\"lease_use\":" & daemon.leaseUseJson(viewer))
  result.add("}")

proc metricsTextfileJson(config: DaemonConfig): string =
  if config.metricsTextfilePath.len == 0:
    return "null"
  "{\"path\":" & jsonEscape(config.metricsTextfilePath) &
    ",\"interval_millis\":" & $config.metricsIntervalMillis &
    ",\"writes\":" & $metricsWrites.load(moRelaxed) &
    ",\"failures\":" & $metricsFailures.load(moRelaxed) &
    ",\"last_error\":" & (let e = metricsError();
      if e.len == 0: "null" else: jsonEscape(e)) & "}"

proc effectivePressureFloorMilli(daemon: RunQuotaDaemon): uint64 =
  ## `admission.pressure-floor`, or its default: a quarter of the CPU
  ## budget, at least one slot.
  if daemon.config.pressureFloorMilli > 0'u32:
    uint64(daemon.config.pressureFloorMilli)
  else:
    max(uint64(SlotMilli), uint64(daemon.config.cpuSlots.value) div 4'u64)

proc effectivePressureHoldGrants(daemon: RunQuotaDaemon): uint32 =
  ## `admission.pressure-hold-grants`, or its default: one per
  ## `PressureHoldGrantsPerSlots` CPU slots of the budget, at least
  ## `MinPressureHoldGrants`.
  if daemon.config.pressureHoldGrantsLimit > 0'u32:
    daemon.config.pressureHoldGrantsLimit
  else:
    max(MinPressureHoldGrants, uint32(uint64(daemon.config.cpuSlots.value) div
      (uint64(SlotMilli) * uint64(PressureHoldGrantsPerSlots))))


proc pressureHeldIds(daemon: RunQuotaDaemon): seq[uint64] =
  ## Every request a pressure gate (CPU, I/O or both) held in the last
  ## pass, once each and in id order: the set `gate_held` counts.
  for id in daemon.gateHeldIds:
    result.add(id)
  for id in daemon.ioGateHeldIds:
    if id notin daemon.gateHeldIds:
      result.add(id)
  result.sort()

proc oldestGateHeldMillis(daemon: RunQuotaDaemon; now: int64): int64 =
  ## How long the longest-held queued request has waited on the gate; -1
  ## when none is held.
  ## Only the requests the last pass held on the gate count: one that
  ## waits on the ledger now is not waiting on pressure.
  result = -1'i64
  for id in daemon.pressureHeldIds():
    if daemon.leases.hasKey(id):
      let since = daemon.leases[id].gateHeldSinceMillis
      if since > 0'i64:
        result = max(result, now - since)

proc loadLimitJson(daemon: RunQuotaDaemon): string =
  ## The host-load ceiling as in force: where the load is read, the last
  ## reading (or why there is none), the limit, and what the last pass held
  ## for it. Before the first reading the processors are the host's now, so
  ## `limit_load` already says where the ceiling will be drawn.
  let ceiling = daemon.hostLoad
  let processors =
    if ceiling.read: ceiling.logicalProcessors else: max(1, countProcessors())
  let off = daemon.config.loadLimit <= LoadLimitOff
  let available = ceiling.read and ceiling.lastSample.available
  let detail =
    if off: "admission.load-limit is off"
    elif not ceiling.read: "not read yet: no admission pass has had a " &
      "lease to grant or widen"
    else: ceiling.lastSample.detail
  var held: seq[uint64] = @[]
  for id in daemon.loadHeldIds:
    held.add(id)
  held.sort()
  var heldText: seq[string] = @[]
  for id in held:
    heldText.add($id)
  "{\"source\":" & jsonEscape(daemon.hostLoadReader.sourceName()) &
    ",\"available\":" & $available &
    ",\"detail\":" & jsonEscape(detail) &
    ",\"load1\":" & (if available: $ceiling.lastSample.load1 else: "null") &
    ",\"logical_processors\":" & $processors &
    ",\"limit_x\":" & (if off: "\"off\"" else: $daemon.config.loadLimit) &
    ",\"limit_load\":" & (if off: "null"
    else: $limitLoad(daemon.config.loadLimit, processors)) &
    ",\"holding\":" & $ceiling.holding &
    ",\"held\":" & $held.len &
    ",\"held_leases\":[" & heldText.join(",") & "]" &
    ",\"passes_held\":" & $ceiling.passesHeld & "}"

proc admissionPredictionJson(daemon: RunQuotaDaemon): string =
  ## Predictive admission and the CPU pressure gate, as in force.
  let gate = daemon.cpuPressure
  "{\"predictive\":" & $daemon.config.predictiveAdmission &
    ",\"horizon_millis\":" & $daemon.config.admissionHorizonMillis &
    ",\"pressure_high_pct\":" & $daemon.config.pressureHighPct &
    ",\"pressure_low_pct\":" & $daemon.config.pressureLowPct &
    ",\"host_busy_source\":" & jsonEscape(
      if daemon.config.hostBusyFile.len > 0: daemon.config.hostBusyFile
      else: "ambient sampler") &
    ",\"cpu_pressure\":{\"source\":" &
      jsonEscape(daemon.config.cpuPressureFile) &
      ",\"read\":" & $gate.read &
      ",\"available\":" & $gate.lastSample.available &
      ",\"some_avg10_pct\":" & (if gate.lastSample.available:
    $gate.lastSample.someAvg10Pct else: "null") &
      ",\"detail\":" & jsonEscape(gate.lastSample.detail) &
      ",\"gate_closed\":" & $gate.closed &
      ",\"closures\":" & $gate.closures & "}" &
    # DECLARED-WIDTH ADMISSION UNDER PRESSURE: the floor below which grants
      # go on, the bound on a held request's wait, and what the gate held.
    ",\"pressure_floor_milli\":" & $daemon.effectivePressureFloorMilli() &
    ",\"pressure_max_hold_millis\":" & $daemon.config.pressureMaxHoldMillis &
    ",\"pressure_hold_grants\":" & $daemon.effectivePressureHoldGrants() &
    ",\"gate_held\":" & $daemon.gateHeldInLastPass &
    ",\"gate_held_leases\":" & (
      var ids = "["
      for id in daemon.pressureHeldIds():
        if ids.len > 1: ids.add(",")
        ids.add($id)
      ids & "]") &
    ",\"gate_oldest_held_millis\":" & (
      let oldest = daemon.oldestGateHeldMillis(monoMillis());
      if oldest < 0: "null" else: $oldest) &
    ",\"gate_timer_grants\":" & $daemon.gateTimerGrants &
    # THE HOST-LOAD CEILING over every grant, the floor and the timer
      # included.
    ",\"load_limit\":" & daemon.loadLimitJson() &
    ",\"reclaimed_granted\":" & $daemon.reclaimedGranted &
    ",\"last_reclaim_decision\":" & jsonEscape(daemon.lastReclaimDecision) &
    "}"

proc backfillHoldJson(daemon: RunQuotaDaemon; viewer: Viewer): string =
  ## THE HELD REQUEST of the `starvation` rule as the last admission pass
  ## left it, or `null` with none: what it asks, when the HOLD began (not
  ## when it was queued; its queue wait is beside it), what its machine had
  ## free at the end of that pass, and the allowance others may still take.
  ## The held id, the free figures, the allowance and the queue diagnostics
  ## are all that pass's. ANOTHER OWNER'S held request is shown by its id
  ## and figures only: no stats key, no group (`host_administrator.sees`).
  ## Shown only: no decision reads any of it.
  let heldId = daemon.backfillHeldId
  if not daemon.heldStillQueued():
    return "null"
  let held = daemon.leases[heldId]
  let now = monoMillis()
  # The requests waiting behind it now, as their own queue diagnostic says.
  var behind = 0
  for lease in daemon.leases.values:
    if lease.state == leaseStateQueued and
        lease.queueDiagnostic.message == "waiting behind a held request":
      inc behind
  # What the hold rule judges by (`fitsBackfillRoom`): the minimum, its
  # memory raised to the room its memory cap waits for.
  var need = held.minimumResources()
  var capRoom, capBudget: uint64
  let roomNeeded = daemon.budgetCapRoomFor(held, capRoom, capBudget)
  if roomNeeded > need.memory.value:
    need.memory = bytes(roomNeeded)
  var machine: MachineCapacity
  let ioSlots =
    if daemon.machineFor(need.resolvedMachineId(), machine):
      uint64(need.ioSlots(machine.ioSlots))
    else: 0'u64
  var granted = 0
  for id in daemon.backfillGrantedPast:
    if id in daemon.leases and daemon.leases[id].state.isResourceActive:
      inc granted
  let visible = viewer.sees(ownerIdOf(held.peer))
  var group = "null"
  if visible and held.groupKey.len > 0 and
      daemon.sessionGroups.hasKey(held.groupKey):
    group = jsonEscape(daemon.sessionGroups[held.groupKey].name)
  "{\"lease_id\":" & $heldId &
    (if visible:
      ",\"stats_key\":" & jsonEscape(held.commandStatsId) &
      ",\"session_group\":" & group
    else: ",\"other_owner\":true") &
    ",\"machine\":" & jsonEscape(need.resolvedMachineId()) &
    ",\"asks\":{\"cpu_milli\":" & $need.cpu.value &
      ",\"memory_bytes\":" & $need.memory.value &
      ",\"io_slots\":" & $ioSlots & "}" &
    ",\"held_since_unix_millis\":" & $daemon.backfillHeldSinceUnixMillis &
    ",\"held_millis\":" & $max(0'i64, now - daemon.backfillHeldSinceMillis) &
    ",\"queued_millis\":" & $max(0'i64, now - held.queuedAtMillis) &
    ",\"free\":{\"cpu_milli\":" & $daemon.backfillFreeCpu &
      ",\"memory_bytes\":" & $daemon.backfillFreeMemory &
      ",\"io_slots\":" & $daemon.backfillFreeIo & "}" &
    ",\"allowance\":{\"cpu_milli\":" & $daemon.backfillAllowanceCpu &
      ",\"memory_bytes\":" & $daemon.backfillAllowanceMemory &
      ",\"io_slots\":" & $daemon.backfillAllowanceIo & "}" &
    ",\"granted_past\":" & $granted &
    ",\"waiting_behind\":" & $behind & "}"

proc smallJobsJson(daemon: RunQuotaDaemon): string =
  ## `admission.small-jobs-pass` as in force: whether it is on, how many of
  ## the jobs it let through still run, and why none passes now on account of
  ## the disk (`null`: the disk does not stop them, or the switch is off).
  ## The pressure is read while a request is held; without one there is
  ## nothing to pass, and an old reading is not shown as today's.
  let hold =
    if daemon.config.smallJobsPass and (daemon.backfillHeldId != 0'u64 or
        not daemon.config.ioPressureOn): daemon.smallJobsDiskHold()
    else: ""
  "{\"on\":" & $daemon.config.smallJobsPass &
    ",\"running\":" & $daemon.smallJobsGranted.len &
    ",\"disk_hold\":" & (if hold.len > 0: jsonEscape(hold) else: "null") & "}"

proc ioPressureJson(daemon: RunQuotaDaemon): string =
  ## The I/O pressure gate as in force: whether the signal is measured, its
  ## source and last reading, the thresholds, the gate's state, and the
  ## requests it held in the last pass. The timer it shares with the CPU
  ## gate is reported once, under `admission_prediction`.
  let gate = daemon.ioPressure
  let available = gate.read and gate.lastSample.available
  "{\"measured\":" & $daemon.config.ioPressureOn &
    ",\"source\":" & jsonEscape(daemon.config.ioPressureFile) &
    ",\"read\":" & $gate.read &
    ",\"available\":" & $available &
    # The 0..100 reading, whatever the platform; on Linux the avg10 of the
      # PSI line named beside it.
    ",\"reading_pct\":" &
      (if available: $gate.lastSample.someAvg10Pct else: "null") &
    ",\"psi_line\":" & jsonEscape(LinuxIoPressureLine) &
    ",\"detail\":" & jsonEscape(gate.lastSample.detail) &
    ",\"high_pct\":" & $daemon.config.ioPressureHighPct &
    ",\"low_pct\":" & $daemon.config.ioPressureLowPct &
    ",\"gate_closed\":" & $gate.closed &
    ",\"closures\":" & $gate.closures &
    ",\"held\":" & $daemon.ioGateHeldIds.len &
    ",\"io_heavy_rate_bytes\":" & $daemon.config.ioHeavyRateBytes & "}"

proc memoryPressureJson(daemon: RunQuotaDaemon): string =
  ## The memory-pressure gate as in force: `null` with the `memory-pressure`
  ## measurement off; else whether the signal could be read, its last
  ## figure (PSI memory `full` avg10), whether the gate is closed, since
  ## when (wall clock) it has been in that state, and the thresholds. With
  ## no reading the gate holds nothing, and says it is not closed.
  if not daemon.config.memoryPressureOn:
    return "null"
  let gate = daemon.memoryPressure
  let available = gate.read and gate.lastSample.available
  "{\"available\":" & $available &
    ",\"full_avg10\":" &
      (if available: $gate.lastSample.someAvg10Pct else: "null") &
    ",\"closed\":" & $(available and gate.closed) &
    ",\"since_unix_millis\":" &
      (if available and gate.sinceUnixMillis > 0'i64: $gate.sinceUnixMillis
        else: "null") &
    ",\"high\":" & $daemon.config.memoryPressureHighPct &
    ",\"low\":" & $daemon.config.memoryPressureLowPct & "}"

proc virtualMachinesJson(daemon: RunQuotaDaemon; viewer: Viewer): string =
  ## Every registered VM, with what it is charged and why
  ## (`vm_records.virtualMachineJson`), ordered by lease id. ANOTHER
  ## OWNER'S VM is shown by its charge only (`host_administrator.sees`):
  ## no name, pid, CID or owner.
  var ids: seq[uint64] = @[]
  for id in daemon.virtualMachines.keys:
    ids.add(id)
  ids.sort()
  let now = monoMillis()
  result = "["
  for i, id in ids:
    if i > 0:
      result.add(",")
    let row = daemon.virtualMachines[id]
    var state = "unknown"
    var owner = "null"
    var charged = row.chargeMilli
    var visible = viewer.administrator
    if daemon.leases.hasKey(id):
      let lease = daemon.leases[id]
      state = lease.state.stateName
      if lease.peer.kind != peerIdentityUnavailable:
        owner = $lease.peer.userId
      if lease.state.isResourceActive:
        charged = lease.resources.cpu.value
      visible = viewer.sees(ownerIdOf(lease.peer))
    if not visible:
      result.add("{\"other_owner\":true,\"state\":" & jsonEscape(state) &
        ",\"charged_cpu_milli\":" & $charged & "}")
      continue
    result.add(row.virtualMachineJson(now, state, owner, charged))
  result.add("]")

proc vmLinkJson(daemon: RunQuotaDaemon): string =
  ## The host side of the link: whether this daemon accepts guest links,
  ## and what it did with them.
  "{\"vsock_port\":" &
    (if daemon.config.vmLinkVsockPort == 0'u32: "null"
      else: $daemon.config.vmLinkVsockPort) &
    ",\"listening\":" & $daemon.vmLinkListening &
    ",\"error\":" &
      (if daemon.vmLinkError.len == 0: "null"
        else: jsonEscape(daemon.vmLinkError)) &
    ",\"links_accepted\":" & $daemon.vmLinksAccepted &
    ",\"links_refused\":" & $daemon.vmLinksRefused &
    ",\"links_timed_out\":" & $daemon.vmLinksTimedOut &
    ",\"reports_accepted\":" & $daemon.vmReportsAccepted &
    ",\"reports_refused\":" & $daemon.vmReportsRefused & "}"

proc classNames(daemon: RunQuotaDaemon): seq[string] =
  ## Every class the daemon can say something about: configured, holding
  ## capacity, waiting, or with figures. Sorted.
  var names = initHashSet[string]()
  for name in daemon.config.reservations.keys: names.incl(name)
  for name in daemon.classUsage.keys: names.incl(name)
  for name in daemon.classFigures.keys: names.incl(name)
  for lease in daemon.leases.values:
    if lease.className.len > 0 and lease.parentLeaseId == 0'u64 and
        (lease.state == leaseStateQueued or lease.state.isResourceActive):
      names.incl(lease.className)
  for name in names: result.add(name)
  result.sort()

proc classesJson(daemon: RunQuotaDaemon): string =
  ## Per class, for `runquota status --json`: its reservation, what its
  ## leases hold on the local machine and how much of that is BORROWED
  ## (above the reservation), what is PROTECTED for it now (kept from other
  ## work: its idle reserved memory always, its idle reserved CPU when it
  ## does not lend or has a request waiting), its queue, and its queue time
  ## as the daemon measured it. Inspection output only.
  let now = monoMillis()
  result = "["
  var first = true
  for name in daemon.classNames():
    let configured = daemon.config.reservations.hasKey(name)
    let reservation =
      if configured: daemon.config.reservations[name]
      else: ClassReservation(lend: true)
    let held = daemon.classUsage.getOrDefault(name, MachineUsage())
    var queued = 0
    var oldest = 0'i64
    for lease in daemon.leases.values:
      if lease.className == name and lease.parentLeaseId == 0'u64 and
          lease.state == leaseStateQueued:
        inc queued
        oldest = max(oldest, now - lease.queuedAtMillis)
    let idleCpu =
      if reservation.cpuMilli > uint64(held.cpu):
        reservation.cpuMilli - uint64(held.cpu)
      else: 0'u64
    let protectedCpu =
      if not reservation.lend or name in daemon.classesWaiting: idleCpu
      else: 0'u64
    let figures = daemon.classFigures.getOrDefault(name, ClassFigures())
    if not first: result.add(",")
    first = false
    result.add("{\"name\":" & jsonEscape(name) &
      ",\"configured\":" & $configured &
      ",\"reservation\":{\"cpu_milli\":" & $reservation.cpuMilli &
        ",\"memory_bytes\":" & $reservation.memoryBytes &
        ",\"lend\":" & $reservation.lend & "}" &
      ",\"held_cpu_milli\":" & $held.cpu &
      ",\"held_memory_bytes\":" & $held.memory &
      ",\"borrowed_cpu_milli\":" &
        $(uint64(held.cpu) - min(uint64(held.cpu), reservation.cpuMilli)) &
      ",\"borrowed_memory_bytes\":" &
        $(held.memory - min(held.memory, reservation.memoryBytes)) &
      ",\"protected_cpu_milli\":" & $protectedCpu &
      ",\"protected_memory_bytes\":" &
        $(reservation.memoryBytes - min(reservation.memoryBytes,
          held.memory)) &
      ",\"queued_leases\":" & $queued &
      ",\"oldest_queued_wait_millis\":" & $max(0'i64, oldest) &
      ",\"grants_total\":" & $figures.grants &
      ",\"wait_total_millis\":" & $figures.waitTotalMillis &
      ",\"wait_max_millis\":" & $figures.waitMaxMillis & "}")
  result.add("]")

proc admissionClassesJson(daemon: RunQuotaDaemon): string =
  ## The class keys in force, for `status` and `topology`.
  "\"admission_oversubscription\":" &
    jsonEscape(oversubscriptionText(daemon.config.oversubscriptionPermille)) &
    ",\"cpu_grant_limit_milli\":" &
      $daemon.oversubscribed(daemon.config.cpuSlots.value) &
    ",\"classes_untracked\":" & $daemon.classesUntracked &
    ",\"classes\":" & daemon.classesJson()

proc budgetAndReservedJson(daemon: RunQuotaDaemon): string =
  ## `"budget":{...},"reserved":{...}` (members): what the daemon enforces
  ## now and what granted host leases hold of it, in one shape, so a
  ## capacity tool reads occupancy as `reserved / budget` per member.
  ##
  ## THE BUDGET IN FORCE, read from `daemon.config` -- what admission reads --
  ## so a host-configuration reload shows here at once. The local machine
  ## (`DefaultMachineId`), which `normalizeTopology` copies into
  ## `cpuSlots`/`memoryBytes`/`ioSlots`; the CPU is the configured budget,
  ## not the oversubscribed grant limit (`cpu_grant_limit_milli`).
  ##
  ## POOLS ARE THE HOST-WIDE ONES (the host file's and `--pool`'s). A pool a
  ## session declared is its owner's own (`recomputePoolCaps`): two owners'
  ## `serial` are two pools with two caps, and one object of name to units
  ## cannot hold both. `topology --json` lists those per owner. `reserved`
  ## carries the units every owner holds of each host-wide pool.
  ##
  ## RESERVED is the ledger admission keeps (`applyLeaseResourceUsage`,
  ## `setLeaseCharge`): each host lease at its current charge. Sub-leases are
  ## carved out of their parent and never reach it, so they are not added
  ## twice.
  var names: seq[string] = @[]
  for name in daemon.config.namedPoolCaps.keys:
    names.add(name)
  names.sort()
  var budgetPools: seq[string] = @[]
  var reservedPools: seq[string] = @[]
  for name in names:
    budgetPools.add(jsonEscape(name) & ":" &
      $daemon.config.namedPoolCaps[name])
    reservedPools.add(jsonEscape(name) & ":" &
      $daemon.namedPoolUsage.getOrDefault(name, 0'u32))
  let usage = daemon.machineUsage.getOrDefault(DefaultMachineId,
    MachineUsage())
  "\"budget\":{\"cpu_milli\":" & $daemon.config.cpuSlots.value &
    ",\"memory_bytes\":" & $daemon.config.memoryBytes.value &
    ",\"io_slots\":" & $daemon.config.ioSlots &
    ",\"pools\":{" & budgetPools.join(",") & "}}" &
    ",\"reserved\":{\"cpu_milli\":" & $usage.cpu &
    ",\"memory_bytes\":" & $usage.memory &
    ",\"io_slots\":" & $usage.ioSlots &
    ",\"pools\":{" & reservedPools.join(",") & "}}"

proc hostIdJson(daemon: RunQuotaDaemon): string =
  ## The observation host id every row this daemon writes carries, or `null`
  ## when it has none: capture off, the identity refused, or the store still
  ## being verified (`installCapture` has not run). Never invented here.
  if daemon.observationCaptureEnabled(): jsonEscape(daemon.observationHostId)
  else: "null"

proc hardwareIdJson(daemon: RunQuotaDaemon): string =
  ## The hardware identity every row this daemon writes is stamped with,
  ## or `null` exactly when the host id is: capture off, the identity
  ## refused, or the store still being verified. Also `null` when the
  ## profile could not be established, which leaves rows without one.
  if daemon.observationCaptureEnabled() and
      daemon.observationHardwareId.len > 0:
    jsonEscape(daemon.observationHardwareId)
  else: "null"

proc statusJson(daemon: RunQuotaDaemon; viewer: Viewer): string =
  ## The `status` inspection subject: the wire status, as JSON, with the
  ## session groups and the capacity figures beside it.
  ##
  ## The admission counters, the budget and the host id are members HERE and
  ## not fields of the binary `DaemonStatus`: that message's decoder refuses
  ## trailing bytes, so growing it would stop an older client reading a newer
  ## daemon's status. `host_id` comes first
  ## after the wire members, so a reader scanning the text for it meets this
  ## one before any nested object.
  var base = inspectionStatusJson(daemon.status())
  base.setLen(base.len - 1)
  let selfWaits = daemon.selfWaitCounts
  var order: seq[string] = @[]
  for key in daemon.config.admissionOrder:
    order.add(jsonEscape($key))
  base & ",\"host_id\":" & daemon.hostIdJson() &
    ",\"hardware_id\":" & daemon.hardwareIdJson() &
    "," & daemon.admission.rejectedJson() &
    ",\"admission_passes_abandoned\":" & $daemon.passesAbandoned &
    # Identity declarations (one-way) and finishes naming an undeclared
      # task: the only place either refusal is reported.
    ",\"identity_declarations_refused\":" &
      $daemon.identityDeclarationsRefused &
    ",\"identity_references_refused\":" &
      $daemon.identityReferencesRefused &
    # HOST-LEASE REQUESTS FROM INSIDE THEIR OWN ANCESTOR'S LEASE: queued now,
      # since start, and queued now with no answer, so a host where the walk
      # cannot answer is not read as one with none (`inside_lease`).
    ",\"self_waits\":" & $selfWaits.inside &
    ",\"self_waits_total\":" & $daemon.selfWaitsTotal &
    ",\"self_wait_unknown\":" & $selfWaits.unknown &
    "," & daemon.admission.waitJson() &
    "," & daemon.budgetAndReservedJson() &
    ",\"admission_max_wait_millis\":" &
    $daemon.config.admissionMaxWaitMillis &
    ",\"admission_order\":[" & order.join(",") & "]" &
    ",\"admission_small_jobs_pass\":" & daemon.smallJobsJson() &
    ",\"admission_share_between_users\":" &
      jsonEscape($daemon.config.shareBetweenUsers) &
    "," & daemon.admissionClassesJson() &
    ",\"session_groups\":" & daemon.sessionGroupsJson(viewer) &
    ",\"capacity\":" & capacityJson(capacitySnapshot(daemon.capacityCopy()),
      metricsTextfileJson(daemon.config),
      proc (ownerKnown: bool; ownerUid: int64): bool =
      viewer.sees(if ownerKnown: some(ownerUid) else: none(int64))) &
    ",\"pressure\":" & daemon.pressureJson(psAll, "", viewer) &
    ",\"admission_prediction\":" & daemon.admissionPredictionJson() &
    ",\"backfill_hold\":" & daemon.backfillHoldJson(viewer) &
    ",\"io_pressure\":" & daemon.ioPressureJson() &
    # THE MEMORY-PRESSURE GATE (Linux PSI), `null` while it is not measured.
    ",\"memory_pressure_gate\":" & daemon.memoryPressureJson() &
    # `[machine] write_bytes_per_sec`: reported, never admitted against.
    ",\"write_bytes_per_sec\":" &
      (if daemon.config.writeBytesPerSec > 0: $daemon.config.writeBytesPerSec
        else: "null") &
    # Registered VMs and what each is charged; the link listener (host) and
    # this daemon's own link to its host (guest).
    ",\"virtual_machines\":" & daemon.virtualMachinesJson(viewer) &
    ",\"vm_link\":" & daemon.vmLinkJson() &
    ",\"host_link\":" & hostLinkJson() &
    # THIS RUN, and the lease file that carries its running leases to the
    # next one: a file it refused is named here with the version found.
    ",\"run_id\":" & jsonEscape(runIdText(daemon.runId)) &
    ",\"lease_file\":" & daemon.leaseFileJson(viewer) &
    ",\"host_config_skipped\":" & daemon.hostConfigSkippedJson() &
    ",\"warnings\":" & daemon.warningsJson() & "}"

proc planJson(plan: openArray[LeasePlanPhase]): string =
  ## A declared plan as inspected: `null` when none, else its phases.
  if plan.len == 0:
    return "null"
  result = "["
  for i, phase in plan:
    if i > 0:
      result.add(",")
    result.add("{\"cpu_milli\":" & $phase.cpuMilli &
      ",\"expected_millis\":" & $phase.expectedMillis & "}")
  result.add("]")

proc otherOwnerResourceJson(daemon: RunQuotaDaemon;
                            resources: ResourceVector): string =
  ## ``inspectionResourceJson`` for ANOTHER OWNER'S lease: the same figures,
  ## but a named pool only the host file or a flag sizes keeps its name; a
  ## pool the owner declared is that owner's and comes as
  ## ``{"other_owner_pool":true,"units":N}``.
  var shown = resources
  shown.namedPools = @[]
  result = inspectionResourceJson(shown)
  var pools = "["
  for i, demand in resources.namedPools:
    if i > 0:
      pools.add(",")
    if daemon.config.isHostWidePool(demand.name):
      pools.add("{\"name\":" & jsonEscape(demand.name) & ",\"units\":" &
        $demand.units & "}")
    else:
      pools.add("{\"other_owner_pool\":true,\"units\":" & $demand.units &
        "}")
  pools.add("]")
  result = result.replace("\"named_pools\":[]", "\"named_pools\":" & pools)

proc witnessJson(lease: LeaseRow): string

proc leasesJson(daemon: RunQuotaDaemon; viewer: Viewer;
                onlySession = sessionId(0)): string =
  ## Every lease, or one session's. ANOTHER OWNER'S LEASE is shown by
  ## capacity only (`host_administrator.sees`): its id, state, purpose,
  ## resources and width, and none of its label, command, session, process
  ## ids, VM name or diagnostic text.
  var ids: seq[uint64] = @[]
  for id, lease in daemon.leases.pairs:
    if onlySession.value == 0 or lease.sessionId.value == onlySession.value:
      ids.add(id)
  ids.sort()
  result = "{\"leases\":["
  for i, id in ids:
    if i > 0:
      result.add(",")
    let lease = daemon.leases[id]
    if not viewer.sees(ownerIdOf(lease.peer)):
      result.add("{" &
        "\"id\":" & $lease.id.value & "," &
        "\"other_owner\":true," &
        "\"state\":" & jsonEscape(lease.state.stateName) & "," &
        "\"purpose\":" & jsonEscape(lease.purpose.purposeName) & "," &
        "\"resources\":" & daemon.otherOwnerResourceJson(lease.resources) &
          "," &
        "\"width\":{\"granted_milli\":" & $lease.grantCpuMilli & "}" &
      "}")
      continue
    result.add("{" &
      "\"id\":" & $lease.id.value & "," &
      "\"session_id\":" & $lease.sessionId.value & "," &
      "\"candidate_id\":" & $lease.clientCandidateId & "," &
      "\"label\":" & jsonEscape(lease.label) & "," &
      "\"command_stats_id\":" & jsonEscape(lease.commandStatsId) & "," &
      "\"state\":" & jsonEscape(lease.state.stateName) & "," &
      "\"purpose\":" & jsonEscape(lease.purpose.purposeName) & "," &
      "\"resources\":" & inspectionResourceJson(lease.resources) & "," &
      # THE CLASS THE I/O GATE JUDGES IT BY, beside the one it is charged
        # by (`resources.io_class`, as the client sent it): a learned class
        # is judged by the gate only and charges no IO slot.
      "\"io_class\":" & jsonEscape($lease.effectiveIoClass) & "," &
      "\"io_class_learned\":" & $lease.ioClassLearned & "," &
      # THE EXPECTED PEAK the request sent (0 when none), and whether it
      # decided `resources.memory`: false when an estimate was supplied,
      # when the command already had a learned figure, or when the
      # reservation was larger.
      "\"expected_memory_bytes\":" & $lease.expectedMemoryBytes & "," &
      "\"expected_memory_applied\":" & $lease.expectedMemoryApplied & "," &
      # Whether the request said its peak depends on state outside the
      # command, which keeps its memory cap off the learned basis.
      "\"state_dependent_peak\":" & $lease.stateDependentPeak & "," &
      "\"time_limit_millis\":" & (if lease.timeLimitMillis > 0'u64:
        $lease.timeLimitMillis else: "null") & "," &
      "\"peak_memory_bytes\":" & $lease.peakMemoryBytes & "," &
      "\"process_count\":" & $lease.processCount & "," &
      # WHICH PROCESS A `supervisor_lost` LEASE IS WAITING FOR. Without it an
      # operator looking at a lease that will not go away cannot tell a
      # child that is really still running from one the reaper has not yet
      # been asked about: 0 until `LeaseRunning`, and a stamp of 0 means the
      # daemon could not read the child's start time (pid-only judgement).
      "\"child_process_id\":" & $lease.childProcessId & "," &
      "\"child_start_stamp\":" & $lease.childStartStamp & "," &
      # AND WHAT ELSE IT WAITS FOR: the cgroup of the whole tree, which can
      # still hold processes when the child is gone.
      "\"witness\":" & lease.witnessJson & "," &
      # TRUE WHEN THE CLIENT RUNS IN ANOTHER PID NAMESPACE (a container's
      # client on the host daemon): `child_process_id` is then the
      # connection's peer process, watched in the child's place, not the pid
      # the client reported (`watchedChildProcessId`).
      "\"foreign_pid_namespace\":" & $lease.foreignPidNamespace & "," &
      "\"parent_lease_id\":" & $lease.parentLeaseId & "," &
      # WHETHER A HOST-LEASE REQUEST CAME FROM INSIDE A RUNNING LEASE'S OWN
        # TREE while naming no parent, as decided when it was queued. A
        # sub-lease named its parent and carries no member.
      (if lease.parentLeaseId == 0'u64:
        "\"inside_lease\":" &
          daemon.currentInside(lease.insideLease).insideLeaseJson & ","
      else: "") &
      # A BUILD ENGINE'S SUB-LEASE and the figure it is judged by (0 when
      # the action has none); what it holds is `resources.memory_bytes`.
      "\"memory_sized\":" & $lease.subMemorySized & "," &
      "\"sized_memory_bytes\":" & $lease.subSizedBytes & "," &
      # Whether sized sub-leases of THIS lease are held to its memory.
      "\"memory_is_figure\":" & $lease.memoryIsFigure & "," &
      # RECHARGED FROM THE LEASE FILE: a lease of an earlier daemon run whose
      # child was still recorded as running; no session of this run holds it.
      "\"recharged\":" & $lease.recharged & "," &
      "\"recharged_from\":" & jsonEscape(lease.rechargedFrom) & "," &
      # NEGOTIATED WIDTH: the range asked for, the width granted, and for a
      # resizable lease the target its jobserver follows and the width it
      # last reported. `resources.cpu` is the charge, max(target, current).
      "\"width\":{\"min_milli\":" & $lease.cpuMinMilli &
        ",\"preferred_milli\":" & $lease.cpuPreferredMilli &
        # LEARNED WIDTH: the preferred width above is the command's learned
          # one, put in place of the default the client sent.
        ",\"preferred_width_learned\":" & $lease.preferredWidthLearned &
        ",\"preferred_sent_milli\":" & $lease.preferredWidthSentMilli &
        ",\"granted_milli\":" & $lease.grantCpuMilli &
        ",\"resizable\":" & $lease.resizable &
        ",\"target_milli\":" & $lease.cpuTargetMilli &
        ",\"current_milli\":" & $lease.cpuCurrentMilli &
        ",\"wanted_milli\":" & $lease.growWantedMilli &
        ",\"floor_milli\":" & $lease.floorCpuMilli &
        ",\"plan\":" & planJson(lease.plan) & "}," &
      # Granted into predicted slack (predictive admission): its tree runs
      # at the lower weight.
      "\"reclaimed\":" & $lease.reclaimed & "," &
      "\"gate_timer_grant\":" & $lease.grantedOnGateTimer & "," &
      # The registered VM this lease holds the shape of, or null.
      "\"virtual_machine\":" &
        (if daemon.virtualMachines.hasKey(id):
          jsonEscape(daemon.virtualMachines[id].name)
        else: "null") & "," &
      "\"diagnostic\":{\"code\":" & jsonEscape($lease.queueDiagnostic.code) &
        ",\"message\":" & jsonEscape(lease.queueDiagnostic.message) &
        ",\"detail\":" & jsonEscape(lease.queueDiagnostic.detail) & "}" &
    "}")
  # Only when there is one: scripts compare the empty answer as a text.
  let warnings = daemon.warningsJson()
  result.add("]" & (if warnings != "[]": ",\"warnings\":" & warnings else: "") &
    "}")

proc pinnedKeys*(config: DaemonConfig): seq[string] =
  ## The host-file keys a flag overrides for this launch, in the file's own
  ## spelling (`HostConfigReloadedMessage.pinnedByFlags`). The whole
  ## `machine` table only under `--machine local=...` (`localMachinePinned`):
  ## a `--machine` for other machines leaves the file's `[machine]` keys
  ## the local budget, so only `--cpu-milli` and `--memory-bytes` pin them.
  let flags = config.budgetFlags
  if config.localMachinePinned:
    result.add("machine")
  else:
    if flags.memoryBytes.isSome:
      result.add("machine.memory_bytes")
    if flags.cpuSlots.isSome:
      result.add("machine.cpu_milli")
  if flags.admissionMaxWaitMillis.isSome:
    result.add("admission.max-wait")
  if flags.loadLimit.isSome:
    result.add("admission.load-limit")
  var names: seq[string] = @[]
  for name in flags.pools.keys:
    names.add(name)
  names.sort()
  for name in names:
    result.add("pools." & name)

proc topologyJson(daemon: RunQuotaDaemon; viewer: Viewer): string =
  ## ``viewer`` is the caller (`host_administrator`): ANOTHER OWNER'S
  ## DECLARED POOL is a per-user record, so it is listed by its units and
  ## source only, as ``{"other_owner":true,...}``, without its name or owner.
  var machineIds: seq[string] = @[]
  for id in daemon.config.machines.keys:
    machineIds.add(id)
  machineIds.sort()
  var groupIds: seq[string] = @[]
  for id in daemon.config.cpuShareGroups.keys:
    groupIds.add(id)
  groupIds.sort()
  result = "{\"machines\":["
  for i, id in machineIds:
    if i > 0:
      result.add(",")
    let machine = daemon.config.machines[id]
    result.add("{" &
      "\"id\":" & jsonEscape(machine.id) & "," &
      "\"cpu_milli\":" & $machine.cpuSlots.value & "," &
      "\"memory_bytes\":" & $machine.memoryBytes.value & "," &
      "\"io_slots\":" & $machine.ioSlots & "," &
      "\"cpu_share_group\":" & jsonEscape(machine.cpuShareGroup) &
    "}")
  result.add("],\"cpu_share_groups\":[")
  for i, id in groupIds:
    if i > 0:
      result.add(",")
    let group = daemon.config.cpuShareGroups[id]
    result.add("{" &
      "\"id\":" & jsonEscape(group.id) & "," &
      "\"cpu_milli\":" & $group.cpuSlots.value &
    "}")
  # WHERE THE BUDGET CAME FROM, beside the budget. A machine row alone does
  # not say whether 94 GiB is the operator's file, a flag, or the 75% default,
  # and that is the first question a refused lease raises.
  #
  # A HOST-WIDE pool (file or flag) is one row. A DECLARED pool is one row
  # per owner that declares it, carrying `owner` -- the owner id from peer
  # credentials, `null` for a transport that reported none -- because two
  # owners' pools of one name are different pools with different caps. An
  # owner's declaration of a name the file or a flag sizes is not listed:
  # it is not in force while that lasts.
  var pools: seq[tuple[name, owner: string; declared: bool]] = @[]
  for name in daemon.config.namedPoolCaps.keys:
    pools.add((name: name, owner: "", declared: false))
  for owner, declared in daemon.config.declaredPools:
    for name in declared.keys:
      if not daemon.config.isHostWidePool(name):
        pools.add((name: name, owner: owner, declared: true))
  # Rows the viewer may not name go LAST, ordered by their figures only: in
  # name order, a hidden row's place among the named ones would bound its
  # name.
  proc hidden(pool: tuple[name, owner: string; declared: bool]): bool =
    pool.declared and not viewer.sees(poolOwnerId(pool.owner))
  pools.sort(proc (a, b: tuple[name, owner: string; declared: bool]): int =
    result = cmp(a.hidden, b.hidden)
    if result == 0 and a.hidden:
      # Units, then source: everything a hidden row shows. Rows equal in
      # both render identically, so their order says nothing.
      result = cmp(daemon.config.poolCapFor(a.owner, a.name),
        daemon.config.poolCapFor(b.owner, b.name))
      if result == 0:
        result = cmp(daemon.config.poolCapSource(a.name, a.owner),
          daemon.config.poolCapSource(b.name, b.owner))
    elif result == 0:
      result = cmp(a.name, b.name)
      if result == 0:
        result = cmp(a.owner, b.owner))
  result.add("],\"pools\":[")
  for i, pool in pools:
    if i > 0:
      result.add(",")
    if pool.hidden:
      result.add("{\"other_owner\":true,\"units\":" &
        $daemon.config.poolCapFor(pool.owner, pool.name) & ",\"source\":" &
        jsonEscape(daemon.config.poolCapSource(pool.name, pool.owner)) & "}")
      continue
    result.add("{\"name\":" & jsonEscape(pool.name) & ",\"units\":" &
      $daemon.config.poolCapFor(pool.owner, pool.name) & ",\"source\":" &
      jsonEscape(daemon.config.poolCapSource(pool.name, pool.owner)))
    if pool.declared:
      result.add(",\"owner\":" &
        (if pool.owner == "?": "null" else: jsonEscape(pool.owner)))
    result.add("}")
  # THE CLASS KEYS IN FORCE, beside the budget they divide.
  result.add("],\"admission_oversubscription\":" &
    jsonEscape(oversubscriptionText(daemon.config.oversubscriptionPermille)) &
    ",\"reservations\":[")
  var firstReservation = true
  for name, reservation in daemon.config.reservations.pairs:
    if not firstReservation: result.add(",")
    firstReservation = false
    result.add("{\"class\":" & jsonEscape(name) & ",\"cpu_milli\":" &
      $reservation.cpuMilli & ",\"memory_bytes\":" &
      $reservation.memoryBytes & ",\"lend\":" & $reservation.lend & "}")
  result.add("],\"host_config\":{" &
    "\"path\":" & jsonEscape(daemon.config.hostConfigPath) & "," &
    "\"source\":" & jsonEscape(daemon.config.hostConfigSource) & "," &
    "\"reloads\":" & $daemon.hostConfigReloads & "," &
    "\"reloads_refused\":" & $daemon.hostConfigReloadsRefused & "," &
    "\"pinned_by_flags\":[")
  for i, key in daemon.config.pinnedKeys:
    if i > 0:
      result.add(",")
    result.add(jsonEscape(key))
  result.add("]}}")

proc learnedWidthJson(history: openArray[WidthObservation];
                      viewer: Viewer): string =
  ## A learned row's width (`learned_width`), per owner whose runs it holds:
  ## whether a width is known, the width and the quantile peak it was
  ## rounded from, whether a run with CPU free above its grant left room
  ## above it unused, and the runs behind it, oldest first, each with
  ## whether it had that free CPU.
  ## Each owner's runs are their own: a caller sees its own, and an
  ## administrator every owner's.
  var owners: seq[int64]
  for entry in history:
    if entry.ownerId notin owners and (viewer.administrator or
        (viewer.owner.isSome and viewer.owner.get == entry.ownerId)):
      owners.add(entry.ownerId)
  owners.sort()
  result = "{\"owners\":["
  for o, owner in owners:
    if o > 0: result.add(",")
    let learned = learnedWidth(history, owner)
    result.add("{\"owner_id\":" & $owner &
      ",\"known\":" & $learned.known &
      ",\"width_milli\":" & $learned.widthMilli &
      ",\"peak_milli\":" & $learned.peakMilli &
      ",\"room_shown\":" & $learned.roomShown & ",\"runs\":[")
    var first = true
    for entry in history:
      if entry.ownerId != owner:
        continue
      if not first: result.add(",")
      first = false
      result.add("{\"peak_milli\":" & $entry.peakMilli &
        ",\"grant_milli\":" & $entry.grantMilli &
        ",\"free_above_grant\":" & $entry.freeAboveGrant & "}")
    result.add("]}")
  result.add("]}")

proc peakWindowJson(window: openArray[uint64]): string =
  ## A row's peak window, oldest first, as a JSON array of byte counts.
  result = "["
  for i, peak in window:
    if i > 0: result.add(",")
    result.add($peak)
  result.add("]")

proc recentFinishesJson(finishes: openArray[MemoryFinish]): string =
  ## A row's recent finishes, oldest first: `ran` (its peak is in the
  ## window), `stopped`, or `memory-kill` with the kill's peak and its
  ## lease's memory, which the kill rule reads.
  result = "["
  for i, finish in finishes:
    if i > 0: result.add(",")
    case finish.kind
    of mfRanToEnd: result.add("{\"kind\":\"ran\"}")
    of mfStopped: result.add("{\"kind\":\"stopped\"}")
    of mfMemoryKill:
      result.add("{\"kind\":\"memory-kill\",\"peak_bytes\":" &
        $finish.peakBytes & ",\"lease_memory_bytes\":" &
        $finish.leaseMemoryBytes & "}")
  result.add("]")

proc storedText(text: string): string =
  ## `text` read back from the estimate database, as a JSON string. A row an
  ## older daemon wrote may hold bytes that are not UTF-8 (ids were not
  ## repaired then): they are shown as U+FFFD here, and the row itself, its
  ## key included, is kept as it was.
  jsonEscape(repairedUtf8(text))

proc estimatesJson(daemon: RunQuotaDaemon; viewer: Viewer): string =
  ## ``viewer`` is the caller (`host_administrator`). The figures are the
  ## host's, as the estimate path is (a command's cost is a property of the
  ## work). A LEARNED ROW'S ``scope`` -- the launching session's name, also
  ## the first part of a CPU estimate's ``key`` -- is an identifying detail
  ## of the owners whose finishes taught THAT row (``taughtBy``; for a CPU
  ## estimate, ``cpuEstimateTeachers``). It goes only to them and to an
  ## administrator; anybody else gets ``"scope":null,"scope_withheld":true``
  ## (``"key":null`` for a CPU estimate). A session of that name open, or a
  ## row taught under the same scope for another command, grants nothing. A
  ## row written before owners were recorded is nobody's.
  ##
  ## WITHHELD ROWS COME LAST, ordered by their own rendered text: in key
  ## order a withheld row's place among the named ones would bound its scope
  ## (a caller can teach rows under names of its choosing to bisect it).
  ## Rows whose text is equal are indistinguishable, so their order says
  ## nothing.
  ##
  ## A growth declaration's ``declared_by_uid`` stays: a declaration is one
  ## host-wide record every launcher honours, and who made it is printed to
  ## every user by design, so the next reader knows who raised a cap.
  proc taught(owners: openArray[int64]): bool =
    viewer.administrator or (viewer.owner.isSome and
      viewer.owner.get in owners)
  var keys: seq[string] = @[]
  for key in daemon.estimates.keys:
    keys.add(key)
  keys.sort()
  # DECLARATIONS ARE LISTED APART FROM THE LEARNED ROWS, so nothing is
  # skipped and nothing is mistaken for something else: a declaration row
  # holds no learned figure, and listing it among the learned rows would
  # show a command with a zero admission figure that was never measured.
  var named, withheld: seq[string] = @[]
  for key in keys:
    let row = daemon.estimates[key]
    if row.scope == DeclarationScope:
      continue
    let shown = taught(row.taughtBy)
    let scopeText =
      if shown: "\"scope\":" & storedText(row.scope)
      else: "\"scope\":null,\"scope_withheld\":true"
    let text = "{" &
      scopeText & "," &
      "\"command_stats_id\":" & storedText(row.commandStatsId) & "," &
      "\"conservative_memory_bytes\":" & $row.conservativeMemoryBytes & "," &
      "\"recent_peak_memory_bytes\":" & $row.recentPeakMemoryBytes & "," &
      "\"sample_count\":" & $row.sampleCount & "," &
      "\"last_outcome\":" & $row.lastOutcome & "," &
      "\"max_observed_peak_bytes\":" & $row.maxObservedPeakBytes & "," &
      "\"declared_cap_bytes\":" & $row.declaredCapBytes & "," &
      "\"declared_by_uid\":" & $row.declaredByUid & "," &
      "\"declared_unix_millis\":" & $row.declaredUnixMillis & "," &
      "\"last_breach_cap_bytes\":" & $row.lastBreachCapBytes & "," &
      "\"last_breach_peak_bytes\":" & $row.lastBreachPeakBytes & "," &
      "\"last_breach_unix_millis\":" & $row.lastBreachUnixMillis & "," &
      "\"max_peak_unix_millis\":" & $row.maxPeakUnixMillis & "," &
      # THE SESSION THAT SET THE PEAK is the session the scope names (the
      # row is learned under `session:<name>` of the finishing session), so
      # it is withheld exactly where the scope is.
      "\"max_peak_session\":" &
        (if shown: storedText(row.maxPeakSession) else: "null") & "," &
      # THE CORROBORATED PEAK and what it is computed from: the window of
      # run peaks, oldest first, and the recent finishes the kill rule
      # counts (`memory_caps.corroboratedAdmissionBytes`).
      "\"corroborated_peak_bytes\":" & $corroboratedPeakBytes(row) & "," &
      "\"peak_window\":" & peakWindowJson(row.peakWindow) & "," &
      "\"recent_finishes\":" & recentFinishesJson(row.recentFinishes) & "," &
      "\"learned_width\":" & learnedWidthJson(row.widthHistory, viewer) &
    "}"
    if shown: named.add(text) else: withheld.add(text)
  withheld.sort()
  result = "{\"estimates\":[" & (named & withheld).join(",")
  result.add("],\"declarations\":[")
  var first = true
  for key in keys:
    let row = daemon.estimates[key]
    if row.scope != DeclarationScope:
      continue
    if not first:
      result.add(",")
    first = false
    result.add("{" &
      "\"command_stats_id\":" & storedText(row.commandStatsId) & "," &
      "\"declared_cap_bytes\":" & $row.declaredCapBytes & "," &
      "\"declared_by_uid\":" & $row.declaredByUid & "," &
      "\"declared_unix_millis\":" & $row.declaredUnixMillis &
    "}")
  result.add("],\"cpu_estimates\":[")
  var cpuKeys: seq[string] = @[]
  for key in daemon.cpuEstimates.keys:
    cpuKeys.add(key)
  cpuKeys.sort()
  named.setLen(0)
  withheld.setLen(0)
  for key in cpuKeys:
    let estimate = daemon.cpuEstimates[key]
    var shapeText = ""
    if estimate.hasShape:
      let points = estimate.shape()
      for k, value in points:
        if k > 0:
          shapeText.add(",")
        shapeText.add($value)
    var widthsText = ""
    for j, width in estimate.widths():
      if j > 0:
        widthsText.add(",")
      widthsText.add("{\"cpu_milli\":" & $width &
        ",\"expected_duration_millis\":" &
        $estimate.expectedDurationMillis(width) & "}")
    var ioShapeText = ""
    if estimate.hasIoShape:
      for k, value in estimate.ioShape():
        if k > 0:
          ioShapeText.add(",")
        ioShapeText.add($value)
    # The key is `<scope>\0<command id>`: its scope is withheld as a learned
    # row's is, by the owners who taught this estimate.
    let separator = key.find('\0')
    var shown = viewer.administrator
    if not shown:
      daemon.cpuEstimateTeachers.withValue(key, owners):
        shown = taught(owners)
    let keyText =
      if shown:
        "\"key\":" & jsonEscape(key)
      else:
        "\"key\":null,\"scope_withheld\":true,\"command_stats_id\":" &
          jsonEscape(if separator >= 0: key[separator + 1 .. ^1] else: "")
    let text = "{" & keyText & "," &
      "\"totals_seen\":" & $estimate.totalsSeen & "," &
      # The learned I/O figures and the class they give at this host's
      # `admission.io-heavy-rate`.
      "\"io_learned\":" & $estimate.ioLearned & "," &
      "\"conservative_io_rate_bytes\":" &
        (if estimate.ioLearned: $estimate.conservativeIoRateBytes()
          else: "null") & "," &
      "\"conservative_io_wait_permille\":" &
        (if estimate.ioWaitMeasured: $estimate.conservativeIoWaitPermille()
          else: "null") & "," &
      "\"learned_io_class\":" & jsonEscape(
        $estimate.learnedIoClass(daemon.config.ioHeavyRateBytes)) & "," &
      "\"io_shape_kib_per_sec\":" &
        (if estimate.hasIoShape: "[" & ioShapeText & "]" else: "null") & "," &
      "\"conservative_cpu_millis\":" & $estimate.conservativeCpuMillis() & "," &
      "\"profiles_folded\":" & $estimate.profilesFolded & "," &
      "\"contended_skipped\":" & $estimate.contendedSkipped & "," &
      "\"unjudged_skipped\":" & $estimate.unjudgedSkipped & "," &
      "\"unrepresentative_skipped\":" &
        $estimate.unrepresentativeSkipped & "," &
      "\"partial_profiles_skipped\":" &
        $estimate.partialProfilesSkipped & "," &
      # What each of the key's last finishes' profiles accounted for of the
      # run's CPU, in thousandths: what the accepted share is judged by.
      "\"profile_accounted_permille\":[" &
        estimate.accountedShares().join(",") & "]," &
      "\"shape_milli_cpu\":" & (if estimate.hasShape: "[" & shapeText & "]"
        else: "null") & "," &
      "\"expected_duration_by_width\":[" & widthsText & "]}"
    if shown: named.add(text) else: withheld.add(text)
  withheld.sort()
  result.add((named & withheld).join(","))
  result.add("]}")

proc hostMemoryPressureJson(daemon: RunQuotaDaemon): string =
  ## The `pressure` inspection subject under the memory-heavy grant rule:
  ## the source in use and THE LAST SAMPLE a grant decision took. Status
  ## does not sample -- the rule's cost is one read per memory-heavy
  ## decision and nothing between them -- so before the first such decision
  ## the level is `notSampled` and `last_sample` is null.
  let sample = daemon.lastMemorySample
  let sampled = daemon.lastMemorySampleMillis > 0
  var level = "notSampled"
  var diagnosticText = "no memory-heavy request decided yet"
  var available = true
  var lastSample = "null"
  let source =
    if sampled: sample.source
    else:
      when defined(linux): "linux-proc-meminfo"
      elif defined(macosx): "macos-host-statistics"
      else: "host"
  if sampled and not sample.ok:
    level = $pressureUnavailable
    available = false
    diagnosticText = "host memory pressure unavailable: " & sample.detail
  elif sampled:
    var usedPct = 0.0
    let sampleLevel = memoryLevel(sample.totalBytes, sample.availableBytes,
      daemon.config.memoryWarningPct, daemon.config.memoryCriticalPct, usedPct)
    level = $sampleLevel
    diagnosticText =
      if sampleLevel == pressureLow: "ok"
      else: "host memory pressure is " & levelName(sampleLevel)
    lastSample = "{\"age_millis\":" &
      $max(0'i64, monoMillis() - daemon.lastMemorySampleMillis) &
      ",\"total_bytes\":" & $sample.totalBytes &
      ",\"available_bytes\":" & $sample.availableBytes &
      ",\"base_available_bytes\":" & $sample.baseAvailableBytes &
      ",\"reclaimable_cache_bytes\":" & $sample.reclaimableCacheBytes &
      ",\"used_pct\":" & formatFloat(usedPct, ffDecimal, 2) &
      ",\"level\":" & jsonEscape($sampleLevel) & "}"
  "{\"pressure\":{\"level\":" & jsonEscape(level) & "," &
    "\"available\":" & $available & "," &
    "\"required\":" & $(daemon.config.pressureRequired) & "," &
    "\"source\":" & jsonEscape(source) & "," &
    "\"diagnostic\":" & jsonEscape(diagnosticText) & "," &
    "\"fit_rule\":true," &
    "\"heavy_bytes\":" & $daemon.config.memoryPressureHeavyBytes.value & "," &
    "\"floor_bytes\":" & $daemon.config.memoryFloorBytes & "," &
    "\"warning_pct\":" & $daemon.config.memoryWarningPct & "," &
    "\"critical_pct\":" & $daemon.config.memoryCriticalPct & "," &
    "\"samples\":" & $daemon.memorySamples & "," &
    "\"untouched_reserved_bytes\":" & $daemon.lastUntouched.bytes & "," &
    "\"untouched_leases\":" & $daemon.lastUntouched.leases & "," &
    "\"last_sample\":" & lastSample & "}}"

proc pressureJson(daemon: var RunQuotaDaemon): string =
  if daemon.hostFitRuleApplies():
    return daemon.hostMemoryPressureJson()
  let sample = daemon.configuredPressureSample()
  "{\"pressure\":{\"level\":" & jsonEscape($sample.level) & "," &
    "\"available\":" & $(sample.available) & "," &
    "\"required\":" & $(daemon.config.pressureRequired) & "," &
    "\"source\":" & jsonEscape(sample.source) & "," &
    "\"diagnostic\":" & jsonEscape(sample.diagnostic.message) & "}}"

proc observationCaptureEnabled(daemon: RunQuotaDaemon): bool =
  ## Capture is running IF AND ONLY IF both halves hold: a store that
  ## opened, and a host identity that persisted. An identity that could not
  ## be persisted is a refusal, so rows would have no honest `host_id` to
  ## carry, and statistics without a host dimension must not be written.
  ## A waiting store-file finding (the Windows narrower's) is applied first,
  ## here under the daemon-wide lock, so no capture write follows it.
  applyStoreFileFinding(daemon.observationStore)
  daemon.observationStore.captureEnabled and daemon.observationHostId.len > 0

# ---------------------------------------------------------------------------
# Aggregate publication, deferred.
#
# WHAT WAS WRONG. The first version of the published aggregate table
# published the aggregate for a stats key from inside
# `LeaseFinished`, and publishing means a synchronous drain of the
# observation writer's queue followed by `estimateFor` -- three `sqlite3`
# subprocess spawns, measured at 25 ms and 40 ms respectively on the
# completion path, all of it under the daemon-wide lock that every other
# connection worker is waiting on. `flushObservationWriter`'s own contract
# says "for the read path, never for the write path", and a completion
# report IS the write path. The socket baseline measured the consequence from outside: a
# `LeaseFinished` round trip cost 21.9 ms with capture on and 47.8 us with
# it off, 2.4 s of a 92 s build.
#
# WHAT REPLACED IT. The completion path now MARKS THE KEY DIRTY -- one
# lock, one string compare per resident key, no IO -- and a background
# thread does the flush, the query and the publication. Nobody is waiting
# on that thread, which is what makes its flush legitimate under the same
# contract that forbids the old one.
#
# WHAT DID NOT CHANGE IS THE NUMBER. The thread flushes before it queries,
# so the aggregate it publishes still includes the run that dirtied the
# key, and it publishes exactly what `estimateFor` answers -- the same call
# `answerStats` makes, over the same rows, for the same profile. Only WHEN
# a figure appears moved; WHAT appears is byte-identical, which is what
# `t_stats_table_cache_control` measures and what keeps the table a cache
# rather than a second source of truth.
#
# DIRTY KEYS COALESCE, and that is a second, larger win: a build that
# finishes forty actions of one kind inside one interval publishes that
# key ONCE. The old path queried per completion.
#
# NOTHING IS READ BACK, still. The publisher writes; the daemon's own
# decisions are taken from `daemon.estimates`, its private learned table,
# exactly as before. Deferring changed which thread writes the segment and
# not who reads it, and nothing below ever consults it.
# ---------------------------------------------------------------------------

const
  PublicationIntervalMillis = 25
    ## The observation writer's own drain cadence. Matching it means a
    ## publication almost always finds its rows already written and its
    ## flush finds nothing to do.
  MaxPendingPublications = 4096
    ## BOUNDED, LIKE EVERY OTHER QUEUE HERE. A host whose distinct stats
    ## keys arrive faster than they can be aggregated must lose
    ## publications rather than memory: the published table is a cache, an
    ## absent entry costs a round trip and no correctness, and an unbounded
    ## list would turn a busy build into a growing daemon. The bound is far
    ## above the segment's own slot count, so it is reached only by a
    ## workload the table could not have held anyway.

# THE PENDING SET IS NOT A `seq[string]`, and under ORC it cannot be.
#
# It is written by CONNECTION WORKERS -- `markAggregateDirty` is reached from
# `LeaseFinished`, served by whichever worker picked the connection up -- and
# it is drained by `publishDirtyAggregates`, whose LAST call is the one
# `stopAggregatePublisher` provokes. `serve` joins every connection worker
# before it stops the publisher, so that final drain frees a payload and a
# set of key strings that were allocated by threads which no longer exist.
#
# Under ORC every thread has its own allocator region (`var allocator
# {.rtlThreadVar.}: MemRegion`, `system/mmdisp.nim`) and every chunk records
# the region that owns it; `rawDealloc` hands a foreign chunk back through
# `addToSharedFreeList` / `addToSharedFreeListBigChunks`, both of which
# DEREFERENCE `chunk.owner`. That is sound while the owner thread exists and
# undefined once it does not, because the region lives in the thread's TLS.
# `publicationLock` is not the answer and never was: it serialises ACCESS,
# and this is a question of OWNERSHIP. Nor is `allocShared`, which under ORC
# is `allocImpl` verbatim with exactly the same per-thread ownership.
#
# `OwnedStrings` holds the keys in the C allocator instead -- one arena for
# the whole process, no notion of an owning thread -- so WHICH thread frees
# them, and WHEN, stops mattering. `runquota_observation_store/ambient` took
# the same medicine for its live self-report set; this is that pattern, and
# the module carries the full argument.
var
  publicationLock: Lock
  publicationThread: Thread[void]
  publicationPending: OwnedStrings
  publicationStop = false
  publicationActive = false
  publicationsRequested = 0'u64
  publicationsCoalesced = 0'u64
  publicationsCompleted = 0'u64
  publicationsDropped = 0'u64

# ARMED AT MODULE INITIALISATION, for the reason ``writer.nim`` sets out at
# length over the same line. The lazy `ensure` proc that stood here was a
# plain ``bool`` gating an ``initLock``, and while ``serve`` does call
# ``startAggregatePublisher`` on the main thread before it accepts a
# connection, that is a lifecycle argument and not an invariant: the FIRST
# statement of `libs/runquota_daemon/tests/t_publication_queue_ownership.nim`
# creates sixty-four threads that all call ``notePendingKey``, so this
# module's first touch really is concurrent in code that ships in this repo.
# Module initialisation runs inside ``NimMain``, before any thread exists.
initLock(publicationLock)

proc notePendingKey(statsKey: string) =
  ## The queue itself: coalescing, the bound, and the counters that describe
  ## both. Separated from `markAggregateDirty`'s three guards because THE
  ## QUEUE IS THE PART WITH A LIFETIME PROBLEM -- it is written by connection
  ## workers and drained after they have been joined -- and a property about
  ## which thread owns its storage has to be drivable without also standing
  ## up a publisher, a store and a lease.
  ##
  ## `libs/runquota_daemon/tests/t_publication_queue_ownership.nim` drives
  ## exactly this proc and `takePendingKeys` below.
  acquire(publicationLock)
  try:
    inc publicationsRequested
    for i in 0 ..< publicationPending.len:
      if publicationPending.equalsAt(i, statsKey):
        # ALREADY DIRTY. One publication answers both completions, because
        # what is published is the aggregate as of the query, not a delta.
        inc publicationsCoalesced
        return
    if publicationPending.len >= MaxPendingPublications:
      # DROPPED AND COUNTED, never blocked: recording must not
      # perturb the work being observed, and waiting here would perturb it
      # exactly as the synchronous publication used to.
      inc publicationsDropped
      return
    if not publicationPending.add(statsKey):
      # THE ONE CONDITION A QUEUE CANNOT RECORD ITS WAY OUT OF is the machine
      # having no memory to record in. Folded into the same counter as the
      # bound above, and for the same reason: an unpublished key costs a
      # round trip and no correctness.
      inc publicationsDropped
  finally:
    release(publicationLock)

proc takePendingKeys(): seq[string] =
  ## Empties the queue, handing the keys back as ordinary Nim strings
  ## allocated on the CALLING thread. The one drain, used by the publisher
  ## thread's interval pass and by its final pass at shutdown.
  acquire(publicationLock)
  try:
    publicationPending.takeAll()
  finally:
    release(publicationLock)

proc markAggregateDirty(daemon: var RunQuotaDaemon; statsKey: string) =
  ## Records that one key's aggregate is out of date. NO IO, and none of
  ## the three guards below have moved: they are the same conditions
  ## `publishAggregate` used to apply before doing any work, applied in the
  ## same place, so a daemon with no table, a lease with no stats key and a
  ## daemon with capture off all still publish nothing at all.
  if not daemon.statsPublisher.available: return
  if statsKey.len == 0: return
  if not daemon.observationCaptureEnabled: return
  notePendingKey(statsKey)

proc aggregatePublicationJson(): string =
  "\"aggregate_publication\":{" &
    "\"requested\":" & $publicationsRequested & "," &
    "\"coalesced\":" & $publicationsCoalesced & "," &
    "\"published\":" & $publicationsCompleted & "," &
    "\"dropped\":" & $publicationsDropped & "," &
    # THE COUNT THAT MAKES THE RULE TESTABLE. A synchronous drain per
      # finished lease is the defect; a drain per query and a drain per
      # publication batch are not. Only a counter can tell those apart from
      # outside, and without one the regression is invisible in every
      # functional assertion the suite makes.
    "\"synchronous_drains\":" & $observationWriterFlushes() & "," &
    # ONE STORE READ PER KEY, NOT PER PUBLICATION: how often a
    # key's fold was seeded from the store, how often that read failed, and
    # how often retention or a merge made every fold be read again.
    "\"fold_seeds\":" & $aggregateFoldSeeds() & "," &
    "\"fold_seed_failures\":" & $aggregateFoldSeedFailures() & "," &
    "\"fold_discards\":" & $aggregateFoldDiscards() &
  "}"

proc retentionJson(intervalMillis: int): string =
  ## THE SCHEDULED PASS, READABLE FROM OUTSIDE THE DAEMON.
  ##
  ## Retention is work nobody asks for, so when it stops there is no
  ## request to fail and no client to tell. "The store is being bounded"
  ## and "the store quietly stopped being bounded" are the same state to
  ## every consumer and completely different facts to an operator, and
  ## these counters are the only thing that can separate them.
  ##
  ## ``deferred`` and ``forced`` are reported APART for the same reason. A
  ## host that never goes idle looks identical to one being swept on
  ## schedule in every other figure here, and which of the two it is
  ## decides whether the bound is being honoured or merely intended.
  "\"retention\":{" &
    "\"active\":" & $retentionSweeperActive() & "," &
    "\"interval_millis\":" & $intervalMillis & "," &
    "\"sweeps_started\":" & $retentionSweepsStarted() & "," &
    "\"sweeps_finished\":" & $retentionSweepsFinished() & "," &
    "\"deferred\":" & $retentionSweepsDeferred() & "," &
    "\"forced\":" & $retentionSweepsForced() & "," &
    "\"failures\":" & $retentionSweepFailures() & "," &
    "\"executions_removed\":" & $retentionExecutionsRemoved() & "," &
    "\"extension_rows_removed\":" & $retentionExtensionRowsRemoved() & "," &
    "\"carried_rows_removed\":" & $retentionCarriedRowsRemoved() & "," &
    "\"ambient_samples_removed\":" & $retentionAmbientSamplesRemoved() & "," &
    # WALL-CLOCK INSTANTS, NOT A DURATION. A caller that wants to know
      # whether something it did fell inside a pass needs both edges of the
      # pass on the same clock its own timestamps came from; a duration
      # answers a different question and cannot be turned back into this one.
    "\"last_pass_started_at_unix_millis\":" &
      $retentionLastPassStartedAtUnixMillis() & "," &
    "\"last_pass_finished_at_unix_millis\":" &
      $retentionLastPassFinishedAtUnixMillis() & "," &
    "\"last_detail\":" & jsonEscape(retentionLastDetail()) &
  "}"

proc ambientSamplingJson(intervalMillis: int): string =
  ## THE SAMPLER, READABLE FROM OUTSIDE THE DAEMON, for the reason
  ## `retentionJson` gives: it is work nobody asks for, on a timer, so "it
  ## is sampling" and "it stopped" are the same state to every client.
  ##
  ## ``ticks`` counts cadence firings whether or not anything was written,
  ## and a tick is counted in the same lock hold as the host reading it
  ## takes, so ``ticks >= 1`` also says the first reading has completed.
  ## That is a fact a caller outside the process can need: the first
  ## reading is where the sampler lazily opens what it keeps for the
  ## daemon's life (on Windows, a PDH query of some 130 handles), and a
  ## caller measuring the daemon's resources has to be able to start after
  ## it rather than across it.
  "\"ambient_sampling\":{" &
    "\"active\":" & $ambientSamplerActive() & "," &
    "\"interval_millis\":" & $intervalMillis & "," &
    "\"ticks\":" & $ambientSamplerTicks() & "," &
    "\"taken\":" & $ambientSamplesTaken() & "," &
    "\"written\":" & $ambientSamplesWritten() & "," &
    "\"dropped\":" & $ambientSamplesDropped() & "," &
    "\"failures\":" & $ambientSampleFailures() &
  "}"

proc daemonMeasurementsJson(config: DaemonConfig): string =
  let taken = daemonMeasurements(config)
  result = "{"
  var first = true
  for m in Measurement:
    if not first:
      result.add(',')
    first = false
    let info = measurementRegistry[m]
    let state =
      if not info.implemented: "not-implemented"
      elif info.side == measuredByClient: "client"
      elif m in taken: "on"
      else: "off"
    result.add("\"" & $m & "\":\"" & state & "\"")
  result.add('}')

proc fleetJson(daemon: RunQuotaDaemon): string =
  ## `runquota fleet status`: whether this host ships, the journal's cursor
  ## and backlog, the shipper's backoff and the pruned counts. A few small
  ## reads of the daemon-owned fleet tables; in WAL mode a reader never
  ## waits on the writer or a retention pass, so this is safe under the
  ## daemon lock.
  # The shipper's configuration, which it reads here, running as the
  # daemon's account: paths only, never the token.
  proc orNull(text: string): string =
    if text.len > 0: jsonEscape(text) else: "null"
  var json = "{\"configured\":" & $daemon.config.fleetConfigured &
    ",\"fleet_ship\":" & $daemon.config.fleetShipOn &
    ",\"hub\":" & orNull(daemon.config.fleetHub) &
    ",\"token_file\":" & orNull(daemon.config.fleetTokenFile) &
    ",\"hub_ca_file\":" & orNull(daemon.config.fleetHubCaFile) &
    ",\"defer_while_leased\":" & $daemon.config.fleetDeferWhileLeased
  if not daemon.observationCaptureEnabled():
    return json & ",\"journal_on\":false,\"store\":null}"
  let status = daemon.observationStore.fleetStatus()
  if not status.ok:
    return json & ",\"journal_on\":false,\"store\":{\"error\":" &
      jsonEscape(status.detail) & "}}"
  var pruned: seq[string] = @[]
  for (table, rows) in status.unshippedPruned:
    pruned.add(jsonEscape(table) & ":" & $rows)
  proc optMillis(value: Option[int64]): string =
    if value.isSome: $value.get else: "null"
  json & ",\"journal_on\":" & $status.journalOn &
    ",\"store\":{\"acked_seq\":" & $status.ackedSeq &
    ",\"last_exported_seq\":" & $status.lastExportedSeq &
    ",\"backlog\":" & $status.backlog &
    ",\"last_success_at_unix_millis\":" &
      optMillis(status.lastSuccessAtUnixMillis) &
    ",\"consecutive_failures\":" & $status.consecutiveFailures &
    ",\"next_attempt_at_unix_millis\":" &
      optMillis(status.nextAttemptAtUnixMillis) &
    ",\"last_error\":" & (if status.lastError.len > 0:
    jsonEscape(status.lastError) else: "null") &
    ",\"deferring_since_unix_millis\":" &
      optMillis(status.deferringSinceUnixMillis) &
    ",\"forced_after_deferral\":" & $status.forcedAfterDeferral &
    # Counter rows that could not be parsed are left out of the counts and
    # counted here, never read as 0.
    ",\"unshipped_pruned_unparsed\":" & $status.unshippedPrunedUnparsed &
    # Counters that could not be read are unknown, not zero: null, with why.
    (if status.unshippedPrunedFailure.len > 0:
      ",\"unshipped_pruned\":null,\"unshipped_pruned_error\":" &
        jsonEscape(status.unshippedPrunedFailure) & "}}"
    else:
      ",\"unshipped_pruned\":{" & pruned.join(",") & "}}}")

# ---------------------------------------------------------------------------
# Store answers off the lock: at most `StoreAnswerSlots[kind]` of each kind
# at once, A LIMIT PER KIND
#
# A sizing answer reads and replays, and a stats answer reads and folds,
# outside `sharedDaemon.lock` (`handleSizingQuery`, `handleStatsQuery`), so
# N clients could otherwise hold N bounded but large reads in memory at
# once. Each kind has slots of its own, so neither waits for the other: a
# sizing answer can take minutes on a loaded host, and a stats query that
# waited behind two of them would pass its client's reply timeout. At most
# 2 + 1 answers read the store at once. One more of a kind waits HERE, on its own condition
# variable, before it has taken the daemon lock, before the writer or
# sampler locks (its drain is done), before any read transaction, and
# before its snapshot, so the snapshot is not stale from the wait. All it
# holds is its own connection worker, and workers start one per
# connection, so the wait takes nothing another connection, admission
# included, needs. PROVISIONAL: 2 until one answer's memory at the read
# limits is measured.
# ---------------------------------------------------------------------------

type StoreAnswerKind = enum
  sakSizing, sakStats

const StoreAnswerSlots: array[StoreAnswerKind, int] = [2, 1]
  ## Sizing 2, stats 1.

var
  storeSlotLock: Lock
  storeSlotFree: array[StoreAnswerKind, Cond]
  storeSlotsTaken: array[StoreAnswerKind, int]
    ## Guarded by `storeSlotLock`.
  storeAnswersRunning: array[StoreAnswerKind, Atomic[int]]
    ## `sizing_answers_running`, `stats_answers_running`: answers of that
    ## kind holding a slot now.
  storeAnswersWaited: array[StoreAnswerKind, Atomic[int64]]
    ## `sizing_answers_waited`, `stats_answers_waited`: answers of that kind
    ## that found every slot taken.

initLock(storeSlotLock)
for kind in StoreAnswerKind:
  initCond(storeSlotFree[kind])

proc takeStoreSlot(kind: StoreAnswerKind) =
  acquire(storeSlotLock)
  try:
    if storeSlotsTaken[kind] >= StoreAnswerSlots[kind]:
      discard storeAnswersWaited[kind].fetchAdd(1)
      while storeSlotsTaken[kind] >= StoreAnswerSlots[kind]:
        wait(storeSlotFree[kind], storeSlotLock)
    inc storeSlotsTaken[kind]
    discard storeAnswersRunning[kind].fetchAdd(1)
  finally:
    release(storeSlotLock)

proc releaseStoreSlot(kind: StoreAnswerKind) =
  acquire(storeSlotLock)
  try:
    dec storeSlotsTaken[kind]
    discard storeAnswersRunning[kind].fetchSub(1)
    signal(storeSlotFree[kind])
  finally:
    release(storeSlotLock)

proc observationsJson(daemon: RunQuotaDaemon): string =
  ## The write path's own honesty, readable from outside the daemon.
  ##
  ## ``rqLeaseObservation`` is one-way, so a client is never told that its
  ## report was refused — which leaves nowhere else for the rule "every
  ## dropped observation MUST be counted" to be satisfied on this path.
  ## ``rejected`` is that count. ``self_reports_reaped`` is the crash
  ## exit's, and it is here rather than inferred because "the leak is
  ## closed" and "the leak was never exercised" produce identical stores.
  ##
  ## ``self_cpu_pct``/``self_rss_bytes`` are the SUMS, reported beside the
  ## count because a count cannot distinguish "the report was refused" from
  ## "the report was applied and then replaced" — which is exactly what a
  ## partially-applied report would look like: same number of live reports,
  ## different figures in them.
  # A waiting store-file finding first, so the status below is current.
  applyStoreFileFinding(daemon.observationStore)
  "{\"observations\":{" &
    "\"capture_enabled\":" & $(daemon.observationCaptureEnabled()) & "," &
    "\"store_path\":" & jsonEscape(daemon.observationStore.path) & "," &
    # WHY capture is or is not on, which `capture_enabled` cannot say: in
      # particular `verifying`, the window after the endpoint is bound and
      # before the store's open-time check has returned.
    "\"store_status\":" & jsonEscape($daemon.observationStore.status) & "," &
    # AND THE STORE'S OWN WORDS FOR IT: which file, which write, which
    # check. Printed once at startup otherwise, so a store that degraded
    # mid-run -- a failed write, or the Windows narrowing pass -- said why
    # nowhere a caller could ask.
    "\"store_report\":" &
      jsonEscape(observationStoreReport(daemon.observationStore)) & "," &
    # WHETHER THE STORE CAN BE READ, which `store_status` cannot say: a store
    # that is open may still fail its reads. KINDS AND COUNTS ONLY; the
    # database's own text, which can name the file, is in the daemon's log.
    # `store_healthy` is false while the owner table cannot be read or the
    # latest read failed. While `owner_table` is `unread`, every row that
    # names an owner is dropped and counted in `owner_rows_dropped`, and
    # the table is read again at most every 30 s (`owner_table_retries`).
    "\"store_healthy\":" & $(not daemon.owners.unread and
      (daemon.observationStore.isNil or
        daemon.observationStore.lastReadFailure == rfNone)) & "," &
    "\"store_read_failures\":" &
      $(if daemon.observationStore.isNil: 0'i64
      else: daemon.observationStore.readFailures) & "," &
    "\"store_read_failure\":" & jsonEscape($(
      if daemon.observationStore.isNil: rfNone
      else: daemon.observationStore.lastReadFailure)) & "," &
    "\"owner_table\":" & jsonEscape(
      if daemon.owners.unread: "unread" else: "read") & "," &
    "\"owner_table_failure\":" & jsonEscape($daemon.owners.unreadFailure) &
      "," &
    "\"owner_rows_dropped\":" & $daemon.owners.rowsDropped & "," &
    "\"owner_table_retries\":" & $daemon.owners.readRetries & "," &
    "\"write_stats_disabled\":" & $(daemon.config.writeStatsDisabled) & "," &
    "\"fleet\":" & daemon.fleetJson() & "," &
    "\"accepted\":" & $daemon.observationsAccepted & "," &
    "\"rejected\":" & $daemon.observationsRejected & "," &
    "\"live_self_reports\":" & $liveSelfReports().len & "," &
    "\"self_cpu_pct\":" & $sumSelfCpuPct(liveSelfReports()) & "," &
    "\"self_rss_bytes\":" & $sumSelfRssBytes(liveSelfReports()) & "," &
    "\"self_reports_reaped\":" & $daemon.selfReportsReaped & "," &
    "\"lost_leases_reaped\":" & $daemon.lostLeasesReaped & "," &
    "\"deferred_batches_accepted\":" & $daemon.deferredBatchesAccepted & "," &
    "\"deferred_batches_refused\":" & $daemon.deferredBatchesRefused & "," &
    "\"deferred_executions_recorded\":" &
      $daemon.deferredExecutionsRecorded & "," &
    # A WHOLE EXECUTION LOST, not a sample of a live one, which is why it
    # is not folded into `rejected`. The client was told its finish was
    # acknowledged -- it had to be, or the lease would strand -- so this
    # is the only place the loss is visible at all.
    "\"executions_contradictory\":" & $daemon.observationsContradictory & "," &
    # A CONNECTION THAT DIED RATHER THAN BEING SERVED -- or one this daemon
    # never managed to accept; `noteConnectionFailure` states the whole
    # population, which is wider than "a connection". This used to be
    # unobservable for the simplest of reasons: it killed the daemon, so
    # there was nothing left to ask.
    "\"connections_failed\":" & $daemon.connectionsFailed & "," &
    # STORE ANSWERS OFF THE LOCK, per kind: how many hold a slot now (at most
    # `StoreAnswerSlots` of that kind), and how many ever waited for one.
    "\"sizing_answers_running\":" & $storeAnswersRunning[sakSizing].load &
      "," &
    "\"sizing_answers_waited\":" & $storeAnswersWaited[sakSizing].load & "," &
    "\"stats_answers_running\":" & $storeAnswersRunning[sakStats].load & "," &
    "\"stats_answers_waited\":" & $storeAnswersWaited[sakStats].load & "," &
    # OWNERS. `owner_records` counts `users` upserts queued -- one per
    # principal first seen, one per rename -- `owner_records_written` and
    # `owner_records_lost` what became of them (kept out of `queued` and
    # `dropped`, which count observations), and `owner_collisions_refused`
    # the Hellos turned away because their owner id already belonged to a
    # different principal.
    "\"owners_known\":" & $daemon.owners.known.len & "," &
    "\"owner_records\":" & $daemon.owners.records & "," &
    "\"owner_records_written\":" & $ownerRecordsWritten() & "," &
    "\"owner_records_lost\":" & $ownerRecordsLost() & "," &
    "\"owner_collisions_refused\":" & $daemon.owners.collisionsRefused & "," &
    # Extension rows: same reasoning as ``rejected`` above. ``rqExtensionRow`` is
    # one-way, so a client is never told its row was refused, and this is
    # the only place the loss can be counted.
    "\"extension_rows\":" & $daemon.observationExtensionRows & "," &
    "\"extension_rows_refused\":" &
      $daemon.observationExtensionRowsRefused & "," &
    # Of those, the run-keyed rows refused for their run's caps
    # (`MaxRunExtensionRowsPerRun`, `MaxRunExtensionRowsPerRunExtension`).
    "\"run_extension_rows_capped\":" &
      $daemon.observationRunExtensionRowsCapped & "," &
    # THE COUNT THAT MAKES THE ROW PATH'S RULE TESTABLE, for the same
    # reason `synchronous_drains` exists below. Reading the extension
    # registry out of the database once per declaration is the design;
    # reading it once per ROW is a subprocess spawn per observed execution,
    # and both write byte-identical stores. Nothing but a count can tell
    # them apart from outside.
    "\"extension_registry_reads\":" &
      $daemon.observationStore.registryReads & "," &
    "\"queued\":" & $observationsWritten() & "," &
    "\"dropped\":" & $observationsDropped() & "," &
    "\"write_failures\":" & $observationWriteFailures() & "," &
    # WHY the latest failed batch failed, as SQLite said it: "" while
    # `write_failures` is 0. A count alone said rows were lost and nothing
    # about which constraint or which disk lost them.
    "\"last_write_error\":" & jsonEscape(observationLastWriteError()) & "," &
    # RUN END RECORDS: written, and never written (the store refused every
    # attempt, or the writer was inactive). A lost one leaves its run
    # reading from its registration row alone.
    "\"run_ends_written\":" & $observationRunEndsWritten() & "," &
    "\"run_ends_lost\":" & $observationRunEndsLost() & "," &
    # RUNS STILL OWED THEIR `runs` ROW: refused by the queue, or handed
    # back by the writer after their batches rolled back, and offered again
    # ahead of each run's next row (`runRowQueued`). Not 0 while the queue
    # is full or the store refuses writes; back to 0 once each row is
    # queued or its run has ended.
    "\"run_rows_owed\":" & $daemon.observationRunsOwed.len & "," &
    # THE LEARNED-ESTIMATE STORE'S OWN LOSSES, for exactly the reason
    # `connections_failed` above is here. `noteEstimateWriteFailure` counts
    # every dropped batch and prints the FIRST one -- said once, because a
    # store that is failing fails on every batch and an unbounded log is an
    # outage of its own -- and until this line the count had no consumer
    # outside its own module. An operator therefore got one line of stdout,
    # printed at the first failure, for a store that may have been dropping
    # every batch since.
    #
    # THE POLICY IS UNCHANGED and deliberately so: not raising is correct
    # (degrade, never fail), because a learned estimate is a cache and a daemon that
    # stopped granting leases because it forgot how much memory a command
    # used last time has failed at its actual job. What changes here is only
    # that the number can be RETRIEVED.
    #
    # BATCHES AND ROWS SEPARATELY, because one dropped batch is not one
    # dropped estimate and a reader cannot derive either from the other.
    "\"estimate_write_failures\":" & $estimateWriteFailures() & "," &
    "\"estimate_write_failed_rows\":" & $estimateWriteFailedRows() & "," &
    # ROWS THE WRITER COMMITTED: how often the store is actually written,
    # which the refresh interval keeps below the finish rate.
    "\"estimate_rows_written\":" & $estimateRowsWritten() & "," &
    aggregatePublicationJson() & "," &
    retentionJson(daemon.config.retentionSweepIntervalMillis) & "," &
    ambientSamplingJson(daemon.config.ambientSampleIntervalMillis) & "," &
    # THE MEASUREMENT SWITCHES IN FORCE, every registered name, so a caller
    # that turned one off (the overhead gate, first of all) can confirm the
    # daemon it is measuring is the one it configured rather than assume it.
    # Client-side measurements are switched in the client and reported
    # here as `client`.
    "\"measurements\":" & daemonMeasurementsJson(daemon.config) &
  "}}"

# ---------------------------------------------------------------------------
# The read path. `runquotad` is the ONLY sanctioned reader of the
# observation store, so everything below is the whole of what a client can
# learn from it.
# ---------------------------------------------------------------------------

# The wire enums mirror the store's, and the mapping below assumes they do.
# Asserted rather than commented: an enum that gained a case on one side
# only would otherwise translate silently into the wrong one.
static:
  doAssert ord(high(StatsScopeWire)) == ord(high(StatsScope))
  doAssert ord(high(ProfileSpanWire)) == ord(high(ProfileSpan))
  doAssert ord(high(StatsKnowledgeWire)) == ord(high(StatsKnowledge))

proc toStore(scope: StatsScopeWire): StatsScope =
  StatsScope(ord(scope))

proc toStore(span: ProfileSpanWire): ProfileSpan =
  ProfileSpan(ord(span))

proc toWire(span: ProfileSpan): ProfileSpanWire =
  ProfileSpanWire(ord(span))

proc toWire(knowledge: StatsKnowledge): StatsKnowledgeWire =
  StatsKnowledgeWire(ord(knowledge))

proc toWire(profile: ProfileIdentity): ProfileIdentityWire =
  ProfileIdentityWire(
    hostId: profile.hostId,
    # THE WIRE KEEPS ITS FIELD NAMES (schema 12): `profile_id` and
      # `profile_hash` both carry the hardware identity, which is its own
      # content address, and the host travels beside it as before.
    profileIdPresent: profile.hardwareId.isSome,
    profileId: profile.hardwareId.get(""),
    profileHash: profile.hardwareId.get(""),
    cpuModel: profile.cpuModel,
    logicalCores: uint64(max(0'i64, profile.logicalCores)))

proc nonNegative(value: int64): uint64 =
  uint64(max(0'i64, value))

proc statsOwnerUid(context: ConnectionContext): Option[int64] =
  ## FROM PEER CREDENTIALS, never from anything the caller declared.
  ## ``none`` when the transport cannot report them, and the caller below
  ## turns that into an EMPTY uid-scoped answer rather than a host-wide
  ## one: a scope-to-me query with nobody to scope to must not silently
  ## become a scope-to-everybody query. On Windows the id is the SID's hash
  ## (``runquota_core/owner_id``), which is what ``executions.owner_uid``
  ## holds for that user's rows.
  ownerIdOf(context.peer)

const
  DefaultSizingSinceMillis = 30'i64 * 24 * 3600 * 1000
    ## `--since 30d`, the specification's default window.
  SizingExportPageBytes = 768 * 1024
    ## How much of the sizing export one answer carries. Below the 1 MiB
    ## frame limit with room for the envelope; a larger export is read in
    ## pages (`offset`).

const OwnerScopedStatsSubjects* = {statsSubjectExecutions,
    statsSubjectExtensionRows, statsSubjectExport}
  ## The stats subjects whose rows are scoped to their owner. While the owner
  ## table cannot be read (``owners.unread``) they answer unavailable: the
  ## daemon cannot vouch for whose rows are whose. A distribution and a
  ## ranking are aggregates over a key and stay.

proc ownerTableUnavailable*(failure: ReadFailure): Diagnostic =
  ## The answer to an owner-scoped question while the owner table cannot be
  ## read. The kind only; the database's text stays in the daemon's log.
  diagnostic(diagUnavailable,
    "owner-scoped answers are unavailable: the owner table cannot be read (" &
      $failure & ")", "try again later; runquota status shows why")

type SizingSnapshot = object
  ## Everything a sizing answer needs from the daemon, taken under
  ## `sharedDaemon.lock` in microseconds; the answer itself
  ## (`answerSizing`) needs no lock.
  store: ObservationStore
    ## A path-addressed copy (`declarationHandle`), safe on any thread; nil
    ## while capture is off.
  captureOn: bool
  verifying: bool
    ## The store is still being verified (`installCapture` has not run):
    ## capture is not on YET, which is not "capture is off".
  hostId: string
  hardwareId: string
  writeBytesPerSec: int64
  openRunIds: HashSet[string]
  takenAtUnixMillis: int64
  ownersUnread: bool
    ## The owner table cannot be read (``owners.unread``): an export, which
    ## is rows scoped to their owner, is not answered.
  ownersUnreadFailure: ReadFailure

proc sizingSnapshot(daemon: RunQuotaDaemon): SizingSnapshot =
  result.captureOn = daemon.observationCaptureEnabled()
  if result.captureOn:
    result.store = daemon.observationStore.declarationHandle()
  elif not daemon.observationStore.isNil:
    result.verifying = daemon.observationStore.status == ssVerifying
  result.hostId = daemon.observationHostId
  result.hardwareId = daemon.observationHardwareId
  result.writeBytesPerSec = daemon.config.writeBytesPerSec
  result.openRunIds = initHashSet[string]()
  for id in daemon.sessions.keys:
    if daemon.observationRunIds.hasKey(id):
      result.openRunIds.incl(daemon.observationRunIds[id])
  result.takenAtUnixMillis = unixMillisNow()
  result.ownersUnread = daemon.owners.unread
  result.ownersUnreadFailure = daemon.owners.unreadFailure

proc answerSizing(snap: SizingSnapshot; context: ConnectionContext;
                  msg: QuerySizingMessage; refusal: var string;
                  notReady: var string): string =
  ## Answers `QuerySizing` (the replay is ``sizing_replay``'s numbered
  ## definition) from ``snap``, without the daemon lock. ``refusal`` is set, and nothing answered,
  ## for a query the daemon cannot answer as asked (no project for a
  ## replay, an N of 0).
  if msg.what in {swSizing, swExport} and msg.project.len == 0:
    refusal = "a sizing replay or export needs --project"
    return ""
  if msg.what == swSizing:
    if msg.cpus.len == 0:
      refusal = "a sizing replay needs --cpus N[,N...]"
      return ""
    for n in msg.cpus:
      if n == 0'u32 or n > 1_000_000'u32:
        refusal = "--cpus takes counts from 1 to 1000000, got " & $n
        return ""
  # NOT READY IS NOT CAPTURE-OFF. `serve` binds the endpoint before the
  # store's open-time check ends, so for that time capture is not on yet,
  # though it may be about to be. Answering `capture-off` would say
  # "nothing will be recorded"; the fleet export answers "not ready" for
  # the same window, and so does this.
  if snap.verifying:
    notReady = "observation store not ready: it is still being verified; " &
      "ask again shortly"
    return ""
  # AN EXPORT IS ROWS, each its owner's: while the owner table cannot be
  # read nobody can vouch for whose they are. A profile and a replay are
  # aggregates and are answered.
  if msg.what == swExport and snap.ownersUnread:
    notReady = ownerTableUnavailable(snap.ownersUnreadFailure).message
    return ""
  let q =
    if msg.quantilePpm == 0'u32: DefaultSizingQuantile
    else: float64(msg.quantilePpm) / 1_000_000.0
  let now = snap.takenAtUnixMillis
  let since =
    if msg.sinceMillis == 0'u64: DefaultSizingSinceMillis
    else: int64(min(msg.sinceMillis, uint64(high(int64) div 2)))
  # A PROFILE OR A SIZING ANSWER IS AN AGGREGATE over every owner's runs
  # and widens for any participant. AN EXPORT IS ROWS: widened, it returns
  # another owner's runs only to a host administrator (`host_administrator`)
  # and the caller's own to everybody else.
  let allUsers = msg.allUsers and (msg.what != swExport or
    context.peer.peerIsHostAdministrator(daemonOwnerId()))
  # ``untilUnixMillis``: a run that started after the snapshot may be open
  # although ``openRunIds`` does not name it, so it is not read.
  let query = SizingQuery(project: msg.project, entryPoint: msg.entryPoint,
    sinceUnixMillis: max(0'i64, now - since), allUsers: allUsers,
    ownerUid: statsOwnerUid(context), allProfiles: msg.allProfiles,
    currentProfile: sizingProfile(snap.hostId, snap.hardwareId),
    openRunIds: snap.openRunIds, untilUnixMillis: snap.takenAtUnixMillis)
  let hostWrite =
    if snap.writeBytesPerSec > 0: some(snap.writeBytesPerSec)
    else: none(int64)
  # A query sees what has been recorded. The writer and the ambient samples
  # the baseline is read from were drained BEFORE this request took the
  # daemon-wide lock (`drainBeforeAnswering`), not here.
  let capture = snap.captureOn
  # BOUNDED WORK ON THE REQUEST PATH: the read keeps at most
  # `MaxSizingRuns` runs and `MaxSizingExecutions` executions (the newest),
  # the replay spends at most `DefaultReplayWorkBudget`, and each answer
  # says when either cut something (`read_truncated`, `over_budget`).
  let read =
    if capture: snap.store.readSizingRuns(query)
    else: SizingRead()
  let runs = read.runs
  var ambientTruncated = false
  case msg.what
  of swProfile:
    let status =
      if not capture: sasCaptureOff
      elif runs.len == 0: sasNoRuns
      else: sasOk
    profileAnswerJson(runs, status, query, q, hostWrite, read.truncated)
  of swSizing:
    var cpus: seq[int] = @[]
    for n in msg.cpus:
      cpus.add(int(n))
    let ambient = snap.store.readAmbientPoints(runs,
      ambientTruncated)
    let figures = computeSizing(runs, ambient, cpus, q,
      sizingProfile(snap.hostId, snap.hardwareId),
      msg.allProfiles)
    let status =
      if not capture: sasCaptureOff
      elif figures.exclusions[exIncluded] == 0: sasNoRuns
      else: sasOk
    var extra: seq[string] = @[]
    if not capture:
      extra.add("capture is OFF on this daemon: nothing has been recorded " &
        "and nothing will be. 'runquotad --measurement capture=on' turns " &
        "it on.")
    sizingAnswerJson(figures, status, query, q, hostWrite, extra,
      read.truncated or ambientTruncated)
  of swExport:
    let ambient = snap.store.readAmbientPoints(runs,
      ambientTruncated)
    let policy =
      case msg.redaction
      of srDefault: rpDefault
      of srStrict: rpStrict
      of srNone: rpNone
    # Every page re-reads the same bounded set, so a page costs at most
    # what one answer costs, however far into the export it asks.
    let lines = sizingExportLines(runs, ambient, query, policy, now,
      read.truncated or ambientTruncated)
    var page: seq[string] = @[]
    var size = 0
    var next = int(msg.offset)
    while next < lines.len:
      # Measured as it will travel: escaped, inside the envelope.
      let escaped = jsonString(lines[next])
      if page.len > 0 and size + escaped.len > SizingExportPageBytes:
        break
      size += escaped.len + 1
      page.add(escaped)
      inc next
    var body = "{\"status\":" & jsonString($(
      if not capture: sasCaptureOff
      elif runs.len == 0: sasNoRuns
      else: sasOk)) & ",\"total\":" & $lines.len &
      ",\"next\":" & (if next < lines.len: $next else: "null") &
      ",\"lines\":["
    for i, line in page:
      if i > 0: body.add(",")
      body.add(line)
    body & "]}"

proc lastErrorOrEmpty(store: ObservationStore): string =
  if store.isNil: "" else: store.lastError

proc foldAnswerHandle(daemon: var RunQuotaDaemon; handle: ObservationStore;
                      captureOn: bool; lastErrorBefore: string)

type StatsSnapshot = object
  ## What a stats answer needs from the daemon, copied under the lock, so the
  ## read and the fold can run without it (`handleStatsQuery`).
  store: ObservationStore
    ## A handle of its own (`declarationHandle`): the store is
    ## path-addressed, so it reads the same file from another thread.
  captureOn: bool
  hostId: string
  hardwareId: Option[string]

proc statsSnapshot(daemon: RunQuotaDaemon): StatsSnapshot =
  result.store = daemon.observationStore.declarationHandle()
  if not result.store.isNil:
    # What the daemon already knows of the extension registry, so an
    # extension-rows answer reads the registry no more often than under the
    # lock (`extension_registry_reads`).
    result.store.knownExtensions =
      daemon.observationStore.knownExtensions
  result.captureOn = daemon.observationCaptureEnabled()
  result.hostId = daemon.observationHostId
  result.hardwareId =
    if daemon.observationHardwareId.len > 0:
      some(daemon.observationHardwareId)
    else:
      none(string)

proc answerStats(snap: StatsSnapshot; context: ConnectionContext;
                 request: StatsQueryMessage): StatsResponseMessage =
  ## Answers one query over the recorded rows, from a snapshot: it touches
  ## no daemon state, so it runs outside the daemon lock.
  ##
  ## THE DEFAULT PROFILE SPAN IS THIS HOST'S CURRENT PROFILE, and a wider
  ## one is honoured but never merged: the store layer returns one
  ## distribution per profile and nothing here folds them together.
  let span = request.span.toStore
  let hardwareId = snap.hardwareId
  # A query must see what the daemon has already recorded. The observation
  # queue is drained in the background, so without a drain a `repro stats`
  # immediately after a build would report the build's own executions as
  # missing -- indistinguishable, to the caller, from never having run.
  # That drain happened BEFORE this request took the daemon-wide lock
  # (`drainBeforeAnswering`); it must not happen here.

  result = StatsResponseMessage(
    subject: request.subject,
    statsKey: request.statsKey,
    knowledge: statsKnowledgeWireUnknown,
    scopeApplied: request.scope,
    spanApplied: span.toWire,
    ownerUidPresent: false,
    ownerUid: 0'u64,
    captureEnabled: snap.captureOn,
    distributions: @[],
    executions: @[],
    rankings: @[],
    extensionRows: @[],
    diagnostic: okDiagnostic()
  )

  case request.subject
  of statsSubjectDistribution:
    # DELIBERATELY NOT UID-SCOPED, and the response says so rather than
    # leaving the caller to assume either way. The cost of compiling a
    # translation unit is a property of the work and the hardware, not of
    # who ran it; scoping it per user would discard most of the history on
    # exactly the machines that have the most -- a CI server where a dozen
    # accounts build the same tree. `estimateFor` takes no uid at all, so
    # this cannot be got wrong by passing one.
    let answer = snap.store.estimateFor(
      request.statsKey, span, snap.hostId, hardwareId)
    result.scopeApplied = statsScopeWireHost
    result.ownerUidPresent = false
    result.knowledge = answer.knowledge.toWire
    for entry in answer.distributions:
      result.distributions.add(ResourceDistributionWire(
        profile: entry.profile.toWire,
        knowledge: entry.knowledge.toWire,
        sampleCount: nonNegative(entry.sampleCount),
        durationMillisMin: nonNegative(entry.durationMillisMin),
        durationMillisP50: nonNegative(entry.durationMillisP50),
        durationMillisP90: nonNegative(entry.durationMillisP90),
        durationMillisMax: nonNegative(entry.durationMillisMax),
        peakRssBytesMax: nonNegative(entry.peakRssBytesMax)))
      # AN OLDER CLIENT REFUSES THE EXTRA BYTES, and the whole answer.
      if context.clientMinor >= MemoryFiguresMinor:
        result.distributions[^1].needRuns = nonNegative(entry.needRuns)
        result.distributions[^1].needBytesMax = nonNegative(entry.needBytesMax)
  of statsSubjectExecutions, statsSubjectRanking, statsSubjectExtensionRows,
      statsSubjectExport:
    let owner = statsOwnerUid(context)
    # A PARTICIPANT'S WIDENED QUERY RETURNS AGGREGATES ONLY. A ranking is an
    # aggregate per key and widens to the whole host; execution rows,
    # extension rows and an export of another owner go only to that owner
    # or to a host administrator (`host_administrator`). For anybody else
    # those subjects stay scoped to the caller's own rows, and the answer
    # says so through `scopeApplied` rather than refusing: the caller still
    # gets every row it may see.
    var scope = request.scope
    if scope == statsScopeWireHost and
        request.subject != statsSubjectRanking and
        not context.peer.peerIsHostAdministrator(daemonOwnerId()):
      scope = statsScopeWireOwner
    result.scopeApplied = scope
    let query = RowQuery(
      statsKey: request.statsKey,
      scope: scope.toStore,
      ownerUid: owner,
      span: span,
      hostId: snap.hostId,
      hardwareId: hardwareId,
      limit: int(request.limit))
    if scope == statsScopeWireOwner and owner.isSome:
      result.ownerUidPresent = true
      result.ownerUid = uint64(owner.get)
    if request.subject == statsSubjectExport:
      # EVERY RECORDED COLUMN, AS JSON, AND NO ANALYSIS. The daemon is the
      # only sanctioned reader, so it is the only place that can render
      # these rows -- but rendering is all it does. It does not rank,
      # summarise or filter beyond the scope rules above, because the
      # question a caller is about to ask is not knowable here and `jq`
      # can express it without RunQuota shipping a vocabulary for it.
      #
      # THE TYPES COME FROM THE SCHEMA, not from guessing. The store says
      # which columns are integers, so `duration_millis` is rendered as a
      # JSON number and compares as one; a renderer that emitted every
      # cell as text would make every `jq` comparison a string comparison,
      # silently.
      let columns = exportColumns()
      for cells in snap.store.queryExport(query):
        result.extensionRows.add(ExtensionRowWire(
          hostId: snap.hostId,
          executionId: "",
          statsKey: request.statsKey,
          profile: ProfileIdentityWire(),
          ownerUidPresent: owner.isSome,
          ownerUid: if owner.isSome: uint64(owner.get) else: 0'u64,
          columns: @["row_json"],
          values: @[exportRowJson(columns, cells)]))
      if result.extensionRows.len > 0:
        result.knowledge = statsKnowledgeWireKnown
    elif request.subject == statsSubjectExtensionRows:
      # THE PAYLOAD PASSES THROUGH UNINTERPRETED. The extension and
      # its columns are named by the CALLER; the daemon checks nothing
      # about what they mean, and the scope rules that decided which
      # executions are visible are the same ones applied above -- an
      # execution this caller may not see does not become visible because
      # a product attached a fact to it.
      var columns: seq[string] = @[]
      for name in request.extensionColumns:
        columns.add(name)
      # A RUN-KEYED EXTENSION'S ROWS are scoped by their run's owner and
      # carry `run_id` and `row_index` first (`queryRunExtensionRows`).
      let known = snap.store.knownExtensionRegistryEntry(
        request.extensionId)
      let rows =
        if known.isSome and known.get.isRunKeyed:
          snap.store.queryRunExtensionRows(query,
            request.extensionId, columns)
        else:
          snap.store.queryExtensionRows(query,
            request.extensionId, columns)
      for entry in rows:
        result.extensionRows.add(ExtensionRowWire(
          hostId: entry.hostId,
          executionId: entry.executionId,
          statsKey: entry.statsKey,
          profile: entry.profile.toWire,
          ownerUidPresent: entry.ownerUid.isSome,
          ownerUid:
          if entry.ownerUid.isSome: uint64(entry.ownerUid.get) else: 0'u64,
          columns: entry.columns,
          values: entry.values))
      if result.extensionRows.len > 0:
        result.knowledge = statsKnowledgeWireKnown
    elif request.subject == statsSubjectExecutions:
      for entry in snap.store.queryExecutions(query):
        result.executions.add(ExecutionSummaryWire(
          executionId: entry.executionId,
          statsKey: entry.statsKey,
          profile: entry.profile.toWire,
          ownerUidPresent: entry.ownerUid.isSome,
          ownerUid:
          if entry.ownerUid.isSome: uint64(entry.ownerUid.get) else: 0'u64,
          startedAtUnixMillis: nonNegative(entry.startedAtUnixMillis),
          durationMillis: nonNegative(entry.durationMillis),
          peakRssBytes: nonNegative(entry.peakRssBytes),
          exitStatus: nonNegative(entry.exitStatus),
          termination: $entry.termination))
      if result.executions.len > 0:
        result.knowledge = statsKnowledgeWireKnown
    else:
      for entry in snap.store.queryRanking(query):
        result.rankings.add(KeyRankingWire(
          statsKey: entry.statsKey,
          profile: entry.profile.toWire,
          sampleCount: nonNegative(entry.sampleCount),
          totalDurationMillis: nonNegative(entry.totalDurationMillis),
          maxDurationMillis: nonNegative(entry.maxDurationMillis)))
      if result.rankings.len > 0:
        result.knowledge = statsKnowledgeWireKnown
    if scope == statsScopeWireOwner and owner.isNone:
      result.diagnostic = diagnostic(diagDenied,
        "the transport did not report peer credentials",
        "a uid-scoped query is answered empty rather than widened")

proc foldAnswerHandle(daemon: var RunQuotaDaemon; handle: ObservationStore;
                      captureOn: bool; lastErrorBefore: string) =
  ## WHAT AN ANSWER'S OWN HANDLE LEARNED GOES BACK TO THE DAEMON'S STORE,
  ## under the lock, as a declaration's does (`declareClientExtension`): its
  ## registry reads, the registry entries it read (the higher version wins),
  ## a new error, a status that fell from `open` while the daemon's store
  ## still says `open`, its failed reads, and the kind of its latest read
  ## when it read at all. Under the lock an answer used the daemon's own
  ## handle, so none of this was lost; off it, nothing else carries it. Every
  ## answer read off the lock comes back through here: stats
  ## (`handleStatsQuery`) and sizing (`handleSizingQuery`).
  let store = daemon.observationStore
  if handle.isNil or store.isNil:
    return
  store.registryReads += handle.registryReads
  for id, row in handle.knownExtensions:
    if not store.knownExtensions.hasKey(id) or
        store.knownExtensions[id].schemaVersion < row.schemaVersion:
      store.rememberExtension(row)
  if handle.lastError.len > 0 and handle.lastError != lastErrorBefore:
    store.lastError = handle.lastError
  if captureOn and handle.status != ssOpen and store.status == ssOpen:
    store.status = handle.status
    store.report = handle.report
  store.readFailures += handle.readFailures
  if handle.readsAttempted > 0:
    store.lastReadFailure = handle.lastReadFailure

proc foldStatsHandle(daemon: var RunQuotaDaemon; snap: StatsSnapshot;
                     lastErrorBefore: string) =
  daemon.foldAnswerHandle(snap.store, snap.captureOn, lastErrorBefore)

proc inspectionJson(daemon: var RunQuotaDaemon;
    request: InspectionRequestMessage; viewer: Viewer): string =
  ## ``viewer`` is the caller (`host_administrator`): another owner's
  ## sessions, groups and leases are shown to it by capacity only.
  case request.subject
  of "sessions":
    daemon.sessionsJson(viewer)
  of "observations":
    daemon.observationsJson()
  of "leases":
    daemon.leasesJson(viewer)
  of "explain":
    daemon.leasesJson(viewer, request.sessionId)
  of "status":
    daemon.statusJson(viewer)
  of "estimates":
    daemon.estimatesJson(viewer)
  of "pressure":
    daemon.pressureJson()
  of "topology":
    daemon.topologyJson(viewer)
  else:
    "{\"error\":\"unknown inspection subject\"}"

proc observeHelloPeer*(connection: LocalConnection): HelloPeer =
  ## The peer's credentials and its principal's display name, gathered
  ## WITHOUT the daemon-wide lock -- see ``HelloPeer``. Called once per
  ## connection, before its Hello is handled.
  let identity = connection.peerIdentity()
  HelloPeer(identity: identity, ownerName: observePeerOwner(identity).name,
            namespaces: observePeerNamespaces(identity))

proc recordOwedOwner(daemon: var RunQuotaDaemon; ownerId: int64) =
  ## Queues the ``users`` row still owed for ``ownerId`` (``owners.pending``),
  ## if any. Called when capture comes on, for every owner seen before it,
  ## and AHEAD OF every row that names an owner: a connection whose Hello
  ## was answered while capture was off -- the store still being verified --
  ## has no other moment at which its owner's row would be written, and
  ## without it every execution that connection finishes is refused by
  ## ``executions_owner_is_a_user`` and lost with its whole batch.
  ##
  ## The row is enqueued before the caller's row and the writer drains
  ## ``users`` first (``writer.nim``), so it is in the same batch or an
  ## earlier one. A refusal at the door leaves the owner unrecorded, to be
  ## tried again ahead of its next row.
  if not daemon.observationCaptureEnabled:
    return
  # AN UPSERT THE WRITER GAVE UP ON was counted recorded when it was queued.
  # A batch that rolls back requeues its upserts itself (`writer.nim`,
  # `requeueOwnersLocked`); only one that failed every attempt, or met a
  # stopping writer, comes back here, and its owner is owed a row again.
  for abandoned in takeAbandonedOwners():
    daemon.owners.unconfirm(abandoned)
  let owed = daemon.owners.pending(ownerId, unixMillisNow())
  if owed.statement.len > 0 and enqueueUserRecord(owed.statement, ownerId):
    daemon.owners.confirm(owed.principal, owed.name)

proc recordOwedOwner(daemon: var RunQuotaDaemon; ownerId: Option[int64]) =
  if ownerId.isSome:
    daemon.recordOwedOwner(ownerId.get)

proc noteOwner(daemon: var RunQuotaDaemon; principal: OwnerPrincipal;
               name: Option[string]): string =
  ## Records a connecting principal in ``users``, from PEER CREDENTIALS, by
  ## the ledger's rules (``owners.nim``). Returns the refusal text for a
  ## collision, or "".
  let decision = daemon.owners.decide(principal, name, unixMillisNow(),
    daemon.observationCaptureEnabled())
  if decision.refusal.len > 0:
    return decision.refusal
  if decision.statement.len > 0 and
      enqueueUserRecord(decision.statement, principal.ownerId):
    # QUEUED AHEAD OF every row this connection's leases can produce: the
    # writer drains `users` first (`writer.nim`), so an execution never
    # reaches the store before the owner it names.
    daemon.owners.confirm(principal, name)
  ""

proc handleHello(daemon: var RunQuotaDaemon; connection: var LocalConnection;
                 context: var ConnectionContext; frame: RqspFrame;
                 helloPeer: HelloPeer): bool =
  if frame.header.messageKind != rqHello:
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "client must send Hello first"))
    return false
  var hello: HelloMessage
  if not decodeHello(frame.payload, hello):
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "invalid Hello payload"))
    return false
  let compatibility = compatible(hello)
  if not compatibility.compatible:
    connection.sendError(frame.header.requestId, compatibility.diagnostic)
    return false
  # A CLIENT MAY NOT NAME AN OWNER OTHER THAN ITSELF. The daemon is
  # host-wide, so `hello.userId` -- which the client writes -- would
  # otherwise be a way to attribute one user's executions, estimates and
  # reports to another. Peer credentials are the only acceptable source,
  # and where the kernel supplies them a Hello that disagrees is refused
  # rather than corrected: a client that declares somebody else's uid is
  # either broken or lying, and neither is a connection to keep serving.
  let peer = helloPeer.identity
  # A CLIENT IN ANOTHER NAMESPACE SPEAKS IN ITS OWN IDS. A container's client
  # reaches this daemon through a forwarded socket, and the uid it declares
  # is a container uid while the peer credentials name the host uid of
  # whatever connected (the forwarding proxy, or the container's mapped
  # root). The comparison below would refuse every such client, so a client
  # in another USER namespace is excused from it -- and only from it: its
  # owner is still the peer credential, as for everybody, and the uid it
  # declared is not even recorded, so the excuse cannot attribute anything
  # to anybody. Its pids are not the daemon's either; see
  # `foreignPidNamespace` and LeaseRunning.
  #
  # The namespaces are the KERNEL's where it can tell, never the client's
  # word against it: a client that is itself the peer and claims namespaces
  # the kernel says it does not have is refused here (`peer_namespaces`).
  let claimed = parseClientNamespaces(hello.desiredCapabilities)
    .differenceFrom(daemon.namespaces)
  let verdict = judgeNamespaces(claimed, helloPeer.namespaces,
    peerIsClient = peer.kind == peerIdentityProcess and
      peer.processId == hello.processId)
  if verdict.refusal.len > 0:
    connection.sendError(frame.header.requestId, diagnostic(diagDenied,
      verdict.refusal,
      "namespace tokens describe the client; the daemon checks them " &
        "against the peer's /proc/<pid>/status NSpid, ns/user and uid_map"))
    return false
  let difference = verdict.difference
  if peer.kind != peerIdentityUnavailable and not difference.user and
      hello.userId != peer.userId:
    connection.sendError(frame.header.requestId, diagnostic(diagDenied,
      "client declared uid " & $hello.userId &
        " but its peer credentials say uid " & $peer.userId,
      "owner_uid is recorded from peer credentials and MUST NOT be " &
        "declared by the client" &
        (if peer.sid.len > 0 and hello.userId == 0'u64:
          "; on Windows the owner id is the hash of the token user SID " &
            peer.sid & ", and a client that declares 0 predates it -- " &
            "upgrade the client together with the daemon"
        else: "")))
    return false
  let owner = ownerPrincipalOf(peer)
  if owner.isSome:
    let refusal = daemon.noteOwner(owner.get, helloPeer.ownerName)
    if refusal.len > 0:
      connection.sendError(frame.header.requestId, diagnostic(diagDenied,
        refusal, "owner ids are hashes of the principal (" &
          "runquota_core/owner_id) and a collision is refused, never merged"))
      return false
  let platformName =
    when defined(macosx): "macos"
    elif defined(linux): "linux"
    elif defined(windows): "windows" # Windows: spec-canonical platform name.
    else: "posix"
  let transportName =
    when defined(windows): "named-pipe" # Windows: see RunQuota protocol spec.
    else: "unix-socket"
  let caps = defaultCapabilities(
    platformName,
    transportName,
    daemon.config.cpuSlots,
    daemon.config.memoryBytes
  )
  var effectiveCaps = caps
  effectiveCaps.hardMemoryLimitEnforced = false
  effectiveCaps.hardMemoryLimitMode = memoryLimitAdvisory
  effectiveCaps.memoryPressureAvailable = daemon.configuredPressureAvailable()
  effectiveCaps.memoryPressureRequired = daemon.config.pressureRequired
  let announcedMinor = announcedClientMinor(hello.desiredCapabilities)
  let helloOk = HelloOkMessage(
    selectedProtocolMajor: compatibility.selectedMajor,
    selectedProtocolMinor: compatibility.selectedMinor,
    daemonId: daemon.config.daemonId,
    daemonVersion: daemon.config.version,
    capabilities: effectiveCaps,
    flow: defaultFlowControlLimits(),
    # THE CONNECTION'S CLASS, on a class socket only: the shared socket's
      # answer stays the bytes a minor-12 client decodes.
    connectionClass: context.socketClass,
    # THIS RUN, to a client that decodes it (`DaemonRunMinor`); an older
    # client is sent the bytes above.
    daemonRunId: daemon.runId,
    sendDaemonRunId: announcedMinor >= DaemonRunMinor
  )
  connection.sendResponse(rqHelloOk, frame.header.requestId, encodeHelloOk(helloOk))
  context.supervisorProcessId = hello.processId
  # The declared uid of a client excused above is its own namespace's and
  # means nothing here: keep the peer's instead of a value the client chose.
  context.supervisorUserId =
    if difference.user and peer.kind != peerIdentityUnavailable: peer.userId
    else: hello.userId
  context.peer = peer
  context.foreignPidNamespace = difference.pid
  # The start stamp of the process that said `Hello`, so the walk never
  # starts from a later process that reused its pid.
  context.peerStartStamp =
    if difference.pid or peer.kind == peerIdentityUnavailable: 0'u64
    else: processStartStamp(peer.processId)
  # WHAT THIS CLIENT DECODES, from its own announcement: a client that
  # announces nothing is older than the announcement and is sent the bytes
  # such a client expects.
  context.clientMinor = announcedMinor
  true

proc benchmarkPermitted(daemon: RunQuotaDaemon; sessionId: SessionId): bool =
  ## Whether the session's peer may hold the whole host to itself
  ## (`runquota_daemon/benchmark_policy`).
  let ownerId =
    when defined(posix): int64(getuid())
    else: currentProcessOwnerId().get(-1'i64)
  daemon.sessions[sessionId.value].peer.benchmarkAllowed(ownerId,
    daemon.config.benchmarkAllowedUsers, daemon.config.benchmarkAllowedGroups)

proc benchmarkRefusal(daemon: RunQuotaDaemon): Diagnostic =
  diagnostic(diagDenied,
    "this user may not take a benchmark lease on this host",
    "a benchmark lease stops every other grant; the host file's [benchmark] " &
    "allowed-users or allowed-groups must name the caller (the daemon's own " &
    "user and root are always allowed); " & daemon.refusedByText())

proc createQueuedLease(daemon: var RunQuotaDaemon; sessionId: SessionId;
                       clientCandidateId: uint64; label: string;
                       commandStatsId: string; resources: ResourceVector;
                       priority: PriorityClass;
                           purpose: LeasePurpose): LeaseRow =
  let session = daemon.sessions[sessionId.value]
  let id = leaseId(daemon.nextLeaseId)
  inc daemon.nextLeaseId
  let queueOrder = daemon.nextQueueOrder
  inc daemon.nextQueueOrder
  # THE GROUP'S PLACE IN ARRIVAL ORDER is taken by the first request it makes
  # after having nothing queued or running, and kept while it stays busy.
  # Every caller runs an admission pass before the daemon reads its next
  # message, and one message comes from one session, so no two groups ever
  # become busy within one admission pass: the order between groups is
  # exactly the order in which they became busy, with no ties to break.
  if session.groupKey.len > 0 and
      daemon.sessionGroups.hasKey(session.groupKey) and
      (daemon.sessionGroups[session.groupKey].busySince == 0'u64 or
        not daemon.groupIsBusy(session.groupKey, high(uint64))):
    daemon.sessionGroups[session.groupKey].busySince = queueOrder + 1'u64
  result = LeaseRow(
    id: id,
    sessionId: sessionId,
    label: label,
    commandStatsId: commandStatsId,
    clientCandidateId: clientCandidateId,
    resources: resources,
    priority: priority,
    purpose: purpose,
    queueOrder: queueOrder,
    delivered: false,
    state: leaseStateQueued,
    supervisorProcessId: session.supervisorProcessId,
    supervisorUserId: session.supervisorUserId,
    peer: session.peer,
    foreignPidNamespace: session.foreignPidNamespace,
    childProcessId: 0'u64,
    processGroupId: 0'u64,
    cleanupRegistered: false,
    finish: cancelled(),
    finishDiagnostic: okDiagnostic(),
    peakMemoryBytes: 0'u64,
    processCount: 0'u32,
    majorPageFaults: 0'u64,
    pressureEvents: 0'u32,
    queueDiagnostic: okDiagnostic(),
    groupKey: session.groupKey,
    className: daemon.groupFor(session.groupKey).className,
    queuedAtMillis: monoMillis(),
    queuedAtMicros: monoMicros(),
    requestedAtUnixMillis: unixMillisNow(),
    effectiveIoClass: resources.ioClass,
    ioClassLearned: false
  )
  daemon.leases[id.value] = result
  daemon.capacity.touchGroup(session.groupKey, result.queuedAtMillis)

proc widthRefusal(width: WidthRange): string =
  ## Why a requested CPU range is malformed, or "". Answered as a denial the
  ## client can show, never as a frame it cannot read.
  if width.present and
      (width.minMilli == 0'u32 or width.preferredMilli < width.minMilli):
    return "lease CPU range must have 0 < minimum <= preferred (requested " &
      $width.minMilli & "m.." & $width.preferredMilli & "m)"
  ""

proc rangedResources(effective: ResourceVector;
                     width: WidthRange): ResourceVector =
  ## The resources a request is judged by for `possible`: its minimum width.
  ## A preferred width above the budget is not an error -- the grant is
  ## capped by what is free -- but a minimum above it can never be granted.
  result = effective
  if width.present:
    result.cpu = milliCpu(width.minMilli)

proc resolveIoClass(daemon: RunQuotaDaemon; lease: var LeaseRow;
                    width: WidthRange) =
  ## The class the I/O pressure gate judges a request by. A class the client DECLARED is used as sent, and is what
  ## the IO-slot ledger charges (``resources.ioClass``). A class the client
  ## sent as LEARNED, or the one the daemon learned for the command when
  ## the client chose none and sent `normal`, sets only the effective class:
  ## it is never charged, and never lowers a declared class.
  let choice = if width.present: width.ioChoice else: icNone
  lease.effectiveIoClass = lease.resources.ioClass
  lease.ioClassLearned = false
  if choice == icDeclared or lease.resources.ioClass != ioNormal:
    return
  if choice == icLearned:
    lease.effectiveIoClass = width.learnedIoClass
    lease.ioClassLearned = true
    return
  # NOBODY CHOSE: apply what this daemon learned for the command, so an
  # oblivious launcher is classed too.
  if lease.commandStatsId.len == 0 or
      not daemon.sessions.hasKey(lease.sessionId.value):
    return
  let key = estimateTableKey(
    daemon.sessions[lease.sessionId.value].sessionScope(),
    lease.commandStatsId)
  if not daemon.cpuEstimates.hasKey(key):
    return
  let estimate = daemon.cpuEstimates[key]
  if estimate.ioLearned:
    lease.effectiveIoClass =
      estimate.learnedIoClass(daemon.config.ioHeavyRateBytes)
    lease.ioClassLearned = true

proc learnedWidthRange(daemon: RunQuotaDaemon; sessionId: SessionId;
                       commandStatsId: string; width: WidthRange;
                       sentPreferred: var uint32): WidthRange =
  ## THE LEARNED WIDTH AT INTAKE (`learned_width`). A request whose width
  ## block marks its preferred width as the client's default gets the
  ## command's learned width in its place, never below its minimum, before
  ## it is judged or queued; everything after sees only the range returned.
  ## The lookup is the in-memory learned row the memory figure is read from
  ## (the session's scope, the command stats id), so admission reads no
  ## durable storage, and the width is learned from the runs of the
  ## session's own owner. `sentPreferred` is the width the client sent when
  ## it was replaced by a different one, else 0. A malformed range, a
  ## resizable one (whose width moves anyway, and which teaches none) and
  ## one from an owner the transport did not identify are returned as sent.
  result = width
  sentPreferred = 0'u32
  if not width.present or not width.preferredDefault or width.resizable or
      commandStatsId.len == 0 or widthRefusal(width).len > 0 or
      not daemon.sessions.hasKey(sessionId.value):
    return
  let session = daemon.sessions[sessionId.value]
  let owner = ownerIdOf(session.peer)
  if owner.isNone:
    return
  let key = estimateTableKey(session.sessionScope(), commandStatsId)
  if not daemon.estimates.hasKey(key):
    return
  let learned = learnedWidth(daemon.estimates[key].widthHistory, owner.get)
  let chosen = learned.preferredFor(width.minMilli, width.preferredMilli)
  if chosen != width.preferredMilli:
    result.preferredMilli = chosen
    sentPreferred = width.preferredMilli

proc recordWidth(daemon: var RunQuotaDaemon; id: uint64;
                 width: WidthRange; memoryPerSlot = 0'u64;
                 sentPreferred = 0'u32) =
  ## Store a queued host lease's range. While queued its `resources.cpu`
  ## holds the preferred width; the grant narrows it to what fits. Its
  ## effective I/O class is resolved here too, from the same block's flags
  ## (`resolveIoClass`). `memoryPerSlot` is `memoryPerSlotOf`'s figure; the
  ## queued `resources.memory` is then the minimum width's.
  var lease = daemon.leases[id]
  daemon.resolveIoClass(lease, width)
  if memoryPerSlot > 0'u64:
    lease.memoryPerSlotBytes = memoryPerSlot
    lease.memoryMinimumBytes = lease.resources.memory.value
  if width.present:
    lease.cpuMinMilli = width.minMilli
    lease.cpuPreferredMilli = width.preferredMilli
    lease.resizable = width.resizable
    lease.acceptsReclaimed = width.acceptsReclaimed
    lease.resources.cpu = milliCpu(width.preferredMilli)
    lease.preferredWidthLearned = sentPreferred > 0'u32
    lease.preferredWidthSentMilli = sentPreferred
  else:
    lease.cpuMinMilli = lease.resources.cpu.value
    lease.cpuPreferredMilli = lease.resources.cpu.value
  lease.growWantedMilli = lease.cpuPreferredMilli
  daemon.leases[id] = lease

proc learnedMemoryBytes(daemon: RunQuotaDaemon; sessionId: SessionId;
                        commandStatsId: string;
                        ownersOwnOnly = false): uint64 =
  ## The learned admission figure of a command in the session's scope, 0
  ## when it has none. THE ONE PLACE admission reads that figure, for a
  ## host lease and a sized sub-lease alike (`effectiveResources`), so what
  ## the figure is keyed by can change here without touching the rule.
  ##
  ## ``ownersOwnOnly``: only a figure that the session's own owner alone
  ## taught (`LearnedEstimateRow.taughtBy`); 0 for a row another owner also
  ## taught, for one from before owners were recorded, and for a session
  ## whose owner the transport did not identify. A sized sub-lease reads
  ## the figure so; a host lease reads every row of its scope, as before.
  if commandStatsId.len > 0 and daemon.sessions.hasKey(sessionId.value):
    let session = daemon.sessions[sessionId.value]
    let key = estimateTableKey(session.sessionScope(), commandStatsId)
    if daemon.estimates.hasKey(key):
      let row = daemon.estimates[key]
      if ownersOwnOnly:
        let owner = ownerIdOf(session.peer)
        if owner.isNone or row.taughtBy != @[owner.get]:
          return 0'u64
      return row.conservativeMemoryBytes
  0'u64

proc effectiveResources(daemon: RunQuotaDaemon; sessionId: SessionId;
                        commandStatsId: string; requested: ResourceVector;
                        estimate: ClientEstimate; expected: ExpectedMemory;
                        expectedApplied: var bool;
                        ownersOwnOnly = false): ResourceVector =
  ## What admission actually reserves for a request. ``ownersOwnOnly``: as
  ## for `learnedMemoryBytes`, for a sized sub-lease.
  ##
  ## TWO BRANCHES, AND WHICH ONE FIRES IS DECIDED BY ONE FACT: whether the
  ## CLIENT supplied an estimate.
  ##
  ## * **It did.** The estimate is used UNMODIFIED. Not compared with the
  ##   daemon's learned table, not raised to it, not lowered to it, not
  ##   validated against it. RunQuota expresses no opinion about the cache
  ##   the client got it from — not its format, its key, its lifetime, or
  ##   its freshness — and second-guessing it here would be exactly the
  ##   validation the specification forbids. The trust rests on estimates
  ##   coming from cooperating tools, NOT on containment: this figure is
  ##   charged to the one host-wide ledger, so an under-declared estimate
  ##   frees capacity that another user's request may then be granted, the
  ##   same exposure a soft reservation already has.
  ## * **It did not.** The daemon's learned estimate is the FALLBACK, and
  ##   this is the only branch it may be used on. It is a fallback when
  ##   none is supplied, never a check on one that is.
  ##
  ## The distinction is carried by ``ClientEstimate.supplied`` rather than
  ## by a zero sentinel, because zero is a legitimate estimate and because
  ## "none was supplied" has to be a statable fact for the rule above to
  ## be a rule at all.
  ##
  ## THE EXPECTED PEAK (`ExpectedMemoryMinor`) is the client's explicit
  ## statement of this run's peak, for the second branch: when it is sent,
  ## the effective memory is the larger of the reservation and it, WHETHER
  ## OR NOT the command has a learned memory figure, and
  ## ``expectedApplied`` says whether it was the larger. A learned figure
  ## for a key may come from unlike runs pooled under it, and the caller's
  ## statement about this run wins for admission (operator decision,
  ## 2026-12-10; before it, the hint was ignored once the key had a
  ## learned figure). The learned row is untouched, and the memory cap
  ## still comes from the row's corroborated peak, so a run past it is
  ## warned. Unlike the learned figure it is not capped at the machine budget: like an estimate it is
  ## the client's own statement, and one no machine can hold is refused by
  ## `possible`, which names the amounts.
  result = requested
  expectedApplied = false
  if estimate.supplied:
    result.memory = bytes(estimate.memoryBytes)
    return
  if expected.present:
    if expected.bytes > result.memory.value:
      result.memory = bytes(expected.bytes)
      expectedApplied = true
    return
  var learned = daemon.learnedMemoryBytes(sessionId, commandStatsId,
    ownersOwnOnly)
  if learned == 0'u64:
    return
  block:
    # A learned figure is capped at the target machine's memory budget. A
    # figure above it -- two OOM kills doubled, or runs whose peaks absorbed
    # another process's working set -- would otherwise make every later
    # request for this command exceed the budget until the window moved,
    # and `possible` refuses such a request outright: a static-capacity
    # deadlock no amount of waiting clears. At the cap the command runs with
    # the whole machine to itself, which is the most any estimate can
    # honestly ask for. A client-SUPPLIED
    # estimate (the branch above) is the client's own statement and is not
    # capped here.
    var machine: MachineCapacity
    if daemon.machineFor(result.resolvedMachineId(), machine) and
        learned > machine.memoryBytes.value:
      learned = machine.memoryBytes.value
    if learned > result.memory.value:
      result.memory = bytes(learned)

proc effectiveResources(daemon: RunQuotaDaemon; sessionId: SessionId;
                        commandStatsId: string; requested: ResourceVector;
                        estimate: ClientEstimate;
                        ownersOwnOnly = false): ResourceVector =
  ## `effectiveResources` for a request that sent no expected peak.
  var applied = false
  daemon.effectiveResources(sessionId, commandStatsId, requested, estimate,
    ExpectedMemory(), applied, ownersOwnOnly)

proc sizedSubLeaseBytes(daemon: RunQuotaDaemon; sessionId: SessionId;
                        commandStatsId: string;
                        declared: ResourceVector): uint64 =
  ## The figure a SIZED sub-lease is held to, before its parent limits it.
  ## ONE RULE WITH HOST LEASES: what the action declares is a reservation,
  ## which only the learned figure may raise; here only a figure the
  ## session's own owner alone taught (`learnedMemoryBytes`). The request
  ## carries no estimate and no expected peak, whose smaller figure would
  ## win.
  daemon.effectiveResources(sessionId, commandStatsId, declared,
    ClientEstimate(), ownersOwnOnly = true).memory.value

proc memoryIsRealFigure(context: ConnectionContext; isDefault: bool;
                        requested, effective: ResourceVector;
                        estimate: ClientEstimate;
                        expected: ExpectedMemory): bool =
  ## Whether a host lease's memory is a figure its sized sub-leases are held
  ## to (`LeaseRow.memoryIsFigure`): the daemon raised it to the command's
  ## learned figure, or the client stated it. A client below
  ## `SizedSubLeaseMinor` cannot say that its memory is a default, so
  ## nothing it sends counts as stated.
  let sentHint = estimate.supplied or expected.present
  if not sentHint and effective.memory.value > requested.memory.value:
    return true
  context.clientMinor >= SizedSubLeaseMinor and (sentHint or not isDefault)

proc statedMemory(context: ConnectionContext; isDefault: bool;
                  requested: ResourceVector; estimate: ClientEstimate;
                  expected: ExpectedMemory): uint64 =
  ## The size a host request stated for its run: the larger of its memory and
  ## its expected peak. 0 when it stated none: its memory is the client's own
  ## default, or it sent an estimate, which is its cache's word and not its
  ## caller's. A client below `SizedSubLeaseMinor` cannot say that its memory
  ## is a default, so only its expected peak counts. Not what is granted: a
  ## learned figure is no part of it.
  if estimate.supplied: return 0'u64
  if expected.present: result = expected.bytes
  if context.clientMinor >= SizedSubLeaseMinor and not isDefault:
    result = max(result, requested.memory.value)

proc recordExpectedMemory(daemon: var RunQuotaDaemon; id: uint64;
                          expected: ExpectedMemory; applied: bool) =
  ## Keep a queued lease's expected peak, and whether it decided the
  ## effective memory, for the lease's inspection entry (`runquota leases
  ## --json`, `runquota explain`).
  if expected.present:
    daemon.leases[id].expectedMemoryBytes = expected.bytes
  daemon.leases[id].expectedMemoryApplied = applied

proc aggregatePayload(storePath, statsKey, hostId: string;
                      hardwareId: Option[string]): PublishedEstimate =
  ## THE PUBLISHED FIGURE IS THE ONE THE SOCKET ANSWERS WITH, deliberately
  ## and to the byte: the ``sampleCount`` and ``peakRssBytesMax`` that
  ## ``estimateFor`` (the call ``answerStats`` makes for
  ## ``statsSubjectDistribution``) computes over the same rows, for the same
  ## profile. That equality is what makes the table a CACHE — a miss costs a
  ## round trip and changes no number — and it is what
  ## ``t_stats_table_cache_control.nim`` measures with the table emptied.
  ## Publishing some other, better figure here would be the moment the table
  ## quietly became a second source of truth.
  ##
  ## FROM THE FOLD, NOT FROM A RE-READ OF THE HISTORY. This used
  ## to call ``estimateFor`` itself, which reads and sorts every row of the
  ## key, so every publication cost time proportional to the key's history
  ## and capture's cost grew with each build. The two figures are a count
  ## and a maximum, so ``aggregate_fold`` keeps them exactly: seeded from
  ## the store once per key, then updated from each committed row.
  ## ``t_publication_folds_instead_of_rereading`` pins both the equality
  ## and the single read.
  ##
  ## PATH-ADDRESSED because the caller is a background thread and the
  ## ``ObservationStore`` ref belongs to whoever holds the daemon lock.
  result = PublishedEstimate(
    statsKey: statsKey,
    knowledge: statsTableUnknown,
    memoryBytes: 0'u64,
    recentPeakBytes: 0'u64,
    sampleCount: 0'u64,
    updatedUnixMillis: nowUnixMillis())
  # No hardware: `estimateFor` reads `hardware_id is null` and also
  # `is not null`, so it answers nothing, and neither does this.
  if storePath.len == 0 or hostId.len == 0 or hardwareId.isNone:
    return
  let fold = foldedAggregate(storePath, statsKey, hostId, hardwareId.get)
  if fold.ok and fold.count > 0:
    result.knowledge = statsTableKnown
    result.memoryBytes = uint64(max(0'i64, fold.maxPeak))
    result.recentPeakBytes = result.memoryBytes
    result.sampleCount = uint64(fold.count)

proc clientInt64(value: uint64): int64 =
  ## A client-sent unsigned figure as a store integer, SATURATING at
  ## ``int64.high``. A plain ``int64(value)`` raises ``RangeDefect`` above
  ## that, and the value comes off the wire from any local peer: one
  ## malformed finish must not take down the host-wide daemon.
  if value > uint64(high(int64)): high(int64) else: int64(value)

proc finishPeakMemoryBytes(finish: LeaseFinishedMessage): uint64 =
  ## The finish's peak memory: the larger of the launcher's sampled tree
  ## peak (a sum over processes alive at once, `tree-sampling`) and the
  ## largest single resident set from its wait (`ru_maxrss`). Each is a
  ## lower bound on the true peak and neither contains the other: samples
  ## can miss a short spike, and `ru_maxrss` never sums processes.
  ##
  ## THE MEMORY-CAP BLOCK'S TREE PEAK IS LEFT OUT. This is the figure the
  ## execution's row records, and clients size later requests of the command
  ## from the largest one recorded (`statsSubjectDistribution`, the published
  ## table). On Linux the block's peak includes page cache.
  max(finish.peakMemoryBytes, finish.totals.maxRssBytes)

proc updateEstimateFromFinish(daemon: var RunQuotaDaemon; lease: LeaseRow;
                              finish: LeaseFinishedMessage;
                              freeAboveGrant: bool) =
  ## Fold a finish into its command's learned row (`memory_caps.learnFromFinish`
  ## holds the rules, including what a cap breach and an OOM kill teach).
  ## `freeAboveGrant` is whether the CPU free to the run stayed above its
  ## grant (`finishFreeAboveGrant`): the learned width takes a run as having
  ## left room unused only then.
  ##
  ## THE OBSERVED PEAK includes the tree peak of the finish's memory-cap
  ## block when it has one: that figure is the cap mechanism's own
  ## measurement of the whole tree (a cgroup's `memory.peak`, a job's peak
  ## commit, the footprint walk's largest sum). It is smaller than what
  ## `ru_maxrss` saw when the command left that cgroup (`jobLeftItsCgroup`).
  if lease.commandStatsId.len == 0:
    return
  if not daemon.sessions.hasKey(lease.sessionId.value):
    return
  var observed = finishPeakMemoryBytes(finish)
  if finish.memoryCap.present:
    observed = max(observed, finish.memoryCap.treePeakBytes)
  # Every figure the row keeps SATURATES at int64.high, which is what the
  # store can hold (`clientInt64`): a client-sent peak of 2^63 or more must
  # neither wrap into a negative stored figure nor make the row unreadable
  # at the next start. Saturated here, so the row in memory and the row on
  # disk agree.
  var clamped = finish
  observed = uint64(clientInt64(observed))
  clamped.memoryCap.treePeakBytes =
    uint64(clientInt64(finish.memoryCap.treePeakBytes))
  clamped.memoryCap.capBytes = uint64(clientInt64(finish.memoryCap.capBytes))
  let scope = daemon.sessions[lease.sessionId.value].sessionScope()
  let key = estimateTableKey(scope, lease.commandStatsId)
  var row = daemon.estimates.getOrDefault(key, LearnedEstimateRow(
    scope: scope, commandStatsId: lease.commandStatsId))
  let taughtMemory = row.learnFromFinish(clamped, observed,
    uint64(clientInt64(lease.resources.memory.value)), nowUnixMillis(),
    daemon.sessions[lease.sessionId.value].name)
  # THE WIDTH THE RUN USED (`learned_width`): its CPU profile's peak beside
  # the width it was granted, under the owner whose run it was. Only a
  # SUCCESSFUL run of a HOST lease that is NOT RESIZABLE, from an owner the
  # transport identified: a sub-lease's width comes from its parent and is
  # never replaced by a learned one; a resizable lease's width moves while
  # it runs, so its grant is not the room the run had; and a run that
  # failed, was interrupted or was killed peaked at whatever it reached
  # before it ended. A run without CPU free above its grant, or unjudged, is
  # recorded, and shows no room left unused (`learned_width`).
  let widthOwner = ownerIdOf(lease.peer)
  let taughtWidth = lease.parentLeaseId == 0'u64 and not lease.resizable and
    finish.finish.kind == lfSucceeded and widthOwner.isSome and
    row.widthHistory.noteWidth(profilePeakMilli(finish.cpuProfile),
      lease.grantCpuMilli, widthOwner.get, freeAboveGrant)
  if not (taughtMemory or taughtWidth):
    return
  row.taughtBy.addOwner(ownerIdOf(lease.peer))
  daemon.estimates[key] = row
  daemon.estimateScopes.incl(scope)
  # Queued on every finish; the store's writer decides how soon it reaches
  # the disk (`runquota_persistence.DefaultEstimateRefreshIntervalMillis`).
  discard enqueueEstimateWrite(daemon.estimateStore, row)

proc leaseMemoryCap(daemon: RunQuotaDaemon; lease: LeaseRow;
                    othersMemoryBytes: uint64): GrantMemoryCap =
  ## The memory cap of `lease` at its grant (`memory_caps.grantMemoryCap`),
  ## or none for a lease without a memory dimension of its own: a
  ## sub-lease runs inside its parent's tree and its parent's cap, and a
  ## lease with no memory (a pool-only lease) has nothing to cap.
  ##
  ## P (the corroborated peak) and M (the largest successful peak, reported
  ## only) come from the command's row in the SESSION's scope, the same row
  ## admission reads; D is the declaration, which is the command's whatever
  ## launcher runs it (`DeclarationScope`). A lease whose request said its
  ## peak depends on state outside the command is never capped from P
  ## (`LeaseRow.stateDependentPeak`).
  if lease.parentLeaseId != 0'u64 or lease.resources.memory.value == 0'u64:
    return GrantMemoryCap(known: false)
  var machine: MachineCapacity
  if not daemon.machineFor(lease.resources.resolvedMachineId(), machine):
    return GrantMemoryCap(known: false)
  # The figures are read out of the row in place: a grant copies no row
  # (its window and width history are sequences).
  var corroborated = 0'u64
  var corroboratedFrom: PeakOrigin
  var maxPeak = 0'u64
  var maxPeakAt = 0'u64
  var maxPeakSession = ""
  var declared = 0'u64
  if lease.commandStatsId.len > 0:
    if daemon.sessions.hasKey(lease.sessionId.value):
      let key = estimateTableKey(
        daemon.sessions[lease.sessionId.value].sessionScope(),
        lease.commandStatsId)
      if daemon.estimates.hasKey(key):
        corroborated = corroboratedPeakBytes(daemon.estimates[key].peakWindow)
        corroboratedFrom = corroboratedPeakOrigin(daemon.estimates[key])
        maxPeak = daemon.estimates[key].maxObservedPeakBytes
        maxPeakAt = daemon.estimates[key].maxPeakUnixMillis
        maxPeakSession = daemon.estimates[key].maxPeakSession
    let declaration = estimateTableKey(DeclarationScope, lease.commandStatsId)
    if daemon.estimates.hasKey(declaration):
      declared = daemon.estimates[declaration].declaredCapBytes
  result = grantMemoryCap(corroborated, declared, machine.memoryBytes.value,
    othersMemoryBytes, daemon.config.memoryCapFactorMilli, maxPeak,
    maxPeakAt, maxPeakSession, lease.stateDependentPeak)
  result.corroboratedPeakOrigin = corroboratedFrom

proc memoryKeptFromLease(daemon: RunQuotaDaemon; lease: LeaseRow): uint64 =
  ## *H* of the memory cap (`memory_caps.grantMemoryCap`): what admission
  ## keeps from `lease` on its machine now, the figure `fitsNow` judged it
  ## against.
  ##
  ## * The memory the OTHER leases on that machine charge to its ledger:
  ##   granted, starting or running, any user. Read before `lease` itself is
  ##   charged, so it is every other lease's.
  ## * Plus the reserved memory of every class other than `lease`'s own that
  ##   the class does not hold (`protectedFrom`). Reserved memory is never
  ##   lent, so admission could never grant it to `lease`, and a `budget`
  ##   cap that left it in would let a first-run lease outside the class
  ##   grow into what the class was promised. What a class holds is already
  ##   in the ledger figure, so only the unheld part is added. Reservations
  ##   apply to the `local` machine only, as in `fits`.
  var machine: MachineCapacity
  if not daemon.machineFor(lease.resources.resolvedMachineId(), machine):
    return 0'u64
  result = daemon.machineUsage.getOrDefault(machine.id, MachineUsage()).memory
  if machine.id == DefaultMachineId:
    var protectedCpu, protectedMemory: uint64
    daemon.protectedFrom(lease.className, protectedCpu, protectedMemory)
    result += protectedMemory

proc recordedRoomWaitMillis(daemon: RunQuotaDaemon): int64 =
  ## How long a request may wait for the room its command is RECORDED to
  ## have reached: two `admission.max-wait`, or two of the default ones with
  ## the starvation bound off. Only time in which that room is all that is
  ## missing counts (`LeaseRow.capRoomWaitMillis`): a request that waited
  ## hours for CPU would otherwise have used it up before the first moment
  ## it could start, and would start into any room above the floor.
  ##
  ## WHY IT ENDS. That room may need every other lease to be over, and one
  ## long-lived lease would make the wait endless, for the request and for
  ## all the memory work behind it once it is held. After this it starts
  ## with the room there is, which is its cap; the floor still applies.
  let maxWait = daemon.config.admissionMaxWaitMillis
  2'i64 * (if maxWait > 0'i64: maxWait else: DefaultMaxWaitMillis)

proc budgetCapRoomFor(daemon: RunQuotaDaemon; lease: LeaseRow;
                      room, budget: var uint64): uint64 =
  ## The room `lease` must be granted into for its memory cap, or 0 when no
  ## room is required: a sub-lease or a lease without memory (no cap of its
  ## own), or a lease whose cap would not have basis `budget` (a learned or
  ## declared cap does not depend on the room left). `room` receives the
  ## room it would be capped at now (B − H), `budget` its machine's budget.
  ## The command's recorded peaks count for `recordedRoomWaitMillis`.
  room = 0'u64
  budget = 0'u64
  let cap = daemon.leaseMemoryCap(lease, daemon.memoryKeptFromLease(lease))
  if not cap.known or cap.basis != mcbBudget:
    return 0'u64
  room = cap.capBytes
  budget = cap.budgetBytes
  var conservative, recent, breach: uint64
  if lease.commandStatsId.len > 0 and
      daemon.sessions.hasKey(lease.sessionId.value) and
      lease.capRoomWaitMillis < daemon.recordedRoomWaitMillis():
    let key = estimateTableKey(
      daemon.sessions[lease.sessionId.value].sessionScope(),
      lease.commandStatsId)
    if daemon.estimates.hasKey(key):
      conservative = daemon.estimates[key].conservativeMemoryBytes
      recent = daemon.estimates[key].recentPeakMemoryBytes
      breach = daemon.estimates[key].lastBreachPeakBytes
  var cpuNeverLent, reservedMemory: uint64
  if lease.resources.resolvedMachineId() == DefaultMachineId:
    daemon.reservedElsewhere(lease.className, cpuNeverLent, reservedMemory)
  budgetCapRoomNeeded(lease.expectedMemoryBytes, conservative, recent,
    breach, cap.budgetBytes, reservedMemory)

proc budgetCapRoomAllows(daemon: RunQuotaDaemon; id: uint64): bool =
  ## Whether lease `id` may be granted as far as its memory cap is
  ## concerned. A lease with no learned or declared cap is capped at the
  ## memory not promised to other work at its grant (basis `budget`); one
  ## granted into less room than it is known to need is killed as soon as it
  ## grows past it. Such a grant waits (`noteCapRoomWait`), until that room
  ## is there (spec: § Memory Caps, "Room
  ## for a first run's cap"). Never a refusal, and never for ever: the
  ## figure is at most what this request could have on an empty machine, and
  ## a recorded one counts for a bounded time (`recordedRoomWaitMillis`).
  var room, budget: uint64
  let needed = daemon.budgetCapRoomFor(daemon.leases[id], room, budget)
  needed == 0'u64 or room >= needed

proc beginCapRoomPass(daemon: var RunQuotaDaemon) =
  ## As a pass begins: what the last one held only for room, and how long
  ## ago that was.
  let now = monoMillis()
  daemon.capRoomSinceLastPassMillis = max(0'i64,
    now - daemon.capRoomPassMillis)
  daemon.capRoomPassMillis = now
  daemon.capRoomHeldBefore.clear()
  for id in daemon.capRoomHeld.keys:
    daemon.capRoomHeldBefore.incl(id)
  daemon.capRoomHeld.clear()

proc creditCapRoomWait(daemon: var RunQuotaDaemon; id: uint64) =
  ## Everything but room would admit `id` in this pass. If the last pass
  ## held it only for room, it has waited for that alone since then. BOTH ENDS are asked: a
  ## grant made later in the last pass may have taken the CPU it needs, and
  ## the time until that is back is not a wait for room. Added up, not
  ## restarted, so a changing queue can neither prolong the wait for ever
  ## nor use it up. Called before the room is judged, so that the pass that
  ## reaches the bound also grants it.
  if id in daemon.capRoomHeldBefore:
    daemon.capRoomHeldBefore.excl(id)
    daemon.leases[id].capRoomWaitMillis += daemon.capRoomSinceLastPassMillis

proc expectedPeakWayOut*(launcher: string): string =
  ## How the caller of a waiting first run states its expected peak, in the
  ## words of the launcher that asked (its session name), so the waiting
  ## line names the flag of the command that is waiting. A launcher with no
  ## such flag, or one RunQuota does not know, is told what to state and
  ## where the flag exists.
  case launcher
  of "runquota run":
    "declare its peak with runquota run --expect-mem SIZE"
  of "runquota jobserver":
    "declare its peak with runquota jobserver --expect-mem SIZE"
  else:
    "state its expected peak with the request (runquota run and " &
      "runquota jobserver take --expect-mem SIZE)"

proc noteCapRoomWait(daemon: var RunQuotaDaemon; id: uint64) =
  ## In this pass the room for its memory cap is all that keeps `id` from
  ## being granted: everything else would admit it. Its queue reason says
  ## so, and the time until the next pass counts towards the bound on
  ## waiting for a recorded peak (`creditCapRoomWait`).
  let lease = daemon.leases[id]
  var room, budget: uint64
  let needed = daemon.budgetCapRoomFor(lease, room, budget)
  let recorded = lease.expectedMemoryBytes == 0'u64 and
    needed > budgetCapRoomFloor(budget)
  let source =
    if lease.expectedMemoryBytes > 0'u64:
      "its expected peak, as far as this machine can give it"
    elif not recorded:
      "the floor for a first run"
    else: "what this command is recorded to have reached (runquota " &
      "estimates)"
  # THE WAY OUT IS IN THE MESSAGE, not only in the detail: a client that
  # prints one line shows the message. A request that stated its peak has
  # used it already, and is not told to.
  let launcher =
    if daemon.sessions.hasKey(lease.sessionId.value):
      daemon.sessions[lease.sessionId.value].name
    else: ""
  let wayOut =
    if lease.expectedMemoryBytes > 0'u64: ""
    else: expectedPeakWayOut(launcher)
  daemon.capRoomHeld[id] = diagnostic(diagDenied,
    "waiting for memory room: " & humanBytes(room) & " free for its " &
    "memory cap, needs " & humanBytes(needed) &
    (if wayOut.len > 0: "; " & wayOut else: ""),
    "no learned memory cap is recorded for " &
    (if lease.commandStatsId.len > 0: lease.commandStatsId
      else: "this command") &
    ", so its cap is the memory not promised to other work when it is " &
    "granted; it waits for " & humanBytes(needed) & " (" & source &
    ") rather than start with less and be killed. " &
    (if recorded:
      "It waits for that at most " &
        $(daemon.recordedRoomWaitMillis() div 1000) & " s, counting only " &
        "time in which nothing else is missing (" &
        $(lease.capRoomWaitMillis div 1000) & " s so far), then starts " &
        "with the room there is, from " &
        humanBytes(budgetCapRoomFloor(budget)) & " up. "
    else: "") &
    (if wayOut.len > 0:
      "To be judged by your figure instead, " & wayOut & "."
    else: "It is judged by the peak it stated."))

proc growthExpectation(daemon: RunQuotaDaemon;
                       commandStatsId: string): GrowthExpectationMessage =
  ## The cap figures of a command for `runquota expect-growth`: the
  ## declaration, and over every launcher's learned row of that id the
  ## largest successful peak, the highest admission figure and the most
  ## recent breach.
  ##
  ## O(SCOPES), NOT O(ROWS): one lookup per launcher scope the daemon has
  ## learned anything in (`estimateScopes`, a handful of session names),
  ## plus one for the declaration, so a query costs the same on a host that
  ## has learned a million commands as on one that has learned ten.
  result.factorMilli = effectiveFactorMilli(daemon.config.memoryCapFactorMilli)
  let declarationKey = estimateTableKey(DeclarationScope, commandStatsId)
  if daemon.estimates.hasKey(declarationKey):
    let row = daemon.estimates[declarationKey]
    if row.declaredCapBytes > 0'u64:
      result.found = true
      result.declaredCapBytes = row.declaredCapBytes
      result.declaredByUid = row.declaredByUid
      result.declaredUnixMillis = row.declaredUnixMillis
  for scope in daemon.estimateScopes:
    let key = estimateTableKey(scope, commandStatsId)
    if not daemon.estimates.hasKey(key):
      continue
    let row = daemon.estimates[key]
    # A ROW TAUGHT ONLY A WIDTH (`learned_width`) holds no memory figure:
    # every finish that teaches memory counts in `sampleCount`.
    if row.sampleCount == 0'u32:
      continue
    result.found = true
    result.maxObservedPeakBytes = max(result.maxObservedPeakBytes,
      row.maxObservedPeakBytes)
    result.conservativeMemoryBytes = max(result.conservativeMemoryBytes,
      row.conservativeMemoryBytes)
    if row.lastBreachUnixMillis > result.lastBreachUnixMillis:
      result.lastBreachCapBytes = row.lastBreachCapBytes
      result.lastBreachPeakBytes = row.lastBreachPeakBytes
      result.lastBreachUnixMillis = row.lastBreachUnixMillis

proc foldFinishAtGrant(daemon: var RunQuotaDaemon; key: string;
                       lease: LeaseRow; finish: LeaseFinishedMessage;
                       verdict: ContentionVerdict) =
  ## Fold a judged finish into `key`'s estimate AT THE WIDTH THE LEASE WAS
  ## GRANTED, as the execution row records it: a resizable lease's charge at
  ## its finish is wherever its narrowing and widening left it, and a VM
  ## lease's is the guest's last reported use, neither of which is the width
  ## the run is learned at. Apart from the judgement (which reads the host's
  ## ambient samples) so a test can hand it a verdict.
  ##
  ## ONLY A SUCCESSFUL RUN ON AN ORDINARY GRANT teaches the duration and the
  ## shape: a run that was stopped or failed did not run the command's
  ## curve, and a reclaimed one ran it at a lower weight. The learned width
  ## has the same success rule (`updateEstimateFromFinish`).
  var estimate = daemon.cpuEstimates.getOrDefault(key)
  estimate.fold(finish.totals, finish.cpuProfile,
    lease.grantCpuMilli, verdict,
    representative = finish.finish.kind == lfSucceeded and
      not lease.reclaimed)
  # THE I/O FIGURES, from the same finish, in memory with the rest of the
  # key's estimate: the rate from the totals every finish carries, the
  # wait share and the shape where the launcher took the series. They are
  # not published in the shared aggregate table. The daemon applies the
  # learned class itself (`resolveIoClass`); planning clients send none.
  estimate.foldIo(finish.totals, finish.sizing.io, finish.sizing.ioProfile)
  daemon.cpuEstimates[key] = estimate

proc finishVerdict(daemon: RunQuotaDaemon;
                   finish: LeaseFinishedMessage): ContentionVerdict =
  ## Whether a run that has just finished was contended (`cpu_shape`),
  ## judged against the ambient samples the sampler holds in memory for the
  ## run's window; the store is not read. Unknown with no totals, and with
  ## no sample in the window: capture off (the sampler runs only with it),
  ## or a run shorter than one cadence.
  if not finish.totals.known:
    return cvUnknown
  let finishedAt = unixMillisNow()
  var busyPct = 0.0
  let samples = meanHostCpuBusyPct(
    finishedAt - min(finishedAt, clientInt64(finish.totals.durationMillis)),
    finishedAt, busyPct)
  contention(busyPct, samples, finish.totals.totalCpuMicros,
    finish.totals.durationMillis, countProcessors(),
    daemon.config.profileUncontendedPct)

proc finishFreeAboveGrant(finish: LeaseFinishedMessage; grantMilli: uint32;
                          finishedAt = unixMillisNow()): bool =
  ## Whether the CPU free to a run that finished at `finishedAt` (Unix
  ## milliseconds; now, for a finish being handled) stayed at least its
  ## grant plus one slot (`learned_width.hadFreeAboveGrant`), judged against
  ## the busiest of the ambient samples the sampler holds in memory for the
  ## run's window, computed as `finishVerdict` computes it (each from its
  ## own reading of the clock); the store is not read. False with no
  ## totals, and with no sample in the window: capture off (the sampler runs
  ## only with it), or a run shorter than one cadence.
  if not finish.totals.known:
    return false
  var peakPct = 0.0
  let samples = peakHostCpuBusyPct(
    finishedAt - min(finishedAt, clientInt64(finish.totals.durationMillis)),
    finishedAt, peakPct)
  hadFreeAboveGrant(peakPct, samples, finish.totals.totalCpuMicros,
    finish.totals.durationMillis, countProcessors(), grantMilli)

proc foldCpuEstimateFromFinish(daemon: var RunQuotaDaemon; lease: LeaseRow;
                               finish: LeaseFinishedMessage;
                               verdict: ContentionVerdict) =
  ## Fold a finish's totals and CPU profile into its key's learned CPU
  ## estimate (``cpu_shape``), with the run's `verdict` (`finishVerdict`).
  if lease.commandStatsId.len == 0 or not finish.totals.known:
    return
  if not daemon.sessions.hasKey(lease.sessionId.value):
    return
  let scope = daemon.sessions[lease.sessionId.value].sessionScope()
  let key = estimateTableKey(scope, lease.commandStatsId)
  daemon.foldFinishAtGrant(key, lease, finish, verdict)
  daemon.cpuEstimateTeachers.mgetOrPut(key, @[]).addOwner(
    ownerIdOf(lease.peer))

proc queueRunRow(daemon: var RunQuotaDaemon; row: RunRow;
                 principal: Option[OwnerPrincipal]) =
  ## Queues a run's ``runs`` row, or keeps it OWED when the writer refuses
  ## it at the door (a full queue, the allocator), to be offered again
  ## ahead of the run's next row (``runRowQueued``). An owed row is counted
  ## dropped once, when it is forgotten unwritten (``forgetOwedRun``), not at
  ## every refusal: one that reaches the store in the end was never lost.
  let statement = runInsertStatement(row)
  # A RUN THAT NAMES AN OWNER IS HELD WHILE THE OWNER LEDGER IS UNREAD: the
  # daemon cannot tell whether that owner is who the owner table says holds
  # its id (`owners.unread`). Held, owed and unwritten; ``runRowQueued``
  # then keeps every row of the run out of the writer.
  if row.ownerUid.isSome and daemon.owners.unread:
    daemon.observationRunsOwed[row.runId] = statement
    daemon.observationRunsHeld[row.runId] = principal
    return
  if not enqueueRunStatement(statement, row.runId, countRefusal = false):
    daemon.observationRunsOwed[row.runId] = statement

proc forgetOwedRun(daemon: var RunQuotaDaemon; runId: string) =
  ## The run is over, and a row still owed for it never will be written:
  ## counted dropped, daemon-wide, once.
  daemon.observationRunsHeld.del(runId)
  if daemon.observationRunsOwed.hasKey(runId):
    daemon.observationRunsOwed.del(runId)
    noteObservationsDropped()

proc runIsOpen(daemon: RunQuotaDaemon; runId: string): bool =
  for open in daemon.observationRunIds.values:
    if open == runId:
      return true
  false

proc runRowQueued(daemon: var RunQuotaDaemon; runId: string): bool =
  ## Whether ``runId``'s ``runs`` row is queued or written, so a row that
  ## names the run may be queued after it. Called AHEAD OF every such row.
  ##
  ## A PREREQUISITE COUNTS AS RECORDED ONLY ONCE ITS BATCH HAS COMMITTED
  ## (`docs/database.md`, "users" and "Two writers"). A row the writer
  ## refused at the door is owed here; one it gave up after its batches
  ## rolled back comes back through ``takeAbandonedRuns`` and is owed again
  ## if its run is still open. An owed row is offered again now, ahead of
  ## the caller's row; the writer drains ``runs`` ahead of ``executions``,
  ## so the run is in the same batch as that row or an earlier one. False
  ## means the row is still owed, and the caller must not queue a row that
  ## names it: the store would refuse it and take its batch down with it.
  for abandoned in takeAbandonedRuns():
    # THE CALLER'S OWN RUN IS OPEN BY DEFINITION: it is about to queue a row
    # that names it. That is not the same test as ``runIsOpen`` for a
    # standalone client's flush (``captureDeferredBatch``), whose run has no
    # session and so no entry in ``observationRunIds``. Without this, a
    # flush whose row the writer gave up on mid-loop would count the row
    # dropped, find it not owed, and queue the flush's remaining records
    # under a run the store has no row for.
    if abandoned.runId == runId or daemon.runIsOpen(abandoned.runId):
      daemon.observationRunsOwed[abandoned.runId] = abandoned.statement
    else:
      # Its run has ended: nothing will name it again.
      noteObservationsDropped()
  if daemon.observationRunsHeld.hasKey(runId):
    # HELD WHILE THE OWNER LEDGER WAS UNREAD (`queueRunRow`). Still unread:
    # the caller's row names an owner nobody can vouch for, and is dropped
    # and counted. Read since: a principal the read showed to collide gets
    # nothing written, ever; any other has its run written now, after its
    # owner's row.
    if daemon.owners.unread:
      daemon.owners.dropForUnread()
      return false
    let principal = daemon.observationRunsHeld[runId]
    if principal.isSome and daemon.owners.isRefused(principal.get):
      daemon.observationRunsOwed.del(runId)
      daemon.owners.dropForUnread()
      return false
    daemon.observationRunsHeld.del(runId)
  if not daemon.observationRunsOwed.hasKey(runId):
    return true
  # ITS OWNER'S `users` ROW FIRST: a run row is owed because a batch was
  # refused or rolled back, and the owner's row may have been lost with it.
  daemon.recordOwedOwner(daemon.observationRunOwners.getOrDefault(runId))
  if enqueueRunStatement(daemon.observationRunsOwed[runId], runId,
      countRefusal = false):
    daemon.observationRunsOwed.del(runId)
    return true
  false

proc statedOrNone(value: string): Option[string] =
  ## A declared value, or NULL when nothing was declared.
  if value.len > 0: some(value) else: none(string)

proc openObservationRun(daemon: var RunQuotaDaemon; session: SessionRow) =
  ## One ``runs`` row per registered session, opened at its registration or,
  ## for a session registered while the store was still being verified,
  ## when capture comes on (``installCapture``). The row is written once,
  ## and never updated: ``finished_at`` and ``exit_status``
  ## stay NULL until the protocol carries client-declared run boundaries
  ## over the socket. NULL says "not declared"; a zero would have claimed a
  ## measurement nobody made.
  ##
  ## ``complete`` and 0 drops say what is known NOW, which is that nothing
  ## has been lost yet. What the run loses later is written in its end
  ## record when the session ends (``endObservationRun``), and a run's
  ## verdict is the two rows read together.
  if not daemon.observationCaptureEnabled:
    return
  # THE OWNER'S `users` ROW GOES FIRST: `runs_owner_is_a_user` aborts a run
  # naming an owner with no row -- taking the whole writer batch, every
  # user's rows in it, with it. The row may be owed for two reasons: the
  # Hello was answered while capture was off (the store still being
  # verified), or the writer gave up on the upsert it queued then. A
  # principal the ledger refuses (an id collision) is recorded as no owner
  # rather than the colliding one; otherwise `recordOwedOwner` queues
  # whatever is owed, abandoned rows included, ahead of the run row.
  var owner = ownerIdOf(session.peer)
  let principal = ownerPrincipalOf(session.peer)
  if principal.isSome and
      daemon.noteOwner(principal.get, none(string)).len > 0:
    owner = none(int64)
  daemon.recordOwedOwner(owner)
  let runId = opaqueId("run-")
  daemon.observationRunIds[session.id.value] = runId
  daemon.observationRunOwners[runId] = owner
  # NOT DISCARDED WHEN THE QUEUE REFUSES IT: owed, and offered again ahead
  # of the run's next row (`runRowQueued`).
  daemon.queueRunRow(RunRow(
    runId: runId,
    hostId: daemon.observationHostId,
    tool: session.name,
    toolVersion: session.version,
    invocationKind: "lease-session",
    # WHEN THE SESSION REGISTERED, which is now unless capture came on after
      # it (``installCapture``): the registration's monotonic time, moved onto
      # the wall clock.
    startedAtUnixMillis: unixMillisNow() -
      max(0'i64, monoMillis() - session.registeredAtMillis),
    finishedAtUnixMillis: none(int64),
    exitStatus: none(int64),
    # WHAT THE SESSION STATED ITS RUN WAS BUILT FROM (`RunAttributionMinor`),
      # never guessed from its working directory. NULL, not "", for a field
      # it did not state, and for every field of an older client.
    workspaceId: statedOrNone(session.attribution.workspaceId),
    profile: none(string),
    gitCommit: statedOrNone(session.attribution.gitCommit),
    gitBranch: statedOrNone(session.attribution.gitBranch),
    captureCompleteness: ccComplete,
    droppedObservations: 0,
    # SIZING DECLARATIONS (schema 8): what the session said it works for.
      # NULL, not "", when it said nothing.
    project:
      if session.project.len > 0: some(session.project) else: none(string),
    entryPoint:
      if session.entryPoint.len > 0: some(session.entryPoint)
      else: none(string),
    # THE SESSION'S OWNER, FROM PEER CREDENTIALS (schema 11), so a run with
    # no executions is still its owner's: sizing scopes candidate runs by
    # it. Its `users` row is queued ahead of this one (above).
    ownerUid: owner
  ), principal)

proc noteRunLoss(daemon: var RunQuotaDaemon; sessionId: uint64;
                 count = 1'i64) =
  ## Charge ``count`` lost observations to the run of ``sessionId``. A
  ## session with no run (capture off, or registered before it came on)
  ## has nothing to charge.
  if count <= 0 or not daemon.observationRunIds.hasKey(sessionId):
    return
  daemon.observationRunLosses[sessionId] =
    daemon.observationRunLosses.getOrDefault(sessionId, 0'i64) + count

proc noteLostExecution(daemon: var RunQuotaDaemon; lease: LeaseRow) =
  ## ``lease`` started an execution that will produce no row: its
  ## ``LeaseFinished`` was refused, or it is leaving the live set without
  ## one (released, or reclaimed with its client). Charged to the lease's
  ## run ONCE, however many of those happen to the same lease -- the refused
  ## frame leaves the lease running, and the release or reclaim that
  ## follows is the same lost execution. A lease that never started ran
  ## nothing, and a finished one has its row.
  if lease.state notin {leaseStateStarting, leaseStateRunning}:
    return
  if daemon.observationLostLeases.containsOrIncl(lease.id.value):
    return
  daemon.noteRunLoss(lease.sessionId.value)

proc endObservationRun(daemon: var RunQuotaDaemon; sessionId: uint64) =
  ## THE RUN OF ``sessionId`` HAS ENDED: queue its END RECORD.
  ##
  ## The ``runs`` row was written at registration and is immutable, so this
  ## is where what the run lost goes (``run_ends``): the losses this daemon
  ## charged to the session, to which the writer adds the rows it lost with
  ## a rolled-back batch. Called when
  ## the session closes and when it is reclaimed because its client went
  ## away -- every end the daemon sees. Nothing of the session can be
  ## recorded after it, so the session's run is forgotten here, and a second
  ## call does nothing.
  if not daemon.observationRunIds.hasKey(sessionId):
    return
  let runId = daemon.observationRunIds[sessionId]
  # A RUN THAT IS STILL OWED ITS ROW gets one last offer, so a run whose
  # row was refused and that recorded nothing since is still in the store
  # ahead of its end record. Owed after that, it is forgotten with the run:
  # its end record is then a no-op (`runEndInsertStatement`).
  discard daemon.runRowQueued(runId)
  daemon.forgetOwedRun(runId)
  daemon.observationRunOwners.del(runId)
  let losses = daemon.observationRunLosses.getOrDefault(sessionId, 0'i64)
  daemon.observationRunIds.del(sessionId)
  daemon.observationRunLosses.del(sessionId)
  daemon.observationRunExtensionRowTally.del(sessionId)
  discard enqueueRunEnd(daemon.observationHostId, runId, unixMillisNow(),
    losses)

proc selfReportExecutionKey(id: LeaseId): string =
  ## The live-set key for one lease's in-flight figures.
  "lease-" & $id.value

proc selfReportOwnerKey(id: SessionId): string =
  ## The owner every one of a session's reports carries, so the daemon's
  ## existing reclamation path can drop them all when the client behind
  ## that session goes away without ending them.
  "session-" & $id.value

proc applyLeaseObservation(daemon: var RunQuotaDaemon;
                           context: ConnectionContext;
                           msg: LeaseObservationMessage): bool =
  ## Folds one in-flight client report into ambient attribution, or
  ## refuses it. Returns whether it was accepted.
  ##
  ## NOTHING IS APPLIED UNTIL EVERY CHECK HAS PASSED. The order below is
  ## checks first, single mutation last, and it is not stylistic: a
  ## half-applied report is a row that describes no moment — the exact
  ## defect the ambient-sampler work spent a rewrite removing from the sampler — and "reject
  ## the rest of the message" is no help once the CPU figure is already in
  ## the live set.
  ##
  ## THE OWNERSHIP CHECK IS THE ONE THAT MATTERS. One host-wide daemon
  ## holds every user's leases, so a report naming a lease the sending
  ## session does not own would let any local participant deflate another
  ## user's ``foreign_*`` — silently, since the arithmetic stays
  ## self-consistent and the clamp hides the overshoot. The session must
  ## exist, must be one THIS CONNECTION registered, and must own the lease.
  if not daemon.sessions.hasKey(msg.sessionId.value):
    return false
  var ownsSession = false
  for id in context.sessionIds:
    if id.value == msg.sessionId.value:
      ownsSession = true
      break
  if not ownsSession:
    return false
  if not daemon.leases.hasKey(msg.leaseId.value):
    return false
  let lease = daemon.leases[msg.leaseId.value]
  if lease.sessionId.value != msg.sessionId.value:
    return false
  # A figure for an execution that is not running describes nothing that is
  # consuming the machine now, and `self_*` is a sum over CONCURRENTLY LIVE
  # executions.
  if lease.state notin {leaseStateGranted, leaseStateStarting,
      leaseStateRunning}:
    return false
  if leaseObservationRefusal(msg, unixMillisNow()).len > 0:
    return false
  reportSelfExecution(
    selfReportExecutionKey(msg.leaseId),
    observedCpuPct(msg.cpuMilliPct),
    int64(min(msg.rssBytes, uint64(high(int64)))),
    selfReportOwnerKey(msg.sessionId))
  true

proc endLeaseSelfReport(daemon: var RunQuotaDaemon; id: LeaseId) =
  ## The ordinary exit: this lease is over, so its figures stop counting
  ## towards ``self_*``. Leaving them in would grow ``self`` without bound
  ## and drive ``foreign`` to the clamp.
  endSelfReportedExecution(selfReportExecutionKey(id))

proc reapSessionSelfReports(daemon: var RunQuotaDaemon; id: SessionId) =
  ## The crash exit, taken on behalf of a client that cannot take it.
  daemon.selfReportsReaped +=
    uint64(endSelfReportsForOwner(selfReportOwnerKey(id)))

proc observationTermination*(finish: LeaseFinish): Termination =
  ## The client's stated conclusion mapped onto the specification's
  ## termination set.
  ##
  ## EXPORTED SO THE MAPPING CAN BE ENUMERATED. Every one of the five
  ## ``Termination`` values must be REACHABLE from some finish a client can
  ## send -- ``tTimeout`` was not until ``lfTimedOut`` existed, and a value
  ## no code can produce is a claim the schema makes and the daemon cannot
  ## keep. That is a property of this function, so it is asserted on this
  ## function.
  ##
  ## THERE IS NO ORDERING QUESTION LEFT, AND NO ``else`` BRANCH. This used
  ## to be a ladder of tests ordered "by specificity", because a finish
  ## carried four overlapping fields and a kill for memory, a kill at a
  ## deadline and a kill by signal could all be true of one message at
  ## once; whichever test ran first won, and the comment explaining why
  ## was longer than the code. ``LeaseFinish`` names ONE conclusion, so
  ## this is a total function over its kinds.
  ##
  ## THE MISSING ``else`` IS PART OF THE PREVENTION. An eighth kind added
  ## later is a compile error here rather than a silent fall-through onto
  ## ``exited``, which is what an ``else`` would have made of it.
  ##
  ## ONE FUNCTION FOR BOTH WRITE PATHS. The standalone flush carries the
  ## same ``LeaseFinish``, so a lease-backed row and a deferred row cannot
  ## describe the same death with different words -- they used to be two
  ## mappings over two shapes, kept in step by hand.
  case finish.kind
  of lfSucceeded, lfFailed: tExited
  of lfCrashed: tSignalled
  of lfOomKilled: tOomKilled
  of lfTimedOut: tTimeout
  of lfCancelled, lfLaunchFailed: tRefused
  of lfCapExceeded: tCapExceeded

proc executionCompleteness*(finish: LeaseFinishedMessage): CaptureCompleteness =
  ## The verdict on a leased execution's row: DEGRADED WHEN THE FIGURES COVER
  ## ONLY PART OF THE TREE. The launcher says so
  ## (`LeaseFinishedMessage.partialTree`); one older than that word says
  ## nothing, and its row stays `complete`.
  ##
  ## `stats summary` reads `degraded` on a leased row whose command exited as
  ## "the tree outlived the command" and leaves out its duration. A second
  ## reason here needs a way to tell the two apart
  ## (`tests/unit/t_degraded_exit_has_one_cause.nim`).
  if finish.partialTree: ccDegraded else: ccComplete

const MaxRememberedExecutions = 4096
  ## How many finished leases keep their execution id available for an
  ## extension row. Large enough that a client sending its rows at
  ## the END of a build -- which is when a build system knows the output
  ## sizes and evidence counts -- still finds them, small enough that a
  ## client which never sends any costs a bounded amount.

proc afterExecutionIds(daemon: RunQuotaDaemon; lease: LeaseRow;
                       sizing: FinishSizing): Option[seq[string]] =
  ## The client's `after` list (lease ids of its own session) as the
  ## execution ids this daemon recorded for those leases.
  ## Declared-but-empty stays declared (``some(@[])``).
  ##
  ## A LIST WITH ONE ID THIS DAEMON CANNOT TRANSLATE IS NOT DECLARED AT ALL
  ## (``none``, stored NULL): a lease of another session, one that never
  ## finished, or one evicted from ``observationExecutionIds``. Dropping
  ## only that id used to store the rest as the declared list, and the
  ## sizing replay then made the execution ready when the remaining
  ## prerequisites finished -- possibly before the dropped one, so the
  ## replayed peak and makespan were computed for a dependency graph the
  ## build did not have, with nothing recording that an edge was lost. With
  ## no list the replay falls back to its positional order, which keeps
  ## every earlier execution ahead of this one.
  if not sizing.afterKnown:
    return none(seq[string])
  var ids: seq[string] = @[]
  for raw in sizing.afterLeases:
    if not daemon.observationExecutionIds.hasKey(raw):
      return none(seq[string])
    let entry = daemon.observationExecutionIds[raw]
    if entry.sessionId != lease.sessionId.value:
      return none(seq[string])
    if entry.executionId notin ids:
      ids.add(entry.executionId)
  some(ids)

proc captureObservation(daemon: var RunQuotaDaemon; lease: LeaseRow;
                        finish: LeaseFinishedMessage;
                        task = none(TaskIdentity)) =
  ## Appends one immutable execution row. In-memory only: the enqueue takes
  ## an uncontended lock and returns, and a background thread does the IO
  ## so recording never blocks the work. A dropped row is counted, never
  ## an error to the client.
  ##
  ## NOTHING HERE CHECKS THE FINISH AGAINST ITSELF ANY MORE, and that is
  ## the point of ``LeaseFinish`` rather than an omission. This proc used
  ## to open by refusing a finish that claimed a kill beside exit status 0
  ## and no signal, because the client API let a caller state one by
  ## accident and §"The Execution Spine" forbids a row whose termination
  ## its other columns contradict. The claim and its evidence now travel
  ## as one value, so ``finish.finish`` reaching this line at all is proof
  ## it reconciles -- ``decodeLeaseFinished`` is the only way in and it
  ## builds nothing else.
  ##
  ## THE REFUSAL DID NOT DISAPPEAR, IT MOVED TO THE FRAME. Bytes from a
  ## socket are outside the type system, so the check now lives where the
  ## bytes are read and what it catches is a MALFORMED FRAME -- see
  ## ``leaseFinishFromWire``. The loss is still COUNTED in
  ## ``observationsContradictory`` and still readable through the
  ## ``observations`` inspection subject.
  if not daemon.observationCaptureEnabled:
    return
  if not daemon.observationRunIds.hasKey(lease.sessionId.value):
    # A FINISH WITH NO RUN TO NAME, WHILE CAPTURE IS ON, IS A LOST ROW, and
    # a lost row is counted, never silent. Every registered session has a
    # run once capture is on (``installCapture`` opens the ones registered
    # before), so this is a guard: if it is ever reached, ``dropped`` says
    # so. There is no run to charge it to.
    noteObservationsDropped()
    return
  # THE RUN'S ROW FIRST, if it is still owed (`runRowQueued`). One that
  # cannot be queued now leaves this execution unrecorded rather than
  # refused by the store with every other row of its batch, and the loss is
  # counted daemon-wide and charged to the run like any refusal at the
  # door. Checked before the execution is remembered, so no extension row
  # can name an execution that will not exist.
  if not daemon.runRowQueued(daemon.observationRunIds[lease.sessionId.value]):
    noteObservationsDropped()
    daemon.noteRunLoss(lease.sessionId.value)
    return
  let finishedAt = unixMillisNow()
  let startedAt =
    if lease.startedAtUnixMillis > 0: lease.startedAtUnixMillis else: finishedAt
  let executionId = opaqueId("exec-")
  # REMEMBERED BEFORE THE ROW IS ENQUEUED, so a client whose extension row
  # arrives immediately after its LeaseFinished ack still finds the entry.
  # The row itself is queued, not written, so "the execution exists" is a
  # statement about this table and not about the database.
  daemon.observationExecutionIds[lease.id.value] =
    (executionId: executionId, sessionId: lease.sessionId.value)
  daemon.observationExecutionOrder.add(lease.id.value)
  while daemon.observationExecutionOrder.len > MaxRememberedExecutions:
    let evicted = daemon.observationExecutionOrder[0]
    daemon.observationExecutionOrder.delete(0)
    daemon.observationExecutionIds.del(evicted)
  # THE OWNER'S ROW FIRST, if it is still owed; see `recordOwedOwner`.
  daemon.recordOwedOwner(ownerIdOf(lease.peer))
  let queued = enqueueExecutionRow(ExecutionRow(
    executionId: executionId,
    hostId: daemon.observationHostId,
    # The profile current when this ran. NULL only when detection
      # could not establish one: a wrong profile id would be worse than an
      # absent one, because an aggregate would then be reported against
      # hardware that was never measured.
    hardwareId:
      if daemon.observationHardwareId.len > 0:
        some(daemon.observationHardwareId)
      else:
        none(string),
    runId: daemon.observationRunIds[lease.sessionId.value],
    commandStatsId: lease.commandStatsId,
    leaseId: some(int64(lease.id.value)),
    startedAtUnixMillis: startedAt,
    finishedAtUnixMillis: finishedAt,
    # THE LAUNCHER'S DURATION WHEN IT SENT ONE: launch to reap on its own
    # clock, which is the run itself. The daemon's two stamps also contain
    # the round trips on either side of it.
    durationMillis:
      if finish.totals.known: clientInt64(finish.totals.durationMillis)
      else: max(0'i64, finishedAt - startedAt),
    exitStatus: int64(finish.finish.exitStatus),
    termination: observationTermination(finish.finish),
    attempt: 1,
    retryOf: none(string),
    peakRssBytes: clientInt64(finishPeakMemoryBytes(finish)),
    # NULL, NOT ZERO, WHEN THE CLIENT SENT NO TOTALS: an older client, or a
    # launcher that never reaped the root. Zero would be a measurement.
    cpuUserMillis:
      if finish.totals.known: some(clientInt64(
          finish.totals.cpuUserMicros div 1000))
      else: none(int64),
    cpuSysMillis:
      if finish.totals.known: some(clientInt64(
          finish.totals.cpuSysMicros div 1000))
      else: none(int64),
    maxProcesses: int64(finish.processCount),
    majorPageFaults: clientInt64(max(finish.majorPageFaults,
      finish.totals.majorPageFaults)),
    captureCompleteness: executionCompleteness(finish),
    droppedObservations: 0,
    # FROM PEER CREDENTIALS, never from the client. `lease.peer` was filled
    # in by `getpeereid`/`SO_PEERCRED` on the accepted connection;
    # `supervisorUserId` beside it is whatever the client put in its Hello
    # and is NOT usable here. One host-wide daemon holds every user's rows,
    # so a client-declared owner would let any participant write rows
    # attributed to another user -- the exact failure the per-user boundary
    # exists to prevent.
    #
    # NULL, not 0, when the transport cannot report credentials: 0 is root.
    ownerUid: ownerIdOf(lease.peer),
    cpuProfileIntervalMillis:
      if finish.cpuProfile.present: int64(finish.cpuProfile.intervalMillis)
      else: 0'i64,
    cpuProfileSamples: finish.cpuProfile.samples,
    # SIZING (schema 8). The request time and width are the daemon's own;
    # the rest is what the launcher measured or declared, NULL when it did
    # not (an older client, `sizing-data` off).
    requestedAtUnixMillis:
      if lease.requestedAtUnixMillis > 0: some(lease.requestedAtUnixMillis)
      else: none(int64),
    # The width it was GRANTED, not its charge at the finish: a resizable
    # lease's narrowings and widenings are in its CPU profile.
    cpuGrantedMilli: some(int64(lease.grantCpuMilli)),
    afterExecutionIds: daemon.afterExecutionIds(lease, finish.sizing),
    memoryProfileIntervalMillis:
      if finish.sizing.memoryProfile.present:
        int64(finish.sizing.memoryProfile.intervalMillis)
      else: 0'i64,
    memoryProfileSamples: finish.sizing.memoryProfile.samplesMiB,
    ioReadBytes:
      if finish.sizing.io.known: some(clientInt64(finish.sizing.io.readBytes))
      else: none(int64),
    ioWriteBytes:
      if finish.sizing.io.known: some(clientInt64(finish.sizing.io.writeBytes))
      else: none(int64),
    # RECORDED, AND USED FOR NOTHING ELSE: no reservation, cap or learned
    # figure is taken from these.
    needBytes:
      if finish.memoryFigures.needKnown:
        some(clientInt64(finish.memoryFigures.needBytes))
      else: none(int64),
    needCoversRun: finish.memoryFigures.needCoversRun,
    leafPeakBytes:
      if finish.memoryFigures.leafPeakKnown:
        some(clientInt64(finish.memoryFigures.leafPeakBytes))
      else: none(int64),
    leafSwapPeakBytes:
      if finish.memoryFigures.leafSwapPeakKnown:
        some(clientInt64(finish.memoryFigures.leafSwapPeakBytes))
      else: none(int64),
    statedMemoryBytes:
      if lease.statedMemoryBytes > 0'u64:
        some(clientInt64(lease.statedMemoryBytes))
      else: none(int64),
    # THE TASK, AS DECLARED ON THE FINISHING CONNECTION. The store computes
    # its id and queues the task's and its repository's insert-or-ignore in
    # this row's own queue entry, so the row never depends on what the
    # store already holds.
    task: task
  ))
  # REFUSED BY THE QUEUE: full, or capture inactive. The writer counts it
  # daemon-wide; the run is charged here, because only this call knows
  # whose execution it was.
  if not queued:
    daemon.noteRunLoss(lease.sessionId.value)

proc ownsSession(context: ConnectionContext; sessionId: uint64): bool =
  for id in context.sessionIds:
    if id.value == sessionId:
      return true
  false

proc applyIdentityDeclaration(daemon: RunQuotaDaemon;
                              context: var ConnectionContext;
                              msg: DeclareIdentityMessage): bool =
  ## Keeps one declared identity for this connection, or refuses it.
  ##
  ## THE DAEMON CHECKS WHAT IT CAN. The id must be the content address of
  ## the content (``runquota_core/identity_ids``), a remote must be one
  ## that canonicalizing again leaves unchanged (or ``local:`` and a commit
  ## hash, or empty), and a task's kind and name must be within their
  ## bounds. It cannot check which remote the client chose, or that a
  ## ``local:`` hash is really the root; a client that chooses differently
  ## splits one repository across two ids, in the visible direction.
  ##
  ## A TASK NEEDS ITS REPOSITORY DECLARED HERE FIRST: the store writes the
  ## repository's row with the task's, and only content declared on this
  ## connection is written. The same id with the same content changes
  ## nothing; with other content it is refused (it cannot happen without a
  ## hash collision or a client that lies about one of them).
  if not context.ownsSession(msg.sessionId.value) or
      not daemon.sessions.hasKey(msg.sessionId.value):
    return false
  let held = context.declaredRepositories.len + context.declaredTasks.len
  case msg.kind
  of ikRepository:
    if not isCanonicalRemote(msg.canonicalRemote) or
        repositoryId(msg.canonicalRemote) != msg.id:
      return false
    if context.declaredRepositories.hasKey(msg.id):
      return context.declaredRepositories[msg.id] == msg.canonicalRemote
    if held >= MaxDeclaredIdentitiesPerConnection:
      return false
    context.declaredRepositories[msg.id] = msg.canonicalRemote
    true
  of ikTask:
    if not validTaskContent(msg.taskKind, msg.name) or
        not context.declaredRepositories.hasKey(msg.repositoryId) or
        taskId(msg.repositoryId, msg.taskKind, msg.name) != msg.id:
      return false
    let task: DeclaredTask = (repositoryId: msg.repositoryId,
      kind: msg.taskKind, name: msg.name)
    if context.declaredTasks.hasKey(msg.id):
      return context.declaredTasks[msg.id] == task
    if held >= MaxDeclaredIdentitiesPerConnection:
      return false
    context.declaredTasks[msg.id] = task
    true

proc toDeclaration(msg: DeclareExtensionMessage): ExtensionDeclaration =
  ExtensionDeclaration(
    extensionId: msg.extensionId,
    owner: msg.owner,
    schemaVersion: int64(msg.schemaVersion),
    steps: msg.steps)

proc declaresData(context: ConnectionContext): bool =
  ## Whether this connection's declarations carry their ladder as data,
  ## which is what its client announced (`ExtensionSchemaMinor`).
  context.clientMinor >= ExtensionSchemaMinor

proc declaresReleases(context: ConnectionContext): bool =
  ## Whether this connection's ladders may release a column (operation kind
  ## 4), which is what its client announced (`LadderReleaseMinor`).
  context.clientMinor >= LadderReleaseMinor

proc declaresRunTables(context: ConnectionContext): bool =
  ## Whether this connection's ladders may create a run-keyed table
  ## (operation kind 5), which is what its client announced
  ## (`RunExtensionMinor`).
  context.clientMinor >= RunExtensionMinor

var declarationLock: Lock
  ## Serializes the store half of every `DeclareExtension`, which runs
  ## OUTSIDE the daemon-wide lock (`prepareDeclaration`). The daemon-wide
  ## lock used to serialize declarations as a side effect. Without this,
  ## two first declarations of one id race to create its table; the loser's
  ## "table already exists" is not a rejection, so it would DEGRADE the
  ## store and turn capture off for the whole host. Only declarers ever
  ## wait on it -- including a read-only one queued behind a create that is
  ## waiting on a pass -- and nothing holding it takes the daemon-wide lock.
initLock(declarationLock)

proc prepareDeclaration(store: ObservationStore; captureOn: bool;
                        context: ConnectionContext;
                        frame: RqspFrame): PreparedDeclaration =
  ## THE STORE HALF OF A `DeclareExtension`, RUN BEFORE THE DAEMON-WIDE LOCK
  ## AND NEVER UNDER IT.
  ##
  ## WHAT WAS WRONG. `declareClientExtension` called the store's
  ## `declareExtension` from `handleRequest`, which the connection worker
  ## runs under `sharedDaemon.lock`. Its create and migrate branches run a
  ## `begin immediate` script, and `begin immediate` waits on SQLite's busy
  ## timeout for whoever holds the write lock -- a retention pass's delete
  ## holds it for the length of the delete. One client's first declaration
  ## during a pass therefore stopped every lease grant, release and record
  ## on the host. So nothing that can wait on a pass may run under the
  ## daemon-wide lock.
  ##
  ## ``store`` is a `declarationHandle` of the daemon's store, taken under
  ## the lock by the caller with ``captureOn``; nothing here touches daemon
  ## state. The same checks the locked handler makes come first, so a
  ## declaration that would be refused there writes nothing here.
  ## ``context`` belongs to this connection's worker, which is this thread.
  ## An empty result means "nothing prepared": the locked handler then
  ## answers exactly as before (a refusal, or no capture).
  if frame.header.messageKind != rqDeclareExtension or not captureOn or
      store.isNil:
    return
  var msg: DeclareExtensionMessage
  if not decodeDeclareExtension(frame.payload, msg, context.declaresData(),
      context.declaresReleases(), context.declaresRunTables()):
    return
  if not context.ownsSession(msg.sessionId.value):
    return
  if not msg.declarative:
    # A LADDER OF SQL TEXT IS NEVER RUN. A client below the data form's
    # minor sent statements it wrote itself, which would run with the
    # daemon's rights on every table of the store; it is answered
    # `refused-format` and the store is not touched.
    result.outcome = eoRefusedFormat
  else:
    acquire(declarationLock)
    try:
      result.outcome = store.declareExtension(msg.toDeclaration())
    finally:
      release(declarationLock)
  result.present = true
  result.requestId = frame.header.requestId
  result.registryReads = store.registryReads
  for row in store.knownExtensions.values:
    result.learned.add(row)
  result.lastError = store.lastError
  result.status = store.status
  result.report = store.report

proc declareClientExtension(daemon: var RunQuotaDaemon;
                            context: ConnectionContext;
                            msg: DeclareExtensionMessage;
                            prepared: PreparedDeclaration):
    ExtensionDeclaredMessage =
  ## Register a client's extension, answering with the store's own
  ## outcome.
  ##
  ## RUNQUOTA WRITES THE LADDER'S SQL ITSELF. The declaration's steps are
  ## data the store composes into DDL (`runquota_ladder`), so a client's
  ## text never runs; nothing here knows what a column of this extension
  ## means. Every refusal the
  ## store can make is passed through by NAME, because "refused" and
  ## "accepted an older client" must never be told apart by their side
  ## effects alone.
  ##
  ## THE SESSION MUST BE ONE THIS CONNECTION REGISTERED, exactly as for an
  ## observation. A declaration creates a table in a host-wide store; a
  ## connection naming a session it never opened has no business doing so.
  ##
  ## THE WRITE HAPPENED BEFORE THIS RAN. ``prepared`` is the store half,
  ## done by `prepareDeclaration` on the connection's worker before the
  ## request took the daemon-wide lock; what is left here is publishing it.
  ## Both connection paths prepare every `DeclareExtension` frame, and the
  ## preparation skips one only when capture was off, the payload did not
  ## decode or the session was not this connection's. All three are
  ## refused above or before this is called, except capture coming on
  ## between the preparation and the lock: that declaration is answered
  ## `unavailable`, as it would have been a moment earlier, because
  ## declaring here would put the write back under the lock.
  if not daemon.observationCaptureEnabled:
    return ExtensionDeclaredMessage(accepted: false, outcome: $eoUnavailable)
  if not context.ownsSession(msg.sessionId.value):
    return ExtensionDeclaredMessage(accepted: false,
      outcome: "unknown-session")
  var outcome: ExtensionOutcome
  if prepared.present:
    let store = daemon.observationStore
    outcome = prepared.outcome
    store.registryReads += prepared.registryReads
    if prepared.lastError.len > 0:
      store.lastError = prepared.lastError
    if prepared.status != ssOpen and store.status == ssOpen:
      store.status = prepared.status
      store.report = prepared.report
    # WHAT THE PREPARATION LEARNED IS WHAT THE ROW PATH ANSWERS FROM. Its
    # registry read (or its own write) is the authoritative one, exactly as
    # when it ran here, so every entry it holds is merged -- for EVERY
    # outcome, not only a create or a migrate: an up-to-date declaration
    # after a restart is what fills this map for the rows that follow.
    #
    # THE HIGHER VERSION WINS, because publication order is not preparation
    # order: two declarations are serialized by `declarationLock`, but they
    # may reach this lock in either order. A version only moves forward and
    # an owner never changes (`declareExtension`), so the higher entry is
    # the later fact.
    for row in prepared.learned:
      if not store.knownExtensions.hasKey(row.extensionId) or
          store.knownExtensions[row.extensionId].schemaVersion <
            row.schemaVersion:
        store.rememberExtension(row)
  else:
    outcome = eoUnavailable
  ExtensionDeclaredMessage(
    accepted: outcome in {eoCreated, eoUpToDate, eoMigrated, eoAcceptedOlder},
    outcome: $outcome)

proc recordClientExtensionRow(daemon: var RunQuotaDaemon;
                              context: ConnectionContext;
                              msg: ExtensionRowMessage): bool =
  ## Attach one extension row to the execution the named lease produced.
  ##
  ## NOTHING IS QUEUED UNTIL EVERY CHECK HAS PASSED, in the same order and
  ## for the same reason as ``applyLeaseObservation``: the ownership check
  ## first, because one host-wide daemon holds every user's leases and a
  ## row naming somebody else's lease would attach this client's facts to
  ## another user's execution.
  ##
  ## IT GOES ON THE WRITER'S QUEUE, NOT INTO THE DATABASE. The insert is
  ## composed here (which needs the registry, which lives behind the store
  ## ref this thread owns) and executed by the background writer inside the
  ## same transaction that carries its parent execution -- so the foreign
  ## key is satisfied by construction rather than by timing.
  if not daemon.observationCaptureEnabled:
    return false
  if extensionRowRefusal(msg).len > 0:
    return false
  if not daemon.sessions.hasKey(msg.sessionId.value):
    return false
  var ownsSession = false
  for id in context.sessionIds:
    if id.value == msg.sessionId.value:
      ownsSession = true
      break
  if not ownsSession:
    return false
  if not daemon.observationExecutionIds.hasKey(msg.leaseId.value):
    # No execution was recorded for this lease, or its entry has aged out.
    # Either way there is no spine row to join to, and a row with an
    # invented key is worse than no row.
    return false
  let recorded = daemon.observationExecutionIds[msg.leaseId.value]
  # THE OWNERSHIP CHECK, against the session that actually held the lease
  # when the execution was recorded. A row naming somebody else's lease
  # would attach this client's facts to another user's execution, and one
  # host-wide daemon holds every user's rows.
  if recorded.sessionId != msg.sessionId.value:
    return false
  var cells: seq[ExtensionValue] = @[]
  for cell in msg.values:
    cells.add(
      case cell.kind
      of extCellNull: extNull()
      of extCellText: extText(cell.text)
      of extCellInt: extInt(cell.number)
      of extCellReal: extReal(wireRealValue(cell)))
  let admitted = daemon.observationStore.admitExtensionRow(
    ExtensionDeclaration(
      extensionId: msg.extensionId,
      owner: "",
      schemaVersion: int64(msg.schemaVersion),
      steps: @[]),
    ExtensionRow(
      hostId: daemon.observationHostId,
      executionId: recorded.executionId,
      columns: msg.columns,
      values: cells))
  if admitted.outcome != ewWritten:
    return false
  # The run of the execution the row joins, so a lost row is charged to it,
  # whether the queue refuses it here or a batch loses it later.
  let runId = daemon.observationRunIds.getOrDefault(recorded.sessionId, "")
  result = enqueueExtensionInsert(admitted.statement, runId)
  if not result:
    daemon.noteRunLoss(recorded.sessionId)

proc recordClientRunExtensionRow(daemon: var RunQuotaDaemon;
                                 context: ConnectionContext;
                                 msg: RunExtensionRowMessage): bool =
  ## Attach one row of a RUN-KEYED extension to the run the named session
  ## registered (`RunExtensionMinor`). The checks of
  ## ``recordClientExtensionRow``, in its order: the session must be this
  ## connection's, and the run is the daemon's record of it, never a run id
  ## the client names, so a row can only describe its own session's run.
  if not daemon.observationCaptureEnabled:
    return false
  if context.clientMinor < RunExtensionMinor:
    return false
  if extensionRowRefusal(ExtensionRowMessage(sessionId: msg.sessionId,
      extensionId: msg.extensionId, schemaVersion: msg.schemaVersion,
      columns: msg.columns, values: msg.values)).len > 0:
    return false
  if not daemon.sessions.hasKey(msg.sessionId.value):
    return false
  if not context.ownsSession(msg.sessionId.value):
    return false
  let runId = daemon.observationRunIds.getOrDefault(msg.sessionId.value, "")
  if runId.len == 0:
    # Registered while capture was off: the session has no run to key on.
    return false
  # THE RUN'S CAPS. A run is never pruned, so without them one session
  # could grow the store by 2^32 rows. Refused, counted and charged to the
  # run as a loss, so its end record says its rows are incomplete.
  let tally = daemon.observationRunExtensionRowTally.getOrDefault(
    msg.sessionId.value)
  if tally.total >= daemon.runExtensionRowCapPerRun or
      tally.perExtension.getOrDefault(msg.extensionId, 0) >=
        daemon.runExtensionRowCapPerExtension:
    inc daemon.observationRunExtensionRowsCapped
    daemon.noteRunLoss(msg.sessionId.value)
    return false
  var cells: seq[ExtensionValue] = @[]
  for cell in msg.values:
    cells.add(
      case cell.kind
      of extCellNull: extNull()
      of extCellText: extText(cell.text)
      of extCellInt: extInt(cell.number)
      of extCellReal: extReal(wireRealValue(cell)))
  let admitted = daemon.observationStore.admitRunExtensionRow(
    ExtensionDeclaration(
      extensionId: msg.extensionId,
      owner: "",
      schemaVersion: int64(msg.schemaVersion),
      steps: @[]),
    RunExtensionRow(
      hostId: daemon.observationHostId,
      runId: runId,
      rowIndex: int64(msg.rowIndex),
      columns: msg.columns,
      values: cells))
  if admitted.outcome != ewWritten:
    return false
  # THE RUN'S ROW AHEAD OF THIS ONE, as for any row naming the run: a row
  # whose run is still owed its row would be refused by the store and take
  # its batch with it.
  if not daemon.runRowQueued(runId):
    daemon.noteRunLoss(msg.sessionId.value)
    return false
  result = enqueueExtensionInsert(admitted.statement, runId)
  if not result:
    daemon.noteRunLoss(msg.sessionId.value)
    return
  let counted = addr daemon.observationRunExtensionRowTally.mgetOrPut(
    msg.sessionId.value, RunExtensionRowTally())
  inc counted.total
  inc counted.perExtension.mgetOrPut(msg.extensionId, 0)

proc captureDeferredBatch(daemon: var RunQuotaDaemon;
                          context: ConnectionContext;
                          msg: DeferredObservationsMessage;
                          contradictory: int): bool =
  ## Record one standalone client's exit flush: a ``runs`` row and one
  ## ``executions`` row per buffered record.
  ##
  ## THE COMPLETENESS VERDICT COMES FROM THE CLIENT AND IS WRITTEN AS SENT.
  ## The daemon has no way to know how much a client it never spoke to
  ## dropped, so it cannot form the verdict itself — but it can and does
  ## refuse the one verdict that cannot be true. ``ccComplete`` on a batch
  ## like this claims a window that nothing drained was nevertheless whole,
  ## and honest completeness exists to keep exactly that out of the store.
  ##
  ## THE ROWS CARRY NO ``lease_id``. Nothing admitted these executions;
  ## synthesising an id would put a lease in the store that no decision
  ## ever granted, and every later join through it would be a join onto an
  ## invention.
  ##
  ## A RECORD WHOSE BYTES SPELL NO ``LeaseFinish`` NEVER GETS THIS FAR,
  ## AND THE DROP IS ADDED TO THE RUN'S OWN COUNT.
  ## ``decodeDeferredObservations`` discards it and reports how many in
  ## ``contradictory``, so every record below carries a finish that
  ## reconciles by construction. The count is applied BEFORE the ``runs``
  ## row is enqueued because that row is immutable once written and
  ## carries the window's `dropped_observations`: a loss discovered
  ## afterwards would have nowhere to go, and the verdict belongs at
  ## the run's granularity as well as in the daemon's counters.
  if not daemon.observationCaptureEnabled:
    return false
  if deferredObservationsRefusal(msg, contradictory).len > 0:
    return false
  daemon.observationsContradictory += uint64(contradictory)
  # THE OWNER'S ROW FIRST, if it is still owed; see `recordOwedOwner`.
  daemon.recordOwedOwner(ownerIdOf(context.peer))
  let runId = opaqueId("run-")
  let now = unixMillisNow()
  # Owed if the queue refuses it, and offered again ahead of each record
  # below (`runRowQueued`).
  daemon.queueRunRow(RunRow(
    runId: runId,
    hostId: daemon.observationHostId,
    tool: msg.tool,
    toolVersion: msg.toolVersion,
    invocationKind: msg.invocationKind,
    startedAtUnixMillis: now,
    finishedAtUnixMillis: some(now),
    exitStatus: none(int64),
    workspaceId: none(string),
    profile: none(string),
    gitCommit: none(string),
    gitBranch: none(string),
    captureCompleteness: msg.completeness,
    droppedObservations: int64(msg.droppedObservations) + int64(contradictory),
    # From peer credentials, like the rows' own `owner_uid` below.
    ownerUid: ownerIdOf(context.peer)
  ), ownerPrincipalOf(context.peer))
  var refused = 0'i64
  for record in msg.records:
    # THE RUN'S ROW AHEAD OF EVERY RECORD THAT NAMES IT. A record whose run
    # is still owed its row is not queued: the store would refuse it and
    # take its batch down with it.
    if not daemon.runRowQueued(runId):
      noteObservationsDropped()
      inc refused
      continue
    let startedAt = int64(record.startedAtUnixMillis)
    let finishedAt = int64(record.finishedAtUnixMillis)
    if not enqueueExecutionRow(ExecutionRow(
      executionId: opaqueId("exec-"),
      hostId: daemon.observationHostId,
      hardwareId:
      if daemon.observationHardwareId.len > 0:
          some(daemon.observationHardwareId)
        else:
          none(string),
      runId: runId,
      commandStatsId: record.commandStatsId,
      leaseId: none(int64),
      startedAtUnixMillis: startedAt,
      finishedAtUnixMillis: finishedAt,
      durationMillis: max(0'i64, finishedAt - startedAt),
      exitStatus: int64(record.finish.exitStatus),
      termination: observationTermination(record.finish),
      attempt: 1,
      retryOf: none(string),
      peakRssBytes: int64(record.peakRssBytes),
      cpuUserMillis: none(int64),
      cpuSysMillis: none(int64),
      maxProcesses: int64(record.processCount),
      majorPageFaults: int64(record.majorPageFaults),
      ioReadBytes: none(int64),
      ioWriteBytes: none(int64),
      # PER-ROW, not merely per-run. The verdict belongs at both
        # granularities, and a reader that filtered executions without
        # joining `runs` would otherwise see rows with nothing on them
        # saying the window they came from lost records.
      captureCompleteness: msg.completeness,
      droppedObservations: 0,
      # FROM PEER CREDENTIALS, exactly as on the admitted path. A
      # standalone client is no more entitled to name its own owner than
      # a leased one.
      ownerUid: ownerIdOf(context.peer)
    )):
      inc refused
  # THE FLUSH IS THE WHOLE RUN, SO IT ENDS HERE. Its ``runs`` row already
  # carries the client's verdict; what this daemon lost of it on the way to
  # the store -- rows the queue refused just now, rows a batch rolls back
  # later -- goes in the run's end record like any other run's. A run
  # whose row is still owed is over: it is forgotten, and its end record is
  # a no-op (`runEndInsertStatement`).
  daemon.forgetOwedRun(runId)
  discard enqueueRunEnd(daemon.observationHostId, runId, now, refused)
  # ROWS WRITTEN, not records offered. A count that included the ones the
  # decoder refused would say the flush landed whole when part of it did
  # not -- and ``msg.records`` IS the rows written, because
  # ``decodeDeferredObservations`` has already removed the others.
  # Subtracting ``contradictory`` here as well would take the loss off the
  # count twice.
  inc daemon.deferredExecutionsRecorded, uint64(msg.records.len)
  true

proc grantQueuedLease(daemon: var RunQuotaDaemon; id: uint64; delivered: bool) =
  var lease = daemon.leases[id]
  lease.grantedAtMillis = monoMillis()
  if lease.parentLeaseId != 0'u64 and lease.parentLeaseId in daemon.leases:
    daemon.leases[lease.parentLeaseId].nestedAtMillis = lease.grantedAtMillis
  # THE GRANTED WIDTH, for every grant. A host lease granted from free
  # capacity or into reclaimed slack has it set by its grant already; a
  # sub-lease, or any other grant, is granted at the width it holds now.
  # The execution row and the learned estimates read it, not the charge,
  # which a resizable lease's narrowing and widening move.
  if lease.grantCpuMilli == 0'u32:
    lease.grantCpuMilli = lease.resources.cpu.value
    lease.floorCpuMilli = lease.resources.cpu.value
  # THE MEMORY CAP, computed here because every grant passes here (a
  # request, an offer, a `GrantNext` promotion, a sub-lease) and fixed from
  # here on. Read BEFORE the transition charges this lease to the ledger, so
  # the memory held is what every OTHER lease holds at this moment, and
  # with it what other classes' reservations keep from this lease.
  if lease.parentLeaseId == 0'u64:
    lease.memoryCap = daemon.leaseMemoryCap(lease,
      daemon.memoryKeptFromLease(lease))
  daemon.transitionLeaseState(lease, leaseStateGranted)
  # THE REQUESTER AS THE CHILD, FOR THE NEXT DAEMON ONLY
  # (`RequesterRecordBit`): committed before the grant is answered, naming
  # the requesting client's own process (the connection's peer, or the pid
  # its `Hello` reported where the kernel names none and the client shares
  # this pid namespace) and its start stamp, read now while the client is
  # connected. In THIS run nothing changes: the lease stays granted, its
  # child unreported, and a closed connection releases it and frees the slot.
  # A daemon lost before `LeaseRunning` leaves the next one charging it while
  # the client lives; `LeaseRunning` moves the record to the real child.
  if lease.recordRequester and lease.fileSlot != 0:
    let requester =
      if lease.peer.kind == peerIdentityProcess: lease.peer.processId
      elif not lease.foreignPidNamespace: lease.supervisorProcessId
      else: 0'u64
    if requester != 0'u64:
      var record = daemon.leaseRecordOf(lease)
      record.childPid = requester
      record.childStartStamp = processStartStamp(requester)
      daemon.leaseFile.commitSlot(lease.fileSlot - 1, record)
      lease.fileSlotCommitted = true
  lease.delivered = delivered
  lease.grantSeq = daemon.totalGranted + 1'u64
  daemon.leases[id] = lease
  inc daemon.totalGranted
  # EVERY GRANT `totalGranted` COUNTS, sub-leases included, so that
  # `lease_wait_histogram.count == total_granted` and the mean admission
  # delay between two scrapes is Δtotal_wait_micros / Δtotal_granted.
  daemon.admission.noteGrantWait(elapsedMicrosSince(lease.queuedAtMicros))
  # A sub-lease's wait is a wait inside its parent's tree, not a wait of the
  # group on the host, so it stays out of the group's wait figures.
  if lease.parentLeaseId == 0'u64:
    daemon.capacity.noteGrant(lease.groupKey,
      elapsedSince(lease.queuedAtMillis), monoMillis())
    # THE CLASS'S OWN QUEUE TIME, as the daemon measured it.
    let figures = daemon.classFiguresFor(lease.className)
    if not figures.isNil:
      let waited = elapsedSince(lease.queuedAtMillis)
      inc figures.grants
      figures.waitTotalMillis += waited
      figures.waitMaxMillis = max(figures.waitMaxMillis, waited)
  if lease.parentLeaseId == 0'u64 and lease.groupKey.len > 0 and
      daemon.sessionGroups.hasKey(lease.groupKey):
    let waited = elapsedSince(lease.queuedAtMillis)
    inc daemon.sessionGroups[lease.groupKey].grantsTotal
    daemon.sessionGroups[lease.groupKey].waitsTotalMillis += waited
    if waited > daemon.sessionGroups[lease.groupKey].waitMaxMillis:
      daemon.sessionGroups[lease.groupKey].waitMaxMillis = waited

proc pendingRequest(daemon: RunQuotaDaemon; lease: LeaseRow;
                    now: int64): PendingRequest =
  ## What the admission order needs to know about one queued lease.
  let group = daemon.groupFor(lease.groupKey)
  PendingRequest(
    id: lease.id.value,
    owner: ownerKeyOf(lease.peer),
    groupPriority: group.priority,
    cacheDeadlinePresent: group.cacheDeadlinePresent,
    cacheDeadlineUnixMillis: group.cacheDeadlineUnixMillis,
    # Zero for a lease whose group has gone or never existed: such leases
      # then order among themselves by class and arrival, as one group would.
      # THE CATCH-ALL `interactive` group is unrelated sessions pooled by
      # default, not one build: each of its requests takes its place from its
      # own arrival, as if it were a group of its own. A group-wide place
      # would keep it at the front for as long as any of its sessions is
      # busy, which with many sessions is always (2026-12-10).
    groupArrival:
      if group.name == InteractiveSessionGroup: lease.queueOrder + 1'u64
      else: group.busySince,
    localRank: priorityRank(lease.priority),
    queueOrder: lease.queueOrder,
    waitedMillis: max(0'i64, now - lease.queuedAtMillis),
    groupKey: lease.groupKey,
    fairShareCpu: fairShareFigure(group.recentCpuNow(now), group.heldCpuMilli))

proc ownerLoads(daemon: RunQuotaDaemon;
                smallJobs = true): Table[string, OwnerLoad] =
  ## What each owner's granted leases hold now, for dominant-resource
  ## fairness between owners. Without `smallJobs`, the running leases that
  ## `admission.small-jobs-pass` granted are left out (`smallJobLoads`).
  for id, lease in daemon.leases.pairs:
    if lease.state.isResourceActive and lease.parentLeaseId == 0'u64 and
        (smallJobs or id notin daemon.smallJobsGranted):
      let owner = ownerKeyOf(lease.peer)
      var held = result.getOrDefault(owner, OwnerLoad())
      held.cpuMilli += uint64(lease.resources.cpu.value)
      held.memoryBytes += lease.resources.memory.value
      result[owner] = held

proc smallJobLoads(daemon: RunQuotaDaemon): Table[string, OwnerLoad] =
  ## What `ownerLoads(smallJobs = false)` leaves out.
  ##
  ## WHY IT IS LEFT OUT while a starved request waits, up to the point where
  ## the pass has its held request: small jobs pass a held request because
  ## they are not to cost it anything. Counted, a user's small jobs would put
  ## that user's large request behind another user's next one, which could
  ## then take the room it waits for. Behind the hold they count: what
  ## passes there is shared between users by what each really holds.
  for id in daemon.smallJobsGranted:
    if id notin daemon.leases:
      continue
    let lease = daemon.leases[id]
    if lease.state.isResourceActive and lease.parentLeaseId == 0'u64:
      let owner = ownerKeyOf(lease.peer)
      var held = result.getOrDefault(owner, OwnerLoad())
      held.cpuMilli += uint64(lease.resources.cpu.value)
      held.memoryBytes += lease.resources.memory.value
      result[owner] = held

proc watchedChildProcessId(lease: LeaseRow; reported: uint64): uint64 =
  ## The host process whose life the lost-lease reaper watches for a
  ## lease's child.
  ##
  ## Normally the child the client reported. A client in ANOTHER PID
  ## NAMESPACE (a container's client on the host daemon) reports a pid of
  ## its own namespace, which names an unrelated host process here -- a
  ## container's pid 40 is likely a host kernel thread that never exits, and
  ## would pin the reservation for the daemon's lifetime. Its child is
  ## watched through the connection's PEER instead, the process the kernel
  ## named: for a socket an incus proxy device forwards, the container's
  ## proxy, which lives exactly as long as the device and so as long as the
  ## container its child cannot outlive; for a socket mounted into the
  ## namespace, the supervising client itself, so its loss releases the
  ## lease as one that never reported a child does. 0 (nothing to watch)
  ## when the reported pid is 0 or the transport named no peer process.
  if reported == 0'u64 or not lease.foreignPidNamespace:
    return reported
  if lease.peer.kind == peerIdentityProcess: lease.peer.processId
  else: 0'u64

proc lostChildVerdict(lease: LeaseRow): ChildVerdict =
  ## Is anything the lost lease launched still consuming its reservation?
  ##
  ## The child is named by the PAIR the daemon recorded at ``LeaseRunning``
  ## -- pid and start stamp -- so a pid that a later process inherited reads
  ## as ``cvPidReused`` rather than as the child still running. Every
  ## unsettled answer is ``cvAlive``; see ``runquota_daemon/child_identity``
  ## for why that is the only safe direction.
  ##
  ## A zero pid means the lease never reached ``LeaseRunning``, so no child
  ## was ever reported and there is nothing to outlive the supervisor.
  ##
  ## A child that is gone may have left processes running. Where the client
  ## registered a witness for the tree, the lease is held until that is empty;
  ## without one the child is all the daemon can ask about.
  lostChildVerdict(lease.childProcessId, lease.childStartStamp, lease.witness)

proc waitingFor(lease: LeaseRow): string =
  ## What a lost lease waits for; "" for a lease whose client is there.
  if lease.state != leaseStateSupervisorLost: ""
  else:
    case lease.lostChildVerdict
    of cvAlive: "child"
    of cvWitnessPopulated: "witness"
    of cvWitnessUnreadable: "unreadable_witness"
    of cvNoChild, cvExited, cvPidReused: "nothing"

proc witnessJson(lease: LeaseRow): string =
  ## What a lost lease waits for, and the witness that can say so.
  "{\"path\":" & jsonEscape(lease.witness.path) &
    ",\"problem\":" & jsonEscape(lease.witnessProblem) &
    ",\"waiting_for\":" & jsonEscape(lease.waitingFor) & "}"

proc registerLeaseWitness(daemon: RunQuotaDaemon; lease: var LeaseRow;
                          path: string) =
  ## Take the witness a client named with its child, if it can be one.
  ##
  ## NOT FOR A SUB-LEASE: it charges nothing to the host, so holding it
  ## longer would protect nothing. NOT FOR A CLIENT IN ANOTHER PID NAMESPACE: the
  ## process watched for it is its peer, which is in no tree of the lease.
  if path.len == 0 or lease.parentLeaseId != 0'u64 or
      lease.foreignPidNamespace:
    return
  if lease.peer.kind != peerIdentityProcess:
    lease.witnessProblem = "the transport does not name the client's process"
    return
  var others: seq[OtherWitness] = @[]
  for id, other in daemon.leases.pairs:
    if id != lease.id.value and other.witness.path.len > 0 and
        other.state.isResourceActive:
      others.add(OtherWitness(path: other.witness.path,
        sameOwner: ownerIdOf(other.peer) == ownerIdOf(lease.peer)))
  lease.witness = registerWitness(path, lease.childProcessId,
    lease.childStartStamp, lease.peer.processId, lease.peer.userId, others,
    lease.witnessProblem)

proc reapLostLeases(daemon: var RunQuotaDaemon): int =
  ## Release every ``supervisor_lost`` lease whose child is gone and whose
  ## witness, where it has one, holds nothing any more.
  ##
  ## This is the END that the supervisor-lost state never had. Without it a
  ## client killed mid-execution -- a Ctrl-C, an OOM kill, an agent that
  ## terminated its own child process -- leaves its reservation held for the
  ## daemon's whole lifetime. Enough of those and the host silently stops
  ## admitting work: a request that no longer fits is QUEUED, not denied, so
  ## every subsequent client waits forever against a machine that reports
  ## itself healthy and idle.
  ##
  ## Called from ``tryPromoteQueued``, the one place every admission decision
  ## is made, rather than from a timer: capacity only matters when something
  ## wants it, and every path that wants it -- ``RequestLease``,
  ## ``OfferCandidates``, a waiting client's ``GrantNext`` poll, a release, a
  ## finish, a session loss -- goes through there. It USED to be called from
  ## the ``RequestLease`` handler alone, which is the one path a waiting
  ## client never takes: ``requestLeaseWaiting`` and reprobuild offer
  ## candidates and then poll ``GrantNext``. A host whose only clients wait
  ## therefore never reaped at all, and a single killed build pinned its
  ## reservation until the daemon restarted.
  ##
  ## The cost is one liveness probe per lost lease per decision, and one
  ## small read more for a witness once the child is gone; a host
  ## whose clients exit cleanly has no lost leases to probe.
  var dead: seq[uint64] = @[]
  for lease in daemon.leases.values:
    if lease.state == leaseStateSupervisorLost and
        lease.lostChildVerdict.childGone:
      dead.add(lease.id.value)
  for id in dead:
    daemon.removeLeaseFromTable(id)
  daemon.lostLeasesReaped += uint64(dead.len)
  dead.len

proc judgeLostLeaseRelease(daemon: RunQuotaDaemon; peer: PeerIdentity;
                           id: uint64; force: bool): LostLeaseReleaseMessage =
  ## What `releaseLostLease` answers; changes nothing.
  if not peer.peerIsHostAdministrator(daemonOwnerId()):
    return LostLeaseReleaseMessage(outcome: lostLeaseNotPermitted,
      detail: "only root or the account runquotad runs as may release a " &
        "lost lease")
  if not daemon.leases.hasKey(id):
    return LostLeaseReleaseMessage(outcome: lostLeaseUnknown,
      detail: "there is no lease " & $id)
  let lease = daemon.leases[id]
  if lease.state != leaseStateSupervisorLost:
    return LostLeaseReleaseMessage(outcome: lostLeaseStillHeld,
      detail: "lease " & $id & " is " & lease.state.stateName &
        ", not supervisor_lost; its client ends it")
  let verdict = lease.lostChildVerdict
  if verdict == cvAlive and lease.childStartStamp != 0'u64:
    return LostLeaseReleaseMessage(outcome: lostLeaseChildRuns,
      detail: "the child of lease " & $id & " still runs, as process " &
        $lease.childProcessId & "; end it, and the lease goes with it")
  let cgroup =
    if lease.witness.path.len > 0:
      ", cgroup " & lineQuoted(lease.witness.path)
    else: ""
  if not force and not verdict.childGone:
    return LostLeaseReleaseMessage(outcome: lostLeaseNeedsForce,
      detail: "lease " & $id & " waits for " & lineQuoted(lease.waitingFor) &
        cgroup & ", so its work may still run; end that, or repeat with " &
        "--force: what still runs is then no longer accounted for")
  LostLeaseReleaseMessage(outcome: lostLeaseReleased,
    detail: "lease " & $id & " (" & lineQuoted(lease.label) & ", user " &
      $lease.peer.userId & ") released; it waited for " &
      lineQuoted(lease.waitingFor) & cgroup)

proc releaseLostLease(daemon: var RunQuotaDaemon; peer: PeerIdentity;
                      id: uint64; force: bool): LostLeaseReleaseMessage =
  ## A host administrator ends a lost lease. Its cgroup can hold a process
  ## that will never end, or be unreadable to this daemon; no time limit ends
  ## such a lease, because its work may still be running, and the daemon
  ## cannot tell. A person can, and says so with `force`: without it only a
  ## lease that waits for nothing goes.
  ##
  ## NOT WHILE ITS CHILD RUNS, `force` or not: the lease names that process,
  ## and ending it is the way out. A child whose start stamp was never read
  ## needs `force` instead, since its pid may name another process by now.
  ##
  ## EVERY RELEASE IS LOGGED, and every refusal that is not one of many
  ## (`log_budget`). Any user can be refused for who they are, so those
  ## refusals are counted apart from an administrator's.
  result = daemon.judgeLostLeaseRelease(peer, id, force)
  if result.outcome == lostLeaseReleased:
    daemon.removeLeaseFromTable(id)
  var heldBefore = 0'i64
  if result.outcome != lostLeaseReleased and
      not daemon.refusedReleaseLines.admitRefusal(
        result.outcome != lostLeaseNotPermitted, monoMillis(), heldBefore):
    return
  try:
    if heldBefore > 0:
      echo "runquotad: " & $heldBefore & " more refused releases of a lease " &
        "were asked for before this one" &
        (if result.outcome == lostLeaseNotPermitted:
          ", by users who may not release one" else: "")
    echo "runquotad: release of lease " & $id &
      (if force: " with --force" else: "") & " asked for by user " &
      $peer.userId & " (process " & $peer.processId & "): " & result.detail
  except CatchableError:
    discard

proc parentHolds(parent: LeaseRow): bool =
  ## Whether a lease may grant sub-leases now: it holds its reservation and
  ## its supervisor is still there. A `supervisor_lost` lease still holds
  ## capacity, but nothing supervises the tree any more, so it grants no new
  ## sub-lease: a parent that is not running cannot have children asking.
  ##
  ## EXCEPT A RECHARGED ONE. A lease reloaded from the previous run's lease
  ## file is `supervisor_lost` only because its supervisor's DAEMON died: the
  ## supervisor and its tree still run, and the charge is that tree's
  ## reservation. A nested client of it that was refused would take a host
  ## lease and queue behind its own parent's charge for ever, so it is
  ## granted from the recharged lease instead, within what it charges.
  parent.state in {leaseStateGranted, leaseStateStarting, leaseStateRunning} or
    (parent.recharged and parent.state == leaseStateSupervisorLost)

proc resolveSubLeaseParent(daemon: RunQuotaDaemon;
                           msg: RequestSubLeaseMessage): uint64 =
  ## The id, in THIS run, of the lease a `RequestSubLease` names, or 0 when
  ## it names none here. A reference of this run names its own id; one of an
  ## earlier run names the lease this run recharged with that ORIGIN
  ## (`originRunId` / `originLeaseId`), which its record kept across every
  ## restart since, at any depth of the tree.
  if not msg.sendParentRunId or msg.parentRunId == 0'u64:
    return 0'u64
  if msg.parentRunId == daemon.runId:
    return msg.parentLeaseId.value
  for id, lease in daemon.leases.pairs:
    if lease.recharged and lease.originRunId == msg.parentRunId and
        lease.originLeaseId == msg.parentLeaseId.value:
      return id
  0'u64

proc subLeaseFreeMemory(parent: LeaseRow): uint64 =
  ## The parent's memory not held by its granted sub-leases.
  if parent.resources.memory.value >= parent.subHeldMemoryBytes:
    parent.resources.memory.value - parent.subHeldMemoryBytes
  else: 0'u64

proc subLeaseFit(parent: LeaseRow; minimum, preferred: uint32;
                 memory: uint64): uint32 =
  ## The widest CPU in `minimum .. preferred` that the parent's CPU not held
  ## by its other sub-leases allows, with `memory` within the memory they do
  ## not hold; 0 when not even the minimum fits now.
  let freeCpu =
    if parent.resources.cpu.value >= parent.subHeldCpuMilli:
      parent.resources.cpu.value - parent.subHeldCpuMilli
    else: 0'u32
  if memory > parent.subLeaseFreeMemory() or minimum > freeCpu:
    return 0'u32
  min(preferred, freeCpu)

proc subLeaseRefusal(daemon: RunQuotaDaemon; peer: PeerIdentity;
                     msg: RequestSubLeaseMessage;
                     code: var DiagnosticCode;
                     reason: var RejectionReason): string =
  ## Why this sub-lease can never be granted, or "" when it can wait.
  ##
  ## TWO CODES, AND THE CLIENT ACTS ON THE DIFFERENCE. `invalid argument`
  ## says the PARENT is unusable -- unknown, ended, or another owner's -- and
  ## the client then falls back to a host lease: the variable that named it
  ## is stale or foreign, and there is no parent to wait behind.
  ## `denied` says the REQUEST is larger than the parent can ever hold, which
  ## a host lease would not fix.
  ##
  ## `reason` is how `status` counts the refusal (`admission_counters`): a
  ## malformed range, or a parent that is unknown or no longer holding, is an
  ## `invalid` argument; another owner's parent is `refused` (the lease id is
  ## a capability only for its owner); a request larger than the parent is
  ## `budget`.
  code = diagInvalidArgument
  reason = rejectInvalid
  if msg.cpuMinMilli == 0'u32 or msg.cpuPreferredMilli < msg.cpuMinMilli:
    return "sub-lease CPU range must have 0 < minimum <= preferred " &
      "(requested " & $msg.cpuMinMilli & "m.." & $msg.cpuPreferredMilli & "m)"
  # THE PARENT MUST BE A LEASE OF THIS RUN. Lease ids restart with every
  # daemon run, so a reference that outlived a restart names, by its id
  # alone, whatever lease of this run has the same number -- possibly the
  # same owner's, which the owner check below would let through
  # (§ Running Leases Across A Daemon Restart).
  if not msg.sendParentRunId or msg.parentRunId == 0'u64:
    return "parent lease " & $msg.parentLeaseId.value & " names no daemon " &
      "run (its launcher predates run identifiers), so it may be a lease " &
      "of another daemon run; this daemon's run is " & runIdText(daemon.runId)
  let parentId = daemon.resolveSubLeaseParent(msg)
  if msg.parentRunId != daemon.runId and parentId == 0'u64:
    return "parent lease " & $msg.parentLeaseId.value & " was granted by " &
      "another daemon run (" & runIdText(msg.parentRunId) & "; this " &
      "daemon's run is " & runIdText(daemon.runId) & ") and is not " &
      "recharged here"
  if not daemon.leases.hasKey(parentId):
    return "parent lease " & $msg.parentLeaseId.value & " is unknown"
  let parent = daemon.leases[parentId]
  if ownerKeyOf(parent.peer) != ownerKeyOf(peer):
    # The lease id is a capability only for the uid that holds the parent:
    # another user could otherwise run inside a reservation that is not
    # theirs simply by guessing a small integer.
    reason = rejectRefused
    return "parent lease " & $msg.parentLeaseId.value &
      " belongs to another owner"
  if not parent.parentHolds():
    return "parent lease " & $msg.parentLeaseId.value & " is not running (" &
      parent.state.stateName & ")"
  code = diagDenied
  reason = rejectBudget
  if msg.cpuMinMilli > parent.resources.cpu.value:
    return "sub-lease exceeds its parent's CPU: lease " &
      $msg.parentLeaseId.value & " (requested at least " &
      $msg.cpuMinMilli & "m, parent " & milliCpuText(parent.resources.cpu) & ")"
  # MEMORY MARKED CLAMPABLE IS NEVER DENIED: it is lowered to what the
  # parent has free when it is granted (`promoteQueuedSubLeases`).
  # Skipping the denial is sound ONLY because that grant-time clamp exists:
  # without it a request larger than its parent would be queued here and
  # then never fit (`subLeaseFit`) until its parent ended. Change the two
  # together.
  # A SIZED request is never denied for memory either: it is limited to the
  # parent's whole memory at the grant (`sizedMemory`).
  if not msg.memoryClampable and not msg.memorySized and
      msg.memoryBytes > parent.resources.memory.value:
    return "sub-lease exceeds its parent's memory: lease " &
      $msg.parentLeaseId.value & " (requested " & humanBytes(msg.memoryBytes) &
      ", parent " & humanBytes(parent.resources.memory.value) & ")"
  ""

proc sizedMemory(parent, lease: LeaseRow): uint64 =
  ## What a sized sub-lease holds of `parent`: its figure, or all of the
  ## parent's memory when that is less, and nothing when the parent's memory
  ## is only a default nobody chose.
  if parent.memoryIsFigure: min(lease.subSizedBytes,
      parent.resources.memory.value)
  else: 0'u64

proc subLeaseMemoryNow(parent, lease: LeaseRow): uint64 =
  ## The memory a queued sub-lease needs of `parent` if it is granted now.
  ##
  ## CLAMPABLE MEMORY is lowered to what the parent has free NOW, 0
  ## included, so it always fits and the request waits only for CPU: memory
  ## caps are advisory, and a parent's declaration (a plain `run`'s 128 MiB
  ## nobody chose) must not serialise its children. A request still waiting
  ## for CPU is clamped again, against what is free when it is granted.
  ## `subLeaseRefusal` relies on this clamp: it does not deny clampable
  ## memory larger than the parent, so removing or narrowing the clamp here
  ## leaves such requests queued until their parent ends. Change the two
  ## together. The same holds for `sizedMemory`.
  if lease.subMemorySized: parent.sizedMemory(lease)
  elif lease.subMemoryClampable:
    min(lease.resources.memory.value, parent.subLeaseFreeMemory())
  else: lease.resources.memory.value

proc sizedNote(parent, lease: LeaseRow): string =
  ## Why a sized sub-lease runs beside no other that holds memory, "" when
  ## its figure fits its parent.
  if lease.subMemorySized and parent.memoryIsFigure and
      lease.subSizedBytes > parent.resources.memory.value:
    lease.label & " is expected to need " & humanBytes(lease.subSizedBytes) &
      ", more than the " & humanBytes(parent.resources.memory.value) &
      " of parent lease " & $parent.id.value & ": it takes all of it, so it " &
      "runs beside no other action that holds memory. Start the parent " &
      "with more memory to avoid this"
  else: ""

type SubLeaseQueueState = object
  ## What the requests of one parent already looked at leave to later ones.
  blocked: bool
    ## The first waiting request waits for CPU, so nothing passes it.
  waitsForMemory: bool
    ## It waits for memory alone: a request that holds none may pass.
  keptCpuMilli: uint32
    ## Its minimum width, which a passing request must leave free.

proc promoteQueuedSubLeases(daemon: var RunQuotaDaemon): seq[uint64] =
  ## Grant what fits of the queued sub-leases, against their parents only.
  ##
  ## IN ARRIVAL ORDER PER PARENT, so a wide request is not starved by a
  ## stream of narrow ones. Parents are independent of each other and of the
  ## host queue.
  ##
  ## ONE EXCEPTION. While the first waiting request of a parent has its
  ## minimum CPU free and waits only for MEMORY, a later one may pass it if
  ## it holds no memory (a clampable one then gets 0 bytes) and leaves that
  ## minimum CPU free. It takes nothing the first one waits for, so the
  ## first is granted as soon as the memory is back, however many pass. Only
  ## the FIRST one's minimum is kept: the next has the same protection once
  ## it is first. A request that would hold memory never passes, and nothing
  ## passes a first request that also waits for CPU.
  ##
  ## A queued sub-lease whose parent has stopped holding its reservation is
  ## DENIED, delivered on its session's next `GrantNext`: what it waits for
  ## can no longer happen.
  var queued: seq[(uint64, uint64)] = @[]
  for id, lease in daemon.leases.pairs:
    if lease.state == leaseStateQueued and lease.parentLeaseId != 0'u64:
      queued.add((lease.queueOrder, id))
  if queued.len == 0:
    return
  queued.sort()
  var queues = initTable[uint64, SubLeaseQueueState]()
  for (_, id) in queued:
    var lease = daemon.leases[id]
    let parentId = lease.parentLeaseId
    if not daemon.leases.hasKey(parentId) or
        not daemon.leases[parentId].parentHolds():
      let why =
        if daemon.leases.hasKey(parentId):
          "parent lease " & $parentId & " is not running (" &
            daemon.leases[parentId].state.stateName & ")"
        else: "parent lease " & $parentId & " was released"
      daemon.pendingDenials.mgetOrPut(lease.sessionId.value, @[]).add(
        lease.leaseDecision(leaseDecisionDenied, diagnostic(
          diagInvalidArgument, why,
          "a queued sub-lease is denied when its parent ends")))
      # Queued, then dropped from the queue: what it waited for cannot
      # happen any more.
      daemon.admission.noteRejected(rejectWaitLimit)
      daemon.removeLeaseFromTable(id)
      continue
    let parent = daemon.leases[parentId]
    let note = parent.sizedNote(lease)
    if note != lease.subLargerThanParent:
      lease.subLargerThanParent = note
      daemon.leases[id] = lease
    var state = queues.getOrDefault(parentId)
    if state.blocked:
      continue
    var memory = parent.subLeaseMemoryNow(lease)
    var preferred = lease.resources.cpu.value
    let minimum = lease.subCpuMinMilli
    if state.waitsForMemory:
      if lease.subMemoryClampable:
        memory = 0'u64
      let free = parent.subLeaseFit(1'u32, high(uint32), 0'u64)
      let spare = if free > state.keptCpuMilli: free - state.keptCpuMilli
                  else: 0'u32
      if memory > 0'u64 or minimum > spare:
        continue
      preferred = min(preferred, spare)
    let width = parent.subLeaseFit(minimum, preferred, memory)
    if width == 0'u32:
      # `memory` is above what is free, or the minimum width is. Only the
      # first waiting request reaches this: a later one was sent on above.
      let cpuFits = parent.subLeaseFit(minimum, preferred, 0'u64) > 0'u32
      state.waitsForMemory = cpuFits
      state.blocked = not cpuFits
      state.keptCpuMilli = minimum
      queues[parentId] = state
      let what =
        if cpuFits: "the parent's other sub-leases hold the memory this one needs"
        else: "the parent's other sub-leases hold what this one needs"
      lease.queueDiagnostic = diagnostic(diagDenied,
        "waiting for the parent lease's capacity",
        what)
      daemon.leases[id] = lease
      continue
    lease.resources.cpu = milliCpu(width)
    lease.resources.memory = bytes(memory)
    if lease.subMemorySized:
      # It is a parent with a real figure only if it holds one itself.
      lease.memoryIsFigure = memory > 0'u64
    daemon.leases[id] = lease
    daemon.grantQueuedLease(id, false)
    result.add(id)

proc refreshCpuPressure(daemon: var RunQuotaDaemon; now: int64) =
  ## Read the CPU pressure signal into the gate, at most every
  ## `CpuPressureReadIntervalMillis`. Called only where a pass would use
  ## it: a reclaim-eligible request that does not fit, a lease to widen, a
  ## request that fits at or above the pressure floor, and a ranged grant
  ## (whose width the gate decides). A pass granting fixed widths below the
  ## floor reads nothing.
  if daemon.cpuPressure.due(now):
    daemon.cpuPressure.observe(readCpuPressure(daemon.config.cpuPressureFile),
      daemon.config.pressureHighPct, daemon.config.pressureLowPct, now)

proc refreshIoPressure(daemon: var RunQuotaDaemon; now: int64) =
  ## Read the I/O pressure signal into its gate, at most every
  ## `CpuPressureReadIntervalMillis` (500 ms), and only where a pass has an
  ## io-heavy or exclusive-io request to judge, or holds a request with
  ## `admission.small-jobs-pass` on. With the `io-pressure`
  ## measurement off nothing is read, and the gate (never read) holds
  ## nothing.
  if daemon.config.ioPressureOn and daemon.ioPressure.due(now):
    daemon.ioPressure.observe(daemon.ioPressureReader.read(),
      daemon.config.ioPressureHighPct, daemon.config.ioPressureLowPct, now)

proc refreshMemoryPressure(daemon: var RunQuotaDaemon; now: int64) =
  ## Read the memory pressure signal into its gate, at most every
  ## `CpuPressureReadIntervalMillis` (500 ms): at start, and where a pass has
  ## a new top-level request to judge. With the `memory-pressure`
  ## measurement off nothing is read, and the gate (never read) holds
  ## nothing. A signal that cannot be read is logged ONCE: a host without
  ## memory PSI says so, and is not an error.
  if not daemon.config.memoryPressureOn or
      not daemon.memoryPressure.due(now):
    return
  let sample = readMemoryPressure(daemon.config.memoryPsiFile)
  daemon.memoryPressure.observe(sample, daemon.config.memoryPressureLimits(),
    now, int64(nowUnixMillis()))
  if not sample.available and not daemon.memoryPressure.unavailableLogged:
    daemon.memoryPressure.unavailableLogged = true
    try:
      stderr.writeLine("runquotad: memory pressure is unavailable (" &
        sample.detail & "); the memory-pressure gate holds nothing")
    except IOError:
      discard

proc hostLoadCeilingHolds(daemon: var RunQuotaDaemon; now: int64): bool =
  ## THE HOST-LOAD CEILING: whether a new host lease (or a widening) must
  ## wait because the host's one-minute load is above `admission.load-limit`
  ## x its online logical processors (`host_load`).
  ##
  ## It sits above every other admission rule: the CPU pressure gate's
  ## floor and timer exist so that outside work cannot shut leased work out
  ## and so that every held request is reached in turn, and both are right
  ## only up to a load the host can bear. Beyond the ceiling the host is
  ## past optimally loaded, another lease makes every lease on it slower,
  ## and none is granted until the load is back at or below the limit.
  ##
  ## Called only where a pass would grant a host lease or widen one, so a
  ## pass with nothing to grant reads nothing; the load is read at most every
  ## `LoadReadIntervalMillis`. With the limit off nothing is read, and an
  ## unreadable load holds nothing. No hysteresis: the one-minute load is
  ## already smoothed, so the comparison is made afresh on every reading.
  if daemon.config.loadLimit <= LoadLimitOff:
    return false
  if daemon.hostLoad.due(now):
    let processors = max(1, countProcessors())
    daemon.hostLoad.observe(daemon.hostLoadReader.read(processors),
      processors, now)
  daemon.hostLoad.exceeded(daemon.config.loadLimit)

proc noteLoadHeld(daemon: var RunQuotaDaemon; id: uint64) =
  ## The ceiling held this request in this pass: counted under
  ## `load_limit.held`, and named in its queue diagnostic.
  daemon.loadHeldIds.incl(id)
  daemon.hostLoad.appliedInPass = true

proc isHostLeaseHolding(lease: LeaseRow): bool =
  lease.parentLeaseId == 0'u64 and
    lease.state in {leaseStateGranted, leaseStateStarting, leaseStateRunning}

proc forecastOf(daemon: RunQuotaDaemon; lease: LeaseRow;
                now: int64): LeaseForecast =
  ## What `prediction` needs about a running host lease. Only a lease whose
  ## width is fixed and was granted from free capacity is read from its
  ## key's shape: a resizable lease's width moves under the shape, and a
  ## reclaimed one is already a bet on a prediction.
  result = LeaseForecast(chargeMilli: lease.resources.cpu.value,
    elapsedMillis: now - lease.grantedAtMillis)
  # A RECLAIMED LEASE STAYS AT ITS CHARGE, plan or not: it was granted on a
  # prediction already, and a second bet on its own plan would let the
  # slack it runs in be lent twice.
  if lease.reclaimed:
    return
  if lease.plan.len > 0:
    # A DECLARED PLAN replaces the learned shape for the rest of the run:
    # the holder knows its phases better than the history of its key does.
    result.plan = lease.plan
    # NO PHASE BELOW THE LEASE'S SUB-LEASES. They are carved from its
    # charge (`resizeCharge`) and the reclaim view counts host leases only,
    # so a phase declared narrower than what they hold -- or one that was
    # wide enough until a sub-lease was granted after the plan -- would
    # predict slack they are running on. Clamped here, at forecast time,
    # because what they hold changes after the plan is declared.
    if lease.subHeldCpuMilli > 0'u32:
      for phase in result.plan.mitems:
        phase.cpuMilli = max(phase.cpuMilli, lease.subHeldCpuMilli)
    result.planElapsedMillis = now - lease.planDeclaredAtMillis
    return
  if lease.reclaimed or lease.resizable or lease.commandStatsId.len == 0 or
      not daemon.sessions.hasKey(lease.sessionId.value):
    return
  let key = estimateTableKey(daemon.sessions[
      lease.sessionId.value].sessionScope(),
    lease.commandStatsId)
  if not daemon.cpuEstimates.hasKey(key):
    return
  let estimate = daemon.cpuEstimates[key]
  if not estimate.hasShape:
    return
  result.shapeKnown = true
  result.shape = estimate.shape()
  result.expectedDurationMillis =
    estimate.expectedDurationMillis(lease.grantCpuMilli)

type
  ReclaimView = object
    ## One pass's view of the CPU the running leases are predicted to leave
    ## free, built the first time a reclaim-eligible request does not fit.
    built: bool
    backgroundKnown: bool
    backgroundMilli: uint64
    machineDemand: Table[string, uint64]
    groupDemand: Table[string, uint64]

proc buildReclaimView(daemon: RunQuotaDaemon; now: int64): ReclaimView =
  result.built = true
  var ownNow = 0'u64
  for lease in daemon.leases.values:
    if not lease.isHostLeaseHolding():
      continue
    let forecast = daemon.forecastOf(lease, now)
    let demand = uint64(forecast.predictedDemandMilli(
      daemon.config.admissionHorizonMillis))
    ownNow += uint64(forecast.predictedDemandMilli(0'i64))
    var machine: MachineCapacity
    if daemon.machineFor(lease.resources.resolvedMachineId(), machine):
      result.machineDemand.mgetOrPut(machine.id, 0'u64) += demand
      result.groupDemand.mgetOrPut(daemon.cpuShareGroupFor(machine).id,
        0'u64) += demand
  # BACKGROUND DEMAND, from the ambient sampler's latest reading of the
  # host's busy CPU (in memory; the store is not read), or from the file
  # `--host-cpu-busy-file` names. A stale, absent or unreadable reading
  # leaves it unknown, and then nothing is reclaimed.
  var busyPct: float64
  var busyKnown = false
  if daemon.config.hostBusyFile.len > 0:
    let text =
      try: readFile(daemon.config.hostBusyFile)
      except IOError, OSError: ""
    busyKnown = parseHostBusyPct(text, busyPct)
  else:
    var foreignPct: float64
    var takenAt: int64
    if latestAmbientCpu(busyPct, foreignPct, takenAt):
      let freshFor = max(3'i64 *
        int64(daemon.config.ambientSampleIntervalMillis), 3_000'i64)
      busyKnown = unixMillisNow() - takenAt <= freshFor
  if busyKnown:
    let processors = uint64(max(1, countProcessors()))
    let hostBusy = uint64(max(0.0, busyPct) / 100.0 *
      float64(processors * 1000'u64))
    let budget = uint64(daemon.config.cpuSlots.value)
    let outside =
      if processors * 1000'u64 > budget: processors * 1000'u64 - budget
      else: 0'u64
    result.backgroundKnown = true
    result.backgroundMilli = backgroundDemandMilli(hostBusy, ownNow, outside)

proc reclaimFreeMilli(daemon: RunQuotaDaemon; view: ReclaimView;
                      resources: ResourceVector; className = ""): uint64 =
  ## The CPU predicted free for a lease on `resources`' machine: the
  ## smaller of the machine's and its shared CPU group's.
  var machine: MachineCapacity
  if not daemon.machineFor(resources.resolvedMachineId(), machine):
    return 0'u64
  let group = daemon.cpuShareGroupFor(machine)
  let free = min(predictedFreeMilli(uint64(machine.cpuSlots.value),
        view.machineDemand.getOrDefault(machine.id, 0'u64),
        view.backgroundMilli),
      predictedFreeMilli(uint64(group.cpuSlots.value),
        view.groupDemand.getOrDefault(group.id, 0'u64),
        view.backgroundMilli))
  # A prediction never reaches another class's protected reservation.
  var protectedCpu, protectedMemory: uint64
  if machine.id == DefaultMachineId:
    daemon.protectedFrom(className, protectedCpu, protectedMemory)
  if free > protectedCpu: free - protectedCpu else: 0'u64

proc noteReclaimed(daemon: RunQuotaDaemon; view: var ReclaimView;
                   resources: ResourceVector; width: uint32) =
  var machine: MachineCapacity
  if daemon.machineFor(resources.resolvedMachineId(), machine):
    view.machineDemand.mgetOrPut(machine.id, 0'u64) += uint64(width)
    view.groupDemand.mgetOrPut(daemon.cpuShareGroupFor(machine).id,
      0'u64) += uint64(width)

proc reclaimWidth(daemon: var RunQuotaDaemon; view: var ReclaimView;
                  lease: LeaseRow; now: int64): uint32 =
  ## The width a queued host lease whose minimum does NOT fit the ledger may
  ## be granted as a RECLAIMED grant (its minimum), or 0. Every dimension
  ## but CPU must fit the ledger exactly as for any grant: memory, IO slots
  ## and named pools are never admitted against a prediction.
  if not daemon.config.predictiveAdmission or not lease.acceptsReclaimed or
      lease.parentLeaseId != 0'u64 or lease.purpose == leasePurposeBenchmark:
    return 0'u32
  let minimum = lease.minimumResources()
  if not daemon.fitsNow(minimum, ownerKeyOf(lease.peer), judgeCpu = false,
      className = lease.className):
    daemon.lastReclaimDecision = "lease " & $lease.id.value &
      ": memory, IO slots or a pool do not fit"
    return 0'u32
  daemon.refreshCpuPressure(now)
  if not daemon.cpuPressure.allowsReclaim():
    daemon.lastReclaimDecision = "lease " & $lease.id.value &
      (if daemon.cpuPressure.lastSample.available:
        ": the CPU pressure gate is closed"
      else: ": no CPU pressure reading (" &
         daemon.cpuPressure.lastSample.detail & ")")
    return 0'u32
  if not view.built:
    view = daemon.buildReclaimView(now)
  if not view.backgroundKnown:
    daemon.lastReclaimDecision = "lease " & $lease.id.value &
      ": no fresh ambient reading, so background demand is unknown"
    return 0'u32
  let free = daemon.reclaimFreeMilli(view, minimum, lease.className)
  daemon.lastReclaimDecision = "lease " & $lease.id.value & ": minimum " &
    $minimum.cpu.value & "m, predicted free " & $free & "m (background " &
    $view.backgroundMilli & "m)"
  if not fitsPredictedFree(minimum.cpu.value, free):
    return 0'u32
  minimum.cpu.value

proc resizableHolds(lease: LeaseRow): bool =
  ## A host lease the daemon may widen or narrow now: declared resizable,
  ## and held by a supervisor that is still there to follow the target.
  lease.resizable and lease.parentLeaseId == 0'u64 and
    lease.state in {leaseStateGranted, leaseStateStarting, leaseStateRunning}

proc narrowFor(daemon: var RunQuotaDaemon; waiterId: uint64) =
  ## Lower the targets of widened resizable leases so the CPU the waiting
  ## request lacks comes back to the ledger as their tokens are returned.
  ##
  ## ONLY WIDTH ADDED BY WIDENING IS TAKEN BACK: a lease is never narrowed
  ## below its floor (the width it was granted, or less if its holder gave
  ## width back itself), nor below what its own sub-leases hold.
  ## The grant is what admission promised; widening lent the rest, from
  ## slots nothing was waiting for, and a waiter is what ends the loan.
  ##
  ## Narrowing that is already on its way (target below current) counts
  ## towards the deficit, so each pass asks only for what is still missing
  ## instead of narrowing further every time the waiter is passed over.
  let waiter = daemon.leases[waiterId]
  let minimum = waiter.minimumResources()
  if not daemon.fitsNow(minimum, ownerKeyOf(waiter.peer), judgeCpu = false,
      className = waiter.className):
    # Memory, IO or a pool is what it waits for: CPU would not help.
    return
  let machineId = minimum.resolvedMachineId()
  let free = daemon.freeCpuFor(minimum, waiter.className)
  if minimum.cpu.value <= free:
    return
  var deficit = minimum.cpu.value - free
  var narrowable: seq[(uint32, uint64)] = @[]
  for id, lease in daemon.leases.pairs:
    if not lease.resizableHolds() or
        lease.resources.resolvedMachineId() != machineId:
      continue
    if lease.cpuCurrentMilli > lease.cpuTargetMilli:
      let coming = lease.cpuCurrentMilli - lease.cpuTargetMilli
      deficit = (if deficit > coming: deficit - coming else: 0'u32)
    let floor = max(lease.floorCpuMilli, lease.subHeldCpuMilli)
    if lease.cpuTargetMilli > floor:
      narrowable.add((lease.cpuTargetMilli - floor, id))
  if deficit == 0'u32 or narrowable.len == 0:
    return
  # Furthest above its grant first: the lease that borrowed most gives back
  # first, in whole slots so the jobserver can follow.
  narrowable.sort(proc (a, b: (uint32, uint64)): int =
    if a[0] != b[0]: cmp(b[0], a[0]) else: cmp(a[1], b[1]))
  for (spare, id) in narrowable:
    if deficit == 0'u32:
      break
    let wanted = ((deficit + SlotMilli - 1'u32) div SlotMilli) * SlotMilli
    let take = min(spare, wanted)
    var lease = daemon.leases[id]
    lease.cpuTargetMilli -= take
    # It now sits below the width it grows towards: its place among growth
    # candidates is taken from now.
    lease.growOrder = daemon.nextQueueOrder
    inc daemon.nextQueueOrder
    daemon.leases[id] = lease
    daemon.setLeaseCharge(id, lease.resizeCharge())
    deficit = (if deficit > take: deficit - take else: 0'u32)

proc widenIntoFreeSlots(daemon: var RunQuotaDaemon; now: int64) =
  ## Hand slots no queued request could use to resizable leases below the
  ## width they grow towards, IN THE CONFIGURED ADMISSION ORDER: each such
  ## lease is a growth candidate, ordered (with the division between owners)
  ## exactly like a queued request, by when it last fell below its width.
  ## Called only when nothing waits for capacity, so a widening never takes
  ## a slot a queued request could have had.
  if daemon.hasActiveBenchmark() or daemon.earliestQueuedBenchmarkId() != 0'u64:
    # Benchmark isolation: no lease grows while one holds or waits for the
    # host.
    return
  var growth: seq[PendingRequest] = @[]
  for id, lease in daemon.leases.pairs:
    if lease.resizableHolds() and lease.cpuTargetMilli < lease.growWantedMilli:
      var entry = daemon.pendingRequest(lease, now)
      entry.queueOrder = lease.growOrder
      # A running lease that could be wider is not WAITING work: it never
      # counts as starved, whatever its age.
      entry.waitedMillis = 0
      growth.add(entry)
  if growth.len == 0:
    return
  # NO LEASE GROWS ABOVE THE HOST-LOAD CEILING: a widening adds threads to
  # a host already past its limit, exactly as a new grant would.
  if daemon.hostLoadCeilingHolds(now):
    daemon.hostLoad.appliedInPass = true
    return
  # "PRESSURE IS LOW": no lease grows while the CPU pressure gate is closed.
  daemon.refreshCpuPressure(now)
  if not daemon.cpuPressure.allowsWidening():
    return
  var plan = planAdmission(growth, daemon.ownerLoads(), AdmissionPolicy(
    order: daemon.config.admissionOrder,
    shareBetweenUsers: daemon.config.shareBetweenUsers,
    maxWaitMillis: daemon.config.admissionMaxWaitMillis,
    capacityCpuMilli: uint64(daemon.config.cpuSlots.value),
    capacityMemoryBytes: daemon.config.memoryBytes.value))
  var candidate: PendingRequest
  while plan.next(candidate):
    var lease = daemon.leases[candidate.id]
    let charged = lease.resources.cpu.value
    let free = daemon.freeCpuFor(lease.resources, lease.className)
    # The new target may reach the current charge plus whole free slots;
    # up to the charge it costs nothing (a narrowing not yet completed).
    let whole = free - free mod SlotMilli
    let reach =
      if high(uint32) - charged < whole: high(uint32) else: charged + whole
    let target = min(lease.growWantedMilli, reach)
    if target <= lease.cpuTargetMilli:
      continue
    lease.cpuTargetMilli = target
    daemon.leases[candidate.id] = lease
    daemon.setLeaseCharge(candidate.id, lease.resizeCharge())
    let added = daemon.leases[candidate.id].resources.cpu.value - charged
    plan.noteGranted(candidate.owner, uint64(added), 0'u64, candidate.groupKey)

proc enforceBenchmarkBounds(daemon: var RunQuotaDaemon) =
  ## A benchmark lease may stop everyone else's admission only for a bounded
  ## time, because the daemon is host-wide and one user's benchmark (or a
  ## crashed benchmark supervisor whose child still runs) must not halt the
  ## host indefinitely.
  ## * A QUEUED benchmark older than `benchmarkMaxQueueWaitMillis` is
  ##   denied; its session is told on its next `GrantNext`, and the queue
  ##   behind it is freed.
  ## * A GRANTED benchmark older than `benchmarkMaxHoldMillis` stops gating:
  ##   it keeps its resources (the daemon never kills a client's process), but
  ##   new grants only need to fit beside it.
  if daemon.activeBenchmarkCount == 0'u32 and
      daemon.earliestQueuedBenchmarkId() == 0'u64:
    return
  let now = monoMillis()
  var expiredQueued: seq[uint64] = @[]
  var expiredHeld: seq[uint64] = @[]
  for id, lease in daemon.leases.pairs:
    if lease.purpose != leasePurposeBenchmark or lease.parentLeaseId != 0'u64:
      continue
    if lease.state == leaseStateQueued:
      if now - lease.queuedAtMillis > daemon.config.benchmarkMaxQueueWaitMillis:
        expiredQueued.add(id)
    elif lease.state.isResourceActive and not lease.benchmarkGateReleased and
        now - lease.grantedAtMillis > daemon.config.benchmarkMaxHoldMillis:
      expiredHeld.add(id)
  for id in expiredQueued:
    let lease = daemon.leases[id]
    daemon.pendingDenials.mgetOrPut(lease.sessionId.value, @[]).add(
      lease.leaseDecision(leaseDecisionDenied, diagnostic(diagDenied,
        "benchmark lease waited too long for the host to drain",
        "a queued benchmark may stop other grants for at most " &
        $(daemon.config.benchmarkMaxQueueWaitMillis div 1000) &
        " s ([benchmark] max-queue-wait); " & daemon.refusedByText())))
    daemon.admission.noteRejected(rejectWaitLimit)
    daemon.removeLeaseFromTable(id)
  for id in expiredHeld:
    var lease = daemon.leases[id]
    lease.benchmarkGateReleased = true
    daemon.leases[id] = lease
    if daemon.activeBenchmarkCount > 0'u32:
      dec daemon.activeBenchmarkCount

proc denyQueuedThatCannotFit(daemon: var RunQuotaDaemon;
                             deniedBecause: string;
                             onlyHostMemory = false) =
  ## Deny every queued host lease that can NEVER fit what is in force now
  ## (`possible`): delivered on its session's next `GrantNext`, with the
  ## reason a fresh request of its size gets. Used after a budget change
  ## (`rebudgetQueuedLeases`) and when a sample shows the host's total
  ## memory shrank (`tryPromoteQueued`), which passes `onlyHostMemory`: then
  ## only a lease that host memory is what refuses is denied there, and any
  ## other cause is left to the path that owns it.
  var doomed: seq[uint64] = @[]
  for id, lease in daemon.leases.pairs:
    # A queued sub-lease waits on its parent, which no budget change touches.
    if lease.state == leaseStateQueued and lease.parentLeaseId == 0'u64:
      var reason = ""
      if not daemon.possible(lease.minimumResources(),
          ownerKeyOf(lease.peer), reason, lease.className) and
          (not onlyHostMemory or
           reason.startsWith("lease request exceeds host memory")):
        doomed.add(id)
  for id in doomed:
    let lease = daemon.leases[id]
    var reason = ""
    discard daemon.possible(lease.minimumResources(), ownerKeyOf(lease.peer),
      reason, lease.className)
    # THE CAUSE AND THE DAEMON, both: they answer different questions --
    # WHY NOW (the budget changed under a lease that was already waiting)
    # and WHO (which daemon holds that budget) -- so the identity is
    # appended to `deniedBecause` rather than replacing it.
    daemon.pendingDenials.mgetOrPut(lease.sessionId.value, @[]).add(
      lease.leaseDecision(leaseDecisionDenied, diagnostic(diagDenied, reason,
        deniedBecause & "; " & daemon.refusedByText())))
    # Refused after queueing, but for the reason a fresh request of its size
    # would be: it can never fit the budget now in force. Counted as
    # `budget`, one of the four reasons that add up to `total_rejected`.
    daemon.admission.noteRejected(rejectBudget)
    daemon.removeLeaseFromTable(id)


proc computeSetAside(daemon: var RunQuotaDaemon;
                     pending: openArray[PendingRequest];
                     policy: AdmissionPolicy; now: int64) =
  ## THE SET-ASIDE, BEFORE THE GRANTS OF A PASS. Every queued memory-heavy
  ## request that is starved (`admission.max-wait`), that the ledger would
  ## grant now, and whose shortfall RunQuota itself can cure has its request
  ## plus the floor set aside from the pass's sample. Curable: request +
  ## floor <= the sample's available memory + the memory granted RunQuota
  ## leases hold, which they will give back. A shortfall of memory used
  ## outside RunQuota sets nothing aside: holding RunQuota's lighter work
  ## cannot free it, and would stall every light request on the host.
  ##
  ## Decided for the whole pass before any grant, so a starved request late
  ## in the order (another owner's lighter jobs first, by fair share) is
  ## protected from the grants ahead of it too. The sample is read only when
  ## there is such a request, and is the one the pass then reuses.
  ##
  ## THE BOUNDS (the spec's revision after four reviews):
  ##
  ## * A RUNNING TOTAL, in admission order: a request is set aside only
  ##   while the requests set aside so far, its own included, plus ONE
  ##   floor for all of them, is at most the sample's available memory plus
  ##   its curing memory. Two requests that one released lease could cure
  ##   would otherwise both be set aside, block each other, and block all
  ##   light work.
  ## * CURING MEMORY is what leases give back when they end (`givesBack`:
  ##   a young lease its reservation, an older one what it uses) that were
  ##   already granted when the request became starved (`starvedGrantSeq`), are still held, and
  ##   have not yet cured for a full `admission.max-wait`
  ##   (`curedSinceMillis`). A lease granted after the request starved was
  ##   admitted because nothing was set aside, and would make an
  ##   outside-memory shortfall look curable.
  ## * THE BOUND IS PER CURING LEASE. A lease cures for at most one
  ##   max-wait from the first pass that counts it, however many requests
  ##   wait on it, so a stream of heavy arrivals cannot chain set-asides and
  ##   hold light work behind it indefinitely (a curing lease may itself wait
  ##   for light work: `make` under a lease, whose jobs take top-level
  ##   leases).
  ## * THE LEVEL: a request is set aside only when releasing its curing
  ##   memory would bring rule 2's level below warning. A request held by the
  ##   level alone that no release could lower would hold light work for
  ##   nothing.
  ##
  ## Only a request the LEDGER GRANTS NOW is considered (`fitsNow`). One that
  ## could enter only by predictive reclaim sets nothing aside: reclaim
  ## admits CPU against a prediction, and its grant would be a bet on a
  ## curve, not on memory that a lease gives back.
  if not daemon.hostFitRuleApplies():
    return
  let maxWait = daemon.config.admissionMaxWaitMillis
  var candidates: seq[PendingRequest] = @[]
  for request in pending:
    if not request.isStarved(policy):
      continue
    var lease = daemon.leases[request.id]
    let memory = lease.resources.memory.value
    if memory < daemon.config.memoryPressureHeavyBytes.value:
      continue
    if not lease.starvedRecorded:
      # The moment it is first seen starved: every grant before this pass's
      # grants is one that was made before it starved.
      lease.starvedRecorded = true
      lease.starvedGrantSeq = daemon.totalGranted
      daemon.leases[request.id] = lease
    if not daemon.benchmarkGateAllows(lease):
      continue
    if not daemon.fitsNow(lease.minimumResources(), ownerKeyOf(lease.peer),
        className = lease.className):
      continue
    candidates.add(request)
  if candidates.len == 0:
    return
  let sample = daemon.passMemorySample()
  if not sample.ok:
    return
  # THE LEASES THAT CAN STILL CURE, in grant order, with prefix sums: a
  # request's curing memory is the sum of those granted by its
  # `starvedGrantSeq`, one binary search away.
  var curing: seq[tuple[seq: uint64; id: uint64; memory: uint64]] = @[]
  for id, other in daemon.leases.pairs:
    if other.state.isResourceActive and other.parentLeaseId == 0'u64 and
        other.grantSeq > 0'u64 and
        other.resources.resolvedMachineId() == DefaultMachineId and
        (other.curedSinceMillis == 0'i64 or
         now - other.curedSinceMillis < maxWait):
      curing.add((other.grantSeq, id, HeldLeaseMemory(leaseId: id,
        reservedBytes: other.resources.memory.value,
        childPid: other.childProcessId,
        old: now - other.grantedAtMillis >= UntouchedYoungMillis).givesBack(
          daemon.memoryProcRoot)))
  curing.sort(proc (x, y: tuple[seq: uint64; id: uint64; memory: uint64]): int =
    cmp(x.seq, y.seq))
  var prefix = newSeq[uint64](curing.len + 1)
  for i, entry in curing:
    prefix[i + 1] =
      if prefix[i] > high(uint64) - entry.memory: high(uint64)
      else: prefix[i] + entry.memory
  let floor = daemon.config.memoryFloorBytes
  let fitBase = sample.availableBytes -
    min(sample.availableBytes, daemon.lastUntouched.bytes)
  # Only starved requests here: in the order the pass will try them
  # (`smallJobLoads`).
  var plan = planAdmission(candidates, daemon.ownerLoads(smallJobs = false),
    policy.policyForSome(pending, candidates))
  var candidate: PendingRequest
  var shares = 0'u64
  while plan.next(candidate):
    let lease = daemon.leases[candidate.id]
    let memory = lease.resources.memory.value
    # How many of the curing leases were granted by the time it starved.
    var lo = 0
    var hi = curing.len
    while lo < hi:
      let mid = (lo + hi) div 2
      if curing[mid].seq <= lease.starvedGrantSeq: lo = mid + 1
      else: hi = mid
    let count = lo
    let cure = prefix[count]
    # LEVEL from the sample (how full the host is now); FIT from the sample
    # less the young leases' untouched memory, which is not free. A curing
    # lease that ends gives back `givesBack`: added to the sample BEFORE the
    # deduction, which may be larger than the sample and must not be cut to
    # it first. For the level it is an upper bound: the unused part of a
    # young lease leaves the deduction and never was missing in the sample.
    let capacity =
      if sample.availableBytes > high(uint64) - cure: high(uint64)
      else: sample.availableBytes + cure
    let fitCapacity =
      capacity - min(capacity, daemon.lastUntouched.bytes)
    let withShares =
      if shares > high(uint64) - memory: high(uint64) else: shares + memory
    let withFloor =
      if withShares > high(uint64) - floor: high(uint64) else: withShares + floor
    if withFloor > fitCapacity:
      continue
    var usedPct = 0.0
    if memoryLevel(sample.totalBytes, capacity - min(capacity, shares),
        daemon.config.memoryWarningPct, daemon.config.memoryCriticalPct,
        usedPct) != pressureLow:
      # Held by the level, and no release of its curing memory would bring
      # the level below warning once the requests already set aside in this
      # pass are counted: setting memory aside would hold light work for
      # nothing.
      continue
    let earlierShares = shares
    shares = withShares
    daemon.memoryPass.setAsideFor[candidate.id] = memory
    # SET ASIDE ON THE LEASES' STRENGTH when rule 1 or rule 2, counting the
    # requests already set aside, would not allow it without their memory:
    # it does not fit the sample after them (`withFloor`, the running total
    # included, above the sample's available memory), or the level with
    # their shares taken off is not low. Then the leases it waits on start
    # (or continue) their one max-wait of cure. A request that fits both
    # rules on its own is set aside without drawing on any lease.
    var unaidedPct = 0.0
    let needsCure = withFloor > fitBase or
      memoryLevel(sample.totalBytes,
        sample.availableBytes - min(sample.availableBytes, earlierShares),
        daemon.config.memoryWarningPct, daemon.config.memoryCriticalPct,
        unaidedPct) != pressureLow
    for i in 0 ..< (if needsCure: count else: 0):
      var curingLease = daemon.leases[curing[i].id]
      if curingLease.curedSinceMillis == 0'i64:
        curingLease.curedSinceMillis = max(1'i64, now)
        daemon.leases[curing[i].id] = curingLease
  if daemon.memoryPass.setAsideFor.len > 0:
    daemon.memoryPass.setAsideFloorBytes = floor
    daemon.memoryPass.setAsideBytes =
      if shares > high(uint64) - floor: high(uint64) else: shares + floor


proc hostChargedCpuMilli(daemon: RunQuotaDaemon): uint64 =
  ## What the ledger charges every resource-active host lease (granted,
  ## starting, running, or with its supervisor lost but still charged), in
  ## milli-CPU. Sub-leases are carved from their parent's charge and are
  ## not added again.
  for lease in daemon.leases.values:
    if lease.parentLeaseId == 0'u64 and lease.state.isResourceActive:
      result += uint64(lease.resources.cpu.value)

proc isIoHeavy(lease: LeaseRow): bool =
  ## Whether the I/O pressure gate judges this request: its effective
  ## class (declared, or learned) is io-heavy or exclusive-io.
  lease.effectiveIoClass in {ioHeavy, ioExclusive}

proc ioGateInForce(daemon: var RunQuotaDaemon; id: uint64; now: int64): bool =
  ## Whether the I/O pressure gate holds back this request, before the
  ## shared timer is looked at. Only an io-heavy or exclusive-io request is judged, on
  ## either path (fitting the ledger or admitted into the tail); every
  ## other request passes, so the CPUs held I/O work would have used go to
  ## the next request in order (backfill). No floor: a saturated disk is
  ## the reason to hold I/O-heavy work whoever saturated it. The signal is
  ## read here for such a request, and for `admission.small-jobs-pass`; an open gate or no signal
  ## (the `io-pressure` measurement off included) holds nothing.
  if not daemon.leases[id].isIoHeavy:
    return false
  daemon.refreshIoPressure(now)
  daemon.ioPressure.lastSample.available and daemon.ioPressure.closed

proc noteIoGateHeld(daemon: var RunQuotaDaemon; id: uint64) =
  ## The I/O gate held this request in this pass: named in its queue
  ## diagnostic and counted under `io_pressure.held`.
  daemon.ioGateHeldIds.incl(id)

proc memoryGateHolds(daemon: var RunQuotaDaemon; id: uint64;
                     now: int64): MemoryGateHold =
  ## Whether the memory-pressure gate holds back this NEW TOP-LEVEL request
  ## (the ordinary and the reserved pass ask, whatever its size; sub-leases
  ## of running leases never reach it). Asked only where the pass would
  ## otherwise go on towards a grant, before host memory is sampled, so a
  ## held request costs no memory sample. The signal is read only here (and
  ## at start); the measurement off, or no signal, holds nothing.
  if not daemon.config.memoryPressureOn:
    return mghNone
  daemon.refreshMemoryPressure(now)
  daemon.memoryPressure.holds(daemon.config.memoryPressureLimits(), now,
    oldest = id == daemon.memoryGateOldestId)

proc noteMemoryGateHeld(daemon: var RunQuotaDaemon; id: uint64;
                        hold: MemoryGateHold) =
  ## The memory-pressure gate held this request in this pass, and how: its
  ## queue diagnostic gives the matching wait line.
  daemon.memoryGateHeldIds[id] = hold

proc noteMemoryGateGrant(daemon: var RunQuotaDaemon; now: int64) =
  ## A new top-level request was granted: while the gate is closed that was
  ## the oldest request on the max hold, whose window starts again; in the
  ## opening window, the step's one grant is used.
  if daemon.config.memoryPressureOn:
    daemon.memoryPressure.noteGrant(daemon.config.memoryPressureLimits(),
      now)

proc gateClosedNow(daemon: RunQuotaDaemon): bool =
  ## The gate as last read: closed on a signal that was available.
  daemon.cpuPressure.lastSample.available and daemon.cpuPressure.closed

proc cpuGateInForce(daemon: var RunQuotaDaemon; now: int64;
                    charged: uint64): bool =
  ## Whether the CPU pressure gate holds back a request whose minimum fits
  ## the ledger, before its own timer is looked at. ``charged`` is what the ledger charges host
  ## leases at this point of the pass.
  ##
  ## * BELOW THE FLOOR NOTHING IS HELD: while ``charged`` is under
  ##   `effectivePressureFloorMilli`, a grant goes ahead, so work outside
  ##   RunQuota cannot shut leased work out. The pressure signal is read
  ##   only past this check.
  ## * AN OPEN GATE, OR NO SIGNAL, HOLDS NOTHING.
  if charged < daemon.effectivePressureFloorMilli():
    return false
  daemon.refreshCpuPressure(now)
  daemon.gateClosedNow()

proc gateTimerGrantsWithin(daemon: RunQuotaDaemon; now: int64): uint32 =
  ## Timer grants made in the last `pressure-max-hold`, sliding: the
  ## window ends now, not at a boundary fixed by its first grant.
  for at in daemon.gateTimerGrantTimes:
    if now - at < daemon.config.pressureMaxHoldMillis:
      inc result

proc gateTimerDue(daemon: var RunQuotaDaemon; id: uint64; now: int64;
                  closedAtMillis: int64): bool =
  ## NO STARVATION: whether a request the gate holds has waited long enough
  ## to go past it. Each held request records when the gate first held it
  ## (`gateHeldSinceMillis`, per request, so reordering by fairness does
  ## not restart a wait). One whose time has run out may pass while fewer
  ## than `pressure-hold-grants` passed in the last `pressure-max-hold`
  ## host-wide (a sliding window, `gateTimerGrantsWithin`); the first such
  ## requests in admission order that the rest of the pass grants take the
  ## slots (`noteGateTimerGrant`), so under pressure that never lifts that
  ## many leases per interval still reach every waiter in order. This only asks: a request then refused
  ## for host memory has used nothing.
  ##
  ## A request that cannot wait (`RequestLease`) is stamped here and
  ## refused in the same pass, so it never runs long enough to be timed,
  ## and a client retrying such requests delays no one who waits.
  ##
  ## A WAIT COUNTS ONLY FROM THE CURRENT CLOSURE: a request first held
  ## before the gate last closed waited through an opening (it then waited
  ## on the ledger, not on pressure), so its time starts again rather than
  ## letting it past the moment the gate closes anew.
  ##
  ## ONE TIMER FOR EVERY GATE THAT HOLDS DECLARED GRANTS. ``closedAtMillis``
  ## is the EARLIEST closure among the gates holding the request now: its
  ## wait restarts only when every one of them closed after it began, so a
  ## second gate closing while the first held it all along does not restart
  ## it (a gate that flaps each `pressure-max-hold` would otherwise starve
  ## it). With the CPU gate alone that is the CPU gate's own closure. The
  ## host-wide window is shared too: gates neither each let
  ## `pressure-hold-grants` requests
  ## through per interval nor starve one between them.
  let since = daemon.leases[id].gateHeldSinceMillis
  if since == 0'i64 or since < closedAtMillis:
    daemon.leases[id].gateHeldSinceMillis = max(now, 1'i64)
    return false
  let hold = daemon.config.pressureMaxHoldMillis
  now - since >= hold and
    daemon.gateTimerGrantsWithin(now) < daemon.effectivePressureHoldGrants()

proc noteGateHeld(daemon: var RunQuotaDaemon; id: uint64) =
  ## The gate held this request in this pass: counted, and named in its
  ## queue diagnostic.
  inc daemon.gateHeldInLastPass
  daemon.gateHeldIds.incl(id)

proc noteGateTimerGrant(daemon: var RunQuotaDaemon; id: uint64; now: int64) =
  ## A request goes past the closed gate on its timer: its time joins the
  ## sliding window (grants older than `pressure-max-hold` leave it), and
  ## the lease says how it was granted.
  let hold = daemon.config.pressureMaxHoldMillis
  var kept: seq[int64]
  for at in daemon.gateTimerGrantTimes:
    if now - at < hold:
      kept.add(at)
  kept.add(now)
  daemon.gateTimerGrantTimes = kept
  inc daemon.gateTimerGrants
  daemon.leases[id].grantedOnGateTimer = true

const
  PollPassIntervalMicros* = 50_000'i64
    ## The least time between a pass and the next one a poll runs: what one
    ## client waits between two of its polls.
  PollPassRestFactor* = 4'i64
    ## And at least this many times what the pass took, so passes run for
    ## polls hold the daemon's lock at most a fifth of the time,
  PollPassRestMaxMicros* = 500_000'i64
    ## but never longer than this, so a slow pass cannot put off what only
    ## time makes possible.

proc pollPassDue*(daemon: RunQuotaDaemon): bool =
  ## Whether a waiting client's poll (`GrantNext`) runs an admission pass.
  ##
  ## A pass costs more the longer the queue is, and each queued client polls
  ## 20 times a second. When every poll ran a pass, 160 queued clients kept
  ## the daemon's one lock busy for good, and every other request, a
  ## `status` too, waited seconds for it.
  ##
  ## WHAT THIS MAY DELAY, AND WHAT NOT. Whatever changes the ledger, the
  ## queue or the configuration (an offer, a finish, a release, a resize, a
  ## reload, a client that went away) runs a pass itself, at once, whatever
  ## this answers. Polls are for what changes with TIME alone: a request that
  ## becomes starved, a gate that opens or whose timer runs out, the host's
  ## load and memory, a lost lease whose child has ended, a bound that ends.
  ## Those wait at most `PollPassRestMaxMicros` more, and the first poll of
  ## ANY client after the interval runs the pass for all of them.
  monoMicros() >= daemon.pollPassDueMicros

proc notePassEnd(daemon: var RunQuotaDaemon; beganMicros: int64;
                 stoppedEarly: bool) =
  ## A pass ended. `stoppedEarly`: at its decision limit, so what it did not
  ## reach may fit, and the next poll continues at once.
  let now = monoMicros()
  daemon.pollPassDueMicros =
    if stoppedEarly: 0'i64
    else: now + clamp(PollPassRestFactor * (now - beganMicros),
      PollPassIntervalMicros, PollPassRestMaxMicros)

proc tryPromoteQueuedOnce(daemon: var RunQuotaDaemon;
                          maxDecisions: uint32): seq[uint64] =
  # ONE HOST MEMORY SAMPLE PER PASS, AT MOST: the first memory-heavy
  # request the ledger would grant takes it (`hostMemoryAllows`), the rest
  # of the pass reuses it, and each grant is taken off it.
  daemon.memoryPass = HostMemoryPass(active: true,
    startGrantSeq: daemon.totalGranted)
  inc daemon.passesRun
  let beganMicros = monoMicros()
  var stoppedEarly = false
  defer:
    daemon.memoryPass.active = false
    daemon.notePassEnd(beganMicros, stoppedEarly)
  # WHAT THE HOST-LOAD CEILING HELD IN THIS PASS, reported as the last
  # pass's once it ends, however it ends.
  daemon.loadHeldIds.clear()
  daemon.beginCapRoomPass()
  daemon.hostLoad.appliedInPass = false
  defer:
    daemon.hostLoad.holding = daemon.hostLoad.appliedInPass
    if daemon.hostLoad.appliedInPass:
      inc daemon.hostLoad.passesHeld
  # Before deciding what fits, stop counting what is no longer there.
  discard daemon.reapLostLeases()
  daemon.enforceBenchmarkBounds()
  daemon.memoryPass.benchmarkId = daemon.earliestQueuedBenchmarkId()
  daemon.memoryPass.benchmarkKnown = true
  # A LEASE FILE THIS DAEMON CANNOT READ STOPS EVERY GRANT: what it records
  # may be capacity still in use. Each decision asks whether the file has
  # been removed (the administrator's way out), and grants again once it is.
  if daemon.leaseFile.refusesGrants:
    daemon.retryRefusedLeaseFile()
  if daemon.leaseFile.refusesGrants:
    let why = leaseFileRefusalDiagnostic(daemon.leaseFile)
    for id, lease in daemon.leases.pairs:
      if lease.state == leaseStateQueued:
        var updated = lease
        updated.queueDiagnostic = why
        daemon.leases[id] = updated
    return
  # THE ORDER IS `runquota_admission`'s: fairness between owners (unless the
  # host configured `share-between-users = none`, which drops only the
  # division by usage: group attributes still rank only their owner's
  # requests), then within each owner's requests the configured order (`admission.order`; by default the starvation
  # bound, the session group's priority, its cache deadline and its
  # arrival). Each request is tried once, in that order; one that does not
  # fit is passed over for the next (backfill), unless it is held under the
  # starvation bound -- then nothing behind it is granted in this pass, so
  # the capacity that frees up is kept for it. Nothing already granted is
  # ever revoked.
  #
  # CLASS RESERVATIONS COME FIRST. Before the order runs, every queued
  # request of a class that holds a reservation and that fits what its
  # class has left of that reservation is tried (the RESERVED PASS), in the
  # same order among those requests. The reservation is the class's own: a
  # starved request of other work, a higher-priority group or another
  # owner's smaller share do not stand between the class and it, so the
  # class gets its reserved capacity in the first pass in which it is free.
  # What it asks beyond its reservation it borrows in the ordinary pass,
  # like any work, from capacity no other class's reservation protects
  # (`protectedFrom`).
  result = daemon.promoteQueuedSubLeases()
  let now = monoMillis()
  var pending: seq[PendingRequest] = @[]
  var reservedPending: seq[PendingRequest] = @[]
  daemon.classesWaiting.clear()
  # THE MEMORY-PRESSURE GATE'S OLDEST REQUEST: the one its max hold may let
  # through, by how long it has waited (arrival breaks a tie), whatever its
  # place in the admission order. A request the last pass passed over
  # before the gate (the benchmark gate, host memory pressure) is not
  # chosen: it would not reach the gate, and nothing would go through.
  daemon.memoryGateOldestId = 0'u64
  daemon.memoryGateHeldIds.clear()
  let passedOver = daemon.memoryGatePassedOver
  daemon.memoryGatePassedOver.clear()
  var oldestSince = high(int64)
  var oldestOrder = high(uint64)
  for lease in daemon.leases.values:
    if lease.state == leaseStateQueued and lease.parentLeaseId == 0'u64:
      if lease.id.value notin passedOver and
          (lease.queuedAtMillis < oldestSince or
          (lease.queuedAtMillis == oldestSince and
          lease.queueOrder < oldestOrder)):
        oldestSince = lease.queuedAtMillis
        oldestOrder = lease.queueOrder
        daemon.memoryGateOldestId = lease.id.value
      let request = daemon.pendingRequest(lease, now)
      pending.add(request)
      if lease.className.len > 0:
        daemon.classesWaiting.incl(lease.className)
        if daemon.reserves(lease.className):
          reservedPending.add(request)
  let policy = AdmissionPolicy(
    order: daemon.config.admissionOrder,
    shareBetweenUsers: daemon.config.shareBetweenUsers,
    maxWaitMillis: daemon.config.admissionMaxWaitMillis,
    # A hold outlives the pass that began it: a higher-priority request that
      # starves meanwhile must not take the held request's place.
    heldId: daemon.backfillHeldId,
    urgentRun: daemon.urgentRun,
    capacityCpuMilli: uint64(daemon.config.cpuSlots.value),
    capacityMemoryBytes: daemon.config.memoryBytes.value)
  # The memory set aside for starved memory-heavy requests, for the whole
  # pass, before any grant.
  daemon.computeSetAside(pending, policy, now)
  var promoted = 0'u32
  var candidate: PendingRequest
  # THE FIRST REQUEST IN ADMISSION ORDER THAT WAITS FOR CAPACITY, if any. It
  # is what narrowing serves, and while it (or any request) waits, nothing
  # is widened: widening only ever uses slots queued work could not. A
  # reserved request that waits goes before every other.
  var headWaiter = 0'u64
  var waiting = false
  var grantedInPass = initHashSet[uint64]()

  proc closedForRange(daemon: var RunQuotaDaemon; lease: LeaseRow;
                      minimum: ResourceVector; now: int64): bool =
    ## Whether a grant must be at its minimum because the gate is closed.
    ## Only a ranged request asks, and it reads the signal fresh (rate
    ## limited), so a stale reading never decides its width.
    if lease.cpuPreferredMilli <= minimum.cpu.value:
      return false
    daemon.refreshCpuPressure(now)
    daemon.gateClosedNow()

  proc grantFromFree(daemon: var RunQuotaDaemon; id: uint64;
                     minimum: ResourceVector; atMinimum = false): uint32 =
    ## Grant a queued host lease whose minimum fits: THE WIDEST VALUE IN
    ## THE RANGE THAT IS FREE, at least the minimum. A request with one CPU
    ## value has both ends equal to it, and is granted exactly that. Under
    ## a closed CPU pressure gate (``atMinimum``) a ranged request gets its
    ## minimum: the host is already short of processors.
    var lease = daemon.leases[id]
    let width = if atMinimum: minimum.cpu.value
      else: rangedWidth(minimum.cpu.value,
        max(lease.cpuPreferredMilli, minimum.cpu.value),
        daemon.freeCpuFor(minimum, lease.className))
    lease.resources.cpu = milliCpu(width)
    lease.grantCpuMilli = width
    lease.floorCpuMilli = width
    lease.cpuTargetMilli = width
    lease.cpuCurrentMilli = width
    if lease.resizable and width < lease.growWantedMilli:
      lease.growOrder = daemon.nextQueueOrder
      inc daemon.nextQueueOrder
    daemon.leases[id] = lease
    daemon.grantQueuedLease(id, false)
    width

  if daemon.config.smallJobsPass:
    # Before anything is granted: what has ended since the last pass may
    # have brought the held request's turn, and a request ahead of it may
    # take the room again in this one.
    daemon.pruneSmallJobs()
    daemon.noteHeldTurn()

  # THE RESERVED PASS.
  if reservedPending.len == 0:
    daemon.urgentRunReserved.clear()
  else:
    # Every fourth grant to the oldest is counted for this pass on its own:
    # its oldest request is not the owner's oldest.
    var reservedPolicy = policy
    reservedPolicy.urgentRun = daemon.urgentRunReserved
    var reservedPlan = planAdmission(reservedPending, daemon.ownerLoads(),
      reservedPolicy)
    while promoted < maxDecisions and reservedPlan.next(candidate):
      if not daemon.leaseFile.hasFreeSlot:
        # No slot to record a grant in: everything waits, as for a budget
        # that does not fit (the reason is `waitingDiagnostic`'s).
        waiting = true
        break
      daemon.memoryPass.reached.incl(candidate.id)
      let lease = daemon.leases[candidate.id]
      var pressureDiagnostic: Diagnostic
      if not daemon.benchmarkGateAllows(lease) or
          not daemon.pressureAllows(lease.resources, pressureDiagnostic):
        daemon.memoryGatePassedOver.incl(candidate.id)
        continue
      let minimum = lease.minimumResources()
      if not daemon.withinReservation(lease.className, minimum):
        # Beyond what the class has left of its reservation: it borrows,
        # and borrowing is the ordinary pass's.
        continue
      let fits = daemon.fitsNow(minimum, ownerKeyOf(lease.peer),
        className = lease.className)
      var capRoom = fits and daemon.budgetCapRoomAllows(candidate.id)
      let onlyRoom = fits and not capRoom and
        not daemon.hostLoadCeilingHolds(now) and
        daemon.memoryGateHolds(candidate.id, now) == mghNone and
        daemon.hostMemoryAllows(candidate.id, minimum,
          withinReservation = true)
      if onlyRoom:
        daemon.creditCapRoomWait(candidate.id)
        capRoom = daemon.budgetCapRoomAllows(candidate.id)
      if capRoom:
        if daemon.hostLoadCeilingHolds(now):
          # ABOVE THE HOST-LOAD CEILING EVEN A RESERVATION WAITS: a
          # reservation promises a class capacity among RunQuota's leases,
          # not processors the host does not have. It holds no capacity for
          # itself (no `headWaiter`: narrowing a lease would not lower the
          # load), and it keeps its place in the order for the next pass.
          daemon.noteLoadHeld(candidate.id)
          waiting = true
          continue
        let memoryHold = daemon.memoryGateHolds(candidate.id, now)
        if memoryHold != mghNone:
          # UNDER MEMORY PRESSURE A RESERVATION WAITS TOO: it promises
          # capacity among RunQuota's leases, not memory a stalling host
          # cannot give. Held as the load ceiling holds it: no capacity
          # held for it, its place in the order kept.
          daemon.noteMemoryGateHeld(candidate.id, memoryHold)
          waiting = true
          continue
        if not daemon.fitMemoryWidth(candidate.id, reserved = true):
          # Not held for, like any memory pressure: no grant frees host
          # memory used outside RunQuota. Within its reservation, no
          # set-aside holds it either. Nor is it the memory-pressure gate's
          # oldest in the next pass (`memoryGatePassedOver`).
          daemon.memoryGatePassedOver.incl(candidate.id)
          continue
        let width = daemon.grantFromFree(candidate.id, minimum,
          atMinimum = daemon.closedForRange(daemon.leases[candidate.id],
            minimum, now))
        let grantedMemory = daemon.leases[candidate.id].resources.memory.value
        daemon.noteGrantInPass(grantedMemory)
        daemon.noteMemoryGateGrant(now)
        reservedPlan.noteGranted(candidate.owner, uint64(width),
          grantedMemory, candidate.groupKey)
        result.add(candidate.id)
        grantedInPass.incl(candidate.id)
        inc promoted
      else:
        # Its reservation is lent and not back yet: the CPU comes back as
        # the borrowers' leases finish, and is held for it meanwhile. Or it
        # fits, and only its memory cap lacks room.
        if onlyRoom:
          daemon.noteCapRoomWait(candidate.id)
        waiting = true
        if headWaiter == 0'u64:
          headWaiter = candidate.id
    daemon.urgentRunReserved = reservedPlan.urgentRun
    if grantedInPass.len > 0:
      # A class whose every waiter was served no longer has its idle
      # reservation held for it.
      daemon.classesWaiting.clear()
      for request in pending:
        if request.id notin grantedInPass:
          let className = daemon.leases[request.id].className
          if className.len > 0:
            daemon.classesWaiting.incl(className)

  var ordinary: seq[PendingRequest] = @[]
  for request in pending:
    if request.id notin grantedInPass:
      ordinary.add(request)
  # The small jobs granted past a hold are left out of their owners' shares
  # until this pass has its held request (`smallJobLoads`).
  var smallJobsLeftOut = false
  if daemon.smallJobsGranted.len > 0:
    for request in ordinary:
      if request.isStarved(policy):
        smallJobsLeftOut = true
        break
  let leftOut =
    if smallJobsLeftOut: daemon.smallJobLoads()
    else: initTable[string, OwnerLoad]()
  var plan = planAdmission(ordinary,
    daemon.ownerLoads(smallJobs = not smallJobsLeftOut), policy)
  # PREDICTIVE ADMISSION's view of the running leases, built only when a
  # reclaim-eligible request does not fit, and rebuilt after a grant from
  # free capacity changed what runs.
  var reclaim: ReclaimView
  # THE CPU PRESSURE GATE ON DECLARED GRANTS: what the ledger charges host
  # leases as the pass grants, and what the gate held in this pass.
  var charged = daemon.hostChargedCpuMilli()
  daemon.gateHeldInLastPass = 0'u64
  daemon.gateHeldIds.clear()
  daemon.ioGateHeldIds.clear()
  daemon.backfillBehindIds.clear()
  # The request `starvation` holds in this pass (0: none yet).
  var holdThisPass = 0'u64
  # The request the last reclaim decision found room for, until it is
  # granted (0: none). Something judged after the prediction may hold it.
  var reclaimFits = 0'u64
  while promoted < maxDecisions and plan.next(candidate):
    if not daemon.leaseFile.hasFreeSlot:
      waiting = true
      break
    daemon.memoryPass.reached.incl(candidate.id)
    var lease = daemon.leases[candidate.id]
    var pressureDiagnostic: Diagnostic
    if not daemon.benchmarkGateAllows(lease) or
        not daemon.pressureAllows(lease.resources, pressureDiagnostic):
      # Not held for. The benchmark gate stops every non-benchmark request
      # alike, and the queued benchmark it waits for may be behind this one
      # in the order and needs this pass to reach it. Memory pressure (or a
      # required pressure signal that is missing) is not cured by capacity
      # freeing up, so holding capacity for it would stall the whole queue
      # on a condition no grant can change. Nor is it the memory-pressure
      # gate's oldest in the next pass (`memoryGatePassedOver`).
      daemon.memoryGatePassedOver.incl(candidate.id)
      continue
    let minimum = lease.minimumResources()
    # PAST A HELD REQUEST, only within its backfill room: what is granted
    # behind it never takes what it needs (since 2026-12-09). A request ahead of it, or with no hold, is not limited.
    let behindHold = holdThisPass != 0'u64
    # ROOM FOR ITS MEMORY CAP: a request with no learned cap is capped at
    # the memory free at its grant, and is not granted into less room than
    # it is known to need (`budgetCapRoomAllows`), into reclaimed CPU
    # neither. IT IS JUDGED LAST: the load ceiling, the gates with their
    # timer and host memory come first, as for any request the ledger fits,
    # so that what waits for room below waits for nothing else.
    let fitsFree = daemon.fitsNow(minimum,
      ownerKeyOf(lease.peer), className = lease.className)
    let withinLimits = not behindHold or daemon.fitsBackfillRoom(minimum,
      ownerKeyOf(lease.peer))
    # A SMALL, SHORT JOB may go beyond them where the host allows it, at its
    # minimum width: wider was not what made it small.
    let passesAsSmall = fitsFree and not withinLimits and
      daemon.smallJobMayPass(lease, minimum)
    let fitsLedger = fitsFree and (withinLimits or passesAsSmall)
    if fitsFree and not fitsLedger:
      # SHOWN ONLY: it fits the free capacity, but that is room the held
      # request is collecting; its diagnostic says so (`waitingDiagnostic`).
      daemon.backfillBehindIds.incl(candidate.id)
    var capRoom = daemon.budgetCapRoomAllows(candidate.id)
    let reclaimable =
      if fitsLedger or not capRoom: 0'u32
      else:
        let width = daemon.reclaimWidth(reclaim, lease, now)
        reclaimFits = if width > 0'u32: candidate.id else: 0'u64
        var atWidth = minimum
        atWidth.cpu = milliCpu(width)
        if width > 0'u32 and behindHold and
            not daemon.fitsBackfillRoom(atWidth, ownerKeyOf(lease.peer)):
          0'u32
        else:
          width
    # THE HOST-LOAD CEILING comes before the CPU and I/O gates: above it
    # neither the pressure floor nor a gate's timer lets a request through,
    # and a reclaimed grant waits too. The request is held as one a gate
    # holds is (it waits, keeps its `admission.max-wait` and its place in
    # the order, holds no capacity for itself, and blocks widening), and a
    # request that cannot wait (`RequestLease`) is therefore refused. It is
    # decided before host memory too, so a held request costs no memory
    # sample.
    if (fitsLedger or reclaimable > 0'u32) and
        daemon.hostLoadCeilingHolds(now):
      daemon.noteLoadHeld(candidate.id)
      waiting = true
      continue
    # THE MEMORY-PRESSURE GATE comes next, before the CPU and I/O gates and
    # host memory: a request it holds is held whatever its size, reaches no
    # other gate's timer and costs no memory sample. Held as the load
    # ceiling holds it: it waits, keeps its `admission.max-wait` and its
    # place in the order, and holds no capacity for itself (no
    # `headWaiter`, and not the starvation hold in a pass where the gate
    # holds it; the starvation rule itself is unchanged).
    if fitsLedger or reclaimable > 0'u32:
      let memoryHold = daemon.memoryGateHolds(candidate.id, now)
      if memoryHold != mghNone:
        daemon.noteMemoryGateHeld(candidate.id, memoryHold)
        waiting = true
        continue
    # The gate is decided BEFORE host memory, so a request it holds costs
    # no host memory sample however many passes it waits through; only the
    # one its timer lets through goes on to the memory check.
    var onGateTimer = false
    let heldByCpu = fitsLedger and daemon.cpuGateInForce(now, charged)
    let heldByIo = (fitsLedger or reclaimable > 0'u32) and
      daemon.ioGateInForce(candidate.id, now)
    if heldByCpu or heldByIo:
      # THE EARLIEST CLOSURE of the gates holding it now: if any of them
      # has been closed since before the request's time began, the hold
      # has been continuous, and a closure of the OTHER gate meanwhile
      # (a CPU gate flapping at 10/5 under a disk that stays saturated)
      # must not restart the wait, or the request could starve.
      let closedAt =
        if heldByCpu and heldByIo:
          min(daemon.cpuPressure.closedAtMillis,
            daemon.ioPressure.closedAtMillis)
        elif heldByCpu: daemon.cpuPressure.closedAtMillis
        else: daemon.ioPressure.closedAtMillis
      if not daemon.gateTimerDue(candidate.id, now, closedAt):
        # HELD BY PRESSURE, not by capacity: the processors are busy with
        # work the ledger does not see (the CPU gate), or the disk is
        # saturated and this request is I/O-heavy (the I/O gate). It does
        # not hold capacity for itself (no `headWaiter`: narrowing a lease
        # would not help, and the CPUs it would have used go to the next
        # request, backfill), and nothing is widened while anything waits.
        if heldByCpu:
          daemon.noteGateHeld(candidate.id)
        else:
          inc daemon.gateHeldInLastPass
        if heldByIo:
          daemon.noteIoGateHeld(candidate.id)
        waiting = true
        continue
      onGateTimer = true
    if fitsLedger and not capRoom:
      # Only room is missing, once host memory has the minimum too. The time
      # since the last pass counts now, and may be the end of the wait.
      if not daemon.hostMemoryAllows(candidate.id, minimum):
        daemon.memoryGatePassedOver.incl(candidate.id)
        continue
      daemon.creditCapRoomWait(candidate.id)
      capRoom = daemon.budgetCapRoomAllows(candidate.id)
    if ((fitsLedger and capRoom) or reclaimable > 0'u32) and
        not daemon.fitMemoryWidth(candidate.id):
    # THE LEDGER WOULD GRANT IT, HOST MEMORY DOES NOT. Not held for, as
      # memory pressure never is: capacity freeing up does not free host
      # memory used outside RunQuota. Nor is it the memory-pressure gate's
      # oldest in the next pass (`memoryGatePassedOver`): the gate let it
      # through, and a request that host memory refuses must not keep the
      # max hold from the next one.
      daemon.memoryGatePassedOver.incl(candidate.id)
      continue
    # A per-slot request now holds the memory, and the capped range, of the
    # width it is granted (`fitMemoryWidth`).
    lease = daemon.leases[candidate.id]
    if fitsLedger and capRoom:
      if onGateTimer:
        daemon.noteGateTimerGrant(candidate.id, now)
      let width = daemon.grantFromFree(candidate.id, minimum,
        atMinimum = passesAsSmall or
          daemon.closedForRange(lease, minimum, now))
      if behindHold:
        daemon.chargeBackfill(candidate.id)
      if passesAsSmall:
        daemon.smallJobsGranted.incl(candidate.id)
      charged += uint64(width)
      daemon.noteGrantInPass(lease.resources.memory.value)
      daemon.noteMemoryGateGrant(now)
      plan.noteGranted(candidate.owner, uint64(width),
        lease.resources.memory.value, candidate.groupKey)
      result.add(candidate.id)
      inc promoted
      reclaim.built = false
    elif (let width = reclaimable; width > 0'u32):
      # ADMISSION INTO THE TAIL: the minimum does not fit the granted widths
      # but fits the CPU the running leases' shapes predict free over the
      # horizon. Granted at its minimum, marked reclaimed (its launcher runs
      # the tree at the lower weight), and charged to the ledger like any
      # grant, so nothing is granted from free capacity on top of it.
      lease.resources.cpu = milliCpu(width)
      lease.grantCpuMilli = width
      lease.floorCpuMilli = width
      lease.cpuTargetMilli = width
      lease.cpuCurrentMilli = width
      lease.reclaimed = true
      if lease.resizable and width < lease.growWantedMilli:
        lease.growOrder = daemon.nextQueueOrder
        inc daemon.nextQueueOrder
      daemon.leases[candidate.id] = lease
      if onGateTimer:
        # An io-heavy request admitted into the tail past the closed I/O
        # gate on the shared timer.
        daemon.noteGateTimerGrant(candidate.id, now)
      daemon.grantQueuedLease(candidate.id, false)
      if behindHold:
        daemon.chargeBackfill(candidate.id)
      daemon.noteGrantInPass(lease.resources.memory.value)
      daemon.noteMemoryGateGrant(now)
      charged += uint64(width)
      inc daemon.reclaimedGranted
      reclaimFits = 0'u64
      daemon.noteReclaimed(reclaim, lease.resources, width)
      plan.noteGranted(candidate.owner, uint64(width),
        lease.resources.memory.value, candidate.groupKey)
      result.add(candidate.id)
      inc promoted
    else:
      if fitsLedger:
        daemon.noteCapRoomWait(candidate.id)
      waiting = true
      if headWaiter == 0'u64:
        headWaiter = candidate.id
      if candidate.starved and holdThisPass == 0'u64:
        # HELD FOR: it waits only for capacity. The capacity that frees up
        # accumulates for it, and a request behind it is granted only
        # within its backfill room, so lighter work keeps moving without
        # ever taking what it needs (`fitsBackfillRoom`; before
        # 2026-12-09, nothing behind it was granted at all).
        holdThisPass = candidate.id
        for owner, load in leftOut.pairs:
          plan.addLoad(owner, load)
        if daemon.backfillHeldId != candidate.id:
          # A new hold: leases granted past an earlier one are ordinary
          # running work for this one, which waits for them to end.
          daemon.startBackfillHold(candidate.id)
  daemon.urgentRun = plan.urgentRun
  if promoted >= maxDecisions:
    # The pass stopped early; what it did not reach may be waiting too.
    waiting = true
    stoppedEarly = true
  if daemon.backfillHeldId != 0'u64 and
      (daemon.backfillHeldId notin daemon.leases or
       daemon.leases[daemon.backfillHeldId].state != leaseStateQueued):
    # The hold is over: the held request was granted or left the queue. A
    # held request a pass did not reach, or passed over for pressure or
    # host memory, keeps its hold, its allowance and its past grants.
    daemon.clearBackfillHold()
  daemon.snapshotBackfillFree()
  if daemon.config.smallJobsPass:
    # In every pass, not only when a small job asks: otherwise its turn could
    # come and go unnoticed.
    if daemon.backfillHeldId != 0'u64:
      # So that status can say whether the disk keeps small jobs waiting.
      daemon.refreshIoPressure(now)
    daemon.pruneSmallJobs()
    daemon.noteHeldTurn()
  elif daemon.smallJobsGranted.len > 0:
    # Switched off by a reload while some still run: status counts them.
    daemon.pruneSmallJobs()
  # What each machine and CPU group held at the end of this pass: a hold
  # that begins in the next pass collects what was released in between.
  daemon.usageAtLastPass = daemon.machineUsage
  daemon.groupUsageAtLastPass = daemon.cpuShareGroupUsage
  if headWaiter != 0'u64:
    daemon.narrowFor(headWaiter)
  elif not waiting:
    daemon.widenIntoFreeSlots(now)
  if daemon.memoryTotalShrunk:
    # A sample showed less memory than before (a VM was shrunk): a queued
    # request whose memory plus the floor no longer fits it can never be
    # granted, and is refused as a fresh request of its size would be.
    daemon.memoryTotalShrunk = false
    daemon.denyQueuedThatCannotFit("the host's total memory is now " &
      humanBytes(daemon.hostMemoryTotalBytes), onlyHostMemory = true)
  for lease in daemon.leases.mvalues:
    if lease.state == leaseStateQueued and lease.parentLeaseId == 0'u64:
      lease.queueDiagnostic = daemon.waitingDiagnostic(lease)
  if reclaimFits != 0'u64 and daemon.leases.hasKey(reclaimFits):
    # THE CPU WAS THERE, SOMETHING ELSE HELD IT: the host-load ceiling, the
    # I/O gate or host memory is judged after the prediction. Without its
    # reason the decision reads as a grant that never came.
    daemon.lastReclaimDecision.add("; not granted: " &
      daemon.leases[reclaimFits].queueDiagnostic.message)

proc runRequestedPasses(daemon: var RunQuotaDaemon;
                        maxDecisions: uint32 = high(uint32);
                        rounds = 8): seq[uint64] =
  ## The passes asked for while one was running (`passRequested`), run now.
  ## Bounded (`rounds`), so a defect that kept asking cannot spin the
  ## daemon; giving up is counted (`passesAbandoned`) and logged.
  var ran = 0
  while daemon.passRequested and not daemon.memoryPass.active and
      ran < rounds:
    daemon.passRequested = false
    inc ran
    result.add(daemon.tryPromoteQueuedOnce(maxDecisions))
  if daemon.passRequested and not daemon.memoryPass.active:
    inc daemon.passesAbandoned
    # Still asked for after `rounds`: a defect keeps asking. The next event
    # (an offer, a finish, a GrantNext) runs a pass anyway.
    try:
      stderr.writeLine("runquotad: internal error: admission passes kept " &
        "being requested; stopped after " & $ran & ", the next event runs " &
        "another")
    except IOError:
      discard

proc tryPromoteQueued(daemon: var RunQuotaDaemon; maxDecisions: uint32 = high(
    uint32)): seq[uint64] =
  ## One admission pass (`tryPromoteQueuedOnce`). One at a time: a nested
  ## pass would reset the running pass's sample, set-aside and grants.
  ## Nothing calls it re-entrantly; if something ever does, the inner call
  ## asks for a pass, which runs as soon as the outer one ends, so no grant
  ## is stranded.
  if daemon.memoryPass.active:
    daemon.passRequested = true
    try:
      stderr.writeLine("runquotad: internal error: an admission pass was " &
        "started inside another; it runs when that one ends")
    except IOError:
      discard
    return @[]
  result = daemon.tryPromoteQueuedOnce(maxDecisions)
  result.add(daemon.runRequestedPasses(maxDecisions))

proc rebudgetQueuedLeases(daemon: var RunQuotaDaemon;
                          deniedBecause: string): seq[uint64] =
  ## Put a changed budget in force for the queue, after `daemon.config` has
  ## been replaced (a reload, a pool declaration arriving or leaving with its
  ## session). Granted leases are not touched. A queued lease the new budget
  ## can NEVER hold is denied -- delivered on its session's next `GrantNext`,
  ## with the reason a fresh request of its size gets -- because waiting for
  ## it could not end. Whatever now fits is promoted; the promoted ids are
  ## returned.
  daemon.denyQueuedThatCannotFit(deniedBecause)
  daemon.tryPromoteQueued()

proc refreshDeclaredPools(daemon: var RunQuotaDaemon): seq[uint64] =
  ## Recompute the declared layer from the sessions still open -- per owner,
  ## each pool at the SMALLEST capacity that owner's sessions declared -- and
  ## put the result in force.
  ##
  ## PER OWNER (`recomputePoolCaps` says why): another user's sessions are
  ## not counted, so another user's declaration can neither shrink this
  ## owner's pool nor strand a lease queued in it.
  ##
  ## WHY THE SMALLEST. Two open sessions of one owner that declare the same
  ## pool with different capacities share one cap, and only the smaller one
  ## honours both: a recipe that declares `serial = 1` is saying "never two at
  ## once", and the larger figure would break that for the owner's other
  ## work. An operator who wants another number writes it in the host file,
  ## which wins -- and makes the pool one pool for every owner.
  var declared = initTable[string, Table[string, uint32]]()
  for _, declaration in daemon.sessionPools:
    var mine = declared.getOrDefault(declaration.owner,
      initTable[string, uint32]())
    for name, units in declaration.pools:
      if not mine.hasKey(name) or units < mine[name]:
        mine[name] = units
    declared[declaration.owner] = mine
  daemon.config.declaredPools = declared
  daemon.config.recomputePoolCaps()
  daemon.rebudgetQueuedLeases(
    "the session that declared this pool closed while this lease was " &
    "queued, and no open session, host file entry or runquotad flag sizes " &
    "the pool any more")

proc declarePools*(daemon: var RunQuotaDaemon; sessionId: SessionId;
                   pools: openArray[NamedPoolCapWire]): PoolsDeclaredMessage =
  ## `DeclarePools`: merge `pools` into what `sessionId` declared, recompute
  ## the caps, and answer with the cap in force for each and where it comes
  ## from. The caller has checked the session and the values.
  ##
  ## The declaration is the session's OWNER's, read from the peer
  ## credentials of the connection that registered it, and every figure in
  ## the answer is that owner's view: another owner's declaration of the
  ## same name is a different pool.
  let owner = ownerKeyOf(daemon.sessions[sessionId.value].peer)
  var mine = daemon.sessionPools.getOrDefault(sessionId.value,
    SessionPoolDeclaration(owner: owner, pools: initTable[string, uint32]()))
  for pool in pools:
    mine.pools[pool.name] = pool.units
  daemon.sessionPools[sessionId.value] = mine
  let promoted = daemon.refreshDeclaredPools()
  for pool in pools:
    result.pools.add(DeclaredPoolWire(
      name: pool.name,
      declared: mine.pools[pool.name],
      inForce: daemon.config.poolCapFor(mine.owner, pool.name),
      source: daemon.config.poolCapSource(pool.name, mine.owner)))
  result.promotedLeases = uint32(promoted.len)

proc forgetSessionPools(daemon: var RunQuotaDaemon; sessionId: SessionId) =
  ## A session's declaration leaves with it, whether it closed or its
  ## connection dropped.
  if daemon.sessionPools.hasKey(sessionId.value):
    daemon.sessionPools.del(sessionId.value)
    discard daemon.refreshDeclaredPools()

proc reloadHostConfig*(daemon: var RunQuotaDaemon; owner = ""):
    HostConfigReloadedMessage =
  ## Re-read the host budget file and put it in force, under a running
  ## daemon.
  ##
  ## The answer's pools are the host-wide ones and `owner`'s own declared
  ## ones -- the pools in force for the caller. `owner` is the reloading
  ## connection's owner key from peer credentials (`ownerKeyOf`), so
  ## `runquota config unset pools.NAME` shows the pool handed back to the
  ## caller's declaration, and another owner's declarations are not listed.
  ##
  ## A FILE THAT DOES NOT PARSE CHANGES NOTHING: `readHostConfig` raises
  ## `HostConfigError` before any field is touched, and the caller answers
  ## with the file and line. The budget in force stays the last one that
  ## parsed -- the same "a half-read budget is worse than none" rule that
  ## stops the daemon at start, applied where stopping is not an option.
  ## So does a file that `--host-config` named and that is missing
  ## (`hostConfigNamed`, whatever the path): a rollback that removed it must
  ## not put a running host on the built-in budget. Without `--host-config` a
  ## missing file is the empty one, as at start.
  ##
  ## WHAT A NEW BUDGET DOES TO LEASES, which is the whole of the decision:
  ##
  ## * GRANTED LEASES ARE NEVER REVOKED. A lease is a promise the client has
  ##   already acted on -- its process is running -- and RunQuota neither
  ##   spawns nor kills process trees. After a shrink the granted total can
  ##   exceed the budget; `fitsNow` then admits nothing new until enough of
  ##   them finish, exactly as if the host had been started at the smaller
  ##   budget with that work already running.
  ## * QUEUED LEASES ARE ADMITTED AGAINST THE NEW BUDGET. A grow promotes
  ##   whatever now fits, here, before the reply; the clients see the grants
  ##   on their next `GrantNext`.
  ## * A QUEUED LEASE THE NEW BUDGET CAN NEVER HOLD IS DENIED, not left
  ##   waiting: it is larger than the whole machine (or names a pool the file
  ##   dropped), so waiting cannot end. It leaves the queue now -- a queued
  ##   benchmark would otherwise keep gating every other lease -- and the
  ##   denial is delivered on its session's next `GrantNext`, with the same
  ##   reason `possible` gives a fresh request of that size.
  ##
  ## Flags still win: `budgetFlags` is re-applied over the file, and the
  ## answer names what they pin so an operator who edited a pinned key is
  ## told it had no effect.
  let host = readHostConfig(daemon.config.hostConfigPath,
    named = daemon.config.hostConfigNamed)
  var next = daemon.config
  # Raises when the reservations do not fit the budget in force, which
  # `resolveBudget` takes from a `--machine local=...` flag where there is
  # one: then `next.cpuSlots`/`memoryBytes` already describe that machine.
  next.resolveBudget(host)
  if not next.localMachinePinned and next.machines.hasKey(DefaultMachineId):
    var local = next.machines[DefaultMachineId]
    local.cpuSlots = next.cpuSlots
    local.memoryBytes = next.memoryBytes
    next.machines[DefaultMachineId] = local
    let group = local.cpuShareGroup
    if group notin next.budgetFlags.cpuShareGroups and
        next.cpuShareGroups.hasKey(group):
      next.cpuShareGroups[group] = cpuShareGroup(group, next.cpuSlots)
  next.hostConfigSource = host.sourcePath
  next.hostConfigIgnored = host.ignoredReason
  next.hostConfigSkipped = host.skipped
  # THE CLASS SOCKETS LAST, because they are the one part of a reload with
  # an effect outside this process: every check above has passed, so a
  # refusal here is the only way the reload can still fail, and it leaves
  # the sockets, the reservations and the target in force unchanged.
  if classSocketsServing():
    try:
      reconcileClassSockets(planClassSockets(next.reservations,
        next.endpoint, rendezvousPolicy().scope,
        activated = classSocketsAdopted()))
    except ClassSocketProblem as error:
      raise newException(HostConfigError, host.sourcePath & ": " & error.msg)
    except EndpointTrustError as error:
      raise newException(HostConfigError, host.sourcePath & ": " & error.msg)
  daemon.config = next
  inc daemon.hostConfigReloads

  let promoted = daemon.rebudgetQueuedLeases(
    "the host budget was reloaded while this lease was queued, and the " &
    "budget in force can never hold it")
  let usage = daemon.machineUsage.getOrDefault(DefaultMachineId,
    MachineUsage())
  var pools: seq[NamedPoolCapWire] = @[]
  var poolNames: seq[string] = @[]
  for name in daemon.config.namedPoolCaps.keys:
    poolNames.add(name)
  if daemon.config.declaredPools.hasKey(owner):
    for name in daemon.config.declaredPools[owner].keys:
      if not daemon.config.isHostWidePool(name):
        poolNames.add(name)
  poolNames.sort()
  for name in poolNames:
    pools.add(NamedPoolCapWire(name: name,
      units: daemon.config.poolCapFor(owner, name)))
  HostConfigReloadedMessage(
    configPath: daemon.config.hostConfigPath,
    sourcePath: host.sourcePath,
    memoryBytes: daemon.config.memoryBytes.value,
    cpuMilli: daemon.config.cpuSlots.value,
    pools: pools,
    pinnedByFlags: daemon.config.pinnedKeys,
    promotedLeases: uint32(promoted.len),
    memoryInUse: usage.memory,
    cpuInUse: usage.cpu)

proc updateSessionGroup*(daemon: var RunQuotaDaemon; peer: PeerIdentity;
                         msg: UpdateSessionGroupMessage;
                         answer: var SessionGroupUpdatedMessage;
                         refusal: var Diagnostic): bool =
  ## `UpdateSessionGroup`: change the priority or cache deadline of a group the
  ## CALLER owns. The caller is `peer`, from the connection's credentials; the
  ## message names only the group, so it cannot claim somebody else's.
  ##
  ## A REFUSAL CHANGES NOTHING. Every check runs before any field is written.
  ## A connection with no credentials owns nothing; a name that only another
  ## owner's group carries is refused as that owner's, and the group keeps its
  ## attributes.
  if ownerIdOf(peer).isNone:
    refusal = diagnostic(diagDenied,
      "session group " & msg.group & " cannot be updated: this connection " &
        "carries no peer credentials",
      "a group's attributes are changed only by its owner, read from peer " &
        "credentials")
    return false
  let key = sessionGroupKey(peer, msg.group)
  if not daemon.sessionGroups.hasKey(key):
    var ownedElsewhere = false
    for group in daemon.sessionGroups.values:
      if group.name == msg.group:
        ownedElsewhere = true
    if ownedElsewhere:
      refusal = diagnostic(diagDenied,
        "session group " & msg.group & " belongs to another user",
        "a group's attributes are changed only by its owner (uid from peer " &
          "credentials); this connection's owner is " & ownerKeyOf(peer))
    else:
      refusal = diagnostic(diagInvalidArgument,
        "no open session names session group " & msg.group,
        "a group exists while a session of its owner names it")
    return false
  if msg.cacheDeadlineChange == cacheDeadlineSet and
      msg.cacheDeadlineUnixMillis == 0'u64:
    refusal = diagnostic(diagInvalidArgument,
      "a cache deadline must be a time after the Unix epoch",
      "clear the deadline instead of setting it to 0")
    return false
  var group = daemon.sessionGroups[key]
  if msg.priorityPresent:
    group.priority = msg.priority
  case msg.cacheDeadlineChange
  of cacheDeadlineKeep:
    discard
  of cacheDeadlineSet:
    group.cacheDeadlinePresent = true
    group.cacheDeadlineUnixMillis = msg.cacheDeadlineUnixMillis
  of cacheDeadlineClear:
    group.cacheDeadlinePresent = false
    group.cacheDeadlineUnixMillis = 0'u64
  daemon.sessionGroups[key] = group
  # A new order can change which queued request is tried first; nothing new
  # fits because of it, but whatever does fit is granted in the new order.
  discard daemon.tryPromoteQueued(defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
  answer = SessionGroupUpdatedMessage(
    group: group.name,
    ownerUid: uint64(group.ownerUid),
    priority: group.priority,
    cacheDeadlinePresent: group.cacheDeadlinePresent,
    cacheDeadlineUnixMillis: group.cacheDeadlineUnixMillis,
    sessions: uint32(max(0, group.sessions)))
  true

# ---------------------------------------------------------------------------
# Virtual machines: the host side of the link (RQSP minor 11)
# ---------------------------------------------------------------------------

proc attachVmLink*(daemon: var RunQuotaDaemon; linkId: uint64;
                   peerCid: uint32; msg: MachineLinkMessage;
                   leaseOut: var uint64): MachineLinkedMessage =
  ## A guest daemon opened a link from vsock CID `peerCid`. THE CID IS THE
  ## IDENTITY: the hypervisor assigns it and the guest cannot choose it, so
  ## the link goes to the registration whose `VirtualMachineStarted` named
  ## that CID, and to none otherwise. Nothing the guest sent selects the VM.
  ## A newer link from the same CID replaces an older one.
  leaseOut = 0'u64
  var found = 0'u64
  for id, row in daemon.virtualMachines.pairs:
    if row.started and row.linkKind == vmLinkVsock and
        row.vsockCid == peerCid and daemon.leases.hasKey(id) and
        daemon.leases[id].state in {leaseStateRunning,
          leaseStateSupervisorLost}:
      found = id
      break
  if found == 0'u64:
    inc daemon.vmLinksRefused
    return MachineLinkedMessage(accepted: false, diagnostic: diagnostic(
      diagInvalidArgument, "no virtual machine with vsock CID " & $peerCid &
      " is registered on this host daemon",
      "the VM counts at its full shape until it is registered and started"))
  var row = daemon.virtualMachines[found]
  let replacing = row.linked
  row.linkId = linkId
  row.linkedAtMillis = monoMillis()
  row.lastReportAtMillis = row.linkedAtMillis
  inc row.linksAttached
  row.guestVersion = msg.guestVersion
  row.guestName = msg.name
  row.guestBudgetCpuMilli = msg.budgetCpuMilli
  row.guestBudgetMemoryBytes = msg.budgetMemoryBytes
  row.guestGrantedCpuMilli = msg.grantedCpuMilli
  row.guestUsedPresent = false
  row.guestPressurePresent = false
  row.lastSequence = 0'u64
  daemon.virtualMachines[found] = row
  inc daemon.vmLinksAccepted
  if replacing:
    # The older link's connection is closed when the listener next checks
    # which links still own their VM.
    wakeVmLinkListener()
  daemon.applyVmCharge(found)
  discard daemon.tryPromoteQueued(
    defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
  leaseOut = found
  MachineLinkedMessage(accepted: true, name: row.name,
    diagnostic: okDiagnostic())

proc applyVmReport*(daemon: var RunQuotaDaemon; linkId, leaseId: uint64;
                    msg: MachineReportMessage): bool =
  ## Apply a guest's report to the VM its link is attached to. False -- and
  ## the caller closes the link -- when that VM is gone or the link has been
  ## replaced. A report that lowers the charge runs an admission pass at
  ## once; one that raises it never revokes a running lease, it only leaves
  ## less for the next decision.
  if not daemon.virtualMachines.hasKey(leaseId) or
      daemon.virtualMachines[leaseId].linkId != linkId:
    inc daemon.vmReportsRefused
    return false
  var row = daemon.virtualMachines[leaseId]
  let before = row.chargeMilli
  row.guestGrantedCpuMilli = msg.grantedCpuMilli
  row.guestUsedPresent = msg.usedPresent
  row.guestUsedCpuMilli = msg.usedCpuMilli
  row.guestPressurePresent = msg.pressurePresent
  row.guestCpuSomePermille = msg.cpuSomePermille
  row.lastSequence = msg.sequence
  row.lastReportAtMillis = monoMillis()
  inc row.reports
  daemon.virtualMachines[leaseId] = row
  inc daemon.vmReportsAccepted
  daemon.applyVmCharge(leaseId)
  if row.chargeMilli < before:
    discard daemon.tryPromoteQueued(
      defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
  true

proc detachVmLink*(daemon: var RunQuotaDaemon; linkId, leaseId: uint64) =
  ## The link ended: the VM is charged its full shape from now on.
  if daemon.virtualMachines.hasKey(leaseId) and
      daemon.virtualMachines[leaseId].linkId == linkId:
    daemon.virtualMachines[leaseId].linkId = 0'u64
    daemon.applyVmCharge(leaseId)

proc vmLinkStillAttached*(daemon: RunQuotaDaemon; linkId,
                          leaseId: uint64): bool =
  daemon.virtualMachines.hasKey(leaseId) and
    daemon.virtualMachines[leaseId].linkId == linkId

proc virtualMachineNameTaken(daemon: var RunQuotaDaemon; owner: string;
                             name: string): string =
  ## Why `owner` cannot register a VM named `name`, or "": a VM of that
  ## name is already registered by that owner. A VM a restarted daemon
  ## restored from the lease file counts, until its lease ends. Lost leases
  ## whose process is gone are reaped first, as an admission decision would
  ## (`reapLostLeases`), so a restored VM frees its name when its process
  ## ends, not at the next decision.
  discard daemon.reapLostLeases()
  for row in daemon.virtualMachines.values:
    if row.ownerKey == owner and row.name == name:
      return "a virtual machine named '" & name &
        "' is already registered by this user (lease " & $row.leaseId & ")"
  ""

proc acceptVirtualMachineStart(daemon: var RunQuotaDaemon; id: uint64;
                               processId: uint64; linkKind: VmLinkKind;
                               vsockCid: uint32): string

proc startVirtualMachine*(daemon: var RunQuotaDaemon; id: uint64;
                          processId: uint64; linkKind: VmLinkKind;
                          vsockCid: uint32): string =
  ## `VirtualMachineStarted` for the registration lease `id`
  ## (`acceptVirtualMachineStart`). A REFUSED REPORT IS KEPT ON THE ROW:
  ## its holder keeps the lease and watches the process it reported, so
  ## status names that process and why it was refused (`unreported_process`)
  ## beside the last one accepted, which may have exited. An accepted
  ## report clears it.
  result = daemon.acceptVirtualMachineStart(id, processId, linkKind,
    vsockCid)
  if daemon.virtualMachines.hasKey(id):
    if result.len == 0:
      daemon.virtualMachines[id].unreportedProcessId = 0'u64
      daemon.virtualMachines[id].unreportedProblem = ""
    elif processId != 0'u64 and
        processId != daemon.virtualMachines[id].processId:
      # A refused repeat of the process already accepted names nothing
      # unreported: that process is the one the lease watches.
      daemon.virtualMachines[id].unreportedProcessId = processId
      daemon.virtualMachines[id].unreportedProblem = result

proc acceptVirtualMachineStart(daemon: var RunQuotaDaemon; id: uint64;
                               processId: uint64; linkKind: VmLinkKind;
                               vsockCid: uint32): string =
  ## `VirtualMachineStarted` for the registration lease `id`, whose session
  ## the caller has checked: the VM runs as host process `processId`, and
  ## its guest daemon links from `vsockCid`. "" when accepted, else why not.
  ##
  ## A granted (or starting) registration becomes running with the VM
  ## process as its watched child. A RUNNING one is a VM RESTARTED IN PLACE
  ## -- a guest reboot gives an Incus VM a new hypervisor process -- and the
  ## new process replaces the old as the watched child, so the reservation
  ## the holder kept across the restart is watched on the process that now
  ## uses it. A link from the old process is dropped (the VM is charged its
  ## full shape until its guest daemon links again).
  # A LOST LEASE WHOSE PROCESS IS GONE HOLDS NO CID: reaped first, as an
  # admission decision would, so a restored VM that has ended does not
  # refuse its CID to the VM that now has it.
  discard daemon.reapLostLeases()
  if not daemon.virtualMachines.hasKey(id) or not daemon.leases.hasKey(id):
    return "lease " & $id & " is not a virtual machine registration"
  var lease = daemon.leases[id]
  let restart = lease.state == leaseStateRunning and
    daemon.virtualMachines[id].started
  if not restart and lease.state != leaseStateGranted and
      lease.state != leaseStateStarting:
    return "the virtual machine's lease is not granted"
  if processId == 0'u64:
    return "VirtualMachineStarted needs the VM's process id"
  if linkKind == vmLinkVsock:
    # 0, 1 and 2 are the hypervisor, local and host addresses, never a
    # guest's; 0xFFFFFFFF is "any".
    if vsockCid <= 2'u32 or vsockCid == 0xFFFF_FFFF'u32:
      return "vsock CID " & $vsockCid & " cannot be a guest's"
    for other in daemon.virtualMachines.values:
      if other.leaseId != id and other.started and
          other.linkKind == vmLinkVsock and other.vsockCid == vsockCid:
        return "vsock CID " & $vsockCid &
          " is already registered to another virtual machine (lease " &
          $other.leaseId & ")"
  # THE VM PROCESS IS THE WATCHED CHILD: a holder that is lost leaves the
  # reservation held exactly as long as this process lives. It must be
  # told from a later process of its id, by its start stamp: a process the
  # daemon cannot read (a /proc it may not read) is refused, or a reused id
  # would keep the VM's CID and name once its holder is lost.
  let watched = watchedChildProcessId(lease, processId)
  let stamp = if watched == 0'u64: 0'u64 else: daemon.vmProcessStamp(watched)
  if watched != 0'u64 and stamp == 0'u64:
    return "the start stamp of the VM's process " & $watched &
      " cannot be read, so it cannot be told from a later process of " &
      "that id"
  if not restart:
    daemon.transitionLeaseState(lease, leaseStateRunning)
    lease.startedAtUnixMillis = unixMillisNow()
  lease.childProcessId = watched
  lease.childStartStamp = stamp
  daemon.leases[id] = lease
  var row = daemon.virtualMachines[id]
  if restart:
    inc row.restarts
    if row.linked:
      row.linkId = 0'u64
      wakeVmLinkListener()
  row.started = true
  row.processId = processId
  row.linkKind = linkKind
  row.vsockCid = if linkKind == vmLinkVsock: vsockCid else: 0'u32
  daemon.virtualMachines[id] = row
  daemon.applyVmCharge(id)
  # The VM process is the lease's child from now on, in the lease file too,
  # before the registration is answered.
  var recorded = daemon.leases[id]
  daemon.commitFileSlot(recorded)
  daemon.leases[id] = recorded
  ""

proc grantNextDecisions*(daemon: var RunQuotaDaemon;
                         sessionId: SessionId): seq[LeaseDecision] =
  ## What a `GrantNext` from `sessionId` is answered with. Denials a reload
  ## decided for this session's queued leases (`reloadHostConfig`) go out
  ## first: they are final, and a client waiting on one of them has nothing
  ## else to wait for. Then at most one grant not yet delivered.
  if daemon.pollPassDue():
    discard daemon.tryPromoteQueued(
      defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
  if daemon.pendingDenials.hasKey(sessionId.value):
    result = daemon.pendingDenials[sessionId.value]
    daemon.pendingDenials.del(sessionId.value)
  for lease in daemon.leases.mvalues:
    if lease.sessionId.value == sessionId.value and
        lease.state == leaseStateGranted and not lease.delivered:
      lease.delivered = true
      result.add(lease.leaseDecision(leaseDecisionGranted))
      break

proc registeredHere(context: ConnectionContext; sessionId: SessionId): bool =
  ## Whether this connection registered `sessionId`, open or since closed.
  ## Session ids are never reused, so a closed one still names this
  ## connection's own session.
  for id in context.sessionIds:
    if id.value == sessionId.value:
      return true
  false

proc connectionOwnsSession(daemon: RunQuotaDaemon; context: ConnectionContext;
                           sessionId: SessionId): bool =
  ## THE SESSION A FRAME NAMES MUST BE ONE THIS CONNECTION REGISTERED.
  ## Session ids and lease ids are small sequential integers, and one
  ## host-wide daemon holds every user's sessions, so a check against the
  ## frame alone ("the lease belongs to the session the frame names") lets
  ## any participant release, finish, start, poll, request in or close
  ## another user's session by naming it, and a user must not perturb
  ## another user's leases. A session of another connection is answered as
  ## unknown, as `DeclarePools` and `RequestSubLease` already answer it.
  daemon.sessions.hasKey(sessionId.value) and
    context.registeredHere(sessionId)

proc requireOwnedSession(daemon: RunQuotaDaemon; context: ConnectionContext;
                         connection: var LocalConnection; requestId: uint64;
                         sessionId: SessionId): bool =
  if daemon.connectionOwnsSession(context, sessionId):
    return true
  connection.sendError(requestId, diagnostic(diagInvalidArgument,
      "unknown session id"))
  false

proc requireOwnedLease(daemon: RunQuotaDaemon; context: ConnectionContext;
                       connection: var LocalConnection;
                       requestId: uint64; sessionId: SessionId;
                       id: LeaseId; lease: var LeaseRow): bool =
  # Registered here, open or closed: `CloseSession` leaves finished leases
  # behind, and the connection that closed the session must still be able
  # to release them. The lease checks below hold either way.
  if not context.registeredHere(sessionId):
    connection.sendError(requestId, diagnostic(diagInvalidArgument,
        "unknown session id"))
    return false
  # A lease of another session answers exactly as a missing one: lease ids
  # are sequential, so a distinct message would let a connection enumerate
  # which leases exist.
  if not daemon.leases.hasKey(id.value) or
      daemon.leases[id.value].sessionId.value != sessionId.value:
    connection.sendError(requestId, diagnostic(diagInvalidArgument,
        "unknown lease id"))
    return false
  lease = daemon.leases[id.value]
  true

proc vmReleaseLine(daemon: RunQuotaDaemon; id: uint64): string =
  ## The line a VM's release by its holder leaves on the daemon's output, or
  ## "" for a lease that is no VM's. A holder that has detached its streams
  ## (`runquota vm hold` once the VM started, or once it asks its probe)
  ## can say nothing itself, so this is where such a release shows: which
  ## VM, and the last process it reported, if any. A holder whose report was
  ## refused keeps the lease until that process has exited, so a release
  ## never leaves an unreported process running.
  if not daemon.virtualMachines.hasKey(id):
    return ""
  let vm = daemon.virtualMachines[id]
  let process =
    if vm.processId == 0'u64: "no process was reported"
    else: "its last reported process was " & $vm.processId
  "runquotad: virtual machine " & vm.name & " (lease " & $id &
    ") released by its holder; " & process

proc releaseLease(daemon: var RunQuotaDaemon; id: LeaseId) =
  if daemon.leases.hasKey(id.value):
    let vmLine = daemon.vmReleaseLine(id.value)
    if vmLine.len > 0:
      stderr.writeLine(vmLine)
    daemon.removeLeaseFromTable(id.value)
    discard daemon.tryPromoteQueued(defaultFlowControlLimits().maxLeaseDecisionsPerBatch)

proc cleanupLostSession(daemon: var RunQuotaDaemon; sessionId: SessionId) =
  if not daemon.sessions.hasKey(sessionId.value):
    return
  var deleteLeaseIds: seq[uint64] = @[]
  var lostLeaseIds: seq[uint64] = @[]
  for key, lease in daemon.leases.pairs:
    if lease.sessionId.value == sessionId.value:
      case lease.state
      of leaseStateQueued, leaseStateGranted:
        deleteLeaseIds.add(key)
      of leaseStateFinished:
        discard
      of leaseStateStarting, leaseStateRunning:
        lostLeaseIds.add(key)
      of leaseStateSupervisorLost:
        discard
  for id in lostLeaseIds:
    # Charged before the state changes below, which is what makes it a
    # lease that started and never finished.
    daemon.noteLostExecution(daemon.leases[id])
  for id in lostLeaseIds:
    var lost = daemon.leases[id]
    daemon.transitionLeaseState(lost, leaseStateSupervisorLost)
    lost.finishDiagnostic = diagnostic(
      diagCancelled,
      "supervisor connection closed before LeaseFinished",
      "RunQuota did not infer child process completion from IPC closure"
    )
    daemon.leases[id] = lost
  for id in deleteLeaseIds:
    daemon.removeLeaseFromTable(id)
  # THE CRASH EXIT FOR IN-FLIGHT SELF-REPORTS, and it costs one line here
  # because the reports are keyed by this session.
  #
  # This is the path a client takes when it does not get to say anything:
  # killed mid-execution, or its socket dropped. Its leases are reclaimed
  # above and always were; its reported CPU and RSS figures were not, and
  # before the socket write path they stayed in the live set for the daemon's whole lifetime,
  # subtracting a dead process's load from every subsequent `foreign_*`
  # until the clamp pinned the column to zero. Nothing about that is
  # visible in the data — the arithmetic stays self-consistent — which is
  # why it is reaped here rather than bounded by a timeout somewhere.
  daemon.reapSessionSelfReports(sessionId)
  # THE RUN ENDS HERE TOO. Every execution its client never finished was
  # charged to it above: the process ran, and no row for it will come.
  daemon.endObservationRun(sessionId.value)
  daemon.pendingDenials.del(sessionId.value)
  daemon.leaveSessionGroup(daemon.sessions[sessionId.value].groupKey)
  daemon.sessions.del(sessionId.value)
  daemon.forgetSessionPools(sessionId)
  discard daemon.tryPromoteQueued(defaultFlowControlLimits().maxLeaseDecisionsPerBatch)

proc cleanupConnection(daemon: var RunQuotaDaemon; context: ConnectionContext) =
  for id in context.sessionIds:
    daemon.cleanupLostSession(id)

# ---------------------------------------------------------------------------
# Retirement: a daemon from another build makes way.
#
# WHAT WAS WRONG. On Windows the daemon serves the per-user pipe and is left
# running for every invocation that adopts it, so when an installer replaced
# the bundle it came from, it kept serving the NEW `repro` from the OLD image
# for as long as its user stayed logged on. Nothing could stop it short of
# killing it, and killing a lease coordinator ends whatever leases it holds.
#
# WHAT RETIREMENT IS. A client asks (`RetireDaemon`), naming the image digest
# of the runquotad it would start. A daemon running exactly that image answers
# `retirementCurrent` and nothing changes. Otherwise the daemon RETIRES: it
# keeps serving every connection, including new ones, until the moment no
# client connection is open at all, and at that moment it stops accepting,
# frees its endpoint, and exits through the same orderly shutdown SIGTERM and
# the SCM take. The next client finds the endpoint free and starts its own.
#
# WHY "NO CONNECTION OPEN" AND NOT "NO LEASE HELD". Leases live in sessions
# and sessions live on connections, so a connection with no session is the
# only kind this rule waits for that the lease rule would not -- and it waits
# for it on purpose. A client between its Hello and its first lease has
# already chosen this daemon; dropping it would turn "make way when idle" into
# "fail whoever arrives at the wrong instant". Counting connections makes the
# decision and the refusal of later connections one step under one lock, so
# no connection is ever admitted to a daemon that has decided to go, and no
# admitted connection is ever cut off by the decision.
#
# WHO MAY ASK. Only the daemon's own principal: retiring is ending the
# process, and on a host-wide endpoint any member of the group could
# otherwise end it for everyone. A daemon the Windows Service Control Manager
# runs refuses outright -- the SCM owns that lifetime, and a service that
# exited on a client's request would stay stopped.
# ---------------------------------------------------------------------------

var
  retirementLock: Lock
    ## Guards the three fields below, and nothing else. Nearly the
    ## INNERMOST lock: `retirementAnswer` takes it while `handleRequest`
    ## holds the daemon lock, so nothing may take the daemon lock while
    ## holding this one, and it is never held across any blocking I/O. The
    ## one thing taken under it is the class-socket registry's lock, for the
    ## idle exit's zero-timeout poll of the listeners
    ## (`idleWatchSeesQueuedConnection`); that module takes nothing of this
    ## one, so the order cannot invert.
  retirementRequested = false
    ## A `RetireDaemon` was granted: exit once no client connection is open.
  retirementDecided = false
    ## The moment came. No connection is admitted after this is set.
  openClientConnections = 0
    ## Connections the accept loop has handed to a worker and the worker has
    ## not finished with. The accept loop's own wake-up dials are never
    ## counted: they are closed before they are admitted.
  idleExitAfterMillis = 0'i64
    ## `--idle-exit-after`, in milliseconds; 0 never idles out. Guarded by
    ## `retirementLock` with the fields above, because the idle decision IS
    ## the retirement decision and has to be taken in the same step as the
    ## admission it excludes.
  idleSince: MonoTime
    ## When `openClientConnections` last became 0: start-up, or the moment
    ## the last admitted connection was counted out. Meaningful only while
    ## that count is 0.
initLock(retirementLock)

proc wakeAcceptLoopForRetirement(endpointPath: string) {.gcsafe.}
  ## Defined beside the shutdown wake it reuses, below.

var retirementEndpointPath = ""
  ## The endpoint the wake dials. Written by `serve` before any worker
  ## exists, read only by workers.

proc admitConnection(): bool =
  ## The accept loop asks this before handing a connection to a worker.
  ## False once retirement has been decided: the caller closes the
  ## connection, and its peer retries against the daemon that follows.
  acquire(retirementLock)
  try:
    if retirementDecided:
      return false
    inc openClientConnections
    true
  finally:
    release(retirementLock)

proc connectionEnded() {.gcsafe.} =
  ## A worker is finished with an admitted connection. If it was the last one
  ## and retirement was requested, this is the moment: decide, and wake the
  ## accept loop so it stops.
  var decideNow = false
  {.cast(gcsafe).}:
    acquire(retirementLock)
    try:
      if openClientConnections > 0:
        dec openClientConnections
      if openClientConnections == 0:
        # THE IDLE PERIOD STARTS NOW, not at the last request: a connection
        # held open without a word -- the launcher's hold -- is use.
        idleSince = getMonoTime()
      if retirementRequested and not retirementDecided and
          openClientConnections == 0:
        retirementDecided = true
        decideNow = true
    finally:
      release(retirementLock)
    if decideNow:
      try:
        echo "runquotad: retiring now: no client connection remains"
        flushFile(stdout)
      except CatchableError:
        discard
      wakeAcceptLoopForRetirement(retirementEndpointPath)

proc retirementWasDecided(): bool =
  acquire(retirementLock)
  try:
    retirementDecided
  finally:
    release(retirementLock)

proc resetRetirementState() =
  ## `serve` starts from a clean slate, so a test that runs two daemons in
  ## one process does not inherit the first one's decision.
  acquire(retirementLock)
  try:
    retirementRequested = false
    retirementDecided = false
    openClientConnections = 0
    idleExitAfterMillis = 0
    idleSince = getMonoTime()
  finally:
    release(retirementLock)

proc retirementAnswer*(daemon: RunQuotaDaemon; peer: PeerIdentity;
                       request: RetireDaemonMessage;
                       clientMinor = 0'u16): DaemonRetirementMessage =
  ## Decide a `RetireDaemon` request, and record a granted one. Exported for
  ## the unit tests of the decision table; the daemon reaches it only from
  ## `handleRequest`. `clientMinor` is the minor the requester announced in
  ## its `Hello` (`ConnectionContext.clientMinor`): it decides whether a
  ## declined handover may be answered `retirementDeclined`.
  result = DaemonRetirementMessage(
    daemonProcessId: uint64(getCurrentProcessId()),
    daemonImageDigest: daemon.imageDigest)
  if runningAsWindowsService():
    result.decision = retirementManaged
    result.detail = "this runquotad runs as a Windows service; the Service " &
      "Control Manager owns its lifetime (sc stop runquotad)"
    return
  # THE PRINCIPALS THEMSELVES ARE COMPARED -- the uid, or the SID string --
  # not the owner ids derived from them. A Windows owner id is a truncated
  # hash of the SID, which is right for keying rows and wrong for deciding
  # who may end this process.
  let own = currentProcessPrincipal()
  let asker = ownerPrincipalOf(peer)
  if own.isNone or asker.isNone or own.get.kind != asker.get.kind or
      own.get.principal != asker.get.principal:
    result.decision = retirementRefused
    result.detail = "only the principal this runquotad runs as may retire it" &
      (if asker.isNone: " (the peer's credentials are unavailable)" else: "")
    return
  if request.expectedImageDigest.len > 0 and daemon.imageDigest.len > 0 and
      request.expectedImageDigest == daemon.imageDigest:
    result.decision = retirementCurrent
    result.detail = "this runquotad runs the image the request names"
    return
  # A DAEMON THAT COULD NOT DIGEST ITSELF RETIRES. It cannot show that it is
  # the build the client would start, and being wrong costs one restart while
  # the endpoint is idle; staying costs serving a client from a build it does
  # not ship for as long as the session lasts.
  #
  # BUT A BUSY DAEMON IS JOINED, NOT RETIRED, WHEN THE REQUEST IS A HANDOVER.
  # Two current `repro` builds of one user can carry different images, and
  # each asked the other's daemon to make way: a daemon marked retiring
  # exits when its last client leaves, whoever that was, so the user's
  # daemon changed image at almost every alternation.
  # A request that names a digest is a handover; with another connection
  # open it is declined and nothing is marked, and the image changes once
  # the daemon is idle. A request naming no digest is an operator's stop and
  # keeps the drain. The count and the mark are read and written in one step
  # under `retirementLock`, the lock admission takes, so no connection can
  # arrive between "busy" being decided and the answer.
  let handover = request.expectedImageDigest.len > 0
  var declined = false
  acquire(retirementLock)
  try:
    # The requester's own connection is one of the open ones whenever the
    # request arrived over the endpoint; it is not "another" client.
    result.otherConnections =
      uint32(max(0, openClientConnections - 1))
    if handover and result.otherConnections > 0:
      declined = true
    else:
      retirementRequested = true
  finally:
    release(retirementLock)
  if declined:
    # A client below `DeclinedRetirementMinor` refuses a decision value it
    # does not know; `refused` is the decision it already adopts and holds
    # on, so it joins the busy daemon too.
    if clientMinor >= DeclinedRetirementMinor:
      result.decision = retirementDeclined
      result.detail = "busy: " & $result.otherConnections &
        " other client connection(s) open; it serves this one too and " &
        "makes way only once idle"
    else:
      result.decision = retirementRefused
      result.detail = "busy, not retiring: " & $result.otherConnections &
        " other client connection(s) open"
    return
  result.decision = retirementRetiring
  result.detail =
    if result.otherConnections == 0:
      "exits when this connection closes"
    else:
      "exits once its " & $result.otherConnections &
        " other client connection(s) close"

# ---------------------------------------------------------------------------
# Idle exit: `--idle-exit-after N`.
#
# WHO ASKS FOR THIS. On a host with no provisioned service, `repro` starts one
# daemon per user that every later invocation adopts and nobody ever stops;
# and a socket-activated service may exit when idle, because systemd starts it
# again on the next connection. Both need the daemon to end ITSELF once nobody
# has used it for a while.
#
# IT IS THE RETIREMENT DECISION, MADE BY THE DAEMON ITSELF, and it reuses that
# machinery rather than growing a second shutdown: the decision is taken under
# `retirementLock`, the same lock `admitConnection` takes, so no connection is
# admitted after it and none admitted before it is cut off; the accept loop is
# woken the way a retirement wakes it; and `serve`'s shutdown then frees the
# endpoint FIRST, exactly as for a retirement, and returns 0. "No connection"
# includes "no lease": leases live in sessions and sessions on connections.
#
# A SLEEPING THREAD, NOT A TIMER IN THE ACCEPT LOOP. The accept loop parks in
# `poll` with no timeout on purpose (see `waitForAnyConnection`), and
# Windows parks in `ConnectNamedPipe`, which has none to give. So a thread of
# its own sleeps until the earliest moment the period could end -- in slices
# of at most `idleWatchSliceMillis`, so that `serve`'s shutdown, which joins
# it on every path, never waits longer than one slice -- and decides then.
# It runs only when the flag was given: without it there is nothing to watch
# and no thread exists, which keeps the provisioned service exactly as it was.
#
# A CONNECTION ALREADY QUEUED ON THE LISTENER IS USE. `openClientConnections`
# counts what the accept loop has admitted, and a client whose `connect(2)`
# has completed sits in the listener's backlog until the loop takes it. If the
# period ran out in that instant, the decision used to be taken anyway: the
# loop then accepted the client only to close it unserved, and the client --
# which had reached a live daemon -- saw "daemon closed the RQSP connection"
# before its `HelloOk`.
# So before deciding, the watcher asks the shared listener and every live
# class listener, with a zero-timeout `poll(2)`, whether a connection is
# queued; if one is, it does not decide, and restarts the period as if a
# connection had just ended. The accept loop then admits that connection and
# counts it; should it never be admitted (its peer vanished and the loop read
# EOF), the period simply runs again from here.
#
# WHAT THIS DOES NOT CLOSE. A connection that completes after the poll and
# before `serve` closes the listener -- microseconds -- is still closed
# unserved; only giving up the listener before deciding could close that, and
# the listener is what the next client must still be able to reach if the
# decision is not taken. The client is what makes that instant correct: a
# launcher that is closed before its `HelloOk` treats it as a daemon that is
# going away (the specification's case 3), waits for this process to exit and
# starts the next one.
#
# POSIX ONLY. A named pipe has no backlog to poll (Windows parks in
# `ConnectNamedPipe` on one instance), so the Windows daemon keeps the
# decision as it was. A socket-activated daemon is polled like any other: its
# listener is still a listening socket, systemd's rather than ours.
# ---------------------------------------------------------------------------

const idleWatchSliceMillis = 200
  ## The longest single sleep of the idle watcher. Bounds how long the join in
  ## `serve`'s shutdown waits for it, and how late after the period the
  ## decision can come; the parent watch uses the same interval.

var
  idleWatchThread: Thread[void]
  idleWatchRunning = false
  idleWatchStop: Atomic[bool]
  idleExitAfterSecondsForLog = 0
    ## The configured period, for the log line. Written by `serve` before the
    ## watcher exists, read only by it.
  idleWatchListenerFd = -1
    ## The shared listener's descriptor (`acceptWaitHandle`), or -1 when the
    ## endpoint offers none to poll. Written by `serve` before the watcher
    ## exists, read only by it. It stays open for as long as the watcher may
    ## poll it: `serve` closes the listener either after `stopIdleWatch` has
    ## joined the watcher, or -- for a retirement -- once `retirementDecided`
    ## is set, after which the watcher, which polls only under
    ## `retirementLock` and only while that flag is clear, never polls again.

proc idleWatchSeesQueuedConnection(): bool =
  ## Whether a client's connection is queued on the shared listener or on a
  ## live class listener, not yet accepted. Called with `retirementLock`
  ## held; a zero-timeout `poll(2)`, so it never blocks. `POLLIN` on a
  ## listening `AF_UNIX` socket means a completed connection is queued
  ## ([poll(2)](https://man7.org/linux/man-pages/man2/poll.2.html)). A
  ## listener that reports an error is not read as a client: the accept
  ## loop's own wait reports it.
  when defined(posix):
    if idleWatchListenerFd >= 0:
      var descriptor = TPollfd(fd: cint(idleWatchListenerFd), events: POLLIN)
      while poll(addr descriptor, Tnfds(1), 0.cint) < 0:
        if errno != EINTR:
          break
      if (descriptor.revents and POLLIN) != 0:
        return true
    return classListenerHasQueuedConnection()
  else:
    # Named pipes: nothing queued to see (see the section comment).
    return false

proc idleWatchMain() {.thread.} =
  {.cast(gcsafe).}:
    while not idleWatchStop.load(moAcquire):
      var decideNow = false
      var sleepMillis = int64(idleWatchSliceMillis)
      acquire(retirementLock)
      try:
        if retirementDecided:
          # A retirement or a shutdown got there first; nothing to watch.
          return
        if openClientConnections == 0:
          let idleFor = inMilliseconds(getMonoTime() - idleSince)
          if idleFor >= idleExitAfterMillis and
              idleWatchSeesQueuedConnection():
            # A CLIENT IS ALREADY IN THE BACKLOG: not idle. The accept loop
            # admits it next; until then the period restarts, exactly as
            # when a connection ends (see the section comment).
            idleSince = getMonoTime()
          elif idleFor >= idleExitAfterMillis:
            retirementDecided = true
            decideNow = true
          else:
            sleepMillis = min(sleepMillis, idleExitAfterMillis - idleFor)
      finally:
        release(retirementLock)
      if decideNow:
        try:
          echo "runquotad: idle exit: no client connection for " &
            $idleExitAfterSecondsForLog & " s"
          flushFile(stdout)
        except CatchableError:
          discard
        wakeAcceptLoopForRetirement(retirementEndpointPath)
        return
      sleep(int(max(sleepMillis, 1'i64)))

proc startIdleWatch(seconds: int) =
  ## Arms the idle exit; a no-op for 0. Call after `resetRetirementState` and
  ## after the accept loop's wake is armed (`installShutdownHandler`), because
  ## the decision is delivered through it.
  if seconds <= 0 or idleWatchRunning:
    return
  acquire(retirementLock)
  try:
    idleExitAfterMillis = int64(seconds) * 1000
    idleSince = getMonoTime()
  finally:
    release(retirementLock)
  idleExitAfterSecondsForLog = seconds
  idleWatchStop.store(false, moRelease)
  createThread(idleWatchThread, idleWatchMain)
  idleWatchRunning = true

proc stopIdleWatch() =
  ## Stops and joins the watcher, on every path out of `serve`; costs at most
  ## one slice. A no-op without a watch.
  if not idleWatchRunning:
    return
  idleWatchStop.store(true, moRelease)
  joinThread(idleWatchThread)
  idleWatchRunning = false

proc awaitImageDigest(): string
  ## Defined with the digest thread, below `serve`'s other helpers.

type
  GrowthChange = object
    ## A growth declaration to make or clear, checked against the daemon's
    ## state (`planGrowth`) and not yet recorded.
    commandStatsId: string
    clear: bool
    existing: bool
      ## Whether the command had a declaration row before.
    held: bool
    previousUid: uint64
      ## The uid holding the place now, if anyone: root replacing another
      ## user's declaration moves the place to root.
    row: LearnedEstimateRow

proc planGrowth(daemon: var RunQuotaDaemon; connection: var LocalConnection;
                context: ConnectionContext; frame: RqspFrame;
                change: var GrowthChange): bool =
  ## Checks an `ExpectGrowth` request. True when `change` is to be recorded
  ## (`storeGrowth`) and then applied (`applyGrowth`); false when the request
  ## is answered already: a query, a refusal, or nothing to clear.
  ##
  ## A CHANGE STAYS VALID UNTIL IT IS APPLIED only while no other declaration
  ## changes: `handleExpectGrowth` holds `growthLock` over the three steps.
  # ANY CONNECTION, AND NO SESSION. A declaration is about a command, made
  # by a person or an agent between runs (`runquota expect-growth`), and
  # it is recorded with the uid the KERNEL names for the peer -- never one
  # the client declares -- so the row says who made it.
  var msg: ExpectGrowthMessage
  if not decodeExpectGrowth(frame.payload, msg):
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "invalid ExpectGrowth payload"))
    return
  if msg.commandStatsId.len == 0 or
      msg.commandStatsId.len > MaxCommandStatsIdBytes:
    connection.sendError(frame.header.requestId, diagnostic(
        diagInvalidArgument, "a command id is 1 to " &
        $MaxCommandStatsIdBytes & " bytes, got " & $msg.commandStatsId.len,
        "the id a grant is learned under is at most " &
        $MaxCommandStatsIdBytes & " bytes; a longer one names no command"))
    return
  if msg.action == egSet and msg.sizeBytes < MinDeclaredMemoryCapBytes:
    connection.sendError(frame.header.requestId, diagnostic(
        diagInvalidArgument, "a declared memory cap must be at least " &
        humanBytes(MinDeclaredMemoryCapBytes) & ", got " & $msg.sizeBytes &
        " bytes", "a smaller declaration is a typo, not an expectation"))
    return
  if msg.action == egSet and msg.sizeBytes > uint64(high(int64)):
    # The store keeps integers as signed 64-bit; a larger size could not
    # be persisted as written, and no machine has that much memory.
    connection.sendError(frame.header.requestId, diagnostic(
        diagInvalidArgument, "a declared memory cap must be at most " &
        $high(int64) & " bytes, got " & $msg.sizeBytes))
    return
  if msg.action == egQuery:
    connection.sendResponse(rqGrowthExpectation, frame.header.requestId,
        encodeGrowthExpectation(daemon.growthExpectation(msg.commandStatsId)))
    return
  let owner = ownerIdOf(context.peer)
  if owner.isNone:
    # AN UNATTRIBUTABLE DECLARATION IS REFUSED, not recorded as uid 0:
    # 0 is root, and the declaration exists so the next reader can see
    # who raised a command's cap.
    connection.sendError(frame.header.requestId, diagnostic(diagDenied,
        "the transport reported no credentials for this client, so a " &
        "declaration could not say who made it",
        "expect-growth records the declaring uid from peer credentials"))
    return
  let key = estimateTableKey(DeclarationScope, msg.commandStatsId)
  let existing = daemon.estimates.hasKey(key)
  var row = daemon.estimates.getOrDefault(key, LearnedEstimateRow(
    scope: DeclarationScope, commandStatsId: msg.commandStatsId))
  let caller = cast[uint64](owner.get)
  # ONLY THE DECLARING USER, OR ROOT, MAY CHANGE A DECLARATION. A
  # declaration raises the cap of a command other users run too, and the
  # uid is recorded so its owner is known; letting anyone else replace
  # or clear it would make that record meaningless. A new declaration
  # (no row, or a cleared one) may be made by anyone.
  let held = existing and row.declaredCapBytes > 0'u64
  if held and row.declaredByUid != caller and caller != 0'u64:
    connection.sendError(frame.header.requestId, diagnostic(diagDenied,
        "the growth declaration of " & msg.commandStatsId &
        " was made by uid " & $row.declaredByUid &
        "; only that user or root may replace or reset it",
        "runquota expect-growth " & msg.commandStatsId &
        " shows the declaration and who made it"))
    return
  if msg.action == egSet and not existing and
      daemon.declarationCount >= MaxDeclarations:
    # BOUNDED: every declaration is held in memory and read by every
    # grant of its command, and the request comes from any local peer.
    connection.sendError(frame.header.requestId, diagnostic(
        diagDenied, "this daemon holds " & $MaxDeclarations &
        " growth declarations already, the most it keeps",
        "reset declarations that are no longer needed " &
        "(runquota expect-growth <command-id> --reset)"))
    return
  if msg.action == egSet and caller != 0'u64 and
      not (held and row.declaredByUid == caller) and
      daemon.declarationsByUid.getOrDefault(caller) >=
        MaxDeclarationsPerUid:
    # A SHARE PER USER. The table above is host-wide, and only the
    # declaring uid or root can free a place in it, so without a share
    # one user could take every place and leave the others unable to
    # declare until root reset them. Root has no share: it can free any
    # place. Replacing one's own declaration takes no new place.
    connection.sendError(frame.header.requestId, diagnostic(
        diagDenied, "uid " & $caller & " holds " &
        $MaxDeclarationsPerUid & " growth declarations already, the " &
        "most one user other than root may hold",
        "reset declarations that are no longer needed " &
        "(runquota expect-growth <command-id> --reset)"))
    return
  if msg.action == egReset and not existing:
    connection.sendResponse(rqGrowthExpectation, frame.header.requestId,
        encodeGrowthExpectation(daemon.growthExpectation(msg.commandStatsId)))
    return
  let now = nowUnixMillis()
  change = GrowthChange(commandStatsId: msg.commandStatsId,
    clear: msg.action != egSet, existing: existing, held: held,
    previousUid: row.declaredByUid)
  if not change.clear:
    row.declaredCapBytes = msg.sizeBytes
    row.declaredByUid = caller
    row.declaredUnixMillis = now
    row.updatedUnixMillis = now
    change.row = row
  true

proc storeGrowth(store: EstimateStore; change: GrowthChange): string =
  ## Records the change and answers "" once it is durable, else why not. It
  ## may wait for whoever holds the store's write lock, so a daemon that
  ## serves others calls it WITHOUT the daemon lock.
  ##
  ## DURABLE BEFORE THE ANSWER. A declaration is the persistent, auditable
  ## form of "this command will grow", so it is committed to the store on
  ## this request, not handed to the bounded writer queue that learned
  ## figures use (which drops its oldest row when full and loses what it
  ## holds if the daemon dies before a drain).
  ##
  ## A declaration row holds nothing but the declaration, so a reset deletes
  ## it rather than leaving a row of zeros behind.
  if change.clear:
    deleteEstimateNow(store, DeclarationScope, change.commandStatsId)
  else:
    writeEstimateNow(store, change.row)

proc applyGrowth(daemon: var RunQuotaDaemon; connection: var LocalConnection;
                 frame: RqspFrame; change: GrowthChange; failure: string) =
  ## Puts a recorded change into force and answers it. Memory changes only
  ## after the store has: a write that failed is refused with its reason,
  ## and the declaration in force stays as it was.
  if failure.len > 0:
    connection.sendError(frame.header.requestId,
      if change.clear:
        diagnostic(diagDenied, "the reset was not recorded: " & failure,
          "nothing changed; the declaration is still in force")
      else:
        diagnostic(diagDenied, "the declaration was not recorded: " & failure,
          "nothing changed; the declaration in force is the one before"))
    return
  let key = estimateTableKey(DeclarationScope, change.commandStatsId)
  if change.clear:
    daemon.estimates.del(key)
    dec daemon.declarationCount
  else:
    daemon.estimates[key] = change.row
    if not change.existing:
      inc daemon.declarationCount
  if change.held:
    daemon.noteDeclarationsHeld(change.previousUid, -1)
  if not change.clear:
    daemon.noteDeclarationsHeld(change.row.declaredByUid, 1)
  connection.sendResponse(rqGrowthExpectation, frame.header.requestId,
      encodeGrowthExpectation(daemon.growthExpectation(change.commandStatsId)))

proc collidedPrincipalRefusal(daemon: RunQuotaDaemon;
    context: ConnectionContext; kind: RqspMessageKind): Option[Diagnostic] =
  ## A PRINCIPAL THE OWNER TABLE SHOWED TO COLLIDE, after an unread spell in
  ## which its Hello could not be checked, is refused from its next request
  ## on. Ending a lease is not refused: the leases it holds run to their end
  ## (nothing it finishes is recorded; `runRowQueued`). Every route that
  ## answers a request asks this, the off-lock ones included
  ## (`handleStatsQuery`).
  let requester = ownerPrincipalOf(context.peer)
  if requester.isSome and daemon.owners.isRefused(requester.get) and
      kind notin {rqReleaseLease, rqLeaseFinished}:
    return some(diagnostic(diagDenied,
      "owner id " & $requester.get.ownerId & " is held by another " &
        "principal in the owner table; refusing " & $requester.get.kind &
        " " & requester.get.principal,
      "owner ids are hashes of the principal (runquota_core/owner_id) and " &
        "a collision is refused, never merged"))
  none(Diagnostic)

proc statsRefusal(daemon: RunQuotaDaemon; context: ConnectionContext;
                  msg: StatsQueryMessage): Option[Diagnostic] =
  ## What refuses a stats query before it is answered: a collided principal,
  ## or an owner-scoped subject while the owner table cannot be read.
  result = daemon.collidedPrincipalRefusal(context, rqStatsQuery)
  if result.isNone and daemon.owners.unread and
      msg.subject in OwnerScopedStatsSubjects:
    result = some(ownerTableUnavailable(daemon.owners.unreadFailure))

const UnreadRefusedKinds* = {rqRecordBenchmark}
  ## Off-lock routes refused outright while the owner table cannot be read
  ## (``routeRefusal``): a benchmark row names its owner. A consent change
  ## and a sizing export are refused by their own routes, with the same
  ## reason, as part of what they look at.

proc routeRefusal*(daemon: RunQuotaDaemon; context: ConnectionContext;
                   kind: RqspMessageKind): Option[Diagnostic] =
  ## WHAT EVERY OFF-LOCK ROUTE ASKS, under the lock, in the same hold in
  ## which it takes what its effect needs. The frame loop's gate is a first
  ## line only: a refusal can fall between it and the route.
  ##
  ## WHICH HOLD. A refusal falls only when a read recovers an unread ledger
  ## (``finishRetry``, under this lock). A ledger becomes unread at most
  ## once: when ``installCapture`` cannot read ``users`` at the end of the
  ## store's verifying phase, the same step that hands the store over. So a
  ## route asks in the hold in which it takes the store handle its effect
  ## needs: no store, no effect; a store, and the ledger as of that hold.
  ##
  ## A REQUEST PAST ITS CHECK IS SERVED. When a read refuses a principal
  ## after its request passed this check, what that request stored is not
  ## undone: a growth change stored is applied, a declaration prepared is
  ## answered, a benchmark row written stays. Only an answer computed from
  ## a read is asked about again before it leaves (sizing and stats, at
  ## their fold), since withholding it changes nothing stored. A benchmark
  ## record is also refused while the table is unread
  ## (``UnreadRefusedKinds``).
  result = daemon.collidedPrincipalRefusal(context, kind)
  if result.isNone and daemon.owners.unread and kind in UnreadRefusedKinds:
    result = some(ownerTableUnavailable(daemon.owners.unreadFailure))

proc handleRequest(daemon: var RunQuotaDaemon; connection: var LocalConnection;
                   context: var ConnectionContext; frame: RqspFrame) =
  # A DECLARATION ALREADY PREPARED passed its route's check before a read
  # refused its principal, and its table may exist: it is answered, as a
  # change stored before the read (`routeRefusal`).
  let prepared = frame.header.messageKind == rqDeclareExtension and
    frame.header.requestId != 0 and
    context.preparedDeclaration.requestId == frame.header.requestId
  if not prepared:
    let collided = daemon.collidedPrincipalRefusal(context,
      frame.header.messageKind)
    if collided.isSome:
      connection.sendError(frame.header.requestId, collided.get)
      return
  case frame.header.messageKind
  of rqRegisterSession:
    var msg: RegisterSessionMessage
    if not decodeRegisterSession(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid RegisterSession payload"))
      return
    if msg.group.name.len > 0:
      let problem = sessionGroupNameProblem(msg.group.name)
      if problem.len > 0:
        connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, "invalid session group: " & problem,
          "the group comes from RUNQUOTA_SESSION"))
        return
    # The session's name is shown in `runquota sessions --json` to its
    # owner and to host administrators, so it must be text a strict reader
    # can decode.
    let badName = utf8Problem("a session name", msg.name)
    if badName.len > 0:
      connection.sendError(frame.header.requestId, diagnostic(
        diagInvalidArgument, "invalid session name: " & badName,
        "the name is the tool that registers the session"))
      return
    when ClassSocketsServed:
      # WHO MAY CLAIM A CLASS IS THE SOCKET THE CONNECTION ARRIVED ON
      # (`runquota_daemon/class_claims`): the kernel decided at `connect(2)`,
      # and every registration on the connection is held to that class. The
      # group the session would join is named exactly as `joinSessionGroup`
      # names it, with the socket's class standing in for an absent block.
      let effectiveClass =
        if msg.group.className.len > 0: msg.group.className
        else: context.socketClass
      let groupName =
        if msg.group.name.len > 0: msg.group.name
        elif effectiveClass.len > 0: effectiveClass
        else: InteractiveSessionGroup
      let existingKey = sessionGroupKey(context.peer, groupName)
      let existingClass =
        if daemon.sessionGroups.hasKey(existingKey):
          some(daemon.sessionGroups[existingKey].className)
        else: none(string)
      let claim = classClaim(context.socketClass, msg.group.className,
        existingClass, declaredClassNames(daemon.config.reservations),
        daemon.config.endpoint)
      if claim.refusal.len > 0:
        connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, claim.refusal,
          "who may claim a class is decided by its socket's permissions, " &
            "which the host file's [reservation.<class>] declares"))
        return
      msg.group.className = claim.className
    let id = sessionId(daemon.nextSessionId)
    inc daemon.nextSessionId
    let groupKey = daemon.joinSessionGroup(context.peer, msg.group)
    daemon.sessions[id.value] = SessionRow(
      id: id,
      name: msg.name,
      version: msg.version,
      supervisorProcessId: context.supervisorProcessId,
      supervisorUserId: context.supervisorUserId,
      peer: context.peer,
      foreignPidNamespace: context.foreignPidNamespace,
      groupKey: groupKey,
      registeredAtMillis: monoMillis(),
      project: msg.project,
      entryPoint: msg.entryPoint,
      attribution: msg.attribution
    )
    context.sessionIds.add(id)
    daemon.openObservationRun(daemon.sessions[id.value])
    connection.sendResponse(
      rqSessionRegistered,
      frame.header.requestId,
      encodeSessionRegistered(SessionRegisteredMessage(sessionId: id))
    )
  of rqCloseSession:
    var msg: CloseSessionMessage
    if not decodeCloseSession(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid CloseSession payload"))
      return
    if not daemon.requireOwnedSession(context, connection,
        frame.header.requestId, msg.sessionId):
      return
    for lease in daemon.leases.values:
      if lease.sessionId.value == msg.sessionId.value and lease.state != leaseStateFinished:
        connection.sendError(frame.header.requestId, diagnostic(
            diagInvalidArgument, "session still owns leases"))
        return
    # An orderly close is still a close: whatever the session reported and
    # did not end goes with it, by the same key the crash path uses.
    daemon.reapSessionSelfReports(msg.sessionId)
    # THE RUN ENDS WITH ITS SESSION, and its end record is written now.
    daemon.endObservationRun(msg.sessionId.value)
    daemon.pendingDenials.del(msg.sessionId.value)
    daemon.leaveSessionGroup(daemon.sessions[msg.sessionId.value].groupKey)
    daemon.sessions.del(msg.sessionId.value)
    daemon.forgetSessionPools(msg.sessionId)
    connection.sendResponse(
      rqSessionClosed,
      frame.header.requestId,
      encodeSessionClosed(SessionClosedMessage(sessionId: msg.sessionId))
    )
  of rqRequestLease:
    var msg: LeaseRequestMessage
    if not decodeLeaseRequest(frame.payload, msg):
      daemon.admission.noteRejected(rejectInvalid)
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid RequestLease payload"))
      return
    if not daemon.requireOwnedSession(context, connection,
        frame.header.requestId, msg.sessionId):
      daemon.admission.noteRejected(rejectRefused)
      return
    # A LABEL THAT IS NOT UTF-8 would make `runquota leases --json`
    # unreadable for every strict reader (`label_text`).
    let badLabel = utf8Problem("a lease label", msg.label)
    if badLabel.len > 0:
      daemon.admission.noteRejected(rejectInvalid)
      connection.sendResponse(rqLeaseDenied, frame.header.requestId,
        encodeLeaseDenied(LeaseDeniedMessage(sessionId: msg.sessionId,
          diagnostic: diagnostic(diagInvalidArgument, badLabel))))
      return
    var expectedApplied = false
    # The range as admission will see it: a preferred width the client
    # marked as its default is replaced by the learned one here, once.
    var sentPreferred = 0'u32
    let width = daemon.learnedWidthRange(msg.sessionId, msg.commandStatsId,
      msg.width, sentPreferred)
    let effective = daemon.effectiveResources(msg.sessionId,
        msg.commandStatsId, perSlotRequested(msg.resources, width),
        msg.estimate, msg.expectedMemory, expectedApplied)
    let malformed = widthRefusal(width)
    if malformed.len > 0:
      daemon.admission.noteRejected(rejectInvalid)
      connection.sendResponse(rqLeaseDenied, frame.header.requestId,
        encodeLeaseDenied(LeaseDeniedMessage(sessionId: msg.sessionId,
          diagnostic: diagnostic(diagInvalidArgument, malformed))))
      return
    if msg.purpose == leasePurposeBenchmark and
        not daemon.benchmarkPermitted(msg.sessionId):
      daemon.admission.noteRejected(rejectRefused)
      connection.sendResponse(rqLeaseDenied, frame.header.requestId,
        encodeLeaseDenied(LeaseDeniedMessage(sessionId: msg.sessionId,
          diagnostic: daemon.benchmarkRefusal())))
      return
    var reason = ""
    # The owner of the SESSION, which is what the lease will be recorded as
    # (`createQueuedLease` copies the session's peer).
    if not daemon.possible(effective.rangedResources(width),
        ownerKeyOf(daemon.sessions[msg.sessionId.value].peer), reason,
        daemon.sessionClass(msg.sessionId)):
      daemon.admission.noteRejected(rejectBudget)
      let denied = LeaseDeniedMessage(
        sessionId: msg.sessionId,
        diagnostic: diagnostic(diagDenied, reason, daemon.refusedByText())
      )
      connection.sendResponse(rqLeaseDenied, frame.header.requestId,
          encodeLeaseDenied(denied))
      return
    let queued = daemon.createQueuedLease(
      msg.sessionId,
      frame.header.requestId,
      msg.label,
      msg.commandStatsId,
      effective,
      msg.priority,
      msg.purpose
    )
    daemon.recordWidth(queued.id.value, width,
      memoryPerSlotOf(msg.resources, width, msg.estimate), sentPreferred)
    daemon.leases[queued.id.value].recordRequester = msg.recordRequester
    daemon.storeInsideLease(queued.id.value, context.insideAnswer)
    context.insideStored.add(queued.id.value)
    daemon.leases[queued.id.value].stateDependentPeak = msg.stateDependentPeak
    daemon.leases[queued.id.value].timeLimitMillis = msg.timeLimitMillis
    daemon.recordExpectedMemory(queued.id.value, msg.expectedMemory,
      expectedApplied)
    daemon.leases[queued.id.value].memoryIsFigure = context.memoryIsRealFigure(
      msg.memoryIsDefault, perSlotRequested(msg.resources, width), effective,
      msg.estimate, msg.expectedMemory)
    daemon.leases[queued.id.value].statedMemoryBytes =
      context.statedMemory(msg.memoryIsDefault,
        perSlotRequested(msg.resources, width), msg.estimate,
        msg.expectedMemory)
    # IT CANNOT WAIT: the CPU pressure gate may refuse it, as a request that
    # does not fit is refused. It is gone after this pass, so its wait
    # never runs out and it never takes the gate's timer (`gateTimerDue`).
    discard daemon.tryPromoteQueued(defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
    if daemon.leases[queued.id.value].state != leaseStateGranted:
      let deniedDiagnostic = daemon.leases[queued.id.value].queueDiagnostic
      # `RequestLease` does not wait: a request that fits the budget but not
      # what is free now was queued and is dropped from the queue at once.
      daemon.admission.noteRejected(rejectWaitLimit)
      daemon.removeLeaseFromTable(queued.id.value)
      let denied = LeaseDeniedMessage(
        sessionId: msg.sessionId,
        diagnostic: deniedDiagnostic
      )
      connection.sendResponse(rqLeaseDenied, frame.header.requestId,
          encodeLeaseDenied(denied))
      return
    var grantedLease = daemon.leases[queued.id.value]
    grantedLease.delivered = true
    daemon.leases[queued.id.value] = grantedLease
    let granted = LeaseGrantedMessage(
      sessionId: msg.sessionId,
      leaseId: queued.id,
      resources: grantedLease.resources,
      reclaimed: grantedLease.reclaimed,
      memoryCap: context.capFor(grantedLease.memoryCap)
    )
    connection.sendResponse(rqLeaseGranted, frame.header.requestId,
        encodeLeaseGranted(granted))
  of rqRequestSubLease:
    var msg: RequestSubLeaseMessage
    if not decodeRequestSubLease(frame.payload, msg):
      daemon.admission.noteRejected(rejectInvalid)
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid RequestSubLease payload"))
      return
    # Only on the connection that registered the session, as `DeclarePools`:
    # the sub-lease is created in that session and under that session's
    # owner, so a session id from another connection -- possibly another
    # user's -- must not be able to carry a lease carved from this caller's
    # parent, nor a parent check made against one owner stand for a lease
    # recorded under another.
    var owned = false
    for id in context.sessionIds:
      if id.value == msg.sessionId.value:
        owned = true
    if not owned or not daemon.sessions.hasKey(msg.sessionId.value):
      daemon.admission.noteRejected(rejectRefused)
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, "unknown session id"))
      return
    var code = diagOk
    var rejection = rejectInvalid
    # A LABEL THAT IS NOT UTF-8 (`label_text`) is refused as `denied`, which
    # the client takes as final: `invalid argument` would say the PARENT is
    # unusable and send it to a host lease that refuses the same label.
    var refusal = utf8Problem("a lease label", msg.label)
    if refusal.len > 0:
      code = diagDenied
    else:
      refusal = daemon.subLeaseRefusal(context.peer, msg, code, rejection)
    var decision: LeaseDecision
    if refusal.len > 0:
      daemon.admission.noteRejected(rejection)
      decision = LeaseDecision(
        clientCandidateId: msg.clientCandidateId,
        leaseId: leaseId(0),
        kind: leaseDecisionDenied,
        resources: resourceVector(milliCpu(msg.cpuPreferredMilli),
          bytes(msg.memoryBytes)),
        diagnostic: diagnostic(code, refusal, daemon.refusedByText()))
    else:
      # The parent as THIS run numbers it: a recharged lease of the run
      # before is renumbered, and the sub-lease hangs off the new id.
      let parentId = daemon.resolveSubLeaseParent(msg)
      let parent = daemon.leases[parentId]
      # THE PARENT'S MACHINE, so inspection shows where the capacity lives;
      # nothing on that machine's ledger moves for it.
      var resources = resourceVector(milliCpu(msg.cpuPreferredMilli),
        bytes(msg.memoryBytes))
      resources.machineId = parent.resources.machineId
      let session = daemon.sessions[msg.sessionId.value]
      let id = leaseId(daemon.nextLeaseId)
      inc daemon.nextLeaseId
      let queueOrder = daemon.nextQueueOrder
      inc daemon.nextQueueOrder
      daemon.leases[id.value] = LeaseRow(
        id: id,
        sessionId: msg.sessionId,
        label: msg.label,
        commandStatsId: msg.commandStatsId,
        clientCandidateId: msg.clientCandidateId,
        resources: resources,
        priority: parent.priority,
        purpose: leasePurposeWork,
        queueOrder: queueOrder,
        delivered: false,
        state: leaseStateQueued,
        supervisorProcessId: session.supervisorProcessId,
        supervisorUserId: session.supervisorUserId,
        peer: session.peer,
        foreignPidNamespace: session.foreignPidNamespace,
        finish: cancelled(),
        finishDiagnostic: okDiagnostic(),
        queueDiagnostic: okDiagnostic(),
        groupKey: session.groupKey,
        queuedAtMillis: monoMillis(),
        queuedAtMicros: monoMicros(),
        requestedAtUnixMillis: unixMillisNow(),
        parentLeaseId: parentId,
        subCpuMinMilli: msg.cpuMinMilli,
        subMemoryClampable: msg.memoryClampable,
        subMemorySized: msg.memorySized,
        subSizedBytes:
        if msg.memorySized:
          daemon.sizedSubLeaseBytes(msg.sessionId, msg.commandStatsId,
            resources)
        else: 0'u64,
        # Any memory a sub-lease asks for was asked for by name: without
          # `--mem` a client under a parent sends 0.
        memoryIsFigure: not msg.memorySized and msg.memoryBytes > 0'u64 and
        context.clientMinor >= SizedSubLeaseMinor)
      discard daemon.tryPromoteQueued(
        defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
      var row = daemon.leases[id.value]
      if row.state == leaseStateGranted:
        row.delivered = true
        daemon.leases[id.value] = row
        decision = row.leaseDecision(leaseDecisionGranted)
      else:
        decision = row.leaseDecision(leaseDecisionQueued)
    connection.sendResponse(
      rqLeaseDecisionBatch,
      frame.header.requestId,
      context.encodeDecisionsFor(LeaseDecisionBatchMessage(
          sessionId: msg.sessionId, decisions: @[decision])))
  of rqLeaseNarrow, rqDeclareLeasePlan:
    # The holder gives width back (`LeaseNarrow`) or states its plan
    # (`DeclareLeasePlan`). Both are answered with the target in force, under
    # the ownership rules of the other two lease-holder frames below.
    var sessionRaw = sessionId(0)
    var leaseRaw = leaseId(0)
    var narrowTo = 0'u32
    var phases: seq[LeasePlanPhase] = @[]
    var decoded = false
    if frame.header.messageKind == rqLeaseNarrow:
      var msg: LeaseNarrowMessage
      decoded = decodeLeaseNarrow(frame.payload, msg)
      sessionRaw = msg.sessionId
      leaseRaw = msg.leaseId
      narrowTo = msg.cpuTargetMilli
    else:
      var msg: DeclareLeasePlanMessage
      decoded = decodeDeclareLeasePlan(frame.payload, msg)
      sessionRaw = msg.sessionId
      leaseRaw = msg.leaseId
      phases = msg.phases
    if not decoded:
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid " & (if frame.header.messageKind == rqLeaseNarrow:
        "LeaseNarrow" else: "DeclareLeasePlan") & " payload"))
      return
    var owned = false
    for id in context.sessionIds:
      if id.value == sessionRaw.value:
        owned = true
    if not owned or not daemon.sessions.hasKey(sessionRaw.value):
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, "unknown session id"))
      return
    var lease: LeaseRow
    if not daemon.requireOwnedLease(context, connection, frame.header.requestId,
        sessionRaw, leaseRaw, lease):
      return
    if not lease.resizableHolds():
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, "lease is not a running resizable host lease",
          "only a granted, starting or running lease whose request declared " &
          "resizable can be narrowed or given a plan"))
      return
    if frame.header.messageKind == rqLeaseNarrow:
      # Never below the range's minimum nor below what the lease's own
      # sub-leases hold. At or above the target in force the target and the
      # floor stay and only the wanted width comes down (below); growing is
      # `LeaseGrowRequest`'s, in admission passes.
      let target = max(narrowTo, max(lease.cpuMinMilli, lease.subHeldCpuMilli))
      if target < lease.cpuTargetMilli:
        lease.cpuTargetMilli = target
        # GIVING WIDTH BACK GIVES UP THE PROMISE: the target is the new floor
        # and the width the lease grows towards, so the end-of-pass widening
        # does not hand it straight back. Growing again is a request, and
        # what it gains is lent.
        lease.floorCpuMilli = min(lease.floorCpuMilli, target)
        lease.growWantedMilli = target
      else:
        # AT OR ABOVE THE TARGET IN FORCE the target stays, but the holder
        # has said it needs no more than this: the width it grows towards
        # comes down to it, so the end-of-pass widening does not take the
        # lease past what it will use (an engine with six runnable tests at
        # a target of four narrows to six). The floor is not touched:
        # nothing was given back.
        lease.growWantedMilli = min(lease.growWantedMilli, target)
    else:
      # Each phase's width clamped to the lease's range.
      for phase in phases.mitems:
        phase.cpuMilli = min(max(phase.cpuMilli, lease.cpuMinMilli),
          lease.cpuPreferredMilli)
      lease.plan = phases
      lease.planDeclaredAtMillis = monoMillis()
    daemon.leases[leaseRaw.value] = lease
    daemon.setLeaseCharge(leaseRaw.value, lease.resizeCharge())
    # The slots a narrowing returns go to waiting work in this same pass, as
    # each token comes back (the charge is max(target, current)).
    discard daemon.tryPromoteQueued(
      defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
    let now = daemon.leases[leaseRaw.value]
    connection.sendResponse(rqLeaseResize, frame.header.requestId,
      encodeLeaseResize(LeaseResizeMessage(sessionId: sessionRaw,
        leaseId: leaseRaw, cpuTargetMilli: now.cpuTargetMilli,
        cpuChargedMilli: now.resources.cpu.value)))
  of rqLeaseResized, rqLeaseGrowRequest:
    # Both report on, or ask about, a RESIZABLE lease and are answered with
    # the target in force (`LeaseResize`): RQSP is request and response, so
    # this answer is how a target set in an admission pass reaches the
    # client.
    var sessionRaw = sessionId(0)
    var leaseRaw = leaseId(0)
    var figure = 0'u32
    var decoded = false
    if frame.header.messageKind == rqLeaseResized:
      var msg: LeaseResizedMessage
      decoded = decodeLeaseResized(frame.payload, msg)
      sessionRaw = msg.sessionId
      leaseRaw = msg.leaseId
      figure = msg.cpuCurrentMilli
    else:
      var msg: LeaseGrowRequestMessage
      decoded = decodeLeaseGrowRequest(frame.payload, msg)
      sessionRaw = msg.sessionId
      leaseRaw = msg.leaseId
      figure = msg.cpuWantedMilli
    if not decoded:
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid " & (if frame.header.messageKind == rqLeaseResized:
        "LeaseResized" else: "LeaseGrowRequest") & " payload"))
      return
    # Only on the connection that registered the session, as `DeclarePools`
    # and `RequestSubLease`: a session id is a small integer, and another
    # connection -- possibly another user's -- must not be able to move a
    # lease's charge or its target.
    var owned = false
    for id in context.sessionIds:
      if id.value == sessionRaw.value:
        owned = true
    if not owned or not daemon.sessions.hasKey(sessionRaw.value):
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, "unknown session id"))
      return
    var lease: LeaseRow
    if not daemon.requireOwnedLease(context, connection, frame.header.requestId,
        sessionRaw, leaseRaw, lease):
      return
    if not lease.resizableHolds():
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, "lease is not a running resizable host lease",
          "only a granted, starting or running lease whose request declared " &
          "resizable can be resized"))
      return
    if frame.header.messageKind == rqLeaseResized:
      # CLAMPED TO WHAT WAS CHARGED: a client cannot raise its own charge by
      # claiming to hold more than it was given. Below that it is taken as
      # stated; the charge is max(target, current) either way.
      lease.cpuCurrentMilli = min(figure, lease.resources.cpu.value)
    else:
      let wanted = min(max(figure, lease.cpuMinMilli), lease.cpuPreferredMilli)
      if wanted != lease.growWantedMilli:
        lease.growWantedMilli = wanted
        if lease.cpuTargetMilli < wanted:
          # A new pending request in the admission order: it arrives now.
          lease.growOrder = daemon.nextQueueOrder
          inc daemon.nextQueueOrder
    daemon.leases[leaseRaw.value] = lease
    daemon.setLeaseCharge(leaseRaw.value, lease.resizeCharge())
    # Capacity a narrowing returned goes to waiting work, and a grow request
    # is weighed, in this same pass.
    discard daemon.tryPromoteQueued(
      defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
    let now = daemon.leases[leaseRaw.value]
    connection.sendResponse(rqLeaseResize, frame.header.requestId,
      encodeLeaseResize(LeaseResizeMessage(sessionId: sessionRaw,
        leaseId: leaseRaw, cpuTargetMilli: now.cpuTargetMilli,
        cpuChargedMilli: now.resources.cpu.value)))
  of rqLeaseResize:
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "LeaseResize is the daemon's answer, not a request"))
  of rqReleaseLease:
    var msg: ReleaseLeaseMessage
    if not decodeReleaseLease(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid ReleaseLease payload"))
      return
    var lease: LeaseRow
    if not daemon.requireOwnedLease(context, connection,
        frame.header.requestId, msg.sessionId, msg.leaseId, lease):
      return
    daemon.endLeaseSelfReport(msg.leaseId)
    # A LEASE RELEASED WHILE ITS EXECUTION IS STILL STARTING OR RUNNING was
    # never finished, and no row for that execution will come: a lost
    # observation of its run, like one whose client went away.
    daemon.noteLostExecution(lease)
    daemon.releaseLease(msg.leaseId)
    connection.sendResponse(
      rqLeaseReleased,
      frame.header.requestId,
      encodeLeaseReleased(LeaseReleasedMessage(sessionId: msg.sessionId,
          leaseId: msg.leaseId))
    )
  of rqOfferCandidates:
    var msg: CandidateOfferMessage
    if not decodeCandidateOffer(frame.payload, msg):
      # The entries cannot be counted when the batch cannot be read: one
      # unreadable request.
      daemon.admission.noteRejected(rejectInvalid)
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid OfferCandidates payload"))
      return
    let flow = defaultFlowControlLimits()
    if uint32(msg.candidates.len) > flow.maxCandidatesPerBatch:
      # Every entry of the batch is refused, each counted once.
      daemon.admission.noteRejected(rejectInvalid,
        uint64(msg.candidates.len))
      connection.sendError(frame.header.requestId, diagnostic(
        diagProtocol,
        "candidate batch exceeds negotiated flow-control limit",
        "max_candidates_per_batch=" & $flow.maxCandidatesPerBatch
      ))
      return
    if not daemon.requireOwnedSession(context, connection,
        frame.header.requestId, msg.sessionId):
      daemon.admission.noteRejected(rejectRefused,
        uint64(msg.candidates.len))
      return
    var offeredIds: seq[uint64] = @[]
    var decisions: seq[LeaseDecision] = @[]
    for candidate in msg.candidates:
      var reason = ""
      var expectedApplied = false
      var sentPreferred = 0'u32
      let width = daemon.learnedWidthRange(msg.sessionId,
        candidate.commandStatsId, candidate.width, sentPreferred)
      let effective = daemon.effectiveResources(msg.sessionId,
          candidate.commandStatsId,
          perSlotRequested(candidate.resources, width),
          candidate.estimate, candidate.expectedMemory, expectedApplied)
      let malformed = widthRefusal(width)
      # A label that is not UTF-8 (`label_text`): this candidate only.
      let badLabel = utf8Problem("a lease label", candidate.label)
      if badLabel.len > 0:
        daemon.admission.noteRejected(rejectInvalid)
        decisions.add(LeaseDecision(
          clientCandidateId: candidate.clientCandidateId,
          leaseId: leaseId(0),
          kind: leaseDecisionDenied,
          resources: effective,
          diagnostic: diagnostic(diagInvalidArgument, badLabel)))
      elif malformed.len > 0:
        daemon.admission.noteRejected(rejectInvalid)
        decisions.add(LeaseDecision(
          clientCandidateId: candidate.clientCandidateId,
          leaseId: leaseId(0),
          kind: leaseDecisionDenied,
          resources: effective,
          diagnostic: diagnostic(diagInvalidArgument, malformed)))
      elif candidate.purpose == leasePurposeBenchmark and
          not daemon.benchmarkPermitted(msg.sessionId):
        daemon.admission.noteRejected(rejectRefused)
        decisions.add(LeaseDecision(
          clientCandidateId: candidate.clientCandidateId,
          leaseId: leaseId(0),
          kind: leaseDecisionDenied,
          resources: effective,
          diagnostic: daemon.benchmarkRefusal()))
      elif not daemon.possible(effective.rangedResources(width),
          ownerKeyOf(daemon.sessions[msg.sessionId.value].peer), reason,
          daemon.sessionClass(msg.sessionId)):
        daemon.admission.noteRejected(rejectBudget)
        decisions.add(LeaseDecision(
          clientCandidateId: candidate.clientCandidateId,
          leaseId: leaseId(0),
          kind: leaseDecisionDenied,
          resources: effective,
          diagnostic: diagnostic(diagDenied, reason, daemon.refusedByText())
        ))
      else:
        let lease = daemon.createQueuedLease(
          msg.sessionId,
          candidate.clientCandidateId,
          candidate.label,
          candidate.commandStatsId,
          effective,
          candidate.priority,
          candidate.purpose
        )
        daemon.recordWidth(lease.id.value, width,
          memoryPerSlotOf(candidate.resources, width,
            candidate.estimate), sentPreferred)
        daemon.leases[lease.id.value].recordRequester =
          candidate.recordRequester
        daemon.storeInsideLease(lease.id.value, context.insideAnswer)
        context.insideStored.add(lease.id.value)
        daemon.leases[lease.id.value].stateDependentPeak =
          candidate.stateDependentPeak
        daemon.leases[lease.id.value].timeLimitMillis =
          candidate.timeLimitMillis
        daemon.recordExpectedMemory(lease.id.value, candidate.expectedMemory,
          expectedApplied)
        daemon.leases[lease.id.value].memoryIsFigure =
          context.memoryIsRealFigure(candidate.memoryIsDefault,
            perSlotRequested(candidate.resources, width), effective,
            candidate.estimate, candidate.expectedMemory)
        daemon.leases[lease.id.value].statedMemoryBytes =
          context.statedMemory(candidate.memoryIsDefault,
            perSlotRequested(candidate.resources, width),
            candidate.estimate, candidate.expectedMemory)
        offeredIds.add(lease.id.value)
    discard daemon.tryPromoteQueued(flow.maxLeaseDecisionsPerBatch)
    for id in offeredIds:
      var lease = daemon.leases[id]
      if lease.state == leaseStateGranted:
        lease.delivered = true
        daemon.leases[id] = lease
        decisions.add(lease.leaseDecision(leaseDecisionGranted))
      else:
        decisions.add(lease.leaseDecision(leaseDecisionQueued))
    connection.sendResponse(
      rqLeaseDecisionBatch,
      frame.header.requestId,
      context.encodeDecisionsFor(LeaseDecisionBatchMessage(
          sessionId: msg.sessionId, decisions: decisions))
    )
  of rqGrantNext:
    var msg: GrantNextMessage
    if not decodeGrantNext(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid GrantNext payload"))
      return
    if not daemon.requireOwnedSession(context, connection,
        frame.header.requestId, msg.sessionId):
      return
    let decisions = daemon.grantNextDecisions(msg.sessionId)
    connection.sendResponse(
      rqLeaseDecisionBatch,
      frame.header.requestId,
      context.encodeDecisionsFor(LeaseDecisionBatchMessage(
          sessionId: msg.sessionId, decisions: decisions))
    )
  of rqLeaseStarting:
    var msg: LeaseStartingMessage
    if not decodeLeaseStarting(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid LeaseStarting payload"))
      return
    var lease: LeaseRow
    if not daemon.requireOwnedLease(context, connection, frame.header.requestId,
        msg.sessionId, msg.leaseId, lease):
      return
    if lease.state != leaseStateGranted:
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, "lease is not granted"))
      return
    daemon.transitionLeaseState(lease, leaseStateStarting)
    lease.startedAtUnixMillis = unixMillisNow()
    daemon.leases[msg.leaseId.value] = lease
    connection.sendResponse(
      rqLeaseStartingAck,
      frame.header.requestId,
      encodeLeaseStartingAck(LeaseStartingAckMessage(sessionId: msg.sessionId,
          leaseId: msg.leaseId))
    )
  of rqLeaseRunning:
    var msg: LeaseRunningMessage
    if not decodeLeaseRunning(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid LeaseRunning payload"))
      return
    var lease: LeaseRow
    if not daemon.requireOwnedLease(context, connection, frame.header.requestId,
        msg.sessionId, msg.leaseId, lease):
      return
    if lease.state != leaseStateGranted and lease.state != leaseStateStarting:
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, "lease cannot become running"))
      return
    daemon.transitionLeaseState(lease, leaseStateRunning)
    lease.childProcessId = watchedChildProcessId(lease, msg.childProcessId)
    # THE CHILD'S IDENTITY, READ NOW, while the supervisor still holds the
    # child unwaited and its pid therefore cannot have been handed on (see
    # `runquota_daemon/child_identity`). Read later, from the reaper, the
    # same pid may already belong to somebody else.
    lease.childStartStamp = processStartStamp(lease.childProcessId)
    daemon.registerLeaseWitness(lease, msg.witnessPath)
    lease.processGroupId = msg.processGroupId
    lease.cleanupRegistered = msg.cleanupRegistered
    # IN THE LEASE FILE BEFORE THE ANSWER: a client that reads the answer
    # may lose this daemon at any moment after it, and the next daemon must
    # then find the child (§ Running Leases Across A Daemon Restart). One
    # whose answer never arrives ends its child itself.
    daemon.commitFileSlot(lease)
    daemon.leases[msg.leaseId.value] = lease
    connection.sendResponse(
      rqLeaseRunningAck,
      frame.header.requestId,
      encodeLeaseRunningAck(LeaseRunningAckMessage(sessionId: msg.sessionId,
          leaseId: msg.leaseId))
    )
  of rqLeaseFinished:
    var msg: LeaseFinishedMessage
    # A FRAME WHOSE FINISH INTEGERS SPELL NO ``LeaseFinish`` IS REFUSED
    # LIKE ANY OTHER UNREADABLE FRAME, AND COUNTED AS A LOST EXECUTION.
    #
    # IT USED TO BE ACKNOWLEDGED, and that was right while a correct
    # client could produce one: `finish` took the conclusion and its
    # evidence as four independent parameters, so a self-contradicting
    # finish was one argument list away on the public API, and capture
    # must never fail a client's work. No client library can
    # produce these bytes any more -- ``LeaseFinish`` has nowhere to put
    # them -- so a peer that sends them is speaking a protocol this daemon
    # does not, and pretending to have understood it is the less honest of
    # the two answers. The peer is told, and the ``observations`` subject
    # still carries the count every dropped observation is owed.
    let decoded = decodeLeaseFinished(frame.payload, msg)
    if decoded == lfdContradictoryFinish:
      inc daemon.observationsContradictory
      # AND CHARGED TO THE RUN of the lease the frame names -- only when
      # this connection owns that session and the lease is its, so a peer
      # cannot mark somebody else's run degraded, and only once per lease
      # (``noteLostExecution``): the lease stays running, and the release
      # or reclaim that follows is the same lost execution.
      if context.ownsSession(msg.sessionId.value) and
          daemon.leases.hasKey(msg.leaseId.value) and
          daemon.leases[msg.leaseId.value].sessionId.value ==
            msg.sessionId.value:
        daemon.noteLostExecution(daemon.leases[msg.leaseId.value])
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "LeaseFinished names an outcome its own evidence cannot support"))
      return
    if decoded != lfdOk:
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid LeaseFinished payload"))
      return
    var lease: LeaseRow
    if not daemon.requireOwnedLease(context, connection, frame.header.requestId,
        msg.sessionId, msg.leaseId, lease):
      return
    if lease.state != leaseStateStarting and lease.state != leaseStateRunning:
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, "lease is not running"))
      return
    daemon.transitionLeaseState(lease, leaseStateFinished)
    lease.finish = msg.finish
    lease.finishDiagnostic = msg.diagnostic
    lease.peakMemoryBytes = msg.peakMemoryBytes
    lease.processCount = msg.processCount
    lease.majorPageFaults = msg.majorPageFaults
    lease.pressureEvents = msg.pressureEvents
    # JUDGED TWICE, BY DIFFERENT RULES, over the same samples: the CPU
    # shape folds only a run whose other load was a small share of the
    # whole host, and the learned width takes a run as having left room
    # unused only when the CPU free to it stayed above its grant
    # (`learned_width`), which a small host's share rule does not show.
    let verdict = daemon.finishVerdict(msg)
    daemon.updateEstimateFromFinish(lease, msg,
      finishFreeAboveGrant(msg, lease.grantCpuMilli))
    # THE EXPECTED DURATION IS READ BEFORE THIS FINISH IS FOLDED IN: a
    # client compares its run against what was expected of it, and a run
    # compared with an estimate that already contains it would be measured
    # partly against itself.
    let expectedMillis =
      if msg.wantExpectedDuration: daemon.expectedUncontendedMillis(lease)
      else: 0'u64
    daemon.foldCpuEstimateFromFinish(lease, msg, verdict)
    # THE USED-CPU COUNTER, from what the launcher measured at exit -- never
    # from what was granted. A sub-lease's tree ran inside its parent's,
    # whose launcher's totals already include it.
    if lease.parentLeaseId == 0'u64:
      daemon.capacity.noteFinish(lease.groupKey, msg.totals, monoMillis())
    # A FINISH NAMING A TASK NOT DECLARED ON THIS CONNECTION costs the
    # execution's ROW, not the finish: the store may only write a task's
    # row from content declared on the connection that names it, and a row
    # pointing at a task nobody described would be a reference to nothing.
    # The loss is counted twice over -- daemon-wide, and against the run,
    # whose end record then says it is incomplete.
    if msg.taskId.len == 0:
      daemon.captureObservation(lease, msg)
    elif context.declaredTasks.hasKey(msg.taskId):
      # A declared task's repository is always declared on the same
      # connection (applyIdentityDeclaration refuses a task without one),
      # and neither table ever drops an entry.
      let task = context.declaredTasks[msg.taskId]
      daemon.captureObservation(lease, msg, some(TaskIdentity(
        canonicalRemote: context.declaredRepositories[task.repositoryId],
        kind: task.kind, name: task.name)))
    else:
      inc daemon.identityReferencesRefused
      if daemon.observationCaptureEnabled and
          daemon.observationRunIds.hasKey(lease.sessionId.value):
        daemon.noteRunLoss(lease.sessionId.value)
    # THE KEY IS MARKED DIRTY, NOT PUBLISHED. Ordered after
    # `captureObservation` because the aggregate must include the run that
    # triggered it, and the publisher's flush is what makes that true; but
    # the flush and the query themselves happen on a background thread,
    # because doing them here made a completion report wait tens of
    # milliseconds on `sqlite3` -- with every other connection worker
    # waiting behind it on the daemon lock.
    daemon.markAggregateDirty(lease.commandStatsId)
    daemon.endLeaseSelfReport(msg.leaseId)
    inc daemon.totalFinished
    daemon.leases[msg.leaseId.value] = lease
    discard daemon.tryPromoteQueued(defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
    connection.sendResponse(
      rqLeaseFinishedAck,
      frame.header.requestId,
      encodeLeaseFinishedAck(LeaseFinishedAckMessage(sessionId: msg.sessionId,
          leaseId: msg.leaseId, expectedKnown: msg.wantExpectedDuration,
          expectedUncontendedMillis: expectedMillis))
    )
  of rqLeaseObservation:
    # ONE-WAY, AND THAT IS THE POINT. No acknowledgement is sent on any
    # path here — not on success, not on a refusal, not on a payload that
    # will not decode. §"Write Path" says an observation may not introduce
    # an additional round trip, and a reply the client would have to read
    # is exactly that; recording an observation must not block
    # the work being observed, and a reply is what a client would block on.
    #
    # A REFUSAL IS THEREFORE COUNTED RATHER THAN REPORTED. The client is
    # not told, because telling it would cost the round trip this message
    # exists to avoid, and because a client cannot do anything useful with
    # the news. The count is readable through the `observations` inspection
    # subject, which is where the rule "every dropped observation MUST be
    # counted" is satisfied for this path.
    var msg: LeaseObservationMessage
    if not decodeLeaseObservation(frame.payload, msg):
      inc daemon.observationsRejected
      return
    if daemon.applyLeaseObservation(context, msg):
      inc daemon.observationsAccepted
    else:
      inc daemon.observationsRejected
  of rqPressureReport:
    # ONE-WAY, like ``rqLeaseObservation``: a report must not add a round
    # trip to the build it measures, so nothing is answered on any path and
    # a refusal is counted (``reports_refused`` in the pressure answer).
    var msg: PressureReportMessage
    if not decodePressureReport(frame.payload, msg):
      inc daemon.pressureReportsRefused
      return
    # Only on the connection that registered the session: the report is
    # counted in that session's group, and a session id is a small integer
    # another connection -- possibly another user's -- could guess.
    var owned = false
    for id in context.sessionIds:
      if id.value == msg.sessionId.value:
        owned = true
    if not owned or not daemon.sessions.hasKey(msg.sessionId.value):
      inc daemon.pressureReportsRefused
      return
    daemon.applyPressureReport(msg)
  of rqDeclareIdentity:
    # ONE-WAY, like ``rqPressureReport``: a declaration must not add a
    # round trip, so nothing is answered on any path and a refusal is
    # counted (``identity_declarations_refused`` in the status).
    var msg: DeclareIdentityMessage
    if not decodeDeclareIdentity(frame.payload, msg) or
        not daemon.applyIdentityDeclaration(context, msg):
      inc daemon.identityDeclarationsRefused
  of rqQueryPressure:
    # Read-only, and answered on any connection, as `status` is: the
    # figures are per host and per group, the same ones the capacity
    # export publishes.
    var msg: QueryPressureMessage
    if not decodeQueryPressure(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid QueryPressure payload"))
      return
    let leaseUse = msg.namesLeases()
    connection.sendResponse(rqPressureAnswer, frame.header.requestId,
      encodePressureAnswer(PressureAnswerMessage(
        json: daemon.pressureJson(msg.scope, msg.groupName,
          viewerOf(context.peer, daemonOwnerId()), leaseUse))))
  of rqPressureAnswer:
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "PressureAnswer is the daemon's answer, not a request"))
  of rqQuerySizing:
    # NEVER ANSWERED HERE. The shared frame loop sends every QuerySizing to
    # `handleSizingQuery`, off the daemon lock, before it takes the lock for
    # this proc: a sizing answer reads and replays up to its bounds, and
    # every client's admission would wait behind it here
    # (t_sizing_answer_does_not_hold_admission). A frame that reaches this
    # arm was misrouted, and is told so rather than answered under the lock.
    connection.sendError(frame.header.requestId, diagnostic(diagInternal,
      "a sizing query reached the daemon's locked handler; it is answered " &
      "off the lock only"))
  of rqSizingAnswer:
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "SizingAnswer is the daemon's answer, not a request"))
  of rqDeferredObservations:
    # ONE-WAY, for the same reason ``rqLeaseObservation`` is: the client
    # sending this is EXITING. A reply is something it would have to stay
    # alive to read, and a standalone client's degradation must not cost
    # the work it just finished anything at all.
    #
    # A REFUSAL IS THEREFORE COUNTED RATHER THAN REPORTED, and readable
    # through the `observations` inspection subject.
    var msg: DeferredObservationsMessage
    var contradictory = 0
    if not decodeDeferredObservations(frame.payload, msg, contradictory):
      inc daemon.deferredBatchesRefused
      return
    if daemon.captureDeferredBatch(context, msg, contradictory):
      inc daemon.deferredBatchesAccepted
    else:
      inc daemon.deferredBatchesRefused
  of rqDeclareExtension:
    # REQUEST/RESPONSE, unlike a row. A declaration is not an observation:
    # it happens once per client, and its answer decides whether any row
    # may be sent at all. A client told nothing would write rows into a
    # table that was refused and never find out.
    var prepared = context.preparedDeclaration
    context.preparedDeclaration = PreparedDeclaration()
    if prepared.requestId != frame.header.requestId:
      prepared = PreparedDeclaration()
    var msg: DeclareExtensionMessage
    if not decodeDeclareExtension(frame.payload, msg, context.declaresData(),
      context.declaresReleases(), context.declaresRunTables()):
      if context.declaresData():
        # A LADDER THAT BREAKS A WIRE RULE IS A REFUSED FORMAT, not a broken
        # peer: an unknown operation kind, a flag bit this minor does not
        # define or a count past its bound is answered `refused-format`,
        # as a rule the composer checks would be.
        connection.sendResponse(rqExtensionDeclared, frame.header.requestId,
          encodeExtensionDeclared(ExtensionDeclaredMessage(accepted: false,
            outcome: $eoRefusedFormat)))
      else:
        connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
            "invalid DeclareExtension payload"))
      return
    connection.sendResponse(
      rqExtensionDeclared,
      frame.header.requestId,
      encodeExtensionDeclared(
        daemon.declareClientExtension(context, msg, prepared))
    )
  of rqExtensionRow:
    # ONE-WAY, for the reasons ``rqLeaseObservation`` is: §"Write Path"
    # forbids an observation from introducing an additional round trip,
    # and a reply is what a client would block on. A REFUSAL IS THEREFORE
    # COUNTED RATHER THAN REPORTED, and readable through the
    # `observations` inspection subject.
    var msg: ExtensionRowMessage
    if not decodeExtensionRow(frame.payload, msg):
      inc daemon.observationExtensionRowsRefused
      return
    if daemon.recordClientExtensionRow(context, msg):
      inc daemon.observationExtensionRows
    else:
      inc daemon.observationExtensionRowsRefused
  of rqRunExtensionRow:
    # ONE-WAY, like `rqExtensionRow`, and counted with it.
    var msg: RunExtensionRowMessage
    if not decodeRunExtensionRow(frame.payload, msg):
      inc daemon.observationExtensionRowsRefused
      return
    if daemon.recordClientRunExtensionRow(context, msg):
      inc daemon.observationExtensionRows
    else:
      inc daemon.observationExtensionRowsRefused
  of rqRegisterVirtualMachine:
    var msg: RegisterVirtualMachineMessage
    # A REGISTRATION IS A LEASE REQUEST: it queues a host lease whose grant
    # `total_granted` counts, so its refusals are counted beside the others.
    if not decodeRegisterVirtualMachine(frame.payload, msg):
      daemon.admission.noteRejected(rejectInvalid)
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid RegisterVirtualMachine payload"))
      return
    # On the connection that registered the session, as `RequestSubLease`:
    # the registration is recorded under that session's owner.
    if not daemon.requireOwnedSession(context, connection,
        frame.header.requestId, msg.sessionId):
      daemon.admission.noteRejected(rejectRefused)
      return
    let session = daemon.sessions[msg.sessionId.value]
    let owner = ownerKeyOf(session.peer)
    # THE WHOLE SHAPE, AS ASKED: no learned estimate raises or lowers a VM's
    # memory, which is the RAM its provider gave it.
    var resources = resourceVector(msg.resources.cpu, msg.resources.memory)
    resources.machineId =
      if msg.resources.machineId.len == 0: DefaultMachineId
      else: msg.resources.machineId
    var code = diagInvalidArgument
    var rejection = rejectInvalid
    var refusal = virtualMachineNameProblem(msg.name)
    # The name becomes the lease's label when no label is given ("vm NAME"),
    # so both must be UTF-8 (`label_text`).
    if refusal.len == 0:
      refusal = utf8Problem("a virtual machine name", msg.name)
    if refusal.len == 0:
      refusal = utf8Problem("a lease label", msg.label)
    if refusal.len == 0:
      refusal = daemon.virtualMachineNameTaken(owner, msg.name)
      if refusal.len > 0:
        rejection = rejectRefused
    if refusal.len == 0:
      var reason = ""
      if not daemon.possible(resources, owner, reason,
          daemon.sessionClass(msg.sessionId)):
        refusal = reason
        code = diagDenied
        rejection = rejectBudget
    var decision: LeaseDecision
    if refusal.len > 0:
      daemon.admission.noteRejected(rejection)
      decision = LeaseDecision(clientCandidateId: msg.clientCandidateId,
        leaseId: leaseId(0), kind: leaseDecisionDenied, resources: resources,
        diagnostic: diagnostic(code, refusal,
          if code == diagDenied: daemon.refusedByText() else: ""))
    else:
      let label = if msg.label.len > 0: msg.label else: "vm " & msg.name
      let queued = daemon.createQueuedLease(msg.sessionId,
        msg.clientCandidateId, label, "", resources, priorityNormal,
        leasePurposeWork)
      daemon.virtualMachines[queued.id.value] = VirtualMachineRow(
        leaseId: queued.id.value, name: msg.name, ownerKey: owner,
        shapeCpuMilli: resources.cpu.value,
        memoryBytes: resources.memory.value)
      discard daemon.tryPromoteQueued(
        defaultFlowControlLimits().maxLeaseDecisionsPerBatch)
      var row = daemon.leases[queued.id.value]
      if row.state == leaseStateGranted:
        row.delivered = true
        daemon.leases[queued.id.value] = row
        decision = row.leaseDecision(leaseDecisionGranted)
      else:
        decision = row.leaseDecision(leaseDecisionQueued)
    connection.sendResponse(rqLeaseDecisionBatch, frame.header.requestId,
      context.encodeDecisionsFor(LeaseDecisionBatchMessage(
        sessionId: msg.sessionId, decisions: @[decision])))
  of rqVirtualMachineStarted:
    var msg: VirtualMachineStartedMessage
    if not decodeVirtualMachineStarted(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid VirtualMachineStarted payload"))
      return
    var lease: LeaseRow
    if not daemon.requireOwnedLease(context, connection,
        frame.header.requestId, msg.sessionId, msg.leaseId, lease):
      return
    let problem = daemon.startVirtualMachine(msg.leaseId.value,
      msg.processId, msg.linkKind, msg.vsockCid)
    if problem.len > 0:
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, problem))
      return
    connection.sendResponse(rqVirtualMachineStartedAck,
      frame.header.requestId,
      encodeVirtualMachineStartedAck(VirtualMachineStartedAckMessage(
        sessionId: msg.sessionId, leaseId: msg.leaseId)))
  of rqMachineLink, rqMachineReport:
    # THE LINK IS NOT SPOKEN HERE. On the rendezvous socket the daemon could
    # only identify a guest by what it says; on the link transport the
    # hypervisor says it.
    connection.sendError(frame.header.requestId, diagnostic(
        diagInvalidArgument, "the host link is accepted only on the " &
        "virtual-machine link transport (runquotad --vm-link-vsock-port)"))
  of rqVirtualMachineStartedAck, rqMachineLinked:
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "that message is the daemon's answer, not a request"))
  of rqStatusRequest:
    connection.sendResponse(rqStatusResponse, frame.header.requestId,
        encodeStatus(daemon.status()))
  of rqReloadHostConfig:
    # NO AUTHORISATION BEYOND THE CONNECTION, on purpose: the request names
    # no values. The daemon re-reads the one file it was started with, and
    # reads it only when no account but an administrator or its own could
    # have changed it (`host_file_trust`), so the worst a client can do is
    # make the daemon enforce what the operator wrote down.
    if frame.payload.len != 0:
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "ReloadHostConfig carries no payload"))
      return
    try:
      let answer = daemon.reloadHostConfig(ownerKeyOf(context.peer))
      try:
        echo "runquotad: host configuration reloaded: " & reloadReport(answer)
        if daemon.config.hostConfigIgnored.len > 0:
          echo "runquotad: " & daemon.config.hostConfigIgnored
        for entry in daemon.config.hostConfigSkipped:
          echo "runquotad: " & entry.skippedText()
        if earlierHostConfigNotice().len > 0:
          echo "runquotad: " & earlierHostConfigNotice()
      except CatchableError:
        discard
      connection.sendResponse(rqHostConfigReloaded, frame.header.requestId,
          encodeHostConfigReloaded(answer))
    except HostConfigError as err:
      inc daemon.hostConfigReloadsRefused
      let message = "host configuration not reloaded, the budget in " &
        "force is unchanged: " & err.msg
      try:
        echo "runquotad: " & message
      except CatchableError:
        discard
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, message))
  of rqReleaseLostLease:
    var msg: ReleaseLostLeaseMessage
    if not decodeReleaseLostLease(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid ReleaseLostLease payload"))
      return
    connection.sendResponse(rqLostLeaseRelease, frame.header.requestId,
        encodeLostLeaseRelease(
          daemon.releaseLostLease(context.peer, msg.leaseId.value,
            msg.force)))
  of rqRetireDaemon:
    # AUTHORITY IS THE PEER'S CREDENTIALS, decided in `retirementAnswer`; a
    # refusal is an ANSWER rather than an error, so the client can tell "may
    # not" from "did not understand".
    var msg: RetireDaemonMessage
    if not decodeRetireDaemon(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid RetireDaemon payload"))
      return
    # The one reader of the digest. A request that arrives while it is still
    # being taken waits for it here, under the daemon lock; that is a
    # startup window, and answering without it would retire a daemon that
    # runs the very image the request names.
    if daemon.imageDigest.len == 0:
      daemon.imageDigest = awaitImageDigest()
    let answer = daemon.retirementAnswer(context.peer, msg, context.clientMinor)
    try:
      echo "runquotad: RetireDaemon from pid " & $context.peer.processId &
        (if msg.reason.len > 0: " (" & msg.reason & ")" else: "") & ": " &
        retirementWord(answer.decision) & ", " & answer.detail
      flushFile(stdout)
    except CatchableError:
      discard
    connection.sendResponse(rqDaemonRetirement, frame.header.requestId,
        encodeDaemonRetirement(answer))
  of rqDeclarePools:
    # ONLY FOR A SESSION THIS CONNECTION REGISTERED. A declaration is part of
    # the session's account of its own work and leaves with it, so it is
    # accepted on the connection that owns the session and nowhere else.
    var msg: DeclarePoolsMessage
    if not decodeDeclarePools(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid DeclarePools payload"))
      return
    var owned = false
    for id in context.sessionIds:
      if id.value == msg.sessionId.value:
        owned = true
    if not owned or not daemon.sessions.hasKey(msg.sessionId.value):
      connection.sendError(frame.header.requestId, diagnostic(
          diagInvalidArgument, "unknown session id"))
      return
    for pool in msg.pools:
      if pool.name.len == 0 or pool.units == 0:
        connection.sendError(frame.header.requestId, diagnostic(
            diagInvalidArgument, "a declared pool needs a name and a " &
            "capacity of at least 1",
            "pool " & (if pool.name.len > 0: pool.name else: "<empty>") &
            " = " & $pool.units))
        return
    connection.sendResponse(rqPoolsDeclared, frame.header.requestId,
        encodePoolsDeclared(daemon.declarePools(msg.sessionId, msg.pools)))
  of rqUpdateSessionGroup:
    var msg: UpdateSessionGroupMessage
    if not decodeUpdateSessionGroup(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid UpdateSessionGroup payload"))
      return
    var answer: SessionGroupUpdatedMessage
    var refusal: Diagnostic
    if daemon.updateSessionGroup(context.peer, msg, answer, refusal):
      connection.sendResponse(rqSessionGroupUpdated, frame.header.requestId,
          encodeSessionGroupUpdated(answer))
    else:
      connection.sendError(frame.header.requestId, refusal)
  of rqStatsQuery:
    # NEVER ANSWERED HERE. The shared frame loop sends every StatsQuery to
    # `handleStatsQuery`, off the daemon lock, before it takes the lock for
    # this proc: a stats answer reads the store, and every client's
    # admission would wait behind it here
    # (t_stats_answer_does_not_hold_admission). A frame that reaches this
    # arm was misrouted, and is told so rather than answered under the lock.
    connection.sendError(frame.header.requestId, diagnostic(diagInternal,
      "a stats query reached the daemon's locked handler; it is answered " &
      "off the lock only"))
  of rqExpectGrowth:
    var change: GrowthChange
    if daemon.planGrowth(connection, context, frame, change):
      daemon.applyGrowth(connection, frame, change,
        storeGrowth(daemon.estimateStore, change))
  of rqInspectionRequest:
    var msg: InspectionRequestMessage
    if not decodeInspectionRequest(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
          "invalid InspectionRequest payload"))
      return
    let json = daemon.inspectionJson(msg,
      viewerOf(context.peer, daemonOwnerId()))
    for part in inspectionAnswer(msg, json):
      connection.sendResponse(rqInspectionResponse, frame.header.requestId,
        encodeInspectionResponse(part))
  else:
    # A kind this daemon knows but does not accept from a client (a
    # response kind, or a second Hello). Not `UnsupportedMessage`, which is
    # for kinds the daemon does not know; the text differs so a log tells
    # the two apart.
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "unsupported RQSP message"))

proc drainBeforeAnswering(frame: RqspFrame) =
  ## THE READ PATH'S DRAIN, TAKEN BEFORE THE DAEMON-WIDE LOCK AND NEVER
  ## UNDER IT.
  ##
  ## A `stats` or sizing query must see what the daemon has already
  ## recorded, so the observation writer (and, for sizing, the ambient
  ## sampler) is drained first. That drain writes to SQLite and so waits for
  ## whoever holds the store's write lock -- above all the retention
  ## sweeper's delete, which can hold it for the length of a pass, and up to
  ## the 5-second busy timeout per queued batch. `flushObservationWriter`'s
  ## contract admits that wait only for "a reader who is already waiting for
  ## an answer".
  ##
  ## WHAT WAS WRONG. The stats and sizing answers drained inside
  ## `handleRequest`, which the connection worker runs under
  ## `sharedDaemon.lock`. The reader's wait on the prune was therefore EVERY
  ## client's wait: no lease was granted, released or recorded until the
  ## pass committed -- the outcome the sweeper's own thread and store handle
  ## exist to prevent, reached indirectly. A prune must not hold the write
  ## path, directly or through a request handler.
  ##
  ## WHY HERE IS ENOUGH. Every row this connection's own earlier requests
  ## queued was queued before this frame was read, so a drain at this point
  ## still makes the answer include them. Rows another connection queues
  ## after this drain may be missing from the answer; the old in-lock drain
  ## would have included those queued before this request took the lock.
  ## Nothing orders another connection's rows against this query, so no
  ## caller can have relied on that.
  ##
  ## A frame of either kind is drained for before it is decoded, so a
  ## malformed or refused query also pays for a drain. That cost falls on
  ## its sender alone, and it is counted in `synchronous_drains`.
  ##
  ## Both drains are safe on any thread without the daemon lock: the writer
  ## and the sampler guard their own queues, and the aggregate publisher
  ## already calls `flushObservationWriter` from its own thread, unlocked.
  case frame.header.messageKind
  of rqStatsQuery:
    flushObservationWriter()
  of rqQuerySizing:
    flushObservationWriter()
    flushAmbientSamples()
  else:
    discard

type
  SharedDaemon = object
    lock: Lock
    daemon: RunQuotaDaemon
    leaseUseLock: Lock
      ## One reading of what the leases use at a time (`readLeaseUse`). Taken
      ## before `lock`, never inside it.
    fleetLock: Lock
      ## Serializes what the fleet does to the store OUTSIDE `lock`: the
      ## journal plans applied, and `ExportSince` (which sweeps the spool's
      ## unfinished files, so two at once would delete each other's).
      ## Never taken while `lock` is held, nor `lock` while it is.
    growthLock: Lock
      ## Serializes growth declarations over their check, their store write
      ## and their entry into force, the middle one OUTSIDE `lock`: without
      ## it two could take the last free place. Only changes of
      ## declarations take it, always before `lock`, never while holding it.
    fleetPlanSerial: int64
      ## Under `lock`: the serial of the latest journal plan decided.
    fleetSpoolReady: string
      ## Under `fleetLock`: the spool this process has prepared
      ## (`prepareFleetSpool`), so it is proven once, before the first
      ## export, and not set aside again by every later one.
    fleetAppliedSerial: int64
      ## Under `fleetLock`: the serial of the latest plan applied. A plan
      ## decided earlier but applied later (two reloads racing to apply) is
      ## skipped, so the journal always ends as the last decision said.

  QueuedConnection = object
    accepted: AcceptedConnection
    socketClass: string
      ## The class of the socket it was accepted on, "" for the shared one.

  ConnectionQueue = object
    lock: Lock
    ready: Cond
    stopping: bool
    items: seq[QueuedConnection]
    idleWorkers: int
      ## Workers waiting in `dequeueConnection` for a connection to serve. A
      ## worker that has been signalled stays counted here until it wakes and
      ## takes one, so `items.len >= idleWorkers` means every idle worker
      ## already has a queued connection waiting for it.
    workers: seq[ptr Thread[void]]
      ## Every worker started, so the shutdown can join them all. Each
      ## `Thread` is allocated on its own and never moved: Nim's thread
      ## wrapper keeps the object's address for the thread's whole life, so
      ## they cannot live in a seq that grows.
    served: seq[int]
      ## POSIX: the descriptor of every connection a worker is serving, so
      ## the shutdown can end them (`endServedConnections`). A worker adds
      ## its descriptor before it reads the first frame and removes it
      ## BEFORE it closes it, both under `lock`, so the shutdown never acts
      ## on a descriptor number the process has since reused.
    endingServed: bool
      ## Set by `endServedConnections`: a connection a worker takes up
      ## after it is ended at once rather than served.

var sharedDaemon: SharedDaemon

proc retryOwnerRead() =
  ## READS THE OWNER TABLE AGAIN, OFF THE DAEMON LOCK, when the first read
  ## failed (``owners.unread``). Asked for by every request a connection
  ## makes, Hello included; the ledger grants at most one read per
  ## ``ownerReadRetryMillis`` and one at a time (``retryDue``), so no client
  ## can make the daemon read without end. The lock is held only to claim
  ## the read and to fold its result back, never for the read itself: no
  ## lease decision waits behind it.
  if not ownerLedgerUnread.load:
    return
  var handle: ObservationStore = nil
  acquire(sharedDaemon.lock)
  try:
    let now = monoMillis()
    if sharedDaemon.daemon.observationStore.captureEnabled and
        sharedDaemon.daemon.owners.retryDue(now, ownerReadRetryMillis()):
      sharedDaemon.daemon.owners.beginRetry(now)
      handle = sharedDaemon.daemon.observationStore.declarationHandle()
  finally:
    release(sharedDaemon.lock)
  if handle.isNil:
    return
  # THE CLAIM IS ALWAYS GIVEN BACK: a read that raised is a failed read, and
  # ``finishRetry`` runs whatever happened, so ``readInFlight`` cannot stay
  # set and stop every later retry.
  var read = UsersRead(ok: false, failure: rfUnreadable, error: "")
  try:
    read = handle.readUsersChecked()
  except CatchableError as error:
    read = UsersRead(ok: false, failure: rfUnreadable, error: error.msg)
  finally:
    if not read.ok:
      stderr.writeLine("runquotad: observation store: the owner table " &
        "still cannot be read (" & $read.failure & "): " & read.error)
    acquire(sharedDaemon.lock)
    try:
      # WHAT THE READ'S OWN HANDLE LEARNED GOES BACK TO THE DAEMON'S STORE,
      # as for every answer read off the lock (``foldAnswerHandle``): its
      # failed reads and the kind of its latest, so status says healthy
      # again after a read that worked, and not before.
      sharedDaemon.daemon.foldAnswerHandle(handle, true, "")
      sharedDaemon.daemon.owners.finishRetry(read)
      if sharedDaemon.daemon.owners.refusedPrincipals.len > 0:
        ownerPrincipalsRefused.store(true)
      if read.ok:
        ownerLedgerUnread.store(false)
        # Every owner seen meanwhile and not refused is owed its row now.
        for ownerId in sharedDaemon.daemon.owners.unrecorded():
          sharedDaemon.daemon.recordOwedOwner(ownerId)
    finally:
      release(sharedDaemon.lock)
var connectionQueue: ConnectionQueue

# ---------------------------------------------------------------------------
# The aggregate publication thread.
#
# HERE RATHER THAN BESIDE `markAggregateDirty` because publishing needs the
# publisher, and the publisher lives in `sharedDaemon` — which is declared
# above this line and below that one.
#
# TWO LOCKS, NEVER HELD TOGETHER, and the order they would have to be taken
# in is why. `markAggregateDirty` runs on a connection worker, which is
# already holding `sharedDaemon.lock`, and takes `publicationLock` inside
# it. So this thread must never take `sharedDaemon.lock` while holding
# `publicationLock`. It does not: the pending list is swapped out and the
# lock released before anything else happens, and each publication takes
# the daemon lock on its own.
#
# THE EXPENSIVE PART IS OUTSIDE BOTH LOCKS. `flushObservationWriter` and
# `estimateForAt` read and write the store; holding the daemon-wide lock
# across either of them is what the old code did, and it stalled every other
# connection worker for the duration.
# ---------------------------------------------------------------------------

proc publishDirtyAggregates() {.gcsafe.} =
  {.cast(gcsafe).}:
    # THE KEYS COME BACK AS THIS THREAD'S OWN STRINGS. `takePendingKeys`
    # copies them out of process-owned storage, so what is freed at the end
    # of this proc was allocated here; see the note beside `publicationPending`.
    let keys = takePendingKeys()
    if keys.len == 0:
      return
    # THE FLUSH, ON THE RIGHT THREAD. `flushObservationWriter`'s contract
    # is "the path of somebody who has just asked a question and is waiting
    # for the answer anyway" — this thread is exactly that and no client is
    # behind it. Once per batch and not once per key, because a flush now
    # means every row queued before it is COMMITTED, so a second would have
    # nothing left to wait for.
    #
    # THIS COMMENT USED TO READ "one drain writes every queued row, so a
    # second would find nothing", and that was the defect. This thread was
    # never the only drainer: `drainOnce` swaps the queues under
    # `writerLock` and writes them to SQLite outside it, so the writer's own
    # thread leaves a window in which the queue is empty and the rows are
    # unwritten. A flush landing in it returned at once, the aggregate below
    # was computed over a row that had not committed, and the wrong figure
    # was PERMANENT: the key is consumed by the drain that published it and
    # nothing re-dirties it. The wait that closes the window lives in
    # `flushObservationWriter`; see the contract there.
    flushObservationWriter()
    var storePath = ""
    var hostId = ""
    var hardwareId = none(string)
    acquire(sharedDaemon.lock)
    try:
      storePath = sharedDaemon.daemon.observationStore.path
      hostId = sharedDaemon.daemon.observationHostId
      if sharedDaemon.daemon.observationHardwareId.len > 0:
        hardwareId = some(sharedDaemon.daemon.observationHardwareId)
    finally:
      release(sharedDaemon.lock)
    for key in keys:
      let payload = aggregatePayload(storePath, key, hostId, hardwareId)
      acquire(sharedDaemon.lock)
      try:
        discard sharedDaemon.daemon.statsPublisher.publishEstimate(key, payload)
        inc publicationsCompleted
      finally:
        release(sharedDaemon.lock)

proc publicationMain() {.thread, gcsafe.} =
  ## A FAILURE HERE MUST NOT TAKE THE HOST'S LEASE AUTHORITY WITH IT, for
  ## the reason `connectionWorker` gives at length: an unhandled exception
  ## on a Nim thread ends the process, and this one is host-wide. A
  ## publication that cannot be computed leaves the table one run stale,
  ## which is a condition the readers already tolerate by specification.
  while true:
    sleep(PublicationIntervalMillis)
    try:
      publishDirtyAggregates()
    except CatchableError:
      discard
    var stopping = false
    {.cast(gcsafe).}:
      acquire(publicationLock)
      try:
        stopping = publicationStop
      finally:
        release(publicationLock)
    if stopping:
      # THE LAST KEYS ARE STILL PUBLISHED. Without this drain a key whose
      # final execution landed in the last interval would be absent from
      # the table for as long as the segment outlives the daemon — and a
      # stale table is specified to be readable, so it would be read.
      try:
        publishDirtyAggregates()
      except CatchableError:
        discard
      break

proc startAggregatePublisher() =
  acquire(publicationLock)
  try:
    if publicationActive:
      return
    publicationStop = false
    publicationActive = true
  finally:
    release(publicationLock)
  createThread(publicationThread, publicationMain)

proc stopAggregatePublisher() =
  var running = false
  acquire(publicationLock)
  try:
    running = publicationActive
    publicationStop = true
  finally:
    release(publicationLock)
  if not running:
    return
  joinThread(publicationThread)
  acquire(publicationLock)
  try:
    publicationActive = false
  finally:
    release(publicationLock)

# ---------------------------------------------------------------------------
# The capacity text file writer (`runquotad --metrics-textfile`).
#
# OFF THE ADMISSION PATH. Nothing a request does waits for this thread. It
# takes the daemon lock only to copy what the figures are computed from
# (`capacityCopy`: one walk of the lease table and of the group ledger, no
# I/O, no change to daemon-owned memory); computing the figures, rendering
# the text and writing and renaming the file happen after the lock is
# released, so a slow or full file system delays the file, never a lease.
#
# Its own state is behind `metricsLock`, which is never held together with
# the daemon lock.
# ---------------------------------------------------------------------------

var
  metricsLock: Lock
  metricsThread: Thread[void]
  metricsStop = false
  metricsActive = false

initLock(metricsLock)

const MetricsStopPollMillis = 100
  ## The longest the writer sleeps at once, so a shutdown never waits a
  ## whole interval for it.

proc writeCapacityTextfile() {.gcsafe.} =
  {.cast(gcsafe).}:
    var path = ""
    var copy: CapacityCopy
    acquire(sharedDaemon.lock)
    try:
      path = sharedDaemon.daemon.config.metricsTextfilePath
      copy = sharedDaemon.daemon.capacityCopy()
    finally:
      release(sharedDaemon.lock)
    if path.len == 0:
      return
    let failure = writeTextfileAtomically(path,
      expositionText(capacitySnapshot(copy)))
    if failure.len == 0:
      metricsWrites.atomicInc()
    else:
      metricsFailures.atomicInc()
    setMetricsError(failure)

proc metricsWriterMain() {.thread, gcsafe.} =
  ## A FAILURE HERE MUST NOT TAKE THE HOST'S LEASE AUTHORITY WITH IT, as
  ## for the publication thread: an unhandled exception on a Nim thread ends
  ## the process. The first file is written at once, so a scrape soon after
  ## start finds one.
  var interval = DefaultMetricsIntervalMillis
  {.cast(gcsafe).}:
    acquire(sharedDaemon.lock)
    try:
      interval = max(1, sharedDaemon.daemon.config.metricsIntervalMillis)
    finally:
      release(sharedDaemon.lock)
  var nextAt = monoMillis()
  while true:
    var stopping = false
    {.cast(gcsafe).}:
      acquire(metricsLock)
      try:
        stopping = metricsStop
      finally:
        release(metricsLock)
    if stopping:
      break
    let now = monoMillis()
    if now >= nextAt:
      try:
        writeCapacityTextfile()
      except CatchableError as err:
        {.cast(gcsafe).}:
          metricsFailures.atomicInc()
          setMetricsError("metrics text file not written: " & err.msg)
      # From the planned time, so the cadence does not drift by the time
      # each write takes; a writer that fell behind skips ahead instead of
      # writing back to back.
      nextAt += int64(interval)
      if nextAt <= monoMillis():
        nextAt = monoMillis() + int64(interval)
    sleep(int(max(1'i64, min(int64(MetricsStopPollMillis),
      nextAt - monoMillis()))))

when defined(linux):
  var
    leaseCpuThread: Thread[void]
    leaseCpuStop: Atomic[bool]
    leaseCpuActive = false
      ## Set and read by the thread that starts and stops the daemon only.

  proc readLeaseCpu*(shared: var RunQuotaDaemon; lock: var Lock) =
    ## One reading of every running lease's CPU time. THE FILES ARE READ
    ## WITHOUT THE LOCK: a large process tree must not hold up admission.
    var sources: seq[LeaseUseSource]
    var procRoot, cgroupFs = ""
    withLock lock:
      sources = shared.leaseUseSources()
      procRoot = shared.memoryProcRoot
      cgroupFs = shared.memoryCgroupFs
    var totals: seq[(LeaseUseSource, CpuReading)]
    for source in sources:
      if leaseCpuStop.load():
        return
      let look = source.look(procRoot, cgroupFs)
      if look.cpuMicros.isSome:
        totals.add((source, CpuReading(atMillis: monoMillis(),
          cpuMicros: look.cpuMicros.get(), whole: look.whole)))
    withLock lock:
      var kept = initTable[uint64, LeaseCpuWindow]()
      for (source, reading) in totals:
        var window = shared.leaseCpuWindows.getOrDefault(source.leaseId)
        if not window.source.sameTree(source):
          window = LeaseCpuWindow(source: source)
        window.readings.note(reading)
        kept[source.leaseId] = window
      # Leases that ended, or could not be read, start again.
      shared.leaseCpuWindows = kept

  proc leaseCpuMain() {.thread, gcsafe.} =
    ## A failure here must not end the host's lease authority, as for the
    ## metrics writer.
    var nextAt = monoMillis()
    while not leaseCpuStop.load():
      if monoMillis() >= nextAt:
        {.cast(gcsafe).}:
          try:
            readLeaseCpu(sharedDaemon.daemon, sharedDaemon.lock)
          except CatchableError:
            discard
        nextAt = monoMillis() + LeaseCpuCadenceMillis
      sleep(MetricsStopPollMillis)

proc startLeaseCpuReader(config: DaemonConfig) =
  when defined(linux):
    if config.leaseCpuOn and not leaseCpuActive:
      leaseCpuStop.store(false)
      leaseCpuActive = true
      createThread(leaseCpuThread, leaseCpuMain)

proc stopLeaseCpuReader() =
  ## Before the daemon's lock is taken for good: the reader takes it.
  when defined(linux):
    if leaseCpuActive:
      leaseCpuStop.store(true)
      joinThread(leaseCpuThread)
      leaseCpuActive = false

proc startMetricsWriter(config: DaemonConfig) =
  if config.metricsTextfilePath.len == 0:
    return
  acquire(metricsLock)
  try:
    if metricsActive:
      return
    metricsStop = false
    metricsActive = true
  finally:
    release(metricsLock)
  createThread(metricsThread, metricsWriterMain)

proc stopMetricsWriter() =
  var running = false
  acquire(metricsLock)
  try:
    running = metricsActive
    metricsStop = true
  finally:
    release(metricsLock)
  if not running:
    return
  joinThread(metricsThread)
  acquire(metricsLock)
  try:
    metricsActive = false
  finally:
    release(metricsLock)

# ---------------------------------------------------------------------------
# The connection workers: one per open connection, started on demand.
#
# WHAT WAS WRONG. A worker serves one connection for that connection's whole
# life (`handleSharedConnection` reads frames until EOF), and the pool was a
# fixed `max(4, min(32, countProcessors()))`. The accept loop admitted and
# queued every connection whether or not a worker was free. Every `repro`
# invocation holds a connection to the per-user daemon for its whole run (an
# adopted daemon is held, so it cannot retire under a running build), so a host with as many
# concurrent invocations as the pool had workers left the next client's
# `Hello` queued and never read. It blocked at 0 s CPU until something outside
# timed it out. Being admitted, the queued connection was also counted as
# open, so a retiring daemon could never reach zero connections and go.
#
# WHAT IT IS NOW. `connectionWorkerCount()` workers are started with the
# daemon, as before, so a burst of short connections pays no thread start.
# Beyond them, a connection queued while no worker is idle starts a worker of
# its own (`enqueueConnection`). A worker whose connection ends goes back to
# waiting and serves the next one, so the pool settles at the largest number
# of connections that were ever open at once. The bound on that number is the
# one connections already had: the process's descriptor limit, at which
# `accept` itself fails.
#
# A WORKER THAT CANNOT BE STARTED REFUSES ONE CONNECTION, never all of them.
# `enqueueConnection` answers false, and the accept loop closes that
# connection, undoes its admission and counts it as a failed connection with
# the reason. Its client sees the daemon close the connection, an error it
# reports, instead of waiting for an answer that will never come.
# ---------------------------------------------------------------------------

proc connectionWorkerCount(): int =
  ## The workers started with the daemon. More start as connections need
  ## them; see the section above.
  max(4, min(32, countProcessors()))

proc connectionWorker() {.thread, gcsafe.}
  ## Defined below, beside `handleSharedConnection`, which it runs.

proc initConnectionQueue() =
  initLock(connectionQueue.lock)
  initCond(connectionQueue.ready)
  connectionQueue.stopping = false
  connectionQueue.items = @[]
  connectionQueue.idleWorkers = 0
  connectionQueue.workers = @[]

proc deinitConnectionQueue() =
  deinitCond(connectionQueue.ready)
  deinitLock(connectionQueue.lock)

proc startConnectionWorkerLocked(failure: var string): bool =
  ## Starts one more connection worker. The caller holds
  ## `connectionQueue.lock`: the new thread's first act is to take that lock
  ## in `dequeueConnection`, so it simply waits until the caller is done. On
  ## failure, `failure` says why and nothing is left allocated.
  let worker = cast[ptr Thread[void]](allocShared0(sizeof(Thread[void])))
  try:
    createThread(worker[], connectionWorker)
  except ResourceExhaustedError as error:
    deallocShared(worker)
    failure = "cannot start a connection worker: " & error.msg
    return false
  connectionQueue.workers.add(worker)
  true

proc startConnectionWorkers(count: int): int =
  ## Starts the workers the daemon begins with; returns how many started.
  ## Called by `serve` before the accept loop exists.
  acquire(connectionQueue.lock)
  try:
    var failure = ""
    for _ in 0 ..< count:
      if not startConnectionWorkerLocked(failure):
        echo "runquotad: " & failure
        flushFile(stdout)
        break
      inc result
  finally:
    release(connectionQueue.lock)

proc enqueueConnection(accepted: AcceptedConnection; socketClass: string;
                       failure: var string): bool =
  ## Hands an admitted connection to a worker: an idle one when there is one,
  ## otherwise one started for it. False, with `failure` set, when it cannot
  ## be served: no worker could be started, or the daemon is stopping. The
  ## caller then closes the connection and undoes its admission. It is never
  ## left queued with nobody to read it.
  acquire(connectionQueue.lock)
  try:
    if connectionQueue.stopping:
      failure = "the daemon is stopping"
      return false
    # Every idle worker is already spoken for by a queued connection, so
    # this one needs a worker of its own. A worker started here may find that
    # an idle one served the connection first; it then waits for the next.
    # One spare worker is cheap, and a connection nobody reads is a hang.
    if connectionQueue.items.len >= connectionQueue.idleWorkers:
      if not startConnectionWorkerLocked(failure):
        return false
    connectionQueue.items.add(QueuedConnection(accepted: accepted,
      socketClass: socketClass))
    signal(connectionQueue.ready)
    true
  finally:
    release(connectionQueue.lock)

proc dequeueConnection(accepted: var QueuedConnection): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    acquire(connectionQueue.lock)
    try:
      inc connectionQueue.idleWorkers
      while connectionQueue.items.len == 0 and not connectionQueue.stopping:
        wait(connectionQueue.ready, connectionQueue.lock)
      dec connectionQueue.idleWorkers
      if connectionQueue.items.len > 0:
        accepted = connectionQueue.items[0]
        connectionQueue.items.delete(0)
        result = true
    finally:
      release(connectionQueue.lock)

proc stopConnectionQueue() =
  acquire(connectionQueue.lock)
  try:
    connectionQueue.stopping = true
    broadcast(connectionQueue.ready)
  finally:
    release(connectionQueue.lock)

proc servedDescriptor(accepted: AcceptedConnection): int =
  ## The descriptor `endServedConnections` acts on, or -1 when there is
  ## none it can end (a named pipe; see that proc).
  when defined(posix):
    if accepted.kind == endpointUnixSocket and
        accepted.handle != osInvalidSocket:
      return int(accepted.handle)
  -1

proc beginServing(accepted: AcceptedConnection) =
  ## A worker is about to serve `accepted`: record it, so the shutdown can
  ## end it. A connection taken up after the shutdown began to end them is
  ## ended here at once, so its first read sees end of input.
  let fd = servedDescriptor(accepted)
  if fd < 0:
    return
  acquire(connectionQueue.lock)
  try:
    connectionQueue.served.add(fd)
    when defined(posix):
      if connectionQueue.endingServed:
        discard posix.shutdown(SocketHandle(fd), SHUT_RDWR)
  finally:
    release(connectionQueue.lock)

proc stopServing(fd: int) =
  ## The worker is done with `fd` and is about to close it. MUST come before
  ## the close: once closed, the number may be reused by anything else in
  ## the process, and `endServedConnections` must not shut that down.
  if fd < 0:
    return
  acquire(connectionQueue.lock)
  try:
    let at = connectionQueue.served.find(fd)
    if at >= 0:
      connectionQueue.served.del(at)
  finally:
    release(connectionQueue.lock)

proc closeServed(connection: var LocalConnection) =
  ## Close a connection a worker served, forgetting it first.
  when defined(posix):
    if connection.kind == endpointUnixSocket and connection.socket != nil:
      stopServing(int(connection.socket.getFd()))
  connection.close()

proc endServedConnections(): int =
  ## THE SHUTDOWN DOES NOT WAIT FOR ITS CLIENTS. Ends every connection a
  ## worker is serving and returns how many, so `joinConnectionWorkers`
  ## can join them.
  ##
  ## Without this, the join waited for each client to hang up, and a
  ## `runquota run` holds its connection for as long as its command runs:
  ## on a busy host SIGTERM waited for the longest build, and systemd
  ## SIGKILLed the daemon at its stop timeout (90 s) -- skipping everything
  ## below, on four of eight fleet hosts at every deploy.
  ##
  ## `shutdown(2)` rather than `close(2)`: the worker still owns the
  ## descriptor and closes it itself. Its blocked read returns end of
  ## input, it leaves its loop, and `cleanupConnection` treats each session
  ## as lost exactly as when a client goes away: a running lease becomes
  ## supervisor-lost and stays in the lease file for the next daemon to
  ## charge. The client's next request fails with a closed connection.
  ##
  ## POSIX only. A Windows worker is blocked in a synchronous `ReadFile` on
  ## its pipe, which this cannot end; the SCM stop keeps waiting for its
  ## pipe clients until that is built and verified on a Windows host.
  acquire(connectionQueue.lock)
  try:
    connectionQueue.endingServed = true
    when defined(posix):
      for fd in connectionQueue.served:
        if posix.shutdown(SocketHandle(fd), SHUT_RDWR) == 0:
          inc result
  finally:
    release(connectionQueue.lock)

proc joinConnectionWorkers() =
  ## Joins every worker ever started and frees its `Thread`. After
  ## `stopConnectionQueue`, which stops any more from starting: the list is
  ## final once `stopping` is set, so it is copied out under the lock and
  ## joined outside it (a worker finishing its connection takes the lock).
  var workers: seq[ptr Thread[void]]
  acquire(connectionQueue.lock)
  try:
    workers = connectionQueue.workers
    connectionQueue.workers = @[]
  finally:
    release(connectionQueue.lock)
  for worker in workers:
    joinThread(worker[])
    deallocShared(worker)

proc noteConnectionFailure(message: string) {.gcsafe.} =
  ## THE ONE PLACE A FAILED CONNECTION IS COUNTED.
  ##
  ## `connections_failed` used to be incremented only from `except
  ## CatchableError` arms, so it counted connections whose handling RAISED and
  ## nothing else. That is not the population the counter is for, and its own
  ## documentation already said so: "a non-zero value with a healthy lease
  ## count is usually peers that connect and vanish". A peer that connects and
  ## drops before sending `Hello` provokes NO exception at all -- the accept
  ## succeeds, the first `receiveFrame` reports end of input, and the handler
  ## returns normally -- so fifty of them left the counter reading zero and an
  ## operator with no way to see a connection path that was failing.
  ##
  ## The population is therefore stated positively, and WIDER THAN A
  ## CONNECTION. Three things reach here:
  ##
  ## * a connection that ended WITHOUT EVER COMPLETING A HELLO -- it never
  ##   became a session and was never served, whether it vanished, spoke
  ##   nonsense, or was refused;
  ## * a connection whose handling RAISED, anywhere in its lifetime. The
  ##   worker's `except` arm below does not draw the line at `Hello` and
  ##   never did: it wraps the whole of `handleSharedConnection`, so a raise
  ##   out of `localConnection()`, out of the FIRST
  ##   `receiveFrameOrDiagnostic`, or out of `handleHello` itself lands there
  ##   too, and each of those is before Hello completes;
  ## * an `accept` that FAILED, from `serve`'s loop -- a connection this
  ##   daemon never got as far as having, counted because a listener that has
  ##   stopped accepting is the same operator-visible fault by another route.
  ##
  ## What is NOT in it is a connection that was served and closed normally,
  ## which is the distinction the counter exists to draw.
  ##
  ## SAID ONCE, THEN COUNTED, which is why this is a proc rather than four
  ## copies of it. A daemon whose connections are failing is something an
  ## operator must be able to see, but a client that can provoke one failure
  ## can provoke a million, and an unbounded log is the same denial of service
  ## by another route. The first is printed with its reason; the rest are
  ## readable as `connections_failed` through the status subject.
  {.cast(gcsafe).}:
    acquire(sharedDaemon.lock)
    try:
      inc sharedDaemon.daemon.connectionsFailed
      if sharedDaemon.daemon.connectionsFailed == 1'u64:
        echo message &
          " (this is counted as connections_failed and not printed again)"
        flushFile(stdout)
    finally:
      release(sharedDaemon.lock)

# ---------------------------------------------------------------------------
# The host link listener (Linux, vsock)
#
# ONE THREAD, every link on one `poll`: links are few (one per running VM),
# each sends a handful of bytes when its guest's grants change, and a thread
# per link would let a guest that opens connections without end cost the
# host a thread each. Links are bounded (`MaxVmLinks`) and so is every frame
# (`MaxLinkFrameBytes`). The daemon lock is taken per frame, never across
# I/O; the one write (`MachineLinked`) happens after it is released.
# ---------------------------------------------------------------------------

const
  MaxVmLinks = 256
  VmLinkHandshakeMillis = 5000'i64
    ## How long an accepted link may take to attach (`MachineLink`). A guest
    ## sends it as soon as it connects; a connection that does not -- silent,
    ## or trickling bytes -- is closed when this runs out, so it cannot hold
    ## one of the `MaxVmLinks` slots for ever. An attached link has no
    ## deadline.

when defined(linux):
  type
    VmLinkConnection = object
      fd: cint
      cid: uint32
      linkId: uint64
      acceptedAtMillis: int64
        ## When it was accepted: the handshake deadline runs from here.
      leaseId: uint64
        ## The VM the link is attached to; 0 until `MachineLink` succeeded.
      buffer: string
    VmLinkAccept = proc (listener: cint; peerCid: var uint32): cint {.
      nimcall, gcsafe.}

  var
    vmLinkAccept: VmLinkAccept = vsockAccept
      ## How the listener accepts a link and learns its peer's CID. Only a
      ## test replaces it, to drive this loop without a hypervisor.
    vmLinkHandshakeMillis = VmLinkHandshakeMillis
    vmLinkThread: Thread[void]
    vmLinkRunning = false
    vmLinkListenFd = cint(-1)
    vmLinkWakeReadFd = cint(-1)
    vmLinkStopFlag: Atomic[bool]

  proc closeVmLink(conn: var VmLinkConnection) =
    if conn.leaseId != 0'u64:
      acquire(sharedDaemon.lock)
      try:
        sharedDaemon.daemon.detachVmLink(conn.linkId, conn.leaseId)
      finally:
        release(sharedDaemon.lock)
    discard posix.close(conn.fd)
    conn.fd = -1

  proc countUnattachedLinkRefused() =
    ## A link whose first frame is wrong, malformed or too large never came
    ## to be: counted in `links_refused`, before the listener closes it.
    acquire(sharedDaemon.lock)
    inc sharedDaemon.daemon.vmLinksRefused
    release(sharedDaemon.lock)

  proc serveVmLinkFrame(conn: var VmLinkConnection; frame: RqspFrame): bool =
    ## One frame of a link; false ends the link.
    if conn.leaseId == 0'u64:
      if frame.header.messageKind != rqMachineLink:
        countUnattachedLinkRefused()
        return false
      var msg: MachineLinkMessage
      var answer: MachineLinkedMessage
      if not decodeMachineLink(frame.payload, msg):
        answer = MachineLinkedMessage(accepted: false, diagnostic: diagnostic(
          diagProtocol, "invalid MachineLink payload"))
        acquire(sharedDaemon.lock)
        inc sharedDaemon.daemon.vmLinksRefused
        release(sharedDaemon.lock)
      else:
        acquire(sharedDaemon.lock)
        try:
          answer = sharedDaemon.daemon.attachVmLink(conn.linkId, conn.cid,
            msg, conn.leaseId)
        finally:
          release(sharedDaemon.lock)
      let reply = encodeFrame(rqMachineLinked, FrameFlagResponse,
        frame.header.requestId, encodeMachineLinked(answer))
      if not writeAllFd(conn.fd, reply, 1000):
        return false
      return answer.accepted
    if frame.header.messageKind != rqMachineReport:
      return false
    var msg: MachineReportMessage
    if not decodeMachineReport(frame.payload, msg):
      acquire(sharedDaemon.lock)
      inc sharedDaemon.daemon.vmReportsRefused
      release(sharedDaemon.lock)
      return false
    acquire(sharedDaemon.lock)
    try:
      result = sharedDaemon.daemon.applyVmReport(conn.linkId, conn.leaseId, msg)
    finally:
      release(sharedDaemon.lock)

  proc readVmLink(conn: var VmLinkConnection): bool =
    ## Read what the link has, and serve every whole frame in it. False ends
    ## the link: closed, malformed, oversized, or refused.
    var chunk: array[1024, char]
    let n = posix.read(conn.fd, addr chunk[0], chunk.len)
    if n == 0:
      return false
    if n < 0:
      let errno = osLastError().int32
      return errno == EAGAIN or errno == EWOULDBLOCK or errno == EINTR
    for i in 0 ..< n:
      conn.buffer.add(chunk[i])
    while conn.buffer.len >= int(RqspHeaderLen):
      var header: FrameHeader
      var kindRaw: uint16
      var kindKnown: bool
      if not decodeFrameHeaderRaw(conn.buffer[0 ..< int(RqspHeaderLen)],
          header, kindRaw, kindKnown) or not kindKnown:
        if conn.leaseId == 0'u64: countUnattachedLinkRefused()
        return false
      let total = int(RqspHeaderLen) + int(header.payloadLen)
      if total > MaxLinkFrameBytes:
        if conn.leaseId == 0'u64: countUnattachedLinkRefused()
        return false
      if conn.buffer.len < total:
        break
      let frame = RqspFrame(header: header,
        payload: conn.buffer[int(RqspHeaderLen) ..< total])
      conn.buffer = conn.buffer[total .. ^1]
      if not conn.serveVmLinkFrame(frame):
        return false
    true

  proc vmLinkListenerMain() {.thread.} =
    {.cast(gcsafe).}:
      var links: seq[VmLinkConnection] = @[]
      while not vmLinkStopFlag.load():
        var fds = newSeq[TPollfd](2 + links.len)
        fds[0] = TPollfd(fd: vmLinkListenFd, events: POLLIN)
        fds[1] = TPollfd(fd: vmLinkWakeReadFd, events: POLLIN)
        # Wake no later than the first unattached link's deadline.
        var timeout = -1
        let started = monoMillis()
        for i, link in links:
          fds[2 + i] = TPollfd(fd: link.fd, events: POLLIN)
          if link.leaseId == 0'u64:
            let left = max(0'i64,
              link.acceptedAtMillis + vmLinkHandshakeMillis - started)
            if timeout < 0 or left < int64(timeout):
              timeout = int(left)
        if poll(addr fds[0], Tnfds(fds.len), cint(timeout)) < 0:
          if osLastError().int32 == EINTR: continue
          break
        if vmLinkStopFlag.load():
          break
        var keep = newSeq[bool](links.len)
        for i in 0 ..< links.len:
          keep[i] = true
        if (fds[1].revents and POLLIN) != 0:
          var drain: array[64, char]
          while posix.read(vmLinkWakeReadFd, addr drain[0], drain.len) > 0:
            discard
          # A VM was forgotten or its link replaced: close the links that no
          # longer own their VM.
          acquire(sharedDaemon.lock)
          try:
            for i, link in links:
              if link.leaseId != 0'u64 and
                  not sharedDaemon.daemon.vmLinkStillAttached(link.linkId,
                    link.leaseId):
                keep[i] = false
          finally:
            release(sharedDaemon.lock)
        for i in 0 ..< links.len:
          if keep[i] and (fds[2 + i].revents and
              (POLLIN or POLLHUP or POLLERR)) != 0:
            keep[i] = links[i].readVmLink()
        # A link still unattached at its deadline is closed: whatever it
        # sent, it did not link, and it must not keep a slot.
        let now = monoMillis()
        var timedOut = 0'u64
        for i in 0 ..< links.len:
          if keep[i] and links[i].leaseId == 0'u64 and
              now >= links[i].acceptedAtMillis + vmLinkHandshakeMillis:
            keep[i] = false
            inc timedOut
        if timedOut > 0'u64:
          acquire(sharedDaemon.lock)
          sharedDaemon.daemon.vmLinksTimedOut += timedOut
          release(sharedDaemon.lock)
        var remaining: seq[VmLinkConnection] = @[]
        for i in 0 ..< links.len:
          if keep[i]:
            remaining.add(links[i])
          else:
            var gone = links[i]
            gone.closeVmLink()
        links = remaining
        if (fds[0].revents and POLLIN) != 0:
          var cid = 0'u32
          let fd = vmLinkAccept(vmLinkListenFd, cid)
          if fd >= 0:
            if links.len >= MaxVmLinks:
              # Counted before it is closed, as a timed-out link is: whoever
              # sees the close then finds it in `links_refused`.
              acquire(sharedDaemon.lock)
              inc sharedDaemon.daemon.vmLinksRefused
              release(sharedDaemon.lock)
              discard posix.close(fd)
            else:
              setNonBlocking(fd)
              acquire(sharedDaemon.lock)
              inc sharedDaemon.daemon.nextLinkId
              let linkId = sharedDaemon.daemon.nextLinkId
              release(sharedDaemon.lock)
              links.add(VmLinkConnection(fd: fd, cid: cid, linkId: linkId,
                acceptedAtMillis: monoMillis()))
      for link in links.mitems:
        link.closeVmLink()

  proc startVmLinkListenerOnFd(listenFd: cint): string =
    ## Serve guest links accepted from `listenFd` (`vmLinkAccept`) on the
    ## listener thread. "" on success, else why not.
    var fds: array[2, cint]
    if pipe(fds) != 0:
      return "cannot create the link listener's wake pipe: " &
        osErrorMsg(osLastError())
    for fd in fds:
      discard fcntl(fd, F_SETFD, FD_CLOEXEC)
      setNonBlocking(fd)
    vmLinkListenFd = listenFd
    vmLinkWakeReadFd = fds[0]
    vmLinkWakeFd = fds[1]
    vmLinkStopFlag.store(false)
    createThread(vmLinkThread, vmLinkListenerMain)
    vmLinkRunning = true
    ""

  proc startVmLinkListener(port: uint32): string =
    ## Listen for guest links. "" on success, else why not; the daemon
    ## serves leases either way, and every VM is then charged its shape.
    var listenFd: cint
    try:
      listenFd = vsockListen(port)
    except OSError as error:
      return error.msg
    result = startVmLinkListenerOnFd(listenFd)
    if result.len > 0:
      discard posix.close(listenFd)

  proc stopVmLinkListener() =
    if not vmLinkRunning:
      return
    vmLinkStopFlag.store(true)
    wakeVmLinkListener()
    joinThread(vmLinkThread)
    vmLinkRunning = false
    discard posix.close(vmLinkListenFd)
    discard posix.close(vmLinkWakeReadFd)
    discard posix.close(vmLinkWakeFd)
    vmLinkListenFd = -1
    vmLinkWakeReadFd = -1
    vmLinkWakeFd = -1
else:
  proc startVmLinkListener(port: uint32): string =
    "the host link needs vsock, which this platform does not have"
  proc stopVmLinkListener() = discard

type
  FleetJournalPlan = object
    ## What the ship journal should be, decided under the daemon lock and
    ## applied outside it: setting it is a write to the store, which may
    ## wait out a retention pass, and nothing else on the host may wait
    ## behind that: shipping must never cost the host's builds a wait.
    valid: bool
    handle: ObservationStore
    hostId: string
    on: bool
    serial: int64

proc fleetJournalPlan(daemon: RunQuotaDaemon): FleetJournalPlan =
  ## Under the daemon lock. Nothing to do while capture is off: there is no
  ## store to journal into, and the next install plans again.
  if not daemon.observationCaptureEnabled:
    return
  result.valid = true
  result.handle = daemon.observationStore.declarationHandle()
  result.hostId = daemon.observationHostId
  result.on = daemon.config.fleetShipOn and daemon.config.fleetConfigured and
    result.hostId.len > 0

proc planFleetJournal(): FleetJournalPlan =
  ## Under `sharedDaemon.lock`: the plan, numbered in decision order.
  result = sharedDaemon.daemon.fleetJournalPlan()
  inc sharedDaemon.fleetPlanSerial
  result.serial = sharedDaemon.fleetPlanSerial

proc applyFleetJournal(plan: FleetJournalPlan) =
  ## Outside the daemon lock, under the fleet lock: the journal on for this
  ## host's rows (every extension table with its trigger), or off. A plan
  ## older than one already applied is dropped.
  if not plan.valid or plan.handle.isNil:
    return
  acquire(sharedDaemon.fleetLock)
  defer: release(sharedDaemon.fleetLock)
  if plan.serial <= sharedDaemon.fleetAppliedSerial:
    return
  sharedDaemon.fleetAppliedSerial = plan.serial
  let ok =
    if plan.on:
      plan.handle.setJournalHost(plan.hostId) and
        plan.handle.ensureExtensionJournalTriggers()
    else:
      plan.handle.setJournalHost("")
  if not ok:
    try:
      echo "runquota fleet: could not turn the ship journal " &
        (if plan.on: "on" else: "off") & ": " & plan.handle.lastError
      flushFile(stdout)
    except CatchableError:
      discard

const MaxAckErrorBytes = 1024
  ## The longest shipper error an `AckExport` records; a longer one is cut.

proc handleFleetRequest(connection: var LocalConnection;
                        context: var ConnectionContext; frame: RqspFrame) =
  ## `ExportSince`, `AckExport` and `BackfillJournal` (docs/database.md,
  ## "Shipping to the fleet store"), on the connection worker and OUTSIDE
  ## the daemon lock:
  ## only the snapshot of the store handle and `[fleet]` is taken under it.
  ##
  ## HOST ADMINISTRATOR ONLY, from peer credentials: an export holds every
  ## consenting owner's rows, so only the host may ask (the shipper runs as
  ## the daemon's account).
  if not context.peer.peerIsHostAdministrator(daemonOwnerId()):
    connection.sendError(frame.header.requestId, diagnostic(diagDenied,
      "only a host administrator may export to the fleet store",
      "the shipper (`runquota fleet ship`) runs as the daemon's account"))
    return
  var handle: ObservationStore = nil
  var owners: FleetOwners
  var configured = false
  var deferWhileLeased = false
  var leaseLive = false
  var storeStatus = ssDisabled
  var refusal = none(Diagnostic)
  acquire(sharedDaemon.lock)
  try:
    refusal = sharedDaemon.daemon.routeRefusal(context,
      frame.header.messageKind)
    # `[fleet] defer-while-leased`: whether any lease holds the host now. A
    # queued request holds nothing yet; a supervisor-lost lease still does.
    deferWhileLeased = sharedDaemon.daemon.config.fleetDeferWhileLeased
    if deferWhileLeased:
      for lease in sharedDaemon.daemon.leases.values:
        if lease.state in {leaseStateGranted, leaseStateStarting,
                           leaseStateRunning, leaseStateSupervisorLost}:
          leaseLive = true
          break
    if sharedDaemon.daemon.observationCaptureEnabled:
      handle = sharedDaemon.daemon.observationStore.declarationHandle()
    elif not sharedDaemon.daemon.observationStore.isNil:
      storeStatus = sharedDaemon.daemon.observationStore.status
    configured = sharedDaemon.daemon.config.fleetConfigured and
      sharedDaemon.daemon.config.fleetShipOn
    owners = FleetOwners(
      shareOwners: sharedDaemon.daemon.config.fleetShareOwners,
      agentOwners: sharedDaemon.daemon.config.fleetAgentOwners)
  finally:
    release(sharedDaemon.lock)
  if refusal.isSome:
    connection.sendError(frame.header.requestId, refusal.get)
    return
  if handle.isNil and storeStatus == ssVerifying:
    # THE STORE IS STILL BEING OPENED: `serve` binds the endpoint before the
    # store's open-time check ends, and hands the store over only after it
    # (`installCapture`). Not "capture is off", which the store may never
    # be: `fleet export not ready` is stable text the shipper reads as
    # "nothing to do yet", like a deferral, and the next timer tick asks
    # again.
    connection.sendError(frame.header.requestId, diagnostic(diagUnavailable,
      "fleet export not ready: the observation store is still being " &
      "opened", "ask again once it is open (`runquota fleet status` " &
      "shows the store)"))
    return
  if handle.isNil:
    connection.sendError(frame.header.requestId, diagnostic(diagUnavailable,
      "capture is off on this daemon: there is no store to export from"))
    return
  case frame.header.messageKind
  of rqExportSince:
    var msg: ExportSinceMessage
    if not decodeExportSince(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "invalid ExportSince payload"))
      return
    if not configured:
      connection.sendError(frame.header.requestId, diagnostic(
        diagUnavailable, "this host does not ship to the fleet store",
        "the host file has no [fleet] table, or fleet-ship is off"))
      return
    if deferWhileLeased:
      # The deferral is the daemon's decision, kept in the store, because
      # the shipper keeps no state (docs/database.md, "Shipping to the
      # fleet store"). `fleet export deferred` is stable text the shipper
      # matches: a deferral is not a failure.
      var decision = fdShip
      let problem = handle.deferExport(leaseLive, unixMillisNow(), decision)
      if problem.len > 0:
        connection.sendError(frame.header.requestId, diagnostic(diagInternal,
          "fleet export failed: " & problem))
        return
      if decision == fdDefer:
        connection.sendError(frame.header.requestId, diagnostic(
          diagUnavailable, "fleet export deferred: a lease is live and " &
          "[fleet] defer-while-leased is set",
          "the host ships once no lease is live, or after a day of deferral"))
        return
    let spool = handle.path.parentDir / "fleet-spool"
    acquire(sharedDaemon.fleetLock)
    var spoolRefusal = ""
    let exported =
      try:
        # The spool and every artifact are the daemon's alone from their
        # first instant (`store_files`), on Windows by a DACL set at create.
        if sharedDaemon.fleetSpoolReady != spool:
          var aside = ""
          spoolRefusal = prepareFleetSpool(spool, aside)
          if spoolRefusal.len == 0:
            sharedDaemon.fleetSpoolReady = spool
          if aside.len > 0:
            try:
              echo "runquota fleet: the existing spool was not provably " &
                "the daemon's and was set aside at " & aside
              flushFile(stdout)
            except CatchableError: discard
        if spoolRefusal.len > 0: FleetExport()
        else: handle.exportSince(owners, int(msg.maxEntries), spool,
          unixMillisNow(), createArtifactFile)
      finally:
        release(sharedDaemon.fleetLock)
    if spoolRefusal.len > 0:
      connection.sendError(frame.header.requestId, diagnostic(diagInternal,
        "fleet export refused: " & spoolRefusal))
      return
    if not exported.ok:
      connection.sendError(frame.header.requestId, diagnostic(diagInternal,
        "fleet export failed: " & exported.detail))
      return
    var answer = ExportAnswerMessage(firstSeq: uint64(exported.firstSeq),
      lastSeq: uint64(exported.lastSeq), remaining: exported.remaining)
    for artifact in exported.artifacts:
      answer.artifacts.add(ExportArtifactWire(
        consentClass: $artifact.consentClass, policy: $artifact.policy,
        path: artifact.path, sizeBytes: uint64(max(0'i64, artifact.sizeBytes)),
        digest: artifact.digest, rows: uint64(max(0'i64, artifact.rows))))
    for (table, rows) in exported.unshippedPruned:
      if answer.unshippedPruned.len < MaxExportPrunedTables:
        answer.unshippedPruned.add((table, uint64(max(0'i64, rows))))
    connection.sendResponse(rqExportAnswer, frame.header.requestId,
      encodeExportAnswer(answer))
  of rqAckExport:
    var msg: AckExportMessage
    if not decodeAckExport(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "invalid AckExport payload"))
      return
    if msg.seq > uint64(high(int64)) or
        msg.nextAttemptAtUnixMillis > uint64(high(int64)):
      connection.sendError(frame.header.requestId, diagnostic(
        diagInvalidArgument, "AckExport value out of range"))
      return
    # Cut at a character boundary, so the kept text stays valid UTF-8 for
    # `runquota fleet status --json`: back off over continuation bytes.
    var cut = min(msg.error.len, MaxAckErrorBytes)
    if cut < msg.error.len:
      while cut > 0 and (uint8(msg.error[cut]) and 0xC0'u8) == 0x80'u8:
        dec cut
    let error = msg.error[0 ..< cut]
    let refusal = handle.ackExport(int64(msg.seq), msg.failed, error,
      int64(msg.nextAttemptAtUnixMillis), unixMillisNow())
    if refusal.len > 0:
      connection.sendError(frame.header.requestId, diagnostic(
        diagInvalidArgument, refusal))
      return
    connection.sendResponse(rqExportAcked, frame.header.requestId, "")
  of rqBackfillJournal:
    var msg: BackfillJournalMessage
    if not decodeBackfillJournal(frame.payload, msg):
      connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "invalid BackfillJournal payload"))
      return
    if not configured:
      connection.sendError(frame.header.requestId, diagnostic(
        diagUnavailable, "this host does not ship to the fleet store",
        "the host file has no [fleet] table, or fleet-ship is off"))
      return
    # Under the fleet lock, so a backfill never interleaves with an export
    # reading the journal it appends to.
    acquire(sharedDaemon.fleetLock)
    let filled =
      try: handle.backfillJournal(msg.sinceUnixMillis)
      finally: release(sharedDaemon.fleetLock)
    if not filled.ok:
      # The store's write lock held past SQLite's busy timeout is the
      # writer's or a retention pass's turn, not a fault: say to retry.
      let busy = "database is locked" in filled.detail
      connection.sendError(frame.header.requestId, diagnostic(
        (if busy: diagUnavailable else: diagInternal),
        "fleet backfill failed: " & filled.detail,
        (if busy: "the store was busy; run the backfill again" else: "")))
      return
    connection.sendResponse(rqBackfillAnswer, frame.header.requestId,
      encodeBackfillAnswer(BackfillAnswerMessage(
        entries: uint64(max(0'i64, filled.entries)),
        oldestStartedAtUnixMillis: filled.oldestStartedAtUnixMillis.get(0))))
  else:
    discard

proc changesGrowth(frame: RqspFrame): bool =
  ## Whether the frame asks to make or clear a growth declaration.
  var msg: ExpectGrowthMessage
  frame.header.messageKind == rqExpectGrowth and
    decodeExpectGrowth(frame.payload, msg) and msg.action != egQuery

proc handleExpectGrowth(connection: var LocalConnection;
                        context: var ConnectionContext; frame: RqspFrame) =
  ## A change of a growth declaration, its store write outside the daemon
  ## lock: that write may wait on whoever holds the store, and nothing else
  ## on the host may wait behind it. Until it is recorded the declaration
  ## before it stays in force.
  acquire(sharedDaemon.growthLock)
  try:
    var change: GrowthChange
    var store: EstimateStore
    connection.collecting = true
    # The route is asked in the hold that plans the change (`routeRefusal`).
    # A change that passed it is stored and then APPLIED, even if a read
    # refuses the principal meanwhile: what was stored is not undone.
    acquire(sharedDaemon.lock)
    let planned =
      try:
        let refusal = sharedDaemon.daemon.routeRefusal(context,
          frame.header.messageKind)
        if refusal.isSome:
          connection.sendError(frame.header.requestId, refusal.get)
          false
        else:
          store = sharedDaemon.daemon.estimateStore.writeHandle()
          sharedDaemon.daemon.planGrowth(connection, context, frame, change)
      finally:
        release(sharedDaemon.lock)
    if planned:
      let failure = storeGrowth(store, change)
      acquire(sharedDaemon.lock)
      try:
        sharedDaemon.daemon.applyGrowth(connection, frame, change, failure)
      finally:
        release(sharedDaemon.lock)
  finally:
    release(sharedDaemon.growthLock)
  connection.writeCollected()

proc handleShareConsent(connection: var LocalConnection;
                        context: var ConnectionContext; frame: RqspFrame) =
  ## `ShareConsent` (`runquota fleet share on|off`; docs/database.md,
  ## "Shipping to the fleet store"), on the connection worker and outside
  ## the daemon lock, like the fleet export.
  ##
  ## ANY OWNER, FOR THEMSELVES ONLY: the owner is the connection's, from
  ## its peer credentials; the message names none. An owner the host's
  ## `[fleet]` lists is refused: that owner ships by configuration, and an
  ## interval would change nothing.
  var msg: ShareConsentMessage
  if not decodeShareConsent(frame.payload, msg):
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
      "invalid ShareConsent payload"))
    return
  let principal = ownerPrincipalOf(context.peer)
  if principal.isNone:
    connection.sendError(frame.header.requestId, diagnostic(diagDenied,
      "fleet consent needs the caller's identity, which this connection " &
      "did not carry"))
    return
  let owner = principal.get
  var handle: ObservationStore = nil
  var storeStatus = ssDisabled
  var fleetPresent = false
  var owners: FleetOwners
  var names: seq[Option[string]] = @[]
  var ownersUnread = false
  var unreadFailure = rfNone
  var collided = none(Diagnostic)
  acquire(sharedDaemon.lock)
  try:
    ownersUnread = sharedDaemon.daemon.owners.unread
    unreadFailure = sharedDaemon.daemon.owners.unreadFailure
    # In the same hold as the snapshot (`routeRefusal` explains why one hold
    # is enough); while unread the change is refused just below.
    collided = sharedDaemon.daemon.collidedPrincipalRefusal(context,
      frame.header.messageKind)
    if sharedDaemon.daemon.observationCaptureEnabled:
      handle = sharedDaemon.daemon.observationStore.declarationHandle()
    elif not sharedDaemon.daemon.observationStore.isNil:
      storeStatus = sharedDaemon.daemon.observationStore.status
    fleetPresent = sharedDaemon.daemon.config.fleetConfigured
    owners = FleetOwners(
      shareOwners: sharedDaemon.daemon.config.fleetShareOwners,
      agentOwners: sharedDaemon.daemon.config.fleetAgentOwners)
    let known = sharedDaemon.daemon.owners.known
    if known.hasKey(owner.ownerId):
      names.add(known[owner.ownerId].name)
      names.add(known[owner.ownerId].observedName)
  finally:
    release(sharedDaemon.lock)
  if collided.isSome:
    connection.sendError(frame.header.requestId, collided.get)
    return
  if not fleetPresent:
    connection.sendError(frame.header.requestId, diagnostic(diagUnavailable,
      "this host does not ship to the fleet store",
      "the host file has no [fleet] table"))
    return
  # WHETHER THIS OWNER IS LISTED CANNOT BE DECIDED WITHOUT THE OWNER TABLE:
  # it may be listed only under the name stored there. So a consent change
  # is refused while that table cannot be read, never recorded on a guess.
  if ownersUnread:
    connection.sendError(frame.header.requestId, diagnostic(diagUnavailable,
      "fleet consent unavailable: the owner table cannot be read (" &
        $unreadFailure & ")", "try again later; runquota status shows why"))
    return
  # Listed by uid, principal, or ANY name this owner is known by: the
  # daemon's, the one it last resolved, and the store's `users.name`, which
  # is what the export classifies by. A rename must not let a listed owner
  # record an erasure only the configuration or the operator may make.
  if not handle.isNil:
    let read = handle.runQueryChecked("select " & selectText("name") &
      " from users where owner_uid = ? and name is not null;", [SqlValue(
      kind: svInt, intValue: owner.ownerId)])
    var readable = read.ok
    if readable:
      try:
        for row in read.rows:
          if row.len == 0:
            readable = false
          else:
            names.add(some(decodeText(row[0])))
      except CatchableError:
        readable = false
    if not readable:
      # A FAILED OR PARTIAL READ IS NOT "NO STORED NAME": the name it would
      # have found may be the one the owner is listed under.
      let failure = if read.ok: rfPartial else: read.failure
      connection.sendError(frame.header.requestId, diagnostic(diagUnavailable,
        "fleet consent unavailable: the owner table cannot be read (" &
          $failure & ")", "try again later; runquota status shows why"))
      return
  names.add(none(string))
  var listed = false
  for name in names:
    if owners.ownerNamed(owner.ownerId, owner.principal, name):
      listed = true
  if listed:
    connection.sendError(frame.header.requestId, diagnostic(diagDenied,
      "your rows ship by this host's configuration ([fleet] share-owners " &
      "or agent-owners), so consent changes nothing",
      "to stop shipping, the host's [fleet] must stop listing you; to " &
      "erase what was shipped, ask the fleet hub's operator " &
      "(runquota-hubd owners forget)"))
    return
  if handle.isNil and storeStatus == ssVerifying:
    connection.sendError(frame.header.requestId, diagnostic(diagUnavailable,
      "fleet export not ready: the observation store is still being " &
      "opened", "try again once it is open"))
    return
  if handle.isNil:
    connection.sendError(frame.header.requestId, diagnostic(diagUnavailable,
      "capture is off on this daemon: there is no store to record " &
      "consent in"))
    return
  # Under the fleet lock, so the change never interleaves with an export
  # deciding who is eligible.
  acquire(sharedDaemon.fleetLock)
  let state =
    try: handle.setShareConsent(owner.ownerId, msg.on, unixMillisNow())
    finally: release(sharedDaemon.fleetLock)
  if not state.ok:
    connection.sendError(frame.header.requestId, diagnostic(diagInternal,
      "fleet consent failed: " & state.detail))
    return
  connection.sendResponse(rqShareAnswer, frame.header.requestId,
    encodeShareAnswer(ShareAnswerMessage(sharing: state.sharing,
      sinceUnixMillis: state.sinceUnixMillis,
      erasurePending: state.erasurePending)))

proc benchmarkTokenProblem(token, hostId: string;
                           nowUnixMillis: int64): (string, Option[string]) =
  ## Why the daemon will not record with ``token`` (docs/database.md,
  ## "Benchmark records"), or "" and the token's ``jti``. The daemon reads
  ## the claims and does not verify the signature, which the fleet hub
  ## does: what it can decide here is that a token taken later is expired,
  ## that a token for another host is not this host's, and that a token is
  ## used once (the store refuses a ``jti`` it holds).
  let parts = parseJwt(token)
  if not parts.parsed:
    return ("the OIDC token does not parse: " & parts.detail, none(string))
  let nowSeconds = nowUnixMillis div 1000
  let exp = parts.intClaim("exp")
  if exp.isNone or exp.get <= nowSeconds:
    return ("the OIDC token has expired, or names no expiry: request it " &
      "just before recording", none(string))
  let nbf = parts.intClaim("nbf")
  if nbf.isSome and nbf.get > nowSeconds + 60:
    return ("the OIDC token is not valid yet", none(string))
  let wanted = attestAudience(hostId)
  if wanted notin parts.audiences:
    return ("the OIDC token's audience is not " & wanted & ", this host's",
      none(string))
  let jti = parts.stringClaim("jti")
  if jti.isNone or jti.get.len == 0:
    return ("the OIDC token has no jti", none(string))
  ("", jti)

proc handleRecordBenchmark(connection: var LocalConnection;
                           context: var ConnectionContext; frame: RqspFrame) =
  ## `RecordBenchmark` (`runquota bench record`; docs/database.md,
  ## "Benchmark records"), on the connection worker and outside the daemon
  ## lock, like `ShareConsent`.
  ##
  ## THE DAEMON STAMPS what the client cannot claim: this host, its
  ## current hardware identity, the caller (peer credentials) and the time.
  ## A record with a token is accepted from a service account only (named
  ## by `[fleet] share-owners`, not `agent-owners`), and only with a token
  ## that has not expired, names this host's audience and was not used.
  var msg: RecordBenchmarkMessage
  if not decodeRecordBenchmark(frame.payload, msg):
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
      "invalid RecordBenchmark payload"))
    return
  let principal = ownerPrincipalOf(context.peer)
  if principal.isNone:
    connection.sendError(frame.header.requestId, diagnostic(diagDenied,
      "a benchmark record needs the caller's identity, which this " &
      "connection did not carry"))
    return
  let owner = principal.get
  if not context.declaredTasks.hasKey(msg.taskId):
    connection.sendError(frame.header.requestId, diagnostic(
      diagInvalidArgument, "the suite's task is not declared on this " &
      "connection", "declare the repository and the task (kind bench) " &
      "first"))
    return
  let declared = context.declaredTasks[msg.taskId]
  let task = TaskIdentity(
    canonicalRemote: context.declaredRepositories[declared.repositoryId],
    kind: declared.kind, name: declared.name)
  if task.kind != "bench":
    connection.sendError(frame.header.requestId, diagnostic(
      diagInvalidArgument, "the suite must be a task of kind bench, not " &
      task.kind))
    return
  var handle: ObservationStore = nil
  var hostId = ""
  var hardwareId = ""
  var owners: FleetOwners
  var names: seq[Option[string]] = @[]
  # A BENCHMARK ROW NAMES ITS OWNER: while the owner table cannot be read it
  # is refused, and so is a collided principal, in the SAME hold that takes
  # the store handle (`routeRefusal`, which says why that hold).
  var refusal = none(Diagnostic)
  acquire(sharedDaemon.lock)
  try:
    refusal = sharedDaemon.daemon.routeRefusal(context,
      frame.header.messageKind)
    if refusal.isNone and sharedDaemon.daemon.observationCaptureEnabled:
      handle = sharedDaemon.daemon.observationStore.declarationHandle()
      hostId = sharedDaemon.daemon.observationHostId
      hardwareId = sharedDaemon.daemon.observationHardwareId
    owners = FleetOwners(
      shareOwners: sharedDaemon.daemon.config.fleetShareOwners,
      agentOwners: sharedDaemon.daemon.config.fleetAgentOwners)
    let known = sharedDaemon.daemon.owners.known
    if known.hasKey(owner.ownerId):
      names.add(known[owner.ownerId].name)
      names.add(known[owner.ownerId].observedName)
  finally:
    release(sharedDaemon.lock)
  if refusal.isSome:
    connection.sendError(frame.header.requestId, refusal.get)
    return
  # No store, no host, no hardware: no record. A benchmark without its
  # hardware is not a benchmark.
  if handle.isNil or hostId.len == 0 or hardwareId.len == 0:
    connection.sendError(frame.header.requestId, diagnostic(diagUnavailable,
      "capture is off on this daemon, or its host or hardware identity is " &
      "not known: a benchmark is recorded with its hardware",
      "turn on capture (the observation store)"))
    return
  let now = unixMillisNow()
  var jti = none(string)
  if msg.oidcJwt.len > 0:
    # The service class by any name this owner is known by, the store's
    # `users.name` included, as the export classifies it.
    try:
      for row in handle.runQuery("select " & selectText("name") & " from " &
          "users where owner_uid = ? and name is not null;", [SqlValue(
          kind: svInt, intValue: owner.ownerId)]):
        if row.len > 0:
          names.add(some(decodeText(row[0])))
    except CatchableError:
      discard
    names.add(none(string))
    var service = false
    for name in names:
      if owners.serviceAccountNamed(owner.ownerId, owner.principal, name):
        service = true
    if not service:
      connection.sendError(frame.header.requestId, diagnostic(diagDenied,
        "only a service account this host's [fleet] share-owners names " &
        "may record with an OIDC token",
        "record without the token, or run the job as the benchmark " &
        "runner account"))
      return
    let (problem, tokenJti) = benchmarkTokenProblem(msg.oidcJwt, hostId, now)
    if problem.len > 0:
      connection.sendError(frame.header.requestId, diagnostic(
        diagInvalidArgument, problem))
      return
    jti = tokenJti
  proc optional(text: string): Option[string] =
    if text.len > 0: some(text) else: none(string)
  let record = BenchmarkRecord(recordId: opaqueId("bench-"), hostId: hostId,
    hardwareId: hardwareId, ownerUid: owner.ownerId, task: task,
    runId: optional(msg.runId), gitCommit: optional(msg.gitCommit),
    gitRef: optional(msg.gitRef),
    mode: (if msg.correctness: bmCorrectness else: bmMeasure),
    recordedAtUnixMillis: now, oidcJwt: optional(msg.oidcJwt), oidcJti: jti)
  var results: seq[BenchmarkResult] = @[]
  for e in msg.results:
    results.add(BenchmarkResult(metric: e.metric, unit: e.unit,
      value: e.value, direction: (if e.bigger: bdBigger else: bdSmaller),
      samples: int64(min(e.samples, uint64(high(int64)))), shape: e.shape,
      verdict: optional(e.verdict), conditionGap: optional(e.conditionGap),
      extra: optional(e.extra)))
  let refused = handle.recordBenchmark(record, results)
  if refused.len > 0:
    connection.sendError(frame.header.requestId, diagnostic(
      diagInvalidArgument, "the benchmark record was refused: " & refused))
    return
  connection.sendResponse(rqBenchmarkRecorded, frame.header.requestId,
    encodeBenchmarkRecorded(BenchmarkRecordedMessage(
      recordId: record.recordId, hostId: hostId, hardwareId: hardwareId,
      attestable: jti.isSome)))

proc handleSizingQuery(connection: var LocalConnection;
                       context: ConnectionContext; frame: RqspFrame) =
  ## `QuerySizing` on the connection worker, OUTSIDE the daemon lock: the
  ## read and the replay can take a large part of a second, and under the
  ## lock no lease could be granted, released or recorded meanwhile. Only
  ## the snapshot is taken under it (`sizingSnapshot`). The writer was
  ## drained before this frame was decoded (`drainBeforeAnswering`).
  var msg: QuerySizingMessage
  if not decodeQuerySizing(frame.payload, msg):
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "invalid QuerySizing payload"))
    return
  # THE SLOT IS GIVEN BACK BEFORE ANY WRITE: a client that stops reading
  # holds up only its own answer, never another's place.
  takeStoreSlot(sakSizing)
  var held = true
  template giveBack() =
    if held:
      held = false
      releaseStoreSlot(sakSizing)
  try:
    var snap: SizingSnapshot
    var routeRefused = none(Diagnostic)
    acquire(sharedDaemon.lock)
    try:
      routeRefused = sharedDaemon.daemon.routeRefusal(context,
        frame.header.messageKind)
      snap = sharedDaemon.daemon.sizingSnapshot()
    finally:
      release(sharedDaemon.lock)
    if routeRefused.isSome:
      giveBack()
      connection.sendError(frame.header.requestId, routeRefused.get)
      return
    let lastErrorBefore = snap.store.lastErrorOrEmpty()
    var refusal = ""
    var notReady = ""
    let json = answerSizing(snap, context, msg, refusal, notReady)
    # ASKED AGAIN BEFORE THE ANSWER LEAVES: the answer was computed off the
    # lock, and while the table was unread a refusal may have fallen since.
    var late = none(Diagnostic)
    acquire(sharedDaemon.lock)
    try:
      sharedDaemon.daemon.foldAnswerHandle(snap.store, snap.captureOn,
        lastErrorBefore)
      late = sharedDaemon.daemon.routeRefusal(context,
        frame.header.messageKind)
    finally:
      release(sharedDaemon.lock)
    giveBack()
    if late.isSome:
      connection.sendError(frame.header.requestId, late.get)
      return
    if notReady.len > 0:
      connection.sendError(frame.header.requestId, diagnostic(
        diagUnavailable, notReady))
      return
    if refusal.len > 0:
      connection.sendError(frame.header.requestId, diagnostic(
        diagInvalidArgument, refusal))
      return
    connection.sendResponse(rqSizingAnswer, frame.header.requestId,
      encodeSizingAnswer(SizingAnswerMessage(json: json)))
  finally:
    giveBack()

proc handleStatsQuery(connection: var LocalConnection;
                      context: ConnectionContext; frame: RqspFrame) =
  ## `StatsQuery` on the connection worker, OUTSIDE THE DAEMON LOCK, as
  ## `handleSizingQuery`: the read and the fold are bounded only by the
  ## request's own limit, and under the lock no lease could be granted,
  ## released or recorded meanwhile. Only the snapshot is taken under it
  ## (`statsSnapshot`). It has its own slot (`StoreAnswerSlots`). The writer
  ## was drained before this frame was decoded (`drainBeforeAnswering`).
  var msg: StatsQueryMessage
  if not decodeStatsQuery(frame.payload, msg):
    connection.sendError(frame.header.requestId, diagnostic(diagProtocol,
        "invalid StatsQuery payload"))
    return
  # THE OWNER CHECKS `handleRequest` MAKES, which this route does not pass
  # through: asked under the lock, before a slot is taken.
  var refusal: Option[Diagnostic]
  acquire(sharedDaemon.lock)
  try:
    refusal = sharedDaemon.daemon.statsRefusal(context, msg)
  finally:
    release(sharedDaemon.lock)
  if refusal.isSome:
    connection.sendError(frame.header.requestId, refusal.get)
    return
  # The slot is given back before the write, as for sizing.
  takeStoreSlot(sakStats)
  var held = true
  template giveBack() =
    if held:
      held = false
      releaseStoreSlot(sakStats)
  try:
    var snap: StatsSnapshot
    acquire(sharedDaemon.lock)
    try:
      snap = sharedDaemon.daemon.statsSnapshot()
    finally:
      release(sharedDaemon.lock)
    let lastErrorBefore = snap.store.lastErrorOrEmpty()
    let answer = answerStats(snap, context, msg)
    # ASKED AGAIN BEFORE THE ANSWER LEAVES, as for sizing.
    var late = none(Diagnostic)
    acquire(sharedDaemon.lock)
    try:
      sharedDaemon.daemon.foldStatsHandle(snap, lastErrorBefore)
      late = sharedDaemon.daemon.statsRefusal(context, msg)
    finally:
      release(sharedDaemon.lock)
    giveBack()
    if late.isSome:
      connection.sendError(frame.header.requestId, late.get)
      return
    connection.sendResponse(rqStatsResponse, frame.header.requestId,
      encodeStatsResponse(answer))
  finally:
    giveBack()

proc answerInsideOffLock(peer: PeerIdentity; peerStamp: uint64;
                         foreignPidNamespace: bool;
                         read: HopReader = nil): InsideAnswer =
  ## Whether a host-lease request comes from inside a running lease's own
  ## tree. Only the running leases' children are copied under the daemon
  ## lock; the walk reads /proc OUTSIDE it.
  var children: seq[LeaseChild] = @[]
  acquire(sharedDaemon.lock)
  try:
    children = sharedDaemon.daemon.runningLeaseChildren(peer)
  finally:
    release(sharedDaemon.lock)
  insideLeaseAnswer(peer.processId, peerStamp, peer.userId,
    foreignPidNamespace, children, read)

proc walkBeforeTheLock(context: var ConnectionContext; kind: RqspMessageKind;
                       read: HopReader = nil) =
  ## THE FRAME LOOP'S CALL, before the frame takes the daemon lock: a
  ## host-lease request's `inside_lease` answer, walked off the lock
  ## (`answerInsideOffLock`) and stored on the context for `handleRequest`
  ## to store on the request under it. Any other frame walks nothing. Shown
  ## only: admission never reads it.
  if kind in {rqOfferCandidates, rqRequestLease}:
    context.insideAnswer = answerInsideOffLock(context.peer,
      context.peerStartStamp, context.foreignPidNamespace, read)

proc prepareLeaseUse(frame: RqspFrame) =
  ## OUTSIDE THE LOCK: what a pressure answer says of the leases is read from
  ## their process trees. A payload that does not decode is `handleRequest`'s
  ## to refuse.
  var msg: QueryPressureMessage
  if decodeQueryPressure(frame.payload, msg) and msg.namesLeases():
    readLeaseUse(sharedDaemon.daemon, sharedDaemon.lock,
      sharedDaemon.leaseUseLock)

proc handleSharedConnection(accepted: AcceptedConnection;
                            socketClass: string) {.thread, gcsafe.} =
  {.cast(gcsafe).}:
    var localConnection = accepted.localConnection()
    var context = ConnectionContext(
      socketClass: socketClass,
      supervisorProcessId: 0'u64,
      supervisorUserId: 0'u64,
      peer: PeerIdentity(
        kind: peerIdentityUnavailable,
        processId: 0'u64,
        userId: 0'u64,
        groupId: 0'u64
      ),
      sessionIds: @[]
    )
    var frame: RqspFrame
    if not localConnection.receiveFrameOrDiagnostic(frame, afterHello = false):
      # THE PATH THAT RAISES NOTHING, and the one the counter was missing. A
      # peer that connects and drops before it says anything reaches exactly
      # here: `receiveFrame` reports end of input, not an error, and every
      # line from the accept to this return succeeds. It is still a
      # connection this daemon never served. A first frame of a kind this
      # daemon does not know ends here too, after it was answered with
      # `UnsupportedMessage`, so the line does not claim nothing was read.
      noteConnectionFailure(
        "runquota connection ended before Hello: " &
        "the peer sent no readable frame of a known kind")
      closeServed(localConnection)
      return
    # OUTSIDE THE LOCK: reading the peer's token and resolving its name may
    # block, and nothing else on the host may wait behind that.
    let helloPeer = localConnection.observeHelloPeer()
    retryOwnerRead()
    localConnection.collecting = true
    acquire(sharedDaemon.lock)
    let helloOk =
      try:
        sharedDaemon.daemon.handleHello(localConnection, context, frame,
          helloPeer)
      finally:
        release(sharedDaemon.lock)
    localConnection.writeCollected()
    if not helloOk:
      # A REFUSED HELLO IS A FAILED CONNECTION TOO. The peer was answered
      # with a diagnostic, so it is not silent, but no session exists and
      # nothing further will be served on this connection -- the same
      # population as the arm above, reached by a different route.
      noteConnectionFailure(
        "runquota connection refused at Hello: " &
        "the peer's opening frame was rejected")
      closeServed(localConnection)
      return
    try:
      while localConnection.receiveFrameOrDiagnostic(frame):
        # OUTSIDE THE LOCK: a query's drain may wait on a retention pass,
        # and nothing else on the host may wait behind that.
        drainBeforeAnswering(frame)
        retryOwnerRead()
        # A PRINCIPAL THE OWNER TABLE SHOWED TO COLLIDE is refused HERE, for
        # every request kind, before any route below does any work, on the
        # daemon lock or off it, today's routes and any added later. Ending a
        # lease still passes (`collidedPrincipalRefusal`).
        if ownerPrincipalsRefused.load:
          var collided = none(Diagnostic)
          acquire(sharedDaemon.lock)
          try:
            collided = sharedDaemon.daemon.collidedPrincipalRefusal(context,
              frame.header.messageKind)
          finally:
            release(sharedDaemon.lock)
          if collided.isSome:
            localConnection.sendError(frame.header.requestId, collided.get)
            continue
        if frame.header.messageKind == rqDeclareExtension:
          # OUTSIDE THE LOCK: a declaration that creates or migrates a table
          # may wait on a retention pass, and nothing else on the host may
          # wait behind that. Only the snapshot of the store is taken under
          # the lock, and in the same hold the route is asked whether this
          # principal may declare at all (`routeRefusal`).
          routePausePoint()
          var handle: ObservationStore = nil
          var captureOn = false
          var refusal = none(Diagnostic)
          acquire(sharedDaemon.lock)
          try:
            refusal = sharedDaemon.daemon.routeRefusal(context,
              frame.header.messageKind)
            if refusal.isNone:
              handle = sharedDaemon.daemon.observationStore.declarationHandle()
              captureOn = sharedDaemon.daemon.observationCaptureEnabled
          finally:
            release(sharedDaemon.lock)
          if refusal.isSome:
            localConnection.sendError(frame.header.requestId, refusal.get)
            continue
          context.preparedDeclaration = prepareDeclaration(handle, captureOn,
            context, frame)
        # OUTSIDE THE LOCK: whether a host-lease request comes from inside
        # a running lease's own tree reads one /proc entry per ancestor.
        context.walkBeforeTheLock(frame.header.messageKind)
        if frame.header.messageKind == rqQueryPressure:
          prepareLeaseUse(frame)
        if frame.header.messageKind in {rqExportSince, rqAckExport,
                                        rqBackfillJournal}:
          # OUTSIDE THE LOCK, WHOLE: an export reads the store and writes an
          # artifact, which may take seconds and may wait out a retention
          # pass. Only the snapshot of what it needs is taken under the
          # lock, so shipping never makes another request wait.
          handleFleetRequest(localConnection, context, frame)
          continue
        if frame.changesGrowth():
          handleExpectGrowth(localConnection, context, frame)
          continue
        if frame.header.messageKind == rqShareConsent:
          handleShareConsent(localConnection, context, frame)
          continue
        if frame.header.messageKind == rqQuerySizing:
          # OUTSIDE THE LOCK: a sizing answer reads and replays up to its
          # bounds, which nothing else on the host may wait behind.
          handleSizingQuery(localConnection, context, frame)
          continue
        if frame.header.messageKind == rqStatsQuery:
          # OUTSIDE THE LOCK, for the same reason, with a slot of its own.
          handleStatsQuery(localConnection, context, frame)
          continue
        if frame.header.messageKind == rqRecordBenchmark:
          handleRecordBenchmark(localConnection, context, frame)
          continue
        var journal: FleetJournalPlan
        # ANSWERS ARE WRITTEN WITHOUT HOLDING THE LOCK (`writeCollected`), so
        # a slow reader delays only itself.
        localConnection.collecting = true
        acquire(sharedDaemon.lock)
        try:
          sharedDaemon.daemon.handleRequest(localConnection, context, frame)
          sharedDaemon.daemon.noteSelfWaits(context.insideStored)
          context.insideStored.setLen(0)
          context.insideAnswer = InsideAnswer()
          # A reload may add or remove `[fleet]`, and a declaration may have
          # created a table that needs its journal trigger.
          if frame.header.messageKind in {rqReloadHostConfig,
              rqDeclareExtension}:
            journal = planFleetJournal()
        finally:
          release(sharedDaemon.lock)
        applyFleetJournal(journal)
        localConnection.writeCollected()
    finally:
      acquire(sharedDaemon.lock)
      try:
        sharedDaemon.daemon.cleanupConnection(context)
      finally:
        release(sharedDaemon.lock)
      closeServed(localConnection)

proc connectionWorker() {.thread, gcsafe.} =
  ## ONE CONNECTION MUST NOT BE ABLE TO TAKE THE HOST'S LEASE AUTHORITY WITH
  ## IT, and until this `try` existed it could.
  ##
  ## `handleSharedConnection` was called bare. An unhandled exception on a Nim
  ## thread terminates the PROCESS, and `runquotad` is host-wide -- one per
  ## machine, serving every user -- so any client that provoked one ended
  ## every build on the box. It did not take a malicious client: a peer that
  ## connects and closes before the daemon finishes accepting makes
  ## `newSocket`'s `setsockopt` fail with EINVAL, which is a race any port
  ## scanner, health probe or aborted client wins. Three lines of Python
  ## reproduce it, and it was found because a `repro build` hung.
  ##
  ## THE ISOLATION IS THE FIX, NOT THE EINVAL. Repairing only the socket
  ## option would leave the class open -- every future line in a connection's
  ## lifetime would be one more way to kill the daemon, and the property
  ## worth having is that NONE of them can. So the boundary is drawn once,
  ## here, where a connection's whole lifetime is contained.
  ##
  ## `Defect` is deliberately NOT caught: an IndexDefect or a failed
  ## assertion means this process's own invariants are broken, and a daemon
  ## that keeps handing out leases in that state is worse than one that
  ## stops.
  {.cast(gcsafe).}:
    while true:
      var queued: QueuedConnection
      if not dequeueConnection(queued):
        break
      let accepted = queued.accepted
      beginServing(accepted)
      try:
        handleSharedConnection(accepted, queued.socketClass)
      except CatchableError as error:
        # The descriptor is ours to release: `handleSharedConnection` closes
        # its `LocalConnection` on every path it reaches, so anything arriving
        # here either never built one or died holding a wrapper that closing
        # again would not help. Forgotten first, as every close of a served
        # connection is (`stopServing`).
        stopServing(servedDescriptor(accepted))
        accepted.close()
        # Counted through the one helper, which also carries the "said once"
        # rule. THIS ARM IS NOT LIMITED TO POST-HELLO FAILURES: it wraps the
        # whole of `handleSharedConnection`, so a raise out of
        # `localConnection()`, out of the first `receiveFrameOrDiagnostic` or
        # out of `handleHello` arrives here as well. The two arms inside
        # `handleSharedConnection` cover the pre-Hello endings that raise
        # NOTHING AT ALL -- a peer that says nothing, and a Hello that was
        # answered with a refusal -- which is the case an `except` cannot see.
        noteConnectionFailure("runquota connection handling failed: " & error.msg)
      finally:
        # EVERY ADMITTED CONNECTION IS COUNTED OUT, however its handling
        # ended: a retiring daemon waits for this count to reach zero, and a
        # connection that raised is as finished as one that returned.
        connectionEnded()

type
  ListenerReadiness = object
    ## What one wait of the accept loop found.
    shared: bool
      ## The shared listener has a connection queued (or the wait gave up,
      ## and the caller goes to the shared `accept` as it always did).
    readyClass: seq[tuple[className: string; fd: cint]]
      ## Class sockets with a connection queued.
    failedClass: seq[tuple[className: string; fd: cint]]
      ## Class sockets whose descriptor reports an error.

# ---------------------------------------------------------------------------
# SIGTERM, and the orderly shutdown it now reaches.
#
# WHAT WAS WRONG. `serve`'s `finally` -- the block that joins the connection
# workers, lets the aggregate publisher publish its last keys, stops the
# ambient sampler and the retention sweeper, drains the observation writer
# and closes the published table -- runs ONLY when the accept loop breaks.
# Nothing anywhere in `apps/` or `libs/runquota_daemon/` installed a signal
# handler, so SIGTERM took its default disposition and ended the process
# where it stood: threads unjoined, queues undrained, and the observations of
# everything that had just finished lost. That is how a supervisor stops a
# daemon, and it was the one shutdown this daemon could not perform.
#
# THE ORDER THIS LANDED IN IS NOT AN ACCIDENT. A SIGTERM handler makes the
# shutdown path REACHABLE, and that path frees, on the shutting-down thread,
# state the connection workers allocated. Until those queues were moved into
# process-owned storage, adding this handler would have turned a latent
# cross-thread free into one an operator could provoke with `kill`. It is
# here because they were.
#
# WHAT RUNS IN SIGNAL CONTEXT IS ONE ATOMIC STORE AND ONE `write`. A handler
# may call only async-signal-safe functions; joining threads, draining a
# queue and spawning `sqlite3` are none of those. So the handler records the
# request and wakes somebody, and the thread that was always going to do the
# shutdown does the shutdown.
#
# WAKING A BLOCKING `accept` IS THE WHOLE DIFFICULTY, and it is why there is
# a thread here at all. The accept loop is parked in `accept(2)`; a flag it
# cannot see is a flag it will never act on. The signal itself does not help:
# the kernel delivers it to an ARBITRARY thread that is not blocking it,
# which on a daemon with a worker pool is usually not the acceptor -- and
# installing the handler without `SA_RESTART`, to make the delivery show up
# as `EINTR`, would instead interrupt whichever worker happened to be reading
# from a client. So the endpoint is DIALLED: a waker thread parked on a pipe
# wakes when the handler writes to it, and opens one connection to this
# daemon's own socket. `accept` returns it, the loop sees the flag, closes it
# and breaks into the `finally` that was always there.
#
# AND A DIAL TRAVELS THROUGH THE FILESYSTEM, WHICH IS WHERE IT BROKE. An
# AF_UNIX `connect` names the endpoint BY PATH, so the wake is only
# deliverable while that path still resolves to this daemon's socket. Unlink
# the socket -- which is what happens to every auto-started `runquotad`
# whose caller's scratch directory is removed while the daemon outlives it --
# and the dial fails with ENOENT, the waker exits having woken nobody, and
# the accept loop stays parked in a socket that is otherwise in perfect
# health. `kill -TERM` then runs the handler (so the signal is caught, not
# blocked and not ignored) and never reaches the exit. Measured: of 22
# leaked `runquotad` processes reaped on one host, the five that ignored
# SIGTERM and needed SIGKILL were EXACTLY the five whose `--socket` path no
# longer existed, and the main thread of a reproduction sits in
# `__skb_wait_for_more_packets` -- `unix_accept` -- for as long as it is
# left alone.
#
# SO THE WAKE NO LONGER GOES THROUGH THE ENDPOINT AT ALL. The handler writes
# a second byte, into a SECOND pipe that nobody ever drains, and the accept
# loop waits on `poll` over two descriptors -- the LISTENING SOCKET, whose
# readability means "a connection is there to accept", and that pipe, whose
# readability means "stop". Neither can be deleted from underneath the
# process: one is the listener itself and the other never had a name. The
# loop therefore calls `accept` only when a connection is already waiting,
# and observes the flag whatever has happened to the rendezvous directory.
# The dial is KEPT, because when the path does resolve it is the faster wake
# of the two and it is what the Windows arm has instead of a pipe; it has
# simply stopped being the only one.
# ---------------------------------------------------------------------------

when defined(posix):
  var
    shutdownRequested: Atomic[bool]
    shutdownPipe: array[0 .. 1, cint] = [cint(-1), cint(-1)]
    acceptWakePipe: array[0 .. 1, cint] = [cint(-1), cint(-1)]
      ## THE WAKE THAT DOES NOT GO THROUGH THE FILESYSTEM. Written by the
      ## handler and READ BY NOBODY: the accept loop only ever `poll`s it,
      ## so the byte stays in the pipe and every later wait returns at once.
      ## That is what makes the wake immune to the one race a consumed token
      ## would have -- a wake delivered before the loop reaches its wait
      ## would otherwise be a wake lost, and this daemon's shutdown would
      ## again depend on timing rather than on state.
    shutdownWakerThread: Thread[void]
    shutdownWakerRunning = false
    shutdownEndpointPath = ""
      ## Written once, before the waker exists, and read only by it.

  proc onShutdownSignal(sig: cint) {.noconv.} =
    ## THE WHOLE OF WHAT RUNS IN SIGNAL CONTEXT: one atomic store and two
    ## non-blocking one-byte writes, all three async-signal-safe. The first
    ## byte wakes the waker thread, which dials; the second wakes the accept
    ## loop directly, and is the one that still arrives when the endpoint
    ## path has been unlinked.
    shutdownRequested.store(true, moRelease)
    var token = '\0'
    if shutdownPipe[1] >= 0:
      discard write(shutdownPipe[1], addr token, 1)
    if acceptWakePipe[1] >= 0:
      discard write(acceptWakePipe[1], addr token, 1)

  proc shutdownWasRequested(): bool =
    shutdownRequested.load(moAcquire)

  proc ensureLongLivedPipe(fds: var array[0 .. 1, cint]): bool =
    ## THE PIPE IS CREATED ONCE AND NEVER CLOSED, and that is the whole of
    ## the fix for a write to a stale descriptor.
    ##
    ## `onShutdownSignal` runs on whichever thread the kernel picked, which
    ## may be a different one from the thread running
    ## `uninstallShutdownHandler`. It loads `shutdownPipe[1]`, finds it
    ## non-negative, and writes one byte to it. The old uninstall disarmed
    ## the signal and then CLOSED that descriptor, so a handler already past
    ## its load wrote its byte into whatever the process opened next -- a
    ## client socket, a `sqlite3` pipe, the observation database. Clearing
    ## the variable before closing only narrows the window; nothing can be
    ## closed at all while a handler may still hold the number it read.
    ##
    ## Keeping the pair for the life of the process closes the window
    ## outright: the numbers are never free, so they can never be handed to
    ## anything else, and a late handler's byte lands in a pipe that the
    ## next arming drains.
    ##
    ## THE WRITE END IS NON-BLOCKING, so nothing in `onShutdownSignal` can
    ## block. A pipe holds 64 KiB and the handler writes one byte, so it
    ## takes an absurd number of signals to fill -- but the alternative is
    ## a blocking `write` IN SIGNAL CONTEXT, which is the one thing the
    ## handler was carved down to one store and one `write` to avoid. The
    ## failure mode it replaces costs nothing: a write refused for want of
    ## room means the pipe already HAS a byte in it, so the waker has
    ## already been woken and the wake this call was making is redundant.
    ##
    ## SHARED BY BOTH WAKE PIPES, so the count in the paragraph above is now
    ## four descriptors rather than two. The reasoning does not change with
    ## the number: what is bought is that no handler can ever hold a
    ## descriptor number that has been handed to something else, and four
    ## numbers for a daemon that arms SIGTERM once is still not a trade
    ## worth a race.
    if fds[0] >= 0 and fds[1] >= 0:
      return true
    if pipe(fds) != 0:
      fds = [cint(-1), cint(-1)]
      return false
    let flags = fcntl(fds[1], F_GETFL)
    if flags != -1:
      discard fcntl(fds[1], F_SETFL, flags or O_NONBLOCK)
    true

  proc ensureShutdownPipe(): bool =
    ## The waker's pipe: one reader, which consumes what it takes.
    ensureLongLivedPipe(shutdownPipe)

  proc ensureAcceptWakePipe(): bool =
    ## The accept loop's pipe: no reader at all, only `poll`. Same lifetime
    ## rule and same non-blocking write end, for the same reasons.
    ensureLongLivedPipe(acceptWakePipe)

  proc drainPipe(readEnd: cint) =
    ## A WAKE TOKEN OUTLIVES THE ARMING THAT PRODUCED IT, and with a pipe
    ## that is never closed it would outlive it INTO THE NEXT ONE.
    ##
    ## `uninstallShutdownHandler` always writes a token, because it must
    ## also wake a waker that is parked on a pipe nobody signalled. On the
    ## path where a signal DID arrive, the waker has already left on the
    ## handler's token and the uninstall's token stays in the pipe. A later
    ## arming would then find its fresh waker woken at once: it would dial,
    ## exit, and leave the accept loop with nothing to wake it -- the hang
    ## this mechanism exists to prevent, reintroduced by its own tidying.
    ##
    ## Called from the ARMING and nowhere else, which is the only moment a
    ## leftover matters: it is the instant before a fresh waker parks on
    ## the pipe, and no waker is running then, so this is the pipe's only
    ## reader while it runs. Draining at the disarm as well would tidy the
    ## ordinary leftover a little sooner and cover nothing this does not --
    ## a byte from a handler stranded past the disarm arrives after it.
    if readEnd < 0:
      return
    let flags = fcntl(readEnd, F_GETFL)
    if flags == -1:
      return
    if fcntl(readEnd, F_SETFL, flags or O_NONBLOCK) == -1:
      return
    var scratch: array[64, char]
    while read(readEnd, addr scratch[0], scratch.len) > 0:
      discard
    discard fcntl(readEnd, F_SETFL, flags)

  proc drainShutdownPipe() =
    drainPipe(shutdownPipe[0])

  proc drainAcceptWakePipe() =
    ## AND THIS ONE MATTERS MORE THAN THE WAKER'S, because nothing else ever
    ## empties it. A byte left by a previous arming would make the next
    ## accept loop's very first wait return immediately and the daemon shut
    ## itself down before serving anything -- so the arming empties it, at
    ## the one moment there is provably no waiter to race with.
    drainPipe(acceptWakePipe[0])

  proc dialOwnEndpoint(path: string) =
    ## One connection to our own socket, opened and dropped. It carries no
    ## frames and is never served: its only job is to make `accept` return
    ## so the loop can look at the flag.
    ##
    ## Every failure here is ignored on purpose. The dial is a WAKE-UP and
    ## not a request: if it cannot be made, the accept loop stays parked
    ## until the next connection arrives and then shuts down, which is the
    ## behaviour of the daemon before this existed and no worse than it.
    ##
    ## THE CONNECT IS NON-BLOCKING, AND THAT IS NOT AN OPTIMISATION. This
    ## thread is joined by `uninstallShutdownHandler`, which runs inside
    ## `serve`'s shutdown and is followed by `listener.close()`. A BLOCKING
    ## `connect` to an AF_UNIX socket whose backlog is full does not fail --
    ## it WAITS for room, and the room is made by the accept loop, which at
    ## that moment is inside the shutdown waiting for this join. The join
    ## never returns, the listener is never closed, and a SIGTERM leaves a
    ## wedged process instead of a stopped one. It needs `SOMAXCONN`
    ## unaccepted connections at the instant of the signal, which is rare;
    ## a hang is worse to diagnose than a crash, and this is the path
    ## `kill -TERM` now takes.
    ##
    ## With `O_NONBLOCK` a full backlog is an immediate `EAGAIN` instead,
    ## and no wake is owed in that case: a backlog with no room has
    ## connections waiting, so `accept` returns without any help from here.
    ## A socket that cannot be put in non-blocking mode is not dialled at
    ## all -- the degraded behaviour the paragraph above already accepts,
    ## preferred over a call that might not come back.
    if path.len == 0 or path.len >= Sockaddr_un_path_length:
      return
    let handle = socket(cint(AF_UNIX), cint(SOCK_STREAM), 0.cint)
    if cint(handle) < 0:
      return
    let flags = fcntl(cint(handle), F_GETFL)
    if flags == -1 or fcntl(cint(handle), F_SETFL, flags or O_NONBLOCK) == -1:
      discard close(handle)
      return
    var address: Sockaddr_un
    address.sun_family = TSa_Family(AF_UNIX)
    copyMem(addr address.sun_path[0], unsafeAddr path[0], path.len)
    discard connect(handle, cast[ptr SockAddr](addr address),
      SockLen(sizeof(address)))
    discard close(handle)

  proc shutdownWakerMain() {.thread.} =
    {.cast(gcsafe).}:
      var token: char
      while true:
        let got = read(shutdownPipe[0], addr token, 1)
        if got != -1:
          break
        if errno != EINTR:
          break
      dialOwnEndpoint(shutdownEndpointPath)

  proc wakeAcceptLoopForRetirement(endpointPath: string) {.gcsafe.} =
    ## The retirement decision, delivered the way SIGTERM is: set the flag
    ## the accept loop reads, write the byte its `poll` waits on, and dial
    ## for good measure. Runs on a connection worker, not in signal context,
    ## but every step is the handler's own and none can block.
    {.cast(gcsafe).}:
      shutdownRequested.store(true, moRelease)
      var token = '\0'
      if acceptWakePipe[1] >= 0:
        discard write(acceptWakePipe[1], addr token, 1)
      dialOwnEndpoint(endpointPath)

  proc waitForAnyConnection(acceptHandle: int;
      classListeners: seq[tuple[className: string; fd: cint]];
      changeFd: cint): ListenerReadiness =
    ## PARK UNTIL THERE IS A CONNECTION TO ACCEPT, OR UNTIL WE ARE STOPPING.
    ## Returns with no answer of its own: the caller re-reads the flag and
    ## calls `accept`, and both of those are the authority they always were.
    ##
    ## THIS IS THE GATE IN FRONT OF `accept`, and it exists because `accept`
    ## itself cannot be woken by anything that does not arrive over the
    ## endpoint. Waiting on the LISTENING DESCRIPTOR instead of on the
    ## endpoint's NAME is the whole of the difference: unlinking the socket
    ## file takes the name away and leaves the descriptor exactly as it was,
    ## so a `poll` on it is still answerable when a `connect` to the path is
    ## not.
    ##
    ## `POLLIN` ON A LISTENING AF_UNIX SOCKET MEANS "A COMPLETED CONNECTION
    ## IS QUEUED", and a queued connection is not withdrawn by a peer that
    ## goes away -- it is still handed out by `accept`, which then reads EOF.
    ## So the `accept` that follows a readable listener does not block, and
    ## the loop is not made to depend on that: a wait that somehow returned
    ## early only puts the caller back where it was before this gate
    ## existed.
    ##
    ## NO TIMEOUT, ON PURPOSE. A bounded wait would also fix the hang, and
    ## would leave the daemon ticking for the rest of its life for a flag
    ## that changes once. Both descriptors here are edges: the pipe is
    ## readable from the instant the handler writes into it and stays
    ## readable, because nobody drains it.
    ##
    ## EINTR IS A RETRY AND NOT A RESULT. Every other error returns, which
    ## hands the caller back to `accept` and to the consecutive-failure
    ## accounting that has always decided whether a listener is really dead.
    ##
    ## SEVERAL LISTENERS, ONE WAIT. The shared listener AND every class
    ## socket (`runquota_daemon/class_sockets`) are waited on together, with
    ## the pipe a reload writes when the class sockets change. The answer
    ## says which listeners have a connection queued and which report an
    ## error; without class sockets it is one more descriptor that is never
    ## readable.
    if acceptHandle < 0 and classListeners.len == 0:
      return ListenerReadiness(shared: true)
    var descriptors = newSeq[TPollfd]()
    descriptors.add(TPollfd(fd: cint(acceptHandle), events: POLLIN))
    if acceptWakePipe[0] >= 0:
      descriptors.add(TPollfd(fd: acceptWakePipe[0], events: POLLIN))
    if changeFd >= 0:
      descriptors.add(TPollfd(fd: changeFd, events: POLLIN))
    let firstClass = descriptors.len
    for listener in classListeners:
      descriptors.add(TPollfd(fd: listener.fd, events: POLLIN))
    while true:
      if poll(addr descriptors[0], Tnfds(descriptors.len), -1.cint) >= 0:
        break
      if errno != EINTR:
        # As before: hand the caller back to the shared `accept`.
        return ListenerReadiness(shared: true)
    result.shared = (descriptors[0].revents and
      (POLLIN or POLLERR or POLLHUP or POLLNVAL)) != 0
    for i in firstClass ..< descriptors.len:
      let events = descriptors[i].revents
      let listener = classListeners[i - firstClass]
      if (events and (POLLERR or POLLNVAL)) != 0:
        result.failedClass.add(listener)
      elif (events and POLLIN) != 0:
        result.readyClass.add(listener)

  proc installShutdownHandler(endpointPath: string) =
    ## Arms SIGTERM. Called after the endpoint is bound, because the waker
    ## has to have something to dial.
    shutdownRequested.store(false, moRelease)
    shutdownEndpointPath = endpointPath
    if not ensureShutdownPipe():
      # NO PIPE, NO WAKER, AND THEREFORE NO HANDLER. A handler that set a
      # flag nobody could act on would turn an immediate stop into a hang,
      # which is strictly worse than the default disposition it replaced.
      return
    # THE SAME RULE FOR THE ACCEPT LOOP'S PIPE, and it is the one that
    # carries the stop when the endpoint path has been unlinked. Without it
    # the only wake left is the dial, which is exactly the arrangement that
    # hung -- so a handler is not armed on half a mechanism either.
    if not ensureAcceptWakePipe():
      return
    # NOTHING LEFT OVER FROM THE LAST ARMING; see `drainShutdownPipe` and
    # `drainAcceptWakePipe`.
    drainShutdownPipe()
    drainAcceptWakePipe()
    createThread(shutdownWakerThread, shutdownWakerMain)
    shutdownWakerRunning = true
    signal(SIGTERM, onShutdownSignal)

  proc uninstallShutdownHandler() =
    ## Disarms SIGTERM and joins the waker, including on the paths where the
    ## accept loop ended for some other reason -- a dead listener, a test
    ## closing the endpoint -- and the waker is still parked on a pipe
    ## nobody would otherwise write to.
    ##
    ## THE DESCRIPTORS ARE NOT CLOSED HERE, and `ensureShutdownPipe` says
    ## why: closing them is what let a handler running concurrently on
    ## another thread write its byte into an unrelated descriptor. The
    ## token written below may therefore be left unread -- on the path
    ## where the waker had already gone on a signal's token, nobody is
    ## there to take it -- and it is the next ARMING that empties the pipe,
    ## which is the only moment an unread byte could do any harm.
    if shutdownPipe[1] >= 0:
      signal(SIGTERM, SIG_DFL)
      var token = '\0'
      discard write(shutdownPipe[1], addr token, 1)
    if shutdownWakerRunning:
      joinThread(shutdownWakerThread)
      shutdownWakerRunning = false

  # A SIGTERM WHILE THE DAEMON IS STILL STARTING IS HELD, NOT LOST AND NOT
  # LEFT TO ITS DEFAULT. `serve` binds its endpoint well before it can arm
  # the handler: the handler's waker needs a socket to dial, and in between
  # come the class sockets, the listening line and the threads `initDaemon`
  # starts. A SIGTERM in that window used to take the default disposition,
  # so the daemon died of 143 with its socket file still on disk, and the
  # next daemon on that path refused it ("private RunQuota endpoint already
  # exists"). A supervisor that stops a daemon that has only just started
  # lands there, and so did a test that started a daemon and stopped it at
  # once on a loaded macOS runner.
  #
  # THE FIX IS THE SIGNAL MASK, NOT AN EARLIER HANDLER. SIGTERM is blocked
  # from just before the first thread `serve` starts until the handler is
  # armed, so a SIGTERM sent in between stays pending and is delivered to
  # the handler at the unblock, which starts the orderly shutdown that
  # removes the socket. Blocking before the first thread matters: a thread
  # inherits its creator's mask, so every thread started in the window
  # keeps SIGTERM blocked for good, and the process-directed signal can
  # only reach the main thread, which unblocks it. A thread that did not
  # block it would take the signal with its default disposition, and the
  # hole would be back. An earlier handler would have to wake a loop that
  # does not exist yet. The early refusals before the block keep the
  # default disposition: such a daemon has bound nothing, so a SIGTERM
  # there has nothing to clean up.
  var termHeldUntilArmed = false

  proc holdTermUntilArmed() =
    ## Blocks SIGTERM on the calling thread (`serve`'s), so a SIGTERM sent
    ## before `releaseHeldTerm` stays pending instead of ending the process.
    var held, previous: Sigset
    discard sigemptyset(held)
    discard sigaddset(held, SIGTERM)
    termHeldUntilArmed = pthread_sigmask(SIG_BLOCK, held, previous) == 0

  proc releaseHeldTerm() =
    ## Unblocks SIGTERM again. Called right after the handler is armed, so a
    ## pending SIGTERM is delivered to it now, and on every path that leaves
    ## `serve` before the arming, where a pending SIGTERM takes its default
    ## disposition as it always did. Idempotent.
    if termHeldUntilArmed:
      termHeldUntilArmed = false
      var held, previous: Sigset
      discard sigemptyset(held)
      discard sigaddset(held, SIGTERM)
      discard pthread_sigmask(SIG_UNBLOCK, held, previous)
else:
  # WINDOWS HAS NO SIGTERM, AND THAT IS NOT THE SAME AS HAVING NO STOP.
  #
  # `runquotad` is a Windows SERVICE under the shipped MSI, so the stop
  # request arrives through the Service Control Manager: the control handler
  # in `runquota_daemon/windows_service` sets an integer flag on an SCM
  # thread. Everything below is the Windows half of the same mechanism the
  # POSIX arm implements -- observe the request, and WAKE THE BLOCKING
  # ACCEPT so the loop can act on it.
  #
  # The wake is the whole difficulty here exactly as it is on POSIX, and the
  # answer is the same one: dial our own endpoint. The accept loop is parked
  # in `ConnectNamedPipe`, which returns when any client opens the pipe, so
  # one `CreateFileW` against our own pipe name -- opened, then closed,
  # carrying no frames -- is what lets the loop look at the flag.
  #
  # A WATCHER THREAD RATHER THAN A CALLBACK. The SCM handler runs on a
  # thread Nim did not start; it must touch no Nim heap object and must
  # return promptly, so it cannot dial anything itself. It sets an integer;
  # this thread, an ordinary Nim thread, is what turns that integer into a
  # connection. The poll interval is what bounds the delay between `sc stop`
  # and the accept returning, and 50 ms is far inside the SCM's 20-second
  # re-armed grace.
  #
  # THE WATCHER EXISTS ONLY UNDER THE SCM. A console run has nothing to
  # watch -- `windowsServiceStopRequested` is permanently false there -- so
  # arming one would be a thread that sleeps for the life of the daemon and
  # a join to wait for at shutdown, both for a flag that cannot change.
  var
    shutdownRequested: Atomic[bool]
    shutdownWatcherThread: Thread[void]
    shutdownWatcherRunning = false
    shutdownWatcherStop: Atomic[bool]
    shutdownEndpointPath = ""
      ## Written once, before the watcher exists, and read only by it.

  proc shutdownWasRequested(): bool =
    shutdownRequested.load(moAcquire)

  proc dialOwnEndpoint(path: string) =
    ## One connection to our own named pipe, opened and dropped. It carries
    ## no frames and is never served: its only job is to make
    ## `ConnectNamedPipe` return so the loop can look at the flag.
    ##
    ## Every failure is ignored on purpose, for the reason the POSIX arm
    ## gives: the dial is a WAKE-UP and not a request. If it cannot be made
    ## the accept loop stays parked until the next real connection arrives
    ## and then shuts down, which is the behaviour of the daemon before this
    ## existed and no worse than it.
    if path.len == 0:
      return
    {.cast(gcsafe).}:
      let handle = createFileW(newWideCString(path),
        GENERIC_READ or GENERIC_WRITE, 0, nil, OPEN_EXISTING, 0, Handle(0))
      if handle != INVALID_HANDLE_VALUE:
        discard closeHandle(handle)

  proc shutdownWatcherMain() {.thread.} =
    {.cast(gcsafe).}:
      while not shutdownWatcherStop.load(moAcquire):
        if windowsServiceStopRequested():
          shutdownRequested.store(true, moRelease)
          dialOwnEndpoint(shutdownEndpointPath)
          return
        sleep(50)

  proc wakeAcceptLoopForRetirement(endpointPath: string) {.gcsafe.} =
    ## The retirement decision, delivered the way the SCM stop is: set the
    ## flag the accept loop reads and open our own pipe so the parked
    ## `ConnectNamedPipe` returns and the loop looks at it.
    {.cast(gcsafe).}:
      shutdownRequested.store(true, moRelease)
      dialOwnEndpoint(endpointPath)

  proc waitForAnyConnection(acceptHandle: int;
      classListeners: seq[tuple[className: string; fd: cint]];
      changeFd: cint): ListenerReadiness =
    ## No class sockets are served here yet
    ## (`runquota_protocol.ClassSocketsServed`), and `ConnectNamedPipe` is
    ## the wait: hand the caller straight to the shared accept.
    discard acceptHandle
    discard classListeners
    discard changeFd
    ListenerReadiness(shared: true)

  proc installShutdownHandler(endpointPath: string) =
    ## Arms the SCM stop watch. Called after the endpoint is bound, because
    ## the watcher has to have something to dial.
    shutdownRequested.store(false, moRelease)
    shutdownWatcherStop.store(false, moRelease)
    shutdownEndpointPath = endpointPath
    if not runningAsWindowsService():
      return
    createThread(shutdownWatcherThread, shutdownWatcherMain)
    shutdownWatcherRunning = true

  proc uninstallShutdownHandler() =
    ## Stops the watcher and joins it, including on the paths where the
    ## accept loop ended for some other reason -- a dead listener, a test
    ## closing the endpoint -- and the watcher is still sleeping between
    ## polls. The join therefore costs at most one poll interval.
    if shutdownWatcherRunning:
      shutdownWatcherStop.store(true, moRelease)
      joinThread(shutdownWatcherThread)
      shutdownWatcherRunning = false

# ---------------------------------------------------------------------------
# The observation store is opened OFF the path to the endpoint.
#
# WHAT WAS WRONG. `serve` built the daemon -- and with it the store, whose
# open runs `pragma quick_check` over the WHOLE existing file -- before it
# bound the endpoint. The store is host-wide and grows for as long as the
# host builds: at 287-337 MB the check took 3-17 s warm and 148 s cold, and
# for all of it the daemon had no socket and had printed nothing. A client
# that starts a daemon and waits a bounded time for it (reprobuild waits
# 15 s) reported it unreachable.
#
# WHY DEFERRING IS ALLOWED. Degrade, never fail (`docs/database.md`, "Corruption
# handling"): a store that fails its check "degrades to no capture and the
# daemon keeps serving leases". Lease service never depended on the verdict;
# only capture does. So the endpoint binds and serves at once, and capture
# starts when the verdict arrives.
#
# WHAT IS KEPT. The check still runs, in full, on every start, and nothing
# is written into the store -- or read out of it -- before it has passed:
# until `installCapture` the daemon holds a `ssVerifying` store, which every
# store operation refuses exactly as it refuses a degraded one. Sessions
# registered in that window are served and not recorded.
#
# THE STARTUP LINES DO NOT CHANGE. Still exactly three, in the same order,
# with the same content: the listening line when the endpoint is bound, and
# the store's two lines when its verdict is in. A reader that consumes all
# three still learns the verdict from them; only the moment the first one
# appears has moved.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# The daemon's image digest, taken off the accept path.
#
# HASHING THE EXECUTABLE TAKES SECONDS WHERE IT IS SLOW, and it used to run
# on the main thread between the listening line and the accept loop: a
# client that had connected waited for the hash before its Hello was
# answered. Measured on the emulated windows-arm64 CI runner, Hello came
# back 3.7 s after spawn, every time, and
# `t_endpoint_serves_before_store_verification` failed on it.
#
# So a thread of its own takes it, still at startup -- the moment an
# installer cannot yet have renamed the file aside -- and only a
# `RetireDaemon` request, the one reader, waits for it. The result crosses
# threads as bytes in a fixed buffer, not as a string, because under ORC a
# string allocated here would be freed by another thread after this one
# exits (see `captureOpenerLock` below).
# ---------------------------------------------------------------------------

const imageDigestCapacity = 128
  ## "sha256:" and 64 hex digits fit with room to spare.
var imageDigestThread: Thread[void]
var imageDigestRunning = false
var imageDigestLock: Lock
var imageDigestCond: Cond
var imageDigestDone = false
var imageDigestBytes: array[imageDigestCapacity, char]
var imageDigestLength = 0

proc imageDigestMain() {.thread, gcsafe.} =
  let digest = imageDigestOf(getAppFilename())
  acquire(imageDigestLock)
  try:
    # An over-long value cannot be a digest this daemon wrote; recording it
    # as "" keeps the meaning `imageDigestOf` gives an unreadable image.
    imageDigestLength =
      if digest.len <= imageDigestCapacity: digest.len else: 0
    if imageDigestLength > 0:
      copyMem(addr imageDigestBytes[0], unsafeAddr digest[0],
        imageDigestLength)
    imageDigestDone = true
    broadcast(imageDigestCond)
  finally:
    release(imageDigestLock)

proc startImageDigest() =
  initLock(imageDigestLock)
  initCond(imageDigestCond)
  imageDigestDone = false
  imageDigestLength = 0
  createThread(imageDigestThread, imageDigestMain)
  imageDigestRunning = true

proc awaitImageDigest(): string =
  ## The digest `startImageDigest` is taking, once it is taken.
  if not imageDigestRunning:
    return ""
  acquire(imageDigestLock)
  try:
    while not imageDigestDone:
      wait(imageDigestCond, imageDigestLock)
    result = newString(imageDigestLength)
    if imageDigestLength > 0:
      copyMem(addr result[0], addr imageDigestBytes[0], imageDigestLength)
  finally:
    release(imageDigestLock)

proc stopImageDigest() =
  if imageDigestRunning:
    joinThread(imageDigestThread)
    imageDigestRunning = false
    deinitCond(imageDigestCond)
    deinitLock(imageDigestLock)

var captureOpenerThread: Thread[void]
var captureOpenerRunning = false
var captureCreateParent = false
  ## Written by `serve` before the thread is created, read only by it.

# THE OPENER OUTLIVES EVERYTHING IT ALLOCATED, and that is why it does not
# simply return once the store is installed. Under ORC every chunk belongs to
# the thread that allocated it, and freeing it dereferences that thread's
# allocator state, which dies with the thread (see the header of
# `runquota_observation_store/writer.nim`). This thread allocates state that
# lives for the daemon's whole life -- the store ref, the writer's path, the
# sampler's and sweeper's globals -- and other threads free it: the shutdown
# below resets the writer's path, a connection worker replaces a store report.
# `initDaemon` used to do this work on the main thread, which lives to the
# end. So the opener parks once its work is done, and `serve` releases and
# joins it only after the last of that state has been torn down.
var captureOpenerLock: Lock
var captureOpenerCond: Cond
var captureOpenerDone = false
  ## The store is installed and the writer threads (if any) are started.
var captureOpenerRelease = false
  ## `serve` has torn down everything the opener allocated; it may exit.

proc captureOpenerMain() {.thread, gcsafe.} =
  ## Opens the store, installs the result, and prints the two startup lines
  ## that report it. The slow part runs WITHOUT the daemon lock, so leases
  ## are served throughout; only the hand-over takes the lock.
  ##
  ## A FAILURE HERE MUST NOT TAKE THE HOST'S LEASE AUTHORITY WITH IT (see
  ## `connectionWorker`): it is reported as a store that could not be
  ## opened, which degrades to no capture and nothing worse.
  {.cast(gcsafe).}:
    var config: DaemonConfig
    var bootId = ""
    acquire(sharedDaemon.lock)
    try:
      config = sharedDaemon.daemon.config
      bootId = sharedDaemon.daemon.observationBootId
    finally:
      release(sharedDaemon.lock)
    var setup: CaptureSetup
    try:
      setup = openCapture(config, captureCreateParent, bootId)
    except CatchableError as error:
      setup = CaptureSetup(
        store: ObservationStore(path: config.observationDbPath,
          status: ssUnwritable,
          report: "runquota observation store " & config.observationDbPath &
            ": could not be opened (" & error.msg.replace("\n", " ") &
            "); capture disabled",
          schemaVersion: -1),
        hostId: "", hardwareId: "",
        identityReport: "runquota observation store " &
          config.observationDbPath &
          ": host identity and hardware profile not recorded; capture " &
          "disabled",
        users: @[])
    var storeLine = ""
    var identityLine = ""
    var journal: FleetJournalPlan
    acquire(sharedDaemon.lock)
    try:
      # MOVED, not copied: the store ref must end this block owned by the
      # daemon alone, so no reference count is left on this thread.
      sharedDaemon.daemon.installCapture(move setup)
      storeLine = sharedDaemon.daemon.observationStore.report
      identityLine = sharedDaemon.daemon.observationIdentityReport
      journal = planFleetJournal()
    finally:
      release(sharedDaemon.lock)
    applyFleetJournal(journal)
    try:
      echo storeLine
      echo identityLine
      flushFile(stdout)
    except CatchableError:
      discard
    acquire(captureOpenerLock)
    try:
      captureOpenerDone = true
      broadcast(captureOpenerCond)
      while not captureOpenerRelease:
        wait(captureOpenerCond, captureOpenerLock)
    finally:
      release(captureOpenerLock)

const endpointRefusedExitCode* = 3
  ## `serve` returns this when the rendezvous directory is not trustworthy.
  ## Distinct from a usage error (2) so a supervisor can tell "you asked for
  ## something impossible" from "the path you asked for belongs to someone
  ## else".

proc takeLifetimeLock(endpoint: Endpoint): cint =
  ## THE LIFETIME LOCK, for a daemon that binds a PRIVATE-scope endpoint
  ## itself: `flock(LOCK_EX | LOCK_NB)` on `<socket>.lock`, taken BEFORE the
  ## bind and held until the process exits. Returns the descriptor, or -1 where no lock applies.
  ##
  ## WHY THE LOCK AND NOT THE SOCKET. A daemon killed by `SIGKILL` leaves its
  ## socket behind, and the kernel releases its lock; so the lock, not the
  ## socket file, is what tells the next launcher whether a daemon is alive
  ## on this endpoint. Before the bind, so that a daemon that holds the lock
  ## and has not yet bound reads as "starting" rather than "gone".
  ##
  ## ONLY THE PRIVATE SCOPE. The host endpoint is provisioned and supervised
  ## -- a service manager, not a lock, decides who serves it -- and the
  ## provisioned service's behaviour does not change. (A host-scope bind
  ## does take the endpoint's START lock, `<socket>.start`, but only for the
  ## moments of the bind itself, inside `runquota_ipc.bindEndpoint`: it
  ## serialises the stale-socket probe, and says nothing about whether a
  ## daemon is alive afterwards.) The rendezvous directory is created and
  ## verified first, because the lock lives in it.
  ##
  ## Raises `OSError` (an `EndpointTrustError` when the lock is held or the
  ## lock file is not ours); `serve` turns either into a refusal.
  when defined(posix):
    if endpoint.kind != endpointUnixSocket:
      return -1
    let policy = rendezvousPolicy()
    if policy.scope != rendezvousPrivate:
      return -1
    ensureEndpointDir(endpoint, policy)
    acquireLifetimeLock(endpoint.path)
  else:
    discard endpoint
    -1

proc handToWorker(accepted: AcceptedConnection; socketClass = "") =
  ## The accept loop's last step for an admitted connection: a worker serves
  ## it, or it is refused at once. A refused connection is closed, its
  ## admission given back (which restarts the idle period and, under a
  ## requested retirement, may decide it), and counted as a failed
  ## connection with the reason. Its client sees the close instead of a hang
  ## (see "The connection workers" above).
  var failure = ""
  if enqueueConnection(accepted, socketClass, failure):
    return
  accepted.close()
  connectionEnded()
  noteConnectionFailure("runquota refused a connection" &
    (if socketClass.len > 0: " on the socket of class " & socketClass
      else: "") & ": " & failure)

proc serve*(config: DaemonConfig): int =
  # A SOCKET-ACTIVATION HAND-OVER THAT CANNOT BE SERVED IS REFUSED FIRST.
  # The descriptors were addressed to this process, so binding a socket of
  # its own instead would leave systemd's listener unserved while the unit
  # reads as running.
  let activated = config.socketActivation.requested
  if activated and config.socketActivation.refusal.len > 0:
    echo config.socketActivation.refusal
    flushFile(stdout)
    return endpointRefusedExitCode
  # THE RENDEZVOUS PATH IS CHECKED BEFORE ANYTHING ELSE STARTS. A daemon
  # that has already opened its observation store, minted a boot id and
  # spawned its writer thread has done work on behalf of a directory it is
  # about to refuse. `bindEndpoint` verifies again after creating the
  # directory; this one is about not getting that far.
  var refusal: string
  try:
    refusal = endpointDirectoryRefusal(config.endpoint)
  except EndpointTrustError as error:
    # A malformed explicit policy is a trust refusal too, before threads,
    # capture or an endpoint are created.
    refusal = error.msg
  if refusal.len > 0:
    echo refusal
    flushFile(stdout)
    return endpointRefusedExitCode
  # THE LISTENER SYSTEMD HANDED OVER, or THE LIFETIME LOCK, before any thread
  # starts: either can refuse, and a refusal should not have to stop
  # background work it started on behalf of an endpoint it will not serve.
  var listener: LocalListener
  var lifetimeLock = cint(-1)
  try:
    if activated:
      when defined(posix):
        listener = adoptListeningSocket(cint(config.socketActivation.fd),
          config.endpoint)
      else:
        # Unreachable: `takeSocketActivation` never requests it here.
        raise newException(OSError, "socket activation requires POSIX")
    else:
      lifetimeLock = takeLifetimeLock(config.endpoint)
  except OSError as error:
    echo error.msg
    flushFile(stdout)
    return endpointRefusedExitCode
  # THE CLASS SOCKETS ARE PLANNED BEFORE ANYTHING STARTS: an owner or group
  # the daemon cannot apply refuses the start (exit 2, like reservations
  # that do not fit) naming the class, the socket and what is missing, and
  # a refusal should not have to stop threads. Under socket activation they
  # are adopted here too, beside the shared socket, and checked against the
  # plan.
  var classPlans: seq[ClassSocketPlan] = @[]
  try:
    classPlans = planClassSockets(config.reservations, config.endpoint,
      rendezvousPolicy().scope, activated = activated)
    if activated:
      adoptClassSockets(classPlans, config.socketActivation.classFds,
        rendezvousPolicy())
  except ClassSocketProblem as error:
    echo "runquotad: " &
      (if config.hostConfigSource.len > 0: config.hostConfigSource & ": "
        else: "") & error.msg
    flushFile(stdout)
    if activated: listener.close()
    when defined(posix):
      releaseEndpointLock(lifetimeLock)
    return 2
  except EndpointTrustError as error:
    echo error.msg
    flushFile(stdout)
    stopClassSockets()
    if activated: listener.close()
    when defined(posix):
      releaseEndpointLock(lifetimeLock)
    return endpointRefusedExitCode
  # SIGTERM IS HELD FROM HERE UNTIL THE HANDLER IS ARMED: before the first
  # thread starts, so every thread started in between inherits the block.
  # See `holdTermUntilArmed`. The `defer` covers every return before the
  # arming; after it, the release is a no-op.
  when defined(posix):
    holdTermUntilArmed()
    defer: releaseHeldTerm()
  initLock(sharedDaemon.lock)
  initLock(sharedDaemon.fleetLock)
  initLock(sharedDaemon.leaseUseLock)
  initLock(sharedDaemon.growthLock)
  initConnectionQueue()
  # THE STORE IS NOT OPENED HERE. See `captureOpenerMain`.
  sharedDaemon.daemon = initDaemon(config, deferCapture = true)
  captureCreateParent = config.observationDbPath.len > 0
  var sharedBound = false
  var startRefusal = endpointRefusedExitCode
  try:
    if not activated:
      listener = bindEndpoint(config.endpoint)
      sharedBound = true
      # AFTER THE SHARED ENDPOINT, as the design orders it: the class
      # sockets sit in its directory, which binding it has verified.
      try:
        startClassSockets(classPlans, rendezvousPolicy())
      except ClassSocketProblem as error:
        startRefusal = 2
        raise newException(EndpointTrustError, "runquotad: " & error.msg)
  except EndpointTrustError as error:
    # Reachable when the directory changed underneath the pre-check above,
    # and when the endpoint PATH cannot be taken: another daemon is serving
    # it, something that is not a stale socket of ours is there
    # (`runquota_ipc.clearStaleSharedEndpoint`), or the host endpoint's
    # start lock cannot be opened or taken. Still a refusal rather
    # than a fallback, and the background threads `initDaemon` started are
    # stopped rather than stranded.
    echo error.msg
    flushFile(stdout)
    if sharedBound:
      listener.close()
    stopClassSockets()
    stopEstimateStore(sharedDaemon.daemon.estimateStore)
    stopAmbientSampler()
    stopRetentionSweeper()
    when defined(windows):
      if storeFileNarrowerActive(): stopStoreFileNarrower()
    stopObservationWriter()
    deinitLock(sharedDaemon.lock)
    deinitLock(sharedDaemon.fleetLock)
    deinitLock(sharedDaemon.leaseUseLock)
    deinitLock(sharedDaemon.growthLock)
    deinitConnectionQueue()
    when defined(posix):
      releaseEndpointLock(lifetimeLock)
    return startRefusal
  sharedDaemon.daemon.state = dsServing
  # THE LEASE FILE, AFTER THE ENDPOINT IS BOUND -- one endpoint, one writer --
  # and BEFORE any connection is served, so no grant precedes the charge of
  # the leases the previous daemon recorded as running.
  sharedDaemon.daemon.startLeaseFile()
  # AFTER the rendezvous directory exists and has been verified, because the
  # published table lives in it and is discovered the same way the socket is.
  sharedDaemon.daemon.startStatsPublisher()
  # AFTER the publisher exists, because the thread's whole job is to write
  # into it, and before any connection is accepted, because a key marked
  # dirty with nobody draining it would never reach the table.
  startAggregatePublisher()
  # The capacity text file, when one is named. It reads the daemon under
  # its lock and nothing else, so it can start once the daemon is serving.
  startMetricsWriter(config)
  startLeaseCpuReader(config)
  # THE DEGRADATION IS SAID OUT LOUD, and it is appended to the listening
  # line rather than printed on one of its own: the startup output is a
  # FIXED number of lines that readers consume by count, and a fourth line
  # would leave every reader of the third one misreading or blocked. An
  # operator sees, on the line they already read, whether this host's
  # endpoint is group-gated or owner-only.
  #
  # The published aggregate table is reported on THIS line for the same reason the
  # degradation is: the startup output is a FIXED THREE LINES that readers
  # consume by count, and a fourth would leave every reader of the third one
  # misreading or blocked. That rule has already cost this campaign one
  # defect (an unfolded `OSError.msg`), so a new subsystem appends rather
  # than announces.
  echo "runquotad listening " & config.endpoint.path &
    rendezvousDegradationReport() &
    (if activated: " (socket activation: descriptor " &
       $config.socketActivation.fd & ")" else: "") &
    classSocketReport() & "; " &
    statsPublisherReport(sharedDaemon.daemon.statsPublisher) & "; " &
    sharedDaemon.daemon.leaseFileReport() &
    # An ignored host file is a degradation too: said on this line.
    (if config.hostConfigIgnored.len > 0:
      "; HOST FILE IGNORED: " & config.hostConfigIgnored.replace("\n", " ")
    elif config.hostConfigSource.len == 0:
      "; no host file at " & config.hostConfigPath & ": built-in defaults"
    else: "") &
    # Keys of the host file this build skipped: the budget in force is not
    # quite the one the file says, so said where a degradation is said.
    (if config.hostConfigSkipped.len > 0:
      "; HOST FILE KEYS SKIPPED: " &
        config.hostConfigSkipped.skippedText()
    else: "") &
    # Said whether the host file is read, ignored or missing.
    (if earlierHostConfigNotice().len > 0:
      "; " & earlierHostConfigNotice()
    else: "")
  # The report is the "clear report" half of degrade-never-fail: a store that will not
  # open says so on stdout and the daemon carries on serving leases.
  #
  # EXACTLY THREE STARTUP LINES, ALWAYS, and the "always" is new with the socket write path.
  # It used to be three lines when a store path was given and one when it
  # was not — a distinction that stopped existing the moment capture became
  # ON WITHOUT ANY FLAG, because there is now always a store to report on,
  # including the one the operator turned off. A reader that has to guess
  # how many lines it will get is a reader that deadlocks on a daemon which
  # then goes quiet, so the count is fixed rather than conditional.
  #
  # The two lines after this one are the observation store's verdict, and
  # they are printed by `captureOpenerMain` once there IS one -- see there.
  # The listening line goes out now, on its own, so a reader that waits for
  # it is not made to wait for the store.
  flushFile(stdout)
  # WHICH BUILD THIS IS, taken from now on -- long before an installer could
  # rename the file aside -- by a thread of its own, so no client waits for
  # the hash. See `startImageDigest` and `RunQuotaDaemon.imageDigest`.
  startImageDigest()
  resetRetirementState()
  # A SOCKET-ACTIVATED DAEMON NEVER DIALS ITS OWN ENDPOINT. The dial is only
  # the faster of two wakes (the accept-wake pipe is the other, and the one
  # that always arrives); under systemd it is also a hazard: a dialled
  # connection still queued on systemd's listener when this process exits
  # makes systemd start the daemon again at once. An empty path is what
  # `dialOwnEndpoint` reads as "do not dial".
  let wakeDialPath = if activated: "" else: config.endpoint.path
  retirementEndpointPath = wakeDialPath
  # AFTER the endpoint is bound, because the waker has a socket to dial, and
  # before any worker exists, because the shutdown this arms is the one that
  # joins them.
  installShutdownHandler(wakeDialPath)
  # AND ONLY NOW IS SIGTERM UNBLOCKED: one sent since `holdTermUntilArmed`
  # is delivered to the handler here, and the accept loop's first flag
  # check sees it.
  when defined(posix):
    releaseHeldTerm()
  # `RUNQUOTA_EXIT_WITH_PARENT`: AFTER the handler is armed, because the watch
  # stops the daemon by sending it SIGTERM, and a SIGTERM that arrived before
  # the arming would take the default disposition instead of the orderly
  # shutdown below. A parent that died while the daemon was still starting is
  # caught on the watch's first tick, since the pid was recorded at start
  # (`takeExitWithParentRequest`). See `runquota_daemon/parent_watch`.
  startParentWatch(config.exitWithParentPid)
  # The workers the daemon starts with; more start as connections need them
  # (`enqueueConnection`). With none at all every connection would be refused,
  # so a daemon that cannot start even one does not serve.
  if startConnectionWorkers(connectionWorkerCount()) == 0:
    raise newException(ResourceExhaustedError,
      "runquotad cannot start any connection worker")
  # THE HOST LINK, both ends, once workers exist (each end takes the daemon
  # lock). Neither can stop the daemon: a listener that cannot bind leaves
  # every VM charged its full shape, a guest whose link fails keeps
  # admitting against its own budget, and both are reported by `status`.
  if config.vmLinkVsockPort > 0'u32:
    let problem = startVmLinkListener(config.vmLinkVsockPort)
    acquire(sharedDaemon.lock)
    sharedDaemon.daemon.vmLinkListening = problem.len == 0
    sharedDaemon.daemon.vmLinkError = problem
    release(sharedDaemon.lock)
  if config.linkHostPort > 0'u32:
    let problem = startHostLink(config.linkHostCid, config.linkHostPort,
      config.linkName, config.version, config.cpuSlots.value,
      config.memoryBytes.value, config.linkSampleMillis, 0'u32)
    if problem.len > 0:
      acquire(sharedDaemon.lock)
      sharedDaemon.daemon.vmLinkError = problem
      release(sharedDaemon.lock)
  # SERVICE_RUNNING IS REPORTED HERE AND NOWHERE EARLIER. The endpoint is
  # bound, the rendezvous directory has been verified, and a worker pool
  # exists to serve what the loop below accepts -- so this is the first
  # moment at which "running" is true. The observation store is NOT part of
  # that: it may still be under its open-time check, and leases do not wait
  # for it (a store failure degrades, never fails), so neither does the
  # SCM -- whose start timeout a cold check of a large store would otherwise exceed. Reporting it from the dispatcher thread instead would
  # make `sc start runquotad` succeed for a daemon that then refused its
  # endpoint and exited 3, which is precisely the class of failure the SCM
  # protocol exists to stop hiding.
  #
  # A no-op on POSIX and in any console run, which is why it needs no
  # `when`: `windows_service`'s POSIX arm and its not-a-service path both
  # answer nothing.
  reportWindowsServiceRunning()
  # AFTER the workers exist, so the daemon is already answering while the
  # store is checked; the accept loop below must not wait for it either.
  initLock(captureOpenerLock)
  initCond(captureOpenerCond)
  captureOpenerDone = false
  captureOpenerRelease = false
  createThread(captureOpenerThread, captureOpenerMain)
  captureOpenerRunning = true
  # `--idle-exit-after`: after the accept loop's wake is armed, because the
  # decision is delivered through it, and immediately before the `try` whose
  # `finally` joins it, so no path out of `serve` leaves it running. The
  # watcher polls the listener for a queued client before it decides, so it
  # is handed the descriptor the accept loop waits on.
  idleWatchListenerFd = listener.acceptWaitHandle
  startIdleWatch(config.idleExitAfterSeconds)
  try:
    # A FAILED ACCEPT IS USUALLY THE HOST TALKING, NOT THE LISTENER DYING.
    # `accept` reports the peer's problems as well as its own: ECONNABORTED
    # when a client goes away between connect and accept, EMFILE/ENFILE when
    # the machine is out of descriptors. None of those mean this daemon
    # should stop serving the leases it already granted — and EMFILE in
    # particular is reachable in exactly the conditions RunQuota exists for:
    # a wide build ran this host out of descriptors while these very numbers
    # were being measured.
    #
    # BUT A LISTENER THAT IS REALLY GONE MUST STILL END THE LOOP, or the
    # daemon spins hot on an fd that will never yield a connection again.
    # Consecutive failures are what distinguish the two: transient errors are
    # interleaved with successful accepts, a dead listener fails every time.
    const MaxConsecutiveAcceptFailures = 64
    var consecutiveFailures = 0
    # ASKED ONCE. The listener is bound for the life of this loop, so its
    # descriptor does not change; re-deriving it per iteration would only
    # add a variant-field read to the hot path.
    let acceptHandle = listener.acceptWaitHandle
    var classListeners = liveClassListeners()
    let classChangeFd = classSocketChangeFd()
    while true:
      # THE WAIT THAT MAKES THE FLAG OBSERVABLE. `accept` cannot be woken by
      # anything that does not arrive over the endpoint, so the loop waits
      # on the LISTENING DESCRIPTOR and on the shutdown wake pipe first, and
      # calls `accept` only once a connection is really queued. This is what
      # a SIGTERM reaches when the socket file has been unlinked -- the
      # dialled wake cannot be delivered then, and before this gate existed
      # the daemon stayed parked in `accept` until SIGKILL. See the section
      # headed "SIGTERM, and the orderly shutdown it now reaches".
      #
      # THE CLASS SOCKETS ARE WAITED ON IN THE SAME CALL, so the loop stays
      # one thread that parks once: a connection on any of them, the stop,
      # or a reload that changed them wakes it.
      let readiness = waitForAnyConnection(acceptHandle, classListeners,
        classChangeFd)
      # SIGTERM LEAVES BY THE SAME DOOR AS A DEAD LISTENER: it breaks the
      # loop, and everything below `finally` then happens exactly as it does
      # for every other way of ending. The flag is checked three times
      # because there are three places the signal can land relative to the
      # wait above and the `accept` below.
      if shutdownWasRequested():
        break
      var stopNow = false
      for failed in readiness.failedClass:
        let line = markClassListenerDead(failed.fd, "its descriptor " &
          "reported an error")
        if line.len > 0:
          noteConnectionFailure(line)
      for ready in readiness.readyClass:
        # ADMITTED BEFORE IT IS ACCEPTED, as on the shared listener below:
        # see the comment there.
        if shutdownWasRequested() or not admitConnection():
          stopNow = true
          break
        var accepted: AcceptedConnection
        try:
          accepted = acceptOnClassSocket(ready.fd)
        except CatchableError as error:
          # A failed accept on a class socket is the peer's or the host's
          # problem, as on the shared one; it does not end the loop. The
          # admission it took is given back.
          connectionEnded()
          noteConnectionFailure("runquota accept failed on the socket of " &
            "class " & ready.className & ": " & error.msg)
          continue
        if shutdownWasRequested():
          accepted.close()
          connectionEnded()
          stopNow = true
          break
        handToWorker(accepted, ready.className)
      if stopNow:
        break
      # THE SET IS RE-READ AFTER EVERY WAKE: a reload may have added a
      # socket or retired one (closed here, by this thread, which is the
      # only one that waits on it).
      classListeners = liveClassListeners()
      if not readiness.shared:
        continue
      # ADMITTED BEFORE IT IS ACCEPTED. The idle watcher decides only when no
      # connection is counted AND none is queued on a listener; a connection
      # this loop had taken off the backlog but not yet counted was neither,
      # and the watcher could decide in that instant and have it closed
      # unserved (seen once in twenty trials of
      # `tests/integration/t_idle_exit_queued_connection`). Counting it
      # first means a waiting client is always one or the other: queued
      # until this admission, counted from it. A retirement decided before
      # it leaves the connection queued, and closing the listener closes it,
      # exactly as accepting and closing it did. An accept that fails gives
      # the admission back (`connectionEnded`), which restarts the idle
      # period and, under a requested retirement, may decide it.
      #
      # ONLY WHERE THE WAIT ABOVE SAW A QUEUED CONNECTION. A named pipe
      # offers no descriptor to wait on (`acceptHandle < 0`) and its accept
      # PARKS until a client arrives; admitting first there would count the
      # parked accept as an open connection, and no idle exit or retirement
      # could ever be decided. That endpoint keeps the old order: accept,
      # then admit.
      let admittedFirst = acceptHandle >= 0
      if admittedFirst and not admitConnection():
        break
      var accepted: AcceptedConnection
      try:
        accepted = listener.acceptNativeConnection()
        consecutiveFailures = 0
      except CatchableError as error:
        if admittedFirst:
          connectionEnded()
        if shutdownWasRequested():
          # NOT A FAILURE AND NOT COUNTED AS ONE. An accept that failed
          # while this daemon was already stopping says nothing about the
          # health of the connection path, and `connections_failed` is read
          # by operators as if it did.
          break
        inc consecutiveFailures
        noteConnectionFailure("runquota accept failed: " & error.msg)
        if consecutiveFailures >= MaxConsecutiveAcceptFailures:
          echo "runquota endpoint stopped accepting after " &
            $consecutiveFailures & " consecutive failures: " & error.msg
          flushFile(stdout)
          break
        continue
      if shutdownWasRequested():
        # Either the waker's own connection or a real client that arrived in
        # the same instant. Neither will be served: closing it is what the
        # peer needs, and a peer that connected during a shutdown has to
        # retry against the next daemon whatever this one does.
        accepted.close()
        if admittedFirst:
          connectionEnded()
        break
      if not admittedFirst and not admitConnection():
        # RETIREMENT WAS DECIDED between the wait and here (named pipes
        # only, see above). The connection is closed unserved, exactly like
        # one that arrives during a SIGTERM: its peer retries against the
        # daemon that follows this one.
        accepted.close()
        break
      handToWorker(accepted)
  finally:
    # A RETIRING DAEMON FREES ITS ENDPOINT FIRST. It decided to go because
    # no client was connected, and the next client is the reason it is
    # going: that client starts the runquotad it ships, which can bind the
    # name only once this listener is closed (a named pipe is created with
    # FILE_FLAG_FIRST_PIPE_INSTANCE). Everything below -- joining idle
    # workers, draining the observation writer -- can take a moment, and
    # need not hold the name while it does. The store tolerates the overlap
    # through its busy timeout. SIGTERM and the SCM keep the old order.
    var listenerClosed = false
    if retirementWasDecided():
      listener.close()
      stopClassSockets()
      listenerClosed = true
      # AND ITS LEASE FILE, at once. No client is connected (that is the
      # decision), so nothing is left to record, and the daemon that follows
      # may already be starting: on Windows a file still mapped here could
      # not be replaced by it.
      acquire(sharedDaemon.lock)
      sharedDaemon.daemon.leaseFile.close()
      release(sharedDaemon.lock)
    # THE SCM'S STOP GRACE IS RE-ARMED BEFORE THE LONG PART BEGINS. What
    # follows joins a worker pool, stops four background threads and lets a
    # retention pass and an observation-store drain finish; under load that
    # is seconds, and the SCM kills a service that stops answering. The
    # control handler's own 20 s is measured from the STOP control, not from
    # here, so a shutdown that started late would otherwise inherit whatever
    # was left of it. A no-op in a console run and on POSIX.
    reportWindowsServiceStopping()
    # THE PARENT WATCH GOES BEFORE THE HANDLER IS DISARMED. A watcher that
    # fired after the disarm would meet SIGTERM's default disposition and
    # kill the process in the middle of the drain below; stopped first, its
    # only possible signal is one the armed handler still turns into a flag
    # this shutdown is already acting on. A no-op without a watch.
    stopParentWatch()
    # And the idle watch, for the same reason: whatever it would decide, this
    # shutdown is already doing, and it must not outlive `serve`.
    stopIdleWatch()
    # FIRST OF THE SHUTDOWN PROPER, so the handler is disarmed and the waker
    # joined before the shutdown does anything else. A second SIGTERM arriving mid-shutdown
    # then takes the default disposition, which is the right answer: an
    # operator who signals twice is asking for the stop to stop being
    # polite.
    uninstallShutdownHandler()
    # THE OPENER MUST HAVE FINISHED before the writer, sampler and sweeper
    # are stopped below, because it is what starts them: stopping them first
    # would let it start them again behind the shutdown. It also takes the
    # daemon lock, so this wait comes before that lock is taken here. A
    # shutdown that arrives during the store's check therefore waits for the
    # check -- a read in progress on that thread is not ours to interrupt
    # mid-way. It is JOINED at the very end; see `captureOpenerLock`.
    #
    # AND BEFORE THE CONNECTION WORKERS ARE JOINED. Installing the store
    # updates the owner ledger (`recordOwedOwner`), whose entries a worker
    # allocated when it answered a Hello; under ORC freeing them needs that
    # worker's allocator, which dies with the worker. A SIGTERM during the
    # store's check used to join the workers first, and the opener then
    # crashed the daemon (SIGSEGV) freeing their memory.
    if captureOpenerRunning:
      acquire(captureOpenerLock)
      try:
        while not captureOpenerDone:
          wait(captureOpenerCond, captureOpenerLock)
      finally:
        release(captureOpenerLock)
    stopConnectionQueue()
    # NOT WAITING FOR CLIENTS: see `endServedConnections`. Said in the log,
    # so a stop that still runs long can be told apart from one that ended
    # every client and then waited on something else.
    let ended = endServedConnections()
    if ended > 0:
      stderr.writeLine("runquotad: stopping; ended " & $ended &
        " client connection(s) still open")
    joinConnectionWorkers()
    # Both link threads take the daemon lock, so they go before it is taken
    # below and long before it is deinitialised.
    stopVmLinkListener()
    stopHostLink()
    # BEFORE the daemon lock is taken below, and before the writer is
    # stopped: this thread takes that lock itself, so joining it from
    # inside would deadlock, and its final drain needs the observation
    # writer still alive to flush.
    stopAggregatePublisher()
    # Also before the daemon lock: the text file writer takes it. The file
    # is left in place, like the published table: node-exporter's
    # `node_textfile_mtime_seconds` tells a reader how old it is.
    stopMetricsWriter()
    stopLeaseCpuReader()
    acquire(sharedDaemon.lock)
    try:
      sharedDaemon.daemon.state = dsStopping
      stopEstimateStore(sharedDaemon.daemon.estimateStore)
      stopAmbientSampler()
      # BEFORE the writer, and it matters. `stopRetentionSweeper` lets a
      # pass already in flight commit; stopping the writer first would
      # leave its final drain queued behind a transaction nothing was
      # waiting on any more.
      stopRetentionSweeper()
      when defined(windows):
        if storeFileNarrowerActive(): stopStoreFileNarrower()
      stopObservationWriter()
      # EVERY WRITER HAS STOPPED, so the pooled SQLite connections are idle
      # and nothing will take one again. Closing them is what checkpoints
      # each store's write-ahead log into its database file on the way out,
      # as the exit of each `sqlite3` run used to.
      closePooledConnections()
      # The FILE is deliberately left behind. A table whose publisher has
      # exited is STALE, not invalid, and a stale entry is a slightly worse
      # estimate rather than an incorrect admission — the anchor in its
      # header is what tells a reader which it is holding. Unlinking here
      # would turn "tolerate staleness", which is specified behaviour, into
      # a path nothing ever takes.
      sharedDaemon.daemon.statsPublisher.close()
      # The FILE stays too, and it matters more: it is what the next daemon
      # reads to charge the leases still running.
      sharedDaemon.daemon.leaseFile.close()
    finally:
      release(sharedDaemon.lock)
      # LAST, after the writer's state has been reset and every thread that
      # could free what the opener allocated has been joined.
      if captureOpenerRunning:
        acquire(captureOpenerLock)
        try:
          captureOpenerRelease = true
          broadcast(captureOpenerCond)
        finally:
          release(captureOpenerLock)
        joinThread(captureOpenerThread)
        captureOpenerRunning = false
        deinitCond(captureOpenerCond)
        deinitLock(captureOpenerLock)
      stopImageDigest()
      if not listenerClosed:
        listener.close()
        stopClassSockets()
      deinitLock(sharedDaemon.lock)
      deinitLock(sharedDaemon.fleetLock)
      deinitLock(sharedDaemon.leaseUseLock)
      deinitLock(sharedDaemon.growthLock)
      deinitConnectionQueue()
      # THE LIFETIME LOCK GOES LAST: until here this process still holds the
      # endpoint's directory files, and a launcher that saw the lock free
      # would treat whatever is left as stale. `runquotad` exits right after
      # `serve` returns, so this is the process's lifetime in practice; it is
      # released explicitly so an in-process caller that serves twice does
      # not refuse itself.
      when defined(posix):
        releaseEndpointLock(lifetimeLock)
  0
