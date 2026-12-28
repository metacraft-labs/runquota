import std/[json, monotimes, options, os, osproc, sequtils, strutils, times]

import runquota_client
import runquota_client/pressure_text
import runquota_core
import runquota_core/standard_streams
import runquota_core/byte_sizes
import runquota_exec
import runquota_process
# NARROWED ON PURPOSE. A plain `import runquota_ipc` here makes
# `connectDefault` ambiguous against `runquota_client`'s, which is the
# transport-level one no CLI path should reach for.
from runquota_ipc import defaultEndpoint, defaultStatsTablePath
import runquota_ipc/daemon_pin
import runquota_protocol
import runquota_stats_table
import runquota_cli_support/stats
import runquota_cli_support/fleet_reader
import runquota_cli_support/fleet_ship
import runquota_cli_support/bench
import runquota_cli_support/stop_wait
import runquota_cli_support/config
import runquota_cli_support/nix_hook
import runquota_cli_support/run_command
import runquota_cli_support/jobserver_command
import runquota_cli_support/bridge_join
import runquota_cli_support/sizing_command
import runquota_cli_support/vm_command
import runquota_cli_support/expect_growth_command
import runquota_cli_support/endpoint_command
import runquota_cli_support/verb_help
export verb_help
import runquota_process/memory_cap_unit
import runquota_process/cgroup_placement
import runquota_core/memory_cap
import runquota_daemon/host_config

proc wantsVersion*(args: openArray[string]): bool =
  args.len == 1 and args[0] in ["--version", "-V"]

proc renderVersion*(programName: string): string =
  versionLine(programName)

proc renderUsage*(programName: string): string =
  ## The general usage: every command of the verb table (`verb_help`), in
  ## its order. Each verb's own help (`renderVerbHelp`) is rendered from the
  ## same entries, so the two cannot drift apart.
  programName & " " & versionString() & "\n" &
    "usage:\n" &
    "  " & programName & " --version\n" &
    "  " & programName & " --help, or " & programName &
      " VERB [SUB-VERB] --help for one verb's flags, exit statuses and\n" &
    "    output (exit 0; an unknown verb or sub-verb exits 2)\n" &
    renderSynopses(programName).strip(leading = false, trailing = true,
      chars = {'\n'})

proc printAdmissionCounters(statusJson: string) =
  ## `host_id:`, `total_rejected:` and `total_wait_micros:`, from the `status`
  ## inspection JSON, for a daemon that reports them (an older one does not,
  ## and prints nothing here). `host_id: none` when the daemon has no
  ## observation host id (capture off, the identity refused, or the store
  ## still being verified).
  let parsed = parseJson(statusJson)
  if parsed.kind != JObject or not parsed.hasKey("total_rejected"):
    return
  let hostId = parsed{"host_id"}
  echo "host_id: " &
    (if not hostId.isNil and hostId.kind == JString: hostId.getStr()
      else: "none")
  # `$` and not `getBiggestInt`: a saturated counter is past `int64`, and
  # std/json keeps such a number as its own text, which `$` prints as is.
  echo "total_rejected: " & $parsed["total_rejected"]
  echo "total_wait_micros: " & $parsed["total_wait_micros"]

proc memoryPressureGateLine(statusJson: string): string =
  ## The `memory_pressure_gate:` line of the memory-pressure gate, from the
  ## `status` inspection JSON's `memory_pressure_gate` member: "" when the
  ## daemon does not measure it (`null`) or predates it (no member),
  ## `memory_pressure_gate: unavailable` when the signal cannot be read, else
  ## the gate's state, the figure and the thresholds.
  let parsed = parseJson(statusJson)
  if parsed.kind != JObject:
    return ""
  let gate = parsed{"memory_pressure_gate"}
  if gate.isNil or gate.kind != JObject:
    return ""
  if not gate{"available"}.getBool():
    return "memory_pressure_gate: unavailable"
  "memory_pressure_gate: " &
    (if gate{"closed"}.getBool(): "closed" else: "open") &
    " (full " & $gate{"full_avg10"}.getFloat() & "%, closes above " &
    $gate{"high"}.getFloat() & "%, opens below " & $gate{"low"}.getFloat() &
    "%)"

proc printBackfillHold(statusJson: string) =
  ## The held request of the `starvation` rule, from the `status` inspection
  ## JSON: `backfill_hold: none`, or two lines, what it asks and since when
  ## the HOLD began (its queue wait beside it), and what is free and what
  ## work behind it may still take. Nothing for a daemon that does not
  ## report it.
  let parsed = parseJson(statusJson)
  if parsed.kind != JObject or not parsed.hasKey("backfill_hold"):
    return
  let hold = parsed["backfill_hold"]
  if hold.kind != JObject:
    echo "backfill_hold: none"
    return
  proc mib(node: JsonNode): string =
    $(node.getBiggestInt() div (1024 * 1024)) & "MiB"
  proc seconds(node: JsonNode): string =
    formatFloat(float(node.getBiggestInt()) / 1000.0, ffDecimal, 1) & "s"
  let who =
    if hold{"other_owner"}.getBool(): "another owner's request"
    else:
      "stats key " & hold{"stats_key"}.getStr() & ", group " &
        (if hold{"session_group"}.kind == JString:
          hold{"session_group"}.getStr() else: "none")
  let asks = hold["asks"]
  echo "backfill_hold: lease " & $hold["lease_id"].getBiggestInt() &
    " (" & who & ") asks cpu " & $asks["cpu_milli"].getBiggestInt() &
    "m, memory " & mib(asks["memory_bytes"]) & ", io " &
    $asks["io_slots"].getBiggestInt() & "; held for " &
    seconds(hold["held_millis"]) & " (since unix ms " &
    $hold["held_since_unix_millis"].getBiggestInt() & "), queued for " &
    seconds(hold["queued_millis"])
  let free = hold["free"]
  let allowance = hold["allowance"]
  echo "backfill_room: free cpu " & $free["cpu_milli"].getBiggestInt() &
    "m, memory " & mib(free["memory_bytes"]) & ", io " &
    $free["io_slots"].getBiggestInt() & "; others may still take cpu " &
    $allowance["cpu_milli"].getBiggestInt() & "m, memory " &
    mib(allowance["memory_bytes"]) & ", io " &
    $allowance["io_slots"].getBiggestInt() & "; granted past it " &
    $hold["granted_past"].getBiggestInt() & ", waiting behind it " &
    $hold["waiting_behind"].getBiggestInt()

proc printSessionGroups(statusJson: string) =
  ## One line per session group, from the `status` inspection JSON.
  let parsed = parseJson(statusJson)
  if parsed.kind != JObject or not parsed.hasKey("session_groups") or
      parsed["session_groups"].kind != JArray:
    return
  echo "admission_max_wait_millis: " &
    $parsed{"admission_max_wait_millis"}.getBiggestInt()
  let orderNode = parsed{"admission_order"}
  if not orderNode.isNil and orderNode.kind == JArray:
    var keys: seq[string] = @[]
    for key in orderNode:
      keys.add(key.getStr())
    echo "admission_order: " & keys.join(",")
  if parsed.hasKey("admission_share_between_users"):
    echo "admission_share_between_users: " &
      parsed{"admission_share_between_users"}.getStr()
  if parsed.hasKey("admission_oversubscription"):
    echo "admission_oversubscription: " &
      parsed{"admission_oversubscription"}.getStr() &
      " (CPU grants up to " &
      $parsed{"cpu_grant_limit_milli"}.getBiggestInt() & "m)"
  let classes = parsed{"classes"}
  if not classes.isNil and classes.kind == JArray:
    for class in classes:
      let reservation = class{"reservation"}
      echo "class: " & class{"name"}.getStr() &
        " reserved_cpu_milli=" & $reservation{"cpu_milli"}.getBiggestInt() &
        " reserved_memory_bytes=" &
          $reservation{"memory_bytes"}.getBiggestInt() &
        " lend=" & $reservation{"lend"}.getBool() &
        " held_cpu_milli=" & $class{"held_cpu_milli"}.getBiggestInt() &
        " held_memory_bytes=" & $class{"held_memory_bytes"}.getBiggestInt() &
        " borrowed_cpu_milli=" &
          $class{"borrowed_cpu_milli"}.getBiggestInt() &
        " borrowed_memory_bytes=" &
          $class{"borrowed_memory_bytes"}.getBiggestInt() &
        " protected_cpu_milli=" &
          $class{"protected_cpu_milli"}.getBiggestInt() &
        " protected_memory_bytes=" &
          $class{"protected_memory_bytes"}.getBiggestInt() &
        " queued=" & $class{"queued_leases"}.getBiggestInt() &
        " oldest_queued_wait_millis=" &
          $class{"oldest_queued_wait_millis"}.getBiggestInt() &
        " grants=" & $class{"grants_total"}.getBiggestInt() &
        " wait_total_millis=" & $class{"wait_total_millis"}.getBiggestInt() &
        " wait_max_millis=" & $class{"wait_max_millis"}.getBiggestInt()
  for group in parsed["session_groups"]:
    if group.isNil or group.kind != JObject:
      continue
    # `{}` answers nil for a missing key; `getBiggestInt` and `getStr` read
    # nil as 0 and "", but `.kind` does not, so test those two explicitly.
    let ownerNode = group{"owner_uid"}
    let deadlineNode = group{"cache_deadline_unix_millis"}
    let owner =
      if not ownerNode.isNil and ownerNode.kind == JInt:
        $ownerNode.getBiggestInt()
      else: "unknown"
    let deadline =
      if not deadlineNode.isNil and deadlineNode.kind == JInt:
        format(fromUnix(deadlineNode.getBiggestInt() div 1000).utc,
          "yyyy-MM-dd'T'HH:mm:ss'Z'")
      else: "none"
    let classNode = group{"class"}
    echo "session_group: " & group{"name"}.getStr() &
      " owner_uid=" & owner &
      " priority=" & group{"priority"}.getStr() &
      (if not classNode.isNil and classNode.kind == JString:
        " class=" & classNode.getStr() else: "") &
      " cache_deadline=" & deadline &
      " sessions=" & $group{"sessions"}.getBiggestInt() &
      " queued=" & $group{"queued_leases"}.getBiggestInt() &
      " active=" & $group{"active_leases"}.getBiggestInt() &
      " held_cpu_milli=" & $group{"held_cpu_milli"}.getBiggestInt() &
      " held_memory_bytes=" & $group{"held_memory_bytes"}.getBiggestInt() &
      " grants=" & $group{"grants_total"}.getBiggestInt() &
      " granted_cpu_milli_seconds=" &
        $group{"granted_cpu_milli_seconds"}.getBiggestInt() &
      " recent_cpu_milli_seconds=" &
        $group{"recent_cpu_milli_seconds"}.getBiggestInt() &
      " wait_total_millis=" & $group{"wait_total_millis"}.getBiggestInt() &
      " wait_max_millis=" & $group{"wait_max_millis"}.getBiggestInt() &
      " oldest_queued_wait_millis=" &
        $group{"oldest_queued_wait_millis"}.getBiggestInt()

proc virtualMachineLine(vm: JsonNode): string =
  ## A registered VM's `status` line: what the host charges it and why. An
  ## unlinked VM's line carries its capability gap, and a refused report of
  ## its process, while it stands, the process and the refusal.
  var line = "virtual_machine " & vm{"name"}.getStr() &
    ": lease=" & $vm{"lease_id"}.getBiggestInt() &
    " shape_cpu_milli=" & $vm{"shape_cpu_milli"}.getBiggestInt() &
    " memory_bytes=" & $vm{"memory_bytes"}.getBiggestInt() &
    " charged_cpu_milli=" & $vm{"charged_cpu_milli"}.getBiggestInt() &
    " link=" & vm{"link"}.getStr() &
    " counted_at=" & vm{"counted_at"}.getStr()
  let capability = vm{"capability"}
  if not capability.isNil and capability.kind == JString:
    line.add(" capability=\"" & capability.getStr() & "\"")
  let unreported = vm{"unreported_process"}
  if not unreported.isNil and unreported.kind == JObject:
    line.add(" unreported_process=" &
      $unreported{"process_id"}.getBiggestInt() & " unreported_problem=\"" &
      unreported{"problem"}.getStr() & "\"")
  line

