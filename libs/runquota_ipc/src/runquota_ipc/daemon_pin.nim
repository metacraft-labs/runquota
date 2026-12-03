## The per-user `runquotad` image pin: which `runquotad` every session of this
## user starts and compares the running per-user daemon against.
##
## Normative specification: reprobuild-pm
## ``spec/RunQuota-Host-Configuration.md``, §"A daemon from another build makes
## way", amendment "one user, two images, no war", rule 3.
##
## WHY. Two current ``repro`` builds of one user can carry different
## ``runquotad`` images (two dev shells, two installs), and each asked the
## other's per-user daemon to make way, in turn. ``RUNQUOTAD_BIN`` names the
## candidate per session; this file names it per USER, so every session that
## does not set ``RUNQUOTAD_BIN`` names the same one and none asks another's
## daemon to go. ``repro``'s ``findRunQuotaDaemonBin`` reads it after
## ``RUNQUOTAD_BIN`` and before ``PATH``; ``runquota daemon pin`` writes it.
##
## A PIN NEVER STOPS APPLYING QUIETLY. One that fell through to ``PATH`` when
## its target went away would restart the war without a word. So a target
## that is not an existing executable file is refused when pinned, and a pin
## whose target is gone is an error when read, naming the file and both
## remedies.
##
## POSIX only: the file lives in the per-user endpoint directory
## (``userEndpointDir``), which exists only there.

import std/options

type DaemonPinError* = object of CatchableError
  ## A pin that cannot be written or no longer applies; the message names the
  ## pin file, the target and the remedy.

const daemonPinFileName* = "runquotad.pin"

when defined(posix):
  import std/[os, posix, strutils]

  import ../runquota_ipc

  var oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
    ## As ``runquota_ipc`` declares it: std/posix does not.

  proc daemonPinPath*(): string =
    ## ``<userEndpointDir()>/runquotad.pin``. Computes; creates nothing.
    userEndpointDir() / daemonPinFileName

  proc remedies(): string =
    "pin a runquotad that exists (runquota daemon pin <runquotad>), or " &
      "remove the pin (runquota daemon pin --clear)"

  proc usableTarget(path: string): string =
    ## Empty when ``path`` is an existing regular file this user may
    ## execute; otherwise why not.
    var info: Stat
    if stat(path.cstring, info) != 0:
      return "it does not exist (" & $strerror(errno) & ")"
    if not S_ISREG(info.st_mode):
      return "it is not a regular file"
    if access(path.cstring, X_OK) != 0:
      return "it is not executable"
    ""

  proc readDaemonPin*(): Option[string] =
    ## The pinned ``runquotad``, or ``none`` when there is no pin. Raises
    ## ``DaemonPinError`` for a pin that is unreadable, not an absolute
    ## path, or whose target is no longer an executable file.
    let pin = daemonPinPath()
    if not fileExists(pin):
      return none(string)
    var text: string
    try:
      text = readFile(pin)
    except IOError as error:
      raise newException(DaemonPinError, "runquotad pin " & pin &
        " cannot be read (" & error.msg & "); " & remedies())
    let target = text.strip()
    if target.len == 0 or not target.isAbsolute:
      raise newException(DaemonPinError, "runquotad pin " & pin &
        " does not hold an absolute path (" & target.escape & "); " &
        remedies())
    let problem = usableTarget(target)
    if problem.len > 0:
      raise newException(DaemonPinError, "runquotad pin " & pin &
        " names " & target & ", but " & problem & "; " & remedies())
    some(target)

  proc writeDaemonPin*(target: string): string =
    ## Pins ``target`` (made absolute against the current directory) and
    ## returns the path written. Refuses, with ``DaemonPinError``, a target
    ## that is not an existing executable file. Creates and verifies the
    ## per-user endpoint directory as the launcher does, then writes the file
    ## atomically (a temporary file in the same directory, then ``rename``)
    ## with mode ``0600``.
    result = absolutePath(target)
    let problem = usableTarget(result)
    if problem.len > 0:
      raise newException(DaemonPinError, "cannot pin " & result & ": " &
        problem & "; name the runquotad executable to start")
    let directory = userEndpointDir()
    ensureUserEndpointDir(directory)
    let pin = directory / daemonPinFileName
    let temporary = pin & ".tmp-" & $getpid()
    let fd = posix.open(temporary.cstring,
      O_WRONLY or O_CREAT or O_TRUNC or O_CLOEXEC or oNoFollow, Mode(0o600))
    if fd < 0:
      raise newException(DaemonPinError, "cannot write runquotad pin " & pin &
        " (" & $strerror(errno) & ")")
    let body = result & "\n"
    var written = 0
    var failed = ""
    while written < body.len:
      let n = posix.write(fd, unsafeAddr body[written], body.len - written)
      if n < 0:
        if errno == EINTR: continue
        failed = $strerror(errno)
        break
      written += n
    if failed.len == 0 and fsync(fd) != 0:
      failed = $strerror(errno)
    discard posix.close(fd)
    if failed.len == 0:
      # The same directory, so this is one rename(2): a reader sees the old
      # pin or the new one, never a partial file.
      try:
        moveFile(temporary, pin)
      except OSError as error:
        failed = error.msg
    if failed.len > 0:
      discard unlink(temporary.cstring)
      raise newException(DaemonPinError, "cannot write runquotad pin " & pin &
        " (" & failed & ")")

  proc clearDaemonPin*(): bool =
    ## Removes the pin; false when there was none.
    let pin = daemonPinPath()
    if not fileExists(pin):
      return false
    if unlink(pin.cstring) != 0 and errno != ENOENT:
      raise newException(DaemonPinError, "cannot remove runquotad pin " & pin &
        " (" & $strerror(errno) & ")")
    true
else:
  proc readDaemonPin*(): Option[string] =
    ## No per-user endpoint directory, so no pin, on this platform.
    none(string)
