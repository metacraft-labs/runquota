## `runquota run` and `runquota acquire` started under a parent lease take
## a sub-lease of that parent, never a host lease.
##
## A supervising client exports `RUNQUOTA_PARENT_LEASE` to the tree it
## launches. A `runquota run` or `runquota acquire` in that tree that asked
## the host instead would wait behind its own ancestor whenever the ancestor
## holds the budget (hold and wait), and would count the same work twice
## whenever it did not.
##
## THE SHAPE. A 1-slot host budget held by an outer `runquota run --width 1`,
## whose command runs a nested `runquota run --width 1` and a nested
## `runquota acquire`. Each nested command records `runquota leases --json`
## while its lease is held. The nested clients must finish, and each must
## appear as a sub-lease whose parent is the outer lease, holding no memory
## of its own; the host ledger must hold exactly one lease, the outer one.
##
## THE CONTROL. The same nesting with the variable removed asks the host,
## and the host has nothing left: the nested request queues behind its own
## parent until `timeout(1)` ends it. That is what shows the budget really
## is held, so that the first case cannot pass by the host having room.
##
## DENIED IS FINAL. A nested client whose request can never fit the parent
## (`--mem` above the parent's memory, with `RUNQUOTA_PARENT_MEMORY_BYTES`
## removed so that it is not clamped to the parent's) exits 1 at once
## without running its command, rather than falling back to the host. The
## client is told its daemon predates `FreeMemoryClampMinor`
## (`RUNQUOTA_TEST_DAEMON_MINOR`): a current daemon clamps the memory itself
## and never denies it, so only an unmarked request is still denied. The
## clamp itself is `t_nested_client_memory_is_clamped_to_its_parent`.
##
## THE MINIMUM IS CLAMPED TO THE PARENT. The outer supervisor exports the
## CPU it was granted beside its lease (`RUNQUOTA_PARENT_CPU_MILLI`), and a
## nested `run --width 2` or `acquire --cpu 2000` under a 1-slot parent asks
## for at most that as its minimum and runs at width 1. As a control, the
## same request without the variable is denied (exit 1, command not run):
## the daemon refuses a minimum wider than the parent.
##
## NO EXPECTED PEAK FOR A SUB-LEASE. A sub-lease draws on memory its
## parent was already charged, so `--expect-mem` has nothing to size: a
## nested `run --verbose --expect-mem 2GiB` says the peak is not sent
## because the lease is a sub-lease of its parent, never that it was sent,
## and the daemon records no expected peak on the sub-lease.
##
## A STALE VARIABLE. A value that names no live lease is refused as an
## invalid argument; the client then takes a host lease and says so, since
## there is no parent to wait behind.
## Both spellings are covered: a bare id from an older launcher, and a
## well-formed `<id>@<run>` of this very daemon run whose lease has ended.
##
## No mocks: the shipped `runquota` and `runquotad`, a private daemon, and
## `/bin/sh` scripts standing in for a build step.

