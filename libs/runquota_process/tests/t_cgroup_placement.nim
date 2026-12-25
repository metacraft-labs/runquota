## The rules of cgroup placement below admission, and the launcher's
## behaviour when placement cannot happen.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * Priority to `cpu.weight` (low 25, normal 100, high 400, urgent 1600,
##   reclaimed 1), and the nice fallback (reclaimed +10, low +5, else 0).
##   Mutation: any other value. A child's nice is checked as that increment
##   over the launcher's own nice (`tests/support/relative_nice.nim`), so the
##   suite holds under a niced launcher such as an agent session; where the
##   kernel's clamp would hide the increment the nice is reported NOT
##   CHECKED, or its case skipped, rather than checked vacuously.
## * A group name can never leave its directory: every byte outside
##   `[A-Za-z0-9_:@-]` is escaped, so `/`, `.`, `..`, `cgroup.procs`, control
##   bytes and non-ASCII bytes all become one plain component below the
##   root, distinct names stay distinct, and over-long names are shortened
##   with a hash and stay distinct. Mutation: keeping `.` or `/` unescaped
##   (the traversal cases fail).
## * `cpu.max` from a grant: quota = milli-CPU × 100 µs per 100 ms period,
##   never below the kernel's 1 ms. Mutation: a quota from whole CPUs.
## * The root: `off`, an explicit path (only inside the cgroup v2 mount, no
##   `.`/`..`), and the default below the caller's own `user@<uid>.service`
##   only. Mutation: accepting an explicit path outside the mount, or a
##   default for a process not inside its own user manager.
## * The capability records for Linux (placement on, and unavailable with
##   its reason), macOS and Windows, and their JSON.
## * Degradation, with real processes: a placement whose directories cannot
##   be created, and a leaf the kernel refuses the child (one that enables a
##   domain controller for its own children, EBUSY), both still start the child,
##   report why it is not placed, and give it the fallback nice. Mutation:
##   not applying `placementFallbackNice` when the child is not placed.
##   With the placement required (`requirePlacement`) both end the child
##   with `PlacementRequiredExitCode` before it executes anything.
##   Mutation: the child's check removed (the command runs unplaced).
## * Placement, where this user has a delegated cgroup v2 subtree: the
##   forked child writes itself into its leaf before it executes, and
##   `close` removes the leaf and the group directory once empty. Mutation:
##   the child skipping its write into `cgroup.procs`. (Reported SKIPPED
##   with the reason where there is no delegated subtree.)
##
## * Concurrent launchers of one group: each tree lands in its own leaf
##   although the others' clean-up keeps removing the group directory. Two mechanisms guard it, the root's lock (a clean-up never
##   runs between a launcher's preparation and its child's join) and the
##   retry of a directory that vanished anyway; the test fails when neither
##   is there. Mutation: launching and cleaning up without the root's lock
##   and without the retry (the reviewed implementation before both) -- 8
##   of 600 trees unplaced in one run.
##
## NO MOCKS: real processes, real cgroups of a test-owned root.
import std/[json, monotimes, os, osproc, sets, strutils, times, unittest]
import runquota_core
import runquota_process
when defined(linux):
  import std/posix
  import cgroup_test_root
  import relative_nice
  import reasoned_skip

