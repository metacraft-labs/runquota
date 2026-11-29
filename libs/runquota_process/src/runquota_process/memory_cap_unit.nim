## The systemd unit that encloses a cgroup root, and whether it is safe to
## run memory-capped task leaves below it -- read in full for `runquota
## status`, and on the launch path, cached (`memoryCapUnitUnsafeAtLaunch`),
## for a launch whose kill mode is only the platform default.
##
## WHY THE UNIT MATTERS. A memory cap kills a tree inside its own leaf. But
## systemd watches the hierarchical `memory.events` of each unit's cgroup,
## which counts an OOM kill ANYWHERE below the unit, and when the unit's
## own `memory.oom.group` is unset it reacts to such a kill by applying the
## unit's `OOMPolicy=`: `stop` (or `kill`) would stop the whole unit -- for
## the default root that is the caller's whole user manager,
## `user@<uid>.service` -- because one task exceeded its cap. A unit with
## `Delegate=yes` defaults its `OOMPolicy=` to `continue`, which leaves the
## unit alone. So the unit enclosing the root must keep `Delegate=yes` and
## must not set `OOMPolicy=stop` or `kill`. See systemd.service(5)
## (`OOMPolicy=`), systemd.resource-control(5) (`Delegate=`) and
## https://systemd.io/CGROUP_DELEGATION/
##
## The rules are pure (`enclosingUnit`, `parseUnitPolicy`,
## `memoryCapUnsafeReason`); only `queryUnitPolicy` runs `systemctl show`.
##
## AT LAUNCH, ONLY FOR A DEFAULT. A host file that sets `memoryCap = "kill"`
## made a choice, which `runquota status` checks. A launch that kills only
## because kill is the platform default must not stop a unit nobody chose
## to risk, so it asks first and falls back to advisory when the answer is
## not safe (`runquota_core/memory_cap.narrowedDefaultMemoryCapMode`). The
## answer is cached so that a launch pays one extended-attribute read, not a
## `systemctl` run (`memoryCapUnitUnsafeAtLaunch`).

import std/[monotimes, os, osproc, streams, strutils, tables, times]
when defined(linux):
  import std/posix
import runquota_core/memory_cap
import runquota_core/sha256
import runquota_process/cgroup_placement

type
  EnclosingUnit* = object
    name*: string
      ## The nearest `.service` or `.scope` above the root; "" when none.
    userManager*: bool
      ## The unit belongs to a user's service manager (it is below a
      ## `user@<uid>.service`), so it is shown with `systemctl --user`.
    dir*: string
      ## The unit's own cgroup directory, absolute under the cgroup v2
      ## mount; "" when there is no unit.

  UnitPolicy* = object
    known*: bool
      ## `systemctl show` answered with both properties.
    delegate*: string
    oomPolicy*: string
    problem*: string
      ## Why the policy is not known, or "".

const
  CgroupMount = "/sys/fs/cgroup"
  UnitPolicyQueryTimeoutMillis* = 5_000

proc isUnitName(component: string): bool =
  component.endsWith(".service") or component.endsWith(".scope")

proc enclosingUnit*(rootPath: string): EnclosingUnit =
  ## The unit whose cgroup contains `rootPath` (a cgroup directory, absolute
  ## under the cgroup v2 mount): the deepest `.service` or `.scope`
  ## component strictly above the root itself. The default root,
  ## `.../user@<uid>.service/runquota.slice`, is enclosed by the system
  ## manager's `user@<uid>.service`; an explicit root below a unit of the
  ## user's own manager by that unit.
  var relative = rootPath
  if relative.startsWith(CgroupMount):
    relative = relative[CgroupMount.len .. ^1]
  var components: seq[string]
  for component in relative.split('/'):
    if component.len > 0:
      components.add(component)
  if components.len < 2:
    return
  var at = -1
  for i in countdown(components.len - 2, 0):
    if isUnitName(components[i]):
      at = i
      break
  if at < 0:
    return
  result.name = components[at]
  result.dir = CgroupMount & "/" & components[0 .. at].join("/")
  for i in 0 ..< at:
    if components[i].startsWith("user@") and
        components[i].endsWith(".service"):
      result.userManager = true

