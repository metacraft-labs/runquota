## A NESTED CLIENT WHOSE PARENT WAS RECHARGED AFTER A DAEMON CRASH RUNS
## INSIDE THAT PARENT (the user book's "Running leases across a restart" and
## the nesting rules in `usage_guide/cli.md`).
##
## THE DEFECT: a supervising client's `RUNQUOTA_PARENT_LEASE` names its
## lease and the daemon run that granted it. After that daemon crashed, the
## next run charges the lease again from the lease file (a recharged,
## `supervisor_lost` lease) but refused every reference from the run before
## as "granted by another daemon run". A nested `runquota run` then took a
## host lease, which queued behind its own parent's recharged reservation:
## on a budget the parent holds whole, the build never ended.
##
## THE SCENE:
##
## 1. Daemon run 1, an 8-CPU budget. `runquota run --width 8 -- CMD` holds
##    all of it; CMD waits for a go file.
## 2. Run 1 is killed with SIGKILL and run 2 starts on the same endpoint. It
##    recharges the outer lease (a precondition the test checks).
## 3. CMD, released, runs `runquota run --width 1` under `timeout 20`. It must
##    be granted as a sub-lease of the recharged lease and run.
##
## Before the fix the nested run queued until `timeout` ended it (exit 124).
## The other half of the rule, a reference from another run that is NOT
## recharged here still being refused and falling back to a host lease, is
## `t_parent_lease_from_another_run_is_refused`.
##
## NO MOCKS: the built binaries, a real socket, a real SIGKILL and the real
## lease file. POSIX only, as the restart fixture.

when defined(posix):
  import std/[json, os, strutils, unittest]

  import daemon_binary
  import daemon_restart_fixture

  proc awaitRunningLease(scene: RestartScene; budgetMillis: int): int64 =
    ## The id of the one running lease once it has reported its child
    ## (`LeaseRunning` answered), or -1. Crashing earlier would make the
    ## launcher end its child, as the lost-report rule says, and the scene
    ## would test nothing.
    var waited = 0
    while waited < budgetMillis:
      for lease in scene.leasesJson(){"leases"}.getElems():
        if lease{"state"}.getStr() == "running":
          return lease{"id"}.getBiggestInt()
      sleep(50)
      waited += 50
    -1

  suite "a nested client under a parent recharged after a crash":
    test "is granted a sub-lease of the recharged parent and runs":
      var scene = newScene("rqrch")
      defer: scene.cleanup()
      scene.startDaemon()
      let root = scene.root
      let script = root / "outer.sh"
      writeFile(script, "#!/bin/sh\n" &
        "printf '%s' \"$RUNQUOTA_PARENT_LEASE\" > '" & root / "parent" & "'\n" &
        "echo started > '" & root / "started" & "'\n" &
        # Bounded, so a failed test leaves no shell waiting behind it.
        "n=0; while [ ! -e '" & root / "go" & "' ] && [ $n -lt 1200 ]; " &
        "do sleep 0.1; n=$((n + 1)); done\n" &
        "timeout -k 2 20 '" & cliPath() & "' run --width 1 --stats-key " &
        "nested -- sh -c \"'" & cliPath() & "' leases --json > '" &
        root / "leases.json" & "'\" > '" & root / "nested.out" & "' 2>&1\n" &
        "echo $? > '" & root / "nested.rc" & "'\n")
      let outer = scene.startRunquota(["run", "--width",
        $(BudgetCpuMilli div 1000), "--stats-key", "outer", "--", "sh",
        script])
      defer: killAndClose(outer)
      prerequisite awaitFile(root / "started"), "the outer command did not start"
      prerequisite scene.awaitRunningLease(GrantBudgetMillis) > 0,
        "the outer lease never reported its child: " & $scene.leasesJson()

      scene.crashDaemon()
      scene.startDaemon()
      var rechargedId = -1'i64
      for lease in scene.leasesJson(){"leases"}.getElems():
        if lease{"recharged"}.getBool():
          rechargedId = lease{"id"}.getBiggestInt()
      checkpoint "leases under run 2: " & $scene.leasesJson()
      prerequisite rechargedId > 0, "run 2 did not recharge the outer lease"

      writeFile(root / "go", "")
      prerequisite awaitFile(root / "nested.rc", 45_000),
        "the outer command never finished its nested run"
      let nestedOut =
        if fileExists(root / "nested.out"): readFile(root / "nested.out")
        else: ""
      checkpoint "parent value: " & readFile(root / "parent")
      checkpoint "nested output: " & nestedOut
      check readFile(root / "nested.rc").strip() == "0"
      check "taking a host lease" notin nestedOut
      let leases =
        try: parseJson(readFile(root / "leases.json"))
        except CatchableError: newJObject()
      checkpoint "leases while the nested run held its lease: " & $leases
      var nestedParent = -1'i64
      for lease in leases{"leases"}.getElems():
        if lease{"command_stats_id"}.getStr() == "nested":
          nestedParent = lease{"parent_lease_id"}.getBiggestInt()
      # A sub-lease of the recharged lease, drawn from its charge.
      check nestedParent == rechargedId
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_nested_client_under_a_recharged_parent", "POSIX",
    "the scene restarts the daemon with POSIX signals")
