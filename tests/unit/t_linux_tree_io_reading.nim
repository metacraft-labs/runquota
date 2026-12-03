## The Linux tree reader's I/O figures (`io-series`): each member's
## `read_bytes` + `write_bytes` from `/proc/<pid>/io`, and its block-I/O wait
## from field 42 of `/proc/<pid>/stat` (`delayacct_blkio_ticks`), known only
## when the kernel's task delay accounting is on.
##
## WHY A PROCFS FIXTURE AND NOT THE HOST'S /proc. The reader takes its procfs
## root as an argument (`runquota_host.procRootFromEnvironment` chooses it in
## production), so these cases hand it a directory laid out as procfs is, with
## figures the case controls: a stat line whose fields 25-41 hold addresses
## above `high(int64)` as the kernel prints them (the parser used to stop at
## field 24 and never met them; reading to field 42 overflowed until it
## saturated), a wait that a host would only show with `task_delayacct` on,
## and an unreadable `io` file. The launcher-level test
## (`libs/runquota_process/tests/t_exit_io_totals.nim`) reads the real /proc
## of a real writer.
##
## Mutations: parsing the fields without saturating raises an overflow;
## reporting the wait without the delay-accounting switch makes a zero nobody
## measured a measurement; counting a member whose `io` cannot be read as 0
## bytes known hides that the figure is a lower bound.

import std/[os, strutils, unittest]

import runquota_core
import runquota_host_linux

when defined(linux):
  let ticks = 100'u64  # USER_HZ on every Linux the launcher supports

  proc statLine(pid: int; ppid: int; blkioTicks: uint64): string =
    ## A `/proc/<pid>/stat` line with 52 fields, shaped as Linux 6.x prints
    ## it, the address fields (26-28, 29-30, 45-51) above `high(int64)`.
    var fields = @[$pid, "(writer (x))", "S", $ppid]
    for n in 5 .. 52:
      fields.add(
        case n
        of 14: "200"                     # utime
        of 15: "100"                     # stime
        of 20: "1"                       # threads
        of 24: "256"                     # rss pages
        of 26, 27, 28, 29, 30: "18446744073709551615"
        of 42: $blkioTicks
        of 45, 46, 47, 48, 49, 50, 51: "18446744073709551614"
        else: "0")
    fields.join(" ") & "\n"

  proc fixture(delayacct: bool; ioReadable = true): string =
    result = getTempDir() / ("rq-procfs-" & $getCurrentProcessId())
    removeDir(result)
    createDir(result / "sys" / "kernel")
    writeFile(result / "sys" / "kernel" / "task_delayacct",
      (if delayacct: "1\n" else: "0\n"))
    for (pid, ppid, children, wait) in [(10, 1, "11 ", 30'u64),
                                        (11, 10, "", 70'u64)]:
      let dir = result / $pid
      createDir(dir / "task" / $pid)
      writeFile(dir / "stat", statLine(pid, ppid, wait))
      writeFile(dir / "task" / $pid / "children", children)
      if ioReadable or pid == 10:
        writeFile(dir / "io", "rchar: 1\nwchar: 2\nsyscr: 1\nsyscw: 1\n" &
          "read_bytes: " & $(pid * 1000) & "\nwrite_bytes: " &
          $(pid * 4096) & "\ncancelled_write_bytes: 0\n")

  suite "the Linux tree reader's I/O":
    test "bytes are summed over the members; the wait with delay accounting on":
      let root = fixture(delayacct = true)
      defer: removeDir(root)
      let sample = sampleLinuxProcessTreeTelemetry(root, 10, withIo = true)
      check sample.diagnostic.code == diagOk
      check sample.processCount == 2'u32
      check sample.ioKnown
      check sample.ioBytes == uint64(10 * 1000 + 10 * 4096 +
        11 * 1000 + 11 * 4096)
      check sample.ioWaitKnown
      check sample.ioWaitMicros == (30'u64 + 70'u64) * 1_000_000'u64 div ticks
      # The fields before 24 still read as they did.
      check sample.cumulativeCpuTimeMicros == 2'u64 * 3_000_000'u64

    test "with delay accounting off the wait is not a measurement":
      let root = fixture(delayacct = false)
      defer: removeDir(root)
      let sample = sampleLinuxProcessTreeTelemetry(root, 10, withIo = true)
      check sample.ioKnown
      check not sample.ioWaitKnown

    test "without the switch nothing of I/O is read":
      let root = fixture(delayacct = true)
      defer: removeDir(root)
      let sample = sampleLinuxProcessTreeTelemetry(root, 10)
      check sample.diagnostic.code == diagOk
      check not sample.ioKnown
      check not sample.ioWaitKnown

    test "a member whose io cannot be read is left out, the rest still count":
      let root = fixture(delayacct = true, ioReadable = false)
      defer: removeDir(root)
      let sample = sampleLinuxProcessTreeTelemetry(root, 10, withIo = true)
      check sample.ioKnown
      check sample.ioBytes == uint64(10 * 1000 + 10 * 4096)

    test "parseProcessIo needs both lines":
      var bytes = 0'u64
      check parseProcessIo("read_bytes: 5\nwrite_bytes: 7\n", bytes)
      check bytes == 12'u64
      check not parseProcessIo("read_bytes: 5\n", bytes)
      check not parseProcessIo("read_bytes: x\nwrite_bytes: 7\n", bytes)
else:
  import ../support/reasoned_skip
  platformUnavailable("t_linux_tree_io_reading", "Linux",
    "the reader walks procfs")