proc enclosingUnits*(rootPath: string): seq[EnclosingUnit] =
  ## Every `.service` / `.scope` above `rootPath`, deepest first, up to and
  ## including `user@<uid>.service` (above it there are only slices). Each
  ## is a unit systemd watches, and any of them with a bad policy could be
  ## stopped by a cap kill below it, so every one is checked, not only the
  ## nearest.
  var relative = rootPath
  if relative.startsWith(CgroupMount):
    relative = relative[CgroupMount.len .. ^1]
  var components: seq[string]
  for component in relative.split('/'):
    if component.len > 0:
      components.add(component)
  for i in countdown(components.len - 2, 0):
    if not isUnitName(components[i]):
      continue
    var unit = EnclosingUnit(name: components[i],
      dir: CgroupMount & "/" & components[0 .. i].join("/"))
    for j in 0 ..< i:
      if components[j].startsWith("user@") and
          components[j].endsWith(".service"):
        unit.userManager = true
    result.add(unit)

proc parseUnitPolicy*(output: string): UnitPolicy =
  ## `Delegate=` and `OOMPolicy=` from `systemctl show -p Delegate -p
  ## OOMPolicy` output.
  var haveDelegate, havePolicy = false
  for line in output.splitLines():
    if line.startsWith("Delegate="):
      result.delegate = line["Delegate=".len .. ^1].strip()
      haveDelegate = true
    elif line.startsWith("OOMPolicy="):
      result.oomPolicy = line["OOMPolicy=".len .. ^1].strip()
      havePolicy = true
  result.known = haveDelegate and havePolicy
  if not result.known:
    result.problem = "systemctl show did not report Delegate and OOMPolicy"

proc memoryCapUnsafeReason*(policy: UnitPolicy): string =
  ## "" when memory-capped leaves are safe below a unit with `policy`;
  ## otherwise why not. Unknown is not safe: nothing says it is.
  if not policy.known:
    return "the unit's Delegate and OOMPolicy are unknown (" &
      policy.problem & ")"
  var reasons: seq[string]
  if policy.delegate != "yes":
    reasons.add("Delegate=" & policy.delegate & " (must be yes)")
  if policy.oomPolicy in ["stop", "kill"]:
    reasons.add("OOMPolicy=" & policy.oomPolicy &
      " (must not be stop or kill)")
  reasons.join(", ")

proc queryUnitPolicy*(unit: EnclosingUnit;
                      timeoutMillis = UnitPolicyQueryTimeoutMillis;
                      systemctl = ""): UnitPolicy =
  ## `systemctl [--user] show <unit> -p Delegate -p OOMPolicy`, bounded by
  ## `timeoutMillis` (a hung bus must not hang `runquota status`): polled
  ## on the monotonic clock, and killed and reaped when it runs out.
  ## `systemctl` names the program; "" finds it on PATH.
  if unit.name.len == 0:
    return UnitPolicy(problem: "no enclosing service or scope unit")
  let program = if systemctl.len > 0: systemctl else: findExe("systemctl")
  if program.len == 0:
    return UnitPolicy(problem: "systemctl is not on PATH")
  var args: seq[string]
  if unit.userManager:
    args.add("--user")
  args.add(["show", unit.name, "-p", "Delegate", "-p", "OOMPolicy"])
  when defined(linux):
    # The launcher's own bounded runner (`runBoundedCommand`): posix_spawn,
    # a close-on-exec pipe read without blocking, killed and reaped at the
    # deadline, with the environment scrubbed to what systemctl needs.
    var output, problem, note = ""
    let code = runBoundedCommand(program, args, systemctlEnvironment(),
      timeoutMillis, output, problem, note)
    if code < 0:
      return UnitPolicy(problem: "systemctl show: " & problem)
    if code != 0:
      return UnitPolicy(problem: "systemctl show exited " & $code & ": " &
        output.strip())
    parseUnitPolicy(output)
  else:
    var process: Process
    try:
      process = startProcess(program, args = args,
        options = {poStdErrToStdOut})
    except OSError as error:
      return UnitPolicy(problem: "cannot run systemctl: " & error.msg)
    defer: process.close()
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMillis)
    var code = -1
    try:
      while true:
        code = process.peekExitCode()
        if code != -1:
          break
        if getMonoTime() >= deadline:
          process.kill()
          discard process.waitForExit()
          return UnitPolicy(problem: "systemctl show did not answer within " &
            $timeoutMillis & " ms")
        sleep(10)
      let output = process.outputStream.readAll()
      if code != 0:
        return UnitPolicy(problem: "systemctl show exited " & $code & ": " &
          output.strip())
      parseUnitPolicy(output)
    except OSError, IOError:
      UnitPolicy(problem: "cannot read systemctl's answer: " &
        getCurrentExceptionMsg())

