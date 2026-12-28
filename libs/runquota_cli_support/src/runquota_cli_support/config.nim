## `runquota config`: read, change and reload the host budget file.
##
## The file is `hostConfigPath` (`<Program Files>\runquota\etc\runquotad.toml`,
## `/etc/runquota/runquotad.toml`); its shape and precedence are documented
## in `docs/book-isonim/content/usage_guide/daemon.md`, "Configuring the
## budget". This verb is one of the file's writers, beside the installers and
## the operator's editor.
##
## THREE RULES, and each is somebody else's code doing the checking:
##
## * AN EDIT IS VALIDATED BY THE DAEMON'S OWN READER before it is written
##   (`editHostConfig` runs `parseHostConfig` over the edited text), so this
##   verb cannot write a file the daemon would refuse to start on.
## * THE WRITE IS ATOMIC AND NEVER CREATES THE DIRECTORY
##   (`writeHostConfigAtomically`). The directory's owner and ACL are the
##   install step's to decide; on a host where it is missing the verb says
##   so and writes nothing.
## * A CHANGE IS PUT IN FORCE BY ASKING THE RUNNING DAEMON TO RELOAD
##   (`ReloadHostConfig`), the same request `runquota config reload` sends.
##   The daemon then re-reads the file itself; nothing here tells it a value.

import std/[cpuinfo, json, options, os, strutils, tables]

import runquota_client
import runquota_core
from runquota_ipc import defaultEndpoint
import runquota_daemon/host_config
import runquota_daemon/host_file_trust
import runquota_daemon/cpu_pressure
import runquota_daemon/host_load
import runquota_daemon/host_memory
import runquota_daemon/reload_report

const
  # One synopsis per `config` sub-verb, so the CLI's verb table
  # (`verb_help`) can give each its own `--help`; `configUsage` is all of
  # them, in the order the general usage shows them.
  configPathSynopsis* = "  runquota config path\n"
  configShowSynopsis* = "  runquota config show [--file PATH]\n"
  configSetSynopsis* =
    "  runquota config set KEY VALUE [--file PATH] [--no-reload]\n"
  configUnsetSynopsis* =
    "  runquota config unset KEY [--file PATH] [--no-reload]\n"
  configReloadSynopsis* =
    "  runquota config reload\n" &
    "    KEY is machine.memory_bytes (VALUE may be 96GiB, 512MiB, 64GB, ...),\n" &
    "    machine.cpu_milli, pools.NAME, admission.order (e.g.\n" &
    "    starvation,fair-share,arrival), admission.max-wait (e.g. 90s),\n" &
    "    admission.share-between-users (drf or none) or\n" &
    "    admission.small-jobs-pass (on or off). set/unset check the edit with the\n" &
    "    daemon's own reader, write the file atomically, and ask the running\n" &
    "    daemon to reload it; reload asks it to re-read a file edited by hand.\n"
  configUsage* = configPathSynopsis & configShowSynopsis & configSetSynopsis &
    configUnsetSynopsis & configReloadSynopsis

type
  ConfigOptions = object
    verb: string
    key: string
    value: string
    file: string
    reload: bool

proc parseConfigOptions(args: seq[string]; options: var ConfigOptions): bool =
  if args.len == 0:
    return false
  options = ConfigOptions(verb: args[0], file: hostConfigPath,
    reload: true)
  var positional: seq[string] = @[]
  var i = 1
  while i < args.len:
    case args[i]
    of "--file":
      if i + 1 >= args.len: return false
      options.file = args[i + 1]
      i += 2
    of "--no-reload":
      options.reload = false
      i += 1
    else:
      if args[i].startsWith("--"): return false
      positional.add(args[i])
      i += 1
  case options.verb
  of "path", "show", "reload":
    positional.len == 0
  of "set":
    if positional.len != 2: return false
    options.key = positional[0]
    options.value = positional[1]
    true
  of "unset":
    if positional.len != 1: return false
    options.key = positional[0]
    true
  else:
    false

proc builtinCpuMilli(): uint64 =
  uint64(max(1, countProcessors())) * 1000'u64

proc describeValue(value: uint64; memory: bool): string =
  if memory: $value & " (" & humanBytes(value) & ")" else: $value