when defined(linux):
  proc childNice(report: string): int =
    ## The nice the reporting child ran at: its `--report` line's first field.
    parseInt(report.splitWhitespace()[0])

  proc launchAndReport(target: CgroupTarget; fallback: int): string =
    ## Launch this binary in `--report` mode with `target` and `fallback`;
    ## return "<cgroupPath>|<problem>|<child's report>".
    var spec = commandSpec([getAppFilename(), "--report"])
    spec.cgroup = target
    spec.placementFallbackNice = fallback
    var child = launchProcess(spec)
    let info = child.info
    let completion = child.waitForCompletion()
    child.close()
    info.cgroupPath & "|" & info.cgroupProblem & "|" & completion.stdout.strip()

  proc launchRequired(target: CgroupTarget): (string, string, string, int) =
    ## As `launchAndReport`, with the placement required
    ## (`CommandSpec.requirePlacement`): the leaf, the problem, what the
    ## child printed and its exit status.
    var spec = commandSpec([getAppFilename(), "--report"])
    spec.cgroup = target
    spec.requirePlacement = true
    var child = launchProcess(spec)
    let info = child.info
    let completion = child.waitForCompletion()
    child.close()
    (info.cgroupPath, info.cgroupProblem, completion.stdout.strip(),
      completion.exitCode)

  if paramCount() >= 1 and paramStr(1) == "--report":
    # The child: its nice value and its cgroup.
    echo $ownNice() & " " &
      cgroupOfPid(getCurrentProcessId())
    quit(0)

  # glibc's CPU affinity calls: https://man7.org/linux/man-pages/man3/CPU_SET.3.html
  type Cpu_set {.importc: "cpu_set_t", header: "<sched.h>".} = object
  let CpuSetBits {.importc: "CPU_SETSIZE", header: "<sched.h>".}: cint
  proc cpusetZero(s: var Cpu_set) {.importc: "CPU_ZERO", header: "<sched.h>".}
  proc cpusetSet(n: cint; s: var Cpu_set) {.importc: "CPU_SET",
    header: "<sched.h>".}
  proc cpusetIsSet(n: cint; s: var Cpu_set): cint {.importc: "CPU_ISSET",
    header: "<sched.h>".}
  proc sched_getaffinity(pid: Pid; size: cint; s: var Cpu_set): cint {.
    importc, header: "<sched.h>".}
  proc sched_setaffinity(pid: Pid; size: cint; s: var Cpu_set): cint {.
    importc, header: "<sched.h>".}

  if paramCount() == 3 and paramStr(1) == "--spin":
    # `count` busy processes (this one and its forks) until `ms` after the
    # start; this one waits for the others, so its `rusage` holds them all.
    let until = getMonoTime() + initDuration(
      milliseconds = parseInt(paramStr(3)))
    var others: seq[Pid]
    for _ in 1 ..< parseInt(paramStr(2)):
      let pid = fork()
      if pid == 0:
        while getMonoTime() < until: discard
        exitnow(0)
      others.add(pid)
    while getMonoTime() < until: discard
    var failed = 0
    for pid in others:
      var status: cint
      if pid < 0 or waitpid(pid, status, 0) != pid or status != 0:
        inc failed
    quit(failed)

  if paramCount() >= 3 and paramStr(1) == "--churn":
    # One of several concurrent launchers of the same group: launch
    # `count` short children into the group, one after the other, each in
    # a leaf of its own (every placed tree is measured by its own leaf unless
    # the memory cap mode is off), each removing its leaf and the group
    # directory when it is the last one out. Exit status: how many children were not placed, or did not run
    # in their own leaf of the group (0 = every one was).
    let target = targetFor(CgroupRoot(state: crsExplicit, path: paramStr(2)),
      "churn", sessionPriorityNormal, reclaimed = false)
    var misplaced = 0
    for _ in 0 ..< parseInt(paramStr(3)):
      let parts = launchAndReport(target, LowPriorityNiceIncrement).split('|')
      let report = parts[2].splitWhitespace()
      if parts[0].parentDir != target.dirPath or
          not parts[0].extractFilename.startsWith(CapLeafPrefix) or
          report.len < 2 or
          report[1] != parts[0][CgroupMountPoint.len .. ^1]:
        inc misplaced
        stderr.writeLine("misplaced: " & parts[0] & " | " & parts[1] &
          " | " & parts[2])
    quit(min(misplaced, 100))

