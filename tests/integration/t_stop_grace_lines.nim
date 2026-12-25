## The stop grace a launcher uses, and the lines it says about the step's own
## leaf (protocol spec, "A step ends with its launcher's stop", What a user
## sees).
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * `--stop-grace` takes 0 to 3600 seconds, whole or decimal, and refuses
##   anything else. Mutation: no upper bound (3601 accepted).
## * `RUNQUOTA_STOP_GRACE` applies when no `--stop-grace` was given; a value
##   that is not a number leaves the default AND says so. Mutation: a bad
##   value silently taken as 0 (the step would be killed at once).
## * A stop whose grace ran out says how many processes were ended and
##   names them; a normal end that left processes names them and says they
##   go on without a lease; a leaf still held says the lease stays held.
##   Negative control: a step that ended within its grace, with nothing
##   left, gives no line at all.

import std/[os, strutils, unittest]
import runquota_exec
import runquota_process
import runquota_cli_support/run_command

suite "stop grace and leaf lines":
  test "--stop-grace values":
    check parseStopGrace("5") == 5000
    check parseStopGrace("0") == 0
    check parseStopGrace("0.5") == 500
    check parseStopGrace(" 12 ") == 12000
    check parseStopGrace("3600") == 3_600_000
    check parseStopGrace("3601") == -1
    check parseStopGrace("-1") == -1
    check parseStopGrace("nan") == -1
    check parseStopGrace("5s") == -1
    check parseStopGrace("") == -1

  test "the variable, the default, and a bad value said":
    var problem = ""
    delEnv(StopGraceEnvVar)
    check stopGraceMillisFor(-1, problem) == DefaultStopGraceMillis
    check problem == ""
    putEnv(StopGraceEnvVar, "2")
    check stopGraceMillisFor(-1, problem) == 2000
    # The option wins over the variable.
    check stopGraceMillisFor(700, problem) == 700
    putEnv(StopGraceEnvVar, "soon")
    check stopGraceMillisFor(-1, problem) == DefaultStopGraceMillis
    check StopGraceEnvVar in problem
    check "soon" in problem
    delEnv(StopGraceEnvVar)

  test "a stop whose grace ran out is said, with the names":
    let lines = leafSettleLines("runquota run", LeafSettle(stopped: true,
      killedCount: 3, killedNames: "41:sh, 42:sleep, 43:sleep",
      leafEmpty: true), 5000)
    check lines.len == 1
    check lines[0].startsWith("runquota run: stopped; 3 processes")
    check "5 s stop grace" in lines[0]
    check "41:sh" in lines[0]

  test "leftovers at a normal end are named, not ended":
    let lines = leafSettleLines("runquota acquire", LeafSettle(
      leftoverCount: 1, leftoverNames: "77:daemon", leafEmpty: true), 5000)
    check lines.len == 1
    check "left 1 processes running (77:daemon)" in lines[0]
    check "without a lease" in lines[0]

  test "a leaf still held says the lease stays held":
    let lines = leafSettleLines("runquota run", LeafSettle(stopped: true,
      killedCount: 1, killedNames: "9:x", leafEmpty: false), 2500)
    check lines.len == 2
    check "2.5 s stop grace" in lines[0]
    check "lease stays held" in lines[1]

  test "control: a step that ended within its grace gives no line":
    check leafSettleLines("runquota run", LeafSettle(stopped: true,
      leafEmpty: true), 5000).len == 0
    check leafSettleLines("runquota run", LeafSettle(leafEmpty: true),
      5000).len == 0

  test "runquota run takes --stop-grace, and refuses a bad one":
    var options: RunOptions
    var error = ""
    check parseRunArgs(@["--stop-grace", "1.5", "--", "true"], options, error)
    check options.stopGraceMillis == 1500
    check parseRunArgs(@["--", "true"], options, error)
    check options.stopGraceMillis == -1 # not given: the variable or default
    check not parseRunArgs(@["--stop-grace", "later", "--", "true"], options,
      error)
    check "--stop-grace" in error
    check not parseRunArgs(@["--stop-grace"], options, error)

when defined(posix):
  import std/posix
  import runquota_process/stop_forwarding

  proc inFork(body: proc (): int): int =
    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      var code = 99
      try: code = body()
      except CatchableError: code = 98
      exitnow(cint(code))
    var status: cint
    while waitpid(pid, status, 0) < 0 and errno == EINTR: discard
    if WIFEXITED(status): int(WEXITSTATUS(status)) else: 200

  suite "run's own handlers and nohup":
    test "started with SIGHUP ignored, run's SIGHUP starts no stop grace":
      check inFork(proc (): int =
        signal(SIGHUP, SIG_IGN) # as `nohup` starts it
        resetTerminationForTests()
        installSignalForwardingForTests()
        discard kill(getpid(), SIGHUP)
        sleep(50)
        if stopArrivedMonoNs() != 0: return 1
        0) == 0

    test "control: started with SIGHUP handled, a SIGHUP is a stop":
      check inFork(proc (): int =
        signal(SIGHUP, SIG_DFL)
        resetTerminationForTests()
        installSignalForwardingForTests()
        discard kill(getpid(), SIGHUP)
        sleep(50)
        if stopArrivedMonoNs() == 0: return 1
        0) == 0
