## The launcher's own words on standard error, which must never decide what
## happens to the command it launches.
##
## `runquota run`, `acquire` and `jobserver` say things of their own on
## standard error: a width they capped, a daemon they did not reach, a host
## file they could not use. Standard error may be closed, or a pipe whose
## reader has exited, and a failed write raises `IOError` in Nim. Such a
## failure used to end the launcher before it started the command, or to
## replace the command's exit status by the launcher's own.
##
## SIGPIPE does not come into it: Nim's runtime ignores it for the launcher,
## so a write into a pipe nobody reads fails with EPIPE, and the launch gives
## the command SIGPIPE back at its default.
when defined(posix):
  import std/posix

proc sayNoticeText*(text: string) =
  ## Writes `text` to standard error as it is, or drops it when it cannot be
  ## written. For the launcher's OWN notices only: what a command wrote is not
  ## a notice, and losing it is not the launcher's to decide.
  try:
    stderr.write(text)
    stderr.flushFile()
  except IOError, OSError:
    discard

proc sayNotice*(line: string) =
  ## `sayNoticeText` for one line, with its line end.
  sayNoticeText(line & "\n")

proc holdStandardDescriptors*() =
  ## Keeps the numbers 0 to 2 from being given to a file or a socket this
  ## process opens itself. A process started with standard error closed would
  ## otherwise open, say, its daemon connection as descriptor 2, and write
  ## its notices into it.
  ##
  ## Each number that is closed is taken by a descriptor on which the usual
  ## use still fails: `/dev/null` opened for writing as 0 and for reading as
  ## 1 and 2, as the C library does for a set-user-ID program
  ## (https://sourceware.org/git/?p=glibc.git;a=blob;f=csu/check_fds.c). It
  ## is close-on-exec, so the command starts with the number closed, as the
  ## caller left it. Call it first of all in the program.
  when defined(posix):
    for fd in cint(0) .. cint(2):
      if fcntl(fd, F_GETFD) >= 0 or errno != EBADF:
        continue
      let mode = if fd == 0: O_WRONLY else: O_RDONLY
      # The lowest free number is `fd`: the ones below it are taken.
      let opened = open("/dev/null", mode or O_CLOEXEC)
      if opened >= 0 and opened != fd:
        discard close(opened)
