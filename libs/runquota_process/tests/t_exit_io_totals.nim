## The storage bytes a launcher reports for a tree: what the tree wrote is
## in the completion's `io`, in bytes, for a root whose waited-for child did
## the writing. EVERY completion carries them, whatever `sizing-data` says
## (reprobuild-pm Build-Engine-And-Scheduler.md, § Resource Vectors, "I/O in
## the totals and the shape"): they come from the wait the launcher performs
## anyway, so they cost nothing to take.
##
## THE PROPERTY, AND THE LAUNCHER IT IS ABOUT. A launcher that is NOT ROOT
## must get this figure on Linux. Once a task has exited, Linux shows its
## `/proc/<pid>` files as owned by root, and `io` is mode 0400, so the
## task's own parent is refused the read (EACCES; measured on Linux 6.18).
## That file is where the launcher used to read the figure, so every
## execution's `io_write_bytes` was NULL (reprobuild-pm
## `issues/2026-11-18-runquota-cannot-read-an-exited-roots-proc-io-so-linux-write-bytes-are-never-measured.md`).
## The launcher now takes the figure from the `wait4` that reaps the root
## (`ru_inblock` / `ru_oublock`, 512-byte units), which has no access check.
##
## Falsifying mutations:
## * reading the exited root's `/proc/<pid>/io` instead: `io.known` is false
##   for a launcher that is not root. ROOT CAN READ THAT FILE, so a run as
##   root cannot tell the two routes apart; the case says so in its output
##   when it runs as root, and the suite is normally run by an ordinary
##   user;
## * dropping the `* 512`: the figure is 512 times too small and fails the
##   lower bound;
## * reporting them only under `sizing-data` (as before 2026-12-01): fails
##   the case with the switch off;
## * Windows: dropping the Job Object's `IoInfo` (as before 2026-12-01):
##   `io.known` is false.
##
## On macOS the figure is the root's own bytes (no reaped-children share),
## so the root is the writer itself there.
##
## NO MOCKS: the real launcher, real children (this binary re-executed),
## real writes that are fsynced, the kernel's own accounting. The counters
## count bytes sent to storage, so the file must be on a disk-backed
## filesystem: `RUNQUOTA_TEST_DISK_DIR`, else the working directory. On
## tmpfs the case fails, naming the directory, rather than skips.
import std/[os, strutils, unittest]

import runquota_process

const
  WriteMiB = 8
  WriteArgument = "--write-synced"
  WriteSlowArgument = "--write-synced-slow"
  MiB = 1024'u64 * 1024'u64

