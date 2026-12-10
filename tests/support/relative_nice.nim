## A CHILD'S NICE IS CHECKED RELATIVE TO ITS LAUNCHER'S.
##
## RunQuota lowers a tree's CPU weight with a nice INCREMENT
## (`ReclaimedNiceIncrement`, `LowPriorityNiceIncrement`): the child calls
## `nice(2)` before it executes, which adds to the nice it inherited. So a
## child of a launcher at nice 5 runs at 5 + 10 = 15, not at 10. Agent
## sessions and niced CI jobs start above 0, and a test that expects the
## bare increment fails there while the code is right.
##
## Tests therefore read their own nice once (`launcherNice`, or a base read
## from the process that launched the child) and expect a child at
## `nicedBy(increment)` / `nicedFrom(base, increment)`, or at the base where
## no increment applies. That passes at any starting nice and still catches
## a wrong increment. Lowering the test's own nice to 0 first is no
## alternative: it needs `CAP_SYS_NICE`.
##
## THE CLAMP. The kernel clamps a nice value at `MaxNice`. Once a base is so
## high that its largest increment (`ReclaimedNiceIncrement`) plus one would
## reach past `MaxNice`, the expected values stop telling increments apart:
## on Linux at base 9 a reclaimed tree runs at 19 whether its increment was
## 10 or 11, at base 14 low and reclaimed trees both run at 19, and at base
## 19 so does a placed tree with no increment. A nice check there can pass
## whatever the increment was, so it would test nothing. Checks are
## therefore made only while `base + ReclaimedNiceIncrement < MaxNice`: on
## Linux up to base 8, on macOS up to base 9. Above that `checkNice` prints
## `NOT CHECKED (nice): <why>` instead, and a case whose subject IS the nice
## value skips with `skipBecause(noNiceRoomReason(...))`. `niceRoomFrom`
## says which applies.
##
## POSIX only: `getpriority(2)`
## (https://pubs.opengroup.org/onlinepubs/9799919799/functions/getpriority.html).

when defined(posix):
  import std/[os, posix, unittest]
  from runquota_process import ReclaimedNiceIncrement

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

  proc nicedFrom*(base, increment: int): int =
    ## The nice a child of a process at nice `base` runs at after
    ## `nice(increment)`.
    min(base + increment, MaxNice)

  proc nicedBy*(increment: int): int =
    ## The nice a child of this process runs at after `nice(increment)`.
    nicedFrom(launcherNice, increment)

  proc niceRoomFrom*(base: int): bool =
    ## Whether every nice RunQuota can give a child of a process at `base`
    ## (base, +5, +10), and one more than the largest, is reached without
    ## the clamp: a nice check then sees the increment that was applied, and
    ## an increment one too large shows instead of being clamped to
    ## `MaxNice`.
    ## True on Linux up to base 8.
    base + ReclaimedNiceIncrement < MaxNice

  proc noNiceRoomReason*(base: int): string =
    ## Why nice checks are not made for children of a process at `base`.
    "the launcher runs at nice " & $base & ", so +" &
      $ReclaimedNiceIncrement & " leaves no room below the kernel's clamp at " &
      $MaxNice & " and the tree's nice cannot tell its increment from another"

  template checkNice*(observed, expected: int; base = launcherNice) =
    ## `check observed == expected` where the nice values are distinct
    ## (`niceRoomFrom(base)`); elsewhere a `NOT CHECKED (nice)` line saying
    ## why, never a check that passes whatever the increment was.
    if niceRoomFrom(base):
      # `check` reports this template's line, so a failure also names the
      # caller's, where the values came from.
      if observed != expected:
        const caller = instantiationInfo(fullPaths = true)
        checkpoint "checkNice called at " & caller.filename & "(" &
          $caller.line & ")"
      check observed == expected
    else:
      echo "  NOT CHECKED (nice): ", noNiceRoomReason(base)
