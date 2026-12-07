## A CHILD'S NICE IS CHECKED RELATIVE TO ITS LAUNCHER'S.
##
## RunQuota lowers a tree's CPU weight with a nice INCREMENT
## (`ReclaimedNiceIncrement`, `LowPriorityNiceIncrement`): the child calls
## `nice(2)` before it executes, which adds to the nice it inherited. So a
## child of a launcher at nice 5 runs at 5 + 10 = 15, not at 10. Agent
## sessions and niced CI jobs start above 0, and a test that expects the
## bare increment fails there while the code is right.
##
## Tests therefore read their own nice once (`launcherNice`) and expect a
## child at `nicedBy(increment)`, or at `launcherNice` where no increment
## applies. That passes at any starting nice and still catches a wrong
## increment. Lowering the test's own nice to 0 first is no alternative:
## it needs `CAP_SYS_NICE`.
##
## The one blind spot is a launcher already near the top of the range,
## where the kernel clamps (`nicedBy` models the clamp): from nice
## `MaxNice - LowPriorityNiceIncrement` up, low and reclaimed trees run at
## the same nice and their checks can no longer tell the increments apart.
##
## POSIX only: `getpriority(2)`
## (https://pubs.opengroup.org/onlinepubs/9799919799/functions/getpriority.html).

when defined(posix):
  import std/[os, posix]

  proc c_getpriority(which: cint; who: Id): cint
    {.importc: "getpriority", header: "<sys/resource.h>".}
  var PRIO_PROCESS {.importc, header: "<sys/resource.h>".}: cint

  const MaxNice* =
    when defined(linux): 19 ## Linux clamps a nice value to 19.
    else: 20                ## BSD/macOS clamp to PRIO_MAX, 20.

  proc ownNice*(): int =
    ## This process's nice. `getpriority` may legitimately return -1, so
    ## errno is cleared first and a failure raises instead of reading as
    ## nice -1.
    errno = 0
    let value = c_getpriority(PRIO_PROCESS, Id(0))
    if value == -1 and errno != 0:
      raiseOSError(osLastError(), "getpriority(PRIO_PROCESS, 0)")
    int(value)

  let launcherNice* = ownNice()
    ## The test process's nice, read once when the module loads: the nice
    ## every child it launches (directly or through `runquota run`) inherits.

  proc nicedBy*(increment: int): int =
    ## The nice a child of this process runs at after `nice(increment)`.
    min(launcherNice + increment, MaxNice)