when defined(linux) or defined(macosx):
  import std/posix

  proc writeSynced(path: string; mib: int) =
    let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
    doAssert fd >= 0, "cannot create " & path
    var chunk = newSeq[byte](1024 * 1024)
    for i in 0 ..< chunk.len:
      chunk[i] = byte(i and 0xff)
    for _ in 0 ..< mib:
      var done = 0
      while done < chunk.len:
        let n = posix.write(fd, addr chunk[done], chunk.len - done)
        doAssert n > 0, "write failed"
        done += n
    doAssert fsync(fd) == 0, "fsync failed"
    discard posix.close(fd)

  if paramCount() == 3 and paramStr(1) == WriteArgument:
    writeSynced(paramStr(2), parseInt(paramStr(3)))
    quit(0)
  if paramCount() == 3 and paramStr(1) == WriteSlowArgument:
    # Write, then stay alive past the profile's first interval, so the
    # series takes a reading of the live tree before the reap.
    writeSynced(paramStr(2), parseInt(paramStr(3)))
    sleep(1600)
    quit(0)

  proc runWriter(target: string; mode = WriteArgument): ProcessCompletion =
    let writer = quoteShell(getAppFilename()) & " " & mode & " " &
      quoteShell(target) & " " & $WriteMiB
    # Linux: the writer is a CHILD of the root shell, which waits for it
    # (the `; exit 0` keeps the shell from exec'ing it in place). macOS has
    # no reaped-children share, so the root is the writer.
    let script =
      when defined(linux): writer & "; exit 0" else: "exec " & writer
    var child = launchProcess(commandSpec(["/bin/sh", "-c", script]))
    result = child.waitForCompletion(60_000)
    child.close()

  when defined(linux):
    proc statfs(path: cstring; buf: pointer): cint {.importc: "statfs",
      header: "<sys/vfs.h>".}

  proc onTmpfs(dir: string): bool =
    ## tmpfs sends nothing to storage, so the kernel counts no bytes there.
    when defined(linux):
      const tmpfsMagic = 0x01021994'u64
      # `struct statfs` starts with `f_type` (a long) on Linux.
      var fs: array[128, int64]
      statfs(dir.cstring, addr fs[0]) == 0 and uint64(fs[0]) == tmpfsMagic
    else:
      false

  suite "exit io totals":
    let dir = getEnv("RUNQUOTA_TEST_DISK_DIR", getCurrentDir())
    let target = dir / ("rq-exit-io-" & $getCurrentProcessId())
    let measurementBefore = getEnv("RUNQUOTA_MEASUREMENT")
    let measurementWasSet = existsEnv("RUNQUOTA_MEASUREMENT")

    teardown:
      if measurementWasSet:
        putEnv("RUNQUOTA_MEASUREMENT", measurementBefore)
      else:
        delEnv("RUNQUOTA_MEASUREMENT")

    test "sizing-data: a waited-for child's writes are in the root's totals":
      require(not onTmpfs(dir))  # set RUNQUOTA_TEST_DISK_DIR to a disk
      if getuid() == Uid(0):
        echo "    NOTE: running as root, which can also read an exited ",
          "child's /proc io; this run does not tell the two routes apart"
      putEnv("RUNQUOTA_MEASUREMENT", "sizing-data=on")
      defer: removeFile(target)
      let completion = runWriter(target)
      check completion.exited
      check completion.exitCode == 0
      checkpoint "launcher uid " & $getuid() & ", io known " &
        $completion.io.known & ", written " & $completion.io.writeBytes &
        ", read " & $completion.io.readBytes
      check completion.io.known
      let written = uint64(WriteMiB) * MiB
      # At least what was written and fsynced; the shell and the runtime add
      # a little, never a multiple.
      check completion.io.writeBytes >= written
      check completion.io.writeBytes < written * 2'u64

    test "every finish carries them: sizing-data off, io totals known":
      require(not onTmpfs(dir))
      putEnv("RUNQUOTA_MEASUREMENT", "all=off")
      defer: removeFile(target)
      let completion = runWriter(target)
      check completion.exited
      check completion.exitCode == 0
      check completion.io.known
      check completion.io.writeBytes >= uint64(WriteMiB) * MiB

  suite "the I/O series (io-series)":
    # Build-Engine-And-Scheduler.md, "I/O in the totals and the shape": the
    # profile's parallel I/O series, read at the profile cadence from the
    # live tree (Linux `/proc/<pid>/io`, macOS `proc_pid_rusage`).
    # Mutations: not reading the members' I/O in the tree walk leaves the
    # series empty; reading it without the switch fails the control.
    let dir = getEnv("RUNQUOTA_TEST_DISK_DIR", getCurrentDir())
    let target = dir / ("rq-io-series-" & $getCurrentProcessId())
    let measurementBefore = getEnv("RUNQUOTA_MEASUREMENT")
    let measurementWasSet = existsEnv("RUNQUOTA_MEASUREMENT")

    teardown:
      if measurementWasSet:
        putEnv("RUNQUOTA_MEASUREMENT", measurementBefore)
      else:
        delEnv("RUNQUOTA_MEASUREMENT")

    test "with io-series on, the series accounts for what the tree wrote":
      require(not onTmpfs(dir))
      putEnv("RUNQUOTA_MEASUREMENT", "all=off,io-series=on")
      defer: removeFile(target)
      let completion = runWriter(target, WriteSlowArgument)
      check completion.exited
      check completion.exitCode == 0
      let io = completion.ioProfile
      var sumKiB = 0'u64
      for value in io.samplesKiB:
        sumKiB += uint64(value)
      checkpoint "series " & $io.samplesKiB & " every " & $io.intervalMillis &
        " ms, wait known " & $io.waitKnown & " " & $io.waitMicros & " us"
      check io.present
      check io.intervalMillis == 1000'u32
      check sumKiB * 1024'u64 >= uint64(WriteMiB) * MiB
      # The CPU profile is not taken: only the series was asked for.
      check not completion.cpuProfile.present
      when defined(linux):
        # The wait is a measurement only where the kernel counts it.
        let delayacct = (try: readFile("/proc/sys/kernel/task_delayacct").
          strip() == "1" except IOError: false)
        check io.waitKnown == delayacct
      else:
        check not io.waitKnown

    test "with io-series off, no series":
      require(not onTmpfs(dir))
      putEnv("RUNQUOTA_MEASUREMENT", "all=off,profiles=on")
      defer: removeFile(target)
      let completion = runWriter(target, WriteSlowArgument)
      check completion.exited
      check completion.cpuProfile.present
      check not completion.ioProfile.present
      check not completion.ioProfile.waitKnown