proc showFile(path: string): int =
  echo "host configuration: " & path
  var host: HostConfig
  try:
    host = readHostConfig(path)
  except HostConfigError as err:
    echo "  " & err.msg
    echo "  a daemon will refuse to start on this file; a reload keeps " &
      "the budget it has"
    return 1
  let physical = hostPhysicalMemoryBytes(memoryProcRootFromEnvironment())
  let defaultMemory = defaultMemoryBudgetBytes(physical)
  if earlierHostConfigNotice().len > 0:
    echo "  " & earlierHostConfigNotice()
  if host.ignoredReason.len > 0:
    echo "  " & host.ignoredReason
  elif host.sourcePath.len == 0:
    echo "  (no file: every key is its built-in default)"
  echo "  machine.memory_bytes = " & (
    if host.memoryBytes.isSome: describeValue(host.memoryBytes.get, true)
    else: "unset -> default " & describeValue(defaultMemory, true) & ", " &
      (if physical > 0: $DefaultMemoryBudgetPercent & "% of " &
        humanBytes(physical) & " physical memory"
        else: "physical memory unreadable"))
  echo "  machine.cpu_milli    = " & (
    if host.cpuMilli.isSome: $host.cpuMilli.get
    else: "unset -> default " & $builtinCpuMilli() & " (" &
      $max(1, countProcessors()) & " logical processors)")
  for name, units in host.pools:
    echo "  pools." & name & " = " & $units
  echo "  admission.order = " & (
    if host.admissionOrder.isSome: host.admissionOrder.get.join(",")
    else: "unset -> default starvation,priority,cache-deadline,arrival")
  let maxWait = host.admissionMaxWaitMillis
  echo "  admission.max-wait = " & (
    if maxWait.isSome: $maxWait.get & "ms"
    else: "unset -> default 120s")
  echo "  admission.share-between-users = " & (
    if host.shareBetweenUsers.isSome: host.shareBetweenUsers.get
    else: "unset -> default drf")
  let smallJobs = host.admissionSmallJobsPass
  echo "  admission.small-jobs-pass = " & (
    if smallJobs.isSome: (if smallJobs.get: "on" else: "off")
    else: "unset -> default off")
  let predictive = host.admissionPredictive
  echo "  admission.predictive = " & (
    if predictive.isSome: (if predictive.get: "on" else: "off")
    else: "unset -> default off")
  let horizon = host.admissionHorizonMillis
  echo "  admission.horizon = " & (
    if horizon.isSome: $horizon.get & "ms"
    else: "unset -> default 10s")
  echo "  admission.pressure-high = " & (
    if host.pressureHighPct.isSome: $host.pressureHighPct.get
    else: "unset -> default " & $DefaultPressureHighPct)
  echo "  admission.pressure-low = " & (
    if host.pressureLowPct.isSome: $host.pressureLowPct.get
    else: "unset -> default " & $DefaultPressureLowPct)
  echo "  admission.pressure-floor = " & (
    if host.pressureFloorMilli.isSome: $host.pressureFloorMilli.get & " milli-CPU"
    else: "unset -> default a quarter of the CPU budget, at least 1000")
  let maxHold = host.pressureMaxHoldMillis
  echo "  admission.pressure-max-hold = " & (
    if maxHold.isSome: $maxHold.get & "ms"
    else: "unset -> default " & $DefaultPressureMaxHoldMillis & "ms")
  echo "  admission.pressure-hold-grants = " & (
    if host.pressureHoldGrantsLimit.isSome: $host.pressureHoldGrantsLimit.get
    else: "unset -> default one per " & $PressureHoldGrantsPerSlots &
      " CPU slots of the budget, at least " & $MinPressureHoldGrants)
  echo "  admission.load-limit = " & (
    if host.loadLimit.isSome: loadLimitText(host.loadLimit.get) &
      (if host.loadLimit.get <= LoadLimitOff: " (no host-load ceiling)"
        else: " x " & $max(1, countProcessors()) & " logical processors")
    else: "unset -> default " & $DefaultLoadLimit & " x " &
      $max(1, countProcessors()) & " logical processors")
  let memoryFloor = host.memoryFloorBytes
  echo "  memory.floor_bytes = " & (
    if memoryFloor.isSome: describeValue(memoryFloor.get, true)
    else: "unset -> default " & describeValue(DefaultMemoryFloorBytes, true))
  echo "  memory.warning = " & (
    if host.memoryWarningPct.isSome: $host.memoryWarningPct.get
    else: "unset -> default " & $DefaultMemoryWarningPct)
  echo "  memory.critical = " & (
    if host.memoryCriticalPct.isSome: $host.memoryCriticalPct.get
    else: "unset -> default " & $DefaultMemoryCriticalPct)
  # AFTER THE KEYS: what this build skipped, so a reader of the list above
  # is not left to think the file has nothing else.
  for entry in host.skipped:
    echo "  " & entry.skippedText()
  0

