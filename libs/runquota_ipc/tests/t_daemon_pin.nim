## The per-user `runquotad` image pin: `<user endpoint directory>/runquotad.pin`.
##
## WHY THIS EXISTS. Two current `repro` builds of one user can carry
## different `runquotad` images, and each asked the other's per-user daemon to
## make way, in turn. The pin lets every session of the user name the same
## candidate, so one user with two images has no war. What matters is that a pin never stops
## applying quietly, because that would restart the war. So:
##
## * a target that is not an existing executable file is refused at pin time;
## * a pin whose target has since gone, or stopped being executable, is an
##   ERROR at read time naming the pin file and both remedies, never a quiet
##   fall-through to `PATH`;
## * the file holds an absolute path, owner-only (`0600`), in the directory
##   the per-user launcher verifies.
##
## Make `readDaemonPin` return `none` for a broken pin and the "gone target"
## case fails; drop the executable check and the refusal cases do.
##
## NO MOCKS. A scratch per-user endpoint directory selected the documented
## way (`RUNQUOTA_USER_ENDPOINT_DIR`), real files, real modes.

when defined(posix):
  import std/[options, os, posix, strutils, unittest]

  import runquota_ipc
  import runquota_ipc/daemon_pin

  proc scratch(name: string): string =
    result = getTempDir() / ("rq-pin-" & $getCurrentProcessId() & "-" & name)
    removeDir(result)
    createDir(result)

  proc executable(path: string) =
    writeFile(path, "#!/bin/sh\nexit 0\n")
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

  proc modeOf(path: string): int =
    var info: Stat
    doAssert stat(path.cstring, info) == 0
    int(info.st_mode) and 0o777

  suite "daemon image pin":
    var root, saved: string
    var hadSaved: bool

    setup:
      root = scratch("t")
      hadSaved = existsEnv(userEndpointDirEnvVar)
      saved = getEnv(userEndpointDirEnvVar)
      putEnv(userEndpointDirEnvVar, root / "ep")

    teardown:
      if hadSaved: putEnv(userEndpointDirEnvVar, saved)
      else: delEnv(userEndpointDirEnvVar)
      removeDir(root)

    test "no pin reads as none, and clearing it is a no-op":
      check readDaemonPin().isNone
      check not clearDaemonPin()

    test "a pin names its target by absolute path, owner-only":
      let target = root / "runquotad-a"
      executable(target)
      let written = writeDaemonPin(target)
      check written == target
      check daemonPinPath() == root / "ep" / "runquotad.pin"
      check modeOf(daemonPinPath()) == 0o600
      check modeOf(root / "ep") == 0o700
      check readDaemonPin() == some(target)
      check clearDaemonPin()
      check readDaemonPin().isNone

    test "a relative target is recorded as an absolute path":
      let target = root / "runquotad-rel"
      executable(target)
      let here = getCurrentDir()
      setCurrentDir(root)
      defer: setCurrentDir(here)
      check writeDaemonPin("runquotad-rel") == target
      check readDaemonPin() == some(target)

    test "a target that is missing, a directory, or not executable is refused":
      expect DaemonPinError:
        discard writeDaemonPin(root / "no-such-runquotad")
      expect DaemonPinError:
        discard writeDaemonPin(root)
      let plain = root / "plain"
      writeFile(plain, "not a program")
      setFilePermissions(plain, {fpUserRead, fpUserWrite})
      expect DaemonPinError:
        discard writeDaemonPin(plain)
      check readDaemonPin().isNone

    test "a pin whose target has gone is an error naming the file and remedies":
      let target = root / "runquotad-gone"
      executable(target)
      discard writeDaemonPin(target)
      removeFile(target)
      var message = ""
      try:
        discard readDaemonPin()
      except DaemonPinError as error:
        message = error.msg
      checkpoint message
      check daemonPinPath() in message
      check target in message
      check "runquota daemon pin --clear" in message
      check "runquota daemon pin " in message

when not defined(posix):
  import ../../../tests/support/reasoned_skip
  platformUnavailable(
    "t_daemon_pin", "Linux and macOS",
    "the pin names the runquotad image the per-user POSIX daemon starts; Windows runs the daemon as a service")
