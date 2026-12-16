when defined(macosx):
  import std/sets

import runquota_core
import runquota_host

const TelemetrySource = "macos-libproc"

when defined(macosx):
  const
    ProcPidTBsdInfo = 3.cint
    ProcPidTaskInfo = 4.cint
    RusageFlavorV4 = 4.cint
      ## `RUSAGE_INFO_V4` of `<sys/resource.h>`. A superset of V2 (the
      ## reaped-children times `ri_child_*` and the disk IO bytes) that adds
      ## `ri_lifetime_max_phys_footprint`; the same one `proc_pid_rusage`
      ## call reads it, so the footprint costs no extra system call.
    MaxChildListAttempts = 8
    MaxTreeProcesses = 65536
      ## A bound on one walk, so a fork bomb cannot make the walk itself
      ## unbounded; the sample then covers the processes visited.

  type
    DarwinPid = int32

    ProcBsdInfo {.importc: "struct proc_bsdinfo",
                   header: "<sys/proc_info.h>", bycopy.} = object
      pbi_status {.importc.}: uint32
      pbi_pid {.importc.}: uint32
      pbi_ppid {.importc.}: uint32
      pbi_start_tvsec {.importc.}: uint64
      pbi_start_tvusec {.importc.}: uint64

    ProcTaskInfo {.importc: "struct proc_taskinfo",
                    header: "<sys/proc_info.h>", bycopy.} = object
      pti_resident_size {.importc.}: uint64
      pti_total_user {.importc.}: uint64
      pti_total_system {.importc.}: uint64
      pti_numrunning {.importc.}: int32
        ## Threads running or runnable. A thread of a process that has been
        ## sent SIGSTOP keeps counting here until it actually halts.

    RusageInfoV4 {.importc: "struct rusage_info_v4",
                    header: "<sys/resource.h>", bycopy.} = object
      ri_user_time {.importc.}: uint64
      ri_system_time {.importc.}: uint64
      ri_phys_footprint {.importc.}: uint64
      ri_child_user_time {.importc.}: uint64
      ri_child_system_time {.importc.}: uint64
      ri_diskio_bytesread {.importc.}: uint64
      ri_diskio_byteswritten {.importc.}: uint64
      ri_lifetime_max_phys_footprint {.importc.}: uint64

    MachTimebaseInfoData {.importc: "mach_timebase_info_data_t",
                            header: "<mach/mach_time.h>", bycopy.} = object
      numer {.importc.}: uint32
      denom {.importc.}: uint32

    MacosProcessIdentity = object
      pid: uint64
      ppid: uint64
      startSeconds: uint64
      startMicroseconds: uint64
      status: uint32
        ## `pbi_status`: `SZOMB` for a process that has exited and waits
        ## for its parent to reap it.

  proc procPidInfo(pid, flavor: cint; arg: uint64; buffer: pointer;
                   bufferSize: cint): cint {.
    importc: "proc_pidinfo", header: "<libproc.h>".}

  proc procListChildPids(parent: DarwinPid; buffer: pointer;
                         bufferSize: cint): cint {.
    importc: "proc_listchildpids", header: "<libproc.h>".}
    ## Returns the NUMBER of child pids written (not bytes), or -1.

  proc procPidRusage(pid, flavor: cint; buffer: pointer): cint {.
    importc: "proc_pid_rusage", header: "<libproc.h>".}

  proc machTimebaseInfo(info: ptr MachTimebaseInfoData): cint {.
    importc: "mach_timebase_info", header: "<mach/mach_time.h>".}

  proc readIdentity(pid: DarwinPid; identity: var MacosProcessIdentity): bool =
    var info: ProcBsdInfo
    let bytes = procPidInfo(
      pid,
      ProcPidTBsdInfo,
      0'u64,
      addr info,
      cint(sizeof(info))
    )
    if bytes != cint(sizeof(info)) or info.pbi_pid != uint32(pid):
      return false
    identity = MacosProcessIdentity(
      pid: uint64(info.pbi_pid),
      ppid: uint64(info.pbi_ppid),
      startSeconds: info.pbi_start_tvsec,
      startMicroseconds: info.pbi_start_tvusec,
      status: info.pbi_status
    )
    true

  proc sameProcess(left, right: MacosProcessIdentity): bool =
    left.pid == right.pid and
      left.startSeconds == right.startSeconds and
      left.startMicroseconds == right.startMicroseconds

  proc childPids(parent: DarwinPid; children: var seq[DarwinPid]) =
    ## Appends the direct children of `parent`. The buffer is grown until
    ## the answer fits: a full buffer means the list may be truncated.
    var capacity = 32
    for _ in 0 ..< MaxChildListAttempts:
      var pids = newSeq[DarwinPid](capacity)
      let count = procListChildPids(parent, addr pids[0],
        cint(pids.len * sizeof(DarwinPid)))
      if count < 0:
        return
      if int(count) < capacity:
        for index in 0 ..< int(count):
          if pids[index] > 0:
            children.add(pids[index])
        return
      capacity *= 4

  proc treeIdentities(rootProcessId: DarwinPid): seq[MacosProcessIdentity] =
    ## The processes of the tree under `rootProcessId` (the root included),
    ## breadth first through `proc_listchildpids`. One cheap call per tree
    ## member, NOT a snapshot of every process on the host: on a busy
    ## machine that snapshot is thousands of `proc_pidinfo` calls per
    ## reading. Empty when the root is not there.
    var root: MacosProcessIdentity
    if not readIdentity(rootProcessId, root):
      return
    var queue = @[rootProcessId]
    var seen = initHashSet[uint64]()
    seen.incl(uint64(rootProcessId))
    result.add(root)
    var index = 0
    while index < queue.len and result.len < MaxTreeProcesses:
      var children: seq[DarwinPid] = @[]
      childPids(queue[index], children)
      inc index
      for child in children:
        if uint64(child) in seen:
          continue
        seen.incl(uint64(child))
        var identity: MacosProcessIdentity
        if readIdentity(child, identity):
          result.add(identity)
          queue.add(child)

  proc checkedAdd(total: var uint64; value: uint64) =
    if value > high(uint64) - total:
      total = high(uint64)
    else:
      total += value

  proc absoluteTimeMicros(ticks: uint64;
                          timebase: MachTimebaseInfoData): uint64 =
    if timebase.numer == 0'u32 or timebase.denom == 0'u32:
      return 0'u64
    let denominator = uint64(timebase.denom)
    let numerator = uint64(timebase.numer)
    let whole = ticks div denominator
    let remainder = ticks mod denominator
    var nanoseconds: uint64
    if whole > high(uint64) div numerator:
      nanoseconds = high(uint64)
    else:
      nanoseconds = whole * numerator
      nanoseconds.checkedAdd((remainder * numerator) div denominator)
    nanoseconds div 1_000'u64

  proc readMetrics(identity: MacosProcessIdentity; residentBytes,
                   cpuTimeMicros, cumulativeMicros, footprintBytes,
                   lifetimeMaxFootprintBytes, diskBytes: var uint64;
                   timebase: MachTimebaseInfoData): bool =
    if identity.pid > uint64(high(DarwinPid)):
      return false
    let pid = DarwinPid(identity.pid)
    var before, after: MacosProcessIdentity
    if not readIdentity(pid, before) or not sameProcess(identity, before):
      return false

    var task: ProcTaskInfo
    let bytes = procPidInfo(
      pid,
      ProcPidTaskInfo,
      0'u64,
      addr task,
      cint(sizeof(task))
    )
    if bytes != cint(sizeof(task)):
      return false
    if not readIdentity(pid, after) or not sameProcess(identity, after):
      return false

    residentBytes = task.pti_resident_size
    # XNU fills proc_taskinfo's CPU fields with Mach absolute-time ticks.
    # Convert through the running kernel's timebase before exposing the host
    # API's microsecond unit.
    var cpuTimeTicks = task.pti_total_user
    cpuTimeTicks.checkedAdd(task.pti_total_system)
    cpuTimeMicros = absoluteTimeMicros(cpuTimeTicks, timebase)

    # Own plus reaped descendants (`ri_child_*`): the macOS counterpart of
    # `utime + stime + cutime + cstime` in Linux's /proc/<pid>/stat, which is
    # what makes a reading of the tree not fall when a process exits and is
    # reaped inside it. Also in Mach absolute-time ticks. A process whose
    # rusage cannot be read (it exited meanwhile) is skipped like one whose
    # task info cannot.
    var usage: RusageInfoV4
    if procPidRusage(pid, RusageFlavorV4, addr usage) != 0.cint:
      return false
    var cumulativeTicks = usage.ri_user_time
    cumulativeTicks.checkedAdd(usage.ri_system_time)
    cumulativeTicks.checkedAdd(usage.ri_child_user_time)
    cumulativeTicks.checkedAdd(usage.ri_child_system_time)
    cumulativeMicros = absoluteTimeMicros(cumulativeTicks, timebase)
    # The footprint is what the kernel charges the process (compressed pages
    # included, unlike `pti_resident_size`), and the lifetime maximum is the
    # kernel's own high-water mark of it: both from the same rusage read.
    footprintBytes = usage.ri_phys_footprint
    lifetimeMaxFootprintBytes = usage.ri_lifetime_max_phys_footprint
    # The process's OWN storage bytes (no reaped-children share on macOS,
    # see `readMacosProcessDiskIo`), from the same read: the I/O series
    # costs nothing more here.
    diskBytes = usage.ri_diskio_bytesread
    diskBytes.checkedAdd(usage.ri_diskio_byteswritten)
    true