proc showDaemon(): int =
  ## The budget IN FORCE, which is the daemon's answer and not the file's:
  ## a flag can pin a key, and a file edited without a reload is not read
  ## yet. Read from the `topology` inspection subject, whose `host_config`
  ## object names the file and what the flags pin.
  if not daemonReachable(defaultEndpoint()):
    echo "in force: no runquotad answers at " & defaultEndpoint().path &
      "; the next one to start reads the file above"
    return 0
  try:
    var client = connectDefault()
    defer: client.close()
    let topology = parseJson(client.inspectionJson("topology"))
    for machine in topology["machines"]:
      if machine["id"].getStr == DefaultMachineId:
        echo "in force (runquotad at " & defaultEndpoint().path & "):"
        echo "  memory_bytes = " & describeValue(
          uint64(machine["memory_bytes"].getBiggestInt), true)
        echo "  cpu_milli    = " & $machine["cpu_milli"].getBiggestInt
    if topology.hasKey("pools"):
      for pool in topology["pools"]:
        # ANOTHER OWNER'S DECLARED POOL comes by its units only: its name
        # and owner are that owner's (`other_owner`).
        if pool{"other_owner"}.getBool:
          echo "  a pool another owner's open sessions declared = " &
            $pool["units"].getInt & " (for that owner's work alone)"
          continue
        # Where the cap comes from: a flag, the file, or -- for a pool
        # neither names -- the smallest capacity one owner's open sessions
        # declared. A declared pool is that owner's alone, so it is printed
        # once per owner, with the owner.
        let source = pool{"source"}.getStr
        let owner =
          if pool{"owner"}.isNil or pool{"owner"}.kind != JString:
            "an owner without credentials"
          else: "owner " & pool{"owner"}.getStr
        echo "  pools." & pool["name"].getStr & " = " &
          $pool["units"].getInt & (case source
            of "flag": " (pinned by a runquotad flag)"
            of "host-file": " (host file)"
            of "declared": " (declared by open sessions of " & owner &
              ", for that owner's work alone; naming it in the host file " &
              "overrides it and makes it one pool for every user)"
            else: "")
    if topology.hasKey("host_config"):
      let hostConfig = topology["host_config"]
      let source = hostConfig["source"].getStr
      echo "  read from: " & (if source.len > 0: source
        else: "no file (" & hostConfig["path"].getStr & " did not exist)")
      var pinned: seq[string] = @[]
      for key in hostConfig["pinned_by_flags"]:
        pinned.add(key.getStr)
      if pinned.len > 0:
        echo "  pinned by runquotad flags (the file's value is not in " &
          "force): " & pinned.join(", ")
    else:
      echo "  (this runquotad predates host-configuration reload)"
  except CatchableError as err:
    echo "in force: could not ask runquotad: " & err.msg
    return 1
  0

proc reloadDaemon(writtenPath: string): int =
  ## Ask the running daemon to re-read its file. 0 when it did, or when no
  ## daemon runs (the next one reads the file at start); 1 when it refused.
  if not daemonReachable(defaultEndpoint()):
    # A daemon on a PRIVATE endpoint is not this one: reprobuild starts one
    # per build on an unprovisioned Linux or macOS host, and it is reached
    # only with that build's RUNQUOTA_SOCKET. Said here, where the operator
    # would otherwise conclude no daemon runs at all.
    echo "no runquotad answers at " & defaultEndpoint().path &
      "; the next one to start reads " &
      (if writtenPath.len > 0: writtenPath else: "its host file") &
      " (a daemon on a private endpoint, such as one reprobuild started " &
      "for a single build, is reached with RUNQUOTA_SOCKET set to its socket)"
    return 0
  try:
    var client = connectDefault()
    defer: client.close()
    let answer = client.reloadHostConfig()
    echo "runquotad reloaded its host configuration: " & reloadReport(answer)
    # THE SKIPPED KEYS ARE READ HERE, from the file the daemon names, with
    # the same reader: the reload answer does not carry them, and an older
    # daemon would not send them. A file this client cannot read says
    # nothing; `runquota status` names them from the daemon.
    try:
      for entry in readHostConfig(answer.configPath).skipped:
        echo "  " & entry.skippedText()
    except CatchableError:
      discard
    if writtenPath.len > 0 and
        normalizedPath(answer.configPath) != normalizedPath(writtenPath):
      echo "note: that daemon reads " & answer.configPath & ", not " &
        writtenPath & ", so the file written here is not in force"
    0
  except CatchableError as err:
    echo "runquotad did not reload: " & err.msg
    1

