## What each running lease uses of what it holds, for `runquota pressure`.
##
## WHY. A lease holds its reservation until it ends. When a host is full, the
## question is who holds memory without using it, and the ledger alone cannot
## say: it knows what was promised, not what is used. This module reads the
## use and names it with one word. IT IS SHOWN ONLY: no admission decision
## reads any of it, and nothing here signals a process.
##
## THE WORD MUST NOT ACCUSE WRONGLY, because somebody may end a job on the
## strength of it. The CPU figure can only be too LOW: work a figure misses is
## missing from it. So `working` is always safe to say, and `idle` is said only
## where no missing work is known or seen:
## * the lease has a witness (a cgroup of its tree), and at every reading each
##   process of the tree was inside it. A nested lease or a `systemd-run
##   --scope` moves its work out, and an outer cgroup then looks empty. The
##   daemon knows its nested leases, so one granted since the first reading
##   counts too. A short `systemd-run` between two readings is NOT seen, which
##   is one reason why the text of an idle lease tells to ask its owner;
## * without a witness the figure is the process tree's. A daemonized worker is
##   not in it, and neither are the children of a parent that ignores SIGCHLD.
##   Such a lease is `unknown` where another would be idle;
## * a small tree may only wait for work done elsewhere (`systemd-run --wait`,
##   the client of a build daemon), so it is `not_visible`. Small is judged by
##   its own memory: the page cache of a file it once read is not a sign of
##   work;
## * a figure that cannot be read makes the lease `unknown`.
## An idle lease may still wait for a GPU, the network or a server.
##
## WHERE THE FIGURES COME FROM (Linux). With a witness: `memory.current`, `anon`
## of `memory.stat`, `cpu.stat` and `cgroup.events`, and the resident memory of
## the tree's processes outside that cgroup. Without: the child's
## process tree, its resident memory, and the CPU time of the processes alive
## now with the children they have reaped.
## https://docs.kernel.org/admin-guide/cgroup-v2.html
## https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html
##
## THE CPU TIME IS A MEASUREMENT (`lease-cpu`, off by default): one reading per
## lease and minute, kept for ten minutes. Without it the report has memory
## and age, and every word that needs CPU time is `unknown`.

import std/[options, os, sets, strutils]

import ./untouched_memory

type
  LeaseUseSource* = object
    ## Where one lease is read, copied out under the daemon's lock so that
    ## the reading itself needs none.
    leaseId*: uint64
    grantSeq*: uint64
      ## Tells a lease from a later one of the same id.
    childPid*: uint64
      ## 0 when none is known here. A VM's restart gives its lease another.
    childStartStamp*: uint64 ## 0: not known
    witnessPath*: string ## the cgroup directory, "" without a witness
    witnessInode*: uint64
    nestedNow*: bool ## it has a running nested lease
    nestedAtMillis*: int64 ## when its last nested lease was granted; 0: none

  CpuReading* = object
    atMillis*: int64
    cpuMicros*: uint64
    whole*: bool
      ## No work of the lease was seen, or known to the daemon, outside what
      ## this figure counts.

  CpuWindow* = seq[CpuReading]
    ## A lease's readings, the oldest first.

  LeaseUseWord* = enum
    luFrozen = "frozen"
    luStopped = "stopped"
    luUnknown = "unknown"
    luNew = "new"
    luNotVisible = "not_visible"
    luIdle = "idle"
    luWorking = "working"

  TreeState* = enum
    tsRuns
    tsFrozen  ## the lease's own cgroup says `frozen 1`
    tsStopped ## every process of the tree is in state `T`

  CpuUseKind* = enum
    cuOff    ## `lease-cpu` is off
    cuUnread ## a total could not be read, or it fell
    cuTooNew ## no older reading yet
    cuKnown

  CpuUse* = object
    ## The CPU time a lease used within a window that ends now.
    case kind*: CpuUseKind
    of cuKnown:
      cpuMillis*: uint64
      windowMillis*: int64
      whole*: bool ## of every reading in the window
    else: discard

  LeaseLook* = object
    ## One reading of one lease: everything the report and the minute reader
    ## take, from one walk of its tree.
    state*: TreeState
    usedBytes*: Option[uint64]
    ownBytes*: Option[uint64] ## `usedBytes` without page cache
    cpuMicros*: Option[uint64]
    whole*: bool ## as `CpuReading.whole`
    nestedAtMillis*: int64 ## as `LeaseUseSource.nestedAtMillis`

  LeaseCpuWindow* = object
    source*: LeaseUseSource
      ## What was read. Another process or cgroup starts a new window.
    readings*: CpuWindow

  LeaseUse* = object
    usedBytes*: Option[uint64] ## none when it could not be read
    cpu*: CpuUse
    word*: LeaseUseWord

  LeaseUseAnswer* = object
    atMillis*: int64 ## 0: nothing read yet
    uses*: seq[tuple[source: LeaseUseSource; use: LeaseUse]]