when defined(windows):
  import std/winlean

  proc flushFileBuffers(h: Handle): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "FlushFileBuffers".}

  if paramCount() == 3 and paramStr(1) in [WriteArgument, WriteSlowArgument]:
    var f = open(paramStr(2), fmWrite)
    var chunk = newString(1024 * 1024)
    for _ in 0 ..< parseInt(paramStr(3)):
      f.write(chunk)
    f.flushFile()
    # The OS HANDLE, from the standard library: `getFileHandle` is the C
    # runtime's descriptor, and since Nim 2.2.8 it is typed `FileHandle`
    # (`int` on Windows), which no longer matches `winlean.get_osfhandle`'s
    # `cint`. `getOsFileHandle` returns the HANDLE itself on every 2.2.x.
    discard flushFileBuffers(Handle(getOsFileHandle(f)))
    f.close()
    if paramStr(1) == WriteSlowArgument:
      sleep(1600)
    quit(0)

  suite "exit io totals (Windows)":
    let dir = getEnv("RUNQUOTA_TEST_DISK_DIR", getCurrentDir())
    let target = dir / ("rq-exit-io-" & $getCurrentProcessId())

    test "the Job Object counts a grandchild's writes, sizing-data off":
      # `cmd /c` starts the writer as a child: the Job Object accounts the
      # whole tree, so the writer's bytes are in the totals although the
      # root did not write them.
      putEnv("RUNQUOTA_MEASUREMENT", "all=off")
      defer: removeFile(target)
      var child = launchProcess(commandSpec(["cmd.exe", "/c",
        getAppFilename(), WriteArgument, target, $WriteMiB]))
      let completion = child.waitForCompletion(60_000)
      child.close()
      check completion.exited
      check completion.exitCode == 0
      checkpoint "io known " & $completion.io.known & ", written " &
        $completion.io.writeBytes
      check completion.io.known
      # `WriteTransferCount` counts every byte the tree passed to WriteFile,
      # the file's and the console's: at least what was written.
      check completion.io.writeBytes >= uint64(WriteMiB) * MiB

    test "io-series: the Job Object's counts per interval":
      putEnv("RUNQUOTA_MEASUREMENT", "all=off,io-series=on")
      defer: removeFile(target)
      var child = launchProcess(commandSpec(["cmd.exe", "/c",
        getAppFilename(), WriteSlowArgument, target, $WriteMiB]))
      let completion = child.waitForCompletion(60_000)
      child.close()
      check completion.exitCode == 0
      let io = completion.ioProfile
      var sumKiB = 0'u64
      for value in io.samplesKiB:
        sumKiB += uint64(value)
      checkpoint "series " & $io.samplesKiB & " every " & $io.intervalMillis
      check io.present
      check sumKiB * 1024'u64 >= uint64(WriteMiB) * MiB
      check not io.waitKnown
      check not completion.cpuProfile.present

suite "cgroup io.stat":

  test "rbytes and wbytes are summed over the devices":
    let text = "259:0 rbytes=4096 wbytes=8192 rios=1 wios=2 dbytes=0 dios=0\n" &
      "8:0 rbytes=100 wbytes=200 rios=1 wios=1 dbytes=0 dios=0\n"
    let io = parseCgroupIoStat(text)
    check io.known
    check io.readBytes == 4196'u64
    check io.writeBytes == 8392'u64

  test "an empty io.stat is zero bytes, measured":
    # The kernel lists only devices the cgroup did I/O on: no line means
    # none, which IS a measurement (the controller was there).
    let io = parseCgroupIoStat("")
    check io.known
    check io.writeBytes == 0'u64

  test "the leaf's bytes and the rusage are combined by the larger of each":
    # `io.stat` counts writes when writeback submits them, which can come
    # after the root is reaped: a tree that dirtied 1 GiB of page cache and
    # exited reads little there, while the rusage counted the pages when
    # they were dirtied. The leaf also counts descendants the rusage never
    # saw. Each is a lower bound; the larger is the better one. Mutation:
    # replacing the rusage by the leaf (as first written) loses the 1 GiB.
    let rusage = IoTotals(known: true, readBytes: 100, writeBytes: 1 shl 30)
    let leaf = IoTotals(known: true, readBytes: 5000, writeBytes: 4096)
    let both = combineIo(rusage, leaf)
    check both.known
    check both.readBytes == 5000'u64
    check both.writeBytes == 1'u64 shl 30
    check combineIo(IoTotals(known: false), leaf) == leaf
    check combineIo(rusage, IoTotals(known: false)) == rusage

  test "a malformed figure is not a measurement":
    check not parseCgroupIoStat("259:0 rbytes=x wbytes=1\n").known