when defined(posix):
  import std/[json, os, strtabs, strutils, unittest]

  import nested_clients_fixture
  import runquota_protocol

  const OuterBoundSeconds = 60
    ## Far above the few seconds the nested runs take on a loaded host.
    ## A nested client that waits behind its parent never finishes, and
    ## this bound turns that into a failure.

  suite "nested runquota run and acquire":
    test "run and acquire under a parent lease take sub-leases of it":
      var daemon = startNestedDaemon("rqnest", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("nested.sh", """
"$RQN_CLI" run --width 1 --stats-key inner-run -- sh -c '"$RQN_CLI" leases --json > "$RQN_DIR/run-leases.json"; echo inner-run-ran'
echo "inner-run-rc=$?"
"$RQN_CLI" acquire --stats-key inner-acquire --label inner-acquire -- sh -c '"$RQN_CLI" leases --json > "$RQN_DIR/acquire-leases.json"; echo inner-acquire-ran'
echo "inner-acquire-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "inner-run-ran" in outer.output
      check "inner-run-rc=0" in outer.output
      check "inner-acquire-ran" in outer.output
      check "inner-acquire-rc=0" in outer.output
      for (file, key) in [("run-leases.json", "inner-run"),
                          ("acquire-leases.json", "inner-acquire")]:
        let leases = readJsonFile(daemon.root / file)
        checkpoint file & ": " & (if leases.isNil: "missing" else: $leases)
        let parent = leases.leaseByStatsKey("outer")
        let inner = leases.leaseByStatsKey(key)
        check parent.parentOf == 0
        check inner.idOf > 0
        # A sub-lease of the outer lease, not a lease of the host.
        check inner.parentOf == parent.idOf
        check leases.hostLeaseCount == 1
        # No memory of its own: the work runs inside the parent's
        # reservation.
        check inner.memoryOf == 0

    test "control: without the variable the nested run queues at the host " &
        "behind its parent":
      var daemon = startNestedDaemon("rqnesc", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("control.sh", """
env -u RUNQUOTA_PARENT_LEASE timeout -k 2 5 "$RQN_CLI" run --width 1 --stats-key control -- echo control-ran
echo "control-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "control-ran" notin outer.output
      check "control-rc=0" notin outer.output
      check "control-rc=" in outer.output

    test "a request that can never fit the parent exits 1 at once and " &
        "does not run its command":
      var daemon = startNestedDaemon("rqnesd", 1000)
      defer: daemon.stop()
      # The outer run reserves 128 MiB; 1 GiB can never fit inside it. A
      # client that turned the denial into a host request would wait on the
      # full host until the outer bound. The client sends the request
      # unmarked, as to a daemon one minor before the free-memory clamp.
      daemon.env["RQN_OLD_MINOR"] = $(FreeMemoryClampMinor - 1'u16)
      let script = daemon.writeScript("denied.sh", """
env -u RUNQUOTA_PARENT_MEMORY_BYTES RUNQUOTA_TEST_DAEMON_MINOR="$RQN_OLD_MINOR" "$RQN_CLI" run --width 1 --mem 1GiB --stats-key denied-run -- touch "$RQN_DIR/run-ran"
echo "denied-run-rc=$?"
env -u RUNQUOTA_PARENT_MEMORY_BYTES RUNQUOTA_TEST_DAEMON_MINOR="$RQN_OLD_MINOR" "$RQN_CLI" acquire --mem 1GiB --stats-key denied-acquire -- touch "$RQN_DIR/acquire-ran"
echo "denied-acquire-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "denied-run-rc=1" in outer.output
      check "denied-acquire-rc=1" in outer.output
      check not fileExists(daemon.root / "run-ran")
      check not fileExists(daemon.root / "acquire-ran")

    test "the minimum is clamped to the parent's grant, and without the " &
        "parent's CPU it is denied":
      var daemon = startNestedDaemon("rqnesm", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("clamp.sh", """
echo "outer-cpu=$RUNQUOTA_PARENT_CPU_MILLI"
"$RQN_CLI" run --width 2 --stats-key clamped-run -- sh -c 'echo "clamped-run width=$RUNQUOTA_RUN_WIDTH"'
echo "clamped-run-rc=$?"
"$RQN_CLI" acquire --cpu 2000 --stats-key clamped-acquire -- echo clamped-acquire-ran
echo "clamped-acquire-rc=$?"
env -u RUNQUOTA_PARENT_CPU_MILLI "$RQN_CLI" run --width 2 --stats-key unclamped-run -- touch "$RQN_DIR/unclamped-ran"
echo "unclamped-run-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "outer-cpu=1000" in outer.output
      check "clamped-run width=1" in outer.output
      check "clamped-run-rc=0" in outer.output
      check "clamped-acquire-ran" in outer.output
      check "clamped-acquire-rc=0" in outer.output
      # The control: unclamped, the daemon's denial stands, at once.
      check "unclamped-run-rc=1" in outer.output
      check not fileExists(daemon.root / "unclamped-ran")

    test "an expected peak is not sent for a sub-lease, and run says why":
      var daemon = startNestedDaemon("rqnese", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("expect.sh", """
"$RQN_CLI" run --verbose --width 1 --expect-mem 2GiB --stats-key expect-run -- sh -c '"$RQN_CLI" leases --json > "$RQN_DIR/expect-leases.json"; echo expect-run-ran'
echo "expect-run-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "expect-run-ran" in outer.output
      check "expect-run-rc=0" in outer.output
      check "runquota run: --expect-mem not sent: the lease is a sub-lease " &
        "of parent lease" in outer.output
      # Never the line a host lease's verbose run prints when it sends one.
      check "expected peak" notin outer.output
      let leases = readJsonFile(daemon.root / "expect-leases.json")
      checkpoint (if leases.isNil: "missing" else: $leases)
      let inner = leases.leaseByStatsKey("expect-run")
      check inner.parentOf == leases.leaseByStatsKey("outer").idOf
      check not inner.isNil and
        inner{"expected_memory_bytes"}.getBiggestInt() == 0

    test "a well-formed reference to an ended lease of this run falls " &
        "back to a host lease and says so":
      var daemon = startNestedDaemon("rqnesx", 1000)
      defer: daemon.stop()
      # A real `<id>@<run>` of this daemon run, whose lease has ended.
      let record = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "ended", "--", "sh", "-c",
        "printf '%s' \"$RUNQUOTA_PARENT_LEASE\" > \"$RQN_DIR/ended\""],
        OuterBoundSeconds)
      checkpoint record.output
      prerequisite record.code == 0 and fileExists(daemon.root / "ended"),
        "the lease to end did not record its reference"
      let value = readFile(daemon.root / "ended").strip()
      prerequisite "@" in value, "not a run-qualified reference: " & value
      daemon.env["RUNQUOTA_PARENT_LEASE"] = value
      for who in ["run", "acquire"]:
        let args =
          if who == "acquire": @[who, "--stats-key", "x-" & who, "--",
            "echo", who & "-ran"]
          else: @[who, "--width", "1", "--stats-key", "x-" & who, "--",
            "echo", who & "-ran"]
        let run = daemon.runOuter(args, OuterBoundSeconds)
        checkpoint run.output
        check run.code == 0
        check (who & "-ran") in run.output
        check ("RUNQUOTA_PARENT_LEASE=" & value & " cannot be used") in
          run.output

    test "a variable naming no live lease falls back to a host lease and " &
        "says so":
      var daemon = startNestedDaemon("rqness", 1000)
      defer: daemon.stop()
      daemon.env["RUNQUOTA_PARENT_LEASE"] = "987654"
      let run = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "stale-run", "--", "echo", "stale-run-ran"], OuterBoundSeconds)
      checkpoint run.output
      check run.code == 0
      check "stale-run-ran" in run.output
      check "RUNQUOTA_PARENT_LEASE=987654 cannot be used" in run.output
      let acquire = daemon.runOuter(["acquire", "--stats-key",
        "stale-acquire", "--", "echo", "stale-acquire-ran"],
        OuterBoundSeconds)
      checkpoint acquire.output
      check acquire.code == 0
      check "stale-acquire-ran" in acquire.output
      check "RUNQUOTA_PARENT_LEASE=987654 cannot be used" in acquire.output
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_nested_run_takes_a_sub_lease_of_its_parent", "POSIX",
    "its fixtures drive a private runquotad over a Unix-domain socket and POSIX process APIs")
