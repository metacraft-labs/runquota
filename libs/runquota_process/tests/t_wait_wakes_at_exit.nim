## A launcher's wait for its command ends at the command's exit, not at the
## next tick of a timer, and wakes otherwise only when something it does is
## due.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * With nothing to sample, a command that runs 300 ms is waited for with a
##   handful of wake-ups, not one per 10 ms (`LaunchedProcess.waitWakeups`):
##   the wait blocks on the root's exit descriptor (`exit_watch`).
##   Mutation: the old 10 ms sleep (about 30 wake-ups).
## * The exit is noticed promptly with inherited stdio (how `runquota run`
##   launches, so no pipe hang-up can wake the wait): the time from the
##   command's last act to the wait's return has a median well under the
##   old loop's (about 5 ms, up to 10). Mutation: the old 10 ms sleep.
## * With `tree-sampling` on, the wait still wakes for each sample due
##   (every 100 ms), and the samples are taken. Mutation: blocking on the
##   exit alone (no sample would be taken before the exit).
## * Output on a captured pipe is still drained while the command runs,
##   and a command that leaves a descendant holding its output pipe still
##   completes (the bounded drain after the root is reaped).
## * The exit descriptor is closed once the root is reaped.
##
## NO MOCKS: real child processes (this test binary, re-invoked) and the
## real launcher. POSIX: Windows waits on its process handle, covered by
## the Windows suite.

import std/[algorithm, os, strutils, times, unittest]

import runquota_process

const
  StampArgument = "--stamp-then-exit"
  OutputArgument = "--print-lines"

when defined(posix):
  if paramCount() >= 2 and paramStr(1) == StampArgument:
    # The command's last act: write down when, then exit at once.
    writeFile(paramStr(2), $epochTime())
    quit(0)
  if paramCount() >= 1 and paramStr(1) == OutputArgument:
    for i in 0 ..< 5:
      echo "line ", i
      sleep(40)
    quit(0)

  proc withMeasurement(value: string; body: proc ()) =
    let had = existsEnv("RUNQUOTA_MEASUREMENT")
    let prior = getEnv("RUNQUOTA_MEASUREMENT")
    if value.len > 0: putEnv("RUNQUOTA_MEASUREMENT", value)
    else: delEnv("RUNQUOTA_MEASUREMENT")
    try: body()
    finally:
      if had: putEnv("RUNQUOTA_MEASUREMENT", prior)
      else: delEnv("RUNQUOTA_MEASUREMENT")

  suite "a launcher's wait ends at the command's exit":
    test "few wake-ups for a command with nothing to sample":
      withMeasurement("all=off", proc () =
        var child = launchProcess(commandSpec(["/bin/sh", "-c", "sleep 0.3"],
          stdio = inheritStdio))
        let watched = child.exitWatchFd >= 0
        let completion = child.waitForCompletion(30_000)
        checkpoint "wake-ups " & $child.waitWakeups & ", exit descriptor " &
          $watched
        check completion.exited and completion.exitCode == 0
        if watched:
          check child.waitWakeups <= 4
          check child.exitWatchFd < 0     # closed once the root is reaped
        else:
          echo "SKIPPED wake-up bound: no exit descriptor on this kernel"
        child.close())

    test "the exit is noticed promptly":
      withMeasurement("all=off", proc () =
        # Inherited stdio, as `runquota run` launches: no pipe whose
        # hang-up could wake the wait, so only the exit itself can.
        var delays: seq[float]
        let stampFile = getTempDir() / ("rq-wait-stamp-" & $getCurrentProcessId())
        defer: removeFile(stampFile)
        for i in 0 ..< 15:
          var child = launchProcess(commandSpec([getAppFilename(),
            StampArgument, stampFile], stdio = inheritStdio))
          let completion = child.waitForCompletion(30_000)
          let returned = epochTime()
          child.close()
          check completion.exited and completion.exitCode == 0
          let stamp = try: parseFloat(readFile(stampFile).strip())
                      except ValueError, IOError: returned
          delays.add((returned - stamp) * 1000.0)
        delays.sort()
        let median = delays[delays.len div 2]
        checkpoint "delays (ms): " & $delays
        check median < 3.0)

    test "tree samples are still taken while the wait blocks":
      withMeasurement("tree-sampling=on", proc () =
        var child = launchProcess(commandSpec(["/bin/sh", "-c", "sleep 0.45"],
          stdio = inheritStdio))
        let completion = child.waitForCompletion(30_000)
        checkpoint "wake-ups " & $child.waitWakeups
        check completion.exited
        # One sample every 100 ms over 450 ms: the wait woke for them.
        check completion.peakResidentMemoryBytes > 0'u64
        check child.waitWakeups >= 3
        check child.waitWakeups <= 12
        child.close())

    test "captured output is drained, and a held pipe still completes":
      withMeasurement("all=off", proc () =
        var child = launchProcess(commandSpec([getAppFilename(),
          OutputArgument]))
        let completion = child.waitForCompletion(30_000)
        child.close()
        check completion.exited
        check completion.stdout.count("line ") == 5
        # A descendant keeps the pipe open past the root's exit.
        var held = launchProcess(commandSpec(["/bin/sh", "-c",
          "(sleep 2 &) ; echo root-done"]))
        let started = epochTime()
        let heldCompletion = held.waitForCompletion(30_000)
        held.close()
        check heldCompletion.exited
        check "root-done" in heldCompletion.stdout
        check epochTime() - started < 2.0)

when not defined(posix):
  import ../../../tests/support/reasoned_skip
  platformUnavailable(
    "t_wait_wakes_at_exit", "POSIX",
    "the wait under test is the POSIX launcher's; Windows waits on its process handle, covered by the Windows suite")
