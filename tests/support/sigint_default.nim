## A test that must start commands with SIGINT and SIGQUIT at their default,
## even when it was itself started with them ignored (a script's background
## job, as a POSIX shell without job control starts one, has both ignored).
##
## Setting SIGINT to the default inside the test is not enough: the launcher
## records the dispositions its process INHERITED before `main` runs
## (`runquota_process.inheritedIgnored`), and every command it starts keeps
## an inherited SIGINT or SIGQUIT ignored. So the test re-execs itself, once,
## with both at their default. An environment variable marks the second start, so
## a test whose SIGINT is still ignored after the re-exec goes on (and its
## cases say so) instead of re-executing again.

when defined(posix):
  import std/[os, posix]

  import runquota_process

  const reexecMark = "RUNQUOTA_TEST_SIGINT_RESET"

  proc startWithSigintDefault*() =
    ## Re-execs the running test with SIGINT and SIGQUIT at their default
    ## when it inherited either ignored; returns when there is nothing to
    ## do, or when this is already the re-executed test.
    if not (inheritedIgnored(SIGINT) or inheritedIgnored(SIGQUIT)) or
        getEnv(reexecMark) == "1":
      return
    signal(SIGINT, SIG_DFL)
    signal(SIGQUIT, SIG_DFL)
    putEnv(reexecMark, "1")
    let exe = getAppFilename()
    let argv = allocCStringArray(@[exe] & commandLineParams())
    discard execv(cstring(exe), argv)
    quit("cannot re-exec the test with SIGINT and SIGQUIT at their default: " &
      $strerror(errno), 1)
