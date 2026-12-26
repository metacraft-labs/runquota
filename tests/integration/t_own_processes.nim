## The tests' own process listing names the processes a test started and what
## came from them, and never another program of the host
## (`tests/support/own_processes`, `tests/support/process_listing`).
##
## A STRANGER IS PLANTED for it: a process with a lease holder's command line
## that is not below the process asked about. A listing that walked the host
## by command line would find it. A walk that compares parent ids would give
## the right answer and still look at everyone, which no answer shows, so the
## last case reads the test sources instead: none hands `/proc` itself to a
## directory listing. It sees the path only where it is written out in the
## call, and only under `tests`, `hub-tests` and `benchmarks`.
##
## No mocks: real processes, this binary among them (`--hold` makes it a
## watcher with a lease holder, as the hook's holder is), and the system's
## own list of children.

when defined(linux) or defined(macosx):
  import std/[os, osproc, posix, streams, strutils, unittest]

  import ../support/process_listing

  proc untilInputEnds() =
    var c: char
    while posix.read(0, addr c, 1) > 0: discard

  if paramCount() >= 1 and paramStr(1) == "--hold":
    # The shape of a holder: a watcher that leads a process group of its own
    # and then forks the lease holder. With "late" it forks only after the
    # first byte of its input, so a test can look before and after.
    discard setsid()
    if paramCount() >= 2 and paramStr(2) == "late":
      var c: char
      discard posix.read(0, addr c, 1)
    discard posix.fork()
    untilInputEnds()
    exitnow(0)

  const HoldLine = "read line; :"
    ## A shell that waits for its standard input to end.

  proc waitingShell(args: openArray[string] = []): Process =
    startProcess("/bin/sh", args = @["-c", HoldLine, "sh"] & @args)

  proc familyOf(arg: string): Process =
    ## A shell with one child of its own, which waits as `waitingShell` does.
    ## (A shell gives a background command `/dev/null` as its input, so the
    ## child gets the input over another descriptor.)
    startProcess("/bin/sh", args = ["-c", "exec 3<&0; /bin/sh -c '" &
      HoldLine & "' sh " & arg & " <&3 3<&- & exec 3<&-; wait"])

  proc childSeen(parent: int; arg: string): seq[int] =
    ## The children of `parent` once one of them has `arg` as an argument of
    ## its own: until it runs its program, a forked child still shows its
    ## parent's command line.
    for _ in 0 ..< 200:
      result = childrenOf(parent)
      for child in result:
        if arg in processArgv(child): return
      sleep(25)
    result = @[]

  proc endAll(processes: varargs[Process]) =
    for process in processes:
      if process.running: process.kill()
      discard process.waitForExit(5000)
      process.close()

  suite "a test's own processes":
    test "the children of a process, and no stranger":
      let family = familyOf("--hold")
      let stranger = waitingShell(["--hold"])
      let childless = waitingShell()
      let children = childSeen(family.processID, "--hold")
      let none = childrenOf(childless.processID)
      let own = childrenOf(getCurrentProcessId())
      family.inputStream.close()
      let strangerPid = stranger.processID
      endAll(stranger, childless, family)
      check children.len == 1
      check strangerPid notin children
      check none.len == 0
      # Asked about this process, the same listing does name the stranger.
      check strangerPid in own

    test "a holder is noted below its hook only":
      let hook = familyOf("--hold")
      let stranger = waitingShell(["--hold"])
      let otherHook = familyOf("--other")
      let ready = childSeen(hook.processID, "--hold").len == 1 and
        childSeen(otherHook.processID, "--other").len == 1
      var watch, other, unused: HolderWatch
      watch.noteHolders(hook.processID)
      other.noteHolders(otherHook.processID)
      let noted = holdersLeft(watch)
      let otherNoted = holdersLeft(other)
      hook.inputStream.close()
      otherHook.inputStream.close()
      endAll(stranger, hook, otherHook)
      check ready
      check noted == 1
      # A child that is not a holder is not taken for one.
      check otherNoted == 0
      # Nothing noted is not "none left".
      check not noHoldersLeft(unused, waitMillis = 100)

    test "a lease holder that outlives its watcher is still there":
      # Once with the lease holder seen while its watcher lived, once not.
      for late in [false, true]:
        checkpoint "late: " & $late
        let watcher = startProcess(getAppFilename(),
          args = (if late: @["--hold", "late"] else: @["--hold"]))
        let pid = watcher.processID
        var watch: HolderWatch
        var before = 0
        for _ in 0 ..< 200:
          watch.noteHolders(getCurrentProcessId())
          before = holdersLeft(watch)
          # A late one leads its group and has no lease holder yet: it counts
          # for itself, and its group for the lease holder nobody has seen.
          if before == 2 and (late or childrenOf(pid).len == 1): break
          sleep(25)
        if late:
          watcher.inputStream.write("x")
          watcher.inputStream.flush()
        var forked = false
        for _ in 0 ..< 200:
          forked = childrenOf(pid).len == 1
          if forked: break
          sleep(25)
        # The lease holder is seen now, whenever the watcher forked it.
        if not late: watch.noteHolders(getCurrentProcessId())
        # The watcher alone is killed, by the Process this test started.
        watcher.kill()
        discard watcher.waitForExit(5000)
        let after = holdersLeft(watch)
        watcher.inputStream.close()
        let gone = noHoldersLeft(watch)
        watcher.close()
        check before == 2
        check forked
        check after == 1
        check gone

    test "a process that is gone has no children":
      let ended = startProcess("/bin/sh", args = ["-c", ":"])
      let pid = ended.processID
      discard ended.waitForExit(5000)
      ended.close()
      check childrenOf(pid).len == 0

    test "no test lists every process of the host":
      const Listings = ["walkDir", "walkDirRec", "walkPattern", "walkDirs",
        "listFiles"]
      let root = currentSourcePath().parentDir.parentDir.parentDir
      var read = 0
      var found: seq[string]
      for dir in ["tests", "benchmarks", "hub-tests"]:
        for path in walkDirRec(root / dir):
          if not path.endsWith(".nim"): continue
          inc read
          let text = readFile(path).multiReplace((" ", ""), ("\n", ""))
          for listing in Listings:
            # `/proc` itself, not a folder below it.
            for ending in ["\")", "\",", "/\")", "/\",", "/*"]:
              if listing & "(\"/proc" & ending in text:
                found.add(path & ": " & listing)
      checkpoint found.join("\n")
      check found.len == 0
      # The sources were there to be read, this one among them.
      check read > 100

else:
  import ../support/reasoned_skip
  platformUnavailable("t_own_processes", "Linux and macOS",
    "the process listing it tests exists only there")
