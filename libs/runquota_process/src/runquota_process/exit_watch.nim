## A descriptor that becomes readable when a launched command's root process
## exits, so a launcher can block until then instead of waking on a timer.
##
## WHY. A launcher waits for its command while it drains the command's
## output and takes its samples. It used to wake every 10 ms to look
## (`waitpid(WNOHANG)`, then a 10 ms sleep), so a command that ended just
## after a look was noticed up to 10 ms late: about 5 ms per launch on
## average, on the critical path of every action a build launches. With a
## descriptor that becomes readable at the exit, the wait is a `poll` that
## the exit itself ends, with a timeout only for the next sample that is
## due.
##
## * Linux: the root's pidfd, `pidfd_open(pid, 0)` (Linux 5.3 and later),
##   which polls readable once the process has terminated. It is
##   close-on-exec. pidfd_open(2):
##   https://man7.org/linux/man-pages/man2/pidfd_open.2.html
## * macOS: a kqueue with one `EVFILT_PROC` / `NOTE_EXIT` event on the root;
##   a kqueue descriptor polls readable when an event is pending. kqueue(2):
##   https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/kqueue.2.html
##   It is created in the parent after the fork, and set close-on-exec, so
##   no command inherits it (a kqueue is not inherited across `fork` anyway).
##
## Opened while the root is still the launcher's unreaped child, so the pid
## cannot have been reused. -1 when none can be had (an older kernel, a
## refused system call): the caller then keeps its periodic look.

when defined(linux):
  import std/posix

  const SysPidfdOpen = clong(434)
    ## `__NR_pidfd_open`: the same number on every architecture, from the
    ## unified system call table.

  proc rawSyscall2(number: clong; a, b: clong): clong {.importc: "syscall",
    header: "<unistd.h>", varargs.}

  proc openExitWatch*(pid: int): int =
    ## The root's pidfd, or -1.
    if pid <= 0:
      return -1
    let fd = rawSyscall2(SysPidfdOpen, clong(pid), clong(0))
    if fd < 0: -1 else: int(fd)

elif defined(macosx):
  import std/posix

  type
    KEvent {.importc: "struct kevent", header: "<sys/event.h>",
             bycopy.} = object
      ident {.importc.}: uint
      filter {.importc.}: int16
      flags {.importc.}: uint16
      fflags {.importc.}: uint32
      data {.importc.}: int
      udata {.importc.}: pointer

  var
    EVFILT_PROC {.importc, header: "<sys/event.h>".}: int16
    EV_ADD {.importc, header: "<sys/event.h>".}: uint16
    EV_ONESHOT {.importc, header: "<sys/event.h>".}: uint16
    NOTE_EXIT {.importc, header: "<sys/event.h>".}: uint32

  proc kqueue(): cint {.importc, header: "<sys/event.h>".}
  proc kevent(kq: cint; changelist: ptr KEvent; nchanges: cint;
              eventlist: ptr KEvent; nevents: cint;
              timeout: ptr Timespec): cint {.importc, header: "<sys/event.h>".}

  proc openExitWatch*(pid: int): int =
    ## A kqueue that reports the root's exit, or -1 (the root already
    ## exited is ESRCH: the caller's next look reaps it at once anyway).
    if pid <= 0:
      return -1
    let kq = kqueue()
    if kq < 0:
      return -1
    discard fcntl(kq, F_SETFD, FD_CLOEXEC)
    var change = KEvent(ident: uint(pid), filter: EVFILT_PROC,
      flags: EV_ADD or EV_ONESHOT, fflags: NOTE_EXIT)
    if kevent(kq, addr change, 1, nil, 0, nil) != 0:
      discard posix.close(kq)
      return -1
    int(kq)

else:
  proc openExitWatch*(pid: int): int =
    ## No exit descriptor on this platform: the caller keeps its periodic
    ## look.
    discard pid
    -1
