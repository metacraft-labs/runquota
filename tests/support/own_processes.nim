## Finding the processes a test started, WITHOUT looking at anyone else's.
##
## The usual way to find a process's children is to read the parent id of
## every process of the host from `/proc`. A test has no business there: on a
## shared host those are other people's programs, and a process that starts
## or ends during the walk makes the answer depend on them. Linux names a
## process's children itself, in `/proc/<pid>/task/<tid>/children`, one file
## for each thread that may have forked
## (https://man7.org/linux/man-pages/man5/proc_tid_children.5.html), so a test
## that starts at a process of its own reaches its descendants and nothing
## else. That holds while the starting process has not been waited for:
## afterwards its number may name another program.
##
## The kernel offers those files only with `CONFIG_PROC_CHILDREN`. Without
## them the answer is "not known", never "no children", and there is NO
## fallback to the walk.
##
## This file's name does not begin with `t`: the runners take every
## `t*.nim` under `tests/` for a test.

when defined(linux):
  import std/[os, strutils]

  type
    ListedChildren* = object
      known*: bool
        ## False when no `children` file could be read: the kernel has none,
        ## or the process is gone. That is "not known", not "no children".
      pids*: seq[int]

  proc childrenOf*(parent: int): ListedChildren =
    ## The children of every thread of `parent`, a process this test started
    ## or a descendant of one. A child that has ended and was not yet waited
    ## for is among them. The kernel's list is exact only while the children
    ## do not end, so a caller that needs an exact number asks while the
    ## processes it counts are held alive.
    for kind, task in walkDir("/proc" / $parent / "task"):
      try:
        let text = readFile(task / "children")
        result.known = true
        for field in text.splitWhitespace():
          result.pids.add(parseInt(field))
      except IOError, OSError:
        discard # a thread that ended after the listing