proc readMacosProcessDiskIo*(processId: uint64; bytesRead,
                             bytesWritten: var uint64): bool =
  ## `ri_diskio_bytesread` / `ri_diskio_byteswritten` of ONE process, from
  ## `proc_pid_rusage`. Works on a zombie (an exited, not yet reaped
  ## process), which is how the launcher reads the root's final figures
  ## between `waitid(WNOWAIT)` and `wait4`. Measured on macOS 26: the
  ## counters are the process's OWN bytes sent to storage; unlike
  ## `ri_child_user_time` there is no reaped-children share, so the bytes a
  ## reaped child wrote are NOT in its parent's figures (Linux folds them
  ## in). False when the process cannot be read.
  when defined(macosx):
    if processId == 0'u64 or processId > uint64(high(DarwinPid)):
      return false
    var usage: RusageInfoV4
    if procPidRusage(cint(processId), RusageFlavorV4, addr usage) != 0.cint:
      return false
    bytesRead = usage.ri_diskio_bytesread
    bytesWritten = usage.ri_diskio_byteswritten
    true
  else:
    false

proc sampleMacosProcessTreeTelemetryNative*(
    rootProcessId: uint64): HostProcessTreeTelemetrySample =
  when defined(macosx):
    if rootProcessId == 0'u64 or rootProcessId > uint64(high(DarwinPid)):
      return unavailableProcessTreeTelemetrySample(
        TelemetrySource,
        rootProcessId,
        "root process id is outside the Darwin PID range"
      )

    let tree = treeIdentities(DarwinPid(rootProcessId))
    if tree.len == 0:
      let detail = "root process is not present in libproc"
      return HostProcessTreeTelemetrySample(
        rootProcessId: rootProcessId,
        rootAlive: false,
        processCount: 0'u32,
        residentMemoryBytes: 0'u64,
        cpuTimeMicros: 0'u64,
        source: TelemetrySource,
        diagnostic: diagnostic(
          diagUnavailable,
          "host process telemetry unavailable",
          detail
        )
      )

    var residentMemoryBytes = 0'u64
    var cpuTimeMicros = 0'u64
    var cumulativeMicros = 0'u64
    var timebase: MachTimebaseInfoData
    if machTimebaseInfo(addr timebase) != 0.cint or timebase.denom == 0'u32:
      return unavailableProcessTreeTelemetrySample(
        TelemetrySource,
        rootProcessId,
        "the Mach absolute-time conversion is unavailable"
      )
    var footprintBytes = 0'u64
    var maxProcessFootprintBytes = 0'u64
    var diskBytes = 0'u64
    for row in tree:
      var rowResidentBytes, rowCpuTimeMicros, rowCumulativeMicros,
        rowFootprintBytes, rowLifetimeMaxBytes, rowDiskBytes: uint64
      if readMetrics(row, rowResidentBytes, rowCpuTimeMicros,
                     rowCumulativeMicros, rowFootprintBytes,
                     rowLifetimeMaxBytes, rowDiskBytes, timebase):
        diskBytes.checkedAdd(rowDiskBytes)
        residentMemoryBytes.checkedAdd(rowResidentBytes)
        cpuTimeMicros.checkedAdd(rowCpuTimeMicros)
        cumulativeMicros.checkedAdd(rowCumulativeMicros)
        footprintBytes.checkedAdd(rowFootprintBytes)
        maxProcessFootprintBytes = max(maxProcessFootprintBytes,
          rowLifetimeMaxBytes)

    HostProcessTreeTelemetrySample(
      rootProcessId: rootProcessId,
      rootAlive: true,
      processCount: uint32(tree.len),
      residentMemoryBytes: residentMemoryBytes,
      cpuTimeMicros: cpuTimeMicros,
      cumulativeCpuTimeMicros: cumulativeMicros,
      cumulativeCpuKnown: true,
      footprintBytes: footprintBytes,
      maxProcessFootprintBytes: maxProcessFootprintBytes,
      footprintKnown: true,
      # The live members' own bytes: a member that exits takes its bytes
        # with it (macOS keeps no reaped share), so the sampler's clamp keeps
        # the series from falling and the figure is a lower bound.
      ioBytes: diskBytes,
      ioKnown: true,
      source: TelemetrySource,
      diagnostic: okDiagnostic()
    )
  else:
    unavailableProcessTreeTelemetrySample(
      TelemetrySource,
      rootProcessId,
      "backend is only active on macOS"
    )

