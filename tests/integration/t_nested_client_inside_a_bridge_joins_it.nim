## A `runquota run` or `runquota acquire` started inside a `runquota
## jobserver` bridge takes its width as tokens from that bridge, never as a
## host lease.
##
## A bridge hands its whole width out as jobserver tokens and removes
## `RUNQUOTA_PARENT_LEASE` from its command's environment. A supervising
## client in the bridge's tree that asked the host for a lease would wait
## behind its own ancestor whenever the bridge holds the budget, and would
## count the same slots twice whenever it did not. This is the shape a CI
## step takes when its leased outer command runs a build that runs
## `runquota run` for each of its own steps.
##
## THE SHAPE. An 8-CPU budget, all of it held by `runquota jobserver
## --width 1:8`, whose command runs nested clients:
##
## - `runquota run --width 2:4` gets width 4 (three tokens and the implicit
##   one its own process holds) and gives it to its command;
## - `runquota acquire --cpu 2000` runs;
## - a `runquota run` whose program does not exist (the error path) and one
##   killed by SIGTERM while it holds seven tokens (the signal path) are
##   followed by `runquota run --width 8`, which gets width 8 only if both
##   returned theirs.
##
## Each nested client must appear to the daemon as a reporting-only
## sub-lease of the bridge's lease (one thousandth of a slot, 4 KiB), and
## the host ledger must hold one lease, the bridge's.
##
## NO STARVATION. Inside a bridge the minimum is the implicit token: a
## client takes further tokens only while they are free and starts within
## one resize poll with what it got. A bridge-joined `run --width 4:8`
## holding every token runs a nested `run --width 2:4`, which must start at
## width 1 rather than wait for tokens only its own ancestor can return.
##
## NOTHING IS COUNTED TWICE. The host ledger's held CPU and memory
## (`runquota status --json`: the machine's reserved figures and every
## session group's held figures) are the same before the nested run starts
## and while it runs.
##
## THE CONTROL. The same nested run with the bridge's jobserver removed from
## its environment asks the host, and the host has nothing left: it queues
## behind the bridge until `timeout(1)` ends it. That is what shows the
## budget really is held by the bridge.
##
## No mocks: the shipped `runquota` and `runquotad`, a private daemon, and
## `/bin/sh` scripts standing in for the build the bridge runs.

