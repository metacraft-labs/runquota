## A PARENT LEASE TAKEN UNDER ONE DAEMON RUN IS REFUSED BY THE NEXT RUN
## (the user book's "Running leases across a restart", and the nesting
## paragraph of `runquota jobserver` in `usage_guide/cli.md`).
##
## THE DEFECT: `RUNQUOTA_PARENT_LEASE` held a bare lease id, and lease ids
## restart at 1 with every daemon run. A nested client that outlived a
## restart, still carrying the old run's value, was accepted by the new
## daemon as a sub-lease of whatever lease of the same owner now had that id:
## it ran inside a reservation that was not its own.
##
## THE SCENE:
##
## 1. Daemon run 1: `runquota acquire -- CMD` takes a lease, and CMD writes
##    the `RUNQUOTA_PARENT_LEASE` its launcher gave it.
## 2. Run 1 stops; run 2 starts on the same endpoint, and the same user's
##    `runquota acquire -- CMD` takes a lease there, which (a precondition
##    the test checks) has the SAME lease id, and keeps running.
## 3. `runquota jobserver` with run 1's value asks for a sub-lease: it is
##    refused with `invalid argument` (the jobserver says the variable
##    "cannot be used" and takes a host lease instead).
##
## Negative control: under run 2, run 2's own value gets its sub-lease.
##
## NO MOCKS: the built binaries and the real nesting path (`acquire` sets the
## variable, `jobserver` reads it). POSIX only: `runquota jobserver` serves a
## FIFO here, and the scene restarts the daemon with POSIX signals.

when defined(posix):
  import std/[os, osproc, strtabs, strutils, unittest]

  import daemon_restart_fixture

  proc leaseIdOf(value: string): string =
    ## The lease id a `RUNQUOTA_PARENT_LEASE` value names, however the value
    ## spells the run it was granted under: the leading decimal digits.
    for ch in value:
      if ch notin {'0' .. '9'}: break
      result.add(ch)

  proc parentLeaseUnderRun(scene: RestartScene; file: string;
                           holdSeconds: int): Process =
    ## A lease whose command records `RUNQUOTA_PARENT_LEASE` in `file` and
    ## then holds the lease for `holdSeconds`.
    scene.startRunquota(acquireArgs("parent", ["sh", "-c",
      "printf '%s' \"$RUNQUOTA_PARENT_LEASE\" > '" & file & "'; sleep " &
      $holdSeconds], cpuMilli = 2000))

  proc jobserverWithParent(scene: RestartScene; value: string):
      tuple[code: int, output: string] =
    let env = newStringTable(modeCaseSensitive)
    for key, item in scene.env.pairs: env[key] = item
    env["RUNQUOTA_PARENT_LEASE"] = value
    scene.runquota(["jobserver", "--width", "1", "--verbose", "--", "true"],
      env = env)

  suite "a parent lease from another daemon run":
    test "is refused with invalid argument even when the next run has " &
        "granted a lease with the same id to the same owner":
      var scene = newScene("rqplr")
      defer: scene.cleanup()
      scene.startDaemon()
      let firstFile = scene.root / "run1.parent"
      let first = scene.parentLeaseUnderRun(firstFile, 0)
      defer: killAndClose(first)
      prerequisite awaitFile(firstFile), "run 1's command did not start"
      check first.finishedWithin(GrantBudgetMillis)
      let staleValue = readFile(firstFile).strip()
      discard scene.stopDaemon()

      scene.startDaemon()
      let secondFile = scene.root / "run2.parent"
      let second = scene.parentLeaseUnderRun(secondFile, 120)
      defer: killAndClose(second)
      prerequisite awaitFile(secondFile), "run 2's command did not start"
      let currentValue = readFile(secondFile).strip()
      checkpoint "run 1 value: " & staleValue & "; run 2 value: " &
        currentValue
      # THE ALIAS THE DEFECT NEEDS: the same id, the same owner, a live lease.
      prerequisite leaseIdOf(staleValue).len > 0 and
        leaseIdOf(staleValue) == leaseIdOf(currentValue),
        "run 2's lease does not have run 1's id: " & staleValue & " vs " &
          currentValue

      let stale = scene.jobserverWithParent(staleValue)
      checkpoint "jobserver with run 1's value: " & stale.output
      check stale.code == 0
      check "cannot be used" in stale.output
      check "another daemon run" in stale.output
      # No sub-lease line: the jobserver ran on a host lease of its own.
      check " of parent lease " notin stale.output

    test "negative control: the same reference under the run that granted " &
        "it gets its sub-lease":
      var scene = newScene("rqpln")
      defer: scene.cleanup()
      scene.startDaemon()
      let file = scene.root / "run.parent"
      let holder = scene.parentLeaseUnderRun(file, 120)
      defer: killAndClose(holder)
      prerequisite awaitFile(file), "the parent's command did not start"
      let value = readFile(file).strip()
      let nested = scene.jobserverWithParent(value)
      checkpoint "jobserver with the current value: " & nested.output
      check nested.code == 0
      check "sub-lease" in nested.output
      check "of parent lease " & leaseIdOf(value) in nested.output
      check "cannot be used" notin nested.output
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_parent_lease_from_another_run_is_refused", "POSIX",
    "runquota jobserver serves a FIFO here and the scene uses POSIX signals")