proc unitPolicyLines*(unit: EnclosingUnit; policy: UnitPolicy): seq[string] =
  ## `runquota status` text: the unit and its policy, then a
  ## `memory_cap_unsafe:` line when the cap is not safe below it.
  let name = if unit.name.len > 0: unit.name else: "(none)"
  if policy.known:
    result.add("memory_cap_unit: " & name &
      (if unit.userManager: " (user manager)" else: "") &
      " delegate=" & policy.delegate & " oom_policy=" & policy.oomPolicy)
  else:
    result.add("memory_cap_unit: " & name & " unknown (" & policy.problem &
      ")")
  let unsafe = memoryCapUnsafeReason(policy)
  if unsafe.len > 0:
    result.add("memory_cap_unsafe: " & unsafe & "; systemd applies the " &
      "OOMPolicy of " & name & " to an OOM kill anywhere below it, so one " &
      "task's cap kill could stop the whole unit; keep the memory cap " &
      "(and placement) off on this host until the unit is repaired")

const
  UnitSafetyRecordAttr* = "user.runquota.memory-cap-unit"
    ## Where a launch records the verdict for the units above a root, on
    ## the nearest unit's cgroup: `safe@<epoch>` or `unsafe@<epoch>:<why>`.
    ## A restarted unit gets a new cgroup directory, which carries no
    ## record; a policy changed by a reload is caught when the record ages
    ## past `UnitSafetyRecordSeconds`.
  UnitSafetyRecordSeconds* = 600
    ## How long a recorded verdict stands, in a record or in the memo.
  UnitSafetyRecordBytes = 64
    ## The record's size bound (`readCgroupRecord`).
  UnitSafetyReasonBytes* = UnitSafetyRecordBytes - "unsafe@".len - 20 - 1
    ## How much of an unsafe verdict's reason a record keeps: what is left of
    ## the record beside the widest timestamp (20 digits), so the cut does
    ## not depend on the timestamp and every launch gives the same reason.
  UnitSafetyFilePrefix = "memory-cap-unit-"
    ## The fallback record's file name, before the unit directory's digest.

type
  UnitSafetyMemo = object
    unsafe: string
    stamp: int64

var unitSafetyMemo {.threadvar.}: Table[string, UnitSafetyMemo]
  ## Per process and thread: each root's verdict and when it was found,
  ## trusted for `UnitSafetyRecordSeconds` like a record, so a long-lived
  ## launcher (a jobserver bridge, Reprobuild's daemon) sees a reloaded
  ## policy too.

proc recordedReason*(unsafe: string): string =
  ## `unsafe` as a record carries it (its first `UnitSafetyReasonBytes`), so
  ## the launch that asked and every launch that reads its record give the
  ## same reason.
  if unsafe.len > UnitSafetyReasonBytes: unsafe[0 ..< UnitSafetyReasonBytes]
  else: unsafe

proc unitSafetyRecordText*(unsafe: string; now: int64): string =
  ## The record for a verdict found at `now` (Unix seconds); never longer
  ## than `UnitSafetyRecordBytes`.
  if unsafe.len == 0: "safe@" & $now
  else: "unsafe@" & $now & ":" & recordedReason(unsafe)

