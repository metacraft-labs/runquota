## A LAUNCH'S OWN LEAF, REACHED ONLY THROUGH THE DESCRIPTOR TAKEN WHEN IT WAS CREATED.
##
## A leaf of a launch's own (`cap-<launcher pid>-<sequence>`) holds that
## launch's tree alone (`CgroupTarget.freshLeaf`). Ending it, or asking whether
## it still holds a process, must reach THAT cgroup and nothing else, also
## long after it was created: by then the leaf may have been removed (its
## tree ended, a clean-up ran) and a new leaf of the same name created by
## another launch (a reused launcher pid, a sequence repeated). A path would
## reach the new one. So every operation here goes through the leaf's
## directory descriptor, opened when the launch created the leaf, and checks
## first that the descriptor still names the inode recorded then. A removed
## cgroup's files cannot be opened through its old descriptor (the kernel
## answers ENOENT or ENODEV), so a stale descriptor reaches nothing.
##
## Nothing here walks `/proc` or signals a computed list of processes:
## `cgroup.kill` is the kernel's own kill of exactly the leaf's members
## (Linux 5.14 and later, https://docs.kernel.org/admin-guide/cgroup-v2.html
## "cgroup.kill"). Reading `cgroup.procs` is for naming leftovers only.

when defined(linux):
  import std/[os, posix, strutils]

  proc openatC(dirfd: cint; path: cstring; flags: cint): cint {.
    importc: "openat", header: "<fcntl.h>", varargs.}

  type LeafPopulationRaw* = enum
    lprUnknown, lprEmpty, lprPopulated

  proc fstatatC(dirfd: cint; path: cstring; st: var Stat; flags: cint): cint {.
    importc: "fstatat", header: "<sys/stat.h>".}

  proc hasKillFile*(fd: cint): bool =
    ## Whether the leaf `fd` names has a `cgroup.kill` (Linux 5.14 and
    ## later). No allocation: also for a forked helper.
    var st: Stat
    fstatatC(fd, cstring("cgroup.kill"), st, 0) == 0

  proc leafGone*(fd: cint): bool =
    ## Whether the leaf `fd` names has been removed (its files cannot be
    ## reached through the descriptor any more). No allocation.
    var st: Stat
    fstatatC(fd, cstring("cgroup.events"), st, 0) != 0

  proc inodeOf*(fd: cint): uint64 =
    ## The inode `fd` names, or 0 when it cannot be read.
    if fd < 0:
      return 0
    var st: Stat
    if fstat(fd, st) != 0:
      return 0
    uint64(st.st_ino)

  proc namesLeaf*(fd: cint; inode: uint64): bool =
    ## Whether `fd` is open and still names the leaf of `inode` (both known).
    fd >= 0 and inode != 0'u64 and inodeOf(fd) == inode

  proc writeAt(fd: cint; name, text: string; problem: var string): bool =
    let f = openatC(fd, cstring(name), O_WRONLY or O_CLOEXEC)
    if f < 0:
      problem = "cannot open the leaf's " & name & ": " & $strerror(errno)
      return false
    var written = 0
    while written < text.len:
      let n = write(f, unsafeAddr text[written], text.len - written)
      if n < 0:
        if errno == EINTR:
          continue
        problem = "cannot write the leaf's " & name & ": " & $strerror(errno)
        discard close(f)
        return false
      written += n
    discard close(f)
    true

  proc readAt(fd: cint; name: string; text: var string;
              problem: var string): bool =
    let f = openatC(fd, cstring(name), O_RDONLY or O_CLOEXEC)
    if f < 0:
      problem = "cannot open the leaf's " & name & ": " & $strerror(errno)
      return false
    text = ""
    var buf: array[4096, char]
    while true:
      let n = read(f, addr buf[0], buf.len)
      if n < 0:
        if errno == EINTR:
          continue
        problem = "cannot read the leaf's " & name & ": " & $strerror(errno)
        discard close(f)
        return false
      if n == 0:
        break
      for i in 0 ..< n:
        text.add(buf[i])
    discard close(f)
    true

  # Declared ahead for `killOwnLeaf`, defined with the raw helpers below. A
  # forward declaration carries only the effects written on it: without
  # them, no caller of `killOwnLeaf` would be GC-safe.
  proc killFrozenProcsRaw*(fd: cint): bool {.gcsafe, raises: [].}

  proc killOwnLeaf*(fd: cint; inode: uint64; problem: var string): bool =
    ## SIGKILL every process in the leaf `fd` names, through its
    ## `cgroup.kill`, when `fd` still names `inode`. False with `problem`
    ## otherwise, and nothing is signalled.
    if not namesLeaf(fd, inode):
      problem = "the leaf's descriptor no longer names the leaf it was " &
        "taken for"
      return false
    if hasKillFile(fd):
      return writeAt(fd, "cgroup.kill", "1", problem)
    # No `cgroup.kill` on this kernel: the freeze fallback.
    if killFrozenProcsRaw(fd):
      problem = ""
      return true
    problem = "the leaf has no cgroup.kill and could not be frozen"
    false

  # FOR A FORKED HELPER (the leaf guard): system calls only, no allocation,
  # no exceptions, as between `fork` and exit in a process that may have
  # had threads.

  proc writeOneRaw(fd: cint; name: cstring; value: char): bool =
    let f = openatC(fd, name, O_WRONLY or O_CLOEXEC)
    if f < 0:
      return false
    var c = value
    var n = write(f, addr c, 1)
    while n < 0 and errno == EINTR:
      n = write(f, addr c, 1)
    discard close(f)
    n == 1

  proc eventValueRaw(fd: cint; key: static string): char =
    ## The first character after `key ` on its own line of the leaf's
    ## `cgroup.events`, or '?' when it cannot be read.
    let f = openatC(fd, cstring("cgroup.events"), O_RDONLY or O_CLOEXEC)
    if f < 0:
      return '?'
    var buf: array[512, char]
    var got = 0
    while got < buf.len:
      let n = read(f, addr buf[got], buf.len - got)
      if n < 0:
        if errno == EINTR:
          continue
        discard close(f)
        return '?'
      if n == 0:
        break
      got += n
    discard close(f)
    const pattern = key & " "
    var i = 0
    while i + pattern.len < got:
      if i == 0 or buf[i - 1] == '\n':
        var same = true
        for k in 0 ..< pattern.len:
          if buf[i + k] != pattern[k]:
            same = false
            break
        if same:
          return buf[i + pattern.len]
      inc i
    '?'

  proc pauseMillisRaw(millis: int) =
    var request = Timespec(tv_sec: posix.Time(millis div 1000),
      tv_nsec: (millis mod 1000) * 1_000_000)
    var remaining: Timespec
    discard nanosleep(request, remaining)

  proc killFrozenProcsRaw*(fd: cint): bool {.gcsafe, raises: [].} =
    ## THE FALLBACK where the kernel has no `cgroup.kill` (before 5.14):
    ## freeze the leaf, SIGKILL exactly the pids its OWN `cgroup.procs`
    ## lists while it is frozen (no member can fork or leave meanwhile),
    ## then thaw it. Never a pid from anywhere else, never a `/proc` walk.
    ## False when the leaf could not be frozen.
    if not writeOneRaw(fd, cstring("cgroup.freeze"), '1'):
      return false
    var frozen = false
    for _ in 0 ..< 200:
      if eventValueRaw(fd, "frozen") == '1':
        frozen = true
        break
      pauseMillisRaw(5)
    if frozen:
      let f = openatC(fd, cstring("cgroup.procs"), O_RDONLY or O_CLOEXEC)
      if f >= 0:
        var buf: array[4096, char]
        var pid = 0
        var digits = false
        while true:
          let n = read(f, addr buf[0], buf.len)
          if n < 0:
            if errno == EINTR:
              continue
            break
          if n == 0:
            break
          for i in 0 ..< n:
            let c = buf[i]
            if c in {'0'..'9'}:
              pid = pid * 10 + (ord(c) - ord('0'))
              digits = true
            else:
              if digits and pid > 1:
                discard kill(Pid(pid), SIGKILL)
              pid = 0
              digits = false
        if digits and pid > 1:
          discard kill(Pid(pid), SIGKILL)
        discard close(f)
    discard writeOneRaw(fd, cstring("cgroup.freeze"), '0')
    frozen

  proc killOwnLeafRaw*(fd: cint; inode: uint64): bool =
    ## `killOwnLeaf` without a problem text: `cgroup.kill`, or where the
    ## kernel has none, the freeze fallback (`killFrozenProcsRaw`).
    if not namesLeaf(fd, inode):
      return false
    if not hasKillFile(fd):
      return killFrozenProcsRaw(fd)
    let f = openatC(fd, cstring("cgroup.kill"), O_WRONLY or O_CLOEXEC)
    if f < 0:
      return false
    var one = '1'
    var n = write(f, addr one, 1)
    while n < 0 and errno == EINTR:
      n = write(f, addr one, 1)
    discard close(f)
    n == 1

  proc ownLeafPopulationRaw*(fd: cint; inode: uint64): LeafPopulationRaw =
    ## `ownLeafPopulation` from a fixed buffer.
    if not namesLeaf(fd, inode):
      return lprUnknown
    case eventValueRaw(fd, "populated")
    of '0': lprEmpty
    of '1': lprPopulated
    else: lprUnknown

  proc leafCanBeEnded*(root: string): bool =
    ## Whether this kernel lets a launcher end a leaf below `root`:
    ## `cgroup.kill`, or at least `cgroup.freeze`. Asked of the nearest
    ## cgroup at or above `root` that exists (placement may create `root`
    ## itself). FALSE ONLY WHEN THAT IS KNOWN: a cgroup v2 directory other
    ## than the hierarchy's root (which has neither file on any kernel) that
    ## has neither. Where nothing can be told -- no such directory exists --
    ## the answer is true, and placement fails, or not, its own way.
    var dir = root
    while dir.len > 1 and not dirExists(dir):
      dir = parentDir(dir)
    if not fileExists(dir / "cgroup.controllers") or
        not fileExists(dir / "cgroup.events"):
      return true # not cgroup v2, or the hierarchy's root: nothing known
    fileExists(dir / "cgroup.kill") or fileExists(dir / "cgroup.freeze")

  type LeafPopulation* = enum
    lpUnknown ## the leaf could not be read, or is not the recorded one
    lpEmpty   ## `cgroup.events` reads `populated 0`
    lpPopulated

  proc ownLeafPopulation*(fd: cint; inode: uint64): LeafPopulation =
    ## Whether the leaf `fd` names still holds a process, from its
    ## `cgroup.events` (`populated 0|1`, which counts the whole subtree).
    ## A descriptor that no longer names the recorded leaf, or a leaf removed
    ## meanwhile, is `lpUnknown`: a caller that needs the leaf empty never
    ## takes that for empty.
    if not namesLeaf(fd, inode):
      return lpUnknown
    var text, problem: string
    if not readAt(fd, "cgroup.events", text, problem):
      return lpUnknown
    for line in text.splitLines():
      let fields = line.splitWhitespace()
      if fields.len == 2 and fields[0] == "populated":
        return (if fields[1] == "0": lpEmpty
          elif fields[1] == "1": lpPopulated
          else: lpUnknown)
    lpUnknown

  proc ownLeafProcCountRaw*(fd: cint; inode: uint64): int =
    ## How many lines the leaf's `cgroup.procs` has, or -1; for the guard's
    ## line. No allocation.
    if not namesLeaf(fd, inode):
      return -1
    let f = openatC(fd, cstring("cgroup.procs"), O_RDONLY or O_CLOEXEC)
    if f < 0:
      return -1
    var buf: array[4096, char]
    while true:
      let n = read(f, addr buf[0], buf.len)
      if n < 0:
        if errno == EINTR:
          continue
        result = -1
        break
      if n == 0:
        break
      for i in 0 ..< n:
        if buf[i] == '\n':
          inc result
    discard close(f)

  proc ownLeafPids*(fd: cint; inode: uint64): seq[int] =
    ## The pids in the leaf's own `cgroup.procs`, for naming leftovers only;
    ## empty when it cannot be read. Never a list to signal.
    if not namesLeaf(fd, inode):
      return
    var text, problem: string
    if not readAt(fd, "cgroup.procs", text, problem):
      return
    for line in text.splitLines():
      let t = line.strip()
      if t.len > 0:
        try:
          result.add(parseInt(t))
        except ValueError:
          discard

  proc commandNameOf*(pid: int): string =
    ## `/proc/<pid>/comm`, or "?" when it cannot be read: a name for a line
    ## on stderr, nothing more.
    try:
      readFile("/proc/" & $pid & "/comm").strip()
    except IOError, OSError:
      "?"

  proc leftoverNames*(pids: openArray[int]; most = 5): string =
    ## `pid:command, ...` for up to `most` of `pids`, and ", ..." when there
    ## are more.
    var parts: seq[string]
    for i, pid in pids:
      if i >= most:
        parts.add("...")
        break
      parts.add($pid & ":" & commandNameOf(pid))
    parts.join(", ")
