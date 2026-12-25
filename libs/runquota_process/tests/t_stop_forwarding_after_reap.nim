## A stop signal forwarded after the command's root is reaped reaches nobody.
##
## THE DEFECT. A launcher forwards SIGTERM and SIGHUP to its command's pid
## and SIGINT to its process group, by number. The wait that reaps the root
## returned first, and only then did the launcher clear its target. In
## between, the number was free, and a forward could stop whatever process
## the kernel gave it to next.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * After the reap, a forwarded signal is not sent, to the pid or to the
##   group: it is kept as pending. Mutations: the reap not calling
##   `beforeReap` (the old order); `endForwarding` not clearing the group.
## * Before the reap, the same handler still stops the command (the control:
##   a forwarder that never sends would pass the cases above).
## * A SIGINT kept before the launch goes to the group, not the pid.
##   Mutation: the kept signal always sent to the pid.
## * The launcher's own pid and group are refused as targets. Mutation: no
##   refusal.
## * A launcher with stop handlers of its own (installed with `signal` or a
##   wrapper of it) launches through `launchForwarding` or gives its command
##   a `beforeReap`. Red before the jobserver bridge's client moved to
##   `launchForwarding`, and before the jobserver verb set its hook;
##   mutation: a launcher calling `launchProcess` beside its handlers.
## * No launcher sets the targets or the hook itself: only
##   `launchForwarding` does, so no launch path can forget the hook.
##   Mutation: a launcher calling `launchProcess` and `forwardStopTo`.
##
## THE ONE STAND-IN: no test can make the kernel give the freed number to a
## stranger, so the cases check that nothing is SENT once the root is
## reaped (`stopsSentForTests`), which is what would reach the stranger.
## The launch, the wait, the reap and the handlers are the real ones.

import ../../../tests/support/reasoned_skip