type
  MacosTreeMember* = object
    ## One process of a tree, named by its pid AND its start time, so a pid
    ## the kernel has since reused for another process is never mistaken for
    ## it (`stillMacosTreeMember`).
    pid*: int32
    startSeconds*: uint64
    startMicroseconds*: uint64

proc macosTreeMembers*(rootProcessId: uint64): seq[MacosTreeMember] =
  ## The processes of the tree under `rootProcessId`, the root included,
  ## found the same way the telemetry walk finds them: by ancestry, through
  ## `proc_listchildpids`. A process that left the tree by `setsid` and
  ## re-parenting to launchd before this walk is not found; nothing public
  ## on macOS names it. Empty when the root is not there or off macOS.
  when defined(macosx):
    if rootProcessId == 0'u64 or rootProcessId > uint64(high(DarwinPid)):
      return
    for identity in treeIdentities(DarwinPid(rootProcessId)):
      result.add(MacosTreeMember(pid: int32(identity.pid),
        startSeconds: identity.startSeconds,
        startMicroseconds: identity.startMicroseconds))
  else:
    discard rootProcessId

proc stillMacosTreeMember*(member: MacosTreeMember): bool =
  ## Whether `member.pid` is still the process the walk found (same start
  ## time). A zombie answers false: `proc_pidinfo(PROC_PIDTBSDINFO)`
  ## returns nothing for one (measured on macOS 26.5.1), and it runs
  ## nothing a signal could end.
  when defined(macosx):
    var now: MacosProcessIdentity
    readIdentity(DarwinPid(member.pid), now) and
      now.startSeconds == member.startSeconds and
      now.startMicroseconds == member.startMicroseconds
  else:
    discard member
    false

