## WHO THE CHILD OF A ``supervisor_lost`` LEASE IS, and whether it is still
## there.
##
## A pid alone does not name a process for longer than that process lives.
## Windows hands a freed pid to the next ``CreateProcess`` almost at once, and
## Linux and macOS wrap theirs on a busy host, so "is pid N alive?" asked hours
## after the lease was lost answers a question about SOME process, not about
## the child. Answered for the wrong process it strands the reservation for
## the daemon's whole lifetime -- the reaper keeps it because a stranger now
## wears the child's pid -- which is exactly the leak this module exists to
## close. The identity is therefore the PAIR (pid, start stamp):
##
## * Windows: the process creation time from ``GetProcessTimes``, in 100 ns
##   FILETIME units.
##   https://learn.microsoft.com/windows/win32/api/processthreadsapi/nf-processthreadsapi-getprocesstimes
## * Linux / macOS: ``shm_lease/anchor.processStartTime`` -- ``starttime``
##   from ``/proc/<pid>/stat`` (clock ticks since boot) and
##   ``kp_proc.p_starttime`` from ``sysctl(KERN_PROC_PID)`` respectively. The
##   same anchor the shared-memory reaper uses, so the two reapers agree on
##   what "the same process" means.
##
## WHY CAPTURING THE STAMP AT ``LeaseRunning`` IS RACE-FREE. The supervising
## client reports ``LeaseRunning`` for a child it launched and has not yet
## waited on: on Windows it still holds the handle ``CreateProcess`` returned,
## and a process object that is still referenced keeps its pid out of
## circulation; on POSIX an exited-but-unwaited child is a zombie, which holds
## its pid (and its ``/proc`` entry) until its parent reaps it. Either way the
## pid in the frame names the child, or its corpse, at the moment the daemon
## reads the stamp -- never a successor.
##
## THE DIRECTION OF EVERY UNCERTAINTY IS "ALIVE". A stamp that cannot be read
## (a protected process, a platform without the interface) is recorded as 0,
## which means UNKNOWN and is never taken to match or to differ; a process that
## exists but cannot be queried is alive. Releasing a reservation a live
## process still consumes hands the same CPU and memory to a second tenant,
## which is the one outcome worse than holding it.
##
## This is identity, not supervision: the daemon never waits on, signals, or
## enumerates the child's tree (`AGENTS.md`, "Boundaries"). It asks the kernel
## two questions about one pid, and only for a lease whose supervisor is gone.
##
## THE WITNESS (Linux). A child that exits can leave processes behind that
## still use the reservation (`sh -c 'server & exit 0'`). A launcher that gave
## the tree a cgroup of its own names it when it reports the child
## (`LeaseRunningMessage.witnessPath`), and the kernel then says in one read
## whether the cgroup still holds a process: `populated` in `cgroup.events`,
## which covers every descendant cgroup and counts no zombie.
## https://docs.kernel.org/admin-guide/cgroup-v2.html#core-interface-files
##
## The daemon never looks for a cgroup itself. The path and the child's pid
## are what the CLIENT SAYS, so `registerWitness` checks them: the child runs
## as the client's user, the directory belongs to that user and holds the
## child, it holds neither the client nor the daemon, and it is not shared.
## Otherwise the lease could wait for something that is not its own tree.
## That one bit is all that is read: no process is listed.
##
## A LIMIT: a process that LEAVES the cgroup (a scope of its own, a write to
## another `cgroup.procs`) is no longer waited for. The kernel does not say
## that one has left, so an emptied cgroup is not proof that the whole tree
## has ended. It is only a better answer than the child alone.

when defined(windows):
  import std/winlean
elif defined(linux) or defined(macosx):
  import std/posix
  when defined(linux):
    import std/[options, os, strutils]
  from shm_lease/anchor import processStartTime
elif defined(posix):
  import std/posix

