## A supervising client started under a parent lease exits 1 against a
## daemon that predates sub-leases, instead of taking a host lease.
##
## `runquota run`, `runquota acquire` and `runquota jobserver` started with
## `RUNQUOTA_PARENT_LEASE` ask for a sub-lease of that parent. A daemon
## below protocol minor 5 (`SubLeaseMinor`) cannot grant one. A client that
## asked the host instead would queue behind the reservation its own
## ancestor holds, for ever when the ancestor holds the whole budget: the
## hold-and-wait nesting exists to prevent. So it exits 1 at once without
## running its command, naming the daemon's minor and the upgrade.
##
## THE SHAPE. A 1-slot budget held by an outer `runquota run --width 1`,
## whose command runs each nested client under `timeout(1)`. A client that
## took the host lease would queue behind the outer lease until `timeout`
## ended it (exit 124), so exit 1 with the upgrade named, the command not
## run, is what only the refusal produces.
##
## THE OLD DAEMON IS A TEST KNOB, NOT AN OLD BUILD. The daemon is the real
## `runquotad` of this tree; the nested clients are started with
## `RUNQUOTA_TEST_DAEMON_MINOR=4`, which a test build of the client library
## (`-d:runquotaTestKnobs`, compiled in only by `scripts/run_tests.sh`)
## reads after `HelloOk` and uses to lower its record of the daemon's minor,
## exactly as a minor-4 daemon's `HelloOk` would have set it, saying so on
## stderr. Why not a real older daemon: the last minor-4 runquotad is the
## parent of the commit that added sub-leases (November 2026). Building it
## needs that commit's own dev shell and pinned siblings, and its command
## line and endpoint layout predate the private-daemon fixture every
## integration test here starts daemons with, so the test would carry a
## second fixture for one binary. What is under test is the client's
## decision, which reads only its record of the daemon's minor
## (`supportsSubLeases`), the same seam `t_expected_memory_requests` uses for
## the expected-peak minor. Each case checks that the knob was applied, so
## a build without it fails rather than passing vacuously.
##
## THE CONTROLS.
## - The same three clients against the same daemon without the knob, under
##   a parent the daemon does not know, take a host lease and run their
##   command (a parent that is not live is still a fallback, not a refusal).
## - Inside a jobserver bridge, the variable is not set, and a joining
##   `runquota run` takes the bridge's tokens and asks the host nothing, so
##   the old daemon does not stop it: it runs, unreported.
##
## No mocks beyond the knob: the shipped `runquota` and `runquotad`, a
## private daemon, and `/bin/sh` scripts standing in for a build step.

when defined(posix):
  import std/[os, strtabs, strutils, unittest]

  import nested_clients_fixture

  const OuterBoundSeconds = 90
    ## Above the three nested `timeout 10` bounds and their output on a
    ## loaded host.

  suite "a nested client against a daemon without sub-leases":
    test "run, acquire and jobserver under a parent lease exit 1 and name " &
        "the upgrade":
      var daemon = startNestedDaemon("rqold", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("old.sh", """
export RUNQUOTA_TEST_DAEMON_MINOR=4
timeout -k 2 10 "$RQN_CLI" run --width 1 --stats-key old-run -- touch "$RQN_DIR/run-ran" 2> "$RQN_DIR/run.err"
echo "old-run-rc=$?"
timeout -k 2 10 "$RQN_CLI" acquire --stats-key old-acquire -- touch "$RQN_DIR/acquire-ran" 2> "$RQN_DIR/acquire.err"
echo "old-acquire-rc=$?"
timeout -k 2 10 "$RQN_CLI" jobserver --width 1 --stats-key old-jobserver -- touch "$RQN_DIR/jobserver-ran" 2> "$RQN_DIR/jobserver.err"
echo "old-jobserver-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      for who in ["run", "acquire", "jobserver"]:
        let errPath = daemon.root / (who & ".err")
        let err = if fileExists(errPath): readFile(errPath) else: ""
        checkpoint who & " stderr: " & err
        # The knob reached this client: otherwise the case proves nothing.
        check "test knob RUNQUOTA_TEST_DAEMON_MINOR=4 applied" in err
        check ("old-" & who & "-rc=1") in outer.output
        check not fileExists(daemon.root / (who & "-ran"))
        check ("runquota " & who & ": the daemon speaks protocol minor 4") in
          err
        check "upgrade runquotad to protocol minor 5 or later" in err
        check "taking a host lease" notin err

    test "control: a parent the daemon does not know still falls back to " &
        "a host lease":
      var daemon = startNestedDaemon("rqoldc", 1000)
      defer: daemon.stop()
      daemon.env["RUNQUOTA_PARENT_LEASE"] = "987654"
      for who in ["run", "acquire", "jobserver"]:
        let args =
          if who == "acquire": @[who, "--stats-key", "stale-" & who, "--",
            "echo", who & "-ran"]
          else: @[who, "--width", "1", "--stats-key", "stale-" & who, "--",
            "echo", who & "-ran"]
        let run = daemon.runOuter(args, OuterBoundSeconds)
        checkpoint run.output
        check run.code == 0
        check (who & "-ran") in run.output
        check "cannot be used" in run.output

    test "inside a bridge the joined run takes tokens and asks the host " &
        "nothing, so an old daemon does not stop it":
      var daemon = startNestedDaemon("rqoldb", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("bridge.sh", """
RUNQUOTA_TEST_DAEMON_MINOR=4 timeout -k 2 10 "$RQN_CLI" run --width 1 --stats-key old-joined -- echo joined-ran 2> "$RQN_DIR/joined.err"
echo "joined-rc=$?"
""")
      let outer = daemon.runOuter(["jobserver", "--width", "1",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "joined-ran" in outer.output
      check "joined-rc=0" in outer.output
      # The knob reached the joined client (it connects to report itself),
      # so the old daemon really is what it met.
      let errPath = daemon.root / "joined.err"
      let err = if fileExists(errPath): readFile(errPath) else: ""
      checkpoint "joined stderr: " & err
      check "test knob RUNQUOTA_TEST_DAEMON_MINOR=4 applied" in err
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_nested_client_refuses_a_daemon_without_sub_leases", "POSIX",
    "its fixtures drive a private runquotad over a Unix-domain socket and POSIX process APIs")
