## `stats summary` leaves a run's duration out when the command exited, the row
## has a lease and is `degraded`. It reads that as "the tree outlived the
## command". This holds only while nothing else makes such a row `degraded`.
##
## THIS TEST IS MEANT TO GO RED WHEN A SECOND CAUSE IS ADDED. Do not add the
## cause to the lists below. Give `stats summary` something to tell the two
## apart (`treeOutlivedRoot`), then change what is pinned here.
##
## The way from the launcher to the row has three steps, one case each:
## * the completion: every field of `ProcessCompletion`, and every pair, is
##   changed on a command that exited; only `leafCpuBeyondTotals` may mark it;
## * the finish: every field of `LeaseFinishedMessage`; only `partialTree` may
##   make the row `degraded`;
## * between and after them the value is passed on, not computed: read from the
##   source, because an `or` at a call site shows in no return value.
##
## The RUN's verdict (`run_capture_completeness`) is another column: it is
## `degraded` whenever any observation of the run was dropped, which says
## nothing about one execution. `t_stats_cli_verbs.nim` has such a run.
##
## Falsifying mutations: `figuresCoverPartOfTree` or `executionCompleteness`
## also true for another field; `or` added at a call site or in the row.
import std/[algorithm, os, sequtils, strutils, unittest]

import runquota_core
import runquota_daemon
import runquota_exec
import runquota_observation_store
import runquota_process
import runquota_protocol

const repoRoot = currentSourcePath().parentDir.parentDir.parentDir

proc change[T](value: var T) =
  ## Another value of the field's type; the largest, so that no threshold is
  ## missed. Types not named here do not compile: a new kind of field must be
  ## thought of.
  when T is bool: value = not value
  elif T is enum: value = high(T)
  elif T is SomeInteger: value = high(T)
  elif T is string: value = "changed"
  elif T is seq: value.setLen(1)
  elif T is SessionId or T is LeaseId: value = T(high(uint64))
  elif T is LeaseFinish: value = failed(3'u32)
  elif T is object:
    for part in value.fields: change(part)
  else: {.error: "say how to change a " & $T.}

proc fieldNames[T](value: T): seq[string] =
  for name, _ in value.fieldPairs: result.add(name)

proc changed[T](value: T; names: varargs[string]): T =
  result = value
  for name, field in result.fieldPairs:
    if name in names: change(field)

proc exitedDegraded(value: ProcessCompletion): bool =
  var completion = value
  if completion.signaled:
    # As a wait reports it: a signal has a number, and the command did not
    # exit. "Signalled by 0, and exited" is a state no launcher sees.
    completion.exited = false
    completion.signal = 15
  observationTermination(completion.finishOutcome()) == tExited and
    completion.figuresCoverPartOfTree()

suite "a leased run that exited is degraded for one reason":
  test "of all a launcher knows of a run, only the leaf's CPU marks it":
    let exited = ProcessCompletion(exited: true)
    check not exited.exitedDegraded()
    check exited.changed("leafCpuBeyondTotals").exitedDegraded()
    let others = exited.fieldNames().filterIt(it != "leafCpuBeyondTotals")
    # The control: the walk really sees the fields.
    check others.len > 20 and "signaled" in others and "totals" in others
    var causes: seq[string] = @[]
    for i, first in others:
      for second in others[i .. ^1]:
        if exited.changed(first, second).exitedDegraded():
          causes.add(first & "+" & second)
    check causes == newSeq[string]()

  test "of all a finish says, only `partialTree` makes the row degraded":
    let finish = LeaseFinishedMessage(finish: succeeded())
    check executionCompleteness(finish) == ccComplete
    var causes: seq[string] = @[]
    for name in finish.fieldNames():
      if executionCompleteness(finish.changed(name)) != ccComplete:
        causes.add(name)
    check causes == @["partialTree"]

  test "the mark is passed on as it is":
    # Every place that states it, in the launchers, and what the row takes.
    var stated, taken: seq[string] = @[]
    for path in walkDirRec(repoRoot / "libs"):
      if not path.endsWith(".nim") or "/src/" notin path.replace('\\', '/'):
        continue
      for line in readFile(path).splitLines():
        let text = line.strip()
        if text.startsWith("partialTree = ") and "completion" in text:
          stated.add(text.strip(chars = {',', ')'}, leading = false))
        if path.endsWith("runquota_daemon.nim") and
            text.startsWith("captureCompleteness: "):
          taken.add(text.strip(chars = {','}, leading = false))
    check stated.len >= 5
    check stated.deduplicate() ==
      @["partialTree = completion.figuresCoverPartOfTree("]
    # The run rows, the leased row and the rows of runs without a daemon.
    check taken.sorted().deduplicate() ==
      @["captureCompleteness: ccComplete",
        "captureCompleteness: executionCompleteness(finish)",
        "captureCompleteness: msg.completeness"]
