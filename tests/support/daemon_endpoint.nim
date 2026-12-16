## "Is the daemon listening yet?", asked the same way on every platform.
##
## Every integration test that starts a real ``runquotad`` with
## ``--socket <path>`` waits for the endpoint to appear before it connects.
## Each file used to carry its own ``socketIsBound`` built on ``lstat`` and
## ``S_ISSOCK``, which is the POSIX answer and does not compile on Windows --
## where the same ``--socket`` argument names a NAMED PIPE, mapped onto
## ``\\.\pipe\runquota-<token>`` by ``runquota_ipc.endpointForPath``, and
## there is no file to ``lstat`` at all.
##
## This asks the question in terms of the endpoint the daemon really binds:
## on POSIX, a socket inode at the path; on Windows, a pipe of the mapped
## name, probed with ``WaitNamedPipeW`` so that no pipe instance is consumed
## by asking.

import std/[osproc, streams, strutils]

import runquota_ipc
import runquota_process

when defined(windows):
  import std/[oserrors, winlean]

  proc waitNamedPipeW(name: WideCString; timeoutMillis: int32): WINBOOL
    {.stdcall, dynlib: "kernel32.dll", importc: "WaitNamedPipeW".}

  const
    ErrorFileNotFound = 2'i32

  proc endpointIsBound*(socketPath: string): bool =
    ## True once a pipe of the name ``socketPath`` maps to exists. A pipe
    ## whose every instance is busy still EXISTS -- ``WaitNamedPipeW`` then
    ## times out rather than reporting it missing -- so only "file not
    ## found" means "not bound yet".
    let pipeName = endpointForPath(socketPath).path
    if waitNamedPipeW(newWideCString(pipeName), 1'i32) != 0:
      return true
    osLastError().int32 != ErrorFileNotFound
else:
  import std/[oserrors, posix]

  proc endpointIsBound*(socketPath: string): bool =
    ## True once a socket inode exists at ``socketPath``. ``lstat``, so a
    ## symlink planted there is not mistaken for the daemon's socket.
    var info: Stat
    lstat(socketPath.cstring, info) == 0 and S_ISSOCK(info.st_mode)

  proc endpointAcceptsConnections*(socketPath: string): bool =
    ## True once the socket at ``socketPath`` ACCEPTS A CONNECTION, which is
    ## what a test that is about to connect needs -- and what
    ## ``endpointIsBound`` does not say. ``runquota_ipc.bindEndpoint`` calls
    ## ``bind(2)`` (the inode appears), then sets the socket's mode, then
    ## ``listen(2)``: between the first and the last a ``connect`` is
    ## refused with ``ECONNREFUSED``, and on a loaded host that window is
    ## wide enough for a test to land in it. ``endpointIsBound`` stays as it
    ## is for the checks that a socket inode exists or is GONE, where an
    ## inode that no longer listens must still count.
    ##
    ## ASKED THE WAY ``runquota_ipc.probeUnixListener`` ASKS (private there,
    ## so restated here): one NON-BLOCKING ``connect(2)``, closed at once.
    ## Non-blocking because a blocking connect to a listener with a full
    ## backlog waits on Linux; that full backlog (``EAGAIN``) is a listener,
    ## so it counts as accepting. Refused or absent is "not yet". Anything
    ## else (``EACCES``, a path too long for ``sun_path``) cannot change by
    ## waiting, so it raises rather than letting a caller sit out its whole
    ## budget and report a timeout.
    ##
    ## WHAT THE PROBE LEAVES IN THE DAEMON: one connection that ended before
    ## ``Hello``. ``runquotad`` counts it in ``connections_failed`` and, the
    ## first time, prints one "connection ended before Hello" line after its
    ## listening line. A caller that asserts either must account for it.
    var info: Stat
    if lstat(socketPath.cstring, info) != 0 or not S_ISSOCK(info.st_mode):
      return false
    var address: Sockaddr_un
    if socketPath.len >= sizeof(address.sun_path):
      raise newException(OSError, "cannot probe " & socketPath &
        ": the path does not fit in sun_path (" & $sizeof(address.sun_path) &
        " bytes)")
    address.sun_family = TSa_Family(AF_UNIX)
    for i, ch in socketPath: address.sun_path[i] = ch
    let fd = posix.socket(AF_UNIX, SOCK_STREAM, 0)
    if fd == SocketHandle(-1):
      raiseOSError(osLastError(), "socket(AF_UNIX) for probing " & socketPath)
    defer: discard posix.close(fd)
    # Close-on-exec, so a child the test forks meanwhile cannot inherit it.
    discard fcntl(cint(fd), F_SETFD, FD_CLOEXEC)
    let flags = fcntl(cint(fd), F_GETFL)
    if flags < 0 or fcntl(cint(fd), F_SETFL, flags or O_NONBLOCK) < 0:
      raiseOSError(osLastError(), "O_NONBLOCK for probing " & socketPath)
    if connect(fd, cast[ptr SockAddr](addr address),
        SockLen(sizeof(address))) == 0:
      return true
    let code = errno
    if code == EAGAIN or code == EWOULDBLOCK or code == EINPROGRESS:
      return true
    if code == ECONNREFUSED or code == ENOENT:
      return false
    raiseOSError(OSErrorCode(code), "probing " & socketPath)

proc readStartupLines[P](output: Stream; process: var P; count: Positive;
                         context: string): seq[string] =
  ## Only real streams and real nonblocking process-status operations enter
  ## this loop. Each launcher retains its own descriptor/handle ownership.
  for _ in 0 ..< count:
    try:
      result.add(output.readLine())
    except IOError as error:
      when P is Process:
        let status = osproc.peekExitCode(process)
      elif P is LaunchedProcess:
        let status =
          if runquota_process.pollCompletion(
              process): process.completion.exitCode
          else: -1
      else:
        {.error: "startup reader requires an actual supported process handle".}
      raise newException(IOError, context & ": startup output ended after " &
        $result.len & " of " & $count & " required lines; child exit=" &
        $status & "; original error: " & error.msg &
        "\nactual startup prefix:\n" & result.join("\n"))

proc readRequiredStartupLines*(process: Process; count: Positive;
                               context: string): seq[string] =
  ## Preserve the existing std/osproc startup protocol and exact line count.
  var actual = process
  readStartupLines(process.outputStream, actual, count, context)

proc readRequiredStartupLines*(process: var LaunchedProcess; output: Stream;
                               count: Positive; context: string): seq[string] =
  ## `output` owns the real pipe detached from this launcher's capture state;
  ## pollCompletion must not drain or close that same descriptor a second time.
  readStartupLines(output, process, count, context)
