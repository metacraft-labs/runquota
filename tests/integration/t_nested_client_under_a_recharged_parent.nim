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
##    all of it; CMD waits for a go file, directly (depth 1) or under one or
##    two nested `runquota run --width 1` (depth 2 and 3, whose sub-leases
##    must be recharged as sub-leases with their own origin).
## 2. Run 1 is killed with SIGKILL and run 2 starts on the same endpoint. It
##    recharges every lease of the tree (a precondition the test checks).
##    In one case this is done twice: the origin a reference names must
##    survive the second restart too.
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

  proc runningLeases(scene: RestartScene): int =
    for lease in scene.leasesJson(){"leases"}.getElems():
      if lease{"state"}.getStr() == "running":
        inc result

  proc awaitRunningLeases(scene: RestartScene; count, budgetMillis: int):
      bool =
    ## Whether `count` leases have reported their children (`LeaseRunning`
    ## answered) within the budget. Crashing earlier would make a launcher
    ## end its child, as the lost-report rule says, and the scene would test
    ## nothing.
    var waited = 0
    while waited < budgetMillis:
      if scene.runningLeases() >= count:
        return true
      sleep(50)
      waited += 50
    false

  template nestedAfterRestarts(prefix: string; depth, restarts: int;
                              client = "run --width 1") =
    ## The scene: an outer `run --width 8` holding the whole 8-CPU budget,
    ## `depth - 1` nested `client`s (`run --width 1` unless said
    ## otherwise) between it and a shell that waits
    ## for a go file, `restarts` SIGKILLs of the daemon each followed by a
    ## new one, and then the shell's own `run --width 1` (bounded by
    ## `timeout 20`). It must be granted as a sub-lease of the recharged
    ## lease its `RUNQUOTA_PARENT_LEASE` names, and run.
    var scene = newScene(prefix)
    defer: scene.cleanup()
    scene.startDaemon()
    let root = scene.root
    let cli = cliPath()
    let waiter = root / "level" & $depth & ".sh"
    writeFile(waiter, "#!/bin/sh\n" &
      "printf '%s' \"$RUNQUOTA_PARENT_LEASE\" > '" & root / "parent" &
      "'\n" &
      "echo started > '" & root / "started" & "'\n" &
      # Bounded, so a failed test leaves no shell waiting behind it.
      "n=0; while [ ! -e '" & root / "go" & "' ] && [ $n -lt 1200 ]; " &
      "do sleep 0.1; n=$((n + 1)); done\n" &
      "timeout -k 2 20 '" & cli & "' run --width 1 --stats-key " &
      "nested -- sh -c \"'" & cli & "' leases --json > '" &
      root / "leases.json" & "'\" > '" & root / "nested.out" & "' 2>&1\n" &
      "echo $? > '" & root / "nested.rc" & "'\n")
    for level in countdown(depth - 1, 1):
      writeFile(root / "level" & $level & ".sh", "#!/bin/sh\nexec '" & cli &
        "' " & client & " --stats-key level" & $level & " -- sh '" &
        root / "level" & $(level + 1) & ".sh'\n")
    let first = if depth == 1: waiter else: root / "level1.sh"
    let outer = scene.startRunquota(["run", "--width",
      $(BudgetCpuMilli div 1000), "--stats-key", "outer", "--", "sh",
      first])
    defer: killAndClose(outer)
    prerequisite awaitFile(root / "started"),
      "the innermost command did not start"
    prerequisite scene.awaitRunningLeases(depth, GrantBudgetMillis),
      "the " & $depth & " leases never all reported their children: " &
        $scene.leasesJson()

    for restart in 1 .. restarts:
      scene.crashDaemon()
      scene.startDaemon()
      var recharged = 0
      for lease in scene.leasesJson(){"leases"}.getElems():
        if lease{"recharged"}.getBool(): inc recharged
      checkpoint "leases after restart " & $restart & ": " &
        $scene.leasesJson()
      # Every lease of the tree is recharged, the sub-leases among them.
      check recharged == depth

    writeFile(root / "go", "")
    prerequisite awaitFile(root / "nested.rc", 45_000),
      "the innermost command never finished its nested run"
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
    var hostLeases = 0
    for lease in leases{"leases"}.getElems():
      if lease{"command_stats_id"}.getStr() == "nested":
        nestedParent = lease{"parent_lease_id"}.getBiggestInt()
      if lease{"parent_lease_id"}.getBiggestInt() == 0:
        inc hostLeases
    # A sub-lease of a recharged lease of the tree (its innermost level),
    # and the host ledger still holds the one root.
    var parentRecharged = false
    for lease in leases{"leases"}.getElems():
      if lease{"id"}.getBiggestInt() == nestedParent:
        parentRecharged = lease{"recharged"}.getBool()
    check nestedParent > 0
    check parentRecharged
    check hostLeases == 1

  suite "a nested client under a parent recharged after a crash":
    test "depth 1: is granted a sub-lease of the recharged parent and runs":
      nestedAfterRestarts("rqrc1", depth = 1, restarts = 1)

    test "depth 2: a grandchild of a nested run runs after a restart":
      nestedAfterRestarts("rqrc2", depth = 2, restarts = 1)

    test "depth 3: a great-grandchild runs after a restart":
      nestedAfterRestarts("rqrc3", depth = 3, restarts = 1)

    test "two restarts: the reference still names the recharged lease":
      nestedAfterRestarts("rqrcr", depth = 2, restarts = 2)

    test "acquire --cpu 1 under a parent is recorded, and its grandchild " &
        "runs after a restart":
      # One thousandth of a slot and no memory is also what a reporting-only
      # sub-lease asks for, so a daemon that skipped recording by that shape
      # left this real work out of the file, and the grandchild deadlocked.
      nestedAfterRestarts("rqrca", depth = 2, restarts = 1,
        client = "acquire --cpu 1")

    test "a reporting-only sub-lease is recorded too":
      # A client joined to a bridge reports itself as a sub-lease of one
      # thousandth of a slot and no memory. Its shape cannot be told from
      # real work, so it is recorded like any other: after a restart the
      # bridge and the joined run's sub-lease are both recharged.
      var scene = newScene("rqrcp")
      defer: scene.cleanup()
      scene.startDaemon()
      let root = scene.root
      let cli = cliPath()
      let waiter = root / "joined.sh"
      writeFile(waiter, "#!/bin/sh\n" &
        "echo started > '" & root / "started" & "'\n" &
        "n=0; while [ ! -e '" & root / "go" & "' ] && [ $n -lt 600 ]; " &
        "do sleep 0.1; n=$((n + 1)); done\n")
      let bridge = scene.startRunquota(["jobserver", "--width", "2",
        "--stats-key", "bridge", "--", cli, "run",
        "--stats-key", "joined", "--", "sh", waiter])
      defer: killAndClose(bridge)
      prerequisite awaitFile(root / "started"), "the joined run did not start"
      prerequisite scene.awaitRunningLeases(2, GrantBudgetMillis),
        "the bridge and the joined run never both reported their children: " &
          $scene.leasesJson()
      scene.crashDaemon()
      scene.startDaemon()
      let leases = scene.leasesJson()
      checkpoint "leases after the restart: " & $leases
      var recharged = 0
      var reporting = 0
      for lease in leases{"leases"}.getElems():
        if lease{"recharged"}.getBool():
          inc recharged
          if lease{"resources"}{"cpu_milli"}.getBiggestInt() == 1:
            inc reporting
      check recharged == 2
      check reporting == 1
      writeFile(root / "go", "")
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_nested_client_under_a_recharged_parent", "POSIX",
    "the scene restarts the daemon with POSIX signals")
