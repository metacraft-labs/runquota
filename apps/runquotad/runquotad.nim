# First, so that on Windows the library search is restricted before any
# other module loads a library; see the module. Its initialisation
# does that; the call below asserts it again.
import runquota_core/library_search

import std/os
import std/[options, sets, strutils, tables]

import runquota_core
import runquota_core/byte_sizes
import runquota_daemon
import runquota_daemon/host_config
import runquota_daemon/host_link
import runquota_ipc

proc optionalRetentionBound(text: string): Option[int64] =
  ## A NEGATIVE VALUE TURNS THE BOUND OFF, AND ZERO DOES NOT. ``none``
  ## means "this bound does not apply"; a limit of zero is a legitimate
  ## instruction to keep nothing. They are different answers and an
  ## operator has to be able to give either, so the flag cannot spell one
  ## of them as the absence of the other.
  let value = parseBiggestInt(text)
  if value < 0: none(int64) else: some(value)

proc parseCpuShareGroupSpec(config: var DaemonConfig; spec: string): bool =
  let parts = spec.split("=", 1)
  if parts.len != 2 or parts[0].len == 0:
    return false
  config.cpuShareGroups[parts[0]] = cpuShareGroup(parts[0], milliCpu(parseUInt(
      parts[1])))
  config.budgetFlags.cpuShareGroups.incl(parts[0])
  true

proc byteCountFlag(option, given: string): Bytes =
  ## The value of a flag that takes an amount of memory: a size
  ## (`96GiB`) or, as the flags always took, a plain number of bytes, 0
  ## included. Anything else ends the daemon's start with exit 2.
  var value = 0'u64
  if not parseByteCount(given, value):
    echo "runquotad: " & byteSizeRefusal(option, given)
    quit 2
  bytes(value)

proc parseMachineSpec(config: var DaemonConfig; spec: string): bool =
  let parts = spec.split("=", 1)
  if parts.len != 2 or parts[0].len == 0:
    return false
  let fields = parts[1].split(",")
  if fields.len < 2 or fields.len > 4:
    return false
  var memory = 0'u64
  if not parseByteCount(fields[1], memory):
    echo "runquotad: " & byteSizeRefusal("--machine MEMORY_BYTES", fields[1])
    return false
  let ioSlots =
    if fields.len >= 3 and fields[2].len > 0:
      uint32(parseUInt(fields[2]))
    else:
      config.ioSlots
  let group =
    if fields.len >= 4 and fields[3].len > 0:
      fields[3]
    else:
      parts[0]
  config.machines[parts[0]] = machineCapacity(
    parts[0],
    milliCpu(parseUInt(fields[0])),
    bytes(memory),
    ioSlots,
    group
  )
  config.budgetFlags.machines = true
  true

const
  windowsServiceName* = "runquotad"
    ## The SCM name this image answers to, and the same string the
    ## packaging layer's `ServiceDef.name` carries into the MSI's
    ## `ServiceInstall` row. `packaging/runquota_dist.nim` is the one
    ## place it is written for the package; this is the one place it is
    ## written for the binary, and `tests/unit/t_packaging_contract`
    ## refuses a drift between them.

  windowsServiceLogFile* = r"C:\ProgramData\runquota-logs\runquotad.log"
    ## Where a service run's stdout and stderr go.
    ##
    ## A SIBLING OF THE HOST-WIDE STATE DIRECTORY, NOT A CHILD OF IT, and
    ## the distinction is the whole reason this constant is spelled out
    ## rather than derived from `hostWideStateDir`.
    ##
    ## `redirectStdioToFile` creates the log file's parent directory,
    ## because a process opening its own log is entitled to. It is NOT
    ## entitled to create `C:\ProgramData\runquota`:
    ## `resolveHostIdentity` refuses to create that directory on purpose
    ## ("a path any caller can create is a path any caller can create
    ## DIFFERENTLY, with whatever owner and mode the first starter
    ## happened to have"), and a log file placed inside it would perform
    ## exactly that provisioning as a side effect of opening a stream --
    ## silently, with the ACL of whoever started the daemon first. The
    ## host state directory is provisioned by the install step and by
    ## nothing else; see `docs`/the packaging runbook for the one command
    ## that does it on Windows.
    ##
    ## Spelled as a literal rather than through `%ProgramData%`: this
    ## string is used by the binary itself, but its POSIX-shaped cousin
    ## (`ServiceDef.execArgs`) is passed through verbatim by every service
    ## renderer, and a habit of writing environment references in
    ## service-visible paths is how `--root=%ProgramData%...` becomes a
    ## directory literally called `%ProgramData%` (as it once did in reprobuild).