proc macosTreeMemberHalted*(member: MacosTreeMember): bool =
  ## Whether `member` can no longer run user code or finish a system call:
  ## none of its threads is running or runnable (`pti_numrunning` 0), or it
  ## is no longer the process the walk found (exited, a zombie, a reused
  ## pid).
  ##
  ## WHY THIS AND NOT THE PROCESS STATE. `kill(pid, SIGSTOP)` returns once
  ## the stop is posted, and the process reports itself stopped from then
  ## on, but a thread that is inside a system call finishes it before it
  ## halts. A thread inside `fork()` thus creates its child AFTER a walk
  ## that already saw the parent as stopped, and that child is never found.
  ## Only once no thread is running is the process's set of children final.
  when defined(macosx):
    if not stillMacosTreeMember(member):
      return true
    var info: ProcTaskInfo
    let bytes = procPidInfo(DarwinPid(member.pid), ProcPidTaskInfo, 0'u64,
      addr info, cint(sizeof(info)))
    if bytes != cint(sizeof(info)):
      # Unreadable: gone between the two calls, or not ours to read. Either
      # way waiting on it would not change what a walk finds.
      return not stillMacosTreeMember(member)
    info.pti_numrunning == 0
  else:
    discard member
    true

proc readMacosProcessFootprint*(processId: uint64; footprintBytes,
                                lifetimeMaxBytes: var uint64): bool =
  ## `ri_phys_footprint` and `ri_lifetime_max_phys_footprint` of ONE
  ## process. Works on a zombie: measured on macOS 26.5.1, a child that
  ## touched 302 MiB and exited reads footprint 0 and lifetime maximum
  ## 302 MiB between `waitid(WNOWAIT)` and the reap, and fails once reaped.
  ## That is how the launcher reads its root's peak after the exit. False
  ## when the process cannot be read.
  when defined(macosx):
    if processId == 0'u64 or processId > uint64(high(DarwinPid)):
      return false
    var usage: RusageInfoV4
    if procPidRusage(cint(processId), RusageFlavorV4, addr usage) != 0.cint:
      return false
    footprintBytes = usage.ri_phys_footprint
    lifetimeMaxBytes = usage.ri_lifetime_max_phys_footprint
    true
  else:
    discard processId
    false

