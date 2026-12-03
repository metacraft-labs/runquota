import std/[os, sets, strutils]

import runquota_core
import runquota_host
import runquota_host_linux/types as linuxTypes

export linuxTypes

const libraryName* = "runquota_host_linux"

proc libraryInfo*(): linuxTypes.LibraryInfo =
  linuxTypes.LibraryInfo(name: libraryName)

when defined(linux):
  import std/posix

  # THE TREE WALK IS THE LAUNCHING CLIENT'S HOT PATH. It runs every
  # tree-sampling interval of every supervised command, so its cost is
  # counted against the measurement budget, and it is kept to what a sample
  # needs:
  #
  # * ONE READ OF `/proc/<pid>/stat` PER PROCESS, into a stack buffer, parsed
  #   in place: no file object, no size probe, no split into a sequence of
  #   strings.
  # * ONE READ OF ITS CHILDREN. `/proc/<pid>/task/<tid>/children` lists the
  #   children of ONE THREAD (proc(5)), so a multi-threaded process's
  #   children are spread over its threads' files. The stat line carries
  #   the thread count; a single-threaded process -- nearly every process
  #   in a build tree -- has its children read from its one thread's file
  #   directly, without listing `task/`. Only a multi-threaded one has its
  #   threads listed and each file read.
  # * The clock-tick and page sizes are read once, not once per process.
  #
  # So a single-threaded process costs two small reads (open, read, close,
  # twice), where it used to cost a buffered whole-file read of `stat`, a
  # directory listing of `task/` and a buffered read of each thread's
  # `children`.

  type
    LinuxProcessRow = object
      pid: uint64
      ppid: uint64
      threads: int64
      residentMemoryBytes: uint64
      cpuTimeMicros: uint64
      cumulativeCpuTimeMicros: uint64
        ## utime + stime + cutime + cstime: this process and every
        ## descendant it has reaped (proc(5), fields 14-17).
      blkioWaitMicros: uint64
        ## `delayacct_blkio_ticks` (proc(5), field 42): the time the
        ## process waited on block I/O. 0 unless task delay accounting is
        ## on (`taskDelayAccountingOn`).

  let
    clockTicksPerSecond = max(1'u64, uint64(sysconf(SC_CLK_TCK)))
    pageSizeBytes = max(1'u64, uint64(sysconf(SC_PAGESIZE)))

  proc parseMeminfoBytes(path, key: string): uint64 =
    for line in readFile(path).splitLines():
      let parts = line.splitWhitespace()
      if parts.len >= 2 and parts[0] == key & ":":
        return parseUInt(parts[1]) * 1024'u64

  proc ticksToMicros(ticks: uint64): uint64 =
    (ticks * 1_000_000'u64) div clockTicksPerSecond

  const procReadCapacity = 4096

  proc readSmallFile(path: string; buffer: var array[procReadCapacity, char];
                     length: var int): bool =
    ## Reads up to ``procReadCapacity`` bytes of ``path`` into ``buffer``.
    ## A procfs file of this size is produced in one ``read``; a second one
    ## is made only if the first filled the buffer partly and more remains.
    let fd = posix.open(cstring(path), O_RDONLY or O_CLOEXEC)
    if fd < 0:
      return false
    length = 0
    while length < procReadCapacity:
      let n = posix.read(fd, addr buffer[length], procReadCapacity - length)
      if n < 0:
        if errno == EINTR:
          continue
        discard posix.close(fd)
        return false
      if n == 0:
        break
      length += n
    discard posix.close(fd)
    true

  proc parseProcessStat(pid: uint64; content: openArray[char];
                        row: var LinuxProcessRow): bool =
    ## proc(5) `stat`: the command name is in parentheses and may itself
    ## hold spaces and parentheses, so the fields are counted from the LAST
    ## ')'. Field numbers below are proc(5)'s, 1-based.
    var closeParen = -1
    for i in countdown(content.len - 1, 0):
      if content[i] == ')':
        closeParen = i
        break
    if closeParen < 0:
      return false
    var field = 2    # the ')' ends field 2
    var i = closeParen + 1
    var values: array[42, int64]   # field N at index N - 1, up to field 42
    while i < content.len and field < 42:
      while i < content.len and content[i] in {' ', '\n'}:
        inc i
      if i >= content.len:
        break
      inc field
      var negative = false
      var number = 0'i64
      if content[i] == '-':
        negative = true
        inc i
      while i < content.len and content[i] in {'0' .. '9'}:
        # SATURATING: the fields between 24 and 42 include addresses
        # (`startcode`, `kstkesp`, ...) printed as unsigned 64-bit values,
        # which do not fit an int64. None of them is used; field 42 and the
        # ones before 24 always fit.
        let digit = int64(ord(content[i]) - ord('0'))
        if number > (high(int64) - digit) div 10:
          number = high(int64)
        else:
          number = number * 10 + digit
        inc i
      while i < content.len and content[i] notin {' ', '\n'}:
        inc i   # field 3, the state letter, is not a number
      values[field - 1] = if negative: -number else: number
    if field < 24:
      return false
    # Field 42 exists on every kernel since 2.6.18; a shorter line (an
    # injected test procfs) leaves it 0, which the caller reports as
    # unknown unless delay accounting is on.
    let rssPages = values[23]
    let utime = uint64(max(0'i64, values[13]))
    let stime = uint64(max(0'i64, values[14]))
    # cutime and cstime are signed in proc(5) (`%ld`); a negative value
    # never occurs for a reaped child's time, but is read as zero rather
    # than wrapping.
    let cutime = uint64(max(0'i64, values[15]))
    let cstime = uint64(max(0'i64, values[16]))
    row = LinuxProcessRow(
      pid: pid,
      ppid: uint64(max(0'i64, values[3])),
      threads: max(1'i64, values[19]),
      residentMemoryBytes:
        if rssPages > 0: uint64(rssPages) * pageSizeBytes else: 0'u64,
      cpuTimeMicros: ticksToMicros(utime + stime),
      cumulativeCpuTimeMicros: ticksToMicros(utime + stime + cutime + cstime),
      blkioWaitMicros:
        if field >= 42: ticksToMicros(uint64(max(0'i64, values[41])))
        else: 0'u64)
    true

  proc parseProcessStat(pid: uint64; content: string;
                        row: var LinuxProcessRow): bool =
    parseProcessStat(pid, content.toOpenArray(0, content.len - 1), row)

  proc readProcessRow(root: string; pid: uint64;
                      row: var LinuxProcessRow): bool =
    var buffer: array[procReadCapacity, char]
    var length = 0
    if not readSmallFile(root & "/" & $pid & "/stat", buffer, length):
      return false
    parseProcessStat(pid, buffer.toOpenArray(0, length - 1), row)

  proc readChildrenFile(path: string; children: var seq[uint64]) =
    ## Appends the pids `path` lists. A `children` file longer than the
    ## buffer (hundreds of direct children) is read whole the slow way, so a
    ## wide fan-out is never truncated.
    var buffer: array[procReadCapacity, char]
    var length = 0
    if not readSmallFile(path, buffer, length):
      return
    if length >= procReadCapacity:
      try:
        for child in readFile(path).splitWhitespace():
          try:
            children.add(parseUInt(child))
          except ValueError:
            discard
      except CatchableError:
        discard
      return
    var number = 0'u64
    var digits = false
    for i in 0 ..< length:
      let c = buffer[i]
      if c in {'0' .. '9'}:
        number = number * 10 + uint64(ord(c) - ord('0'))
        digits = true
      else:
        if digits:
          children.add(number)
        number = 0
        digits = false
    if digits:
      children.add(number)

  proc readChildProcessIds(root: string; row: LinuxProcessRow;
                           children: var seq[uint64]) =
    let taskRoot = root & "/" & $row.pid & "/task"
    if row.threads <= 1:
      readChildrenFile(taskRoot & "/" & $row.pid & "/children", children)
      return
    var readTaskChildren = false
    try:
      for kind, path in walkDir(taskRoot):
        if kind != pcDir:
          continue
        let name = splitPath(path).tail
        if name.len == 0 or not name.allCharsInSet(Digits):
          continue
        readTaskChildren = true
        readChildrenFile(path & "/children", children)
    except CatchableError:
      discard
    if not readTaskChildren:
      readChildrenFile(taskRoot & "/" & $row.pid & "/children", children)

  proc parseProcessIo*(content: openArray[char]; bytes: var uint64): bool =
    ## ``read_bytes`` + ``write_bytes`` of a ``/proc/<pid>/io`` (proc(5)):
    ## the bytes the process caused to be fetched from and sent to storage,
    ## its own and (for a thread-group leader) those of the threads and
    ## children it has reaped (the kernel adds a reaped child's counts to
    ## its parent's in ``wait_task_zombie``, as it does its CPU time). False
    ## when either line is missing.
    var sum = 0'u64
    var found = 0
    var i = 0
    while i < content.len:
      var lineEnd = i
      while lineEnd < content.len and content[lineEnd] != '\n':
        inc lineEnd
      var key = ""
      var j = i
      while j < lineEnd and content[j] != ':':
        key.add(content[j])
        inc j
      if key == "read_bytes" or key == "write_bytes":
        inc j
        while j < lineEnd and content[j] == ' ':
          inc j
        var value = 0'u64
        var digits = false
        while j < lineEnd and content[j] in {'0' .. '9'}:
          value = value * 10'u64 + uint64(ord(content[j]) - ord('0'))
          digits = true
          inc j
        if not digits:
          return false
        sum += value
        inc found
      i = lineEnd + 1
    if found != 2:
      return false
    bytes = sum
    true

  proc taskDelayAccountingOn(root: string): bool =
    ## Whether the kernel counts block-I/O delay per task
    ## (``kernel.task_delayacct``, off by default since Linux 5.14:
    ## https://docs.kernel.org/accounting/delay-accounting.html). Off,
    ## ``delayacct_blkio_ticks`` is always 0, and a zero nobody measured
    ## must not be reported as a wait of zero.
    var buffer: array[procReadCapacity, char]
    var length = 0
    readSmallFile(root & "/sys/kernel/task_delayacct", buffer, length) and
      length > 0 and buffer[0] == '1'

  type
    TreeTotals = object
      processes: int
      residentBytes: uint64
      cpuMicros: uint64
      cumulativeMicros: uint64
      ioBytes: uint64
      ioMissing: int
        ## Members whose ``io`` file could not be read (another user's
        ## setuid program): the bytes are then a lower bound.
      blkioMicros: uint64

  proc processTreeRows(root: string; rootProcessId: uint64;
                       withIo = false): TreeTotals =
    ## Walks the tree under ``rootProcessId`` breadth first and sums it.
    ## Nothing per process is kept beyond the queue of pids still to visit.
    var queue = @[rootProcessId]
    var seen = initHashSet[uint64]()
    var index = 0
    while index < queue.len:
      let pid = queue[index]
      inc index
      if pid in seen:
        continue
      seen.incl(pid)
      var row: LinuxProcessRow
      if not readProcessRow(root, pid, row):
        continue
      inc result.processes
      result.residentBytes += row.residentMemoryBytes
      result.cpuMicros += row.cpuTimeMicros
      result.cumulativeMicros += row.cumulativeCpuTimeMicros
      if withIo:
        # ONE MORE READ PER MEMBER, beside the stat read, and only for the
        # I/O series (`io-series`).
        result.blkioMicros += row.blkioWaitMicros
        var buffer: array[procReadCapacity, char]
        var length = 0
        var bytes = 0'u64
        if readSmallFile(root & "/" & $pid & "/io", buffer, length) and
            parseProcessIo(buffer.toOpenArray(0, length - 1), bytes):
          result.ioBytes += bytes
        else:
          inc result.ioMissing
      readChildProcessIds(root, row, queue)

  proc linuxDescendantPids*(rootProcessId: uint64): seq[uint64] =
    ## Every process under ``rootProcessId`` (not the root itself), found
    ## breadth first through each task's ``children`` file, zombies
    ## included. Always the real `/proc`: the answer names processes to
    ## signal, so no injected procfs root (`procRootFor`) may steer it.
    let root = "/proc"
    var queue = @[rootProcessId]
    var seen = initHashSet[uint64]()
    var index = 0
    while index < queue.len:
      let pid = queue[index]
      inc index
      if pid in seen:
        continue
      seen.incl(pid)
      var row: LinuxProcessRow
      if not readProcessRow(root, pid, row):
        continue
      if pid != rootProcessId:
        result.add pid
      readChildProcessIds(root, row, queue)

  # THE MEMORY-HEAVY GRANT'S ONE SAMPLE (reprobuild-pm
  # `spec/Build-Engine-And-Scheduler.md` § "Memory pressure feedback", the
  # 2026-11-28 amendment). It is taken once per admission decision that
  # concerns a memory-heavy request, on the daemon's admission path, so it
  # is one read of `meminfo` and, on a ZFS host, one of `arcstats`: no
  # process is started and nothing is kept between samples.

  proc meminfoField(line: string; key: string; value: var uint64): bool =
    ## `MemAvailable:   1234 kB` -> 1234 * 1024. proc_meminfo(5): every
    ## figure but the HugePages counts is in kibibytes, written `kB`.
    if not line.startsWith(key) or line.len <= key.len or
        line[key.len] != ':':
      return false
    let parts = line[key.len + 1 .. ^1].splitWhitespace()
    if parts.len == 0:
      return false
    try:
      value = parseBiggestUInt(parts[0]).uint64 * 1024'u64
      true
    except ValueError:
      false

  const arcEvictableFields = ["mru_evictable_data", "mru_evictable_metadata",
    "mfu_evictable_data", "mfu_evictable_metadata"]

  proc parseArcReclaimable*(text: string; reclaimable: var uint64;
                            problem: var string): bool =
    ## What the ZFS ARC can give back, from `arcstats`: the smaller of
    ## `size` minus `c_min` (it never shrinks below `c_min`) and its
    ## evictable buffers, `mru_evictable_data` + `mru_evictable_metadata` +
    ## `mfu_evictable_data` + `mfu_evictable_metadata`. Headers, dbufs,
    ## dnodes and dirty data are not evicted on demand, so crediting the
    ## whole `size` minus `c_min` overstated it (on one host 1.6 GiB against
    ## 80 MiB evictable). The file is a kstat table, `name type data` per
    ## line after two header lines (OpenZFS `module/os/linux/spl/spl-kstat.c`,
    ## `kstat_seq_show_named`); every figure is bytes.
    ##
    ## `size` and `c_min` must both be there, or the sample is refused. An
    ## evictable figure this OpenZFS does not print counts as 0: no credit
    ## is given for what cannot be read, and the sample still stands on
    ## `MemAvailable` and the figures that are there.
    var size, cMin, evictable: uint64
    var haveSize, haveMin = false
    for line in text.splitLines():
      let parts = line.splitWhitespace()
      if parts.len != 3:
        continue
      if parts[0] in arcEvictableFields:
        try:
          let value = parseBiggestUInt(parts[2]).uint64
          evictable =
            if evictable > high(uint64) - value: high(uint64)
            else: evictable + value
        except ValueError:
          problem = "arcstats " & parts[0] & " is not a number: " & parts[2]
          return false
        continue
      if parts[0] notin ["size", "c_min"]:
        continue
      var value: uint64
      try:
        value = parseBiggestUInt(parts[2]).uint64
      except ValueError:
        problem = "arcstats " & parts[0] & " is not a number: " & parts[2]
        return false
      if parts[0] == "size":
        size = value
        haveSize = true
      else:
        cMin = value
        haveMin = true
    if not (haveSize and haveMin):
      problem = "arcstats has no " & (if haveSize: "c_min" else: "size")
      return false
    let shrinkable = if size > cMin: size - cMin else: 0'u64
    reclaimable = min(shrinkable, evictable)
    true

  proc sampleLinuxAvailableMemory*(root: string): HostAvailableMemorySample =
    ## `MemTotal` and `MemAvailable` from `<root>/meminfo`
    ## (https://man7.org/linux/man-pages/man5/proc_meminfo.5.html), plus what
    ## the ZFS ARC can give back when `<root>/spl/kstat/zfs/arcstats` exists
    ## (`parseArcReclaimable`): the kernel leaves the ARC out of
    ## `MemAvailable` although the ARC shrinks under pressure. `root` is
    ## the caller's: `runquota_host.procRootFromEnvironment`, which is
    ## `/proc` unless the endpoint scope is explicitly private. There is
    ## deliberately no default and no environment read here, so no caller
    ## picks up `RUNQUOTA_PROC_ROOT` by accident.
    const source = "linux-proc-meminfo"
    var text = ""
    try:
      text = readFile(root / "meminfo")
    except CatchableError as error:
      return unavailableMemorySample(source, "cannot read " & root /
        "meminfo: " & error.msg)
    var total, available: uint64
    var haveTotal, haveAvailable = false
    for line in text.splitLines():
      if not haveTotal and meminfoField(line, "MemTotal", total):
        haveTotal = true
      elif not haveAvailable and meminfoField(line, "MemAvailable", available):
        haveAvailable = true
      if haveTotal and haveAvailable:
        break
    if not haveTotal or total == 0'u64:
      return unavailableMemorySample(source, root / "meminfo" &
        " has no MemTotal")
    if not haveAvailable:
      return unavailableMemorySample(source, root / "meminfo" &
        " has no MemAvailable (a kernel older than 3.14)")
    var arc = 0'u64
    let arcPath = root / "spl" / "kstat" / "zfs" / "arcstats"
    var arcText = ""
    var arcPresent = true
    try:
      arcText = readFile(arcPath)
    except IOError, OSError:
      # No ZFS module loaded: the ordinary case. Read as absent, not as a
      # failure, and without a separate existence probe.
      arcPresent = false
    if arcPresent:
      var problem = ""
      if not parseArcReclaimable(arcText, arc, problem):
        return unavailableMemorySample(source, arcPath & ": " & problem)
    HostAvailableMemorySample(
      ok: true,
      source: source,
      totalBytes: total,
      baseAvailableBytes: available,
      reclaimableCacheBytes: arc,
      availableBytes:
        if available > high(uint64) - arc: high(uint64) else: available + arc)

  proc sampleLinuxProcessTreeTelemetry*(root: string; rootProcessId: uint64;
                                        withIo = false):
      HostProcessTreeTelemetrySample =
    ## The tree under `rootProcessId`, walked in `<root>` (`/proc`, or what
    ## `runquota_host.procRootFromEnvironment` chose: the root is passed
    ## explicitly, as for the memory sample).
    if rootProcessId == 0'u64:
      return unavailableProcessTreeTelemetrySample(
        "linux-procfs",
        rootProcessId,
        "root process id is zero"
      )
    try:
      let totals = processTreeRows(root, rootProcessId, withIo)
      if totals.processes == 0:
        return HostProcessTreeTelemetrySample(
          rootProcessId: rootProcessId,
          rootAlive: false,
          processCount: 0'u32,
          residentMemoryBytes: 0'u64,
          cpuTimeMicros: 0'u64,
          source: "linux-procfs",
          diagnostic: diagnostic(
            diagUnavailable,
            "host process telemetry unavailable",
            "root process is not present in procfs"
          )
        )
      HostProcessTreeTelemetrySample(
        rootProcessId: rootProcessId,
        rootAlive: true,
        processCount: uint32(totals.processes),
        residentMemoryBytes: totals.residentBytes,
        cpuTimeMicros: totals.cpuMicros,
        cumulativeCpuTimeMicros: totals.cumulativeMicros,
        cumulativeCpuKnown: true,
        # The bytes are known when at least one member's `io` was read; one
        # that could not be is left out, so the figure is a lower bound
        # then, never a guess.
        ioBytes: totals.ioBytes,
        ioKnown: withIo and totals.ioMissing < totals.processes,
        ioWaitMicros: totals.blkioMicros,
        ioWaitKnown: withIo and taskDelayAccountingOn(root),
        source: "linux-procfs",
        diagnostic: okDiagnostic()
      )
    except CatchableError as error:
      unavailableProcessTreeTelemetrySample("linux-procfs", rootProcessId, error.msg)

  proc currentMemoryAvailable*(root: string): uint64 =
    try: parseMeminfoBytes(root / "meminfo", "MemAvailable")
    except CatchableError: 0'u64

  proc totalMemory*(root: string): uint64 =
    ## `MemTotal` of `<root>/meminfo`, 0 when it cannot be read. The root is
    ## explicit, as for the sampler.
    try: parseMeminfoBytes(root / "meminfo", "MemTotal")
    except CatchableError: 0'u64

else:
  proc sampleLinuxAvailableMemory*(root: string): HostAvailableMemorySample =
    unavailableMemorySample("linux-proc-meminfo",
      "backend is only active on Linux")

  proc sampleLinuxProcessTreeTelemetry*(root: string; rootProcessId: uint64;
                                        withIo = false):
      HostProcessTreeTelemetrySample =
    discard root
    unavailableProcessTreeTelemetrySample(
      "linux-procfs",
      rootProcessId,
      "backend is only active on Linux"
    )

  proc currentMemoryAvailable*(root: string): uint64 = 0'u64
  proc totalMemory*(root: string): uint64 = 0'u64

  proc linuxDescendantPids*(rootProcessId: uint64): seq[uint64] =
    discard rootProcessId
