## A child's output, read WHILE it runs and bounded by a deadline.
##
## READ FIRST, THEN WAIT. A child that writes into a pipe nobody reads stops
## in `write` as soon as the pipe is full, and never exits; a caller that
## waits for its exit before reading then waits until its own bound, and
## reads it as a child that did not answer. How much a pipe holds depends on
## the host: a new pipe holds 65536 bytes by default, but only 8192 once the
## account is over `/proc/sys/fs/pipe-user-pages-soft`, and the kernel counts
## it in pages, not in bytes, so a child that writes in several pieces can
## fill it with less than its size. `outputWithin` reads to the end of the
## output as it comes, so the pipe never fills, and stops at the deadline, so
## a child that keeps its output open cannot hold the caller.
## pipe(7): https://man7.org/linux/man-pages/man7/pipe.7.html

when defined(posix):
  import std/[monotimes, osproc, posix, times]

  proc outputWithin*(process: Process; budgetMillis: int;
                     output: var string): bool =
    ## Reads `process`'s output pipe (stdout, with stderr when it was
    ## started with `poStdErrToStdOut`) into `output` until its end, or
    ## until `budgetMillis` have passed. True when the end came in time:
    ## every writer closed it, normally because the child exited. False at
    ## the bound or on a read error, with what was read so far; the caller
    ## then ends the child. Does not wait for the exit itself.
    output = ""
    let deadline = getMonoTime() + initDuration(milliseconds = budgetMillis)
    let fd = process.outputHandle.cint
    var chunk: array[4096, char]
    while true:
      let left = int((deadline - getMonoTime()).inMilliseconds)
      if left <= 0:
        return false
      var watched = TPollfd(fd: fd, events: POLLIN)
      let ready = posix.poll(addr watched, 1, cint(min(left, 1000)))
      if ready < 0:
        if errno == EINTR: continue
        return false
      if ready == 0:
        continue
      let got = posix.read(fd, chunk[0].addr, chunk.len)
      if got < 0:
        if errno == EINTR or errno == EAGAIN: continue
        return false
      if got == 0:
        return true
      for i in 0 ..< got:
        output.add(chunk[i])