proc readMacosTreeMember*(pid: int32; member: var MacosTreeMember): bool =
  ## `pid` as a tree member: its pid and start time, for a check by
  ## `stillMacosTreeMember` before it is signalled. False when it is gone.
  when defined(macosx):
    var identity: MacosProcessIdentity
    if pid <= 0 or not readIdentity(DarwinPid(pid), identity):
      return false
    member = MacosTreeMember(pid: pid, startSeconds: identity.startSeconds,
      startMicroseconds: identity.startMicroseconds)
    true
  else:
    discard pid
    discard member
    false

# ---------------------------------------------------------------------------
# Finding what a command left once its parents are gone
# ---------------------------------------------------------------------------
#
# On macOS a process whose parent exits is re-parented to launchd at once
# (pid 1; there is no subreaper), so a walk by ancestry from the launcher
# stops finding it the moment its parent is gone. What the process keeps is
# the environment it was executed with. A launcher that gives its command a
# value no other process can have (a path inside a fresh `mkdtemp`
# directory) can therefore recognise every process that inherited it, by
# reading each candidate's environment with `sysctl` `KERN_PROCARGS2`.

when defined(macosx):
  var
    CTL_KERN {.importc, header: "<sys/sysctl.h>".}: cint
    KERN_ARGMAX {.importc, header: "<sys/sysctl.h>".}: cint
    KERN_PROCARGS2 {.importc, header: "<sys/sysctl.h>".}: cint
    PROC_UID_ONLY {.importc, header: "<libproc.h>".}: uint32
    SZOMB {.importc, header: "<sys/proc.h>".}: uint32
      ## `p_stat` of a process that has exited and not been reaped.
    SSTOP {.importc, header: "<sys/proc.h>".}: uint32
      ## `p_stat` of a stopped process.

  proc sysctl(name: ptr cint; namelen: cuint; oldp: pointer;
              oldlenp: ptr csize_t; newp: pointer; newlen: csize_t): cint {.
    importc, header: "<sys/sysctl.h>".}
  proc procListPids(kind, typeinfo: uint32; buffer: pointer;
                    bufferSize: cint): cint {.
    importc: "proc_listpids", header: "<libproc.h>".}
    ## Returns the number of BYTES written (unlike `proc_listchildpids`),
    ## or a value <= 0 on failure.
  proc geteuid(): uint32 {.importc, header: "<unistd.h>".}
  type
    ExternProc {.importc: "struct extern_proc", header: "<sys/proc.h>",
                 bycopy.} = object
      p_stat {.importc.}: cchar
    KinfoProc {.importc: "struct kinfo_proc", header: "<sys/sysctl.h>",
                bycopy.} = object
      kp_proc {.importc.}: ExternProc

  var
    KERN_PROC {.importc, header: "<sys/sysctl.h>".}: cint
    KERN_PROC_PID {.importc, header: "<sys/sysctl.h>".}: cint

  proc kernelProcessState(pid: DarwinPid; state: var uint32): bool =
    ## `p_stat` of `pid` (`SSTOP`, `SZOMB`, ...) from `sysctl`
    ## {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid}, the interface `ps` reads a
    ## process's state from. Unlike `proc_pidinfo(PROC_PIDTBSDINFO)`, it
    ## answers for a zombie too. False when the process cannot be read (it
    ## is gone: the kernel then returns no `kinfo_proc`).
    ## sysctl(3): https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man3/sysctl.3.html
    var info: KinfoProc
    var size = csize_t(sizeof(info))
    var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, cint(pid)]
    if sysctl(addr mib[0], 4, addr info, addr size, nil, 0) != 0 or
        size != csize_t(sizeof(info)):
      return false
    state = uint32(uint8(info.kp_proc.p_stat))
    true

  proc procListPgrpPids(group: DarwinPid; buffer: pointer;
                        bufferSize: cint): cint {.
    importc: "proc_listpgrppids", header: "<libproc.h>".}
    ## Returns the NUMBER of pids written, or -1.

  proc notEarlier(identity: MacosProcessIdentity;
                  since: MacosTreeMember): bool =
    identity.startSeconds > since.startSeconds or
      (identity.startSeconds == since.startSeconds and
       identity.startMicroseconds >= since.startMicroseconds)

