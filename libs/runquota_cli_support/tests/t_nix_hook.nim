## The pieces of `runquota nix-build-hook` that do not need a nix-daemon:
## the worker's wire format, the settings it reads, the lease width, the
## derivation's output locks, the lock probe of the worker's descriptors,
## the worker's exit, the release decision, and finding the requester of a
## connection. The daemon end to end is
## `tests/integration/t_nix_daemon_builds_within_budget`.
##
## NO MOCKS. The lock and requester cases use real processes: a real
## `flock(1)` holding a real lock, and a real client process (this binary,
## re-executed) connected to a real listening socket that this process
## accepts, exactly the shape of a nix-daemon worker and its client.
##
## TWO MORE FAKES, JUSTIFIED: a fabricated `<root>/<pid>/fd` and `fdinfo`
## (links to real files, kernel-format text), because an fdinfo that
## cannot be read or a worker gone cannot be had on demand from the real
## /proc (the real one is probed in `real locks`); and scripted probe
## sequences with an injected clock for the release decision, because 30 s
## of unreadable descriptors cannot be waited out in a unit test.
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
## an fdinfo without a write-flock line taken for a held lock, or a lock on
## another file taken for the build's (`lock probes`); no pidfd where the
## kernel has one, or an unreaped worker taken for gone by the pin (`the
## worker's exit`); an unknown probe counted toward the free ones, or no
## release after the unknown bound (`the release decision`); taking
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
## descriptor of the lock file) instead of `/proc/<pid>/fdinfo`; the requester
## through the worker's descriptors and the kernel's socket list instead of
## `sock_diag`, and its environment from `KERN_PROCARGS2`; the credential
## check reads `KERN_PROC_PID` instead of `/proc/self/status`. Mutations
## that fail a case there: a lock probe that ignores `FWASLOCKED` or the
## inode (`real locks`); an owner lookup that answers -1, or a client
## process found without matching its socket's pcb (`requester`); a holder
## that closes no descriptor because there is no `/proc/self/fd` (`holder
## descriptors`). `KERN_PROCARGS2` parsing and both platforms' credential
## checks are pure and run on every host. What the real darwin
## `setgroups`/`setgid`/`setuid` leave behind needs root and is not tested
## here (the injected ops only show that the target gid reaches setgroups).
##
## Remote builders (the chain to `nix __build-remote`): the worker's
## local-build rule, unreadable platform settings left unjudged,
## `builder-rpc-v0`, the preamble kept verbatim only when `builders` names a
## machine (as `expandBuilderLines` reads it), the preamble's buffer zeroing
## every block it gives back (an injected release checks each one), the
## signal-time wipe, and the child's descriptors closed when `close_range`
## fails in the middle or at all (an injected `close_range`, in a forked
## child). Mutations that fail a case: the middle failure ignored; the
## fallback loop started above the highest kept descriptor; `builder-rpc-v0`
## dropped; growth without zeroing; an over-long `extra-platforms` left at
## its default; `builders` judged by emptiness alone. Review round 2: a SIGTERM
## wipe during the preamble's read (fails when the capture buffer is not
## registered); Nix's separators and trim in `builders` and set settings
## (fails with Nim's `Whitespace`, mutant U1's untrimmed `@` path); an
## over-long `builders` naming machines (mutant U7); a descriptor above
## 65536 closed by the listing and by the hard-limit loop (fails with the
## old 65536 ceiling). Review round 3: the holder's wait for its claim
## (`waitForClaim`, with an injected reader and clock): a claim, a timeout,
## and `extend`s for ever that still end at the 5 min ceiling (fails when
## the ceiling is removed); the descriptor ceiling capped at the kernel's
## (darwin: a hard limit lowered to 10^7, above `kern.maxfilesperproc`);
## and, on darwin, a descriptor list too long to hold reported as not read
## rather than truncated.
##
## WITHOUT POSIX (Windows) the hook is not built: what is tested there is
## that the verb refuses, naming the platform, with a non-zero exit; the
## cases above are reported skipped.

import ../../../tests/support/reasoned_skip

when not defined(posix):
  import std/[monotimes, times, strutils, unittest]

  import runquota_cli_support/nix_hook

  suite "platform":
    test "the verb refuses with a non-zero exit, naming the platform":
      check runNixBuildHook(@["1"], "test") != 0
      check runNixBuildHook(@[HoldFlag], "test") != 0
      when defined(windows):
        check "not supported on Windows" in unsupportedPlatformMessage()

  suite "the hook on POSIX":
    test "wire format, widths, locks, requester, privilege drop":
      skipBecause("the build hook runs only on POSIX; here the verb refuses, which the \"platform\" suite asserts")
