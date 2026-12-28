## UNTOUCHED MEMORY of the YOUNG leases a daemon holds: each lease's
## reserved memory less what its process tree uses now, never less than zero.
##
## The host's available memory (the memory-fit rule's sample) still counts
## a held lease's unused reservation as free, so two memory-heavy grants
## decided a few minutes apart, before the first one's tree has grown, can
## both "fit" the same memory. The fit rule therefore judges a memory-heavy
## grant against the sample less this module's total.
##
## ONLY OF YOUNG LEASES (granted less than `UntouchedYoungMillis` ago). A
## reservation covers a command's peak, and most leases stay well below it
## for most of their life. Counted for every lease, the gaps of a full host's
## leases add up to more than the memory it has free, and no memory-heavy
## request is granted any more. A tree that is going to grow mostly has by
## then; what an older one takes later shows in the sample as it takes it.
##
## A LEASE WHOSE WORK RUNS IN A SERVICE UNIT (`systemd-run --wait`) COUNTS
## WHOLE while it is young. The unit is outside the tree, so what it uses is
## not seen here, and it has already left the sample: that part counts twice.
## Leaving such a lease out instead would let several builds started that way
## within minutes fit the same memory, the case this rule exists for.
##
## CURRENT USE comes from the lease's own tree, never from anything else:
##
## * in a RunQuota PLACEMENT LEAF (`<root>/group-<name>/shared`,
##   `<root>/group-<name>/cap-<pid>-<n>`, or the same below `reclaimed`; the
##   layout is the launcher's, `runquota_process`), the leaf's
##   `memory.current`. A `cap-` leaf holds one tree, capped or not. A
##   `shared` leaf can hold several (those inside their caller's own unit
##   whose memory cap mode is off, and those of older launchers), so the
##   leases placed in one shared leaf are judged together:
##   the sum of their reservations less the leaf's figure. In a leaf that
##   also holds an old lease, at most what the young ones have not used by
##   their own trees' `VmRSS` counts. WORK THAT LEFT THE LEAF is added: a
##   command that starts part of itself with `systemd-run --scope` keeps
##   those processes in its tree, and their memory is charged to the scope.
##   So the use is the leaf's figure plus the `VmRSS` of the tree's processes
##   outside it. Not the larger of the two: that would miss one half of a
##   job that works in both, and would count shared pages once per process
##   in a job that never left;
## * otherwise, the sum of `VmRSS` over the child and its descendants.
##   The cgroup the child is in is then its launcher's, which also holds
##   processes outside the lease (the agent session that started it), and
##   is never read.
##
## A process that left both the tree and the leaf (a daemon that detached)
## is like the unit's: its memory counts as unused while the lease is young.
## Everything else here errs towards a smaller untouched figure (shared pages
## counted per process, page cache charged to a leaf), and so towards
## granting.
##
## Reads happen only when the daemon asks, which it does only in an
## admission pass that reads the host memory sample: a pass that judges no
## memory-heavy grant reads nothing.
##
## Linux reads `<procRoot>/<pid>/{status,cgroup,task/*/children}`
## (proc_pid_status(5), proc(5) `children`, cgroups(7)) and
## `<cgroupFs><path>/memory.current` (Documentation/admin-guide/cgroup-v2.rst):
## https://man7.org/linux/man-pages/man5/proc_pid_status.5.html
## https://man7.org/linux/man-pages/man5/proc.5.html
## https://docs.kernel.org/admin-guide/cgroup-v2.html#memory-interface-files
## macOS sums the tree's resident sizes as the launcher's tree telemetry
## reads them (`proc_listchildpids`, `PROC_PIDTASKINFO`).

import std/[os, sets, strutils, tables]

when defined(macosx):
  import runquota_host_macos/process_telemetry