suite "cgroup placement rules":
  test "priority to cpu.weight, and the nice fallback":
    check cpuWeightFor(sessionPriorityLow) == 25
    check cpuWeightFor(sessionPriorityNormal) == 100
    check cpuWeightFor(sessionPriorityHigh) == 400
    check cpuWeightFor(sessionPriorityUrgent) == 1600
    check ReclaimedCpuWeight == 1
    for p in SessionPriority:
      if p != high(SessionPriority):
        check cpuWeightFor(p) < cpuWeightFor(succ(p))
      check ReclaimedCpuWeight < cpuWeightFor(p)
    check fallbackNice(sessionPriorityUrgent, reclaimed = true) == 10
    check fallbackNice(sessionPriorityLow, reclaimed = false) == 5
    check fallbackNice(sessionPriorityNormal, reclaimed = false) == 0
    check fallbackNice(sessionPriorityHigh, reclaimed = false) == 0
    check fallbackNice(sessionPriorityUrgent, reclaimed = false) == 0

  test "Windows: priority to Job Object class, and the switch resolution":
    # The five classes below realtime, lowest to highest, no collision, each
    # one step above the one below -- the Windows analogue of the cpu.weight
    # tiers. Mutation: any other mapping, e.g. normal for every tier.
    check jobPriorityClassFor(sessionPriorityLow, false) == BelowNormalPriorityClass
    check jobPriorityClassFor(sessionPriorityNormal, false) == NormalPriorityClass
    check jobPriorityClassFor(sessionPriorityHigh, false) == AboveNormalPriorityClass
    check jobPriorityClassFor(sessionPriorityUrgent, false) == HighPriorityClass
    # A reclaimed grant goes to idle whatever its group.
    for p in SessionPriority:
      check jobPriorityClassFor(p, reclaimed = true) == IdlePriorityClass
    # No two tiers share a class.
    var seen: HashSet[uint32]
    for p in SessionPriority:
      seen.incl jobPriorityClassFor(p, false)
    seen.incl IdlePriorityClass
    check seen.len == 5
    # The switch: the variable's `off` wins; `on` turns it on; empty and any
    # other value defer to the host switch. Mutation: ignoring the `off`
    # override, or defaulting an empty value to on.
    check resolveJobPriority("off", hostSwitchOn = true) == false
    check resolveJobPriority("on", hostSwitchOn = false) == true
    check resolveJobPriority("", hostSwitchOn = false) == false
    check resolveJobPriority("", hostSwitchOn = true) == true
    check resolveJobPriority("  off  ", hostSwitchOn = true) == false
    check resolveJobPriority("garbage", hostSwitchOn = true) == true
    check resolveJobPriority("garbage", hostSwitchOn = false) == false

  test "a group name cannot leave its directory":
    let root = "/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/runquota.slice"
    let hostile = ["..", ".", "../..", "a/../../b", "/etc", "x/",
      "cgroup.procs",
      "cpu.weight", "reclaimed", "shared", "a\nb", "a\0b", "tab\there",
      "ünïcode", "%2E%2E", "~", "-", "@", "a:b@c-d_e"]
    var seen = initHashSet[string]()
    for name in hostile:
      let dir = groupDirName(name)
      check '/' notin dir
      check '.' notin dir
      check '\0' notin dir and '\n' notin dir
      check dir.startsWith(GroupDirPrefix)
      check dir != ReclaimedDirName
      check dir.len <= 255
      for ch in dir[GroupDirPrefix.len .. ^1]:
        check ch in {'A'..'Z', 'a'..'z', '0'..'9', '_', ':', '@', '-', '%', '~'}
      let target = targetFor(CgroupRoot(state: crsExplicit, path: root), name,
        sessionPriorityNormal, reclaimed = false)
      # A cgroup path is always `/`-separated (see `cgroupChild` in
      # `cgroup_placement.nim`), on every OS it is built, tested and
      # printed on -- but `std/os`'s `parentDir` and `normalizedPath`
      # reassemble a path with the HOST's native separator, which rewrites
      # it to `\` on Windows even though no `\` was ever in it. So the
      # grandparent is taken by hand here, by `/`, instead of through
      # `parentDir`.
      let leaf = target.leafPath
      check leaf.startsWith(root & "/")
      let withoutLeaf = leaf[0 ..< leaf.rfind('/')]
      let grandparent = withoutLeaf[0 ..< withoutLeaf.rfind('/')]
      check grandparent == root
      check not seen.contains(dir)
      seen.incl(dir)
    check groupDirName("a:b@c-d_e") == "group-a:b@c-d_e"
    check groupDirName("..") == "group-%2E%2E"
    check groupDirName("%2E%2E") == "group-%252E%252E"
    check groupDirName("") == "group-" & InteractiveSessionGroup
    check groupDirName("reclaimed") == "group-reclaimed"

  test "long names are shortened and stay distinct":
    let a = repeat('/', 128)
    let b = repeat('/', 127) & "."
    let c = repeat('x', 128)
    for name in [a, b]:
      let escaped = escapeGroupName(name)
      check escaped.len <= MaxEscapedNameBytes
      check '~' in escaped
      check GroupDirPrefix.len + escaped.len <= 255
      # The cut never splits an escape: every `%` is followed by two hex
      # digits before the `~`.
      let body = escaped.split('~')[0]
      var i = 0
      while i < body.len:
        if body[i] == '%':
          check i + 2 < body.len + 1 and body.len >= i + 3
          i += 3
        else:
          i += 1
    check escapeGroupName(a) != escapeGroupName(b)
    check escapeGroupName(c) == c # 128 plain bytes fit unshortened

  test "cpu.max from a grant":
    check cpuMaxFor(1000) == "100000 100000"
    check cpuMaxFor(2500) == "250000 100000"
    check cpuMaxFor(8000) == "800000 100000"
    check cpuMaxFor(10) == "1000 100000" # the kernel's 1 ms minimum
    check cpuMaxFor(0) == "1000 100000"

  test "cap leaves and targets":
    let root = CgroupRoot(state: crsExplicit, path: "/sys/fs/cgroup/t/r")
    let capped = targetFor(root, "g", sessionPriorityHigh, reclaimed = false,
      capMilli = 2000, launcherPid = 42, capSequence = 7)
    check capped.leafPath == "/sys/fs/cgroup/t/r/group-g/cap-42-7"
    check capped.cpuMax == "200000 100000"
    check capped.cpuWeight == 400
    check capped.isCapLeaf
    let reclaimed = targetFor(root, "g", sessionPriorityHigh, reclaimed = true)
    check reclaimed.leafPath == "/sys/fs/cgroup/t/r/reclaimed/shared"
    check reclaimed.cpuWeight == ReclaimedCpuWeight
    check not reclaimed.isCapLeaf
    check not targetFor(CgroupRoot(state: crsOff), "g", sessionPriorityHigh,
      reclaimed = false).placed

  test "the root":
    const own = "0::/user.slice/user-1000.slice/user@1000.service/app.slice/x.scope\n"
    check resolveCgroupRoot("off", own, 1000, hostSwitchOn = true,
        isLinux = true).state == crsOff
    check resolveCgroupRoot(" off ", own, 1000, hostSwitchOn = true,
        isLinux = true).state == crsOff
    let default = resolveCgroupRoot("", own, 1000, hostSwitchOn = true,
        isLinux = true)
    check default.state == crsDefault
    check default.path ==
      "/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/runquota.slice"
    # Another uid's manager, a system service, cgroup v1 only: no default.
    check resolveCgroupRoot("", own, 1001, hostSwitchOn = true,
        isLinux = true).state == crsUnavailable
    check resolveCgroupRoot("", "0::/system.slice/ci.service\n", 1000,
      hostSwitchOn = true, isLinux = true).state == crsUnavailable
    check resolveCgroupRoot("", "1:cpu:/x\n", 1000,
      hostSwitchOn = true, isLinux = true).state == crsUnavailable
    # A DEFAULT THAT CANNOT BE HAD IS OFF: with the switch on only because
    # the host file is silent (`switchByDefault`), a host that cannot place
    # resolves to off with the reason, so nothing is applied or said; one
    # that can place resolves as before. A switch the file turns on stays
    # unavailable and reported. Mutation: dropping the conversion (each
    # unplaceable default then reads unavailable).
    let byDefault = resolveCgroupRoot("", own, 1000, hostSwitchOn = true,
      isLinux = true, switchByDefault = true)
    check byDefault.state == crsDefault
    check byDefault.path == default.path
    for (procSelf, uid) in [(own, 1001), ("0::/system.slice/ci.service\n", 1000),
                            ("1:cpu:/x\n", 1000)]:
      checkpoint(procSelf & " uid " & $uid)
      let quiet = resolveCgroupRoot("", procSelf, uid, hostSwitchOn = true,
        isLinux = true, switchByDefault = true)
      check quiet.state == crsOff
      check "on by default only where this host can place trees" in
        quiet.reason
      check resolveCgroupRoot("", procSelf, uid, hostSwitchOn = true,
        isLinux = true).state == crsUnavailable
    # An explicit root, or `off`, is never a default.
    check resolveCgroupRoot("/sys/fs/cgroup/a/b", own, 1000,
      hostSwitchOn = true, isLinux = true,
      switchByDefault = true).state == crsExplicit
    check resolveCgroupRoot("/tmp/x", own, 1000, hostSwitchOn = true,
      isLinux = true, switchByDefault = true).state == crsUnavailable
    # The host switch: the variable's explicit root turns placement on
    # whatever the switch says, and its `off` wins over an on.
    check resolveCgroupRoot("", own, 1000, hostSwitchOn = false,
      isLinux = true).state == crsOff
    let explicit = resolveCgroupRoot("/sys/fs/cgroup/a/b/", own, 1000,
      hostSwitchOn = false, isLinux = true)
    check explicit.state == crsExplicit
    check explicit.path == "/sys/fs/cgroup/a/b"
    for bad in ["/tmp/x", "relative", "/sys/fs/cgroup", "/sys/fs/cgroup/",
                "/sys/fs/cgroup/../../etc", "/sys/fs/cgroup/a/./b",
                "/sys/fs/cgroupX/a", "/sys/fs/cgroup/a\nb"]:
      let resolved = resolveCgroupRoot(bad, own, 1000, hostSwitchOn = true,
          isLinux = true)
      check resolved.state == crsUnavailable
      check resolved.reason.startsWith(CgroupRootEnvVar)
    check resolveCgroupRoot("", own, 1000, hostSwitchOn = true,
        isLinux = false).state ==
      crsUnavailable