else:
  import std/[monotimes, os, osproc, posix, streams, strtabs, strutils, tables,
    tempfiles,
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
      check settings.cores == 0 # over its bound: the default
      check settings.maxJobs == 3 # and the next setting is still read
      var request: TryRequest
      check readTry(input, request)
      check request.drvPath == "" # over its bound: declined, not allocated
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
      check settings.pollIntervalSecs == 5 # does not parse: the default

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
      check leaseCpusFor(0, 32) == 32 # cores = 0: every CPU
      check leaseCpusFor(0, 0) == 1
      check leaseCpusFor(64, 32) == 32 # never wider than the host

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

  suite "lock probes":
    test "fdinfo: a write flock held through the file, and nothing else":
      # Kernel-format fdinfo (fs/locks.c, show_fd_locks; proc_pid_fdinfo(5)).
      let head = "pos:\t0\nflags:\t02100002\nmnt_id:\t31\nino:\t1234\n"
      check fdinfoHoldsWriteFlock(head &
        "lock:\t1: FLOCK  ADVISORY  WRITE 4242 103:02:1234 0 EOF\n")
      # A device past two hex digits changes nothing: no device is parsed.
      check fdinfoHoldsWriteFlock(head &
        "lock:\t7: FLOCK  ADVISORY  WRITE 4242 00:100:2 0 EOF\n")
      # A read flock, a POSIX lock, an OFD lock: not Nix's output lock.
      check not fdinfoHoldsWriteFlock(head &
        "lock:\t1: FLOCK  ADVISORY  READ 4242 103:02:1234 0 EOF\n")
      check not fdinfoHoldsWriteFlock(head &
        "lock:\t1: POSIX  ADVISORY  WRITE 4242 103:02:1234 0 EOF\n")
      check not fdinfoHoldsWriteFlock(head &
        "lock:\t1: OFDLCK ADVISORY  WRITE -1 103:02:1234 0 EOF\n")
      # An open file with no lock: free.
      check not fdinfoHoldsWriteFlock(head)
      check not fdinfoHoldsWriteFlock("")

    when defined(linux):
      test "the worker's descriptors, fabricated: held, free, unknown":
        # A fabricated <root>/<pid>/fd and fdinfo, as /proc lays them out:
        # the fd entries are links to the files the worker has open.
        let root = createTempDir("rqnixfd", "")
        defer:
          discard execCmd("chmod -R u+rwx " & quoteShell(root))
          removeDir(root)
        let lock = root / "out.lock"
        let other = root / "other"
        writeFile(lock, "")
        writeFile(other, "")
        createDir(root / "4242" / "fd")
        createDir(root / "4242" / "fdinfo")
        createSymlink(other, root / "4242" / "fd" / "3")
        writeFile(root / "4242" / "fdinfo" / "3",
          "pos:\t0\nlock:\t1: FLOCK  ADVISORY  WRITE 4242 00:2c:9 0 EOF\n")
        createSymlink(lock, root / "4242" / "fd" / "4")
        writeFile(root / "4242" / "fdinfo" / "4", "pos:\t0\nflags:\t02\n")
        # The lock file is open but not locked; the other file's lock is
        # not a build lock.
        check lockProbeAt(root, [lock], 4242) == 0
        writeFile(root / "4242" / "fdinfo" / "4",
          "pos:\t0\nlock:\t1: FLOCK  ADVISORY  WRITE 4242 00:2c:9 0 EOF\n")
        check lockProbeAt(root, [lock], 4242) == 1
        # An fdinfo that cannot be read: not known.
        setFilePermissions(root / "4242" / "fdinfo" / "4", {})
        if getuid() != 0:
          check lockProbeAt(root, [lock], 4242) == -1
        setFilePermissions(root / "4242" / "fdinfo" / "4", {fpUserRead})
        # The descriptors themselves cannot be listed: not known.
        setFilePermissions(root / "4242" / "fd", {})
        if getuid() != 0:
          check lockProbeAt(root, [lock], 4242) == -1
        setFilePermissions(root / "4242" / "fd",
          {fpUserRead, fpUserWrite, fpUserExec})
        # The worker gone (no /proc/<pid>): free.
        check lockProbeAt(root, [lock], 9999) == 0
        # The lock file already unlinked: free, without looking.
        check lockProbeAt(root, [root / "gone.lock"], 4242) == 0

      test "a descriptor that cannot be looked at is unknown, never free":
        # The listing works but each link is denied (an LSM refusing root's
        # ptrace-read of /proc/<pid>/fd/<n> while the directory reads): an
        # `fd` directory that can be read but not searched. A probe that
        # skipped such a descriptor would call a held lock free.
        let root = createTempDir("rqnixac", "")
        defer:
          discard execCmd("chmod -R u+rwx " & quoteShell(root))
          removeDir(root)
        let lock = root / "out.lock"
        writeFile(lock, "")
        createDir(root / "4242" / "fd")
        createDir(root / "4242" / "fdinfo")
        createSymlink(lock, root / "4242" / "fd" / "4")
        writeFile(root / "4242" / "fdinfo" / "4",
          "pos:\t0\nlock:\t1: FLOCK  ADVISORY  WRITE 4242 00:2c:9 0 EOF\n")
        check lockProbeAt(root, [lock], 4242) == 1
        setFilePermissions(root / "4242" / "fd", {fpUserRead})
        if getuid() != 0:
          check lockProbeAt(root, [lock], 4242) == -1
        setFilePermissions(root / "4242" / "fd",
          {fpUserRead, fpUserWrite, fpUserExec})
        # A lock path that cannot be stat'ed for another reason than its
        # absence (EACCES: a directory on the way cannot be searched) is not
        # proof that Nix unlinked it: unknown, never free.
        createDir(root / "guarded")
        writeFile(root / "guarded" / "in.lock", "")
        setFilePermissions(root / "guarded", {fpUserRead})
        if getuid() != 0:
          check lockProbeAt(root, [root / "guarded" / "in.lock"], 4242) == -1
        setFilePermissions(root / "guarded",
          {fpUserRead, fpUserWrite, fpUserExec})
        # A link that names another file is not looked at any further: a
        # dead NFS mount behind it cannot stall the probe.
        createSymlink("/nonexistent/elsewhere", root / "4242" / "fd" / "5")
        check lockProbeAt(root, [lock], 4242) == 1

      test "a link that does not name a lock file is never stat'ed":
        # Only the links that name a lock file are stat'ed: anything else a
        # worker has open may sit on a mount that does not answer.
        let root = createTempDir("rqnixns", "")
        defer: removeDir(root)
        let lock = root / "out.lock"
        let other = root / "other"
        writeFile(lock, "")
        writeFile(other, "")
        createDir(root / "4242" / "fd")
        createDir(root / "4242" / "fdinfo")
        createSymlink(lock, root / "4242" / "fd" / "4")
        createSymlink(other, root / "4242" / "fd" / "5")
        writeFile(root / "4242" / "fdinfo" / "4",
          "pos:\t0\n") # open, not locked: the probe looks at every link
        writeFile(root / "4242" / "fdinfo" / "5", "pos:\t0\n")
        var statted: seq[string] = @[]
        let recording = ProbeOps(statAt: proc (dir: cint; name: string;
                                               info: var Stat): cint =
          statted.add(name)
          systemProbeOps().statAt(dir, name, info))
        let worker = openWorkerDir(root, 4242)
        require worker >= 0
        defer: discard posix.close(worker)
        check lockProbeIn(worker, lockFileRefs([lock]), recording) == 0
        check "4" in statted
        check "5" notin statted

      test "a lock path resolves through a symlinked directory, absent or not":
        # The kernel's link is the canonical path; a store reached through a
        # symbolic link must still match, also when the lock file is absent
        # at the moment the names are taken.
        let root = createTempDir("rqnixsl", "")
        defer: removeDir(root)
        createDir(root / "real")
        createSymlink(root / "real", root / "store")
        let refs = lockFileRefs([root / "store" / "x.lock"])
        check refs.len == 1
        check (expandFilename(root / "real") / "x.lock") in refs[0].names
        check (root / "store" / "x.lock") in refs[0].names

      test "a descriptor number reused between the looks does not count":
        # The descriptor names the lock file when it is first looked at and
        # another file once its fdinfo has been read (the worker closed it
        # and opened another in between): the fdinfo read may describe the
        # other file, so the descriptor counts for nothing. THE INJECTED
        # STEP, JUSTIFIED: such a reuse cannot be timed in a real process.
        let root = createTempDir("rqnixre", "")
        defer: removeDir(root)
        let lock = root / "out.lock"
        let other = root / "other"
        writeFile(lock, "")
        writeFile(other, "")
        createDir(root / "4242" / "fd")
        createDir(root / "4242" / "fdinfo")
        createSymlink(lock, root / "4242" / "fd" / "4")
        writeFile(root / "4242" / "fdinfo" / "4",
          "pos:\t0\nlock:\t1: FLOCK  ADVISORY  WRITE 4242 00:2c:9 0 EOF\n")
        var looks = 0
        let reused = ProbeOps(statAt: proc (dir: cint; name: string;
                                             info: var Stat): cint =
          inc looks
          let path = if looks == 1: lock else: other
          stat(path.cstring, info))
        let worker = openWorkerDir(root, 4242)
        require worker >= 0
        defer: discard posix.close(worker)
        check lockProbeIn(worker, lockFileRefs([lock]), reused) == 0
        check looks == 2
        check lockProbeIn(worker, lockFileRefs([lock])) == 1

      test "the worker is pinned: once it is gone, nothing is read":
        let dir = createTempDir("rqnixpn", "")
        defer: removeDir(dir)
        let path = dir / "out.lock"
        writeFile(path, "")
        let child = fork()
        if child == 0:
          let fd = posix.open(path.cstring, O_RDWR)
          if fd < 0 or flockCall(fd, LockEx) != 0: exitnow(1)
          discard posix.sleep(30)
          exitnow(0)
        require child > 0
        let worker = openWorkerDir("/proc", int(child))
        require worker >= 0
        defer: discard posix.close(worker)
        var held = 0
        for _ in 0 ..< 100:
          held = lockProbeIn(worker, lockFileRefs([path]))
          if held == 1: break
          sleep(20)
        check held == 1
        discard kill(child, SIGKILL)
        var status: cint
        discard waitpid(child, status, 0)
        # Its /proc directory is gone with it: free, whatever process gets
        # the pid next.
        check lockProbeIn(worker, lockFileRefs([path])) == 0

  when not defined(macosx):
    suite "the worker's exit":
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

      proc kernelAtLeast(major, minor: int): bool =
        var name: Utsname
        if uname(name) != 0: return false
        let parts = ($cast[cstring](addr name.release[0])).split({'.', '-'})
        try:
          let (a, b) = (parseInt(parts[0]), parseInt(parts[1]))
          a > major or (a == major and b >= minor)
        except ValueError, IndexDefect:
          false

      test "a worker's exit seen through a pidfd, and through the pin":
        let child = fork()
        if child == 0:
          discard posix.sleep(30)
          exitnow(0)
        require child > 0
        var watch = watchWorker(int(child))
        defer: watch.close()
        # pidfd_open(2) is Linux >= 5.3; there the watch must have one.
        if kernelAtLeast(5, 3):
          check watch.pidfd >= 0
        let pinned = WorkerWatch(pid: int(child), pidfd: -1,
          started: procStartTime(int(child)))
        check watch.workerGone() == 0
        check pinned.workerGone() == 0
        discard kill(child, SIGKILL)
        var status: cint
        discard waitpid(child, status, 0)
        check watch.workerGone() == 1
        check pinned.workerGone() == 1 # ENOENT once it is reaped

      test "an exited worker not yet reaped: the pidfd sees it, the pin not":
        # The worker exits but its parent (here, this test) has not reaped
        # it: /proc/<pid>/stat still reads, with the same start time, so the
        # pin says it is there; the pidfd is readable at the exit itself.
        if kernelAtLeast(5, 3):
          let child = fork()
          if child == 0:
            discard posix.usleep(200_000)
            exitnow(0)
          require child > 0
          var watch = watchWorker(int(child))
          defer: watch.close()
          let pinned = WorkerWatch(pid: int(child), pidfd: -1,
            started: procStartTime(int(child)))
          check watch.pidfd >= 0
          var waited = 0
          while watch.workerGone() != 1 and waited < 5000:
            sleep(20)
            waited += 20
          check watch.workerGone() == 1
          check pinned.workerGone() == 0
          var status: cint
          discard waitpid(child, status, 0)
          check pinned.workerGone() == 1

      test "without a pidfd the watch falls back to the start-time pin":
        pidfdDisabledForTests = true
        defer: pidfdDisabledForTests = false
        let child = fork()
        if child == 0:
          discard posix.sleep(30)
          exitnow(0)
        require child > 0
        var watch = watchWorker(int(child))
        defer: watch.close()
        check watch.pidfd == -1
        check watch.started.len > 0
        check watch.workerGone() == 0
        discard kill(child, SIGKILL)
        var status: cint
        discard waitpid(child, status, 0)
        check watch.workerGone() == 1

  suite "the release decision":
    when true:
      test "the release decision, scripted":
        proc drive(probes: seq[int]; stepMillis = 100'i64):
            tuple[at: int; step: ReleaseStep; warned: int] =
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

      test "the release loop probes every 100 ms":
        # The spec's interval, a literal: a holder built with a slower
        # interval releases later than the spec says.
        var pauses: seq[int] = @[]
        var clock = 0'i64
        var script = @[1, 0, 0, 0]
        discard probeUntilFree(
          probe = proc (): int =
          result = script[0]
          script.delete(0),
          workerGone = proc (): int = 0,
          warn = proc (message: string) = discard,
          clock = proc (): int64 = clock,
          pause = proc (millis: int) =
          pauses.add(millis)
          clock += int64(millis))
        check pauses == @[100, 100, 100, 100]

      test "the lease is the build's only from the first held probe":
        # `held` (the lease holder then marks the lease starting and
        # running) is said once, at the first probe that sees the lock held,
        # never on an unknown or free one before it, nor again after it.
        var script = @[-1, -1, 0, 1, 1, -1, 1, 0, 0, 0]
        var probes = 0
        var heldAt: seq[int] = @[]
        var clock = 0'i64
        discard probeUntilFree(
          probe = proc (): int =
          inc probes
          result = script[0]
          script.delete(0),
          workerGone = proc (): int = 0,
          warn = proc (message: string) = discard,
          onHeld = proc () = heldAt.add(probes),
          clock = proc (): int64 = clock,
          pause = proc (millis: int) = clock += int64(millis))
        check heldAt == @[4]
        # A build whose lock is never seen held is never marked.
        script = @[-1, 0, 0, 0]
        heldAt = @[]
        discard probeUntilFree(
          probe = proc (): int =
          result = script[0]
          script.delete(0),
          workerGone = proc (): int = 0,
          warn = proc (message: string) = discard,
          onHeld = proc () = heldAt.add(0),
          clock = proc (): int64 = clock,
          pause = proc (millis: int) = clock += int64(millis))
        check heldAt.len == 0

      test "held needs both the lock seen and the hook's confirmation":
        # A kill and a mark exclude each other: the hook writes `confirmed`
        # only after reading `claimed` in time, and kills instead when it
        # gives up, so the watcher must never say `held` without it.
        var gate = HeldGate()
        gate.lockSeen = true
        check not gate.sayHeld() # held probe, no confirmation
        check not gate.sayHeld()
        gate.confirmed = true
        check gate.sayHeld() # the confirmation completes it
        check not gate.sayHeld() # and only once
        var other = HeldGate()
        other.confirmed = true
        check not other.sayHeld() # confirmed, lock not yet seen
        other.lockSeen = true
        check other.sayHeld()
        check not other.sayHeld()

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
        check "cannot see the build's locks" in warnings[0]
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
  suite "real locks":
    test "a real flock is seen while it is held and not after":
      let dir = getTempDir() / "rqnixlk" & $getCurrentProcessId()
      createDir(dir)
      defer: removeDir(dir)
      let path = dir / "out.lock"
      writeFile(path, "")
      # The holder is a child forked here that takes `flock(2)` itself, so
      # the process whose descriptors are probed is the one killed (a `flock(1)`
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
    test "the watcher hears only a confirmed line after the claim":
      # `confirmed` in the same read as the claim: it is in the reader's
      # buffer, not on the descriptor, and must still be heard.
      var channel: array[2, cint]
      require pipe(channel) == 0
      let both = "claim 1\tx.lock\nconfirmed\n"
      require posix.write(channel[1], both.cstring, both.len) == both.len
      var reader = LineReader(fd: channel[0], limit: 4096)
      var line = ""
      check reader.readLine(1000, line) == 1 and line == "claim 1\tx.lock"
      var gate = HeldGate()
      reader.hearConfirmed(gate)
      check gate.confirmed
      for fd in channel: discard posix.close(fd)
      # Nothing yet: neither confirmed nor done; then the line comes.
      require pipe(channel) == 0
      reader = LineReader(fd: channel[0], limit: 4096)
      gate = HeldGate()
      reader.hearConfirmed(gate)
      check not gate.confirmed and not gate.hookDone
      let confirmed = "confirmed\n"
      require posix.write(channel[1], confirmed.cstring, confirmed.len) ==
        confirmed.len
      sleep(20)
      reader.hearConfirmed(gate)
      check gate.confirmed
      for fd in channel: discard posix.close(fd)
      # Any other line ends the listening: a later `confirmed` is ignored.
      require pipe(channel) == 0
      reader = LineReader(fd: channel[0], limit: 4096)
      gate = HeldGate()
      let other = "unclaim\nconfirmed\n"
      require posix.write(channel[1], other.cstring, other.len) == other.len
      reader.hearConfirmed(gate)
      check gate.hookDone and not gate.confirmed
      reader.hearConfirmed(gate)
      check not gate.confirmed
      for fd in channel: discard posix.close(fd)
      # The hook gone (end of file): done, never confirmed.
      require pipe(channel) == 0
      reader = LineReader(fd: channel[0], limit: 4096)
      gate = HeldGate()
      discard posix.close(channel[1])
      reader.hearConfirmed(gate)
      check gate.hookDone and not gate.confirmed
      discard posix.close(channel[0])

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
        #
        # WHO, NOT HOW FAST. `accept` returning is the event that the client
        # is connected; from there the lookup has no deadline here (a negative
        # budget), and every step of its process walk is slowed by an injected
        # 1 ms. With the production budget this case failed on a host at load
        # 150 ("no client process found within 200 ms") and, with the delay,
        # fails on any host; the budget is the next case's subject, with a
        # clock it controls.
        let found = findRequester(getCurrentProcessId(), budgetMillis = -1,
          beforeStep = proc () = discard posix.usleep(1_000))
        echo "requester lookup: ", found.how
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

      test "a worker that holds its connection on two descriptors":
        # A Nix 2.36.0 worker is the daemon re-executed in `--stdio` mode
        # with the accepted connection on both stdin and stdout
        # (https://github.com/NixOS/nix/pull/16659). This process plays such
        # a worker: one accepted connection, named by two descriptors (the
        # second a `dup`). It is ONE connection, and its client is found;
        # counted per descriptor it was "2 named client connections" and the
        # lease went to an unknown requester's `interactive` group.
        putEnv("RUNQUOTA_SESSION", "the-worker-own-group")
        let dir = getTempDir() / "rqnixdup" & $getCurrentProcessId()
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
        var client = startProcess(getAppFilename(), env = env)
        let accepted = accept(listener, nil, nil)
        require cint(accepted) >= 0
        let second = posix.dup(cint(accepted))
        require second >= 0
        # As in the case above: no deadline, so the verdict is who was
        # found, never how fast.
        let found = findRequester(getCurrentProcessId(), budgetMillis = -1)
        echo "requester lookup: ", found.how
        check "named client connections" notin found.how
        check found.pid == client.processID
        check found.group == "the-client-group"
        check found.uid == int(getuid())
        client.terminate()
        discard client.waitForExit()
        client.close()
        discard posix.close(second)
        discard posix.close(cint(accepted))
        discard posix.close(cint(listener))

      test "the lookup's budget is honoured, by its own clock":
        # The same connection as above, and a clock that is already past the
        # deadline at the first process the walk examines: the lookup stops
        # there and says why, whatever the host's speed.
        putEnv("RUNQUOTA_SESSION", "the-worker-own-group")
        let dir = getTempDir() / "rqnixbudget" & $getCurrentProcessId()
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
        var client = startProcess(getAppFilename(), env = env)
        let accepted = accept(listener, nil, nil)
        require cint(accepted) >= 0
        let start = getMonoTime()
        var calls = 0
        let found = findRequester(getCurrentProcessId(),
          clock = proc (): MonoTime =
          inc calls
          if calls == 1: start
          else: start + initDuration(milliseconds = RequesterLookupMillis + 1))
        check found.pid == 0
        check found.how == "no client process found within " &
          $RequesterLookupMillis & " ms"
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
      # No group: the requester's interactive group, never the daemon's, and
      # said by name: without one the holder would take the daemon's unit.
      check holderEnv(Requester(uid: 1, gid: 1))["RUNQUOTA_SESSION"] ==
        "interactive"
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
      # A plain number of bytes, as the hook passes it, or a size.
      check parseHoldArgs(["--cpu-milli", "1000", "--memory-bytes",
        "536870912"], options)
      check options.memoryBytes == 536870912'u64
      check parseHoldArgs(["--cpu-milli", "1000", "--memory-bytes",
        "512MiB"], options)
      check options.memoryBytes == 536870912'u64
      check not parseHoldArgs(["--cpu-milli", "1000", "--memory-bytes",
        "lots"], options)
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

  # -------------------------------------------------------------------------
  # Remote builders: which derivations go to `nix __build-remote`
  # -------------------------------------------------------------------------

  proc setting(name, value: string): string =
    wireU64(1) & wireString(name) & wireString(value)

  proc settingsOf(entries: openArray[(string, string)]): HookSettings =
    var wire = ""
    for (name, value) in entries: wire.add(setting(name, value))
    wire.add(wireU64(0))
    readHookSettings(newStringStream(wire))

  proc noBuilder(): string =
    ## The builder must not be needed: the platform already decides.
    raise newException(AssertionDefect, "the builder was read")

  suite "remote builders: the worker's rule":
    test "the platform: system, extra-platforms and builtin builders":
      let s = settingsOf([("system", "x86_64-linux"),
        ("extra-platforms", "i686-linux x86_64-v3-linux"),
        ("system-features", "kvm big-parallel")])
      check s.system == "x86_64-linux"
      check canBuildLocally(s, "x86_64-linux", [], noBuilder)
      check canBuildLocally(s, "i686-linux", [], noBuilder)
      check canBuildLocally(s, "x86_64-v3-linux", ["kvm"], noBuilder)
      check not canBuildLocally(s, "aarch64-linux", [],
        proc (): string = "/bin/sh")
      # `isBuiltin`: a `builtin:` builder runs anywhere, whatever the
      # platform (`builtins.fetchurl` derivations say `system = "builtin"`).
      check canBuildLocally(s, "builtin", [],
        proc (): string = "builtin:fetchurl")
      check canBuildLocally(s, "aarch64-linux", [],
        proc (): string = "builtin:buildenv")
      # A builder that cannot be read keeps the derivation local (the
      # behaviour before remote builders were chained): never offloaded
      # on a guess.
      check canBuildLocally(s, "aarch64-linux", [],
        proc (): string = raise newException(IOError, "unreadable"))

    test "the features: every required one must be the local store's":
      let s = settingsOf([("system", "x86_64-linux"),
        ("system-features", "kvm big-parallel nixos-test")])
      check canBuildLocally(s, "x86_64-linux", ["kvm", "nixos-test"],
        noBuilder)
      check not canBuildLocally(s, "x86_64-linux", ["kvm", "rq-remote"],
        noBuilder)
      check not canBuildLocally(s, "x86_64-linux", ["ca-derivations"],
        noBuilder)

    test "the local store's features follow getDefaultSystemFeatures":
      # `ca-derivations` and `recursive-nix` are added when those
      # experimental features are on (`Store::Config::
      # getDefaultSystemFeatures`).
      let xp = settingsOf([("system", "x86_64-linux"),
        ("system-features", "kvm"),
        ("experimental-features", "nix-command ca-derivations recursive-nix")])
      check canBuildLocally(xp, "x86_64-linux", ["ca-derivations"], noBuilder)
      check canBuildLocally(xp, "x86_64-linux", ["recursive-nix"], noBuilder)
      # The store URI's own `system-features` wins over the setting.
      let uri = settingsOf([("system", "x86_64-linux"),
        ("system-features", "kvm"),
        ("store", "local?system-features=rq-a%20rq-b")])
      check canBuildLocally(uri, "x86_64-linux", ["rq-a", "rq-b"], noBuilder)
      check not canBuildLocally(uri, "x86_64-linux", ["kvm"], noBuilder)

    test "an external builder for the platform makes it local":
      # `findExternalDerivationBuilderIfSupported`: checked before
      # max-jobs and the features.
      let s = settingsOf([("system", "aarch64-darwin"),
        ("max-jobs", "0"),
        ("external-builders",
         """[{"systems":["aarch64-linux"],"program":"/x","args":[]}]""")])
      check s.externalBuilderSystems == @["aarch64-linux"]
      check canBuildLocally(s, "aarch64-linux", ["kvm"], noBuilder)
      check not canBuildLocally(s, "aarch64-darwin", [], noBuilder)

    test "max-jobs = 0 builds nothing locally":
      let s = settingsOf([("system", "x86_64-linux"), ("max-jobs", "0")])
      check not canBuildLocally(s, "x86_64-linux", [], noBuilder)

    test "a setting the preamble does not carry is not judged":
      # The worker always sends every setting; without them the derivation
      # stays local, which is what the hook did before chaining.
      let s = settingsOf([("cores", "2")])
      check canBuildLocally(s, "anything-else", ["anything"], noBuilder)

  var releasedDirty {.global.} = 0
  var releasedTotal {.global.} = 0

  proc checkingRelease(p: pointer; n: int) {.nimcall, raises: [], tags: [].} =
    ## Stands in for the buffer's release: counts any byte left unzeroed.
    let bytes = cast[ptr UncheckedArray[uint8]](p)
    for i in 0 ..< n:
      if bytes[i] != 0:
        inc releasedDirty
        break
    inc releasedTotal
    dealloc(p)

  suite "remote builders: the preamble":
    test "kept verbatim exactly when builders names a machine":
      let wire = setting("access-tokens", "github.com=secret") &
        setting("builders", "ssh-ng://b aarch64-linux") &
        setting("cores", "2") & wireU64(0)
      var preamble = newSecretBuffer()
      let s = readHookSettings(newStringStream(wire & wireString("try")),
        preamble)
      check s.builders == "ssh-ng://b aarch64-linux"
      check s.hasMachines
      check preamble.contents() == wire # every byte, the credential too
      # ...and it is not part of the settings object, which is logged.
      check "secret" notin $s
      preamble.wipe()
      check preamble.len == 0

    test "not kept when builders names no machine":
      let dir = createTempDir("rqnixmachines", "")
      defer: removeDir(dir)
      writeFile(dir / "empty", "# nothing\n\n  ;  \n")
      for builders in ["", " ; ", "# only a comment",
                       "@" & dir / "missing", "@" & dir / "empty"]:
        var preamble = newSecretBuffer()
        let s = readHookSettings(newStringStream(setting("access-tokens", "x") &
          setting("builders", builders) & wireU64(0)), preamble)
        check preamble.len == 0
        check not s.hasMachines
      var preamble = newSecretBuffer()
      discard readHookSettings(newStringStream(setting("access-tokens", "x") &
        wireU64(0)), preamble)
      check preamble.len == 0

    test "a preamble over the bound is not kept, and says so":
      let wire = setting("builders", "x") &
        setting("extra-big", repeat('z', PreambleLimit + 16)) & wireU64(0)
      var preamble = newSecretBuffer()
      let s = readHookSettings(newStringStream(wire), preamble)
      check preamble.len == 0
      check s.preambleTooLarge

    test "growing the buffer zeroes what it gives back":
      releasedDirty = 0
      releasedTotal = 0
      var buffer = newSecretBuffer(release = checkingRelease)
      let chunk = repeat('s', 1000)
      for _ in 0 ..< 200: # 200 kB: several growths
        buffer.add(chunk)
      check buffer.len == 200_000
      check buffer.contents() == repeat('s', 200_000)
      buffer.wipe()
      check releasedTotal >= 2
      check releasedDirty == 0

    test "the signal-time wipe clears the registered buffer":
      var buffer = newSecretBuffer()
      buffer.add("github.com=secret-token")
      buffer.registerForSignals()
      buffer.add(repeat('t', 50_000)) # grows: the registration follows
      wipeRegisteredSecret()
      check buffer.contents() == repeat('\0', buffer.len)
      buffer.wipe()

  suite "remote builders: which builders name machines":
    test "the expansion of build-remote's machine list":
      # `expandBuilderLines` in `src/libstore/machines.cc`: lines, `#`
      # comments, `;`-separated entries, `@file` read and expanded, a
      # missing file skipped.
      let dir = createTempDir("rqnixmachines", "")
      defer: removeDir(dir)
      writeFile(dir / "one", "# a builder\nssh-ng://b aarch64-linux\n")
      writeFile(dir / "nested", "@" & dir / "one" & "\n")
      writeFile(dir / "blank", "\n#x\n ; ;\n")
      check buildersHaveMachines("ssh-ng://b aarch64-linux")
      check buildersHaveMachines("@" & dir / "one")
      check buildersHaveMachines("@" & dir / "nested")
      check buildersHaveMachines("@" & dir / "missing; ssh://c x86_64-linux")
      check not buildersHaveMachines("")
      check not buildersHaveMachines("@" & dir / "missing")
      check not buildersHaveMachines("@" & dir / "blank")
      check not buildersHaveMachines("# ssh-ng://b aarch64-linux")
      # What cannot be read (other than a missing file) is not judged: the
      # child would fail on it, and says so itself.
      check buildersHaveMachines("@" & dir)
      # A file that names itself would recurse forever in Nix; bounded here.
      writeFile(dir / "self", "@" & dir / "self" & "\n")
      check buildersHaveMachines("@" & dir / "self")

  suite "remote builders: settings over their bound":
    test "an extra-platforms or external-builders that cannot be read keeps the platform unjudged":
      let longPlatforms = settingsOf([("system", "x86_64-linux"),
        ("extra-platforms", repeat("p-linux ", 1000))])
      check longPlatforms.platformUnknown
      check canBuildLocally(longPlatforms, "aarch64-linux", [], noBuilder)
      let badExternal = settingsOf([("system", "x86_64-linux"),
        ("external-builders", "not json")])
      check badExternal.platformUnknown
      check canBuildLocally(badExternal, "aarch64-linux", [], noBuilder)
      let longExternal = settingsOf([("system", "x86_64-linux"),
        ("external-builders", "[" & repeat(" ", ExternalBuildersLimit) & "]")])
      check longExternal.platformUnknown
      # Features are still judged.
      let s = settingsOf([("system", "x86_64-linux"),
        ("extra-platforms", repeat("p-linux ", 1000)),
        ("system-features", "kvm")])
      check not canBuildLocally(s, "aarch64-linux", ["rq-x"], noBuilder)

    test "builder-rpc-v0 with dynamic derivations (Nix 2.36.0)":
      let s = settingsOf([("system", "x86_64-linux"),
        ("system-features", "kvm"),
        ("experimental-features", "nix-command dynamic-derivations")])
      check canBuildLocally(s, "x86_64-linux", ["builder-rpc-v0"], noBuilder)
      let without = settingsOf([("system", "x86_64-linux"),
        ("system-features", "kvm")])
      check not canBuildLocally(without, "x86_64-linux", ["builder-rpc-v0"],
        noBuilder)

  var closeRangeCalls {.global.} = 0

  proc failingCloseRange(first, last: cuint): cint {.nimcall.} = -1

  proc failingSecondCloseRange(first, last: cuint): cint {.nimcall.} =
    ## The first call really closes (where the kernel has close_range),
    ## the second fails.
    inc closeRangeCalls
    if closeRangeCalls == 2: return -1
    when defined(linux): closeRangeForTests(first, last)
    else: -1

  proc openAfterClosing(keep: seq[cint];
                        closeRange: CloseRangeOp): string =
    ## In a forked child: descriptors 3..19 open (on /dev/null) and 20 a
    ## pipe to this process; `closeAllFdsBut(keep & 20)`; then which of
    ## 3..20 are still open, written to the pipe.
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    let pid = fork()
    if pid == 0:
      discard dup2(fds[1], 20)
      let null = posix.open("/dev/null", O_RDWR)
      for fd in 3 .. 19:
        if cint(fd) != null: discard dup2(null, cint(fd))
      var all = keep
      all.add(20)
      closeAllFdsBut(all, closeRange)
      var open = ""
      for fd in 3 .. 20:
        if fcntl(cint(fd), F_GETFD) >= 0:
          open.add($fd & ",")
      discard posix.write(20, cstring(open), open.len)
      exitnow(0)
    discard posix.close(fds[1])
    var text = newString(256)
    let got = posix.read(fds[0], addr text[0], text.len)
    discard posix.close(fds[0])
    var status: cint
    discard waitpid(pid, status, 0)
    text[0 ..< max(0, got)]

  suite "remote builders: the child's descriptors":
    test "every descriptor not kept is closed, close_range or not":
      check openAfterClosing(@[cint(5), 9], nil) == "5,9,20,"
      check openAfterClosing(@[cint(5), 9], failingCloseRange) == "5,9,20,"
      closeRangeCalls = 0
      check openAfterClosing(@[cint(5), 9], failingSecondCloseRange) ==
        "5,9,20,"

  suite "remote builders: the try relayed":
    test "a try is read with its platform and features, and re-encoded":
      let wire = wireString("try") & wireU64(1) & wireString("aarch64-linux") &
        wireString("/nix/store/abc-x.drv") & wireStrings(["kvm", "big"])
      var request: TryRequest
      check readTry(newStringStream(wire), request)
      check request.platform == "aarch64-linux"
      check request.features == @["kvm", "big"]
      check request.relayable
      check tryWire(request) == wire

    test "a try with a field over its bound is not relayable":
      let wire = wireString("try") & wireU64(1) &
        wireString(repeat('p', 4096)) & wireString("/nix/store/abc-x.drv") &
        wireStrings([])
      var request: TryRequest
      check readTry(newStringStream(wire), request)
      check not request.relayable

  suite "remote builders: the derivation's builder":
    test "the fifth field of the ATerm":
      check drvBuilder("Derive([(\"out\",\"/nix/store/o-x\",\"\",\"\")]," &
        "[(\"/nix/store/d-y.drv\",[\"out\"])],[\"/nix/store/s-z\"]," &
        "\"x86_64-linux\",\"/bin/sh\",[\"-c\",\"x\"],[(\"a\",\"b\")])") ==
        "/bin/sh"
      check drvBuilder("Derive([(\"out\",\"\",\"r:sha256\",\"\")],[],[]," &
        "\"builtin\",\"builtin:fetchurl\",[],[])") == "builtin:fetchurl"
      # Dynamic-derivation inputs nest their output lists.
      check drvBuilder("DrvWithVersion(\"xp-dyn-drv\",[(\"out\",\"\",\"\",\"\")]," &
        "[(\"/nix/store/d-y.drv\",([\"out\"],[(\"o\",([\"a\"],[]))]))],[]," &
        "\"x86_64-linux\",\"builtin:x\",[],[])") == "builtin:x"
      expect ValueError:
        discard drvBuilder("Derive([],[],[],\"x86_64-linux\"")

  suite "remote builders: the program":
    test "NIX_BIN_DIR, then the daemon's own executable, then PATH":
      let dir = createTempDir("rqnixbin", "")
      defer: removeDir(dir)
      createDir(dir / "bin")
      writeFile(dir / "bin" / "nix", "#!/bin/sh\n")
      setFilePermissions(dir / "bin" / "nix", {fpUserRead, fpUserExec})
      writeFile(dir / "daemon-nix", "#!/bin/sh\n")
      setFilePermissions(dir / "daemon-nix", {fpUserRead, fpUserExec})
      writeFile(dir / "path-nix", "#!/bin/sh\n")
      setFilePermissions(dir / "path-nix", {fpUserRead, fpUserExec})
      writeFile(dir / "not-executable", "")
      check remoteProgramFrom(dir / "bin", dir / "daemon-nix",
        dir / "path-nix") == dir / "bin" / "nix"
      check remoteProgramFrom("", dir / "daemon-nix", dir / "path-nix") ==
        dir / "daemon-nix"
      check remoteProgramFrom("", "", dir / "path-nix") == dir / "path-nix"
      # A deleted executable (`/proc/<pid>/exe` of an upgraded daemon) or
      # one that is not a regular executable file is passed over.
      check remoteProgramFrom("", dir / "daemon-nix (deleted)",
        dir / "path-nix") == dir / "path-nix"
      check remoteProgramFrom("", dir / "not-executable", "") == ""
      check remoteProgramFrom("", dir, "") == ""
      # NIX_BIN_DIR names a directory; Nix uses it unconditionally, so a
      # NIX_BIN_DIR without a usable `nix` finds nothing (as Nix's own
      # default hook would fail to start).
      check remoteProgramFrom(dir / "nothing", dir / "daemon-nix", "") == ""

    test "the daemon's own executable is the worker's":
      # This process stands in for the worker: its executable is this test.
      let exe = workerExecutable(getCurrentProcessId())
      check exe.len > 0 and sameFile(exe, getAppFilename())

  # -------------------------------------------------------------------------
  # Review round 2
  # -------------------------------------------------------------------------

  type
    WipingStream = ref object of Stream
      ## Reads through `inner`, and calls `wipeRegisteredSecret` (what the
      ## SIGTERM handler calls) once `after` bytes have been read: a signal
      ## arriving while the preamble is still being read.
      inner: Stream
      read: int
      after: int
      fired: bool

  proc wipingReadData(s: Stream; buffer: pointer; bufLen: int): int {.
      nimcall, raises: [Defect, IOError, OSError], tags: [ReadIOEffect],
      gcsafe.} =
    let stream = WipingStream(s)
    result = stream.inner.readData(buffer, bufLen)
    stream.read += max(0, result)
    if not stream.fired and stream.read >= stream.after:
      stream.fired = true
      wipeRegisteredSecret()

  suite "remote builders: review round 2":
    test "a SIGTERM while the preamble is read wipes what was captured":
      let wire = setting("access-tokens", "github.com=secret-token") &
        setting("builders", "ssh-ng://b aarch64-linux") & wireU64(0)
      # The wipe fires right after the 8-byte flag that follows the first
      # setting (8 + 8 + 16 + 8 + 24 = 64 bytes, the credential in them).
      let stream = WipingStream(inner: newStringStream(wire), after: 72)
      stream.readDataImpl = wipingReadData
      var preamble = newSecretBuffer()
      discard readHookSettings(stream, preamble)
      check stream.fired
      # What was read before the wipe is zeros now; what came after is not.
      let kept = preamble.contents()
      check kept.len == wire.len
      check "secret-token" notin kept
      check kept[0 ..< 64] == repeat('\0', 64)
      preamble.wipe()

    test "builders are read with Nix's own separators and trim":
      let dir = createTempDir("rqnixmachines", "")
      defer: removeDir(dir)
      writeFile(dir / "one", "ssh-ng://b aarch64-linux\n")
      # `trim` after the `@` (" \n\r\t", `src/libutil/util.cc`).
      check buildersHaveMachines("@ " & dir / "one")
      check buildersHaveMachines("@\t" & dir / "one" & " ")
      # A vertical tab or form feed is not whitespace to Nix: an entry of
      # one is an entry (a machine Nix would then fail to parse).
      check buildersHaveMachines("\v")
      check buildersHaveMachines("\f")
      var preamble = newSecretBuffer()
      let s = readHookSettings(newStringStream(setting("builders", "\v") &
        wireU64(0)), preamble)
      check s.hasMachines
      preamble.wipe()

    test "builders over their bound name machines":
      var preamble = newSecretBuffer()
      let wire = setting("builders", repeat("ssh-ng://b x86_64-linux;", 300)) &
        wireU64(0)
      let s = readHookSettings(newStringStream(wire), preamble)
      check s.hasMachines
      check preamble.contents() == wire
      preamble.wipe()

    test "set settings are split on Nix's separators only":
      # `tokenizeString` with " \t\n\r" (`BaseSetting<StringSet>::parse`):
      # "kvm\vfoo" is one feature, not "kvm" and "foo".
      let s = settingsOf([("system", "x86_64-linux"),
        ("system-features", "kvm\vfoo big-parallel"),
        ("extra-platforms", "i686-linux\vx")])
      check not canBuildLocally(s, "x86_64-linux", ["foo"], noBuilder)
      check canBuildLocally(s, "x86_64-linux", ["kvm\vfoo"], noBuilder)
      check not canBuildLocally(s, "x", [], proc (): string = "/bin/sh")

  var RlimInfinityT {.importc: "RLIM_INFINITY",
    header: "<sys/resource.h>".}: typeof(RLimit().rlim_max)

  proc failingLister(fds: var seq[cint]): bool {.nimcall.} = false

  proc highFdClosed(closeRange: CloseRangeOp; lister: FdListOp): string =
    ## In a forked child: the soft descriptor limit raised so that a
    ## descriptor above 65536 can exist, one opened there, then
    ## `closeAllFdsBut([20])`; whether it is still open, written to fd 20.
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    let pid = fork()
    if pid == 0:
      discard dup2(fds[1], 20)
      var limit: RLimit
      discard getrlimit(RLIMIT_NOFILE, limit)
      let want = 100_000
      if limit.rlim_max != RlimInfinityT and int(limit.rlim_max) <= 70_001:
        discard posix.write(20, cstring("nolimit"), 7)
        exitnow(0)
      limit.rlim_cur = typeof(limit.rlim_cur)(
        if limit.rlim_max == RlimInfinityT: want
        else: min(want, int(limit.rlim_max)))
      if setrlimit(RLIMIT_NOFILE, limit) != 0:
        discard posix.write(20, cstring("nolimit"), 7)
        exitnow(0)
      let null = posix.open("/dev/null", O_RDWR)
      discard dup2(null, 70_000)
      closeAllFdsBut([cint(20)], closeRange, lister)
      let answer = if fcntl(70_000, F_GETFD) >= 0: "open" else: "closed"
      discard posix.write(20, cstring(answer), answer.len)
      exitnow(0)
    discard posix.close(fds[1])
    var text = newString(64)
    let got = posix.read(fds[0], addr text[0], text.len)
    discard posix.close(fds[0])
    var status: cint
    discard waitpid(pid, status, 0)
    text[0 ..< max(0, got)]

  suite "remote builders: descriptors past 65536":
    test "a descriptor above 65536 is closed, listed or not":
      # The fallback when close_range fails lists the open descriptors
      # (`/proc/self/fd`, `PROC_PIDLISTFDS`); when that fails too, it closes
      # up to the hard descriptor limit.
      let listed = highFdClosed(failingCloseRange, nil)
      if listed == "nolimit":
        skipBecause("the hard descriptor limit allows no descriptor above 65536 on this host")
      else:
        check listed == "closed"
        check highFdClosed(failingCloseRange, failingLister) == "closed"

  # -------------------------------------------------------------------------
  # Review round 3
  # -------------------------------------------------------------------------

  suite "remote builders: the unclaimed time and its extension":
    test "a claim, a timeout, and extensions that stop at the ceiling":
      var now = 0'i64
      let clock = proc (): int64 = now
      # No line at all: the grant goes back at the unclaimed time.
      let quiet = waitForClaim(
        proc (waitMillis: int; line: var string): int =
        now += waitMillis
        0,
        unclaimedMillis = 3000, extensionMillis = 300_000, clock = clock)
      check quiet.answer == 0
      check now == 3000
      # A claim is returned as it comes.
      now = 0
      let claimed = waitForClaim(
        proc (waitMillis: int; line: var string): int =
        now += 100
        line = "claim 42\t/nix/store/x.lock"
        1,
        unclaimedMillis = 3000, extensionMillis = 300_000, clock = clock)
      check claimed.answer == 1
      check claimed.line == "claim 42\t/nix/store/x.lock"
      # `extend` every second, for ever: the grant still goes back, at the
      # unclaimed time plus the extension and no later. (Without the
      # ceiling the extensions would go on until the script ends: answer
      # -1, far past it.)
      now = 0
      var calls = 0
      let extended = waitForClaim(
        proc (waitMillis: int; line: var string): int =
        inc calls
        if calls > 1_000_000: return -1
        if waitMillis < 1000:
          now += waitMillis
          return 0
        now += 1000
        line = "extend"
        1,
        unclaimedMillis = 3000, extensionMillis = 300_000, clock = clock)
      check extended.answer == 0
      # Exactly the unclaimed time plus the extension (fails when the
      # ceiling drops the unclaimed time: it would end at 300 000).
      check now == 303_000
      # Five `extend`s a second apart, then silence: the grant goes back
      # one unclaimed time after the LAST `extend` (5 000 + 3 000), not
      # after the extensions are added up on the old deadline.
      now = 0
      var sent = 0
      let stopped = waitForClaim(
        proc (waitMillis: int; line: var string): int =
        if sent < 5:
          inc sent
          now += 1000
          line = "extend"
          return 1
        now += waitMillis
        0,
        unclaimedMillis = 3000, extensionMillis = 300_000, clock = clock)
      check stopped.answer == 0
      check now == 8000

  when defined(linux):
    proc kernelCeiling(): int =
      parseInt(readFile("/proc/sys/fs/nr_open").strip())
  elif defined(macosx):
    proc sysctlbynameT(name: cstring; oldp: pointer; oldlenp: ptr csize_t;
                       newp: pointer; newlen: csize_t): cint {.
      importc: "sysctlbyname", header: "<sys/sysctl.h>".}
    proc kernelCeiling(): int =
      var value: cint
      var size = csize_t(sizeof(value))
      doAssert sysctlbynameT("kern.maxfilesperproc", addr value, addr size,
        nil, 0) == 0
      int(value)

  suite "remote builders: the descriptor ceiling":
    test "the ceiling is the hard limit, capped at the kernel's own":
      # In a forked child: a hard limit above the kernel's per-process
      # ceiling (darwin allows one: lowering an unlimited hard limit to
      # 10^7, above `kern.maxfilesperproc`) must not raise the ceiling past
      # what the kernel lets a process have.
      var fds: array[2, cint]
      doAssert pipe(fds) == 0
      let pid = fork()
      if pid == 0:
        var limit: RLimit
        discard getrlimit(RLIMIT_NOFILE, limit)
        if limit.rlim_max == RlimInfinityT:
          limit.rlim_max = typeof(limit.rlim_max)(10_000_000)
          if limit.rlim_cur == RlimInfinityT or
              int(limit.rlim_cur) > 10_000_000:
            limit.rlim_cur = limit.rlim_max
          discard setrlimit(RLIMIT_NOFILE, limit)
        let answer = $descriptorCeiling() & " " & $kernelCeiling()
        discard posix.write(fds[1], cstring(answer), answer.len)
        exitnow(0)
      discard posix.close(fds[1])
      var text = newString(64)
      let got = posix.read(fds[0], addr text[0], text.len)
      discard posix.close(fds[0])
      var status: cint
      discard waitpid(pid, status, 0)
      let parts = text[0 ..< max(0, got)].splitWhitespace()
      check parts.len == 2
      if parts.len == 2:
        check parseInt(parts[0]) <= parseInt(parts[1])
        check parseInt(parts[0]) > 0

  when defined(macosx):
    import runquota_cli_support/nix_hook_darwin

    suite "remote builders: darwin's descriptor list":
      test "a list too long to hold is a failure, never a truncated success":
        # More than 65536 descriptors open (in a forked child, with the soft
        # limit raised): `listFds` must list them all, or say it could not.
        var fds: array[2, cint]
        doAssert pipe(fds) == 0
        let pid = fork()
        if pid == 0:
          var limit: RLimit
          discard getrlimit(RLIMIT_NOFILE, limit)
          limit.rlim_cur = typeof(limit.rlim_cur)(100_000)
          if setrlimit(RLIMIT_NOFILE, limit) != 0:
            discard posix.write(fds[1], cstring("nolimit"), 7)
            exitnow(0)
          let null = posix.open("/dev/null", O_RDWR)
          var opened = 0
          for fd in 3 ..< 70_010:
            if cint(fd) != fds[1] and cint(fd) != null:
              if dup2(null, cint(fd)) >= 0: inc opened
          var ok = false
          let listed = listFds(getpid(), ok)
          var open = 0
          for fd in 0 ..< 70_100:
            if fcntl(cint(fd), F_GETFD) >= 0: inc open
          let answer = $ok & " " & $listed.len & " " & $open
          discard posix.write(fds[1], cstring(answer), answer.len)
          exitnow(0)
        discard posix.close(fds[1])
        var text = newString(64)
        let got = posix.read(fds[0], addr text[0], text.len)
        discard posix.close(fds[0])
        var status: cint
        discard waitpid(pid, status, 0)
        let parts = text[0 ..< max(0, got)].splitWhitespace()
        check parts.len == 3
        if parts.len == 3:
          checkpoint(text[0 ..< max(0, got)])
          check parts[0] == "false" or parts[1] == parts[2]

  # -------------------------------------------------------------------------
  # Review round 4
  # -------------------------------------------------------------------------

  proc holderHighFdClosed(): string =
    ## In a forked child: a descriptor at 70000 (the soft limit raised),
    ## then the holder's own `closeInheritedFds` with close_range and the
    ## listing both failing; whether 70000 is still open, written to fd 20.
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    let pid = fork()
    if pid == 0:
      discard dup2(fds[1], 20)
      var limit: RLimit
      discard getrlimit(RLIMIT_NOFILE, limit)
      if limit.rlim_max != RlimInfinityT and int(limit.rlim_max) <= 70_001:
        discard posix.write(20, cstring("nolimit"), 7)
        exitnow(0)
      limit.rlim_cur = typeof(limit.rlim_cur)(
        if limit.rlim_max == RlimInfinityT: 100_000
        else: min(100_000, int(limit.rlim_max)))
      if setrlimit(RLIMIT_NOFILE, limit) != 0:
        discard posix.write(20, cstring("nolimit"), 7)
        exitnow(0)
      let null = posix.open("/dev/null", O_RDWR)
      discard dup2(null, 70_000)
      # Everything past 2 goes, the reporting pipe included, so the answer
      # is the exit status: 0 closed, 1 still open.
      closeInheritedFds(failingCloseRange, failingLister)
      exitnow(if fcntl(70_000, F_GETFD) >= 0: 1 else: 0)
    discard posix.close(fds[1])
    var text = newString(16)
    let got = posix.read(fds[0], addr text[0], text.len)
    discard posix.close(fds[0])
    var status: cint
    discard waitpid(pid, status, 0)
    if got > 0: return text[0 ..< got]
    if WIFEXITED(status) and WEXITSTATUS(status) == 0: "closed" else: "open"

  suite "remote builders: the holder's descriptors past 65536":
    test "closeInheritedFds closes a descriptor above 65536 when listing fails":
      let answer = holderHighFdClosed()
      if answer == "nolimit":
        skipBecause("the hard descriptor limit allows no descriptor above 65536 on this host")
      else:
        check answer == "closed"

  when defined(macosx):
    suite "remote builders: darwin's descriptor list, its refusals":
      test "too little room on either side is reported as not read":
        var ok = true
        let all = listFdsForTests(getpid(), 1 shl 16, 0, ok)
        check ok
        check all.len >= 3
        # Fewer entries of room than descriptors: refused, not truncated.
        discard listFdsForTests(getpid(), 2, 0, ok)
        check not ok
        # A kernel answer filled to its room may have been cut short.
        discard listFdsForTests(getpid(), 1 shl 16, 2, ok)
        check not ok

  # -------------------------------------------------------------------------
  # The holder handoff: who may take part, and where
  # -------------------------------------------------------------------------

  suite "the holder handoff: peers and directory":
    test "a peer must be another process of this user, a child of the same worker":
      let start = "12345"
      check handoffPeerProblem(peerPid = 20, peerUid = 0, peerParent = 7,
        peerParentStart = start, myPid = 10, myUid = 0, workerPid = 7,
        workerStart = start) == ""
      # Another uid (a local user on a Linux abstract name).
      check "uid 1000" in handoffPeerProblem(20, 1000, 7, start, 10, 0, 7,
        start)
      # Not a child of this worker: another worker's hook, or an impostor
      # reparented to init.
      check "not a child" in handoffPeerProblem(20, 0, 1, "1", 10, 0, 7,
        start)
      # The worker's pid, but another start time: the worker is gone and
      # its pid reused.
      check "not a child" in handoffPeerProblem(20, 0, 7, "99999", 10, 0, 7,
        start)
      # Itself.
      check handoffPeerProblem(10, 0, 7, start, 10, 0, 7, start) != ""
      # The worker's start time unknown: never trusted.
      check handoffPeerProblem(20, 0, 7, "", 10, 0, 7, "") != ""

    test "the handoff directory must be this user's alone":
      let dir = createTempDir("rqhandoff", "")
      defer: removeDir(dir)
      let good = dir / "good"
      check handoffDirProblem(good, create = true) == ""
      var info: Stat
      check stat(good.cstring, info) == 0
      check (int(info.st_mode) and 0o777) == 0o700
      let open = dir / "open"
      createDir(open)
      setFilePermissions(open, {fpUserRead, fpUserWrite, fpUserExec,
        fpGroupRead, fpGroupExec})
      check "open to others" in handoffDirProblem(open, create = false)
      createSymlink(good, dir / "link")
      check "not a directory" in handoffDirProblem(dir / "link",
        create = false)
      check handoffDirProblem(dir / "missing", create = false) != ""

    test "the name is the worker's":
      # A socket file in the handoff directory, on both platforms (Linux
      # used an abstract name until review).
      check handoffName(42, "777", "/d") == "/d/42-777.sock"

    test "stale cleanup removes only what is proven gone":
      # A failed read of a live process's start time proves nothing: its
      # files stay. Removed: a pid with no process (ESRCH), and a live pid
      # whose start time is read and differs (the pid was reused). The
      # reader is the seam: it fails for every pid here, except where a
      # start time is given.
      let dir = createTempDir("rqstale", "")
      defer: removeDir(dir)
      let me = getCurrentProcessId()
      writeFile(dir / ($me & "-1.sock"), "") # live, read fails
      writeFile(dir / ($me & "-1.sock.lock"), "")
      writeFile(dir / "1-1.sock", "") # pid 1: EPERM, live
      writeFile(dir / "999999-1.sock", "") # no such process
      writeFile(dir / "999999-1.sock.lock", "")
      removeStaleHandoffs(dir, proc (pid: int): string = "")
      check fileExists(dir / ($me & "-1.sock"))
      check fileExists(dir / ($me & "-1.sock.lock"))
      check fileExists(dir / "1-1.sock")
      check not fileExists(dir / "999999-1.sock")
      check not fileExists(dir / "999999-1.sock.lock")
      # Read, and different: removed.
      removeStaleHandoffs(dir, proc (pid: int): string = "2")
      check not fileExists(dir / ($me & "-1.sock"))
      check not fileExists(dir / ($me & "-1.sock.lock"))
