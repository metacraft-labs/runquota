## The pieces of `runquota nix-build-hook` that do not need a nix-daemon:
## the worker's wire format, the settings it reads, the lease width, the
## derivation's output locks, `/proc/locks`, and finding the requester of a
## connection. The daemon end to end is
## `tests/integration/t_nix_daemon_builds_within_budget`.
##
## NO MOCKS. The lock and requester cases use real processes: a real
## `flock(1)` holding a real lock, and a real client process (this binary,
## re-executed) connected to a real listening socket that this process
## accepts, exactly the shape of a nix-daemon worker and its client.
##
## The privilege drop is tested through `CredentialOps`, the injectable
## layer of its four system calls and its status read: a real drop needs
## root, which a test must not take. THE ONE FAKE, JUSTIFIED: the fake ops
## record the order of the calls and fail on demand, which no unprivileged
## process can make the kernel do; `credentialProblem`, the check that
## runs on the real `/proc/self/status`, is also tested on this process's
## own real status.
##
## Mutations that fail a case here: reading `cores` from the wrong setting or
## treating `cores = 0` as one CPU, or not capping it at the host (`width`);
## dropping the `.lock` suffix or the `<drv>.<output>` form (`lock paths`);
## counting a blocked waiter's `->` line as a holder (`proc locks`); taking
## the session group from this process's environment instead of the
## client's (`requester`); keeping a setting other than the four, or
## allocating an over-long string instead of skipping it (`wire format`);
## passing a holder any variable of the hook's environment but the
## endpoint's (`holder environment`); changing the gid after the uid, not
## clearing the supplementary groups, carrying on after a failed step, or
## not checking the result (`privilege drop`).
##
## ON DARWIN the same cases run against darwin's sources: the lock is seen
## through the holder process's descriptor list (`FWASLOCKED` on an open
## descriptor of the lock file) instead of `/proc/locks`; the requester
## through the worker's descriptors and the kernel's socket list instead of
## `sock_diag`, and its environment from `KERN_PROCARGS2`; the credential
## check reads `KERN_PROC_PID` instead of `/proc/self/status`. Mutations
## that fail a case there: a lock probe that ignores `FWASLOCKED` or the
## inode (`proc locks`); an owner lookup that answers -1, or a client
## process found without matching its socket's pcb (`requester`); a holder
## that closes no descriptor because there is no `/proc/self/fd` (`holder
## descriptors`). `KERN_PROCARGS2` parsing and both platforms' credential
## checks are pure and run on every host. What the real darwin
## `setgroups`/`setgid`/`setuid` leave behind needs root and is not tested
## here (the injected ops only show that the target gid reaches setgroups).
##
## WITHOUT POSIX (Windows) the hook is not built: what is tested there is
## that the verb refuses, naming the platform, with a non-zero exit; the
## cases above are reported skipped.

when not defined(posix):
  import std/[strutils, unittest]

  import runquota_cli_support/nix_hook

  suite "platform":
    test "the verb refuses with a non-zero exit, naming the platform":
      check runNixBuildHook(@["1"], "test") != 0
      check runNixBuildHook(@[HoldFlag], "test") != 0
      when defined(windows):
        check "not supported on Windows" in unsupportedPlatformMessage()

  suite "the hook on POSIX":
    test "wire format, widths, locks, requester, privilege drop":
      skip()
