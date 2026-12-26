## `tests/support/bounded_output` reads a child's output while the child
## runs, so a child that writes more than its pipe holds still finishes, and
## it stops at its bound, so a child that keeps its output open cannot hold
## the caller.
##
## The pipe is made small on purpose: 8192 bytes, what a new pipe holds once
## the account is over `/proc/sys/fs/pipe-user-pages-soft`. A test fixture
## that waited for its CLI's exit before reading went silent for its whole
## budget on such a host. The negative control shows that this pipe really
## stops a child that nobody reads, so the first case is not passing only
## because the pipe was large.
## Linux only: the small pipe is made with F_SETPIPE_SZ, which only Linux has
## (the helper itself is POSIX; Windows pipes are sized by their creator).

when defined(linux):
  import std/[monotimes, os, osproc, posix, strutils, times, unittest]

  import bounded_output

  const
    SmallPipeBytes = 8192
    Lines = 200
    Line = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" # + "\n": 50 bytes
    F_SETPIPE_SZ = 1031.cint

  proc writer(pause: string; hold = "0"): Process =
    ## /bin/sh that waits `pause` seconds (so the pipe can be made small
    ## before anything is in it), writes `Lines` lines of 50 bytes, one
    ## write each, then sleeps `hold` seconds with its output still open.
    startProcess("/bin/sh", args = ["-c",
      "sleep " & pause & "; i=0; while [ $i -lt " & $Lines &
      " ]; do echo " & Line & "; i=$((i+1)); done; sleep " & hold],
      options = {poStdErrToStdOut})

  proc shrink(process: Process): int =
    ## The pipe's size after asking for `SmallPipeBytes`, or -1.
    int(posix.fcntl(process.outputHandle.cint, F_SETPIPE_SZ,
      SmallPipeBytes.cint))

  suite "bounded_output":
    test "a child that writes more than a small pipe holds is read to its end":
      let child = writer("0.3")
      defer: child.close()
      check child.shrink() == SmallPipeBytes
      var text = ""
      let started = getMonoTime()
      check child.outputWithin(10_000, text)
      check child.waitForExit(5_000) == 0
      check text.len == Lines * (Line.len + 1)
      check text.countLines() >= Lines
      check (getMonoTime() - started).inMilliseconds < 5_000

    test "negative control: the same child is stopped when it is waited for first":
      let child = writer("0.3")
      defer: child.close()
      check child.shrink() == SmallPipeBytes
      # Nobody reads: the child stops in `write` once the pipe is full.
      os.sleep(2_000)
      check child.running
      var text = ""
      check child.outputWithin(10_000, text)
      check child.waitForExit(5_000) == 0
      check text.len == Lines * (Line.len + 1)

    test "a child that keeps its output open is given up at the bound":
      let child = writer("0", hold = "30")
      defer:
        if child.running:
          child.kill()
          discard child.waitForExit(5_000)
        child.close()
      var text = ""
      let started = getMonoTime()
      check not child.outputWithin(1_000, text)
      let took = (getMonoTime() - started).inMilliseconds
      check took >= 900
      check took < 5_000
      check child.running
      check text.len == Lines * (Line.len + 1)

when not defined(linux):
  import ../support/reasoned_skip
  platformUnavailable("t_bounded_output_reads_before_it_waits", "Linux",
    "the small pipe is made with F_SETPIPE_SZ, which only Linux has")