proc entryOf(record: EnforcementRecord;
             mechanism: EnforcementMechanism): EnforcementEntry =
  for item in record.entries:
    if item.mechanism == mechanism:
      return item
  raise newException(KeyError, "no " & $mechanism & " entry")

suite "capability records":
  test "Linux with placement, and without":
    # A root whose parent has no `cpu.idle` (a kernel before 5.15, or this
    # path that names no cgroup at all): reclaimed work is held by the
    # weight alone, which the record calls degraded and explains.
    let on = enforcementRecordFor("linux",
      CgroupRoot(state: crsDefault, path: "/sys/fs/cgroup/u/runquota.slice"), "")
    check on.placement == "on"
    check on.gaps.len == 2
    check on.entryOf(emReclaimed).level == elDegraded
    check "no cgroup v2 cpu.idle" in on.entryOf(emReclaimed).gap
    check on.entryOf(emMemoryCap).gap.len > 0
    # The same with `cpu.idle` there: enforced, as an idle entity. The file
    # is all the record reads (`cpuIdleOffered`), so a scratch parent that
    # carries one stands for a kernel that offers it; nothing is placed.
    let idleParent = getTempDir() / ("rq-idle-" & $getCurrentProcessId())
    createDir(idleParent)
    defer: removeDir(idleParent)
    writeFile(idleParent / CpuIdleFileName, "0\n")
    let idle = enforcementRecordFor("linux",
      CgroupRoot(state: crsDefault, path: idleParent / "runquota.slice"), "")
    check idle.gaps.len == 1
    check idle.entryOf(emReclaimed).level == elEnforced
    check "cpu.idle 1" in idle.entryOf(emReclaimed).how
    let off = enforcementRecordFor("linux",
      CgroupRoot(state: crsDefault, path: "/sys/fs/cgroup/u/runquota.slice"),
      "the cpu controller is not delegated")
    check off.placement == "unavailable"
    check off.gaps.len == 4
    for item in off.gaps:
      if item.mechanism != emMemoryCap:
        check "the cpu controller is not delegated" in item.gap
    let turnedOff = enforcementRecordFor("linux", CgroupRoot(state: crsOff,
      reason: "off by default"))
    check turnedOff.placement == "off"
    # Off: nothing but the reclaimed nice; no nice for a low group.
    check turnedOff.entries[0].level == elAdmissionOnly
    check turnedOff.entries[1].level == elDegraded
    check "off by default" in turnedOff.entries[0].gap

  test "macOS and Windows name what they lack":
    # macOS with the qos switch OFF (default) enforces nothing below
    # admission (its nice +10 is applied but does not schedule); Windows
    # (job-priority OFF by default) enforces the width cap (Job Object CPU rate control) and the
    # reclaimed tree's unconditional below-normal class.
    for (os, enforced) in [("macos", newSeq[string]()),
                           ("windows", @["width-cap", "reclaimed"])]:
      let record = enforcementRecordFor(os)
      check record.gaps.len == 4 - enforced.len
      let parsed = parseJson(record.toJson())
      check parsed["os"].getStr == os
      check parsed["mechanisms"].len == 4
      for item in parsed["mechanisms"]:
        if item["mechanism"].getStr in enforced:
          check item["level"].getStr == "enforced"
          check item["gap"].getStr.len == 0
        else:
          check item["level"].getStr != "enforced"
          check item["gap"].getStr.len > 0
      check "not enforced: priority: " in record.summaryLine
    check "macOS has no hard CPU cap" in enforcementRecordFor(
        "macos").summaryLine
    check "width-cap=enforced" in enforcementRecordFor("windows").summaryLine
    check "no backend for plan9" in enforcementRecordFor("plan9").summaryLine

  test "Windows job-priority switch: off is admission-only, on enforces the lower tiers and flags the urgent gap":
    # OFF (default): priority between a user's groups is admission-only, the
    # reclaimed tree keeps its unconditional below-normal class, the width cap
    # is enforced. Mutation: windowsRecord's off branch claiming priority is
    # enforced would make the gap checks below fail.
    let off = enforcementRecordFor("windows")
    check off.entries[0].mechanism == emPriority
    check off.entries[0].level == elAdmissionOnly
    check "job priority off:" in off.entries[0].gap
    check "off by default" in off.entries[0].gap
    check off.entries[1].mechanism == emReclaimed
    check off.entries[1].level == elEnforced
    check "below-normal" in off.entries[1].how
    check off.entries[2].level == elEnforced # width-cap
    check off.gaps.len == 2 # priority, memory-cap
    # ON: the lower tiers (idle/below-normal/normal/above-normal, i.e.
    # reclaimed/low/normal/high) are enforced by a Job Object priority class
    # per group and the reclaimed tree is forced all the way to idle; but the
    # urgent tier's high priority class needs a privilege an ordinary launcher
    # lacks, so priority is DEGRADED with that caveat as a structural gap, not
    # a bare "enforced". Mutation: marking priority enforced with no gap (or
    # dropping the on branch) fails here.
    let on = enforcementRecordFor("windows", jobPriorityOn = true)
    check on.entries[0].mechanism == emPriority
    check on.entries[0].level == elDegraded
    check "priority class" in on.entries[0].how
    check "urgent tier" in on.entries[0].gap
    check "SeIncreaseBasePriorityPrivilege" in on.entries[0].gap
    check on.entries[1].level == elEnforced
    check "idle" in on.entries[1].how
    check on.gaps.len == 2
    check on.gaps[0].mechanism == emPriority
    check on.gaps[1].mechanism == emMemoryCap
    # A reason the resolver supplies for the off state reaches the gap text.
    let offReason = enforcementRecordFor("windows", jobPriorityOn = false,
      jobPriorityProblem = "turned off by RUNQUOTA_JOB_PRIORITY=off")
    check "turned off by RUNQUOTA_JOB_PRIORITY=off" in offReason.entries[0].gap

  test "the JSON is valid with hostile text":
    var record = enforcementRecordFor("linux", CgroupRoot(state: crsUnavailable,
      reason: "quote \" backslash \\ newline \n control \x01"))
    let parsed = parseJson(record.toJson())
    check "quote \" backslash \\ newline \n control \x01" in
      parsed["placement_problem"].getStr