type
  ChildVerdict* = enum
    ## Why a lost lease's child was judged gone or present. Reported rather
    ## than collapsed to a bool so a test -- or a later diagnostic -- can say
    ## WHICH check fired.
    cvNoChild ## pid 0: the lease never reported ``LeaseRunning``
    cvExited ## the pid no longer names a live process
    cvPidReused ## the pid is live, but its start stamp is not the child's
    cvAlive ## the child is still running, or existence is unsettled
    cvWitnessPopulated ## the child is gone; its tree's cgroup holds processes
    cvWitnessUnreadable ## the child is gone; whether its cgroup holds any
                          ## cannot be read

  LeaseWitness* = object
    ## The cgroup directory of one lease's tree; an empty `path` when there is
    ## none. THE INODE IS WHAT IT IS BOUND TO: it tells the directory from a
    ## later one of the same name, which a reused launcher pid can produce.
    ## cgroupfs gives no inode number twice in one boot.
    path*: string
    inode*: uint64

  OtherWitness* = object
    ## The witness of another live lease, as a new one is compared with it.
    path*: string
    sameOwner*: bool

  WitnessReading* = enum
    wrEmpty      ## no process is left in it, or the directory itself is gone
    wrPopulated
    wrUnreadable ## it is there, and what it holds cannot be told

proc childGone*(verdict: ChildVerdict): bool =
  ## True when the reservation can be released: nothing that the lease
  ## launched is still consuming it.
  verdict in {cvNoChild, cvExited, cvPidReused}

when defined(windows):
  const
    Synchronize = 0x0010_0000'i32
    ProcessQueryLimitedInformation = 0x1000'i32
    WaitObject0 = 0'i32
    StillActive = 259'i32
    # "No such process": what `OpenProcess` reports for a pid that names
    # nothing. winlean carries ERROR_ACCESS_DENIED but not this one.
    ErrorInvalidParameter = 87'i32

  proc creationStamp(handle: Handle): uint64 =
    ## The process creation FILETIME as one integer, or 0 when unreadable.
    var creation, exitTime, kernelTime, userTime: FILETIME
    if getProcessTimes(handle, creation, exitTime, kernelTime, userTime) == 0:
      return 0'u64
    (uint64(cast[uint32](creation.dwHighDateTime)) shl 32) or
      uint64(cast[uint32](creation.dwLowDateTime))

  proc openForIdentity(processId: uint64; synchronize: var bool): Handle =
    ## Opens ``processId`` with the smallest access that answers both
    ## questions. SYNCHRONIZE is preferred -- a zero-timeout wait is the
    ## exact "has it exited?" test, where an exit code of 259 is not -- but
    ## a process this account may query without being allowed to wait on is
    ## still answerable through ``GetExitCodeProcess``, so that is the
    ## fallback rather than giving up.
    ## PROCESS_QUERY_LIMITED_INFORMATION is the right-sized right: it is
    ## granted for processes this user may not fully open, so a child that
    ## dropped privileges is still identifiable.
    synchronize = true
    # Windows pids are DWORDs; the wire carries a u64 for every platform.
    # Wider values name nothing, and `DWORD(...)` would raise on them.
    if processId > uint64(high(uint32)):
      return Handle(0)
    let pid = cast[DWORD](uint32(processId))
    result = openProcess(Synchronize or ProcessQueryLimitedInformation,
      WINBOOL(0), pid)
    if result == Handle(0) and getLastError() != ErrorInvalidParameter:
      synchronize = false
      result = openProcess(ProcessQueryLimitedInformation, WINBOOL(0), pid)

proc processStartStamp*(processId: uint64): uint64 =
  ## The start stamp of the process ``processId`` names right now, or 0 when
  ## it cannot be read. Only ever compared with another stamp read on the same
  ## host and boot, so the unit is the platform's own.
  if processId == 0'u64:
    return 0'u64
  when defined(windows):
    var synchronize = false
    let handle = openForIdentity(processId, synchronize)
    if handle == Handle(0):
      return 0'u64
    defer: discard closeHandle(handle)
    creationStamp(handle)
  elif defined(linux) or defined(macosx):
    if processId > uint64(high(int32)):
      return 0'u64
    processStartTime(int(processId))
  else:
    0'u64

proc unstampedProcessProblem*(processId, recordedStartStamp,
                              currentStartStamp: uint64): string =
  ## Why the live process ``processId`` cannot be told from a later process
  ## given the same id, or "" when both start stamps are known.
  ## ``childVerdict`` judges a stamp of 0 by the pid alone; that is enough to
  ## keep charging a lease, never to hand a process a VM's identity.
  ## A recorded stamp is 0 when the record predates stamps, or when the
  ## process could not be read when it was recorded (a `/proc` the daemon's
  ## user may not read); the current one is 0 when the process cannot be
  ## read now, for the same reason.
  if recordedStartStamp == 0'u64:
    return "the record has no start stamp for the VM's process " &
      $processId & ", so it cannot be told from a later process of that id"
  if currentStartStamp == 0'u64:
    return "the start stamp of the VM's process " & $processId &
      " cannot be read, so it cannot be told from a later process of " &
      "that id"
  ""