proc runConfig*(args: seq[string]): int =
  var options: ConfigOptions
  if not parseConfigOptions(args, options):
    stderr.writeLine("unrecognised 'config' invocation\nusage:\n" &
      configUsage)
    return 2
  case options.verb
  of "path":
    echo options.file
    0
  of "show":
    let fileStatus = showFile(options.file)
    let daemonStatus = showDaemon()
    max(fileStatus, daemonStatus)
  of "reload":
    reloadDaemon("")
  else:
    # THE EDIT LOCK, from before the read until after the rename, so an edit
    # that overlaps another is applied to the file the other wrote and
    # neither is lost (see "The edit lock" in host_config). The reload is
    # asked for after the release: it needs no lock, and holding one across
    # a request to the daemon would make every other edit wait for it.
    # JUDGED BEFORE ANYTHING IS WRITTEN, the edit lock included. A file
    # another account could change is ignored by every reader, so an edit of
    # it would say "wrote" and change nothing; and the folder is judged for
    # writing, so nothing is made where another account could make entries
    # or swap what is written. Refused, with why. A folder that does not
    # exist is left to the lock, which names the install step that makes it.
    let readerNamedIt = not isHostsOwnConfigPath(options.file)
    let folder = parentDir(absolutePath(options.file))
    var fileRefusal, folderRefusal = ""
    let exists = fileExists(options.file)
    if dirExists(folder):
      if exists:
        fileRefusal = hostFileRefusal(options.file, readerNamedIt)
      folderRefusal = hostFolderRefusal(folder, readerNamedIt)
    if fileRefusal.len > 0:
      # The readers ignore it: an edit would change nothing they read.
      echo "runquota config " & options.verb & ": " &
        ignoredHostFileText(options.file, fileRefusal) & "; nothing written"
      return 1
    if folderRefusal.len > 0:
      # Writing is judged more strictly than reading: a file the readers
      # read may still be in a folder where nothing may be made.
      echo "runquota config " & options.verb & ": " & options.file &
        (if exists: " may not be written: " else: " may not be made: ") &
        folderRefusal & "; only an administrator (root), or for a file " &
        "named with --file the account that names it, may make entries " &
        "in its folder; nothing written"
      return 1
    var lock: HostConfigEditLock
    try:
      lock = acquireHostConfigEditLock(options.file)
    except HostConfigError as err:
      echo "runquota config " & options.verb & ": " & err.msg
      return 1
    var changed = false
    try:
      var text: string
      try:
        text = editHostConfig(options.file, options.key, options.value,
          unset = options.verb == "unset", changed)
      except HostConfigError as err:
        echo "runquota config " & options.verb & ": " & err.msg
        return 1
      except IOError as err:
        echo "runquota config " & options.verb & ": cannot read " &
          options.file & ": " & err.msg
        return 1
      # Between the read and the rename (a no-op unless a test asks for it).
      hostConfigEditPausePoint()
      if not changed:
        echo options.file & " already " & (if options.verb == "unset":
          "leaves " & options.key & " unset" else: "has " & options.key &
          " = " & options.value) & "; nothing written"
      else:
        try:
          writeHostConfigAtomically(options.file, text)
        except HostConfigError as err:
          echo "runquota config " & options.verb & ": " & err.msg
          return 1
        echo "wrote " & options.file
        # A file written into a folder another account may change is still
        # ignored by every reader: said, and a failure.
        let after = hostFileRefusal(options.file,
          readerNamedIt = not isHostsOwnConfigPath(options.file))
        if after.len > 0:
          echo "runquota config " & options.verb & ": " &
            ignoredHostFileText(options.file, after)
          return 1
    finally:
      lock.release()
    if options.reload and changed:
      reloadDaemon(options.file)
    else:
      0