proc liveMacosTreeMember*(member: MacosTreeMember): bool =
  ## Whether `member.pid` is still the process that was found (same start
  ## time) and has not exited. A zombie does not count: it runs nothing
  ## and holds nothing, and `proc_pidinfo(PROC_PIDTBSDINFO)` returns
  ## nothing for one, so the read itself fails.
  when defined(macosx):
    var now: MacosProcessIdentity
    readIdentity(DarwinPid(member.pid), now) and
      now.startSeconds == member.startSeconds and
      now.startMicroseconds == member.startMicroseconds
  else:
    discard member
    false

proc macosOwnProcessesSince*(since: MacosTreeMember): seq[MacosTreeMember] =
  ## The live processes of this effective user that started no earlier than
  ## `since` (a command's root: its descendants all started after it), each
  ## named by its pid and start time. `proc_listpids(PROC_UID_ONLY, euid)`
  ## lists them; one `proc_pidinfo` each reads the start time. Processes of
  ## another user are not listed: this process could not signal them.
  ## https://github.com/apple-oss-distributions/xnu/blob/main/libsyscall/wrappers/libproc/libproc.h
  when defined(macosx):
    var capacity = 1024
    for _ in 0 ..< MaxChildListAttempts:
      var pids = newSeq[DarwinPid](capacity)
      let bytes = procListPids(PROC_UID_ONLY, geteuid(), addr pids[0],
        cint(capacity * sizeof(DarwinPid)))
      if bytes <= 0:
        return
      let count = int(bytes) div sizeof(DarwinPid)
      if count < capacity:
        for index in 0 ..< count:
          let pid = pids[index]
          if pid <= 0:
            continue
          var identity: MacosProcessIdentity
          # A zombie is not listed: `readIdentity` fails for one.
          if readIdentity(pid, identity) and identity.notEarlier(since):
            result.add(MacosTreeMember(pid: pid,
              startSeconds: identity.startSeconds,
              startMicroseconds: identity.startMicroseconds))
        return
      # A full buffer may be a truncated list: ask again with more room.
      capacity *= 4
  else:
    discard since