proc parseUnitSafetyRecord*(text: string; now: int64;
                            unsafe: var string; stamp: var int64): bool =
  ## Whether `text` is a verdict recorded no more than
  ## `UnitSafetyRecordSeconds` before `now`; `unsafe` gets its reason ("" for
  ## safe) and `stamp` when it was found. A record from the future (a clock
  ## set back) is not trusted.
  var rest: string
  var safe: bool
  if text.startsWith("safe@"):
    safe = true
    rest = text["safe@".len .. ^1]
  elif text.startsWith("unsafe@"):
    safe = false
    rest = text["unsafe@".len .. ^1]
  else:
    return false
  let colon = rest.find(':')
  let stampText = if colon >= 0: rest[0 ..< colon] else: rest
  try:
    stamp = parseBiggestInt(stampText)
  except ValueError:
    return false
  if stamp > now or now - stamp > UnitSafetyRecordSeconds:
    return false
  unsafe =
    if safe: ""
    elif colon >= 0 and colon + 1 < rest.len: rest[colon + 1 .. ^1]
    else: "recorded unsafe"
  true

proc parseUnitSafetyRecord*(text: string; now: int64;
                            unsafe: var string): bool =
  ## `parseUnitSafetyRecord` without the timestamp.
  var stamp: int64
  parseUnitSafetyRecord(text, now, unsafe, stamp)

proc unitsUnsafeReason*(units: openArray[EnclosingUnit];
                        policies: openArray[UnitPolicy]): string =
  ## "" when every unit's policy is safe; else the first unsafe one, named.
  if units.len == 0:
    return "no enclosing service or scope unit, so nothing says a kill " &
      "is safe"
  for i in 0 ..< min(units.len, policies.len):
    let why = memoryCapUnsafeReason(policies[i])
    if why.len > 0:
      return units[i].name & ": " & why
  ""

when defined(linux):
  proc userRuntimeDir*(): string =
    ## This user's runtime directory (`$XDG_RUNTIME_DIR`, else
    ## `/run/user/<euid>`) when it exists, is owned by this user and is
    ## writable by no one else; "" otherwise.
    var dir = getEnv("XDG_RUNTIME_DIR")
    if dir.len == 0:
      dir = "/run/user/" & $geteuid()
    var info: Stat
    if stat(cstring(dir), info) != 0 or not S_ISDIR(info.st_mode) or
        info.st_uid != geteuid() or (info.st_mode.cint and 0o022) != 0:
      return ""
    dir

  proc unitDirInode(unitDir: string): string =
    var info: Stat
    if stat(cstring(unitDir), info) != 0:
      return ""
    $info.st_ino

  proc unitSafetyFile(runtimeDir, unitDir: string): string =
    runtimeDir / "runquota" / (UnitSafetyFilePrefix &
      sha256Hex(unitDir)[0 ..< 16])

  proc readUnitSafetyFile*(runtimeDir, unitDir: string): string =
    ## The fallback record for `unitDir` under `runtimeDir`, or "" when
    ## there is none or it was written for an earlier cgroup of the same
    ## name (another inode: the unit was restarted).
    if runtimeDir.len == 0:
      return ""
    let inode = unitDirInode(unitDir)
    if inode.len == 0:
      return ""
    var text = ""
    try:
      text = readFile(unitSafetyFile(runtimeDir, unitDir))
    except CatchableError:
      return ""
    let space = text.find(' ')
    if space <= 0 or text[0 ..< space] != inode:
      return ""
    text[space + 1 .. ^1]

  proc writeUnitSafetyFile*(runtimeDir, unitDir, record: string): bool =
    ## Write the fallback record (atomically: a temporary file renamed over
    ## it); false when it could not be written.
    if runtimeDir.len == 0:
      return false
    let inode = unitDirInode(unitDir)
    if inode.len == 0:
      return false
    let path = unitSafetyFile(runtimeDir, unitDir)
    try:
      createDir(path.parentDir)
      setFilePermissions(path.parentDir, {fpUserRead, fpUserWrite,
        fpUserExec})
      # Unique per process and thread: Reprobuild's daemon may write from
      # several threads at once.
      let temporary = path & ".tmp-" & $getpid() & "-" & $getThreadId()
      try:
        writeFile(temporary, inode & " " & record)
        moveFile(temporary, path)
      except CatchableError, OSError:
        discard tryRemoveFile(temporary)
        return false
      true
    except CatchableError, OSError:
      false

