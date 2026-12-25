## A command started in the background keeps SIGINT ignored, with `run` as
## without it.
##
## A POSIX shell without job control (a script) starts a command with `&`
## with SIGINT and SIGQUIT ignored, so that a Ctrl-C at the terminal does not
## end it. `runquota run` keeps that: run itself ignores SIGINT, and the
## command it starts inherits SIGINT ignored, exactly as it would without
## the launcher. So Ctrl-C does nothing to a background job, under `run` or
## not; a user who wants it gone sends SIGTERM.
##
## THE PROBE: a shell that sends itself SIGINT and then prints `survived`;
## it prints that only when SIGINT is ignored. In the background it must
## survive, with and without `run`; in the foreground (the controls) it
## must not, with and without `run`, or the background cases would pass for
## a probe that survives anything.
##
## No daemon is reached (an endpoint in an empty folder): `run` then runs
## the command unleased, through the same launch.

import ../support/reasoned_skip

when defined(posix):
  import std/[os, osproc, streams, strutils, unittest]

  import daemon_binary
  import sigint_default

  startWithSigintDefault()

  let root = getTempDir() / ("rq-bg-sigint-" & $getCurrentProcessId())
  createDir(root)
  setFilePermissions(root, {fpUserRead, fpUserWrite, fpUserExec})
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_SOCKET", root / "nobody.sock")
  putEnv("RUNQUOTA_MEMORY_CAP", "none")

  const probe = "kill -INT $$; echo survived"

  proc shell(script: string; args: openArray[string] = []):
      tuple[code: int; output: string] =
    ## `/bin/sh -c script sh args...`, stderr merged.
    var p = startProcess("/bin/sh", args = @["-c", script, "sh"] & @args,
      options = {poStdErrToStdOut})
    defer: p.close()
    let text = p.outputStream.readAll()
    (p.waitForExit(), text)

  template survived(outcome: tuple[code: int; output: string]): bool =
    let o = outcome
    "survived" in o.output

  suite "a background job keeps SIGINT ignored":
    test "without run, in the background, the command ignores SIGINT":
      check shell("/bin/sh -c '" & probe & "' & wait").survived

    test "under run, in the background, the command ignores SIGINT":
      check shell("\"$1\" run --width 1 --adapter none -- /bin/sh -c '" &
        probe & "' & wait", [cliPath()]).survived

    test "without run, in the foreground, SIGINT ends it (control)":
      check not shell("/bin/sh -c '" & probe & "'").survived

    test "under run, in the foreground, SIGINT ends it (control)":
      let outcome = shell("\"$1\" run --width 1 --adapter none -- " &
        "/bin/sh -c '" & probe & "'", [cliPath()])
      check "survived" notin outcome.output
      check outcome.code == 128 + 2

  removeDir(root)
else:
  platformUnavailable("t_run_background_job_keeps_sigint_ignored", "POSIX",
    "SIGINT dispositions and shell background jobs are POSIX")