else:
  import std/[os, osproc, posix, streams, strtabs, strutils, tables, tempfiles,
    times, unittest]

  import runquota_cli_support/nix_hook

  const
    ClientRole = "RUNQUOTA_TEST_NIX_HOOK_CLIENT"
    LockEx = cint(2)

  proc flockCall(fd: cint; operation: cint): cint {.
    importc: "flock", header: "<sys/file.h>".}

  proc runClient(path: string) =
    ## The re-executed client: connect, then wait to be killed.
    var address: Sockaddr_un
    address.sun_family = TSa_Family(AF_UNIX)
    for i, c in path: address.sun_path[i] = c
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    if connect(fd, cast[ptr SockAddr](addr address),
        SockLen(sizeof(address))) != 0:
      quit(3)
    sleep(60_000)
    quit(0)

  if getEnv(ClientRole).len > 0:
    runClient(getEnv(ClientRole))

  suite "the worker's wire format":
    test "settings are read and credentials are not kept":
      let wire = wireU64(1) & wireString("access-tokens") &
        wireString("github.com=secret") &
        wireU64(1) & wireString("cores") & wireString("3") &
        wireU64(1) & wireString("max-jobs") & wireString("12") &
        wireU64(1) & wireString("build-poll-interval") & wireString("2") &
        wireU64(1) & wireString("store") & wireString("local?root=/r") &
        wireU64(0) &
        wireString("try") & wireU64(1) & wireString("x86_64-linux") &
        wireString("/nix/store/abc-x.drv") & wireStrings(["kvm", "big"])
      let input = newStringStream(wire)
      let settings = readHookSettings(input)
      check settings.cores == 3
      check settings.maxJobs == 12
      check settings.pollIntervalSecs == 2
      check settings.store == "local?root=/r"
      # Nothing but the four is kept: the object has no other field, and its
      # rendering carries no part of the credential.
      check "secret" notin $settings
      var request: TryRequest
      check readTry(input, request)
      check request.amWilling
      check request.drvPath == "/nix/store/abc-x.drv"
      check not readTry(input, request)

    test "strings are padded to eight bytes":
      check wireString("abc").len == 8 + 8
      check wireString("abcdefgh").len == 8 + 8
      check wireString("").len == 8
      var value = ""
      check readWireString(newStringStream(wireString("abcdefghi")), value, 16)
      check value == "abcdefghi"

    test "an over-long string is skipped and the stream stays in step":
      let huge = repeat('x', 3 * 1024 * 1024 + 5)
      let wire = wireU64(1) & wireString(huge) & wireString("v") &
        wireU64(1) & wireString("access-tokens") & wireString(huge) &
        wireU64(1) & wireString("cores") & wireString(huge) &
        wireU64(1) & wireString("max-jobs") & wireString("3") &
        wireU64(0) &
        wireString("try") & wireU64(0) & wireString(huge) &
        wireString("/nix/store/" & huge & ".drv") &
        wireStrings([huge, "kvm"]) &
        wireString("try") & wireU64(1) & wireString("s") &
        wireString("/nix/store/z-y.drv") & wireStrings([])
      let input = newStringStream(wire)
      let settings = readHookSettings(input)
      check settings.cores == 0      # over its bound: the default
      check settings.maxJobs == 3    # and the next setting is still read
      var request: TryRequest
      check readTry(input, request)
      check request.drvPath == ""    # over its bound: declined, not allocated
      check not request.amWilling
      check readTry(input, request)
      check request.drvPath == "/nix/store/z-y.drv"
      check request.amWilling

    test "out-of-range numbers are clamped, not overflowed":
      let wire = wireU64(1) & wireString("cores") &
        wireString("999999999999999999") &
        wireU64(1) & wireString("max-jobs") & wireString("-4") &
        wireU64(1) & wireString("build-poll-interval") &
        wireString("99999999999999999999999") & wireU64(0)
      let settings = readHookSettings(newStringStream(wire))
      check settings.cores == 1 shl 20
      check settings.maxJobs == 0
      check settings.pollIntervalSecs == 5   # does not parse: the default

    test "a feature list that cannot be followed is an error, not a loop":
      let wire = wireString("try") & wireU64(1) & wireString("s") &
        wireString("/nix/store/a.drv") & wireU64(1'u64 shl 40)
      var request: TryRequest
      expect ValueError:
        discard readTry(newStringStream(wire), request)

    test "a truncated preamble is an error, not a hang":
      expect EOFError:
        discard readHookSettings(newStringStream(wireU64(1) & wireString("x")))

  suite "width":
    test "the lease is as wide as NIX_BUILD_CORES":
      check leaseCpusFor(2, 32) == 2
      check leaseCpusFor(0, 32) == 32   # cores = 0: every CPU
      check leaseCpusFor(0, 0) == 1
      check leaseCpusFor(64, 32) == 32  # never wider than the host

  suite "lock paths":
    const drvText = "Derive([(\"dev\",\"/nix/store/aaa-x-dev\",\"\",\"\")," &
      "(\"out\",\"/nix/store/bbb-x\",\"\",\"\")],[(\"/nix/store/c.drv\"," &
      "[\"out\"])],[],\"x86_64-linux\",\"/bin/sh\",[\"-c\",\"echo \\\"hi\\\"\"]," &
      "[(\"out\",\"/nix/store/bbb-x\")])"

    test "outputs are parsed from the ATerm":
      let outputs = parseDrvOutputs(drvText)
      check outputs.len == 2
      check outputs[0].name == "dev" and outputs[0].path == "/nix/store/aaa-x-dev"
      check outputs[1].name == "out" and outputs[1].path == "/nix/store/bbb-x"

    test "an output with no known path locks <drv>.<output>.lock":
      let outputs = parseDrvOutputs(
        "Derive([(\"out\",\"\",\"r:sha256\",\"\")],[],[],\"s\",\"b\",[],[])")
      check outputLockPaths("/nix/store/d-x.drv", outputs, "") ==
        @["/nix/store/d-x.drv.out.lock"]

    test "known outputs lock <real path>.lock":
      let outputs = parseDrvOutputs(drvText)
      check outputLockPaths("/nix/store/d-x.drv", outputs, "daemon") ==
        @["/nix/store/aaa-x-dev.lock", "/nix/store/bbb-x.lock"]
      check outputLockPaths("/nix/store/d-x.drv", outputs,
        "local?root=/chroot") ==
        @["/chroot/nix/store/aaa-x-dev.lock", "/chroot/nix/store/bbb-x.lock"]
      check outputLockPaths("/nix/store/d-x.drv", outputs,
        "local?real=/elsewhere%2Fstore") ==
        @["/elsewhere/store/aaa-x-dev.lock", "/elsewhere/store/bbb-x.lock"]

    test "the versioned form and garbage":
      check parseDrvOutputs("DrvWithVersion(\"xp-dyn-drv\",[(\"out\"," &
        "\"/nix/store/e-y\",\"\",\"\")],[],[],\"s\",\"b\",[],[])")[0].path ==
        "/nix/store/e-y"
      expect ValueError:
        discard parseDrvOutputs("not a derivation")

  suite "proc locks":
    test "a blocked waiter is not a holder":
      let locks = parseProcLocks(
        "1: FLOCK  ADVISORY  WRITE 4242 00:2c:859165123 0 EOF\n" &
        "1: -> FLOCK  ADVISORY  WRITE 4343 00:2c:859165123 0 EOF\n" &
        "2: POSIX  ADVISORY  READ 77 fd:01:12 128 128\n")
      check locks.len == 2
      check locks[0].pid == 4242 and locks[0].inode == 859165123'u64
      check locks[0].major == 0 and locks[0].minor == 0x2c
      check locks[1].major == 0xfd and locks[1].minor == 1

    when not defined(macosx):
      # THE ONE FAKE HERE, JUSTIFIED: a `/proc/locks` reader that returns a
      # given text, because the lines a real host writes (an NVMe or a
      # tmpfs device number, a read that missed a held lock) cannot be had
      # on demand; the real file is read in the cases below.
      proc fakeLocks(texts: seq[string]; reads: ref int;
                     visited: ref int = nil; failing = false): LockLines =
        # Passes every line, which a reader may: the probe filters too.
        result = proc (needle: string;
                       visit: proc (line: string): bool): bool =
          let text = texts[min(reads[], texts.len - 1)]
          inc reads[]
          if failing: return false
          for line in text.splitLines():
            if visited != nil: inc visited[]
            if visit(line): return true
          true

      const
        nvme = LockTarget(major: 0x103, minor: 0x02, inode: 1234)
        tmpfs = LockTarget(major: 0x00, minor: 0x100, inode: 2)
        dm = LockTarget(major: 0xfd, minor: 0x01, inode: 12)

      test "kernel-format lines: device numbers wider than two digits":
        # `%02x` is a minimum width (fs/locks.c, lock_get_status).
        check procLocksLineHolds(
          "1: FLOCK  ADVISORY  WRITE 4242 103:02:1234 0 EOF", 4242, nvme)
        check procLocksLineHolds(
          "2: FLOCK  ADVISORY  WRITE 4242 00:100:2 0 EOF", 4242, tmpfs)
        check procLocksLineHolds(
          "3: POSIX  ADVISORY  WRITE 4242 fd:01:12 0 EOF", 4242, dm)
        # A blocked waiter of the same pid holds nothing.
        check not procLocksLineHolds(
          "4: -> FLOCK  ADVISORY  WRITE 4242 103:02:1234 0 EOF", 4242, nvme)
        # Another pid, even one ending in the same digits.
        check not procLocksLineHolds(
          "5: FLOCK  ADVISORY  WRITE 14242 103:02:1234 0 EOF", 4242, nvme)
        # Another file on the same device, and the same inode number on
        # another device.
        check not procLocksLineHolds(
          "6: FLOCK  ADVISORY  WRITE 4242 103:02:1235 0 EOF", 4242, nvme)
        check not procLocksLineHolds(
          "7: FLOCK  ADVISORY  WRITE 4242 103:03:1234 0 EOF", 4242, nvme)
        # Only the major differs.
        check not procLocksLineHolds(
          "8: FLOCK  ADVISORY  WRITE 4242 104:02:1234 0 EOF", 4242, nvme)
        check not procLocksLineHolds("garbage", 4242, nvme)

      test "a read of /proc/locks that skips the lock is not its release":
        # The kernel reads /proc/locks a page at a time and walks the lock
        # list again for every page, so a lock held throughout can be
        # missing from a read while other locks come and go (measured on
        # home-pc: 3225 of 60000 reads missed a held flock beside a process
        # dropping and retaking 3200 locks).
        let other = "9: POSIX  ADVISORY  WRITE 77 fd:01:99 0 EOF"
        let held = "1: FLOCK  ADVISORY  WRITE 4242 103:02:1234 0 EOF"
        let reads = new(int)
        check procLocksProbe(fakeLocks(@[other, other & "\n" & held], reads),
          [nvme], 4242) == 1
        check reads[] == 2
        # A lock that is really gone is gone in every read: free after
        # `ProcLocksScans` reads, and no more.
        reads[] = 0
        check procLocksProbe(fakeLocks(@[other], reads), [nvme], 4242) == 0
        check reads[] == ProcLocksScans

      test "a probe that cannot read /proc/locks is neither held nor free":
        let reads = new(int)
        check procLocksProbe(fakeLocks(@[""], reads, failing = true), [nvme],
          4242) == -1
        check reads[] == ProcLocksScans
        # One readable miss among failures is a miss.
        reads[] = 0
        let mixed: LockLines = proc (needle: string;
                                     visit: proc (line: string): bool): bool =
          inc reads[]
          reads[] == ProcLocksScans
        check procLocksProbe(mixed, [nvme], 4242) == 0

      test "a probe stops reading at its lock, and reads nothing for none":
        var text = "1: FLOCK  ADVISORY  WRITE 4242 103:02:1234 0 EOF"
        for i in 2 .. 1000:
          text.add("\n" & $i & ": POSIX  ADVISORY  WRITE 77 fd:01:" & $i &
            " 0 EOF")
        let reads = new(int)
        let visited = new(int)
        check procLocksProbe(fakeLocks(@[text], reads, visited), [nvme],
          4242) == 1
        check visited[] == 1
        # Every lock file already unlinked: free, without a read.
        reads[] = 0
        check procLocksProbe(fakeLocks(@[text], reads), [], 4242) == 0
        check reads[] == 0
        check lockTargetsOf([getTempDir() / "rq-no-such.lock"]).len == 0

      test "the chunked reader hands over exactly the needle's whole lines":
        # A synthetic file of several pages, read in chunks far smaller
        # than a line so that every line straddles a boundary somewhere:
        # what the reader hands over is what a whole read, filtered, holds.
        let dir = createTempDir("rqnixck", "")
        defer: removeDir(dir)
        var text = ""
        for i in 1 .. 3000:
          let pid = if i mod 7 == 0: 4242 else: 77
          text.add($i & ": POSIX  ADVISORY  WRITE " & $pid & " fd:01:" & $i &
            " 0 EOF\n")
        let path = dir / "locks"
        writeFile(path, text)
        var expected: seq[string] = @[]
        for line in readFile(path).splitLines():
          if " 4242 " in line: expected.add(line)
        for chunkBytes in [7, 100, 4096, 1 shl 20]:
          var got: seq[string] = @[]
          check procLocksFile(path, chunkBytes)(" 4242 ",
            proc (line: string): bool =
              got.add(line)
              false)
          check got == expected
        # Stopping at the first hit is observable: one line handed over.
        var visited = 0
        check procLocksFile(path, 100)(" 4242 ", proc (line: string): bool =
          inc visited
          true)
        check visited == 1
        # A file that cannot be opened is unreadable, not empty.
        check not procLocksFile(dir / "missing")(" 4242 ",
          proc (line: string): bool = false)
        # And the real /proc/locks: every line handed over is a whole lock
        # line.
        var real = 0
        check procLocksFile()("ADVISORY", proc (line: string): bool =
          inc real
          check parseProcLocks(line).len == 1 or "->" in line
          false)
        check real > 0

      test "a worker's start time, and when a read of it means gone":
        # Field 22 as awk reads it (the test binary's name has no space).
        let me = getCurrentProcessId()
        let awk = execCmdEx("awk '{print $22}' /proc/" & $me & "/stat")
        check awk.exitCode == 0
        check procStartTime(me) == awk.output.strip()
        # A process started later has a later start time.
        var child = startProcess("/bin/sh", args = ["-c", "sleep 5"])
        defer:
          child.kill()
          discard child.waitForExit()
          child.close()
        sleep(20)
        check parseBiggestUInt(procStartTime(child.processID)) >=
          parseBiggestUInt(procStartTime(me))
        # The pinned comparison: another start time is a reused pid.
        check startTimeVerdict("100", "100", OSErrorCode(0)) == 0
        check startTimeVerdict("100", "200", OSErrorCode(0)) == 1
        check startTimeVerdict("100", "", OSErrorCode(ENOENT)) == 1
        check startTimeVerdict("100", "", OSErrorCode(ESRCH)) == 1
        # hidepid=1 answers EACCES: not proof of an exit.
        check startTimeVerdict("100", "", OSErrorCode(EACCES)) == -1
        check startTimeVerdict("", "", OSErrorCode(EACCES)) == -1
        var error: OSErrorCode
        check procStartTimeOf(high(int32), error) == ""
        check error == OSErrorCode(ENOENT)

      test "a worker's exit seen through a pidfd, and through the pin":
        let child = fork()
        if child == 0:
          discard posix.sleep(30)
          exitnow(0)
        require child > 0
        let watch = watchWorker(int(child))
        let pinned = WorkerWatch(pid: int(child), pidfd: -1,
          started: procStartTime(int(child)))
        check watch.workerGone() == 0
        check pinned.workerGone() == 0
        discard kill(child, SIGKILL)
        var status: cint
        discard waitpid(child, status, 0)
        check watch.workerGone() == 1      # a pidfd on Linux >= 5.3
        check pinned.workerGone() == 1     # ENOENT once it is reaped
        if watch.pidfd >= 0: discard posix.close(watch.pidfd)

      test "the device a lock line names comes from the file's mount":
        # A fabricated mountinfo whose devices differ from what stat says
        # (a btrfs subvolume reports an anonymous device of its own; the
        # lock line names the superblock's).
        let table = "36 25 0:999 / / rw - btrfs /dev/x rw\n" &
          "42 36 0:57 /home /home rw - btrfs /dev/x rw\n" &
          "50 36 0:70 / /tmp/with\\040space rw - tmpfs tmpfs rw\n" &
          "51 36 0:71 / /homework rw - tmpfs tmpfs rw\n"
        var major, minor: uint64
        check mountinfoDevice(table, 42, "", major, minor)
        check major == 0 and minor == 57
        check mountinfoDevice(table, -1, "/home/u/x.lock", major, minor)
        check minor == 57
        check mountinfoDevice(table, -1, "/tmp/with space/x.lock", major,
          minor)
        check minor == 70
        # A prefix only at a path boundary: /homework is not under /home.
        check mountinfoDevice(table, -1, "/homework/x.lock", major, minor)
        check minor == 71
        check mountinfoDevice(table, -1, "/var/x.lock", major, minor)
        check minor == 999
        check not mountinfoDevice(table, 7, "", major, minor)
        # A real file resolved against that table: the table's device, not
        # stat's (the file is not on mount 42..51, so the longest prefix,
        # "/", decides).
        let dir = createTempDir("rqnixmi", "")
        defer: removeDir(dir)
        writeFile(dir / "x.lock", "")
        var info: Stat
        require stat((dir / "x.lock").cstring, info) == 0
        let files = resolveLockFiles([dir / "x.lock"], mountinfo = table)
        check files.len == 1 and files[0].deviceKnown
        check files[0].major == 0 and files[0].minor == 999
        let targets = lockTargetsOf(files)
        check targets.len == 1 and targets[0].minor == 999
        check targets[0].inode == uint64(info.st_ino)
        # The real table agrees with /proc/locks for a real flock (the case
        # below holds one); here, that it resolves at all.
        check resolveLockFiles([dir / "x.lock"])[0].deviceKnown

      test "the release decision, scripted":
        proc drive(probes: seq[int]; stepMillis = 100'i64):
            tuple[at: int, step: ReleaseStep, warned: int] =
          var state = initReleaseState()
          var now = 0'i64
          for i, probe in probes:
            now += stepMillis
            let step = state.releaseStep(probe, now)
            if step == rsWarnUnknown: inc result.warned
            if step in {rsReleaseFree, rsReleaseUnknown}:
              return (i + 1, step, result.warned)
          (0, rsHold, result.warned)
        # A held probe between frees starts the count again.
        check drive(@[0, 0, 1, 0, 0, 0]) == (6, rsReleaseFree, 0)
        # So does an unknown one, and it is not counted.
        check drive(@[0, -1, 0, 0, 0]) == (5, rsReleaseFree, 1)
        check drive(@[0, 0, -1, 0, 0]).at == 0
        # Unknown probes: one warning, then the lease goes back after 30 s
        # of them in a row, counted from the first (100 ms apart: the 301st).
        var unknowns = newSeq[int](400)
        for i in 0 ..< unknowns.len: unknowns[i] = -1
        check drive(unknowns) == (301, rsReleaseUnknown, 1)
        # A readable probe ends an unknown run: the 30 s start again.
        var broken = newSeq[int](200)
        for i in 0 ..< broken.len: broken[i] = -1
        broken.add(1)
        for i in 0 ..< 250: broken.add(-1)
        check drive(broken).at == 0

      test "the release loop, scripted: its account and its warnings":
        var script = @[1, 0, 0, 0]
        var clock = 0'i64
        var warnings: seq[string] = @[]
        let how = probeUntilFree(
          probe = proc (): int =
            result = script[0]
            script.delete(0),
          workerGone = proc (): int = 0,
          warn = proc (message: string) = warnings.add(message),
          clock = proc (): int64 = clock,
          pause = proc (millis: int) = clock += int64(millis))
        check how == "free 3 200"
        check warnings.len == 0
        clock = 0
        # Unknown for 400 probes (40 s), then free: a holder that never
        # gives up on unknown probes ends with "free", not by hanging here.
        var calls = 0
        let unknown = probeUntilFree(
          probe = proc (): int =
            inc calls
            if calls <= 400: -1 else: 0,
          workerGone = proc (): int = 0,
          warn = proc (message: string) = warnings.add(message),
          clock = proc (): int64 = clock,
          pause = proc (millis: int) = clock += int64(millis))
        check unknown == "unknown 30000"
        check warnings.len == 2
        check "cannot see this build's locks" in warnings[0]
        check "given back" in warnings[1]
        # A worker whose liveness cannot be told is not gone.
        clock = 0
        script = @[0, 0, 0]
        check probeUntilFree(probe = proc (): int =
            result = script[0]
            script.delete(0),
          workerGone = proc (): int = -1,
          warn = proc (message: string) = discard,
          clock = proc (): int64 = clock,
          pause = proc (millis: int) = clock += int64(millis)) == "free 3 200"
        check probeUntilFree(probe = proc (): int = 1,
          workerGone = proc (): int = 1,
          warn = proc (message: string) = discard,
          pause = proc (millis: int) = discard) == "gone"


    test "a real flock is seen while it is held and not after":
      let dir = getTempDir() / "rqnixlk" & $getCurrentProcessId()
      createDir(dir)
      defer: removeDir(dir)
      let path = dir / "out.lock"
      writeFile(path, "")
      # The holder is a child forked here that takes `flock(2)` itself, so
      # the pid in /proc/locks is the process this test kills (a `flock(1)`
      # command forks its command, which would keep the lock alive).
      let holder = fork()
      if holder == 0:
        let fd = posix.open(path.cstring, O_RDWR)
        if fd < 0 or flockCall(fd, LockEx) != 0: exitnow(1)
        discard posix.sleep(30)
        exitnow(0)
      require holder > 0
      var seen = false
      for _ in 0 ..< 100:
        if anyLockHeldBy([path], int(holder)): seen = true; break
        sleep(50)
      check seen
      check not anyLockHeldBy([path], int(holder) + 1_000_000)
      discard kill(holder, SIGKILL)
      var status: cint
      discard waitpid(holder, status, 0)
      check not anyLockHeldBy([path], int(holder))
      check not anyLockHeldBy([dir / "missing.lock"], int(holder))

    test "an open descriptor is not a held lock until it takes the flock":
      let dir = getTempDir() / "rqnixop" & $getCurrentProcessId()
      createDir(dir)
      defer: removeDir(dir)
      let path = dir / "out.lock"
      writeFile(path, "")
      # The child opens the lock file, says so, waits, then takes the
      # flock and says so again.
      var ready: array[2, cint]
      var go: array[2, cint]
      require pipe(ready) == 0 and pipe(go) == 0
      let holder = fork()
      if holder == 0:
        let fd = posix.open(path.cstring, O_RDWR)
        var b = 'o'
        discard posix.write(ready[1], addr b, 1)
        discard posix.read(go[0], addr b, 1)
        if fd < 0 or flockCall(fd, LockEx) != 0: exitnow(1)
        b = 'l'
        discard posix.write(ready[1], addr b, 1)
        discard posix.sleep(30)
        exitnow(0)
      require holder > 0
      var b = ' '
      require posix.read(ready[0], addr b, 1) == 1
      # Open, not locked: a probe that took any open descriptor of the file
      # for a lock (on darwin, one that ignored FWASLOCKED) fails here.
      check not anyLockHeldBy([path], int(holder))
      discard posix.write(go[1], addr b, 1)
      require posix.read(ready[0], addr b, 1) == 1
      check anyLockHeldBy([path], int(holder))
      discard kill(holder, SIGKILL)
      var status: cint
      discard waitpid(holder, status, 0)
      for fd in [ready[0], ready[1], go[0], go[1]]: discard posix.close(fd)

  suite "holder lines":
    test "a release written right behind the claim is not lost":
      # A darwin watcher that decides at once (the worker already gone)
      # writes its release in the same instant as the claim: both lines
      # arrive in one read, and the second stays in the reader's buffer,
      # which is why the lease holder keeps reading from that reader.
      var channel: array[2, cint]
      require pipe(channel) == 0
      let both = "claim 1\tx.lock\nrelease gone\n"
      require posix.write(channel[1], both.cstring, both.len) == both.len
      discard posix.close(channel[1])
      let reader = new(LineReader)
      reader[] = LineReader(fd: channel[0], limit: 4096)
      var line = ""
      check reader[].readLine(1000, line) == 1 and line == "claim 1\tx.lock"
      check reader[].readLine(1000, line) == 1 and line == "release gone"
      check reader[].readLine(1000, line) == -1
      # A second reader on the same descriptor would have found nothing.
      discard posix.close(channel[0])

  suite "holder descriptors":
    test "a holder closes every descriptor it inherited past 0-2":
      var sink: array[2, cint]
      require pipe(sink) == 0
      let file = posix.open("/dev/null".cstring, O_RDONLY)
      require file > 2
      let child = fork()
      if child == 0:
        closeInheritedFds()
        for fd in [sink[0], sink[1], file]:
          if fcntl(fd, F_GETFD) != -1: exitnow(1)
        for fd in [cint(0), cint(1), cint(2)]:
          if fcntl(fd, F_GETFD) == -1: exitnow(2)
        exitnow(0)
      require child > 0
      var status: cint
      require waitpid(child, status, 0) == child
      check WIFEXITED(status) and WEXITSTATUS(status) == 0
      for fd in [sink[0], sink[1], file]: discard posix.close(fd)

  suite "requester":
    test "environment and ids":
      let env = parseEnviron("A=1\0RUNQUOTA_SESSION=host:w1\0EMPTY=\0")
      check env["RUNQUOTA_SESSION"] == "host:w1"
      check env["EMPTY"] == ""
      var uid, gid = -1
      check parseStatusIds("Name:\tx\nUid:\t1000\t1000\t1000\t1000\n" &
        "Gid:\t100\t100\t100\t100\n", uid, gid)
      check uid == 1000 and gid == 100
      check socketInode("socket:[123]") == 123'u64
      check socketInode("pipe:[123]") == 0'u64

    test "darwin's KERN_PROCARGS2 block":
      # argc 2, the executable path and its padding, two arguments, two
      # variables, the empty string that ends them, then apple[] strings
      # that are not environment.
      let block2 = "\x02\x00\x00\x00/bin/x\0\0\0\0x\0-v\0" &
        "RUNQUOTA_SESSION=g1\0HOME=/h\0\0executable_path=/bin/x\0"
      let parsed = parseProcArgs2(block2)
      check parsed.argv == @["x", "-v"]
      check parsed.env == @["RUNQUOTA_SESSION=g1", "HOME=/h"]
      # A variable that looks like a session past the end of the
      # environment is not read.
      let after = parseProcArgs2("\x01\x00\x00\x00/x\0x\0A=1\0\0" &
        "RUNQUOTA_SESSION=apple\0")
      check after.env == @["A=1"]
      # Truncated or nonsensical blocks yield what could be read.
      check parseProcArgs2("").env.len == 0
      check parseProcArgs2("\xff\xff\xff\x7f/x\0").argv.len == 0
      check parseProcArgs2("\x05\x00\x00\x00/x\0a\0").argv == @["a"]

    when defined(linux) or defined(macosx):
      test "the client of an accepted connection, and its group":
        # This process plays the worker: it listens on a named socket and
        # accepts one client, a re-executed copy of this binary whose
        # environment names a group this process's own environment does not.
        putEnv("RUNQUOTA_SESSION", "the-worker-own-group")
        let dir = getTempDir() / "rqnixrq" & $getCurrentProcessId()
        createDir(dir)
        defer: removeDir(dir)
        let path = dir / "d.sock"
        var address: Sockaddr_un
        address.sun_family = TSa_Family(AF_UNIX)
        for i, c in path: address.sun_path[i] = c
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        require bindSocket(listener, cast[ptr SockAddr](addr address),
          SockLen(sizeof(address))) == 0
        require listen(listener, 1) == 0
        var env = newStringTable(modeCaseSensitive)
        for key, value in envPairs(): env[key] = value
        env[ClientRole] = path
        env["RUNQUOTA_SESSION"] = "the-client-group"
        env["RUNQUOTA_SESSION_PRIORITY"] = "low"
        var client = startProcess(getAppFilename(), env = env)
        let accepted = accept(listener, nil, nil)
        require cint(accepted) >= 0
        # The listening socket carries the same name but has no peer; it must
        # not count as a second connection.
        let started = epochTime()
        let found = findRequester(getCurrentProcessId())
        let tookMillis = int((epochTime() - started) * 1000)
        echo "requester lookup: ", tookMillis, " ms (", found.how, ")"
        # Bounded: the process walk stops at `RequesterLookupMillis`; the
        # socket queries before it are single kernel calls.
        check tookMillis < 4 * RequesterLookupMillis
        check found.pid == client.processID
        check found.group == "the-client-group"
        check found.priority == "low"
        check found.uid == int(getuid())
        check found.gid == int(getgid())
        client.terminate()
        discard client.waitForExit()
        client.close()
        discard posix.close(cint(accepted))
        discard posix.close(cint(listener))

  suite "messages":
    test "a structured warning for the client":
      check nixLogLine("x \"y\"") ==
        "@nix {\"action\":\"msg\",\"level\":1,\"msg\":\"x \\\"y\\\"\"}"

  suite "requester session":
    test "an invalid group is dropped with its priority, a valid one kept":
      var kept = Requester(uid: 1, gid: 1)
      kept.sessionFromEnviron("RUNQUOTA_SESSION=h:w1\0" &
        "RUNQUOTA_SESSION_PRIORITY=low\0RUNQUOTA_SESSION_CACHE_TTL=60\0")
      check kept.group == "h:w1"
      check kept.priority == "low" and kept.cacheTtl == "60"
      var dropped = Requester(uid: 1, gid: 1)
      dropped.sessionFromEnviron("RUNQUOTA_SESSION=bad\x01name\0" &
        "RUNQUOTA_SESSION_PRIORITY=low\0")
      check dropped.group == "" and dropped.priority == ""
      check "ignored" in dropped.how
      var long = Requester(uid: 1, gid: 1)
      long.sessionFromEnviron("RUNQUOTA_SESSION=g\0" &
        "RUNQUOTA_SESSION_PRIORITY=" & repeat('p', 4096) & "\0")
      check long.group == "g" and long.priority == ""

  suite "holder environment":
    test "only the endpoint variables and the requester's session":
      putEnv("RUNQUOTA_SOCKET", "/run/x/d.sock")
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
      putEnv("GITHUB_TOKEN", "ghp_must_not_pass")
      putEnv("NIX_CONFIG", "access-tokens = github.com=must_not_pass")
      putEnv("RUNQUOTA_PARENT_LEASE", "must-not-pass")
      putEnv("RUNQUOTA_SESSION", "the-daemon-own-group")
      let env = holderEnv(Requester(uid: 1, gid: 1, group: "req-group",
        priority: "high"))
      var keys: seq[string] = @[]
      for key, value in env:
        keys.add(key)
        check "must_not_pass" notin value and "must-not-pass" notin value
      for key in keys:
        check key in HolderEndpointVars or key in SessionVars
      check env["RUNQUOTA_SOCKET"] == "/run/x/d.sock"
      check env["RUNQUOTA_ENDPOINT_SCOPE"] == "private"
      check env["RUNQUOTA_SESSION"] == "req-group"
      check env["RUNQUOTA_SESSION_PRIORITY"] == "high"
      # No group: the requester's interactive group, never the daemon's.
      check not holderEnv(Requester(uid: 1, gid: 1)).hasKey("RUNQUOTA_SESSION")
      for key in ["GITHUB_TOKEN", "NIX_CONFIG", "RUNQUOTA_PARENT_LEASE",
                  "RUNQUOTA_SESSION", "RUNQUOTA_ENDPOINT_SCOPE"]:
        delEnv(key)

  suite "privilege drop":
    const
      linuxGoodStatus = "Name:\tx\nUid:\t1000\t1000\t1000\t1000\n" &
        "Gid:\t100\t100\t100\t100\nGroups:\t\nCapPrm:\t0000000000000000\n" &
        "CapEff:\t0000000000000000\nCapAmb:\t0000000000000000\n"
      # `darwinCredentialStatus`: real, effective, saved; the kernel's group
      # list, whose first entry is the effective gid.
      darwinGoodStatus = "Uid:\t1000\t1000\t1000\nGid:\t100\t100\t100\n" &
        "Groups:\t100\n"
      goodStatus = when defined(macosx): darwinGoodStatus
                   else: linuxGoodStatus

    proc fakeOps(calls: ref seq[string]; root = true; failAt = "";
                 regain = false; status = goodStatus): CredentialOps =
      ## Records each call; `failAt` names the one that fails.
      CredentialOps(
        euid: proc (): int = (if root: 0 else: 1000),
        setGroups: proc (groups: seq[int]): cint =
          calls[].add("setgroups " & groups.join(","))
          cint(if failAt == "setgroups": -1 else: 0),
        setGid: proc (gid: int): cint =
          calls[].add("setgid " & $gid)
          cint(if failAt == "setgid": -1 else: 0),
        setUid: proc (uid: int): cint =
          calls[].add("setuid " & $uid)
          cint(if failAt == "setuid" or (uid == 0 and not regain): -1 else: 0),
        status: proc (): string = status)

    test "groups, then gid, then uid, then the checks":
      let calls = new(seq[string])
      check dropPrivilegesWith(fakeOps(calls), 1000, 100) ==
        "as uid 1000 gid 100"
      # Darwin keeps the gid as the only group (an empty list there is
      # {0}, `wheel`); Linux clears the list.
      let groups = when defined(macosx): "setgroups 100" else: "setgroups "
      check calls[] == @[groups, "setgid 100", "setuid 1000", "setuid 0"]

    test "the endpoint's group is the one supplementary group kept":
      let calls = new(seq[string])
      let status = when defined(macosx):
          darwinGoodStatus.replace("Groups:\t100", "Groups:\t100 972")
        else:
          linuxGoodStatus.replace("Groups:\t", "Groups:\t972")
      check dropPrivilegesWith(fakeOps(calls, status = status), 1000, 100,
        endpointGroup = 972) ==
        "as uid 1000 gid 100 and the endpoint's group 972"
      let groups = when defined(macosx): "setgroups 100,972"
                   else: "setgroups 972"
      check calls[] == @[groups, "setgid 100", "setuid 1000", "setuid 0"]
      # The check accepts exactly that list: without the group, or with
      # another one too, the drop is refused.
      for bad in [goodStatus,
                  status.replace("972", "972 10")]:
        expect PrivilegeDropError:
          discard dropPrivilegesWith(fakeOps(new(seq[string]), status = bad),
            1000, 100, endpointGroup = 972)
      # And a status carrying the group is refused when no group was due.
      expect PrivilegeDropError:
        discard dropPrivilegesWith(fakeOps(new(seq[string]), status = status),
          1000, 100)

    test "the holder's group list on each platform":
      check holderGroupList(100, -1, darwin = false).len == 0
      check holderGroupList(100, 972, darwin = false) == @[972]
      check holderGroupList(100, -1, darwin = true) == @[100]
      check holderGroupList(100, 972, darwin = true) == @[100, 972]
      # The endpoint's group equal to the gid adds nothing.
      check holderGroupList(100, 100, darwin = true) == @[100]
      check holderGroupList(100, 100, darwin = false).len == 0

    test "a failed step stops the drop before the next one":
      for step in ["setgroups", "setgid", "setuid"]:
        let calls = new(seq[string])
        expect PrivilegeDropError:
          discard dropPrivilegesWith(fakeOps(calls, failAt = step), 1000, 100)
        check calls[][^1].startsWith(step)

    test "a drop that leaves anything behind is refused":
      let calls = new(seq[string])
      expect PrivilegeDropError:
        discard dropPrivilegesWith(fakeOps(calls, regain = true), 1000, 100)
      let bad = when defined(macosx):
          @[darwinGoodStatus.replace("Groups:\t100", "Groups:\t100 0"),
            darwinGoodStatus.replace("Groups:\t100", "Groups:\t0"),
            darwinGoodStatus.replace("Uid:\t1000\t1000\t1000",
              "Uid:\t1000\t1000\t0"),
            darwinGoodStatus.replace("Gid:\t100\t100\t100",
              "Gid:\t100\t0\t100"),
            darwinGoodStatus.replace("Groups:\t100\n", "")]
        else:
          @[linuxGoodStatus.replace("Groups:\t", "Groups:\t0 10"),
            linuxGoodStatus.replace("Uid:\t1000\t1000\t1000\t1000",
              "Uid:\t1000\t0\t1000\t1000"),
            linuxGoodStatus.replace("Gid:\t100\t100\t100\t100",
              "Gid:\t100\t100\t0\t100"),
            linuxGoodStatus.replace("CapEff:\t0000000000000000",
              "CapEff:\t000001ffffffffff"),
            linuxGoodStatus.replace("CapAmb:\t0000000000000000\n", "")]
      for status in bad:
        expect PrivilegeDropError:
          discard dropPrivilegesWith(fakeOps(new(seq[string]),
            status = status), 1000, 100)

    test "each platform's check, on the other's shape too":
      # Both checks are pure, so both are tested on every host.
      check linuxCredentialProblem(linuxGoodStatus, 1000, 100) == ""
      check darwinCredentialProblem(darwinGoodStatus, 1000, 100) == ""
      # A status of the other platform's shape is never accepted.
      check linuxCredentialProblem(darwinGoodStatus, 1000, 100).len > 0
      check darwinCredentialProblem(linuxGoodStatus, 1000, 100).len > 0
      # Darwin: wheel (0) left in the list -- what setgroups(0, NULL) leaves
      # there -- is a supplementary group, and so is any other.
      check darwinCredentialProblem(darwinGoodStatus.replace("Groups:\t100",
        "Groups:\t100 0"), 1000, 100).startsWith("supplementary groups")
      check darwinCredentialProblem(darwinGoodStatus.replace("Groups:\t100",
        "Groups:\t20 12 61"), 1000, 100).startsWith("supplementary groups")
      check darwinCredentialProblem("Uid:\t1000\t1000\t1000\n" &
        "Gid:\t100\t100\t100\n", 1000, 100) == "Groups is missing"

    test "an unknown group is refused, never kept":
      let calls = new(seq[string])
      expect PrivilegeDropError:
        discard dropPrivilegesWith(fakeOps(calls), 1000, -1)
      check calls[].len == 0

    test "nothing to drop: not root, root's own client, unknown requester":
      for (root, uid) in [(false, 1000), (true, 0), (true, -1)]:
        let calls = new(seq[string])
        check dropPrivilegesWith(fakeOps(calls, root = root), uid, 100) == ""
        check calls[].len == 0

    test "the check reads this process's real status":
      # The kernel's view: `/proc/self/status` on Linux, `KERN_PROC_PID` on
      # darwin.
      let own = systemCredentialOps().status()
      # An unprivileged test process has no capabilities and its own ids.
      let problem = credentialProblem(own, int(getuid()), int(getgid()))
      check problem.len == 0 or problem.startsWith("supplementary groups")
      check credentialProblem(own, int(getuid()) + 1, int(getgid())).len > 0
      when defined(macosx):
        # The kernel's ids, in the order the check reads them.
        check own.startsWith("Uid:\t" & $getuid() & "\t" & $geteuid() & "\t")
        check ("\nGid:\t" & $getgid() & "\t" & $getegid() & "\t") in own
        check ("\nGroups:\t" & $getegid()) in own

  suite "the endpoint's group":
    # THE ONE FAKE BESIDES THE CREDENTIAL OPS, JUSTIFIED: a non-member, an
    # account with no name and a directory that cannot be read need other
    # accounts or a broken host; the fake answers them on demand. The real
    # lookups are exercised just below on this process's own account and
    # in t_nix_hook_holder_groups (a real drop and connect).
    proc fakeGroups(dirGroup = 972; dirProblem = ""; name = "alice";
                    primary = 100; groups = @[100, 972];
                    groupsOk = true): GroupOps =
      GroupOps(
        directoryGroup: proc (dir: string; gid: var int): string =
          gid = dirGroup
          dirProblem,
        account: proc (uid: int; n: var string; g: var int): bool =
          n = name
          g = primary
          name.len > 0,
        groupsOf: proc (n: string; baseGid: int;
                        found: var seq[int]): bool =
          found = groups
          groupsOk)

    const socket = "/run/runquota/runquota.sock"

    test "a member keeps the group that owns the endpoint's directory":
      check endpointGroupFor(fakeGroups(), socket, false, 1000, 100, 972) ==
        (972, "")

    test "a non-member keeps its gid alone, and is told why":
      let found = endpointGroupFor(fakeGroups(groups = @[100, 1]), socket,
        false, 1000, 100, 972)
      check found.group == -1
      check "not a member" in found.diagnostic

    test "a private endpoint adds no group":
      check endpointGroupFor(fakeGroups(), socket, true, 1000, 100, 972) ==
        (-1, "")

    test "an unknown requester name gives the gid alone and a diagnostic":
      let found = endpointGroupFor(fakeGroups(name = ""), socket, false,
        1000, 100, 972)
      check found.group == -1
      check "no account name" in found.diagnostic
      let unreadable = endpointGroupFor(fakeGroups(groupsOk = false), socket,
        false, 1000, 100, 972)
      check unreadable.group == -1
      check "cannot be read" in unreadable.diagnostic

    test "a stat failure gives the gid alone and a diagnostic":
      let found = endpointGroupFor(fakeGroups(dirProblem = "Permission denied"),
        socket, false, 1000, 100, 972)
      check found.group == -1
      check "/run/runquota" in found.diagnostic
      check "Permission denied" in found.diagnostic

    test "a group the policy is not configured with is not kept":
      # The directory's group is not RUNQUOTA_ENDPOINT_GROUP's: a
      # misconfigured endpoint path must not choose a holder's group.
      let other = endpointGroupFor(fakeGroups(dirGroup = 4), socket, false,
        1000, 100, 972)
      check other.group == -1
      check "configured group" in other.diagnostic
      # Never gid 0, even when the requester is in it and it is configured.
      let rootGroup = endpointGroupFor(fakeGroups(dirGroup = 0,
        groups = @[100, 0]), socket, false, 1000, 100, 0)
      check rootGroup.group == -1

    test "the account's primary group counts as membership":
      # getgrouplist lists the base gid and the groups naming the account,
      # not the account's passwd group when the base differs from it.
      check endpointGroupFor(fakeGroups(primary = 972, groups = @[65534]),
        socket, false, 1000, 65534, 972) == (972, "")

    test "no group when none is needed":
      # The directory's group is the requester's own gid; root drops nothing.
      check endpointGroupFor(fakeGroups(dirGroup = 100), socket, false,
        1000, 100, 972) == (-1, "")
      check endpointGroupFor(fakeGroups(), socket, false, 0, 0, 972) == (-1, "")

    test "the real lookups on this process's own account":
      # A directory this process owns, given to one of its supplementary
      # groups (an owner may chgrp to a group it is in): a member.
      let mine = int(getgid())
      var others: seq[int] = @[]
      var list: array[0 .. 255, Gid]
      let n = getgroups(cint(list.len), addr list)
      for i in 0 ..< max(0, int(n)):
        if int(list[i]) != mine: others.add(int(list[i]))
      let dir = createTempDir("rqnixeg", "")
      defer: removeDir(dir)
      # A prerequisite: an account with no supplementary group cannot show
      # a real membership, and failing says so rather than passing empty.
      checkpoint("this account needs a supplementary group")
      require others.len > 0
      require chown(dir.cstring, Uid(high(uint32)), Gid(others[0])) == 0
      let found = endpointGroupFor(systemGroupOps(), dir / "rq.sock", false,
        int(getuid()), mine, others[0])
      check found == (others[0], "")
      # A symbolic link to that directory is not the endpoint's directory.
      createSymlink(dir, dir & ".link")
      defer: removeFile(dir & ".link")
      check endpointGroupFor(systemGroupOps(), dir & ".link" / "rq.sock",
        false, int(getuid()), mine, others[0]).group == -1
      # An account whose gid does not fit a C int: darwin's `nobody` is
      # -2, 4294967294 as a gid. Its groups are read, its own gid among them.
      let nobody = getpwnam("nobody")
      require nobody != nil
      var nobodyGroups: seq[int] = @[]
      check systemGroupOps().groupsOf("nobody", int(nobody.pw_gid),
        nobodyGroups)
      check int(nobody.pw_gid) in nobodyGroups
      # A directory that does not exist: the gid alone, with the reason.
      let gone = endpointGroupFor(systemGroupOps(), dir / "no" / "rq.sock",
        false, int(getuid()), mine, others[0])
      check gone.group == -1 and gone.diagnostic.len > 0

  suite "holder arguments":
    test "out-of-range values are refused, not converted":
      var options: HoldOptions
      check parseHoldArgs(["--label", "x", "--cpu-milli", "2000"], options)
      check options.cpuMilli == 2000
      check not parseHoldArgs(["--cpu-milli", "99999999999"], options)
      check not parseHoldArgs(["--cpu-milli", "0"], options)
      check not parseHoldArgs(["--cpu-milli"], options)
      check not parseHoldArgs(["--bogus", "1"], options)
      check parseHoldArgs(["--cpu-milli", "1000"], options)
      check options.endpointGroup == -1
      check parseHoldArgs(["--cpu-milli", "1000", "--endpoint-group", "972"],
        options)
      check options.endpointGroup == 972
      check not parseHoldArgs(["--cpu-milli", "1000", "--endpoint-group",
        "-5"], options)

  suite "derivation file":
    test "only a bounded regular file is read":
      let dir = createTempDir("rqnixdrv", "")
      defer: removeDir(dir)
      writeFile(dir / "a.drv", "Derive([])")
      check readRegularFile(dir / "a.drv", 1024) == "Derive([])"
      expect IOError:
        discard readRegularFile(dir / "a.drv", 4)
      # A FIFO would block a plain open; it is refused at once.
      check mkfifo((dir / "f.drv").cstring, 0o600) == 0
      expect IOError:
        discard readRegularFile(dir / "f.drv", 1024)
      expect IOError:
        discard readRegularFile(dir / "missing.drv", 1024)