proc printVirtualMachines(statusJson: string) =
  ## One line per registered VM (`virtualMachineLine`).
  let status = parseJson(statusJson)
  let vms = status{"virtual_machines"}
  if vms.isNil or vms.kind != JArray:
    return
  for vm in vms:
    echo virtualMachineLine(vm)

proc memoryCapUnitJson(units: seq[EnclosingUnit];
                       policies: seq[UnitPolicy]): JsonNode =
  result = newJArray()
  for i, unit in units:
    result.add(%*{"unit": unit.name, "user_manager": unit.userManager,
      "known": policies[i].known, "delegate": policies[i].delegate,
      "oom_policy": policies[i].oomPolicy, "problem": policies[i].problem,
      "unsafe": memoryCapUnsafeReason(policies[i])})

proc withEnforcement(daemonJson: string; record: EnforcementRecord;
                     measurement: MeasurementRecord;
                     memoryCapUnit: JsonNode = nil): string =
  ## The daemon's status object with the client's enforcement record added
  ## as `enforcement`, the measurement record as `measurement`, and, when
  ## placement is on, the enclosing unit's policy as `memory_cap_unit`. A
  ## daemon answer that is not a JSON object is wrapped rather than lost.
  try:
    let parsed = parseJson(daemonJson)
    if parsed.kind == JObject:
      parsed["enforcement"] = parseJson(record.toJson())
      parsed["measurement"] = parseJson(measurement.toJson())
      if not memoryCapUnit.isNil:
        parsed["memory_cap_unit"] = memoryCapUnit
      return $parsed
    return $(%*{"daemon": parsed, "enforcement": parseJson(record.toJson()),
      "measurement": parseJson(measurement.toJson())})
  except JsonParsingError:
    return $(%*{"daemon": daemonJson,
      "enforcement": parseJson(record.toJson()),
      "measurement": parseJson(measurement.toJson())})

proc statusMemoryCapMode(root: CgroupRoot; unitUnsafe: string):
    MemoryCapMode =
  ## The memory-cap mode `runquota status` reports: the host's, as a launch
  ## with a given command id and no `RUNQUOTA_MEMORY_CAP` would apply it
  ## under `root`, with `unitUnsafe` the answer for the units above it (""
  ## when not known yet or safe). The per-run variable is not the host's
  ## state, so it is not consulted. Pure after the host file is read:
  ## status asks no manager and records nothing for the launchers.
  let setting = launcherMemoryCapSetting()
  if setting.isSome:
    return setting.get
  narrowedDefaultMemoryCapMode(MemoryCapDefaultFacts(os: CurrentMemoryCapOs,
    explicitStatsKey: true, placementOff: root.state == crsOff,
    placementReason: root.reason,
    unitUnsafe: unitUnsafe)).mode

proc printWarnings(statusJson: string) =
  ## The daemon's `warnings`, one line each; an older daemon sends none.
  let warnings = parseJson(statusJson){"warnings"}
  if not warnings.isNil and warnings.kind == JArray:
    for warning in warnings:
      echo "warning: " & warning.getStr().replace('\n', ' ')

proc printPendingStore(observationsJson: string) =
  ## Since when the daemon has been checking its store. Not a warning: a
  ## large store takes minutes. One line that stays for hours is a stuck one.
  let observations = parseJson(observationsJson){"observations"}
  if observations{"store_status"}.getStr() == "verifying":
    echo "observation_store: " &
      observations{"store_report"}.getStr().replace('\n', ' ')

proc printStatus(json: bool): int =
  var client = connectDefault()
  defer: client.close()
  let status = client.daemonStatus()
  # THE SESSION GROUPS ARE INSPECTION OUTPUT, asked for separately and only of
  # a daemon that has them; an older daemon still answers the status above.
  let statusJson =
    if client.supportsSessionGroups(): client.inspectionJson("status")
    else: ""
  # THE ENFORCEMENT RECORD IS THIS CLIENT'S, not the daemon's: the cgroups
  # belong to the launching client and its user (`runquota_process/
  # enforcement`).
  #
  # THE MEMORY-CAP MODE the host file sets for this client's launchers goes
  # into the record too, so the record says whether a cap is off, advisory
  # or enforced here.
  # The mode is the one a launch with a given command id (`--stats-key`)
  # would apply: the file's, or the narrowed default, with the unit's
  # answer below once it is known (`statusMemoryCapMode`).
  # Read-only: a status query asks no manager and writes nothing.
  # The `qos` and `job-priority` switches are resolved by
  # `launcherEnforcementRecord`, the resolution every launcher and
  # Reprobuild's build header share (`launcher_enforcement`).
  let statusRoot = launcherCgroupRoot(mayAsk = false)
  var statusCapMode = statusMemoryCapMode(statusRoot, "")
  var enforcement = launcherEnforcementRecord(statusRoot,
    memoryCapMode = statusCapMode)
  # TRAP 2, the unit enclosing the task leaves: with placement on, the
  # unit's `Delegate=` and `OOMPolicy=` decide whether one task's cap kill
  # could stop the whole unit (`runquota_process/memory_cap_unit`).
  # Read here, by `systemctl show`, in full; a launch whose kill is only
  # the default reads a cached verdict instead and falls back to advisory.
  # Every unit above the root is checked, up to the user manager.
  var memoryUnits: seq[EnclosingUnit]
  var memoryUnitPolicies: seq[UnitPolicy]
  let placementOn = enforcement.placement == "on"
  if placementOn:
    memoryUnits = enclosingUnits(enforcement.cgroupRoot)
    if memoryUnits.len == 0:
      memoryUnits.add(EnclosingUnit())
    for unit in memoryUnits:
      memoryUnitPolicies.add(queryUnitPolicy(unit))
    let narrowed = statusMemoryCapMode(statusRoot,
      unitsUnsafeReason(memoryUnits, memoryUnitPolicies))
    if narrowed != statusCapMode:
      statusCapMode = narrowed
      enforcement = launcherEnforcementRecord(statusRoot,
        memoryCapMode = statusCapMode)
  if json:
    let daemonJson =
      if statusJson.len > 0: statusJson else: inspectionStatusJson(status)
    echo withEnforcement(daemonJson, enforcement, hostMeasurementRecord(),
      (if placementOn: memoryCapUnitJson(memoryUnits, memoryUnitPolicies)
        else: nil))
  else:
    echo "sessions: " & $status.activeSessions
    echo "leases: " & $status.activeLeases
    echo "supervisor_lost_leases: " & $status.supervisorLostLeases
    echo "finished_leases: " & $status.finishedLeases
    echo "total_granted: " & $status.totalGranted
    echo "total_finished: " & $status.totalFinished
    if statusJson.len > 0:
      try:
        printWarnings(statusJson)
      except JsonParsingError, ValueError:
        stderr.writeLine("runquota status: could not read the warnings: " &
          getCurrentExceptionMsg())
      try:
        printPendingStore(client.inspectionJson("observations"))
      except CatchableError:
        stderr.writeLine("runquota status: could not read the store's " &
          "state: " & getCurrentExceptionMsg())
      try:
        printAdmissionCounters(statusJson)
      except JsonParsingError, KeyError, ValueError:
        stderr.writeLine("runquota status: could not read the admission " &
          "counters: " & getCurrentExceptionMsg())
      try:
        printBackfillHold(statusJson)
      except JsonParsingError, KeyError, ValueError:
        stderr.writeLine("runquota status: could not read the held " &
          "request: " & getCurrentExceptionMsg())
      try:
        printVirtualMachines(statusJson)
      except JsonParsingError, KeyError, ValueError:
        stderr.writeLine("runquota status: could not read the virtual " &
          "machines: " & getCurrentExceptionMsg())
      try:
        printSessionGroups(statusJson)
      except JsonParsingError, KeyError, ValueError:
        # The counts above are already printed; a group table the daemon
        # sent in a shape this CLI does not read is reported, not fatal.
        stderr.writeLine("runquota status: could not read the session " &
          "groups: " & getCurrentExceptionMsg())
    # Windows: surface memory-pressure capability + current sample so operators
    # can see whether the host backend is wired in. Identical text on every
    # platform; the value differs based on which backend signed off on it.
    echo "memory_pressure_available: " &
        $client.capabilities.memoryPressureAvailable
    echo "memory_pressure_required: " & $client.capabilities.memoryPressureRequired
    try:
      echo "memory_pressure: " & client.inspectionJson("pressure")
    except CatchableError:
      discard
    # THE MEMORY-PRESSURE GATE (Linux PSI), when the daemon measures it:
    # after the line above, which readers take as the first one with this
    # label.
    if statusJson.len > 0:
      try:
        let line = memoryPressureGateLine(statusJson)
        if line.len > 0:
          echo line
      except JsonParsingError, ValueError:
        stderr.writeLine("runquota status: could not read the memory " &
          "pressure gate: " & getCurrentExceptionMsg())
    for line in enforcement.renderLines():
      echo line
    if placementOn:
      for i, unit in memoryUnits:
        for line in unitPolicyLines(unit, memoryUnitPolicies[i]):
          echo line
    for line in hostMeasurementRecord().renderLines():
      echo line
  0

proc parseCacheDeadline(text: string; unixMillis: var uint64): bool =
  ## `YYYY-MM-DDTHH:MM:SSZ`, in UTC. One spelling, the RFC 3339 one, so a
  ## launcher in any time zone writes the same instant the same way.
  try:
    let instant = parse(text, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc())
    let seconds = instant.toTime().toUnix()
    if seconds <= 0:
      return false
    unixMillis = uint64(seconds) * 1000'u64
    true
  except TimeParseError, ValueError:
    false

