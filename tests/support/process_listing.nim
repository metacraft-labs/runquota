## Read-only process introspection for the nix build hook's integration
## tests: a process's live children, its argument vector and its
## environment, on Linux (`/proc`) and darwin (`libproc` and
## `KERN_PROCARGS2`, through the hook's own darwin module, so the tests read
## processes the way the hook does). Nothing here signals or opens a
## process; a process that is gone, or not this user's, reads as empty.
##
## ONLY PROCESSES THE TEST STARTED, and what came from them. A question
## starts at a process id the caller has from starting it, and goes down
## from there. The system names the children, on Linux in `/proc`
## (`own_processes`) and on darwin through `proc_listchildpids`, so no other
## program of the host is looked at.

import std/[os, posix, strutils]

when defined(linux):
  from own_processes import nil
elif defined(macosx):
  import runquota_cli_support/nix_hook
  import runquota_cli_support/nix_hook_darwin

  proc procListChildPids(parent: cint; buffer: pointer; bufferSize: cint): cint
    {.importc: "proc_listchildpids", header: "<libproc.h>".}
    ## Returns the NUMBER of child pids written (not bytes), or -1.

proc processLive*(pid: int): bool =
  ## Whether `pid` is a running process (not gone, not a zombie waiting
  ## for its parent to reap it).
  when defined(linux):
    try:
      let stat = readFile("/proc" / $pid / "stat")
      let fields = stat[stat.rfind(')') + 2 .. ^1].splitWhitespace()
      fields.len > 0 and fields[0] != "Z"
    except CatchableError:
      false
  elif defined(macosx):
    var identity: ProcessIdentity
    processIdentity(pid, identity)

proc childrenOf*(pid: int): seq[int] =
  ## The live (not zombie) children of `pid`, none when `pid` is gone. A
  ## system that does not name children is an error, never "no children".
  when defined(linux):
    let listed = own_processes.childrenOf(pid)
    if not listed.known and
        not own_processes.childrenOf(getCurrentProcessId()).known:
      raise newException(OSError, "this kernel does not list a process's " &
        "children (CONFIG_PROC_CHILDREN), which this test needs")
    for child in listed.pids:
      if processLive(child): result.add(child)
  elif defined(macosx):
    var pids = newSeq[cint](256)
    while true:
      let count = procListChildPids(cint(pid), addr pids[0],
        cint(pids.len * sizeof(cint)))
      if count < 0:
        raise newException(OSError, "proc_listchildpids failed for " & $pid &
          ": " & osErrorMsg(osLastError()))
      # A full buffer may have been too small.
      if int(count) >= pids.len:
        pids.setLen(pids.len * 4)
        continue
      for index in 0 ..< int(count):
        # A zombie has no task, so its identity cannot be read: it is skipped.
        if pids[index] > 0 and processLive(int(pids[index])):
          result.add(int(pids[index]))
      break

proc processArgv*(pid: int): seq[string] =
  when defined(linux):
    try:
      for arg in readFile("/proc" / $pid / "cmdline").split('\0'):
        if arg.len > 0: result.add(arg)
    except CatchableError:
      discard
  elif defined(macosx):
    try: result = parseProcArgs2(procArgs(pid, 4 * 1024 * 1024)).argv
    except CatchableError: discard

proc processEnviron*(pid: int): seq[string] =
  ## `NAME=value` entries of `pid`'s environment as it was exec'd.
  when defined(linux):
    try:
      for entry in readFile("/proc" / $pid / "environ").split('\0'):
        if entry.len > 0: result.add(entry)
    except CatchableError:
      discard
  elif defined(macosx):
    try: result = parseProcArgs2(procArgs(pid, 4 * 1024 * 1024)).env
    except CatchableError: discard

proc below*(pid: int): seq[int] =
  ## Every live process below `pid`, its children first.
  result = childrenOf(pid)
  var next = 0
  while next < result.len:
    for child in childrenOf(result[next]):
      if child notin result: result.add(child)
    inc next

type
  Holder = object
    ## One lease holder of the hook, which is two processes: the watcher the
    ## hook starts, and the process the watcher forks to hold the lease.
    watcher: int
    leaseHolder: int ## 0 until it has been seen.

  HolderWatch* = object
    ## The holders a test has seen its hooks start. They outlive their hook,
    ## and then nothing leads to them any more, so they are noted while the
    ## hook is their parent (`noteHolders`).
    holders: seq[Holder]

proc noteHolders*(watch: var HolderWatch; hook: int) =
  ## Notes the holders `hook`, a hook this test started, has now. A hook
  ## starts one only while it answers a request, so a test calls this after
  ## every answer. One that the hook started and ended again within a single
  ## answer is not seen.
  for child in childrenOf(hook):
    var known = false
    for holder in watch.holders:
      if holder.watcher == child: known = true
    # A remote build is a child of the hook too, and is not a holder.
    if not known and "--hold" in processArgv(child):
      watch.holders.add(Holder(watcher: child))
  for holder in watch.holders.mitems:
    if holder.leaseHolder == 0 and getpgid(Pid(holder.watcher)) ==
        Pid(holder.watcher):
      for child in childrenOf(holder.watcher): holder.leaseHolder = child

proc noteHoldersBelow*(watch: var HolderWatch; ancestor: int) =
  ## `noteHolders` for every hook below `ancestor`, a process this test
  ## started: a nix-daemon, whose workers start the hooks. The test does not
  ## ask those hooks itself, so it calls this again and again while they work,
  ## and a holder that comes and goes between two calls is not noted.
  for pid in below(ancestor):
    # A lease holder has its watcher's command line, and is not one.
    if "--hold" notin processArgv(pid): watch.noteHolders(pid)

proc runsInGroup(pid, group: int): bool =
  ## Whether `pid` still is the noted process of the watcher `group`. A
  ## watcher leads a process group of its own (`setsid`) and its lease holder
  ## stays in it, so the group tells a noted process from a later one that
  ## got its number, without reading anything of that other one.
  let now = getpgid(Pid(pid))
  if now == Pid(-1): return errno != ESRCH
  if now == Pid(group): return processLive(pid)
  # Not in the group: a watcher that has not yet become its leader, or a
  # number used again. Said to run: a wrong "gone" would hide a holder.
  pid == group

proc holdersLeft*(watch: HolderWatch): int =
  ## How many processes of the noted holders still run: two for each holder,
  ## the watcher and its lease holder.
  for holder in watch.holders:
    if runsInGroup(holder.watcher, holder.watcher): inc result
    if holder.leaseHolder > 0:
      if runsInGroup(holder.leaseHolder, holder.watcher): inc result
    elif kill(Pid(-holder.watcher), 0) == 0 or errno == EPERM:
      # Its lease holder was never seen, so the group is asked as a whole.
      inc result

proc noHoldersLeft*(watch: HolderWatch; waitMillis = 4000): bool =
  ## A holder gives its lease back and exits at most ~400 ms after its
  ## build's locks go free. False when no holder was ever noted: then this
  ## has seen nothing end.
  if watch.holders.len == 0: return false
  let deadline = waitMillis div 100
  for _ in 0 ..< max(1, deadline):
    if holdersLeft(watch) == 0: return true
    sleep(100)
  false