type
  HeldLeaseMemory* = object
    ## One held lease, as the daemon's ledger knows it.
    leaseId*: uint64
    reservedBytes*: uint64
    childPid*: uint64
      ## The process the lease reported running; 0 when none was reported
      ## (granted, not yet started), which has used nothing.
    old*: bool
      ## Granted `UntouchedYoungMillis` ago or longer: it has no untouched
      ## part of its own, and is needed only for the use of a shared leaf.

  UntouchedMemory* = object
    bytes*: uint64
      ## The total deducted from the sample.
    leases*: int
      ## How many leases have an untouched part (a shared leaf's leases
      ## all count when the leaf has one).

  TreeUse = object
    ok: bool
    bytes: uint64

const UntouchedYoungMillis* = 20 * 60_000'i64
  ## How long a lease's unused reservation counts as taken. The case the rule
  ## exists for: four builds of 12 GiB granted within 15 minutes on a host
  ## with 62 GiB, each judged against memory the others had yet to take.

const MaxTreeProcesses = 65_536
  ## A bound on one walk, so a malformed or enormous tree cannot stall an
  ## admission pass. A tree this large is counted as far as it was walked,
  ## which can only make its untouched part smaller.

proc saturatingAdd(a, b: uint64): uint64 =
  if a > high(uint64) - b: high(uint64) else: a + b

proc saturatingSub(a, b: uint64): uint64 =
  if a > b: a - b else: 0'u64

proc isPlacementLeaf*(cgroupPath: string): bool =
  ## Whether a cgroup v2 path names a RunQuota placement leaf: a `shared`
  ## or `cap-…` leaf directly below a `group-…` or `reclaimed` directory.
  ## Any other cgroup (a launcher's scope, a service, the root) is not one.
  let parts = cgroupPath.strip(chars = {'/'}).split('/')
  if parts.len < 2:
    return false
  let leaf = parts[^1]
  let parent = parts[^2]
  (leaf == "shared" or (leaf.startsWith("cap-") and leaf.len > 4)) and
    (parent == "reclaimed" or (parent.startsWith("group-") and parent.len > 6))

proc readSmallFile(path: string): string =
  ## A procfs or cgroupfs file, or "" when it cannot be read (the process
  ## or the cgroup is gone, which is not an error here).
  try: readFile(path) except IOError, OSError: ""

proc cgroupPathOf*(procRoot: string; pid: uint64): string =
  ## The cgroup v2 path of `pid` (`0::<path>` in `/proc/<pid>/cgroup`), or
  ## "" when it cannot be read or the process is in no v2 hierarchy.
  for line in readSmallFile(procRoot / $pid / "cgroup").splitLines():
    if line.startsWith("0::"):
      return line[3 .. ^1].strip()
  ""