const
  LeaseUseKeptMillis* = 2_000'i64
  LeaseCpuCadenceMillis* = 60_000
  LeaseCpuReadings* = 11
    ## Ten minutes of them.
  WaitWindowMillis* = 60_000'i64
    ## How long a small tree must have used no CPU to be `not_visible`.
  IdleWindowMillis* = 5 * 60_000'i64
  SmallTreeBytes* = 128'u64 * 1024'u64 * 1024'u64
    ## As `waiting_client.MaxWaitingPeakBytes`: below it a command that uses
    ## no CPU may only wait for work done elsewhere.

proc sameTree*(a, b: LeaseUseSource): bool =
  ## Whether two readings are of the same thing. A nested lease in between
  ## doesn't change that.
  var other = b
  other.nestedNow = a.nestedNow
  other.nestedAtMillis = a.nestedAtMillis
  a == other

proc note*(window: var CpuWindow; reading: CpuReading) =
  ## A total that FELL starts the window again: counted processes have left the
  ## tree, and a later rise would hide what the others used.
  if window.len > 0 and reading.cpuMicros < window[^1].cpuMicros:
    window.setLen(0)
  if window.len >= LeaseCpuReadings:
    window.delete(0)
  window.add(reading)

proc used*(window: CpuWindow; now: CpuReading): CpuUse =
  ## The CPU time from the oldest reading to `now`. A fall since the last
  ## reading is not read as none used.
  if window.len == 0 or now.atMillis <= window[0].atMillis:
    return CpuUse(kind: cuTooNew)
  if now.cpuMicros < window[^1].cpuMicros:
    return CpuUse(kind: cuUnread)
  result = CpuUse(kind: cuKnown, windowMillis: now.atMillis -
    window[0].atMillis, whole: now.whole,
    cpuMillis: (now.cpuMicros - window[0].cpuMicros) div 1000'u64)
  for reading in window:
    if not reading.whole:
      result.whole = false

proc withoutNested(use: CpuUse; nestedAtMillis: int64;
                   window: CpuWindow): CpuUse =
  ## A nested lease that came and went between two readings did its work where
  ## none of them looked.
  result = use
  if use.kind == cuKnown and nestedAtMillis >= window[0].atMillis:
    result.whole = false

proc wordFor*(look: LeaseLook; cpu: CpuUse): LeaseUseWord =
  ## The first that holds, in this order.
  case look.state
  of tsFrozen: return luFrozen
  of tsStopped: return luStopped
  of tsRuns: discard
  if look.usedBytes.isNone or look.ownBytes.isNone:
    return luUnknown
  case cpu.kind
  of cuOff, cuUnread: luUnknown
  of cuTooNew: luNew
  of cuKnown:
    if cpu.cpuMillis * 100'u64 >= uint64(cpu.windowMillis): luWorking
    elif look.ownBytes.get() < SmallTreeBytes:
      if cpu.windowMillis >= WaitWindowMillis: luNotVisible else: luNew
    elif cpu.windowMillis < IdleWindowMillis: luNew
    elif cpu.whole: luIdle
    else: luUnknown

when defined(linux):
  import std/posix

  proc small(path: string): string =
    ## A procfs or cgroupfs file, or "" when it is gone or unreadable.
    try: readFile(path) except IOError, OSError: ""

  proc witnessHolds(source: LeaseUseSource): bool =
    ## The directory is still the one that was registered, and not a later one
    ## of the same name.
    var info: Stat
    source.witnessPath.len > 0 and
      stat(cstring(source.witnessPath), info) == 0 and
      uint64(info.st_ino) == source.witnessInode

  proc number(text: string): Option[uint64] =
    try: some(uint64(parseBiggestUInt(text.strip())))
    except ValueError: none(uint64)

  type StatLine = object
    state: char
    cpuTicks: uint64
    startStamp: uint64

  proc parseStat(text: string): Option[StatLine] =
    ## `/proc/<pid>/stat`: the state; utime, stime, cutime and cstime; and the
    ## start time, which `processStartStamp` reads too. The command's name may
    ## hold spaces and brackets, so the fields are counted from the LAST
    ## closing bracket.
    let at = text.rfind(')')
    if at < 0:
      return
    let fields = text[at + 1 .. ^1].splitWhitespace()
    if fields.len < 20 or fields[0].len != 1:
      return
    var line = StatLine(state: fields[0][0])
    for i in 11 .. 14:
      let ticks = number(fields[i])
      if ticks.isNone:
        return
      line.cpuTicks += ticks.get()
    line.startStamp = number(fields[19]).get(0'u64)
    some(line)

  proc field(text, name: string): Option[uint64] =
    ## `name 123` in a cgroup's flat-keyed file.
    for line in text.splitLines():
      if line.startsWith(name & " "):
        return number(line[name.len + 1 .. ^1])

  proc plus(figure: Option[uint64]; more: uint64): Option[uint64] =
    if figure.isSome: some(figure.get() + more) else: figure

  proc look*(source: LeaseUseSource; procRoot, cgroupFs: string): LeaseLook =
    ## One lease as it is now.
    let witnessed = source.witnessPath.len > 0
    let holds = witnessed and source.witnessHolds()
    var pids = initHashSet[uint64]()
    var ticks, resident, outside = 0'u64
    var allStopped = true
    var inside = true
    if source.childPid != 0'u64:
      for pid, status in linuxTree(procRoot, source.childPid):
        let line = parseStat(small(procRoot / $pid / "stat"))
        if line.isNone:
          continue
        if pid == source.childPid and source.childStartStamp != 0'u64 and
            line.get().startStamp != source.childStartStamp:
          break # The child has ended and its number names a stranger.
        if line.get().state in {'Z', 'X'}:
          # Its CPU time is not its parent's before it is reaped.
          ticks += line.get().cpuTicks
          continue
        pids.incl(pid)
        ticks += line.get().cpuTicks
        resident += residentBytes(status)
        # `t` is a tracer's stop, which a traced process shows at every
        # system call while it works.
        if line.get().state != 'T':
          allStopped = false
        if holds:
          let path = cgroupFs / cgroupPathOf(procRoot, pid).strip(chars = {'/'})
          if not path.isWithin(source.witnessPath):
            inside = false
            outside += residentBytes(status)
    # Without a witness, the cgroup its child is in: whoever froze that one
    # froze the child.
    let cgroup =
      if holds: source.witnessPath
      elif pids.len > 0: cgroupFs / cgroupPathOf(procRoot,
        source.childPid).strip(chars = {'/'})
      else: ""
    if cgroup.len > 0 and
        small(cgroup / "cgroup.events").field("frozen") == some(1'u64):
      result.state = tsFrozen
    elif pids.len > 0 and allStopped:
      # A process that left the tree is still in the cgroup, and may work.
      # Those in cgroups below it are not listed, so with any it isn't said.
      var others = false
      if holds:
        others = small(source.witnessPath / "cgroup.stat").field(
          "nr_descendants").get(0'u64) > 0'u64
        for pid in small(source.witnessPath / "cgroup.procs").splitWhitespace():
          let id = number(pid).get(0'u64)
          if id notin pids:
            let line = parseStat(small(procRoot / $id / "stat"))
            if line.isSome and line.get().state notin {'T', 'Z', 'X'}:
              others = true
      if not others:
        result.state = tsStopped
    if witnessed:
      if holds:
        # Work that moved to a scope of its own is charged there.
        result.usedBytes = number(small(source.witnessPath /
          "memory.current")).plus(outside)
        result.ownBytes = small(source.witnessPath / "memory.stat").field(
          "anon").plus(outside)
        result.cpuMicros = small(source.witnessPath / "cpu.stat").field(
          "usage_usec")
        result.whole = inside and pids.len > 0 and not source.nestedNow
        result.nestedAtMillis = source.nestedAtMillis
    elif pids.len > 0:
      result.usedBytes = some(resident)
      result.ownBytes = result.usedBytes
      result.cpuMicros = some(ticks * 1_000_000'u64 div
        uint64(max(1, sysconf(SC_CLK_TCK))))

  proc useOf*(look: LeaseLook; window: CpuWindow; cpuOn: bool;
              nowMillis: int64): LeaseUse =
    result.usedBytes = look.usedBytes
    result.cpu =
      if not cpuOn: CpuUse(kind: cuOff)
      elif look.cpuMicros.isNone: CpuUse(kind: cuUnread)
      else: window.used(CpuReading(atMillis: nowMillis,
        cpuMicros: look.cpuMicros.get(), whole: look.whole)).withoutNested(
        look.nestedAtMillis, window)
    result.word = wordFor(look, result.cpu)