when defined(posix):
  import std/[os, posix, strutils, unittest]

  import runquota_process
  import runquota_process/stop_forwarding
  import ../../../tests/support/sigint_default

  # Started with SIGINT ignored, every command this test launches would
  # keep it ignored (the launcher's rule): re-exec once with the default.
  startWithSigintDefault()

  let sleepExe = findExe("sleep", followSymlinks = false)
  doAssert sleepExe.len > 0, "the test needs `sleep` on PATH"

  proc started(argv: openArray[string]): LaunchedProcess =
    launchForwarding(commandSpec(argv, stdio = inheritStdio,
      createProcessGroup = true))

  suite "stop signals after the reap":
    test "a SIGTERM after the reap is kept, not sent to the old pid":
      resetStopForTests()
      var child = started(["/bin/sh", "-c", "exit 0"])
      let completion = child.waitForCompletion()
      child.close()
      check completion.exited
      let sentBefore = stopsSentForTests()
      forwardStop(SIGTERM)
      check stopsSentForTests() == sentBefore
      check pendingStop() == SIGTERM
      check stopTargetForTests() == (0, 0)

    test "a SIGINT after the reap is kept, not sent to the old group":
      resetStopForTests()
      var child = started(["/bin/sh", "-c", "exit 0"])
      check child.processGroupId == child.pid
      let completion = child.waitForCompletion()
      child.close()
      check completion.exited
      let sentBefore = stopsSentForTests()
      forwardStopToGroup(SIGINT)
      check stopsSentForTests() == sentBefore
      check pendingStop() == SIGINT
      check stopTargetForTests() == (0, 0)

    test "before the reap the same handler stops the command (control)":
      resetStopForTests()
      var child = started([sleepExe, "30"])
      forwardStop(SIGTERM)
      let completion = child.waitForCompletion()
      child.close()
      check stopsSentForTests() == 1
      check completion.signaled
      check completion.signal == int(SIGTERM)
      check pendingStop() == 0

    test "a SIGINT kept before the launch goes to the group, not the pid":
      resetStopForTests()
      # The pid target and the group target are two different commands, so
      # where the kept signal lands says which one it was sent to.
      var pidOne = launchProcess(commandSpec([sleepExe, "30"],
        stdio = inheritStdio, createProcessGroup = true))
      var groupOne = launchProcess(commandSpec([sleepExe, "30"],
        stdio = inheritStdio, createProcessGroup = true))
      forwardStopToGroup(SIGINT)
      forwardStopTo(pidOne.pid, groupOne.processGroupId)
      endForwarding()
      let inGroup = groupOne.waitForCompletion()
      groupOne.close()
      var status: cint = 0
      let pidOneStillRuns = waitpid(Pid(pidOne.pid), status, WNOHANG) == 0
      discard kill(Pid(pidOne.pid), SIGKILL)
      discard pidOne.waitForCompletion()
      pidOne.close()
      check inGroup.signaled
      check inGroup.signal == int(SIGINT)
      check pidOneStillRuns

    test "the launcher's own pid and group are never targets":
      resetStopForTests()
      forwardStopTo(int(getpid()), int(getpgrp()))
      check stopTargetForTests() == (0, 0)
      forwardStopTo(4_000_000, int(getpgrp()))
      check stopTargetForTests() == (4_000_000, 0)
      resetStopForTests()
      check stopTargetForTests() == (0, 0)

    test "only launchForwarding sets the targets and the hook":
      # Every line of launcher code that sets a target or the hook, outside
      # the forwarding module: only `launchForwarding`'s two, the reap that
      # clears the hook once it has run, and `runquota run`'s test-facing
      # `childStarted`, which no launcher calls.
      let root = currentSourcePath().parentDir / ".." / ".." / ".."
      let allowed = [
        ("runquota_process.nim", "result.beforeReap = endForwarding"),
        ("runquota_process.nim", "child.beforeReap = nil"),
        ("jobserver_command.nim", "child.beforeReap = endJobForwarding"),
        ("runquota_process.nim", "forwardStopTo(result.pid,"),
        ("run_command.nim", "proc childStarted*(pid: int) ="),
        ("run_command.nim", "forwardStopTo(pid)")]
      var offenders: seq[string]
      var scanned = 0
      for dir in ["apps", "libs"]:
        for path in walkDirRec(root / dir):
          if not path.endsWith(".nim") or "/tests/" in path or
              path.endsWith("stop_forwarding.nim"):
            continue
          inc scanned
          var n = 0
          for line in readFile(path).splitLines():
            inc n
            let code = line.strip
            if code.startsWith("#"): continue
            if "forwardStopTo(" in code or ".beforeReap =" in code or
                "childStarted(" in code:
              if (path.extractFilename, code) notin allowed:
                offenders.add(path & ":" & $n & ": " & code)
      check scanned > 20
      check offenders.len == 0
      if offenders.len > 0: echo offenders.join("\n")

    test "a launcher with its own stop handlers ends forwarding before the reap":
      # A module that installs signal handlers of its own (`signal(SIG..,
      # handler)`, or through a wrapper of `signal` such as
      # `swapDisposition`) and starts its command with `launchProcess` keeps
      # a target the reap does not end, unless it gives the command a
      # `beforeReap` of its own. Outside this module and the launcher
      # library itself, every one launches through `launchForwarding` or
      # sets that hook.
      let root = currentSourcePath().parentDir / ".." / ".." / ".."
      var offenders: seq[string]
      var scanned = 0
      for dir in ["apps", "libs"]:
        for path in walkDirRec(root / dir):
          if not path.endsWith(".nim") or "/tests/" in path or
              path.endsWith("stop_forwarding.nim") or
              path.endsWith("/runquota_process.nim"):
            continue
          inc scanned
          var handlers, launches, ends = false
          for line in readFile(path).splitLines():
            let code = line.strip
            if code.startsWith("#") or code.startsWith("##"): continue
            if "launchProcess(" in code: launches = true
            if "launchForwarding(" in code or ".beforeReap =" in code:
              ends = true
            for installer in ["signal(", "swapDisposition("]:
              let at = code.find(installer)
              if at >= 0:
                let args = code[at + installer.len .. ^1]
                let comma = args.find(',')
                if comma > 0:
                  let handler = args[comma + 1 .. ^1].strip
                  if handler.len > 0 and handler[0] in {'a' .. 'z'}:
                    handlers = true
          if handlers and launches and not ends:
            offenders.add(path)
      check scanned > 20
      check offenders.len == 0
      if offenders.len > 0: echo offenders.join("\n")
else:
  platformUnavailable("t_stop_forwarding_after_reap", "POSIX",
    "stop signals are forwarded by pid and process group on POSIX")
