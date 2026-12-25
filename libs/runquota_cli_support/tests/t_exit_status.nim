## `exitWithStatus` ends the process with the status it is given, and a status
## that does not fit in the eight bits POSIX passes on never reads as success.
##
## NO MOCKS: each case is a real process, this test's own executable asked to
## end with one status.
## CONTROL: the same statuses through Nim's `quit`, which turns 137 into 127.
## Mutation: drop the 255 line in `exitWithStatus`; 256, 512 and -256 arrive as
## 0 and the second case fails.
import std/[os, osproc, strutils, unittest]

import runquota_cli_support/run_command

const EndVerb = "fixture-end-with"

when isMainModule:
  let params = commandLineParams()
  if params.len == 3 and params[0] == EndVerb:
    if params[1] == "quit": quit(parseInt(params[2]))
    exitWithStatus(parseInt(params[2]))

proc ended(how: string; status: int): int =
  execCmdEx(quoteShellCommand([getAppFilename(), EndVerb, how,
      $status])).exitCode

suite "the status a command ends with":
  test "every status from 0 to 255 is passed on unchanged":
    for status in [0, 1, 2, 126, 127, 128, 137, 143, 255]:
      checkpoint $status
      check ended("helper", status) == status

  when defined(posix):
    test "a status that does not fit is 255, never 0":
      for status in [256, 512, 300, -1, -256]:
        checkpoint $status
        check ended("helper", status) == 255

    test "control: quit narrows 137 to 127":
      check ended("quit", 137) == 127