when isMainModule:
  # `RUNQUOTA_EXIT_WITH_PARENT=1` -- FIRST, before anything else runs. The
  # parent is recorded at the earliest moment so a parent that dies while
  # this daemon is still starting is still noticed (the watch sees a pid
  # that differs from the one recorded here), and the variable is removed
  # from this process's environment before it can reach anything the daemon
  # starts. The watch itself is started by `serve` once SIGTERM is armed.
  # POSIX only; Windows ignores the variable. See
  # `runquota_daemon/parent_watch`.
  let exitWithParentPid = takeExitWithParentRequest()
  # systemd's `LISTEN_*` hand-over, read and removed just as early and for the
  # same reason: nothing this daemon starts may inherit a hand-over addressed
  # to this process. `serve` acts on it. See
  # `runquota_daemon/socket_activation`.
  let socketActivation = takeSocketActivation()

  # THE SCM CONNECTION IS MADE BEFORE ANYTHING IS PRINTED, and the order
  # is load-bearing rather than tidy.
  #
  # A Windows service inherits no standard handles. Nim's `File` write
  # RAISES when the underlying write does not complete, so the `echo` in
  # the `--version` arm below -- and `serve`'s three fixed startup lines,
  # and every usage error -- would abort the process rather than print.
  # Under the SCM that is indistinguishable from a daemon that crashed.
  #
  # `beginWindowsServiceHost` answers `false` for an ordinary console run
  # (the SCM's `ERROR_FAILED_SERVICE_CONTROLLER_CONNECT`, 1063) and on
  # POSIX, where the whole module is a set of stubs. Nothing below
  # changes shape in that case: no redirection, no status reports, and
  # the argument parser is untouched either way, so a flag means the same
  # thing under the SCM as it does at a prompt.
  discard hardenLibrarySearch()
  let runningAsService = beginWindowsServiceHost(windowsServiceName)
  if runningAsService:
    discard redirectStdioToFile(windowsServiceLogFile)

  let args = commandLineParams()

  # `--log-file PATH`: the file a DETACHED run writes to (`runquota daemon
  # start` passes one). Applied before anything below can print: a detached
  # daemon's inherited streams are either the starting process's -- which it
  # must not hold, or a caller reading that process's output to end of file
  # waits for the daemon to exit -- or pipes nobody reads. Parsed ahead of the
  # main loop for that reason, and skipped there. Under the SCM the service
  # log above already owns the streams.
  var logFile = ""
  for j in 0 ..< args.len - 1:
    if args[j] == "--log-file":
      logFile = args[j + 1]
  if logFile.len > 0 and not runningAsService:
    try:
      let dir = parentDir(logFile)
      if dir.len > 0:
        createDir(dir)
    except CatchableError:
      discard
    if not stdout.reopen(logFile, fmAppend) or
        not stderr.reopen(logFile, fmAppend):
      quit 2

  if args.len == 1 and args[0] in ["--version", "-V"]:
    echo versionLine("runquotad")
    quit 0

  var config = defaultDaemonConfig(defaultEndpoint())
  config.exitWithParentPid = exitWithParentPid
  config.socketActivation = socketActivation
  let usage = "usage: runquotad [--socket PATH] [--host-config PATH] [--cpu-milli N] [--memory-bytes SIZE] [--io-slots N] [--machine ID=CPU_MILLI,MEMORY_BYTES[,IO_SLOTS[,CPU_SHARE_GROUP]]] [--cpu-share-group ID=CPU_MILLI] [--pool NAME=UNITS] [--memory-pressure-source host|deterministic-file|unavailable] [--memory-pressure-file PATH] [--memory-pressure-required] [--memory-pressure-heavy-bytes SIZE] [--cpu-pressure-file PATH] [--load-file PATH] [--load-limit N|off] [--io-pressure-file PATH] [--memory-psi-file PATH] [--host-cpu-busy-file PATH] [--estimate-db PATH] [--observation-db PATH] [--no-write-stats] [--measurement NAME=on|off[,...]] [--ambient-sample-interval-millis N] [--profile-uncontended-pct N] [--metrics-textfile PATH] [--metrics-interval-millis N] [--pressure-long-wait-millis N] [--host-identity-file PATH] [--retention-sweep-interval-millis N] [--retention-max-deferred-sweeps N] [--retention-max-execution-age-millis N] [--retention-max-executions N] [--retention-max-ambient-sample-age-millis N] [--retention-max-ambient-samples N] [--idle-exit-after SECONDS] [--admission-max-wait-millis N] [--vm-link-vsock-port PORT] [--link-host vsock[:CID]:PORT] [--link-sample-millis N] [--link-name NAME] [--log-file PATH]"
  var measurementSwitches: seq[string]
  var i = 0
  while i < args.len:
    case args[i]
    of "--socket":
      if i + 1 >= args.len:
        echo usage
        quit 2
      # Resolve the path to an endpoint: a Unix-domain socket on POSIX, a
      # named pipe on Windows. A `\\.\pipe\...` value is used as-is; any other
      # path (e.g. a `.sock` path from a cross-platform caller) is mapped
      # deterministically onto a named pipe so the matching client agrees.
      config.endpoint = endpointForPath(args[i + 1])
      i += 2
    of "--host-config":
      # The host budget file, read at start and on every reload. The default
      # is the literal `hostConfigPath`; this names another for a test that
      # must not read -- or reload -- the host's real one. A named file must
      # exist (`hostConfigNamed`).
      if i + 1 >= args.len:
        echo usage
        quit 2
      config.hostConfigPath = args[i + 1]
      config.hostConfigNamed = true
      i += 2
    of "--cpu-milli":
      if i + 1 >= args.len:
        quit 2
      # Recorded as a FLAG rather than written into the budget: the host
      # file is laid under it below, and a reload re-applies it over the
      # file (`BudgetFlags`).
      config.budgetFlags.cpuSlots = some(milliCpu(parseUInt(args[i + 1])))
      i += 2
    of "--memory-bytes":
      if i + 1 >= args.len:
        quit 2
      config.budgetFlags.memoryBytes = some(byteCountFlag(args[i], args[i + 1]))
      i += 2
    of "--io-slots":
      if i + 1 >= args.len:
        quit 2
      config.ioSlots = uint32(parseUInt(args[i + 1]))
      i += 2
    of "--machine":
      if i + 1 >= args.len or not config.parseMachineSpec(args[i + 1]):
        echo usage
        quit 2
      i += 2
    of "--cpu-share-group":
      if i + 1 >= args.len or not config.parseCpuShareGroupSpec(args[i + 1]):
        echo usage
        quit 2
      i += 2
    of "--pool":
      if i + 1 >= args.len:
        quit 2
      let parts = args[i + 1].split("=", 1)
      if parts.len != 2:
        quit 2
      config.budgetFlags.pools[parts[0]] = uint32(parseUInt(parts[1]))
      i += 2
    of "--memory-pressure-source":
      if i + 1 >= args.len:
        quit 2
      case args[i + 1]
      of "host":
        config.pressureSource = pressureSourceHost
      of "deterministic-file":
        config.pressureSource = pressureSourceDeterministicFile
      of "unavailable":
        config.pressureSource = pressureSourceUnavailable
      else:
        echo "unknown memory pressure source: " & args[i + 1]
        quit 2
      i += 2
    of "--memory-pressure-file":
      if i + 1 >= args.len:
        quit 2
      config.pressureFile = args[i + 1]
      i += 2
    of "--cpu-pressure-file":
      # The CPU pressure signal predictive admission and widening are
      # corrected by: a file in `/proc/pressure/cpu`'s format (the default
      # path). Another path is for tests, which hold the signal where they
      # need it.
      if i + 1 >= args.len or args[i + 1].len == 0:
        echo "runquotad: --cpu-pressure-file needs a path\n" & usage
        quit 2
      config.cpuPressureFile = args[i + 1]
      i += 2
    of "--load-limit":
      # `admission.load-limit` for this launch, in the file's own spelling.
      # Recorded as a FLAG, as `--cpu-milli` is: a reload re-applies it over
      # the file.
      var limit = 0.0
      if i + 1 >= args.len or not parseLoadLimit(args[i + 1], limit):
        echo "runquotad: --load-limit needs a multiple of the logical " &
          "processors from " & $MinLoadLimit & " to " & $int(MaxLoadLimit) &
          ", such as 1.5, or off\n" & usage
        quit 2
      config.budgetFlags.loadLimit = some(limit)
      i += 2
    of "--load-file":
      # The host's one-minute load, which the host-load ceiling over every
      # grant compares with `admission.load-limit`: a file in
      # `/proc/loadavg`'s format (its first field is read). The default
      # path means the platform's own reading (`/proc/loadavg` on Linux,
      # `getloadavg` on macOS, the damped PDH figure on Windows); another
      # path replaces it on every platform, for tests, which must not read
      # the shared host's load.
      if i + 1 >= args.len or args[i + 1].len == 0:
        echo "runquotad: --load-file needs a path\n" & usage
        quit 2
      config.loadFile = args[i + 1]
      i += 2
    of "--io-pressure-file":
      # The I/O pressure signal behind the I/O admission gate, read as a
      # file in `/proc/pressure/io`'s format (its `some` line). The default
      # path means the platform's own signal (Linux PSI, the macOS IOKit
      # busy share, Windows `% Idle Time`); another path is for tests.
      if i + 1 >= args.len or args[i + 1].len == 0:
        echo "runquotad: --io-pressure-file needs a path\n" & usage
        quit 2
      config.ioPressureFile = args[i + 1]
      i += 2
    of "--memory-psi-file":
      # The memory pressure signal behind the memory-pressure admission gate
      # (the `memory-pressure` measurement, Linux only), read as a file in
      # `/proc/pressure/memory`'s format (its `full` line). The default is
      # that file; another path is for tests. Not `--memory-pressure-file`,
      # which names the memory-pressure LEVEL file of
      # `--memory-pressure-source deterministic-file`.
      if i + 1 >= args.len or args[i + 1].len == 0:
        echo "runquotad: --memory-psi-file needs a path\n" & usage
        quit 2
      config.memoryPsiFile = args[i + 1]
      i += 2
    of "--host-cpu-busy-file":
      # The host's busy CPU share predictive admission takes background
      # demand from, as a percentage in a file, instead of the ambient
      # sampler: for tests, which cannot control what other tenants of a
      # shared host keep busy.
      if i + 1 >= args.len or args[i + 1].len == 0:
        echo "runquotad: --host-cpu-busy-file needs a path\n" & usage
        quit 2
      config.hostBusyFile = args[i + 1]
      i += 2
    of "--memory-pressure-required":
      config.pressureRequired = true
      i += 1
    of "--memory-pressure-heavy-bytes":
      if i + 1 >= args.len:
        quit 2
      config.memoryPressureHeavyBytes = byteCountFlag(args[i], args[i + 1])
      i += 2
    of "--estimate-db":
      if i + 1 >= args.len:
        quit 2
      config.estimateDbPath = args[i + 1]
      i += 2
    of "--observation-db":
      if i + 1 >= args.len:
        quit 2
      config.observationDbPath = args[i + 1]
      i += 2
    of "--log-file":
      # Applied before argument parsing; see `logFile` above.
      if i + 1 >= args.len:
        echo usage
        quit 2
      i += 2
    of "--no-write-stats":
      # THE OLDER SPELLING OF `--measurement capture=off`. Capture is on
      # by default, so this is how a daemon runs without a store; it takes no
      # argument and it wins over `--observation-db`, and an explicit
      # `capture=on` beside it is refused, so "disabled" is never a matter
      # of argument order.
      config.writeStatsDisabled = true
      i += 1
    of "--measurement":
      # A MEASUREMENT SWITCH, `NAME=on|off[,NAME=on|off...]`, repeatable and
      # applied in order after every other flag (see
      # `applyDaemonMeasurementSwitches`). The names are
      # `runquota_core/measurement`'s, shared with the client-side
      # `RUNQUOTA_MEASUREMENT`, so one value can be handed to both.
      if i + 1 >= args.len:
        echo "runquotad: --measurement needs NAME=on|off\n" & usage
        quit 2
      measurementSwitches.add(args[i + 1])
      i += 2
    of "--ambient-sample-interval-millis":
      # The FIXED cadence of ambient load sampling, independent of
      # execution boundaries. Overridable so a test can watch a load it
      # generates over seconds rather than over minutes; zero turns
      # ambient sampling off without disturbing execution capture.
      if i + 1 >= args.len:
        quit 2
      config.ambientSampleIntervalMillis = parseInt(args[i + 1])
      i += 2
    of "--metrics-textfile":
      # THE CAPACITY FIGURES IN PROMETHEUS TEXT FORMAT, for node-exporter's
      # textfile collector: rewritten every `--metrics-interval-millis`
      # (15 s) through a temporary file and a rename. Naming a file is what
      # turns the `metrics-export` measurement on; `metrics-export=off`
      # turns it off again.
      if i + 1 >= args.len or args[i + 1].len == 0:
        echo "runquotad: --metrics-textfile needs a path\n" & usage
        quit 2
      config.metricsTextfilePath = absolutePath(args[i + 1])
      i += 2
    of "--metrics-interval-millis":
      # How often that file is rewritten. Positive; a test shortens it.
      var millis = 0
      if i + 1 < args.len:
        try:
          millis = parseInt(args[i + 1])
        except ValueError:
          discard
      if millis <= 0:
        echo "runquotad: --metrics-interval-millis needs a positive " &
          "number of milliseconds\n" & usage
        quit 2
      config.metricsIntervalMillis = millis
      i += 2
    of "--pressure-long-wait-millis":
      # `pressure.long-wait`: a reported wait at least this long is counted
      # as long (default five minutes). Positive.
      var millis = 0'i64
      if i + 1 < args.len:
        try:
          millis = parseBiggestInt(args[i + 1])
        except ValueError:
          discard
      if millis <= 0:
        echo "runquotad: --pressure-long-wait-millis needs a positive " &
          "number of milliseconds\n" & usage
        quit 2
      config.pressureLongWaitMillis = uint64(millis)
      i += 2
    of "--profile-uncontended-pct":
      # The most of the host's CPU that everything other than a finished
      # execution may have used for its run to be folded into its command's
      # learned duration and CPU shape. 0..100; refused otherwise, because a
      # silently clamped value would change what the estimate learns from.
      if i + 1 >= args.len:
        echo "runquotad: --profile-uncontended-pct needs a percentage\n" & usage
        quit 2
      var pct = -1.0
      try:
        pct = parseFloat(args[i + 1])
      except ValueError:
        discard
      if pct < 0.0 or pct > 100.0:
        echo "runquotad: --profile-uncontended-pct " & args[i + 1] &
          " is not a percentage between 0 and 100"
        quit 2
      config.profileUncontendedPct = pct
      i += 2
    of "--retention-sweep-interval-millis":
      # THE CADENCE OF THE SCHEDULED PRUNE, and the off switch with it.
      # Retention bounds are configured in days, so an hourly pass is two
      # orders of magnitude finer than the thing it enforces and the exact
      # moment never matters; zero or negative turns retention off without
      # disturbing capture, which is the one state an operator who does
      # not want a daemon deleting rows needs to be able to say.
      if i + 1 >= args.len:
        quit 2
      config.retentionSweepIntervalMillis = parseInt(args[i + 1])
      i += 2
    of "--retention-max-deferred-sweeps":
      # How many consecutive sweeps a live lease may defer. A prune
      # competes for the disk the observed work runs on, so it waits for a
      # quiet tick -- but a machine that is never idle is exactly the one
      # whose store grows fastest, so the wait has a ceiling.
      if i + 1 >= args.len:
        quit 2
      config.retentionMaxDeferredSweeps = parseInt(args[i + 1])
      i += 2
    of "--retention-max-execution-age-millis":
      if i + 1 >= args.len:
        quit 2
      config.retentionPolicy.maxExecutionAgeMillis =
        optionalRetentionBound(args[i + 1])
      i += 2
    of "--retention-max-executions":
      if i + 1 >= args.len:
        quit 2
      config.retentionPolicy.maxExecutions = optionalRetentionBound(args[i + 1])
      i += 2
    of "--retention-max-ambient-sample-age-millis":
      if i + 1 >= args.len:
        quit 2
      config.retentionPolicy.maxAmbientSampleAgeMillis =
        optionalRetentionBound(args[i + 1])
      i += 2
    of "--retention-max-ambient-samples":
      if i + 1 >= args.len:
        quit 2
      config.retentionPolicy.maxAmbientSamples =
        optionalRetentionBound(args[i + 1])
      i += 2
    of "--idle-exit-after":
      # A POSITIVE WHOLE NUMBER OF SECONDS, and nothing else. Zero would read
      # as "exit at once" to one person and "never" to another, so neither
      # is accepted; leaving the flag off is how a daemon never idles out.
      if i + 1 >= args.len:
        echo "runquotad: --idle-exit-after needs a value\n" & usage
        quit 2
      var seconds = 0
      try:
        seconds = parseInt(args[i + 1])
      except ValueError:
        seconds = 0
      # The upper bound only keeps the period in milliseconds inside an
      # int64; it is about 292 million years.
      if seconds <= 0 or seconds > int(high(int64) div 1000):
        echo "runquotad: --idle-exit-after needs a positive whole number " &
          "of seconds, got: " & args[i + 1] & "\n" & usage
        quit 2
      config.idleExitAfterSeconds = seconds
      i += 2
    of "--admission-max-wait-millis":
      # THE STARVATION BOUND: a queued request that has waited this long goes
      # before its owner's other requests, and capacity is held for it. A
      # whole number of milliseconds, so a test can bound a wait in seconds
      # rather than minutes; zero turns the bound off, which an operator says
      # on purpose and a typo cannot (a value that does not parse is
      # refused).
      if i + 1 >= args.len:
        echo "runquotad: --admission-max-wait-millis needs a value\n" & usage
        quit 2
      var millis = -1'i64
      try:
        millis = parseBiggestInt(args[i + 1])
      except ValueError:
        millis = -1'i64
      if millis < 0:
        echo "runquotad: --admission-max-wait-millis needs a non-negative " &
          "whole number of milliseconds, got: " & args[i + 1] & "\n" & usage
        quit 2
      # A FLAG, over the host file's `admission.max-wait`, for this launch and
      # across reloads (`BudgetFlags`).
      config.budgetFlags.admissionMaxWaitMillis = some(millis)
      i += 2
    of "--vm-link-vsock-port":
      # HOST side of the VM link: accept guest daemons' links on this vsock
      # port. Off (0) by default, and then every registered VM is charged
      # its full shape.
      if i + 1 >= args.len:
        echo "runquotad: --vm-link-vsock-port needs a value\n" & usage
        quit 2
      try:
        config.vmLinkVsockPort = uint32(parseUInt(args[i + 1]))
      except ValueError, RangeDefect:
        echo "runquotad: --vm-link-vsock-port needs a port number, got: " &
          args[i + 1] & "\n" & usage
        quit 2
      i += 2
    of "--link-host":
      # GUEST side: report this daemon's grants to the host daemon's link.
      if i + 1 >= args.len:
        echo "runquotad: --link-host needs a value\n" & usage
        quit 2
      let problem = parseLinkHost(args[i + 1], config.linkHostCid,
        config.linkHostPort)
      if problem.len > 0:
        echo "runquotad: " & problem & "\n" & usage
        quit 2
      i += 2
    of "--link-sample-millis":
      # Also send the guest's busy CPU and pressure every N ms. Off by
      # default: a periodic measurement stays off until it is shown to cost
      # less than the measurement budget.
      if i + 1 >= args.len:
        echo "runquotad: --link-sample-millis needs a value\n" & usage
        quit 2
      var millis = -1
      try:
        millis = parseInt(args[i + 1])
      except ValueError:
        millis = -1
      if millis < 0:
        echo "runquotad: --link-sample-millis needs a non-negative whole " &
          "number of milliseconds, got: " & args[i + 1] & "\n" & usage
        quit 2
      config.linkSampleMillis = millis
      i += 2
    of "--link-name":
      if i + 1 >= args.len:
        echo "runquotad: --link-name needs a value\n" & usage
        quit 2
      config.linkName = args[i + 1]
      i += 2
    of "--host-identity-file":
      # Where this machine's opaque `host_id` is kept. Overridable so a
      # test can run against a scratch identity instead of reading, or
      # creating, the operator's real one.
      if i + 1 >= args.len:
        quit 2
      config.hostIdentityFilePath = args[i + 1]
      i += 2
    of "--help", "-h":
      # The one environment variable that changes the daemon's LIFETIME is
      # named here, beside the flags, because it is set by whoever starts
      # the daemon and a reader of `--help` is that person. The full list
      # is the book's reference/environment_variables page.
      echo "runquotad " & versionString() & "\n" & usage & "\n\n" &
        "  --idle-exit-after SECONDS  begin the orderly shutdown (exit 0) once " &
        "no client connection has been open for SECONDS, counted from start-up " &
        "or from the moment the last connection closed; without it the daemon " &
        "never idles out\n" &
        "  --admission-max-wait-millis N  the starvation bound: a request " &
        "queued this long is served before its user's others (default " &
        "120000; 0 turns the bound off); overrides the host file's " &
        "admission.max-wait\n" &
        "  --load-limit N|off  grant no new host lease while the one-minute " &
        "load is above N times the logical processors (default 1.5); " &
        "overrides the host file's admission.load-limit\n" &
        "  --vm-link-vsock-port PORT  accept links from the RunQuota daemons " &
        "of registered virtual machines on this vsock port (default: none; " &
        "an unlinked VM is charged its full shape)\n" &
        "  --link-host vsock[:CID]:PORT  in a virtual machine: report this " &
        "daemon's grants to the host daemon at that vsock address (CID " &
        "default 2, the host)\n" &
        "  --link-sample-millis N  with --link-host, also report busy CPU and " &
        "CPU pressure every N ms (default 0: only when grants change)\n\n" &
        "environment:\n" &
        "  " & exitWithParentEnvVar & "=1  stop (as on SIGTERM) when the " &
        "process that started runquotad exits; POSIX only, ignored on Windows\n" &
        "  " & exitWithParentPidEnvVar &
            "=PID  expected owner recorded before spawning\n" &
        "  " & listenPidEnvVar & ", " & listenFdsEnvVar & "  systemd socket " &
        "activation (sd_listen_fds(3)): with " & listenPidEnvVar &
            " equal to " &
        "this pid and " & listenFdsEnvVar &
            "=1, serve the listening socket on " &
        "descriptor 3 instead of binding one; it must be bound at the " &
        "configured endpoint (--socket); POSIX only"
      quit 0
    else:
      echo "unknown runquotad argument: " & args[i]
      quit 2

  let measurementProblem =
    config.applyDaemonMeasurementSwitches(measurementSwitches)
  if measurementProblem.len > 0:
    echo "runquotad: " & measurementProblem & "\n" & usage
    quit 2

  # The host's budget, between the built-in defaults and the flags, so that
  # a flag still overrides it for one launch. Read after the flags
  # because one of them (`--host-config`) says where it is. A malformed file
  # stops the daemon: a budget that is silently half-read looks configured and
  # is not. Without `--host-config` a missing file is the ordinary case and
  # changes nothing; a missing file that `--host-config` named (whatever the
  # path) stops it too.
  try:
    let host = readHostConfig(config.hostConfigPath,
      named = config.hostConfigNamed)
    config.resolveBudget(host)
    config.hostConfigSource = host.sourcePath
    config.hostConfigIgnored = host.ignoredReason
    # A KEY THIS BUILD DOES NOT MODEL is named and skipped, not a refusal:
    # a newer release's key must not stop an older daemon. Named on the
    # listening line, which keeps the startup at three lines.
    config.hostConfigSkipped = host.skipped
  except HostConfigError as err:
    echo "runquotad: " & err.msg
    quit 2

  # `serve` reports SERVICE_RUNNING once it is bound and serving, and
  # watches for the SCM's stop; this is the other end of that handshake.
  # The exit code is handed back so `serviceMain` reports SERVICE_STOPPED
  # with it -- a process that merely exits leaves the SCM to infer the
  # stop from process death, which it logs as an error even for a clean
  # one. A no-op in a console run and on POSIX.
  let exitCode = serve(config)
  endWindowsServiceHost(exitCode)
  quit exitCode