proc macosEnvironmentListHas*(member: MacosTreeMember; name,
                              element: string): bool =
  ## Whether `member` was executed with `name` in its environment whose
  ## value, read as a ':'-separated list, holds `element` as one of its
  ## items. Reads the process's argument area with `sysctl`
  ## {CTL_KERN, KERN_PROCARGS2, pid}, the interface `ps -E` uses: an `int`
  ## argc, the executable path, NUL padding, argc arguments, then the
  ## environment strings, each NUL-terminated
  ## (https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/kern_sysctl.c,
  ## `sysctl_procargsx`; sysctl(3):
  ## https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man3/sysctl.3.html).
  ## That is the environment as it was at the process's last `execve`;
  ## later `setenv`/`unsetenv` calls inside the process do not change it.
  ##
  ## False when the area cannot be read (a zombie has none; the kernel
  ## refuses another user's), and when `member.pid` no longer names the
  ## process that was found: the identity is checked AFTER the read, so an
  ## answer never describes a process that reused the pid.
  when defined(macosx):
    if member.pid <= 0 or name.len == 0 or element.len == 0:
      return false
    var argmax: cint
    var size = csize_t(sizeof(argmax))
    var mib = [CTL_KERN, KERN_ARGMAX, 0.cint]
    if sysctl(addr mib[0], 2, addr argmax, addr size, nil, 0) != 0 or
        argmax <= 0:
      return false
    var area = newString(int(argmax))
    size = csize_t(argmax)
    mib = [CTL_KERN, KERN_PROCARGS2, cint(member.pid)]
    if sysctl(addr mib[0], 3, addr area[0], addr size, nil, 0) != 0 or
        int(size) < sizeof(cint):
      return false
    let length = int(size)
    var argc: cint
    copyMem(addr argc, addr area[0], sizeof(cint))
    var at = sizeof(cint)
    # The executable path, then the NUL padding after it.
    while at < length and area[at] != '\0': inc at
    while at < length and area[at] == '\0': inc at
    # The arguments.
    var skipped = 0
    while at < length and skipped < int(argc):
      while at < length and area[at] != '\0': inc at
      inc at
      inc skipped
    # The environment, up to the first empty string.
    let prefix = name & "="
    var found = false
    while at < length and area[at] != '\0':
      let start = at
      while at < length and area[at] != '\0': inc at
      let entry = area[start ..< at]
      if entry.len > prefix.len and entry[0 ..< prefix.len] == prefix:
        var item = ""
        for c in entry[prefix.len .. ^1] & ":":
          if c == ':':
            if item == element:
              found = true
            item = ""
          else:
            item.add c
      inc at
    found and stillMacosTreeMember(member)
  else:
    discard member
    discard name
    discard element
    false

proc macosGroupHasStoppedMember*(group: int32): bool =
  ## Whether any process of process group `group` is stopped (`p_stat`
  ## `SSTOP`). Lists the group with `proc_listpgrppids` (libproc.h,
  ## https://github.com/apple-oss-distributions/xnu/blob/main/libsyscall/wrappers/libproc/libproc.h).
  ##
  ## Each member's state is read with `sysctl` `KERN_PROC_PID`
  ## (`kernelProcessState`), which answers for a ZOMBIE too: a zombie is
  ## not stopped, and a command that never reaps a child (a process that
  ## `exec`ed from a shell that had started one) keeps one in its group for
  ## its whole life. `proc_pidinfo` cannot tell a zombie from a process it
  ## failed to read, since it returns nothing for both.
  ##
  ## FAILS CLOSED. The caller must not act on a doubt, so every failure
  ## answers true: a listing that fails (`proc_listpgrppids` answers 0 then,
  ## not -1, since it divides `proc_listpids`'s byte count, which is 0 on
  ## failure: libproc.c in the same tree), an empty listing (the caller asks
  ## about a group that has at least one member, its command), and a listed
  ## member whose state cannot be read (it exited and was reaped between
  ## the listing and the read, or the read failed).
  when defined(macosx):
    if group <= 0:
      return true
    var capacity = 64
    for _ in 0 ..< MaxChildListAttempts:
      var pids = newSeq[DarwinPid](capacity)
      let count = procListPgrpPids(group, addr pids[0],
        cint(capacity * sizeof(DarwinPid)))
      if count <= 0:
        return true
      if int(count) < capacity:
        for index in 0 ..< int(count):
          if pids[index] <= 0:
            return true
          var state: uint32
          if not kernelProcessState(pids[index], state) or state == SSTOP:
            return true
        return false
      capacity *= 4
    true
  else:
    discard group
    true
