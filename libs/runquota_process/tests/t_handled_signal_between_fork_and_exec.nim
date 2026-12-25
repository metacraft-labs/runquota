## A signal the launcher handles, sent to the child between fork and exec,
## ends the command before it starts: SIGQUIT, SIGALRM, SIGUSR1, SIGUSR2,
## SIGXCPU and SIGXFSZ (the jobserver bridge client's), and SIGTERM as before.
##
## THE DEFECT. Until its exec the child still runs the launcher's own signal
## handlers. SIGTERM, SIGHUP and SIGINT were blocked in that window and set
## to their default, but a launcher handles more than these: the jobserver
## bridge's client keeps SIGQUIT and forwards SIGALRM, SIGUSR1, SIGUSR2,
## SIGXCPU and SIGXFSZ. One of those that reached the child before its exec
## ran the launcher's handler IN THE CHILD, the exec dropped it, and the
## command ran to its end.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * Each of them, handled by the launcher and sent to the held child, ends
##   the command before it starts, at its default action. Mutations: not
##   blocking it around the fork; not setting it to its default in the child.
## * One the launcher only IGNORES stays ignored for the command, as it would
##   without a launcher: the command sends it to itself and lives on.
##   Mutation: setting every one to its default.
##
## THE ONE STAND-IN: the window is a fraction of a millisecond, so this binary
## is compiled (`t_handled_signal_between_fork_and_exec.nims`) so that a child
## waits there for a file. The launch, the signals and the exec are real.

import ../../../tests/support/reasoned_skip

when defined(posix):
  import std/[monotimes, os, posix, strutils, tempfiles, times, unittest]

  import runquota_process
  import ../../../tests/support/sigint_default

  # Started as a background job, this test has SIGQUIT (and SIGINT) ignored,
  # and the launcher rightly keeps an inherited ignore for every command it
  # starts: re-exec once with both at their default.
  startWithSigintDefault()

  var handledHere {.volatile.}: cint = 0

  proc launcherHandler(sig: cint) {.noconv.} =
    ## What a launcher's handler does in effect: keeps the signal.
    handledHere = sig

  # SIGQUIT, SIGXCPU and SIGXFSZ dump core at their default: not here.
  var rlimitCore {.importc: "RLIMIT_CORE", header: "<sys/resource.h>".}: cint
  var noCore = RLimit(rlim_cur: 0, rlim_max: 0)
  discard setrlimit(rlimitCore, noCore)

  type Outcome = object
    held, sent, ran, signaled: bool
    signal, exitCode: int

  proc awaitFile(path: string): bool =
    let deadline = getMonoTime() + initDuration(seconds = 15)
    while getMonoTime() < deadline:
      if fileExists(path) and readFile(path).len > 0:
        return true
      sleep(5)
    false

  proc inWindow(sig: cint; disposition: string): Outcome =
    ## Launches a command that leaves a mark, with `sig` handled by this
    ## launcher (`disposition` "handled") or ignored ("ignored"), sends `sig`
    ## to the child while it is held between fork and exec, lets it go, and
    ## reports how it ended. NO `check` HERE: the cases check what it returns.
    let root = createTempDir("rqhandled", "")
    defer: removeDir(root)
    putEnv("RUNQUOTA_TEST_HOLD_DIR", root)
    if disposition == "ignored": signal(sig, SIG_IGN)
    else: signal(sig, launcherHandler)
    defer: signal(sig, SIG_DFL)
    # An ignored signal is discarded where it is sent, so the command sends it
    # to itself: it lives on only when it inherited the ignore.
    let script = (if disposition == "ignored": "kill -" & $sig &
        " $$; " else: "") &
      "echo > \"$1/ran\""
    var child = launchProcess(commandSpec(["/bin/sh", "-c", script, "sh",
      root], stdio = inheritStdio, createProcessGroup = true))
    defer: child.close()
    result.held = awaitFile(root / "held")
    var pid = 0
    try:
      pid = parseInt(readFile(root / "held").strip())
    except CatchableError:
      discard
    result.sent = pid > 0 and posix.kill(Pid(pid), sig) == 0
    sleep(100)
    writeFile(root / "go", "")
    let completion = child.waitForCompletion(timeout = 20_000)
    result.signaled = completion.signaled
    result.signal = completion.signal
    result.exitCode = completion.exitCode
    result.ran = fileExists(root / "ran")

  template endsBeforeItStarts(outcome: Outcome; sig: cint) =
    ## A TEMPLATE, so that each `check` fails the case it is in; `outcome` is
    ## evaluated once.
    let o = outcome
    checkpoint $o
    check o.held
    check o.sent
    check not o.ran
    check o.signaled
    check o.signal == int(sig)

  suite "a handled signal between fork and exec":
    for (name, sig) in [("SIGQUIT", SIGQUIT), ("SIGALRM", SIGALRM),
        ("SIGUSR1", SIGUSR1), ("SIGUSR2", SIGUSR2), ("SIGXCPU", SIGXCPU),
        ("SIGXFSZ", SIGXFSZ)]:
      test name & " handled by the launcher, to the child in the window: the command never runs":
        endsBeforeItStarts(inWindow(sig, "handled"), sig)

    test "SIGUSR1 only ignored by the launcher stays ignored: the command runs":
      let o = inWindow(SIGUSR1, "ignored")
      checkpoint $o
      check o.held
      check o.sent
      check o.ran
      check not o.signaled

    test "SIGTERM handled by the launcher, in the window: the command never runs (as before)":
      endsBeforeItStarts(inWindow(SIGTERM, "handled"), SIGTERM)
else:
  platformUnavailable("t_handled_signal_between_fork_and_exec", "POSIX",
    "signal dispositions across fork and exec are POSIX")