proc memoryCapUnitUnsafeAtLaunch*(rootPath: string;
                                  systemctl = ""): string =
  ## Why a cap kill below the units enclosing `rootPath` could stop one of
  ## them, or "" when it could not: the launch-time form of the check
  ## `runquota status` prints, cheapest first --
  ##
  ## 1. this process's memo of the root's verdict, while it is fresh;
  ## 2. the verdict recorded on the nearest unit's cgroup
  ##    (`UnitSafetyRecordAttr`), or, where that cgroup cannot carry one (a
  ##    unit owned by root), in a file in the user's runtime directory keyed
  ##    by the unit's cgroup and its inode -- while it is fresh;
  ## 3. `systemctl show` of every unit (`queryUnitPolicy`, bounded by the
  ##    launch path's `DelegationQueryTimeoutMillis`), recorded for the next
  ##    launcher.
  ##
  ## An answer that could not be had (no `systemctl`, a bus that did not
  ## answer in time) is unsafe and recorded like any other, so a hung bus
  ## costs one wait per `UnitSafetyRecordSeconds`, not one per launch. Only
  ## where neither record can be written (no user runtime directory and a
  ## root-owned unit) does each new process ask once. Concurrent first
  ## launchers may each ask; the query is idempotent.
  ##
  ## `systemctl` names another program than the real one (tests): its
  ## answer is neither recorded nor remembered, so it can never stand for
  ## the real one. Records are still read.
  ## Linux only: elsewhere there are no units, and "" is returned.
  when defined(linux):
    let real = systemctl.len == 0
    let now = int64(epochTime())
    if real and unitSafetyMemo.hasKey(rootPath):
      let memo = unitSafetyMemo[rootPath]
      if memo.stamp <= now and now - memo.stamp <= UnitSafetyRecordSeconds:
        return memo.unsafe
    let units = enclosingUnits(rootPath)
    var recorded = ""
    var stamp = 0'i64
    if units.len > 0 and (parseUnitSafetyRecord(readCgroupRecord(
        units[0].dir, UnitSafetyRecordAttr), now, recorded, stamp) or
        parseUnitSafetyRecord(readUnitSafetyFile(userRuntimeDir(),
        units[0].dir), now, recorded, stamp)):
      if real:
        # Stamped with the record's own time: a memo never outlives it.
        unitSafetyMemo[rootPath] = UnitSafetyMemo(unsafe: recorded,
          stamp: stamp)
      return recorded
    var policies: seq[UnitPolicy]
    for unit in units:
      policies.add(queryUnitPolicy(unit,
        timeoutMillis = DelegationQueryTimeoutMillis, systemctl = systemctl))
    result = recordedReason(unitsUnsafeReason(units, policies))
    if real:
      if units.len > 0:
        let record = unitSafetyRecordText(result, now)
        if writeCgroupRecord(units[0].dir, UnitSafetyRecordAttr,
            record).len > 0:
          discard writeUnitSafetyFile(userRuntimeDir(), units[0].dir, record)
      unitSafetyMemo[rootPath] = UnitSafetyMemo(unsafe: result, stamp: now)
  else:
    discard rootPath
    discard systemctl
    ""

proc defaultMemoryCapModeAt*(explicitStatsKey: bool; root: CgroupRoot;
                             systemctl = ""): MemoryCapModeChoice =
  ## The default memory-cap mode for one launch whose host file does not set
  ## `[enforcement] memoryCap`: `narrowedDefaultMemoryCapMode` with this
  ## launch's facts. `root` is where placement puts the tree (Linux). The
  ## unit is asked only when nothing earlier already rules out a kill, and
  ## only where there is a root to cap in.
  var facts = MemoryCapDefaultFacts(os: CurrentMemoryCapOs,
    explicitStatsKey: explicitStatsKey, placementOff: root.state == crsOff,
    placementReason: root.reason)
  let choice = narrowedDefaultMemoryCapMode(facts)
  if choice.mode != mcmKill or facts.os != "linux" or
      root.state notin {crsDefault, crsExplicit} or root.path.len == 0:
    return choice
  facts.unitUnsafe = memoryCapUnitUnsafeAtLaunch(root.path, systemctl)
  narrowedDefaultMemoryCapMode(facts)