when defined(posix):
  import std/[json, os, strutils, unittest]

  import nested_clients_fixture

  const
    OuterBoundSeconds = 90
      ## Far above the few seconds the nested runs take on a loaded host.
      ## A nested client that waits behind the bridge never finishes, and
      ## this bound turns that into a failure.
    ReportingCpuMilli = 1
    ReportingMemoryBytes = 4096

  template checkReportingSubLease(answer: JsonNode; key: string) =
    ## A TEMPLATE, not a proc: `std/unittest`'s `check` marks the case
    ## failed only when it expands inside the `test` body. Inside a proc a
    ## failing check is printed and the case still reports OK.
    let leases = answer
    let bridge = leases.leaseByStatsKey("bridge")
    let inner = leases.leaseByStatsKey(key)
    checkpoint key & " in " & (if leases.isNil: "missing" else: $leases)
    check bridge.parentOf == 0
    check inner.idOf > 0
    check inner.parentOf == bridge.idOf
    check inner.cpuOf == ReportingCpuMilli
    check inner.memoryOf == ReportingMemoryBytes
    # The bridge's is the only lease the host ledger holds.
    check leases.hostLeaseCount == 1

  suite "supervising clients inside a jobserver bridge":
    test "run and acquire inside a bridge take its tokens, report under " &
        "its lease and return every token":
      var daemon = startNestedDaemon("rqbrj", 8000)
      defer: daemon.stop()
      let script = daemon.writeScript("bridge.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
"$RQN_CLI" status --json > "$RQN_DIR/status-before.json"
"$RQN_CLI" run --width 2:4 --stats-key inner-run -- sh -c 'echo "inner-ran width=$RUNQUOTA_RUN_WIDTH"; "$RQN_CLI" leases --json > "$RQN_DIR/run-leases.json"; "$RQN_CLI" status --json > "$RQN_DIR/status-during.json"'
echo "inner-run-rc=$?"
"$RQN_CLI" acquire --cpu 2000 --stats-key inner-acquire -- sh -c 'echo acquire-ran; "$RQN_CLI" leases --json > "$RQN_DIR/acquire-leases.json"'
echo "inner-acquire-rc=$?"
"$RQN_CLI" run --width 8 --stats-key inner-missing -- "$RQN_DIR/no-such-program"
echo "missing-rc=$?"
"$RQN_CLI" run --width 8 --stats-key inner-signalled -- sh -c 'touch "$RQN_DIR/signalled-started"; exec sleep 60' &
pid=$!
n=0
while [ ! -e "$RQN_DIR/signalled-started" ] && [ $n -lt 400 ]; do sleep 0.05; n=$((n + 1)); done
kill -TERM $pid
wait $pid
echo "signalled-rc=$?"
"$RQN_CLI" run --width 8 --stats-key inner-full -- sh -c 'echo "full width=$RUNQUOTA_RUN_WIDTH"'
echo "full-rc=$?"
""")
      let outer = daemon.runOuter(["jobserver", "--width", "1:8",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      # The bridge holds the whole budget, or this measures nothing.
      prerequisite "bridge-width=8" in outer.output,
        "the bridge was not granted the whole 8-CPU budget:\n" & outer.output
      check not outer.timedOut
      check outer.code == 0
      # Width 4 from the bridge's tokens, given to the command.
      check "inner-ran width=4" in outer.output
      check "inner-run-rc=0" in outer.output
      check "acquire-ran" in outer.output
      check "inner-acquire-rc=0" in outer.output
      check "missing-rc=127" in outer.output
      check "signalled-rc=143" in outer.output
      # Every token came back from the error and the signal paths.
      check "full width=8" in outer.output
      check "full-rc=0" in outer.output
      checkReportingSubLease(readJsonFile(daemon.root / "run-leases.json"),
        "inner-run")
      checkReportingSubLease(
        readJsonFile(daemon.root / "acquire-leases.json"), "inner-acquire")

    test "the nested run adds nothing to the host ledger":
      var daemon = startNestedDaemon("rqbrl", 8000)
      defer: daemon.stop()
      let script = daemon.writeScript("ledger.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
"$RQN_CLI" status --json > "$RQN_DIR/status-before.json"
"$RQN_CLI" run --width 1:8 --stats-key inner-run -- sh -c '"$RQN_CLI" status --json > "$RQN_DIR/status-during.json"; echo inner-ran'
echo "inner-run-rc=$?"
"$RQN_CLI" acquire --cpu 1000 --mem 1GiB --stats-key inner-acquire -- sh -c '"$RQN_CLI" status --json > "$RQN_DIR/status-during-acquire.json"; echo acquire-ran'
echo "inner-acquire-rc=$?"
""")
      let outer = daemon.runOuter(["jobserver", "--width", "1:8",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      prerequisite "bridge-width=8" in outer.output,
        "the bridge was not granted the whole 8-CPU budget:\n" & outer.output
      check not outer.timedOut
      check outer.code == 0
      check "inner-ran" in outer.output
      check "acquire-ran" in outer.output
      # `--mem` cannot apply there, and says so.
      check "--mem ignored inside a jobserver bridge" in outer.output
      let before = hostLedger(readJsonFile(daemon.root / "status-before.json"))
      let during = hostLedger(readJsonFile(daemon.root / "status-during.json"))
      let duringAcquire = hostLedger(
        readJsonFile(daemon.root / "status-during-acquire.json"))
      checkpoint "before " & $before & " during " & $during &
        " during acquire " & $duringAcquire
      # The bridge's lease is what the host holds: the whole CPU budget.
      check before.reservedCpu == 8000
      check before.groupCpu == 8000
      check during == before
      check duringAcquire == before

    test "a client holding every token does not starve a nested one":
      var daemon = startNestedDaemon("rqbrs", 8000)
      defer: daemon.stop()
      let script = daemon.writeScript("starve.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
"$RQN_CLI" run --width 4:8 --stats-key holder -- sh -c 'echo "holder width=$RUNQUOTA_RUN_WIDTH"; "$RQN_CLI" run --width 2:4 --stats-key nested -- sh -c '"'"'echo "nested width=$RUNQUOTA_RUN_WIDTH"'"'"'; echo "nested-rc=$?"'
echo "holder-rc=$?"
""")
      let outer = daemon.runOuter(["jobserver", "--width", "1:8",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      prerequisite "bridge-width=8" in outer.output,
        "the bridge was not granted the whole 8-CPU budget:\n" & outer.output
      check not outer.timedOut
      check outer.code == 0
      # The holder took every token, so the nested run has only its
      # implicit one, and starts with it.
      check "holder width=8" in outer.output
      check "nested width=1" in outer.output
      check "nested-rc=0" in outer.output
      check "holder-rc=0" in outer.output

    test "control: without the bridge's jobserver the nested run queues " &
        "at the host behind the bridge":
      var daemon = startNestedDaemon("rqbrc", 8000)
      defer: daemon.stop()
      let script = daemon.writeScript("control.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
env -u MAKEFLAGS -u CARGO_MAKEFLAGS -u RUNQUOTA_JOBSERVER_FIFO timeout -k 2 5 "$RQN_CLI" run --width 1 --stats-key control -- echo control-ran
echo "control-rc=$?"
""")
      let outer = daemon.runOuter(["jobserver", "--width", "1:8",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      prerequisite "bridge-width=8" in outer.output,
        "the bridge was not granted the whole 8-CPU budget:\n" & outer.output
      check not outer.timedOut
      check outer.code == 0
      check "control-ran" notin outer.output
      check "control-rc=0" notin outer.output
      check "control-rc=" in outer.output
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_nested_client_inside_a_bridge_joins_it", "POSIX",
    "its fixtures drive a private runquotad over a Unix-domain socket, a FIFO jobserver and POSIX process APIs")