proc childVerdict*(processId, recordedStartStamp: uint64): ChildVerdict =
  ## Is the child a lost lease recorded at ``LeaseRunning`` still running?
  ##
  ## ``recordedStartStamp`` is the stamp ``processStartStamp`` read when the
  ## lease reported the child; 0 means it could not be read then, and the
  ## verdict falls back to pid existence alone -- the weaker judgement, and
  ## stated as such rather than assumed.
  if processId == 0'u64:
    return cvNoChild
  when defined(windows):
    if processId > uint64(high(uint32)):
      return cvExited
    var synchronize = false
    let handle = openForIdentity(processId, synchronize)
    if handle == Handle(0):
      # Cannot open: either the pid names nothing, or it names a process
      # this account may not query at all. Only the first is evidence.
      if getLastError() == ErrorInvalidParameter:
        return cvExited
      return cvAlive
    defer: discard closeHandle(handle)
    # A process object outlives its process while anyone holds a handle to
    # it, so an open that succeeds is not yet proof of life.
    if synchronize:
      if waitForSingleObject(handle, 0'i32) == WaitObject0:
        return cvExited
    else:
      var code: int32 = 0
      if getExitCodeProcess(handle, code) != 0 and code != StillActive:
        return cvExited
    let current = creationStamp(handle)
    if recordedStartStamp != 0'u64 and current != 0'u64 and
        current != recordedStartStamp:
      return cvPidReused
    cvAlive
  elif defined(posix):
    if processId > uint64(high(int32)):
      # Not a pid this kernel could have handed out; `kill` would see it
      # truncated and answer about somebody else.
      return cvExited
    # Signal 0 performs the permission and existence checks without
    # delivering anything. EPERM proves existence just as well as success.
    if kill(Pid(processId), 0) != 0 and errno != EPERM:
      return cvExited
    let current = processStartStamp(processId)
    if recordedStartStamp != 0'u64 and current != 0'u64 and
        current != recordedStartStamp:
      return cvPidReused
    cvAlive
  else:
    cvAlive

const
  WitnessEntryKind* = 1'u16
    ## The kind of the lease-file entry that carries a witness: the inode
    ## (u64, host byte order), then the path. A daemon that finds none judges
    ## the lost lease by its child alone.
  CgroupMount = "/sys/fs/cgroup"

func isWitnessPath*(path: string): bool =
  ## Whether `path` names a directory below the cgroup mount, spelled the
  ## one way the kernel spells it (no empty, `.` or `..` component): two
  ## spellings of one directory would defeat every comparison below.
  const Prefix = CgroupMount & "/"
  if path.len <= Prefix.len or path[0 ..< Prefix.len] != Prefix:
    return false
  var start = Prefix.len
  for i in Prefix.len .. path.len:
    if i == path.len or path[i] == '/':
      if path[start ..< i] in ["", ".", ".."]:
        return false
      start = i + 1
    elif path[i] in {'\0', '\n'}:
      return false
  true

func holds(directory, cgroup: string): bool =
  ## Whether `cgroup` is `directory` or below it.
  cgroup.len >= directory.len and
    cgroup[0 ..< directory.len] == directory and
    (cgroup.len == directory.len or cgroup[directory.len] == '/')

func cgroupOf*(procCgroup: string): string =
  ## The cgroup v2 directory a `/proc/<pid>/cgroup` text names, below the
  ## mount, or "" when it names none
  ## (https://man7.org/linux/man-pages/man7/cgroups.7.html).
  var start = 0
  for i in 0 .. procCgroup.len:
    if i == procCgroup.len or procCgroup[i] == '\n':
      if i - start >= 4 and procCgroup[start ..< start + 4] == "0::/":
        return CgroupMount &
          (if i - start == 4: "" else: procCgroup[start + 3 ..< i])
      start = i + 1

func witnessRefusal*(path, child, client, daemon, directory: string;
                     others: openArray[OtherWitness]): string =
  ## Why `path` cannot be the witness of a lease whose child, client and
  ## daemon run in the given cgroups, or "". `directory` is what
  ## `directoryRefusal` said of it, and `others` are the witnesses of the
  ## other live leases.
  ##
  ## THE OTHER LEASES COME AFTER `directory`: only a client whose own cgroup
  ## it is learns that another lease has to do with it.
  ##
  ## ANOTHER USER'S WITNESS BLOCKS ONLY ONE THAT WOULD HOLD IT. One that is
  ## above this lease's cgroup makes that user's lease wait longer, not this
  ## one, so this lease keeps its own.
  if not path.isWitnessPath:
    return "it is not a directory below " & CgroupMount
  if not path.holds(child):
    return "the lease's child is not in it"
  if directory.len > 0:
    return directory
  for other in others:
    if path.holds(other.path) or
        (other.sameOwner and other.path.holds(path)):
      # Not which: it can be another user's.
      return "it is shared with another lease"
  if client.len == 0 or path.holds(client):
    return "the client that registered it is in it, or cannot be placed"
  if daemon.len == 0 or path.holds(daemon):
    return "the daemon is in it, or cannot be placed"
  ""

when defined(linux):
  const OverflowUidFile = "/proc/sys/kernel/overflowuid"

  func userRefusal*(client: uint64; child, overflow: Option[uint64];
                    hidden: bool): string =
    ## Why a lease of the user `client`, whose child runs as `child` (none when
    ## it cannot be read), has no witness, or "".
    ##
    ## `overflow` IS NOBODY IN PARTICULAR. In a user namespace every id without
    ## a mapping reads as that one, so there two users can look the same; and
    ## with none, when the kernel's setting cannot be read, nobody can say. Only
    ## `client` is compared with it: a child or an owner that reads as it
    ## belongs to `client` only when `client` does too.
    if child.isNone:
      return "the user of the lease's child cannot be read" &
        (if hidden: ": /proc is mounted with hidepid; add the daemon to the " &
          "group of its gid= option"
        else: "")
    if overflow.isNone:
      return "the overflow user id cannot be read, so users may look alike"
    if client == overflow.get:
      return "the client's user reads as the overflow user id, so users " &
        "cannot be told apart"
    if child.get != client:
      return "the lease's child runs as another user"
    ""

  func hidesOtherUsers*(mountinfo: string): bool =
    ## Whether the last `/proc` of a `/proc/<pid>/mountinfo` text is mounted
    ## with `hidepid`, which keeps other users' processes from a reader outside
    ## its `gid=` group
    ## (https://docs.kernel.org/filesystems/proc.html#mount-options).
    for line in mountinfo.splitLines():
      let fields = line.splitWhitespace()
      if fields.len < 5 or fields[4] != "/proc": continue
      result = false
      for option in fields[^1].split(','):
        if option.startsWith("hidepid="):
          result = option notin ["hidepid=0", "hidepid=off"]

  proc overflowUser*(file = OverflowUidFile): Option[uint64] =
    ## The id that stands for every user without a mapping, or none when it
    ## cannot be read: it is a setting, so no value is assumed
    ## (https://man7.org/linux/man-pages/man7/user_namespaces.7.html).
    try: some(uint64(parseBiggestUInt(readFile(file).strip())))
    except CatchableError: none(uint64)

  proc processesAreHidden(): bool =
    try: hidesOtherUsers(readFile("/proc/self/mountinfo"))
    except CatchableError: false

  proc readCgroupOf(process: string): string =
    try: cgroupOf(readFile("/proc/" & process & "/cgroup"))
    except CatchableError: ""

  proc realUserOf(process: uint64): Option[uint64] =
    ## The REAL user id: the first on the `Uid:` line
    ## (https://man7.org/linux/man-pages/man5/proc_pid_status.5.html). The
    ## effective one changes when a set-user-ID program starts.
    try:
      for line in readFile("/proc/" & $process & "/status").splitLines():
        if line.startsWith("Uid:"):
          return some(uint64(parseBiggestUInt(line.splitWhitespace()[1])))
    except CatchableError:
      discard
    none(uint64)

  proc eventsOf(directory: string): WitnessReading =
    ## What the directory's `cgroup.events` says, and nothing about whether
    ## it is the directory that was meant.
    try:
      for line in readFile(directory & "/cgroup.events").splitLines():
        if line == "populated 0": return wrEmpty
        if line == "populated 1": return wrPopulated
    except CatchableError:
      discard
    wrUnreadable

  proc directoryRefusal*(path: string; user: uint64;
                         inode: var uint64): string =
    ## Why the directory cannot be watched for a client of `user`, or "" with
    ## its inode. A cgroup belongs to whoever created it.
    var info: Stat
    if stat(cstring(path), info) != 0 or eventsOf(path) == wrUnreadable:
      return "it cannot be read"
    if uint64(info.st_uid) != user:
      return "it belongs to another user"
    inode = uint64(info.st_ino)
    ""

proc read*(witness: LeaseWitness): WitnessReading =
  ## Whether the lease's cgroup holds a process. A directory that is gone
  ## holds nothing, for the kernel removes only an empty one; the same name
  ## with another inode is another tree's.
  ##
  ## THE DIRECTORY IS LOOKED AT AFTER ITS FILE IS READ, once: an inode number
  ## is not given twice, so the same inode afterwards means that the text came
  ## from this very directory.
  ##
  ## One that is there may be unreadable to this process. A cgroup ABOVE it
  ## that holds no process then settles it as well, since `populated` covers
  ## every cgroup below.
  when defined(linux):
    if witness.path.len == 0:
      return wrEmpty
    result = eventsOf(witness.path)
    var info: Stat
    if stat(cstring(witness.path), info) == 0:
      if uint64(info.st_ino) != witness.inode:
        return wrEmpty
    elif errno in {ENOENT, ENOTDIR}:
      return wrEmpty
    if result == wrUnreadable:
      var above = witness.path.parentDir
      while above.len > 1 and above != CgroupMount:
        if eventsOf(above) == wrEmpty:
          return wrEmpty
        above = above.parentDir
  else:
    wrEmpty

proc registerWitness*(path: string; childPid, childStamp, clientPid,
                      clientUser: uint64; others: openArray[OtherWitness];
                      problem: var string): LeaseWitness =
  ## The witness a client names as it reports its child, or none, with
  ## `problem` saying why it was refused. A child that has already ended is
  ## neither: where it ran can no longer be checked, so the lease has no
  ## witness and its child alone is judged.
  ##
  ## `clientUser` comes from the connection's credentials. The child must run
  ## as that user, and the directory belong to it: a launcher that creates the
  ## cgroup owns it. A child that has already changed its user (`sudo`) costs
  ## the lease its witness, no more. So does a user that cannot be told from
  ## others (`userRefusal`).
  problem = ""
  when defined(linux):
    let child = readCgroupOf($childPid)
    let childUser = realUserOf(childPid)
    # AFTER the read, so that the text is this child's and not that of a
    # process that inherited its pid.
    if childVerdict(childPid, childStamp) != cvAlive:
      return
    problem = userRefusal(clientUser, childUser, overflowUser(),
      childUser.isNone and processesAreHidden())
    if problem.len > 0:
      return
    # A client that died as soon as it had reported the child is in no cgroup
    # at all. It is the very client a witness is for, so it is no refusal.
    let client =
      if childVerdict(clientPid, 0) == cvExited: CgroupMount
      else: readCgroupOf($clientPid)
    var inode = 0'u64
    let directory =
      if path.isWitnessPath: directoryRefusal(path, clientUser, inode)
      else: ""
    problem = witnessRefusal(path, child, client, readCgroupOf("self"),
      directory, others)
    if problem.len == 0:
      result = LeaseWitness(path: path, inode: inode)
  else:
    problem = "this platform has no cgroups"

func encodeWitness*(witness: LeaseWitness): string =
  result = newString(8)
  copyMem(addr result[0], unsafeAddr witness.inode, 8)
  result.add(witness.path)

func decodeWitness*(bytes: string; witness: var LeaseWitness): bool =
  ## The witness of a lease-file entry; false when the bytes hold none.
  if bytes.len <= 8 or not bytes[8 .. ^1].isWitnessPath:
    return false
  copyMem(addr witness.inode, unsafeAddr bytes[0], 8)
  witness.path = bytes[8 .. ^1]
  true

proc lostChildVerdict*(processId, recordedStartStamp: uint64;
                       witness: LeaseWitness): ChildVerdict =
  ## ``childVerdict``, and for a child that is gone, what the lease's witness
  ## says of the rest of its tree. A witness only ever holds a lease longer.
  result = childVerdict(processId, recordedStartStamp)
  if result in {cvExited, cvPidReused}:
    case witness.read
    of wrEmpty: discard
    of wrPopulated: result = cvWitnessPopulated
    of wrUnreadable: result = cvWitnessUnreadable