proc runSessionSet(args: seq[string]): int =
  ## `runquota session set GROUP [--priority LEVEL] [--cache-deadline TIME |
  ## --cache-ttl SECONDS]`: how a launcher keeps its session group's
  ## attributes current. Exit 0 on success, 1 when the daemon refuses or
  ## cannot be reached, 2 on bad arguments.
  if args.len < 1 or args[0].startsWith("-"):
    stderr.writeLine("runquota session set: name the session group first")
    return 2
  var update = UpdateSessionGroupMessage(group: args[0],
    priority: sessionPriorityNormal, cacheDeadlineChange: cacheDeadlineKeep)
  let problem = sessionGroupNameProblem(update.group)
  if problem.len > 0:
    stderr.writeLine("runquota session set: " & problem)
    return 2
  var i = 1
  while i < args.len:
    if i + 1 >= args.len:
      stderr.writeLine("runquota session set: " & args[i] & " needs a value")
      return 2
    let value = args[i + 1]
    case args[i]
    of "--priority":
      var priority: SessionPriority
      if not parseSessionPriority(value, priority):
        stderr.writeLine("runquota session set: --priority is one of " &
          "urgent, high, normal, low; got: " & value)
        return 2
      update.priorityPresent = true
      update.priority = priority
    of "--cache-deadline":
      if update.cacheDeadlineChange != cacheDeadlineKeep:
        stderr.writeLine("runquota session set: give --cache-deadline or " &
          "--cache-ttl once")
        return 2
      if value == "none":
        update.cacheDeadlineChange = cacheDeadlineClear
      else:
        var millis: uint64
        if not parseCacheDeadline(value, millis):
          stderr.writeLine("runquota session set: --cache-deadline is a UTC " &
            "time YYYY-MM-DDTHH:MM:SSZ, or none; got: " & value)
          return 2
        update.cacheDeadlineChange = cacheDeadlineSet
        update.cacheDeadlineUnixMillis = millis
    of "--cache-ttl":
      if update.cacheDeadlineChange != cacheDeadlineKeep:
        stderr.writeLine("runquota session set: give --cache-deadline or " &
          "--cache-ttl once")
        return 2
      var seconds: uint64
      try:
        seconds = parseBiggestUInt(value)
      except ValueError:
        stderr.writeLine("runquota session set: --cache-ttl is a whole " &
          "number of seconds; got: " & value)
        return 2
      if seconds > 1_000_000_000'u64:
        stderr.writeLine("runquota session set: --cache-ttl is too large: " &
          value)
        return 2
      update.cacheDeadlineChange = cacheDeadlineSet
      update.cacheDeadlineUnixMillis =
        uint64(epochTime() * 1000.0) + seconds * 1000'u64
    else:
      stderr.writeLine("runquota session set: unknown option " & args[i])
      return 2
    i += 2
  if not update.priorityPresent and update.cacheDeadlineChange == cacheDeadlineKeep:
    stderr.writeLine("runquota session set: nothing to change; give " &
      "--priority, --cache-deadline or --cache-ttl")
    return 2
  var client: RunQuotaClient
  try:
    client = connectDefault()
  except CatchableError as error:
    stderr.writeLine("runquota session set: no daemon answered: " & error.msg)
    return 1
  defer: client.close()
  try:
    let answer = client.updateSessionGroup(update)
    if update.priorityPresent:
      # The group's cgroup follows its priority (Linux): the weight of this
      # user's directory for the group, when one exists, changes now rather
      # than at the next tree placed in it. Only now that the daemon holds
      # the change, and under the cgroup root's exclusive lock, with the
      # priority read again there (`rewriteGroupWeight`), so neither a
      # launcher that read the older priority nor a concurrent set can
      # leave the older weight behind.
      var query = GroupPriorityQuery(client: addr client, group: answer.group)
      let problem = rewriteGroupWeight(launcherCgroupRoot(mayAsk = false),
        answer.group,
        answer.priority, query.groupPrioritySource())
      if problem.len > 0:
        stderr.writeLine("runquota session set: the priority is set, but " &
          "the group's cgroup weight was not changed: " & problem)
    echo "session_group: " & answer.group & " priority=" &
      sessionPriorityName(answer.priority) & " cache_deadline=" &
      (if answer.cacheDeadlinePresent:
        format(fromUnix(int64(answer.cacheDeadlineUnixMillis div 1000'u64)).utc,
          "yyyy-MM-dd'T'HH:mm:ss'Z'")
      else: "none") & " sessions=" & $answer.sessions
    0
  except RunQuotaClientError as error:
    let detail = client.lastDiagnostic.detail
    stderr.writeLine("runquota session set: refused: " & error.msg &
      (if detail.len > 0: " (" & detail & ")" else: ""))
    1

proc printInspection(subject: string; sessionId = sessionId(0)): int =
  var client = connectDefault()
  defer: client.close()
  echo client.inspectionJson(subject, sessionId)
  0

proc daemonProgramPath*(): string =
  let programName = addFileExt("runquotad", ExeExt)
  let sibling = getAppDir() / programName
  if fileExists(sibling):
    sibling
  else:
    programName

proc userDaemonLogFile*(): string =
  ## Where a daemon started by `runquota daemon start` writes its output.
  ##
  ## Per-user, because the user who ran the verb is the one who will look
  ## for it, and nothing here is host state: the host-wide state directory
  ## is provisioned by the install step and never created as a side effect
  ## (see `hostWideStateDir`), and the Windows service's log has its own
  ## fixed place (`windowsServiceLogFile`).
  when defined(windows):
    let base = getEnv("LOCALAPPDATA")
    (if base.len > 0: base else: getHomeDir() / "AppData" / "Local") /
      "runquota" / "runquotad.log"
  else:
    let base = getEnv("XDG_STATE_HOME")
    (if base.len > 0: base else: getHomeDir() / ".local" / "state") /
      "runquota" / "runquotad.log"

when defined(windows):
  import std/winlean

  proc spawnDetachedDaemon(program: string; args: seq[string]) =
    ## `CreateProcessW` with handle inheritance OFF.
    ##
    ## `osproc` always passes `bInheritHandles = TRUE`, and on Windows that
    ## hands the child EVERY inheritable handle in this process, not just
    ## the three standard ones it is given. This process's own stdout and
    ## stderr are among them, so a daemon started through `osproc` held the
    ## caller's pipe for its whole lifetime even with its own streams
    ## redirected: measured 2026-09-28, `runquota daemon start ... | cat`
    ## still never reached end of file. With inheritance off the daemon gets
    ## no handles of ours at all, and `--log-file` gives it its streams.
    const
      DetachedProcess = 0x00000008'i32
      CreateNewProcessGroup = 0x00000200'i32
    var commandLine = quoteShellWindows(program)
    for arg in args:
      commandLine.add(' ')
      commandLine.add(quoteShellWindows(arg))
    var startup: STARTUPINFO
    startup.cb = int32(sizeof(STARTUPINFO))
    var info: PROCESS_INFORMATION
    let wide = newWideCString(commandLine)
    if createProcessW(nil, wide, nil, nil, 0,
        DetachedProcess or CreateNewProcessGroup, nil, nil,
        startup, info) == 0:
      raiseOSError(osLastError(), "starting " & program)
    discard closeHandle(info.hThread)
    discard closeHandle(info.hProcess)

proc runDaemonPin*(args: seq[string]): int =
  ## `runquota daemon pin [RUNQUOTAD | --clear]`: the per-user image pin
  ## (`runquota_ipc/daemon_pin`): every session of the user then starts the
  ## same `runquotad`, so two builds carrying different images stop asking
  ## each other's daemon to make way. With no argument, prints the pinned path (exit 0), says there is
  ## none (exit 0), or reports a pin that no longer applies (exit 1). With a
  ## path, pins it (exit 1 when it is refused). `--clear` removes the pin.
  when defined(posix):
    try:
      if args.len == 0:
        let pinned = readDaemonPin()
        if pinned.isSome:
          echo pinned.get
        else:
          echo "no runquotad is pinned (" & daemonPinPath() & " is absent)"
        return 0
      if args.len == 1 and args[0] == "--clear":
        if clearDaemonPin():
          echo "removed the runquotad pin " & daemonPinPath()
        else:
          echo "no runquotad was pinned"
        return 0
      if args.len == 1 and not args[0].startsWith("-"):
        let written = writeDaemonPin(args[0])
        echo "pinned " & written & " in " & daemonPinPath()
        return 0
      echo "daemon pin: expected a runquotad path, --clear, or nothing"
      return 2
    except DaemonPinError as error:
      echo error.msg
      return 1
  else:
    discard args
    echo "daemon pin: the per-user daemon pin exists on POSIX only"
    return 2

const daemonStopNotReachedExitCode* = 3
  ## `daemon stop --wait`: the daemon accepted the stop but still answered
  ## when the timeout ran out, because clients were still connected to it.

proc runLeaseRelease(id: uint64; force: bool): int =
  ## `runquota leases release ID [--force]`: ends a lost lease, for an
  ## administrator.
  var client: RunQuotaClient
  try:
    client = connectDefault()
  except CatchableError as error:
    stderr.writeLine("no runquotad answers: " & error.msg)
    return 1
  defer: client.close()
  try:
    let answer = client.releaseLostLease(leaseId(id), force)
    if answer.outcome == lostLeaseReleased:
      echo answer.detail
      return 0
    stderr.writeLine("not released: " & answer.detail)
  except RunQuotaClientError as error:
    stderr.writeLine("not released: " & error.msg)
  1

proc runDaemonStop*(args: seq[string]): int =
  ## Ask the daemon at the default endpoint (`RUNQUOTA_SOCKET`, else the
  ## platform default) to stop: it RETIRES -- finishes serving every client
  ## connection it has, admits no new one once none is left, and exits. It
  ## does not cut off a build in flight; that is what
  ## makes the verb safe for an installer to call.
  ##
  ## `--wait` waits until the endpoint stops answering, at most `--timeout`
  ## seconds (default 60), and exits `daemonStopNotReachedExitCode` if it is
  ## still answering then. Without `--wait` the verb returns once the daemon
  ## has accepted the request.
  ##
  ## A daemon the Windows Service Control Manager runs refuses: `sc stop`
  ## owns that lifetime. So does one running as another principal.
  var wait = false
  var timeoutSeconds = 60
  var i = 0
  while i < args.len:
    case args[i]
    of "--wait":
      wait = true
    of "--timeout":
      if i + 1 >= args.len:
        echo "daemon stop: --timeout needs a number of seconds"
        return 2
      try:
        timeoutSeconds = parseInt(args[i + 1])
      except ValueError:
        echo "daemon stop: --timeout needs a number of seconds, not " &
          args[i + 1]
        return 2
      if timeoutSeconds < 0:
        echo "daemon stop: --timeout must not be negative"
        return 2
      inc i
    else:
      echo "daemon stop: unknown argument " & args[i]
      return 2
    inc i
  let endpoint = defaultEndpoint()
  var client: RunQuotaClient
  try:
    client = connectDefault()
  except CatchableError:
    # NOTHING TO STOP IS SUCCESS for a stop verb: the state asked for is the
    # state the host is in.
    echo "no runquotad answers at " & endpoint.path & "; nothing to stop"
    return 0
  var answer: DaemonRetirementMessage
  try:
    answer = client.retireDaemon(reason = "runquota daemon stop")
  except RunQuotaClientError as error:
    client.close()
    echo "runquotad at " & endpoint.path & " was not stopped: " & error.msg
    return 1
  client.close()
  case answer.decision
  of retirementRefused:
    echo "runquotad (pid " & $answer.daemonProcessId & ") refused to stop: " &
      answer.detail
    return 1
  of retirementManaged:
    echo "runquotad (pid " & $answer.daemonProcessId & ") was not stopped: " &
      answer.detail
    return 1
  of retirementCurrent, retirementDeclined:
    # Not reachable for an unconditional request (both answer a request that
    # names a digest); reported rather than assumed away, so a daemon that
    # answered one is visible.
    echo "runquotad (pid " & $answer.daemonProcessId & ") did not stop: " &
      answer.detail
    return 1
  of retirementRetiring:
    if answer.otherConnections == 0:
      echo "runquotad (pid " & $answer.daemonProcessId & ") is stopping"
    else:
      echo "runquotad (pid " & $answer.daemonProcessId & ") is stopping " &
        "once its " & $answer.otherConnections &
        " other client connection(s) close; it admits no new one after that"
  if not wait:
    return 0
  # The probes back off so that they cannot keep the daemon busy themselves:
  # see `runquota_cli_support/stop_wait`. Each is bounded by the time left,
  # and a daemon that accepts the connection but does not answer in that
  # time is still there: only nobody accepting it means it has stopped.
  #
  # Whether the daemon ANSWERED at any point, not only at the last probe,
  # decides the message: the last probe falls on the deadline with no time
  # left, so a daemon that is merely held open by its clients times out there
  # too.
  var everAnswered = false
  let stopped = waitUntilUnreachable(
    stillAnswers = proc(remainingMillis: int64): bool =
    let probe = probeEndpoint(endpoint,
      int(min(remainingMillis, int64(high(int32)))))
    if probe == probeAnswered:
      everAnswered = true
    probe != probeNobodyListens,
    timeoutMillis = secondsToMillis(int64(timeoutSeconds)),
    nowMillis = proc(): int64 = getMonoTime().ticks div 1_000_000,
    pause = proc(millis: int64) =
    sleepInPieces(millis, proc(piece: int) = sleep(piece)))
  if stopped:
    echo "runquotad (pid " & $answer.daemonProcessId & ") has stopped"
    return 0
  if not everAnswered:
    echo "runquotad (pid " & $answer.daemonProcessId & ") still accepts " &
      "connections after " & $timeoutSeconds & "s but answered none of " &
      "them"
  else:
    echo "runquotad (pid " & $answer.daemonProcessId & ") still answers " &
      "after " & $timeoutSeconds & "s: clients are still connected to it"
  return daemonStopNotReachedExitCode

proc runDaemonStart(daemonArgs: seq[string]): int =
  ## Start a detached `runquotad`, unless one already answers.
  ##
  ## THE DAEMON GETS A LOG FILE, NOT THE CALLER'S STREAMS. It used to be
  ## spawned with `poParentStreams`, so for its whole lifetime it held this
  ## process's stdout and stderr: its startup lines landed in whatever
  ## terminal happened to run the verb, and anything reading this verb's
  ## output to end of file -- `runquota daemon start | tail`, `$(...)`, a CI
  ## step, a supervisor capturing output -- waited until the daemon exited,
  ## which is never. `--log-file` makes the daemon reopen its streams onto
  ## the file before it prints anything.
  ##
  ## `daemonArgs` are passed to `runquotad` as given, so a caller can start
  ## it with flags (an isolated `--socket`, `--no-write-stats`, ...) instead
  ## of having to spawn it by hand to get them.
  try:
    discard printStatus(false)
    return 0
  except CatchableError:
    discard
  var args = daemonArgs
  var logFile = userDaemonLogFile()
  let at = args.find("--log-file")
  if at >= 0 and at + 1 < args.len:
    logFile = args[at + 1]
  else:
    args = @["--log-file", logFile] & args
  when defined(windows):
    spawnDetachedDaemon(daemonProgramPath(), args)
  else:
    # Use the lease launcher's existing descriptor hygiene. std/osproc gives
    # the child new standard streams but leaks other inheritable descriptors,
    # including duplicated write ends of the caller's output pipe. Redirecting
    # only stdout/stderr in runquotad cannot release those duplicates.
    var process = launchProcess(commandSpec(@[daemonProgramPath()] & args))
    process.close()
  for _ in 0 ..< 40:
    try:
      discard printStatus(false)
      echo "runquotad log: " & logFile
      return 0
    except CatchableError:
      sleep(50)
  echo "runquotad did not become ready; see " & logFile
  1

proc openPublishedTable*(): StatsTable =
  ## The client's read-only view of `runquotad`'s published aggregate table.
  ## Never raises and never blocks; an unavailable table is a miss.
  openDefaultStatsTable(defaultStatsTablePath(defaultEndpoint()))

proc socketEstimateFallback*(client: ptr RunQuotaClient): SocketEstimateFallback =
  ## THE ANSWER OF RECORD, and the reason the fast path above it is safe to
  ## have. The ``statsSubjectDistribution`` read, over the socket, is what
  ## the daemon publishes into the table in the first place — the same rows,
  ## the same profile, the same number. So a table miss costs a round trip
  ## and changes no admission decision, which is what "a cache, not a second
  ## source of truth" has to mean to be worth anything.
  result = proc (statsKey: string; memoryBytes: var uint64): bool =
    try:
      let answer = client[].queryStats(statsSubjectDistribution,
        statsKey = statsKey)
      if answer.knowledge != statsKnowledgeWireKnown:
        return false
      for entry in answer.distributions:
        if entry.knowledge == statsKnowledgeWireKnown:
          memoryBytes = entry.peakRssBytesMax
          return true
      false
    except CatchableError:
      false

proc printStatsTable(statsKey: string): int =
  ## What the local view of the published table looks like, including the
  ## RETRY COUNTER — the one number that says whether the seqlock's retry
  ## path has ever actually run on this host.
  var table = openPublishedTable()
  defer: table.close()
  echo statsTableReport(table)
  if not daemonReachable(defaultEndpoint()):
    # UNAVAILABLE, SAID PLAINLY. Both answers this command can give live
    # behind `runquotad`: it is the only sanctioned reader of the store,
    # and it is the only writer of the published table. With no daemon
    # there is no source for either, and "not resident, ask over the
    # socket" would be directions to a door that is not there.
    echo standaloneStatsReport().detail
    return 0
  if statsKey.len > 0:
    var estimate: PublishedEstimate
    case table.lookupEstimate(statsKey, estimate)
    of stlHit:
      echo statsKey & ": " & $estimate.memoryBytes & " bytes over " &
        $estimate.sampleCount & " samples (" & $estimate.knowledge & ")"
    of stlAbsent:
      echo statsKey & ": not resident (ask over the socket)"
    of stlTorn:
      echo statsKey & ": torn under a concurrent publisher (ask over the socket)"
    of stlUnavailable:
      echo statsKey & ": no table attached (ask over the socket)"
  0

const StandaloneReportEnv* = "RUNQUOTA_REPORT_STANDALONE"
  ## Set to any non-empty value to have a standalone run print its own
  ## degradation to stderr.
  ##
  ## OFF BY DEFAULT, and that is the specification's decision rather than a
  ## preference: §"Standalone mode" says a missing daemon MUST NOT be
  ## reported as an error, and the stream a wrapped build writes its
  ## diagnostics to is the last place to volunteer a line that a log
  ## scanner, a CI annotation rule or a human in a hurry will read as one.
  ## The state is not hidden — it is one environment variable away, and it
  ## is the same shape as `RUNQUOTA_REPORT_ESTIMATE_SOURCE` beside it.

proc standaloneUnixMillis(): uint64 =
  uint64(max(0'i64, int64(epochTime() * 1000.0)))

proc standaloneOutcome(completion: ProcessCompletion): LeaseFinish =
  ## The mapping ``runquota_exec.finishOutcome`` makes, and for the same
  ## reasons -- including the signal test coming before the cancel test, so
  ## a child killed by SIGTERM is named ``crashed`` and lands on
  ## ``signalled`` rather than losing the signal to a ``cancelled`` that has
  ## nowhere to carry it, and a kill for memory (by the tree's cap or from
  ## outside it) named before either. Delegated rather than copied: two
  ## copies of this mapping are two answers waiting to disagree about the
  ## same death, once one of them learns a new conclusion.
  finishOutcome(completion)

proc runStandaloneAcquire(label, statsKey: string;
                          command: seq[string]): int =
  ## `runquota acquire` WITH NO DAEMON: run the work, buffer the
  ## observation, report no error.
  ##
  ## THE WHOLE OF STANDALONE MODE IS VISIBLE IN WHAT THIS PROC DOES NOT DO. It takes no
  ## lease, because there is no authority to grant one. It opens no
  ## database, because a client that wrote the store to compensate for a
  ## missing daemon would have put a database write on the per-execution
  ## path — forbidden by §"Standalone mode" and settled by the write path's
  ## first rule, that losing an observation is preferable to perturbing the
  ## work being observed. It invents no estimate, because there is nothing
  ## to learn one from and a plausible number in a measured column is worse
  ## than no number. And it returns the CHILD's exit status, because the
  ## absence of a daemon is not a failure of the work.
  ##
  ## SHORT-LIVED, so the buffered observation is dropped at exit. This
  ## process wraps one command; the connect attempt a long-lived client
  ## amortises over hundreds of executions would here be a large fraction
  ## of everything it did.
  var capture = initStandaloneCapture("runquota acquire", versionString(),
    "standalone", clShortLived)
  var exitCode = 0
  if command.len > 0:
    let startedAt = standaloneUnixMillis()
    # A stopped `acquire` ends its command, with or without a daemon. The
    # hooks are nil on Windows.
    let signals = acquireTerminationHooks()
    if not signals.beforeLaunch.isNil:
      let early = signals.beforeLaunch()
      if early != 0:
        return stoppedBeforeStart("acquire", early)
    var child = signals.launchCommand(commandSpec(command))
    let completion = child.waitForCompletion()
    child.close()
    endAcquireForwarding()
    stdout.write(completion.stdout)
    stderr.write(completion.stderr)
    capture.record(deferredRecord(
      label = label,
      commandStatsId = statsKey,
      startedAtUnixMillis = startedAt,
      finishedAtUnixMillis = standaloneUnixMillis(),
      finish = standaloneOutcome(completion),
      peakRssBytes = completion.peakResidentMemoryBytes,
      processCount = completion.processCount))
    exitCode =
      if completion.exited: completion.exitCode
      elif completion.signaled: 128 + completion.signal
      else: 1
  # THROUGH THE SAME EXIT-FLUSH ENTRY POINT A LONG-LIVED CLIENT USES, on
  # purpose. What makes this process drop its observation is the LIFETIME
  # it declared, decided inside `planExitFlush`, and not a different call
  # site here — so "a short-lived client drops them" is a rule one place
  # implements rather than a coincidence of which branch was written where.
  let reason = capture.flushStandaloneAtExit(defaultEndpoint())
  if getEnv(StandaloneReportEnv).len > 0:
    sayNotice(standaloneReport(capture, reason))
  exitCode

proc clientFailureText(message: string; last: Diagnostic): string =
  ## A client failure as an operator should read it: the daemon's `message`,
  ## and its `detail` under it when the daemon sent one.
  ##
  ## A CLIENT RENDERS THE TWO TOGETHER, which the protocol requires of every
  ## client, because on a budget refusal the `detail` is the half
  ## that says WHICH DAEMON refused -- and one runquotad serves the whole
  ## host, so that is routinely another workspace's with another workspace's
  ## budget. Printing the message alone left the reader to find the process
  ## and read its command line.
  ##
  ## WHY THE GUARD, rather than always appending. `RunQuotaClientError`
  ## carries the message only, so the detail has to come from the client's
  ## record of the last diagnostic it saw. That is this error's detail
  ## exactly when the two messages agree; a failure raised anywhere else --
  ## a command that would not start -- must not be dressed in a stale daemon
  ## diagnostic.
  if last.message == message and last.detail.len > 0:
    message & "\n  " & last.detail
  else:
    message

const ClassQueueMinWaitMillis = 1000'u64
  ## The shortest wait a pool reports, as for every reported wait.

proc runPressureReport(args: seq[string]): int =
  ## `runquota pressure report [--class CLASS]`: a POOL's reporting session.
  ##
  ## A pool that runs jobs in a class (a CI runner pool, a VM pool) reports
  ## how long each job waited for a slot as a `class-queue` wait. It starts
  ## this once and keeps it for its life: the session joins the group
  ## `RUNQUOTA_SESSION` names (else the group named after the class) in
  ## CLASS (`--class`, else `RUNQUOTA_CLASS`) -- connecting on that class's
  ## socket when the daemon serves one -- prints `ready <session>`,
  ## and then reads one line per finished wait on stdin:
  ##
  ##     class-queue <started-unix-millis> <length-millis>
  ##
  ## answering each with `reported <length-millis>`, `skipped <reason>` (a
  ## wait under a second, which no client reports) or `refused <reason>` (a
  ## line it cannot read; the session stays open). End of input closes the
  ## session and exits 0.
  ##
  ## WHY A LONG-LIVED SESSION, not one per wait: the daemon trusts no
  ## client-sent duration beyond the reporting session's age, so a session
  ## opened when the job got its slot could report a wait of about a second
  ## and no more. A pool's session is as old as the pool.
  var className = getEnv(ClassEnvVar).strip()
  var i = 0
  while i < args.len:
    case args[i]
    of "--class":
      if i + 1 >= args.len:
        stderr.writeLine("runquota pressure report: --class needs a class")
        return 2
      className = args[i + 1]
      i += 2
    else:
      stderr.writeLine("runquota pressure report: unrecognised argument '" &
        args[i] & "'")
      return 2
  if className.len == 0:
    stderr.writeLine("runquota pressure report: name the class the waits " &
      "are counted in (--class, or " & ClassEnvVar & ")")
    return 2
  let problem = classNameProblem(className)
  if problem.len > 0:
    stderr.writeLine("runquota pressure report: " & problem)
    return 2
  # THE CLASS'S OWN SOCKET: a pool reports into its class only from there
  # (the socket's permissions decide who may), so `--class` picks the socket
  # exactly as `RUNQUOTA_CLASS` does for every other client.
  var client: RunQuotaClient
  try:
    client = connectForClass(className)
  except CatchableError as error:
    stderr.writeLine("runquota pressure report: " & error.msg)
    return 1
  defer: client.close()
  if not client.supportsClasses():
    stderr.writeLine("runquota pressure report: the daemon (" &
      client.daemonVersion & ", protocol minor " &
      $client.capabilities.protocolMinor & ") predates classes (needs " &
      $ClassesMinor & ")")
    return 1
  var group = sessionGroupFromEnvironment()
  group.className = className
  var session: RunQuotaSession
  try:
    session = client.registerSession("runquota-pressure-report", "0", group)
  except CatchableError as error:
    stderr.writeLine("runquota pressure report: " & error.msg)
    return 1
  echo "ready " & $session.id.value
  flushFile(stdout)
  var line = ""
  while stdin.readLine(line):
    let fields = line.strip().splitWhitespace()
    var startedAt, length: uint64
    var readable = fields.len == 3 and fields[0] == "class-queue"
    if readable:
      try:
        startedAt = parseBiggestUInt(fields[1])
        length = parseBiggestUInt(fields[2])
      except ValueError:
        readable = false
    if not readable:
      echo "refused expected `class-queue <started-unix-millis> " &
        "<length-millis>`, got `" & line.strip() & "`"
    elif length < ClassQueueMinWaitMillis:
      echo "skipped a wait under 1 s is not reported"
    else:
      # Only the wait: a pool is not an invocation with commands of its own,
      # so it covers no wall time and claims no held-up share.
      discard session.reportPressure(PressureReportMessage(
        sessionId: session.id, queueOnly: true,
        waits: @[PressureWait(startedAtUnixMillis: startedAt,
          lengthMillis: length, kind: pwkClassQueue)]))
      echo "reported " & $length
    flushFile(stdout)
  try:
    session.closeSession()
  except CatchableError:
    discard
  0

proc runPressure(programName: string; args: seq[string]): int =
  ## `runquota pressure [--group G] [--json]`: the daemon's `QueryPressure`
  ## answer, as text or as the JSON it sent. `runquota pressure report` is
  ## a pool's reporting session (`runPressureReport`).
  if args.len >= 1 and args[0] == "report":
    return runPressureReport(args[1 .. ^1])
  var json = false
  var group = ""
  var i = 0
  while i < args.len:
    case args[i]
    of "--json":
      json = true
      inc i
    of "--group":
      if i + 1 >= args.len or args[i + 1].len == 0:
        stderr.writeLine("runquota pressure: --group needs a group name")
        return 2
      group = args[i + 1]
      i += 2
    else:
      stderr.writeLine("runquota pressure: unrecognised argument '" &
        args[i] & "'")
      stderr.writeLine(renderVerbHelp(programName, "pressure"))
      return 2
  var answer = ""
  try:
    var client = connectDefault()
    defer: client.close()
    answer = client.queryPressure(psAll, group)
  except CatchableError as error:
    stderr.writeLine("runquota pressure: " & error.msg)
    return 1
  if json:
    echo answer
    return 0
  try:
    echo renderPressureText(answer)
  except CatchableError as error:
    stderr.writeLine("runquota pressure: could not read the daemon's " &
      "answer: " & error.msg)
    return 1
  0

proc printAcquireExecution(execution: LeaseExecutionResult): int =
  ## What `acquire -- CMD` says once its command has run under a lease: the
  ## command's captured output, then its status. A daemon lost at the finish
  ## or the release changes neither; it is said once, after the output.
  if execution.stoppedBySignal != 0:
    return stoppedBeforeStart("acquire", execution.stoppedBySignal)
  endAcquireForwarding()
  if execution.memoryCapNote.len > 0:
    sayNotice("runquota acquire: " & execution.memoryCapNote)
  stdout.write(execution.process.stdout)
  stderr.write(execution.process.stderr)
  printMemoryCapReport(execution.memoryCapReport)
  for line in execution.leafLines:
    sayNotice(line)
  if execution.process.leafCpuProblem.len > 0:
    sayNotice("runquota acquire: " & execution.process.leafCpuNote())
  if execution.daemonLost.len > 0:
    sayNotice("runquota acquire: " &
      daemonLostAfterCommandNotice(execution.daemonLost))
  if execution.process.exited:
    return execution.process.exitCode
  if execution.process.signaled:
    return 128 + execution.process.signal
  1

proc runDebugAcquire(args: seq[string]): int =
  ## `runquota acquire`. Started under a parent lease
  ## (`RUNQUOTA_PARENT_LEASE`) it takes a SUB-LEASE of that parent rather
  ## than a host lease: `--cpu`, its minimum clamped to the parent's grant
  ## (`RUNQUOTA_PARENT_CPU_MILLI`), no memory of its own unless
  ## `--mem` is given, and a denial exits 1 at once; against a daemon that
  ## predates sub-leases it exits 1 unrun, naming the upgrade. Started inside a
  ## `runquota jobserver` bridge's tree it joins the bridge instead and
  ## never asks the host (`bridge_join`): it passes its command no width,
  ## so it holds only its implicit token and leaves the bridge's tokens to
  ## the command; `--mem` is ignored there, the bridge's lease holding the
  ## memory. A `--benchmark` request and the form without a command
  ## keep asking the host in both places.
  keepInterruptIgnored()
  var cpu = 1000'u32
  var memory = 128'u64 * 1024'u64 * 1024'u64
  var memoryGiven = false
  var label = "debug"
  var machineId = ""
  var statsKey = ""
  var benchmark = false
  var stopGrace = -1 # --stop-grace in milliseconds; -1 when not given
  var project = ""
  var entryPoint = ""
  var command: seq[string] = @[]
  var ioClass = ioNormal
  var ioClassDeclared = false
  var i = 0
  while i < args.len:
    case args[i]
    of "--io-class":
      # A DECLARED class (charged IO slots when not `normal`, and never
      # replaced by a learned one); absent, the daemon applies the class it
      # learned for `--stats-key`.
      if i + 1 >= args.len or not parseIoClassName(args[i + 1], ioClass):
        echo "--io-class takes normal, io-heavy or exclusive-io"
        return 2
      ioClassDeclared = true
      i += 2
    of "--cpu":
      if i + 1 >= args.len: return 2
      cpu = uint32(parseUInt(args[i + 1]))
      i += 2
    of "--mem":
      let given = if i + 1 < args.len: args[i + 1] else: ""
      if not parseByteSize(given, memory):
        sayNotice("runquota acquire: " & byteSizeRefusal("--mem", given))
        return 2
      memoryGiven = true
      i += 2
    of "--label":
      if i + 1 >= args.len: return 2
      label = args[i + 1]
      i += 2
    of "--machine":
      if i + 1 >= args.len: return 2
      machineId = args[i + 1]
      i += 2
    of "--stats-key":
      if i + 1 >= args.len: return 2
      statsKey = args[i + 1]
      i += 2
    of "--benchmark":
      benchmark = true
      i += 1
    of "--stop-grace":
      if i + 1 >= args.len:
        sayNotice("runquota acquire: --stop-grace needs a number " &
          "of seconds")
        return 2
      stopGrace = parseStopGrace(args[i + 1])
      if stopGrace < 0:
        sayNotice("runquota acquire: --stop-grace: '" & args[i + 1] &
          "' is not a number of seconds (0 to 3600)")
        return 2
      i += 2
    of "--project":
      if i + 1 >= args.len: return 2
      project = args[i + 1]
      i += 2
    of "--entry-point":
      if i + 1 >= args.len: return 2
      entryPoint = args[i + 1]
      i += 2
    of "--":
      if i + 1 >= args.len:
        echo "missing command after --"
        return 2
      command = args[i + 1 .. ^1]
      i = args.len
    else:
      echo "unknown acquire argument: " & args[i]
      return 2
  if command.len > 0:
    # A `RUNQUOTA_MEMORY_CAP` that is not a value is refused before anything
    # is asked of the daemon, so a typo costs no lease and no queue wait.
    let capRefusal = memoryCapEnvRefusal()
    if capRefusal.len > 0:
      sayNotice("runquota acquire: " & capRefusal)
      return 2
  # THE NEAREST SUPERVISOR DECIDES WHERE THE WIDTH COMES FROM: a bridge
  # removes `RUNQUOTA_PARENT_LEASE` from its command's environment, so a
  # parent lease seen here is nearer than any bridge (as in `runquota run`).
  var parent = parentLeaseFromEnvironment()
  var parentVar = ParentLeaseEnvVar
  let joinsBridge = command.len > 0 and not benchmark and parent.isNone
  when defined(posix):
    let jobserver = inheritedJobserver()
    proc acquireInsideBridge(jobserver: InheritedJobserver): int =
      if memoryGiven:
        sayNotice("runquota acquire: --mem ignored inside a " &
          "jobserver bridge: the bridge's lease holds the memory")
      let slots = max(1, (int(cpu) + 999) div 1000)
      # `acquire` passes its command no width, so it takes no tokens beyond
      # its implicit one: the command takes the bridge's tokens itself.
      let run = runInsideBridge(jobserver, "runquota acquire", versionString(),
        label, statsKey, slots, slots, explicitWidth = false, verbose = false,
        # In this process's group, as `runquota run` keeps its command: the
          # terminal's interrupt then reaches the command itself.
        proc (width: int): CommandSpec =
          commandSpec(command, createProcessGroup = false))
      if run.ran:
        stdout.write(run.completion.stdout)
        stderr.write(run.completion.stderr)
      run.code
    if joinsBridge and (jobserver.fifo.len > 0 or jobserver.nearer):
      return acquireInsideBridge(jobserver)
    # A BRIDGE WHOSE FIFO THIS PROCESS CANNOT SEE: a sub-lease of the
    # bridge's lease first, the host only when that lease is not live
    # (`hiddenBridgeParent`, as in `runquota run`).
    if joinsBridge:
      parent = hiddenBridgeParent(jobserver)
      if parent.isSome:
        parentVar = BridgeLeaseEnvVar
  # NO DAEMON IS NOT AN ERROR (degrade, never fail; §"Standalone mode"). The CodeTracer
  # test runner explicitly MAY run without RunQuota and Reprobuild has
  # direct-mode invocations, so refusing here would fail work that has
  # nothing wrong with it. This supersedes the earlier crash-safety rule under which a
  # direct-mode `--write-stats` failed clearly.
  var client: RunQuotaClient
  var failure: ConnectFailure
  if not tryConnectDefault(client, failure):
    # AN ENDPOINT THAT EXISTS AND REFUSES IS NOT A MISSING DAEMON: it is
    # warned about whatever the opt-in says, and `RUNQUOTA_STRICT` refuses
    # any failure (`unleasedFallback`).
    let fallback = unleasedFallback("runquota acquire", failure)
    if fallback.message.len > 0:
      sayNotice(fallback.message)
    elif getEnv(StandaloneReportEnv).len > 0:
      # WHY, AND BEFORE THE COMMAND RUNS: the report at exit says that the
      # run was standalone, but not what the connection attempt hit, and a
      # run that is killed never reaches its exit. Behind the same opt-in.
      sayNotice("runquota acquire: no daemon reached: " &
        failureReason(failure))
    if not fallback.run:
      return StrictRefusalExitCode
    return runStandaloneAcquire(label, statsKey, command)
  defer: client.close()
  # `acquire` has no --verbose: the attestation is said under strict mode.
  let attestedNotice = client.attestationNotice("runquota acquire")
  if attestedNotice.len > 0 and strictRequested():
    sayNotice(attestedNotice)
  var session = client.registerSession("runquota acquire", versionString(),
    project, entryPoint)
  var request = resourceRequest(label, milliCpu(cpu), bytes(memory))
  if not memoryGiven:
    request = request.withDefaultMemory()
  if machineId.len > 0:
    request = request.forMachine(machineId)
  if ioClassDeclared:
    request = request.withIoClass(ioClass)
  var estimateSource = esNone
  if statsKey.len > 0:
    request.commandStatsId = statsKey
    # THE ADMISSION ESTIMATE ARRIVES WITH THE REQUEST. Published table
    # first (no syscall), socket second, and no estimate at all third —
    # in which case the daemon's learned table is the fallback exactly as
    # it was before this milestone existed. The three arms produce the
    # same number wherever the number exists; only the cost differs.
    var table = openPublishedTable()
    defer: table.close()
    var estimateBytes = 0'u64
    estimateSource = table.resolveAdmissionEstimate(statsKey,
      socketEstimateFallback(addr client), estimateBytes)
    if estimateSource != esNone:
      # A STATED `--mem` IS A RESERVATION: history may raise it and never
      # lowers it. The estimate is the largest recorded peak, which can be
      # too low, and the daemon charges an estimate exactly as sent. Without
      # `--mem` the memory is only a default, and the estimate stands alone.
      request = request.withEstimate(
        if memoryGiven: max(memory, estimateBytes) else: estimateBytes)
    if getEnv("RUNQUOTA_REPORT_ESTIMATE_SOURCE").len > 0:
      # Not decoration: the emptied-table control has to show that the
      # SOURCE changed while the ANSWER did not, and neither fact is
      # observable from the outside otherwise.
      echo "estimate source " & $estimateSource & " bytes " & $estimateBytes &
        " " & statsTableReport(table)
  if benchmark:
    request = request.benchmarkRequest()
  elif command.len > 0:
    # `runWithLease` runs a reclaimed grant's tree at the lower weight, so
    # this launcher may be given one (only a daemon with predictive
    # admission on makes them). A benchmark is never reclaimed: it wants
    # the host to itself. A lease held without a command is not, either:
    # nothing here would lower the weight of what its holder runs.
    request = request.acceptingReclaimed()
  # CAUGHT HERE, WHERE THE CLIENT IS STILL IN SCOPE, which is the whole
  # reason this handler exists rather than `runThinApp`'s: by the time the
  # error reaches the dispatcher the `defer` above has closed the client and
  # the diagnostic's detail is gone with it.
  try:
    if parent.isSome and not benchmark and client.supportsSubLeases():
      # A SUB-LEASE OF THE PARENT, never a host lease: the parent holds the
      # width this tree may use, and the host may have nothing else left.
      var lease: RunQuotaLease
      var granted = false
      try:
        # MIN clamped to the parent's grant when its supervisor said what
        # that was; the daemon fits the grant into MIN..`--cpu`. Under a
        # hidden bridge, the implicit token only (one slot, no memory),
        # whatever `--cpu` and `--mem` say, as `runquota run` asks there.
        # `--mem` is clamped to what the parent has free, by the daemon
        # (to its total, by this client, against an older daemon;
        # `subLeaseMemory`), with a one-line notice: a lease's memory is a
        # reservation, not a limit.
        let hidden = parentVar == BridgeLeaseEnvVar
        let subMemory = client.subLeaseMemory(
          if memoryGiven and not hidden: memory else: 0'u64)
        lease = session.requestSubLeaseWaiting(parent.get(), label, statsKey,
          milliCpu(if hidden: 1000'u32 else: clampMinToParent(cpu)),
          milliCpu(if hidden: 1000'u32 else: cpu),
          bytes(subMemory.bytes), memoryClampable = subMemory.clampable)
        granted = true
        # Only once the clamped sub-lease is held, naming what was granted:
        # an unusable parent sends this client to a host lease with the
        # memory asked for, and the notice would then be false.
        let memoryNotice = subMemory.memoryClampNotice(
          lease.resources.memory.value, $parent.get())
        if memoryNotice.len > 0:
          sayNotice("runquota acquire: " & memoryNotice)
      except RunQuotaClientError as refusal:
        if client.lastDiagnostic.code != diagInvalidArgument:
          when defined(posix):
            if parentVar == BridgeLeaseEnvVar:
              # A HIDDEN BRIDGE WHOSE LEASE CANNOT HOLD ONE SLOT: on the
              # implicit token, as a client that saw its FIFO, never asking
              # the host.
              sayNotice("runquota acquire: " & BridgeLeaseEnvVar &
                "=" & $parent.get() & " cannot hold one slot (" &
                refusal.msg & "); running on the implicit token")
              session.closeSession()
              client.close()
              return acquireInsideBridge(InheritedJobserver(nearer: true))
          # `denied`: the parent can never hold it. Final, at once.
          raise
        # THE PARENT IS UNUSABLE -- stale, ended, or another user's: there
        # is nothing to wait behind, and a leftover variable must not make
        # the command unrunnable.
        when defined(posix):
          let toBridge = command.len > 0 and
            (jobserver.fifo.len > 0 or jobserver.nearer)
        else:
          let toBridge = false
        sayNotice("runquota acquire: " & parentVar & "=" &
          $parent.get() & " cannot be used (" & refusal.msg & ")" &
          (if toBridge: "; joining the jobserver bridge"
            else: "; taking a host lease"))
        when defined(posix):
          if toBridge:
            session.closeSession()
            client.close()
            return acquireInsideBridge(jobserver)
      if granted:
        if command.len > 0:
          let cgroupRoot = launcherCgroupRoot()
          let capMode = launcherMemoryCapMode(statsKey.len > 0, cgroupRoot)
          let execution = session.runWithGrantedLease(lease, statsKey,
            commandSpec(command), cgroupRoot = cgroupRoot,
            jobPriorityOn = launcherJobPriorityOn(),
            qosOn = launcherQosOn(),
            memoryCapMode = capMode.mode,
            memoryCapModeReason = capMode.reason,
            signals = acquireTerminationHooks(stopGrace))
          result = printAcquireExecution(execution)
          # A held lease keeps the session: the daemon holds it (witness).
          if execution.daemonLost.len == 0 and not execution.leafHeld:
            discard session.closeSessionAfterCommand("runquota acquire")
          return result
        echo "lease " & $lease.id & " granted"
        lease.release()
        session.closeSession()
        echo "lease " & $lease.id & " released"
        return 0
    elif parent.isSome and not benchmark:
      # NEVER A HOST LEASE UNDER A PARENT: it would wait behind the
      # parent's own reservation. Final, before the command runs.
      sayNotice("runquota acquire: " &
        client.subLeaseUpgradeRefusal(parent.get()))
      session.closeSession()
      return 1
    if command.len > 0:
      # A REQUEST THAT DOES NOT FIT RIGHT NOW WAITS. A queue is not a
      # refusal: the daemon grants it once budget frees, and `acquire`
      # "starts the command after grant". This waited only for `--benchmark`, so every other
      # request that had to queue exited 1 unrun, and a script that leased
      # each of its jobs through `acquire` could not be bounded by RunQuota
      # at all -- its jobs beyond the free budget failed instead of waiting.
      # A budget refusal, a later denial and a lost connection still raise.
      # One root for the placement and the memory cap's default, which
      # follows it on Linux (`launcherMemoryCapMode`).
      let cgroupRoot = launcherCgroupRoot()
      let capMode = launcherMemoryCapMode(statsKey.len > 0, cgroupRoot)
      let execution = session.runWithLease(request, command,
          waitForQueued = true, cgroupRoot = cgroupRoot,
          jobPriorityOn = launcherJobPriorityOn(),
          qosOn = launcherQosOn(),
          memoryCapMode = capMode.mode,
          memoryCapModeReason = capMode.reason,
          signals = acquireTerminationHooks(stopGrace))
      result = printAcquireExecution(execution)
      # A held lease keeps the session: the daemon holds it (witness).
      if execution.daemonLost.len == 0 and not execution.leafHeld:
        discard session.closeSessionAfterCommand("runquota acquire")
      return result
    # The no-command form waits for a queued grant too, for the same reason.
    var lease = session.requestLeaseWaiting(request)
    echo "lease " & $lease.id & " granted"
    lease.release()
    session.closeSession()
    echo "lease " & $lease.id & " released"
    return 0
  except RunQuotaClientError as error:
    echo clientFailureText(error.msg, client.lastDiagnostic)
    return 1

# ---------------------------------------------------------------------------
# `runquota stats` — the observation store's read path, over the socket
# ---------------------------------------------------------------------------

const
  DefaultTopLimit = 20'u32
  DefaultExportLimit = 250'u32
    ## BOUNDED BY THE FRAME, AND THE NUMBERS ARE MEASURED RATHER THAN
    ## GUESSED. At schema 19 a row with a short key and no commit is 1540
    ## bytes of JSON (measured, 600 rows). A commit, a branch, a workspace id
    ## and the memory figures bring it to about 1650 (computed). The wire adds
    ## 170 bytes to each row, and an answer must fit inside
    ## `DefaultMaxFrameBytes` (1 MiB):
    ##
    ##   --limit 250  ->  about 400 KB of JSON   the default: streams instantly
    ##   --limit 600  ->  fits only while a row stays under about 1575 bytes;
    ##                    with all of the above about 570 rows fit
    ##
    ## The ceiling is a ROW COUNT standing in for a BYTE COUNT, so wider rows
    ## cross it under 600. `summary` then asks for fewer (`summaryRows`);
    ## `export` is refused, and says how large the answer was. That is why the transport failure
    ## below is handled as a first-class outcome rather than left to a
    ## catch-all: the static cap makes it rare, and the handler makes it
    ## legible when the cap is wrong.
  MaxExportLimit = 600'u32
  StatsProbeLimit = 200'u32
    ## THE PROBE IS A YES/NO QUESTION WITH A BOUND ON IT. It runs only when
    ## the real query came back empty, and only to decide whether that
    ## emptiness is the filters talking; an unbounded re-read at host scope
    ## across every profile would be the single most expensive query this
    ## CLI can issue, on the one path where nothing was found. The count it
    ## reports is therefore "at least this many", and the output says so.

proc statsScopeOf(options: StatsOptions): StatsScopeWire =
  if options.allUsers: statsScopeWireHost else: statsScopeWireOwner

proc statsSpanOf(options: StatsOptions): ProfileSpanWire =
  if options.allProfiles: profileSpanWireAll else: profileSpanWireSingle

proc probeRowCount(client: var RunQuotaClient; subject: StatsSubject;
                   statsKey: string): int =
  ## The same question at the WIDEST scope and span. A failure here is not
  ## an answer and must not become one: the probe only ever upgrades
  ## `unknown-key` to `no-rows-in-scope`, so losing it leaves the stricter
  ## of the two verdicts standing.
  ##
  ## ROWS ARE COUNTED THROUGH THE RANKING, which is an aggregate and widens
  ## for every participant: a widened export or execution listing returns
  ## only the caller's own rows to anybody but a host administrator, and
  ## the count of rows withheld from a scope is an aggregate that stays in
  ## the answer. A ranking entry's `sample_count` is the number of
  ## executions behind it.
  try:
    case subject
    of statsSubjectExport, statsSubjectExecutions:
      let widened = client.queryStats(statsSubjectRanking, statsKey,
        scope = statsScopeWireHost, span = profileSpanWireAll,
        limit = StatsProbeLimit)
      var rows = 0
      for entry in widened.rankings:
        rows += int(min(entry.sampleCount, uint64(high(int32))))
      return rows
    else: discard
    let widened = client.queryStats(subject, statsKey,
      scope = statsScopeWireHost, span = profileSpanWireAll,
      limit = StatsProbeLimit)
    case subject
    of statsSubjectRanking: widened.rankings.len
    of statsSubjectExport, statsSubjectExtensionRows:
      widened.extensionRows.len
    of statsSubjectExecutions: widened.executions.len
    of statsSubjectDistribution:
      if widened.knowledge == statsKnowledgeWireKnown: 1 else: 0
  except CatchableError:
    0

proc render(view: StatsAnswerView; asJson: bool): string =
  if asJson: renderJson(view) else: renderHuman(view)

proc connectForStats(options: StatsOptions; client: var RunQuotaClient;
                     failed: var int): bool =
  ## NOT STANDALONE, AND THE ASYMMETRY WITH `acquire` IS DELIBERATE. A
  ## missing daemon lets work proceed; it does not let a question be
  ## answered. `daemonReachable` separates "nobody is listening" from
  ## "somebody is listening and refused us", which is what a protocol
  ## version mismatch looks like from here.
  try:
    client = connectDefault()
    return true
  except CatchableError as error:
    let detail =
      if daemonReachable(defaultEndpoint()):
        "the endpoint is bound but the handshake failed: " & error.msg
      else:
        error.msg
    let view = unreachableView(options, detail)
    if options.verb == svExport and not options.json:
      stderr.writeLine(statusLines(view))
    else:
      echo render(view, options.json)
    failed = exitCode(view.status)
    return false

proc runStatsTop(options: StatsOptions): int =
  var client: RunQuotaClient
  var failure = 0
  if not connectForStats(options, client, failure):
    return failure
  defer: client.close()
  let answer = client.queryStats(statsSubjectRanking, options.statsKey,
    scope = statsScopeOf(options), span = statsSpanOf(options),
    limit = options.limit)
  let probe =
    if answer.rankings.len == 0 and answer.captureEnabled:
      probeRowCount(client, statsSubjectRanking, options.statsKey)
    else: 0
  let view = viewOfRanking(options, answer, probe)
  echo render(view, options.json)
  exitCode(view.status)

proc runStatsExport(options: StatsOptions): int =
  ## THE ROWS GO TO STDOUT AND NOTHING ELSE EVER DOES. `runquota stats
  ## export | jq ...` is the whole point of the verb, so a status line —
  ## or an error message — in that stream would break it. Status goes to
  ## stderr and into the exit code, where it breaks nothing and is still
  ## impossible to miss.
  ##
  ## THE TRANSPORT FAILURE IS CAUGHT HERE RATHER THAN IN THE CATCH-ALL,
  ## and that is not tidiness. `runThinApp`'s handler `echo`s the message,
  ## which puts `daemon closed the RQSP connection` ON STDOUT, in the
  ## middle of the NDJSON — the one place a non-JSON line does real
  ## damage. It was observed doing exactly that at `--limit 700` before
  ## the ceiling above was measured.
  var client: RunQuotaClient
  var failure = 0
  if not connectForStats(options, client, failure):
    return failure
  defer: client.close()
  var view: StatsAnswerView
  try:
    let answer = client.queryStats(statsSubjectExport, options.statsKey,
      scope = statsScopeOf(options), span = statsSpanOf(options),
      limit = options.limit)
    let probe =
      if answer.extensionRows.len == 0 and answer.captureEnabled:
        probeRowCount(client, statsSubjectExport, options.statsKey)
      else: 0
    view = viewOfExport(options, answer, probe)
  except CatchableError as error:
    view = unreachableView(options,
      error.msg & " — a response this size may have exceeded the " &
      "transport's frame limit; retry with a smaller --limit (rows are " &
      "about 1.6 KB each).")
  if options.json:
    echo renderJson(view)
  else:
    # STDERR FIRST, so a reader watching a terminal sees why an empty
    # stream is empty before they see that it is empty.
    stderr.writeLine(statusLines(view))
    if view.rows.len > 0:
      echo renderNdjson(view)
  exitCode(view.status)

proc summaryRows(client: var RunQuotaClient;
                 options: var StatsOptions): StatsResponseMessage =
  ## The rows a summary is folded from. ROWS TOO WIDE FOR ONE ANSWER MAKE IT
  ## COVER FEWER, not fail: nobody chose the default of 600. The limit that
  ## worked is left in `options`, so the answer states what it covers.
  while true:
    try:
      return client.queryStats(statsSubjectExport, options.statsKey,
        scope = statsScopeOf(options), span = statsSpanOf(options),
        limit = options.limit)
    except RunQuotaRefusedError as error:
      # The daemon's words for an answer larger than a frame; the connection
      # stays usable after it.
      if "one frame carries at most" notin error.diagnostic.message or
          options.limit <= 1'u32:
        raise
      options.limit = max(1'u32, options.limit * 3'u32 div 4'u32)

proc runStatsSummary(options: StatsOptions): int =
  ## The export query, folded per hardware profile by `viewOfSummary`. A
  ## transport failure is reported as the instrument failing (exit 4), as
  ## `export` reports it, never as an empty summary.
  var options = options
  var client: RunQuotaClient
  var failure = 0
  if not connectForStats(options, client, failure):
    return failure
  defer: client.close()
  var view: StatsAnswerView
  try:
    let answer = client.summaryRows(options)
    let probe =
      if answer.extensionRows.len == 0 and answer.captureEnabled:
        probeRowCount(client, statsSubjectExport, options.statsKey)
      else: 0
    view = viewOfSummary(options, answer, probe)
  except CatchableError as error:
    view = unreachableView(options,
      error.msg & " — a response this size may have exceeded the " &
      "transport's frame limit; retry with a smaller --limit.")
  echo render(view, options.json)
  exitCode(view.status)

proc runStatsCapture(asJson: bool): int =
  ## "IS CAPTURE EVEN ON?" — asked the way every other verb asks it, from
  ## the same `captureEnabled` field they gate their answers on.
  var options = StatsOptions(verb: svCapture, json: asJson)
  var client: RunQuotaClient
  var failure = 0
  if not connectForStats(options, client, failure):
    return failure
  defer: client.close()
  let answer = client.queryStats(statsSubjectRanking, "", limit = 1'u32)
  var detail = "{}"
  try:
    detail = client.inspectionJson("observations")
  except CatchableError:
    discard
  echo renderCapture(answer.captureEnabled, detail, asJson)
  exitCode(if answer.captureEnabled: asOk else: asCaptureOff)

proc parseLimit(text: string; limit: var uint32): bool =
  ## A whole number that fits the wire's `uint32`. `parseUInt` alone is not
  ## enough: it accepts values past `high(uint32)`, and the plain conversion
  ## that followed it WRAPPED them -- `--limit 99999999999` became a limit of
  ## 1215752191 that nobody asked for.
  var parsed: uint
  try:
    parsed = parseUInt(text)
  except ValueError:
    return false
  if parsed > uint(high(uint32)):
    return false
  limit = uint32(parsed)
  true

proc parseStatsOptions(args: seq[string]; options: var StatsOptions): string =
  ## Returns "" on success and otherwise the reason the invocation is
  ## refused. A misspelt flag must not be absorbed into a query that then
  ## answers about something else -- but the REASON is part of the refusal.
  ## Every refusal used to read "unrecognised 'stats' invocation", including
  ## `stats export --limit 700`: a valid verb with a valid flag, refused only
  ## because the value crossed `MaxExportLimit`. The reader learnt nothing
  ## about the ceiling and concluded the command was broken. So "unrecognised" is reserved for a verb or a flag
  ## that really does not exist, and a refused VALUE names the flag, the
  ## value and the bound it broke.
  # `--fleet` may come before the verb (`stats --fleet top`, as the
  # fleet store's spec writes it) or among the flags.
  var args = @args
  let fleetAt = args.find("--fleet")
  if fleetAt >= 0:
    options.fleet = true
    args.delete(fleetAt)
  if args.len == 0:
    return "'stats' needs a verb: capture, top, export or summary"
  try:
    options.verb = parseEnum[StatsVerb](args[0])
  except ValueError:
    return "unrecognised 'stats' verb '" & args[0] &
      "'; expected capture, top, export or summary"
  options.limit =
    case options.verb
    of svExport: DefaultExportLimit
    of svSummary: MaxSummaryLimit
    else: DefaultTopLimit
  var index = 1
  if index < args.len and not args[index].startsWith("--"):
    options.statsKey = args[index]
    index += 1
  while index < args.len:
    case args[index]
    of "--json":
      options.json = true
      index += 1
    of "--all-users":
      options.allUsers = true
      index += 1
    of "--all-profiles":
      options.allProfiles = true
      index += 1
    of "--limit":
      if index + 1 >= args.len:
        return "--limit needs a value: a whole number of rows"
      if not parseLimit(args[index + 1], options.limit):
        return "--limit " & args[index + 1] & " is not a whole number of " &
          "rows no larger than " & $high(uint32)
      index += 2
    of "--host", "--hardware", "--repository", "--pool":
      let flag = args[index]
      if index + 1 >= args.len or args[index + 1].len == 0:
        return flag & " needs a value"
      let value = args[index + 1]
      case flag
      of "--host": options.hosts.add(value)
      of "--hardware": options.hardware = value
      of "--repository": options.repository = value
      else:
        if value notin ["hosts", "all"]:
          return "--pool " & value & " is neither hosts nor all"
        options.pool = value
      index += 2
    else:
      return "unrecognised 'stats " & $options.verb & "' argument '" &
        args[index] & "'"
  if not options.fleet and (options.hosts.len > 0 or
      options.hardware.len > 0 or options.repository.len > 0 or
      options.pool.len > 0):
    return "--host, --hardware, --repository and --pool select over the " &
      "fleet store: add --fleet"
  if options.fleet:
    if options.verb == svCapture:
      return "'stats capture' has no fleet form: 'runquota fleet status' " &
        "says whether this host ships"
    if options.allUsers or options.allProfiles:
      return "--all-users and --all-profiles have no meaning with --fleet: " &
        "every shipped row is readable fleet-wide, and the answer is per " &
        "host and hardware unless --pool names what to combine"
    if options.pool.len > 0 and options.verb == svExport:
      return "--pool combines a ranking or a summary; export rows are " &
        "never combined"
    if options.verb == svTop and options.limit == 0'u32:
      return "--limit 0 means no limit, which the fleet store does not " &
        "answer: give 1 to 600"
    if options.limit > 600'u32:
      return "--limit " & $options.limit & " is outside the fleet store's " &
        "range of 1 to 600"
    let problem = fleetOptionsProblem(options)
    if problem.len > 0:
      return problem
  if options.verb == svSummary and options.statsKey.len == 0:
    return "'stats summary' needs a KEY: it summarises one stats key " &
      "('runquota stats top' lists the keys the store holds)"
  if options.verb in {svExport, svSummary} and
      (options.limit == 0'u32 or options.limit > MaxExportLimit):
    # REFUSED, NOT CLAMPED. A caller who asked for 5000 rows and silently
    # got 1200 would draw conclusions from a window they did not choose;
    # a caller told the bound can decide whether it matters. Zero is
    # refused with the rest: on the wire it means "no limit", which is the
    # largest export of all. (`top` keeps zero: a ranking row is small.)
    return "--limit " & $options.limit & " is outside the 'stats " &
      $options.verb & "' " &
      "range of 1 to " & $MaxExportLimit & " rows: a response must fit " &
      "one 1 MiB protocol frame and a full row is about 1.6 KB. The rows " &
      "are the newest ones; export one KEY at a time to reach further " &
      "back, or retry with --limit " & $MaxExportLimit & " or less."
  ""

proc runFleetStats(options: StatsOptions): int =
  ## `stats --fleet`: the same verbs over the fleet store, rendered exactly
  ## as a local answer is (`fleet_reader`). `export` keeps its rule: rows
  ## to stdout, status to stderr.
  let view = fleetView(options)
  if options.verb == svExport and not options.json:
    stderr.writeLine(statusLines(view))
    if view.rows.len > 0:
      echo renderNdjson(view)
  else:
    echo render(view, options.json)
  exitCode(view.status)

proc runStats(programName: string; args: seq[string]): int =
  var options = StatsOptions()
  let refusal = parseStatsOptions(args, options)
  if refusal.len > 0:
    # A REFUSAL WITH THE REASON AND THE SHAPE IN IT. A misspelt verb or flag
    # that exited silently would be indistinguishable, at a glance, from a
    # query that found nothing -- which is the one confusion this whole
    # surface exists to remove.
    #
    # ON STDERR, because `stats export` writes NDJSON to stdout and the
    # rule that nothing else ever does has to hold on the error paths too
    # -- those are exactly the paths a caller has not looked at yet.
    stderr.writeLine(refusal)
    # The help of the verb asked for when it was recognised, else of all
    # of `stats`.
    let words = @["stats"] & args
    let at = subVerbIndex("stats", words)
    let subVerb =
      if at < words.len and isSubVerb("stats", words[at]): words[at] else: ""
    stderr.writeLine(renderVerbHelp(programName, "stats", subVerb))
    return 2
  if options.fleet:
    return runFleetStats(options)
  case options.verb
  of svCapture: runStatsCapture(options.json)
  of svTop: runStatsTop(options)
  of svExport: runStatsExport(options)
  of svSummary: runStatsSummary(options)

proc wantsVerbHelp*(args: openArray[string]): bool =
  ## Whether the words after a verb ask for its help: `--help` or `-h`
  ## anywhere among them, up to a bare `--`. The words after `--` are a
  ## wrapped command's (`run -- CMD --help` runs `CMD --help`).
  for arg in args:
    if arg == "--":
      return false
    if arg in ["--help", "-h"]:
      return true
  false

proc refuseUsage(programName, reason, help: string;
                 args: openArray[string]): int =
  ## A usage error: `<program>: <reason>` and then `help` on stderr, exit 2.
  ## Nothing goes to stdout except, under `--json`, the reason as the JSON
  ## error object the dispatcher's error path also writes, so a `--json`
  ## caller always has one object to parse.
  if "--json" in args:
    echo $(%*{"error": reason})
  stderr.writeLine(programName & ": " & reason)
  stderr.writeLine(help)
  2

proc runThinApp*(programName: string): int =
  ## The CLI's dispatcher. Every verb it answers is an entry of the verb
  ## table (`verb_help`): a first word that is not one is a usage error
  ## (exit 2), as is an unknown sub-verb and a known verb given arguments
  ## it does not take. `<verb> [<sub-verb>] --help` prints that verb's own
  ## help and exits 0 before anything is connected to or changed, which
  ## makes it the supported probe for whether a verb exists.
  let args = commandLineParams()
  if wantsVersion(args):
    echo renderVersion(programName)
    return 0
  if args.len == 0:
    # Nothing was asked for, so this is not a request for help.
    stderr.writeLine(renderUsage(programName))
    return 2
  if args[0] in ["--help", "-h"]:
    echo renderUsage(programName)
    return 0
  let verb = args[0]
  if not isVerb(verb):
    # `--help` never turns an unknown verb into a success.
    return refuseUsage(programName, "unrecognised verb '" & verb & "'",
      renderUsage(programName), args)
  let verbHelp = renderVerbHelp(programName, verb)
  # THE SUB-VERB, checked before `--help` is honoured, so `<verb>
  # <misspelt> --help` is refused rather than answered.
  let subVerbs = subVerbsOf(verb)
  let subAt = subVerbIndex(verb, args)
  var subVerb = ""
  if subVerbs.len > 0:
    if subAt < args.len and not args[subAt].startsWith("-"):
      if args[subAt] notin subVerbs:
        return refuseUsage(programName, "unrecognised '" & verb &
          "' verb '" & args[subAt] & "'", verbHelp, args)
      subVerb = args[subAt]
    elif not hasOwnForm(verb) and not wantsVerbHelp(args[1 .. ^1]):
      return refuseUsage(programName, "'" & verb & "' needs a verb: " &
        subVerbs.join(", "), verbHelp, args)
  if wantsVerbHelp(args[1 .. ^1]):
    echo renderVerbHelp(programName, verb, subVerb)
    return 0
  # A known verb given arguments it does not take: refused with its help.
  let rest = if subVerb.len > 0: args[subAt + 1 .. ^1] else: args[1 .. ^1]
  let wrongArguments = proc(): int =
    let name = if subVerb.len > 0: verb & " " & subVerb else: verb
    let reason =
      if rest.len == 0: "missing arguments for '" & name & "'"
      else: "unexpected arguments for '" & name & "': " & rest.join(" ")
    refuseUsage(programName, reason,
      renderVerbHelp(programName, verb, subVerb), args)
  let onlyJson = rest.len == 1 and rest[0] == "--json"
  # A TABLE ENTRY WITH NO DISPATCH is a defect of this build, never of the
  # caller's command line, and must not fall into a neighbouring command:
  # every sub-verb below has its own `of`, and every `else` comes here.
  let unwired = proc(): int =
    let name = if subVerb.len > 0: verb & " " & subVerb else: verb
    stderr.writeLine(programName & ": verb '" & name &
      "' is listed but not wired in this build")
    1
  # The verbs that have sub-verbs dispatch on them below; any other verb
  # given one by the table is not wired.
  if subVerb.len > 0 and verb notin ["observations", "bench", "fleet",
      "daemon", "stats", "pressure", "vm", "session", "config", "endpoint",
      "leases"]:
    return unwired()
  try:
    case verb
    of "status":
      if rest.len == 0 or onlyJson:
        return printStatus(onlyJson)
      return wrongArguments()
    of "leases":
      case subVerb
      of "release":
        let ids = rest.filterIt(it != "--force")
        if ids.len != 1 or rest.len > 2:
          return wrongArguments()
        let id =
          try: parseBiggestUInt(ids[0])
          except ValueError: return wrongArguments()
        return runLeaseRelease(uint64(id), force = rest.len == 2)
      of "":
        if onlyJson:
          return printInspection(verb)
        return wrongArguments()
      else:
        return unwired()
    of "sessions", "topology", "estimates":
      # The daemon's inspection JSON for these subjects; `estimates` is
      # its learned estimates per command stats key: memory, the CPU
      # shape, and the learned I/O class with its figures.
      if onlyJson:
        return printInspection(verb)
      return wrongArguments()
    of "observations":
      # Whether capture is on, which store is open, and how many
      # in-flight client reports were accepted, refused or dropped.
      # `--no-write-stats` and a store that degraded look identical from
      # outside otherwise, and an operator who cannot tell them apart
      # cannot tell a deliberate decision from a broken host.
      case subVerb
      of "export":
        # `--format sizing`: the sizing records, NDJSON on stdout.
        return runSizingVerb("export", rest)
      of "":
        if onlyJson:
          return printInspection("observations")
        return wrongArguments()
      else:
        return unwired()
    of "bench":
      # `bench record`: a benchmark run's results, through the daemon,
      # with the CI job's OIDC token (`bench`). `bench compare` and
      # `bench history`: reads of the fleet hub.
      case subVerb
      of "record": return runBenchRecord(rest)
      of "compare": return runBenchCompare(rest)
      of "history": return runBenchHistory(rest)
      else: return unwired()
    of "fleet":
      case subVerb
      of "ship":
        # The shipper a timer runs (`fleet_ship`).
        return runFleetShip(rest)
      of "share":
        # The caller's own consent (`fleet_ship`).
        return runFleetShare(rest)
      of "status":
        # Shipping to the fleet store, the host's half: whether this host
        # ships, the journal's cursor and backlog, the shipper's backoff
        # and the rows pruned before export (`fleet` of `observations
        # --json`).
        if rest.len > 0 and not onlyJson:
          return wrongArguments()
        var client = connectDefault()
        defer: client.close()
        let fleet = parseJson(client.inspectionJson("observations")){
          "observations"}{"fleet"}
        if fleet.isNil:
          stderr.writeLine("runquota fleet status: the daemon reports no " &
            "fleet state (it predates the fleet store)")
          return 1
        if onlyJson:
          echo $fleet
        else:
          echo "configured: ", fleet{"configured"}.getBool,
            "  journal: ", (if fleet{"journal_on"}.getBool: "on" else: "off")
          let store = fleet{"store"}
          if not store.isNil and store.kind == JObject and
              store.hasKey("acked_seq"):
            echo "acknowledged seq: ", store{"acked_seq"}.getBiggestInt,
              "  backlog: ", store{"backlog"}.getBiggestInt,
              "  failures: ", store{"consecutive_failures"}.getBiggestInt
            if store{"last_error"}.kind == JString:
              echo "last error: ", store{"last_error"}.getStr
            if store{"unshipped_pruned"}.kind == JObject:
              for table, rows in store{"unshipped_pruned"}.pairs:
                echo "pruned before export: ", table, " ", rows.getBiggestInt
              let unparsed = store{"unshipped_pruned_unparsed"}.getBiggestInt
              if unparsed > 0:
                echo "pruned before export: ", unparsed, " counter row(s) ",
                  "could not be parsed; the counts above are a lower bound"
            else:
              echo "pruned before export: unknown, the counters could not ",
                "be read: ", store{"unshipped_pruned_error"}.getStr
        return 0
      else:
        return unwired()
    of "profile", "sizing":
      return runSizingVerb(verb, rest)
    of "explain":
      if rest.len == 1:
        var id: uint
        try:
          id = parseUInt(rest[0])
        except ValueError:
          return wrongArguments()
        return printInspection("explain", sessionId(id))
      return wrongArguments()
    of "daemon":
      case subVerb
      of "start": return runDaemonStart(rest)
      of "stop": return runDaemonStop(rest)
      of "pin": return runDaemonPin(rest)
      of "status":
        if rest.len == 0:
          return printStatus(false)
        return wrongArguments()
      else:
        return unwired()
    of "stats-table":
      # The published aggregate table as THIS client sees it. Reading it
      # costs no round trip, which is the entire point, so an operator
      # asking what the daemon has published does not perturb the daemon.
      if rest.len == 0:
        return printStatsTable("")
      if rest.len == 1:
        return printStatsTable(rest[0])
      return wrongArguments()
    of "stats":
      # THE OBSERVATION STORE'S READ PATH. Distinct from `stats-table`
      # above, which is the published aggregate CACHE as this client maps
      # it: that one answers "what has the daemon published for
      # admission", this one answers "what has this host recorded".
      case subVerb
      of "capture", "top", "export", "summary":
        return runStats(programName, args[1 .. ^1])
      else:
        return unwired()
    of "acquire":
      return runDebugAcquire(rest)
    of "run":
      # A lease for the duration of a command, with the
      # grant handed to the tool through an adapter. Kept in its own
      # module (`runquota_cli_support/run_command`) so this dispatcher
      # carries one line of it.
      return runRun(rest, clientFailureText, versionString())
    of "jobserver":
      # One lease for a jobserver client, its slots served as GNU make
      # jobserver tokens (`runquota_cli_support/jobserver_command`).
      return runJobserver(rest, clientFailureText, versionString())
    of "pressure":
      case subVerb
      of "", "report":
        return runPressure(programName, args[1 .. ^1])
      else:
        return unwired()
    of "expect-growth":
      # A command's expected memory growth: the persistent form of
      # `RUNQUOTA_MEMORY_CAP=off|SIZE`
      # (`runquota_cli_support/expect_growth_command`).
      return runExpectGrowth(rest, clientFailureText)
    of "vm":
      # A virtual machine's registration, held for the VM's life
      # (`runquota_cli_support/vm_command`).
      case subVerb
      of "hold": return runVmHold(rest, versionString())
      else: return unwired()
    of HookVerb:
      # Nix daemon builds under leases: the daemon's `build-hook`
      # (`runquota_cli_support/nix_hook`).
      return runNixBuildHook(rest, versionString())
    of "session":
      case subVerb
      of "set": return runSessionSet(rest)
      else: return unwired()
    of "config":
      # THE HOST BUDGET FILE: who writes it, and how a running daemon
      # learns it changed.
      case subVerb
      of "path", "show", "set", "unset", "reload":
        return runConfig(args[1 .. ^1])
      else:
        return unwired()
    of "endpoint":
      # An endpoint attested for a user namespace that cannot name the
      # daemon's account (`runquota_cli_support/endpoint_command`).
      case subVerb
      of "attest": return runEndpoint(args[1 .. ^1])
      else: return unwired()
    else:
      return unwired()
  except CatchableError as error:
    # An error is never on stdout as text: a `--json` caller parses
    # stdout, and "Permission denied" there was no parseable output. It
    # gets the error as JSON; everyone gets the message on stderr.
    if "--json" in args:
      echo $(%*{"error": error.msg})
    sayNotice(error.msg)
    return 1