proc parseKibField(text, field: string): TreeUse =
  ## `Field:   1234 kB` from a status-style file, in bytes.
  for line in text.splitLines():
    if line.startsWith(field & ":"):
      let rest = line[field.len + 1 .. ^1].strip()
      let number = rest.split(' ')[0]
      try:
        let kib = parseBiggestUInt(number)
        if kib > high(uint64) div 1024'u64:
          return TreeUse(ok: true, bytes: high(uint64))
        return TreeUse(ok: true, bytes: uint64(kib) * 1024'u64)
      except ValueError:
        return TreeUse()
  TreeUse()

proc parentPid(status: string): uint64 =
  for line in status.splitLines():
    if line.startsWith("PPid:"):
      try: return uint64(parseBiggestUInt(line[5 .. ^1].strip()))
      except ValueError: return 0'u64
  0'u64

proc childrenOf(procRoot: string; pid: uint64; found: var bool): seq[uint64] =
  ## The children of every thread of `pid`, from `task/<tid>/children`.
  ## `found` is false when no such file exists (a kernel built without
  ## CONFIG_PROC_CHILDREN), so the caller falls back to the PPid scan.
  found = false
  let taskDir = procRoot / $pid / "task"
  try:
    for kind, path in walkDir(taskDir):
      if kind notin {pcDir, pcLinkToDir}:
        continue
      let file = path / "children"
      if not fileExists(file):
        continue
      found = true
      for field in readSmallFile(file).splitWhitespace():
        try: result.add(uint64(parseBiggestUInt(field)))
        except ValueError: discard
  except OSError:
    discard

proc childrenByParent(procRoot: string): Table[uint64, seq[uint64]] =
  ## Every process's children from its `PPid`: the fallback for a kernel
  ## without `children` files. One scan of the procfs root.
  try:
    for kind, path in walkDir(procRoot):
      if kind notin {pcDir, pcLinkToDir}:
        continue
      let name = path.extractFilename
      if name.len == 0 or not name.allCharsInSet(Digits):
        continue
      let pid = try: uint64(parseBiggestUInt(name)) except ValueError: 0'u64
      if pid == 0'u64:
        continue
      let parent = parentPid(readSmallFile(path / "status"))
      if parent != 0'u64:
        result.mgetOrPut(parent, @[]).add(pid)
  except OSError:
    discard

iterator linuxTree*(procRoot: string; rootPid: uint64):
    tuple[pid: uint64; status: string] =
  ## `rootPid` and its descendants that can be read, each once, with its
  ## `status` file.
  var visited = initHashSet[uint64]()
  var queue = if rootPid == 0'u64: @[] else: @[rootPid]
  var byParent: Table[uint64, seq[uint64]]
  var scanned = false
  var head = 0
  while head < queue.len and visited.len < MaxTreeProcesses:
    let pid = queue[head]
    inc head
    if pid in visited:
      continue
    visited.incl(pid)
    let status = readSmallFile(procRoot / $pid / "status")
    if status.len == 0:
      continue
    yield (pid, status)
    var found = false
    let children = childrenOf(procRoot, pid, found)
    if found:
      queue.add(children)
    else:
      if not scanned:
        byParent = childrenByParent(procRoot)
        scanned = true
      queue.add(byParent.getOrDefault(pid, @[]))

proc residentBytes*(status: string): uint64 =
  ## `VmRSS` of a `status` file, 0 when it has none.
  parseKibField(status, "VmRSS").bytes

proc isWithin*(cgroupPath, dir: string): bool =
  ## Whether `cgroupPath` is `dir` or below it, where its memory is charged
  ## to `dir` as well.
  cgroupPath == dir or cgroupPath.startsWith(dir & "/")

proc linuxTreeRss*(procRoot: string; rootPid: uint64;
                   outside = ""): uint64 =
  ## The sum of `VmRSS` over `rootPid` and its descendants. 0 when the root
  ## cannot be read (it has exited): a lease whose process is gone has used
  ## nothing that is still resident.
  ##
  ## With `outside`, a cgroup's path, only of the processes that are not in
  ## that cgroup. One whose cgroup cannot be read has just exited, and is
  ## left out.
  for pid, status in linuxTree(procRoot, rootPid):
    let rss = residentBytes(status)
    if rss == 0'u64:
      continue
    let path = if outside.len > 0: cgroupPathOf(procRoot, pid) else: ""
    if outside.len == 0 or (path.len > 0 and not path.isWithin(outside)):
      result = saturatingAdd(result, rss)

proc readMemoryCurrent*(cgroupFs, cgroupPath: string): TreeUse =
  ## `memory.current` of a cgroup v2 directory, in bytes.
  let text = readSmallFile(cgroupFs / cgroupPath.strip(chars = {'/'}) /
    "memory.current").strip()
  if text.len == 0:
    return TreeUse()
  try: TreeUse(ok: true, bytes: uint64(parseBiggestUInt(text)))
  except ValueError: TreeUse()

proc treeUse(procRoot: string; pid: uint64): uint64 =
  ## A tree's own resident memory.
  when defined(linux):
    linuxTreeRss(procRoot, pid)
  elif defined(macosx):
    discard procRoot
    let sample = sampleMacosProcessTreeTelemetryNative(pid)
    if sample.rootAlive: sample.residentMemoryBytes else: 0'u64
  else:
    discard procRoot
    discard pid
    0'u64

proc givesBack*(lease: HeldLeaseMemory; procRoot: string): uint64 =
  ## How much the memory a grant is judged against grows when `lease` ends.
  ## A young lease's whole reservation: its used part returns to the sample
  ## and its unused part leaves the deduction. Of an old one only what it
  ## uses, because its unused part is not deducted.
  if not lease.old:
    return lease.reservedBytes
  when defined(linux) or defined(macosx):
    if lease.childPid == 0'u64: 0'u64
    else: min(lease.reservedBytes, treeUse(procRoot, lease.childPid))
  else:
    lease.reservedBytes

proc untouchedMemory*(held: openArray[HeldLeaseMemory];
                      procRoot, cgroupFs: string): UntouchedMemory =
  ## The untouched memory of the young leases in `held`: per lease, reserved
  ## less current use; per shared placement leaf, the leases' reservations
  ## together less the leaf's `memory.current` (read once per leaf) and
  ## what their trees use outside the leaf, and, with an old lease among
  ## them, at most what the young ones' own trees have not used. Reads
  ## nothing when no lease is young.
  var anyYoung = false
  for lease in held:
    if not lease.old and lease.reservedBytes > 0'u64:
      anyYoung = true
      break
  if not anyYoung:
    return
  var leafCurrent = initTable[string, TreeUse]()
  var leafReserved = initOrderedTable[string, uint64]()
  var leafYoung = initTable[string, seq[HeldLeaseMemory]]()
  var leafHasOld = initHashSet[string]()
  var leafPids = initTable[string, seq[uint64]]()
  for lease in held:
    if lease.reservedBytes == 0'u64:
      continue
    if lease.childPid == 0'u64:
      # Granted, no process reported yet: it has used nothing.
      if not lease.old:
        result.bytes = saturatingAdd(result.bytes, lease.reservedBytes)
        inc result.leases
      continue
    when defined(linux):
      let path = cgroupPathOf(procRoot, lease.childPid)
      if path.len > 0 and isPlacementLeaf(path):
        if path notin leafCurrent:
          leafCurrent[path] = readMemoryCurrent(cgroupFs, path)
        if leafCurrent[path].ok:
          leafReserved[path] = saturatingAdd(
            leafReserved.getOrDefault(path, 0'u64), lease.reservedBytes)
          leafPids.mgetOrPut(path, @[]).add(lease.childPid)
          if lease.old: leafHasOld.incl(path)
          else: leafYoung.mgetOrPut(path, @[]).add(lease)
          continue
    if lease.old:
      continue
    let untouched = saturatingSub(lease.reservedBytes,
      treeUse(procRoot, lease.childPid))
    if untouched > 0'u64:
      result.bytes = saturatingAdd(result.bytes, untouched)
      inc result.leases
  for path, reserved in leafReserved.pairs:
    let young = leafYoung.getOrDefault(path)
    if young.len == 0:
      continue
    var used = leafCurrent[path].bytes
    for pid in leafPids.getOrDefault(path):
      if used >= reserved:
        break
      used = saturatingAdd(used, linuxTreeRss(procRoot, pid, outside = path))
    var untouched = saturatingSub(reserved, used)
    if path in leafHasOld:
      # An old lease's unused part must not stand in for a young one's that
      # is already used up. Only here: the leaf's own figure is the better
      # one, because `VmRSS` counts a shared page once per process.
      var ownUnused = 0'u64
      for lease in young:
        ownUnused = saturatingAdd(ownUnused, saturatingSub(lease.reservedBytes,
          treeUse(procRoot, lease.childPid)))
      untouched = min(untouched, ownUnused)
    if untouched > 0'u64:
      result.bytes = saturatingAdd(result.bytes, untouched)
      result.leases += young.len