when defined(linux):
  suite "launching without and with a cgroup (Linux)":
    test "directories that cannot be created: started, reported, nice fallback":
      # The parent of this root does not exist, so nothing can be created
      # (and nothing is).
      let root = "/sys/fs/cgroup/runquota-test-absent-" & $getCurrentProcessId() &
        "/root"
      let target = targetFor(CgroupRoot(state: crsExplicit, path: root), "g",
        sessionPriorityLow, reclaimed = false)
      let parts = launchAndReport(target, LowPriorityNiceIncrement).split('|')
      check parts[0] == ""
      check "cannot create cgroup" in parts[1]
      checkNice(childNice(parts[2]), nicedBy(LowPriorityNiceIncrement))
      check not dirExists(root.parentDir)

    test "a required placement that cannot be had: nothing is executed":
      # As above, with `requirePlacement`: the child ends before it executes
      # the command, with `PlacementRequiredExitCode`, and the problem is
      # reported as before. Mutation: the child's check removed (the
      # command runs unplaced and prints its report).
      let root = "/sys/fs/cgroup/runquota-test-absent-" & $getCurrentProcessId() &
        "/required"
      let target = targetFor(CgroupRoot(state: crsExplicit, path: root), "g",
        sessionPriorityNormal, reclaimed = false)
      let (leaf, problem, output, status) = launchRequired(target)
      check leaf == ""
      check "cannot create cgroup" in problem
      check output == ""
      check status == PlacementRequiredExitCode
      check not dirExists(root.parentDir)

    test "no target: the fallback nice alone":
      # The nice IS this case's subject: where the clamp hides it, skip.
      if not niceRoomFrom(launcherNice):
        skipBecause(noNiceRoomReason(launcherNice))
      else:
        let parts = launchAndReport(CgroupTarget(),
            ReclaimedNiceIncrement).split('|')
        check parts[0] == ""
        check parts[1] == ""
        check childNice(parts[2]) == nicedBy(ReclaimedNiceIncrement)

    var reason = ""
    let testRoot = delegatedTestRoot(reason)

    test "placed: the child is created in its leaf, and close removes it":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        let target = targetFor(CgroupRoot(state: crsExplicit, path: testRoot),
          "unit", sessionPriorityHigh, reclaimed = false)
        let parts = launchAndReport(target, LowPriorityNiceIncrement).split('|')
        # A leaf of the tree's own, directly in the group's directory.
        check parts[0].parentDir == target.dirPath
        check parts[0].extractFilename.startsWith(CapLeafPrefix)
        check parts[1] == ""
        let report = parts[2].splitWhitespace()
        checkNice(childNice(parts[2]), launcherNice) # placed: no fallback nice
        check report[1] == parts[0][CgroupMountPoint.len .. ^1]
        check not dirExists(parts[0])
        check not dirExists(target.dirPath)

    test "concurrent launchers of one group never lose a tree to the other's clean-up":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        # Four launchers in one group, each starting short trees one after
        # another, every tree in a leaf of its own: its end lets its launcher
        # remove the group directory while another launcher is preparing its
        # leaf there, or has a child joining it. Every tree must still land
        # in its leaf. Mutation: no root lock and no retry of a directory removed
        # during preparation -- trees then run unplaced.
        const launchers = 4
        const launchesEach = 150
        var churners: seq[Process]
        for _ in 0 ..< launchers:
          churners.add(startProcess(getAppFilename(),
            args = ["--churn", testRoot, $launchesEach],
            options = {poParentStreams}))
        var misplaced = 0
        for churner in churners:
          misplaced += churner.waitForExit()
          churner.close()
        check misplaced == 0
        check cgroupDirsBelow(testRoot).len == 0

    test "two trees of one group share its CPU equally, whatever their widths":
      # Every tree has a leaf of its own at the default weight, so a tree of
      # one busy process beside a tree of four gets about half the CPU, not a
      # fifth. Both are held on one CPU, where they must compete.
      # Falsifying mutation: launching into the group's shared leaf (the
      # narrow tree then gets about a fifth).
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        var allowed: Cpu_set
        cpusetZero(allowed)
        check sched_getaffinity(Pid(0), sizeof(allowed).cint, allowed) == 0
        var cpu = cint(0)
        while cpu < CpuSetBits and cpusetIsSet(cpu, allowed) == 0:
          inc cpu
        require cpu < CpuSetBits
        var one: Cpu_set
        cpusetZero(one)
        cpusetSet(cpu, one)
        proc spinners(count: int): LaunchedProcess =
          # Started by this process while it is held on one CPU, which the
          # children inherit; they end by themselves after 4 s.
          var spec = commandSpec([getAppFilename(), "--spin", $count, "4000"])
          spec.cgroup = targetFor(CgroupRoot(state: crsExplicit,
            path: testRoot), "split", sessionPriorityNormal, reclaimed = false)
          launchProcess(spec)
        var narrow, wide: LaunchedProcess
        check sched_setaffinity(Pid(0), sizeof(one).cint, one) == 0
        try:
          narrow = spinners(1)
          wide = spinners(4)
        finally:
          # Also when a launch raises: the later cases need every CPU.
          check sched_setaffinity(Pid(0), sizeof(allowed).cint, allowed) == 0
        let narrowDone = narrow.waitForCompletion(60_000)
        let wideDone = wide.waitForCompletion(60_000)
        check narrow.info.cgroupPath.parentDir == wide.info.cgroupPath.parentDir
        check narrow.info.cgroupPath.extractFilename.startsWith(CapLeafPrefix)
        check wide.info.cgroupPath.extractFilename.startsWith(CapLeafPrefix)
        narrow.close()
        wide.close()
        check narrowDone.exitCode == 0 and wideDone.exitCode == 0
        let a = narrowDone.totals.cpuUserMicros + narrowDone.totals.cpuSysMicros
        let b = wideDone.totals.cpuUserMicros + wideDone.totals.cpuSysMicros
        let percent = int(100'u64 * a div max(a + b, 1'u64))
        echo "    one process ", a, " us, four ", b, " us: ", percent, "%"
        check percent >= 35
        check percent <= 65

    test "a child that cannot join its leaf: started unplaced, reported, nice fallback":
      if testRoot.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        withSharedLeaves(trees):
          # A leaf that enables a DOMAIN controller (memory; cpu is threaded
          # and exempt) for children of its own refuses processes (cgroup v2's
          # no-internal-process rule: EBUSY), so the child's write into it
          # fails after the parent opened it. Only this test root's own
          # directories are changed. A leaf of a tree's own is made by the
          # launch, so this needs the shared one, which the test can prepare
          # to refuse the child: a tree inside its caller's unit
          # (`withSharedLeaves`), at the stage `controller` (the memory
          # controller, no leaf of its own for it).
          let target = targetFor(CgroupRoot(state: crsExplicit, path: trees),
            "refuses", sessionPriorityLow, reclaimed = false)
          var problem = ""
          check prepareTarget(target, problem)
          writeFile(trees / "cgroup.subtree_control", "+memory")
          writeFile(target.dirPath / "cgroup.subtree_control", "+memory")
          writeFile(target.leafPath / "cgroup.subtree_control", "+memory")
          putEnv(MemoryCapStageEnvVar, "controller")
          let parts = launchAndReport(target,
            LowPriorityNiceIncrement).split('|')
          delEnv(MemoryCapStageEnvVar)
          check parts[0] == ""
          check "the child could not join " & target.leafPath in parts[1]
          checkNice(childNice(parts[2]), nicedBy(LowPriorityNiceIncrement))
          check parts[2].splitWhitespace()[1] !=
            target.leafPath[CgroupMountPoint.len .. ^1]
          # The failed attempt's empty directories were taken away.
          check cgroupDirsBelow(trees).len == 0
          # Required, the same refusal runs nothing (the fork path's join).
          check prepareTarget(target, problem)
          writeFile(target.dirPath / "cgroup.subtree_control", "+memory")
          writeFile(target.leafPath / "cgroup.subtree_control", "+memory")
          # The stage variable is this case's alone: it is removed whatever the
          # launch does, so a later case never runs with it.
          putEnv(MemoryCapStageEnvVar, "controller")
          let (leaf, why, output, status) =
            try: launchRequired(target)
            finally: delEnv(MemoryCapStageEnvVar)
          check leaf == ""
          check "the child could not join " & target.leafPath in why
          check output == ""
          check status == PlacementRequiredExitCode
          check cgroupDirsBelow(trees).len == 0

    if testRoot.len > 0:
      let problem = removeTestRoot(testRoot)
      doAssert problem.len == 0, problem
