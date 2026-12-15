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
## - `runquota run --width 2:4 -- nim c ...` gets width 4 (three tokens and
##   the implicit one its own process holds) and gives it to its command as
##   `--parallelBuild:4`: the `nim` adapter passes the width explicitly,
##   which is what a client takes tokens for;
## - `runquota acquire --cpu 2000` runs;
## - a `runquota run` whose program does not exist (the error path), and
##   ones sent SIGTERM, SIGHUP and SIGUSR1 while they hold seven tokens (the
##   signal paths), are each followed by `runquota run --width 8`, which gets
##   width 8 only if every token came back;
## - a backgrounded `runquota run`, which a non-interactive shell starts with
##   SIGINT and SIGQUIT ignored, is sent each: it ignores it as it was told
##   to, finishes with its command's status 0 and returns its tokens.
##
## Each nested client must appear to the daemon as a reporting-only
## sub-lease of the bridge's lease (one thousandth of a slot and no memory), and
## the host ledger must hold one lease, the bridge's.
##
## TOKENS ONLY FOR A COMMAND THAT USES THEM. A client whose command takes
## no width flag holds only its implicit token and leaves the bridge's
## tokens to the command, which reaches the bridge itself through
## `MAKEFLAGS`. `runquota run --width 1:4 -- make` of four one-second
## recipes in a 4-wide bridge runs all four at once; a client that held the
## tokens itself left make one job at a time.
##
## A SIGNAL DURING THE WAIT FOR TOKENS. A client that is still collecting
## tokens when it is sent SIGTERM gives back the ones it read and exits 143
## without running its command. The wait is about a tenth of a second, too
## short to hit, so the test lengthens it with `RUNQUOTA_TEST_TOKEN_WAIT_MS`
## (a test knob the client names on stderr when applied).
##
## A PATH THAT IS NOT THE BRIDGE'S FIFO. Variables left behind by a bridge
## that has ended, naming a missing path or a regular file, give width 1 and
## a notice; the file is never written.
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
## and while it runs. The bridge there is `--width 8`, not `1:8`: a bridge
## whose tokens sit unused narrows itself after one resize poll (the
## narrowing case below), and the nested commands here take no tokens, so a
## `1:8` bridge's own width would move between the two snapshots whenever
## the host is slow between steps. Pinned at its minimum it cannot narrow,
## so any change is the nested client's. The script sleeps a second before
## each snapshot, longer than any narrowing needs, so the comparison holds
## by construction rather than by a fast host.
##
## A BRIDGE THAT IS ITSELF A SUB-LEASE. The CI per-step shape: an outer
## `runquota run` leases the step, its command runs `runquota jobserver`
## (a sub-lease of the step, holding no memory of its own), and that runs
## `runquota run`. The joined run must still be reported, as a sub-lease of
## the bridge's lease: a reporting-only sub-lease asks for no memory, so a
## memoryless parent can hold it.
##
## A MARKER WHOSE FIFO IS GONE IS NO BRIDGE. Variables naming a removed
## path, whether `MAKEFLAGS` names that path too or a nearer jobserver, are
## not a bridge to run inside: on a host whose budget is held, such a
## `runquota run` queues at the host (`timeout` ends it) rather than running
## at once. A path that exists but is not a FIFO still gives width 1.
##
## A BRIDGE THE CLIENT CANNOT SEE. A live bridge's FIFO may be invisible to
## a client in its tree (a private `/tmp`, a sandbox); the test unlinks it
## while the bridge runs. With `RUNQUOTA_BRIDGE_LEASE` set, the client asks
## for a real sub-lease of the bridge's lease first, and runs under it,
## rather than going to the host, where it would queue behind the bridge.
##
## A NARROWED BRIDGE GROWS BACK FOR A NESTED CLIENT. A bridge whose command
## idles narrows itself to its minimum. A nested `runquota run --width 8`
## started after that idle gap (a CI step's `run; sleep 1; run`) finds no
## free token, and it starts within about one resize poll, far sooner than
## a bridge that only guesses demand would ask to grow. So the client asks
## the narrowed bridge to grow, and waits a little longer for the answer:
## each of three runs, after idle gaps of 1 s and 0.3 s, gets width 8 on a
## free host, and the bridge narrows itself in between. At the first
## implementation the second and third got width 1. These width checks
## isolate the grow from scheduler latency by extending the post-ask
## wait in test builds. For the normal deadlines the test owns the real
## bridge FIFOs directly, so it can leave the request unread until the
## client finishes without depending on which process runs first.
##
## ...AND ONLY WHEN A GROW COULD HELP. RunQuota widens a lease toward the
## width it last asked to grow to whenever CPU is free, and only the
## bridge's own narrowing lowers that width. So a bridge offers its grow
## FIFO only between a narrowing of its own and its next grow request. A
## `--width 1:16` bridge on an 8-CPU budget, its tokens all held by a
## sibling, gives a nested run nothing to ask through, before it ever
## narrowed and after it grew back: the run starts at once. At the first
## implementation it asked and waited two more polls (about 1310 ms for a
## 1 s command).
##
## NO EXPECTED PEAK INSIDE A BRIDGE. The bridge's lease already holds the
## memory its tree uses, so a joined `run --verbose --expect-mem 2GiB` says
## the peak is not sent because it joins the bridge, never that it was sent.
##
## THE CONTROL. The same nested run with the bridge's jobserver removed from
## its environment asks the host, and the host has nothing left: it queues
## behind the bridge until `timeout(1)` ends it. That is what shows the
## budget really is held by the bridge.
##
## No mocks: the shipped `runquota` and `runquotad`, a private daemon, GNU
## make, and `/bin/sh` scripts standing in for the build the bridge runs.
## One stand-in, justified in the fixture (`writeFakeNim`): a `nim` that
## only prints the width it was given.

when defined(posix):
  import std/[json, monotimes, os, strtabs, strutils, times, unittest]

  import runquota_cli_support/jobserver_command
  import runquota_protocol
  import nested_clients_fixture
  import ../support/reasoned_skip

  const
    OuterBoundSeconds = 90
      ## Far above the few seconds the nested runs take on a loaded host.
      ## A nested client that waits behind the bridge never finishes, and
      ## this bound turns that into a failure.
    ReportingCpuMilli = 1
    ReportingMemoryBytes = 0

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
      discard daemon.writeFakeNim()
      discard daemon.writeScript("record.sh", """
"$RQN_CLI" leases --json > "$RQN_DIR/run-leases.json"
""")
      discard daemon.writeScript("hold.sh", """
touch "$RQN_DIR/signalled-started"
exec sleep 60
""")
      discard daemon.writeScript("hold-briefly.sh", """
touch "$RQN_DIR/signalled-started"
sleep 2
""")
      let script = daemon.writeScript("bridge.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
"$RQN_CLI" run --width 2:4 --stats-key inner-run -- "$RQN_NIM" c inner-ran "$RQN_DIR/record.sh"
echo "inner-run-rc=$?"
"$RQN_CLI" acquire --cpu 2000 --stats-key inner-acquire -- sh -c 'echo acquire-ran; "$RQN_CLI" leases --json > "$RQN_DIR/acquire-leases.json"'
echo "inner-acquire-rc=$?"
"$RQN_CLI" run --width 8 --stats-key inner-missing -- "$RQN_DIR/no-such-program"
echo "missing-rc=$?"
"$RQN_CLI" run --width 8 --stats-key after-missing -- "$RQN_NIM" c after-missing
for sig in TERM HUP USR1; do
  rm -f "$RQN_DIR/signalled-started"
  "$RQN_CLI" run --width 8 --stats-key inner-signalled -- "$RQN_NIM" c signalled "$RQN_DIR/hold.sh" &
  pid=$!
  n=0
  while [ ! -e "$RQN_DIR/signalled-started" ] && [ $n -lt 400 ]; do sleep 0.05; n=$((n + 1)); done
  kill -$sig $pid
  wait $pid
  rc=$?
  # 128 + the signal's number, which differs between Linux and macOS.
  if [ $rc -eq $((128 + $(kill -l $sig))) ]; then echo "signalled-$sig-died-by-it"; else echo "signalled-$sig-rc=$rc"; fi
  "$RQN_CLI" run --width 8 --stats-key after-signal -- "$RQN_NIM" c after-$sig
done
# Started in the background by a non-interactive shell: SIGINT and SIGQUIT
# arrive ignored, and must stay so.
for sig in INT QUIT; do
  rm -f "$RQN_DIR/signalled-started"
  "$RQN_CLI" run --width 8 --stats-key inner-ignoring -- "$RQN_NIM" c ignoring "$RQN_DIR/hold-briefly.sh" &
  pid=$!
  n=0
  while [ ! -e "$RQN_DIR/signalled-started" ] && [ $n -lt 400 ]; do sleep 0.05; n=$((n + 1)); done
  kill -$sig $pid
  wait $pid
  echo "ignored-$sig-rc=$?"
  "$RQN_CLI" run --width 8 --stats-key after-ignored -- "$RQN_NIM" c after-ignored-$sig
done
""")
      let outer = daemon.runOuter(["jobserver", "--width", "1:8",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      # The bridge holds the whole budget, or this measures nothing.
      prerequisite "bridge-width=8" in outer.output,
        "the bridge was not granted the whole 8-CPU budget:\n" & outer.output
      check not outer.timedOut
      check outer.code == 0
      # Width 4 from the bridge's tokens, given to the command explicitly.
      check "inner-ran width=4 parallelBuild=4" in outer.output
      check "inner-run-rc=0" in outer.output
      check "acquire-ran" in outer.output
      check "inner-acquire-rc=0" in outer.output
      check "missing-rc=127" in outer.output
      # The signal reached the command, which died by it.
      for sig in ["TERM", "HUP", "USR1"]:
        check ("signalled-" & sig & "-died-by-it") in outer.output
      # Every token came back from the error and each signal path.
      check "after-missing width=8 parallelBuild=8" in outer.output
      for sig in ["TERM", "HUP", "USR1"]:
        check ("after-" & sig & " width=8 parallelBuild=8") in outer.output
      # Inherited ignored, so ignored: the run finished, tokens returned.
      for sig in ["INT", "QUIT"]:
        check ("ignored-" & sig & "-rc=0") in outer.output
        check ("after-ignored-" & sig & " width=8 parallelBuild=8") in
          outer.output
      checkReportingSubLease(readJsonFile(daemon.root / "run-leases.json"),
        "inner-run")
      checkReportingSubLease(
        readJsonFile(daemon.root / "acquire-leases.json"), "inner-acquire")

    test "the nested run adds nothing to the host ledger":
      var daemon = startNestedDaemon("rqbrl", 8000)
      defer: daemon.stop()
      # `--width 8`: the bridge's minimum is its whole width, so it cannot
      # narrow itself, and the one-second gaps -- far past the one resize
      # poll after which a `1:8` bridge with unused tokens narrows -- cannot
      # move the ledger. Only the nested clients could.
      let script = daemon.writeScript("ledger.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
"$RQN_CLI" status --json > "$RQN_DIR/status-before.json"
sleep 1
"$RQN_CLI" run --width 1:8 --stats-key inner-run -- sh -c 'sleep 1; "$RQN_CLI" status --json > "$RQN_DIR/status-during.json"; echo inner-ran'
echo "inner-run-rc=$?"
sleep 1
"$RQN_CLI" acquire --cpu 1000 --mem 1GiB --stats-key inner-acquire -- sh -c 'sleep 1; "$RQN_CLI" status --json > "$RQN_DIR/status-during-acquire.json"; echo acquire-ran'
echo "inner-acquire-rc=$?"
""")
      let outer = daemon.runOuter(["jobserver", "--verbose", "--width", "8",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      prerequisite "bridge-width=8" in outer.output,
        "the bridge was not granted the whole 8-CPU budget:\n" & outer.output
      check not outer.timedOut
      check outer.code == 0
      # The bridge's width held still, so the comparison below is about the
      # nested clients alone.
      check "narrowed itself" notin outer.output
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
      discard daemon.writeFakeNim()
      discard daemon.writeScript("nested.sh", """
"$RQN_CLI" run --width 2:4 --stats-key nested -- "$RQN_NIM" c nested
echo "nested-rc=$?"
""")
      let script = daemon.writeScript("starve.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
"$RQN_CLI" run --width 4:8 --stats-key holder -- "$RQN_NIM" c holder "$RQN_DIR/nested.sh"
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
      check "holder width=8 parallelBuild=8" in outer.output
      check "nested width=1 parallelBuild=1" in outer.output
      check "nested-rc=0" in outer.output
      check "holder-rc=0" in outer.output

    test "a command that takes no width flag gets the bridge's tokens " &
        "itself":
      # Four one-second recipes, each logging its start and end, under
      # `runquota run --width 1:4 -- make` in a 4-wide bridge. make is a
      # jobserver client: with the bridge's three tokens free it runs all
      # four at once.
      var daemon = startNestedDaemon("rqbrh", 4000)
      defer: daemon.stop()
      let make = findExe("make")
      prerequisite make.len > 0, "make is not on PATH (it is in the " &
        "development shell; run the suite from `nix develop`)"
      let log = daemon.root / "jobs.log"
      writeFile(daemon.root / "Makefile",
        "all: a b c d\n" &
        "a b c d:\n" &
        "\t@echo \"+ $$(date +%s%N)\" >> '" & log & "'; sleep 1; " &
        "echo \"- $$(date +%s%N)\" >> '" & log & "'\n")
      let script = daemon.writeScript("hoard.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
"$RQN_CLI" run --width 1:4 --stats-key make-run --verbose -- make -s -f "$RQN_DIR/Makefile"
echo "make-run-rc=$?"
""")
      let outer = daemon.runOuter(["jobserver", "--width", "4",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      prerequisite "bridge-width=4" in outer.output,
        "the bridge was not granted width 4:\n" & outer.output
      check not outer.timedOut
      check "make-run-rc=0" in outer.output
      # A live bridge's FIFO is found and used; nothing claims otherwise.
      check "joined the jobserver" in outer.output
      check "cannot use the jobserver" notin outer.output
      let measured = peakConcurrency(log)
      checkpoint "jobs " & $measured.jobs & ", peak " & $measured.peak
      check measured.jobs == 4
      # The bridge's whole width: three tokens and make's implicit one.
      check measured.peak == 4

    test "a signal during the wait for tokens returns the tokens read":
      # The wait is lengthened by a test knob compiled only into a test
      # build (`-d:runquotaTestKnobs`, which `scripts/run_tests.sh` asks
      # `scripts/build_apps.sh` for and says so in `RUNQUOTA_TEST_KNOBS`).
      # A binary built otherwise cannot be put in the wait reliably.
      if getEnv("RUNQUOTA_TEST_KNOBS") != "1":
        skipBecause("the apps under test were not built with " &
          "-d:runquotaTestKnobs (scripts/run_tests.sh builds them so)")
      else:
        var daemon = startNestedDaemon("rqbrw", 8000)
        defer: daemon.stop()
        discard daemon.writeFakeNim()
        # The holder takes four of the seven tokens; the waiter wants seven,
        # reads the three that are free and waits for the rest, which only
        # the holder's end would return. SIGTERM ends the wait.
        discard daemon.writeScript("holder.sh", """
  RUNQUOTA_TEST_TOKEN_WAIT_MS=10000 "$RQN_CLI" run --width 8 --stats-key waiter -- "$RQN_NIM" c waiter-ran &
  pid=$!
  sleep 1
  kill -TERM $pid
  wait $pid
  echo "waiter-rc=$?"
  """)
        let script = daemon.writeScript("wait.sh", """
  echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
  "$RQN_CLI" run --width 5 --stats-key holder -- "$RQN_NIM" c holder "$RQN_DIR/holder.sh"
  "$RQN_CLI" run --width 8 --stats-key full -- "$RQN_NIM" c full
  """)
        let outer = daemon.runOuter(["jobserver", "--width", "1:8",
          "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
        checkpoint outer.output
        prerequisite "bridge-width=8" in outer.output,
          "the bridge was not granted the whole 8-CPU budget:\n" & outer.output
        check not outer.timedOut
        check outer.code == 0
        check "holder width=5 parallelBuild=5" in outer.output
        # The knob was applied, so the wait really was in progress.
        check "RUNQUOTA_TEST_TOKEN_WAIT_MS=10000 applied" in outer.output
        check "waiter-rc=143" in outer.output
        check "waiter-ran" notin outer.output
        # Every token came back: the waiter's three and the holder's four.
        check "full width=8 parallelBuild=8" in outer.output

    test "a nearer jobserver keeps a nested run inside the bridge":
      # make -> `$(MAKE) -j2` -> runquota run, inside a bridge holding the
      # whole budget. The sub-make's own jobserver is the nearer one, so
      # the run does not join the bridge; it must still run, at width 1 on
      # its implicit token, and never wait at the full host.
      var daemon = startNestedDaemon("rqbrn", 8000)
      defer: daemon.stop()
      let make = findExe("make")
      prerequisite make.len > 0, "make is not on PATH (it is in the " &
        "development shell; run the suite from `nix develop`)"
      writeFile(daemon.root / "Outer.mk",
        "all:\n\t@$(MAKE) -s -j2 -f '" & daemon.root / "Inner.mk" & "'\n")
      writeFile(daemon.root / "Inner.mk",
        "all:\n\t@timeout -k 2 20 \"$$RQN_CLI\" run --width 1 --verbose " &
        "--stats-key nearer -- sh -c 'echo \"inner-ran width=$$RUNQUOTA_RUN_WIDTH\"'" &
        "; echo \"inner-rc=$$?\"\n")
      let script = daemon.writeScript("nearer.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
make -s -f "$RQN_DIR/Outer.mk"
""")
      let outer = daemon.runOuter(["jobserver", "--width", "1:8",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      prerequisite "bridge-width=8" in outer.output,
        "the bridge was not granted the whole 8-CPU budget:\n" & outer.output
      check not outer.timedOut
      check outer.code == 0
      check "inner-ran width=1" in outer.output
      check "inner-rc=0" in outer.output

    test "a nested jobserver under a nearer jobserver runs on its " &
        "implicit token":
      # make -> `$(MAKE) -j2` -> runquota jobserver, inside a bridge holding
      # the whole budget. The sub-make's jobserver is the nearer one: the
      # nested jobserver must run its command on its implicit token, leave
      # `MAKEFLAGS` naming that jobserver, and never wait at the full host.
      var daemon = startNestedDaemon("rqbrq", 8000)
      defer: daemon.stop()
      let make = findExe("make")
      prerequisite make.len > 0, "make is not on PATH (it is in the " &
        "development shell; run the suite from `nix develop`)"
      discard daemon.writeScript("show.sh", """
case "$MAKEFLAGS" in
  *"fifo:$RUNQUOTA_JOBSERVER_FIFO"*) echo "nested-js-ran names-bridge" ;;
  *--jobserver-auth=*) echo "nested-js-ran names-nearer" ;;
  *) echo "nested-js-ran names-none" ;;
esac
""")
      writeFile(daemon.root / "Outer.mk",
        "all:\n\t@$(MAKE) -s -j2 -f '" & daemon.root / "Inner.mk" & "'\n")
      writeFile(daemon.root / "Inner.mk",
        "all:\n\t@timeout -k 2 20 \"$$RQN_CLI\" jobserver --width 1 " &
        "--stats-key nested-js -- sh '" & daemon.root / "show.sh" & "'" &
        "; echo \"nested-js-rc=$$?\"\n")
      let script = daemon.writeScript("nearer-js.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
make -s -f "$RQN_DIR/Outer.mk"
""")
      let outer = daemon.runOuter(["jobserver", "--width", "1:8",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      prerequisite "bridge-width=8" in outer.output,
        "the bridge was not granted the whole 8-CPU budget:\n" & outer.output
      check not outer.timedOut
      check outer.code == 0
      check "nested-js-ran names-nearer" in outer.output
      check "nested-js-rc=0" in outer.output

    test "variables naming a regular file give width 1 and never write " &
        "to it":
      var daemon = startNestedDaemon("rqbrp", 8000)
      defer: daemon.stop()
      discard daemon.writeFakeNim()
      let regular = daemon.root / "regular"
      writeFile(regular, "ABCDEFGH")
      for (name, path) in [("regular", regular)]:
        var env = daemon.env.withBridgeVariables(path)
        let run = daemon.runWith(env, ["run", "--width", "1:4", "--stats-key",
          name, "--", daemon.env["RQN_NIM"], "c", name], OuterBoundSeconds)
        checkpoint run.output
        check run.code == 0
        check (name & " width=1 parallelBuild=1") in run.output
        check "cannot use the jobserver at " & path in run.output
        # Said once, not contradicted by a line claiming it joined.
        check "joined the jobserver" notin run.output
      check readFile(regular) == "ABCDEFGH"

    test "variables naming a FIFO that is gone are no bridge: on a full " &
        "host the run queues at the host":
      var daemon = startNestedDaemon("rqbrg", 1000)
      defer: daemon.stop()
      # The outer run holds the whole 1-slot budget. Each nested run drops
      # the parent lease, so only the stale bridge variables could let it
      # skip admission.
      let script = daemon.writeScript("stale.sh", """
gone="$RQN_DIR/gone"
env -u RUNQUOTA_PARENT_LEASE -u RUNQUOTA_PARENT_CPU_MILLI RUNQUOTA_JOBSERVER_FIFO="$gone" MAKEFLAGS=" -j4 --jobserver-auth=fifo:$gone" CARGO_MAKEFLAGS=" -j4 --jobserver-auth=fifo:$gone" RUNQUOTA_BRIDGE_LEASE=987654 timeout -k 2 5 "$RQN_CLI" run --width 1 --stats-key stale-bridge -- touch "$RQN_DIR/stale-bridge-ran"
echo "stale-bridge-rc=$?"
env -u RUNQUOTA_PARENT_LEASE -u RUNQUOTA_PARENT_CPU_MILLI RUNQUOTA_JOBSERVER_FIFO="$gone" MAKEFLAGS=" -j2 --jobserver-auth=fifo:$RQN_DIR/nearer" CARGO_MAKEFLAGS=" -j4 --jobserver-auth=fifo:$gone" RUNQUOTA_BRIDGE_LEASE=987654 timeout -k 2 5 "$RQN_CLI" run --width 1 --stats-key stale-nearer -- touch "$RQN_DIR/stale-nearer-ran"
echo "stale-nearer-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      # Queued at the host behind the outer run until `timeout` (124).
      check "stale-bridge-rc=124" in outer.output
      check "stale-nearer-rc=124" in outer.output
      check not fileExists(daemon.root / "stale-bridge-ran")
      check not fileExists(daemon.root / "stale-nearer-ran")

    test "a run inside a bridge that is itself a sub-lease is reported " &
        "under the bridge's lease":
      var daemon = startNestedDaemon("rqbrs", 2000)
      defer: daemon.stop()
      discard daemon.writeScript("record.sh", """
"$RQN_CLI" leases --json > "$RQN_DIR/leases.json"
""")
      discard daemon.writeScript("bridge.sh", """
"$RQN_CLI" run --stats-key inner -- sh "$RQN_DIR/record.sh"
echo "inner-rc=$?"
""")
      let script = daemon.writeScript("step.sh", """
"$RQN_CLI" jobserver --width 1:2 --stats-key bridge -- sh "$RQN_DIR/bridge.sh"
echo "bridge-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "2", "--stats-key",
        "step", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "inner-rc=0" in outer.output
      check "bridge-rc=0" in outer.output
      let leases = readJsonFile(daemon.root / "leases.json")
      checkpoint (if leases.isNil: "missing" else: $leases)
      let step = leases.leaseByStatsKey("step")
      let bridge = leases.leaseByStatsKey("bridge")
      let inner = leases.leaseByStatsKey("inner")
      check step.parentOf == 0
      # The bridge is a sub-lease of the step, holding no memory of its own.
      check bridge.parentOf == step.idOf
      check bridge.memoryOf == 0
      # The joined run is reported, as a sub-lease of the bridge's lease.
      check inner.idOf > 0
      check inner.parentOf == bridge.idOf
      check inner.memoryOf == 0

    test "a bridge whose FIFO the client cannot see: a sub-lease of the " &
        "bridge's lease, not the host":
      var daemon = startNestedDaemon("rqbrh", 2000)
      defer: daemon.stop()
      discard daemon.writeScript("record.sh", """
"$RQN_CLI" leases --json > "$RQN_DIR/leases.json"
""")
      # The bridge holds the whole budget; its FIFO is unlinked under it,
      # as a private /tmp would hide it, while it keeps serving. Each client
      # asks for more than the bridge holds (`--width 4`, `--mem 4GiB`): a
      # client that sees the FIFO runs on its implicit token whatever it
      # asked, and one that cannot see it must do the same, not be denied.
      let script = daemon.writeScript("hidden.sh", """
rm -f "$RUNQUOTA_JOBSERVER_FIFO"
timeout -k 2 10 "$RQN_CLI" run --width 4 --stats-key hidden -- sh -c 'echo "hidden-width=$RUNQUOTA_RUN_WIDTH"; sh "$RQN_DIR/record.sh"'
echo "hidden-rc=$?"
timeout -k 2 10 "$RQN_CLI" acquire --mem 4GiB --stats-key hidden-acquire -- echo hidden-acquire-ran
echo "hidden-acquire-rc=$?"
timeout -k 2 10 "$RQN_CLI" jobserver --width 4 --stats-key hidden-jobserver -- sh -c 'echo "hidden-jobserver-width=$RUNQUOTA_RUN_WIDTH"'
echo "hidden-jobserver-rc=$?"
""")
      let outer = daemon.runOuter(["jobserver", "--width", "2",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check "hidden-rc=0" in outer.output
      check "hidden-width=1" in outer.output
      check "hidden-acquire-ran" in outer.output
      check "hidden-acquire-rc=0" in outer.output
      check "hidden-jobserver-width=1" in outer.output
      check "hidden-jobserver-rc=0" in outer.output
      let leases = readJsonFile(daemon.root / "leases.json")
      checkpoint (if leases.isNil: "missing" else: $leases)
      let bridge = leases.leaseByStatsKey("bridge")
      let hidden = leases.leaseByStatsKey("hidden")
      check hidden.idOf > 0
      check hidden.parentOf == bridge.idOf
      # The implicit token: one slot and no memory, whatever was asked.
      check hidden.cpuOf == 1000
      check hidden.memoryOf == 0
      check leases.hostLeaseCount == 1

    test "a hidden bridge whose lease holds less than a slot: width 1, " &
        "never the host":
      # `acquire --cpu 500` gives the jobserver under it a 500m sub-lease,
      # so the bridge's lease cannot hold the one slot a hidden client asks
      # for, and the daemon answers `denied`. A client that saw the FIFO
      # would run on its implicit token; this one must too, not exit 1.
      var daemon = startNestedDaemon("rqbrd", 2000)
      defer: daemon.stop()
      let script = daemon.writeScript("small.sh", """
rm -f "$RUNQUOTA_JOBSERVER_FIFO"
timeout -k 2 10 "$RQN_CLI" run --width 1 --stats-key small -- sh -c 'echo "small-width=$RUNQUOTA_RUN_WIDTH"'
echo "small-rc=$?"
timeout -k 2 10 "$RQN_CLI" acquire --stats-key small-acquire -- echo small-acquire-ran
echo "small-acquire-rc=$?"
timeout -k 2 10 "$RQN_CLI" jobserver --width 1 --stats-key small-jobserver -- echo small-jobserver-ran
echo "small-jobserver-rc=$?"
""")
      let outer = daemon.runOuter(["acquire", "--cpu", "500", "--stats-key",
        "outer", "--", daemon.env["RQN_CLI"], "jobserver", "--width", "1",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check "small-rc=0" in outer.output
      check "small-width=1" in outer.output
      check "small-acquire-ran" in outer.output
      check "small-acquire-rc=0" in outer.output
      check "small-jobserver-ran" in outer.output
      check "small-jobserver-rc=0" in outer.output
      # One notice line per client, naming the bridge's lease.
      for who in ["run", "acquire", "jobserver"]:
        var notices = 0
        for line in outer.output.splitLines():
          if "cannot hold one slot" in line and
              line.startsWith("runquota " & who & ": RUNQUOTA_BRIDGE_LEASE="):
            inc notices
        checkpoint who & " notices: " & $notices
        check notices == 1

    test "a hidden bridge whose lease has ended sends the client to the " &
        "host, naming RUNQUOTA_BRIDGE_LEASE":
      var daemon = startNestedDaemon("rqbre", 2000)
      defer: daemon.stop()
      var env = daemon.env.withBridgeVariables(daemon.root / "gone")
      for who in ["run", "jobserver"]:
        let run = daemon.runWith(env, [who, "--width", "1", "--stats-key",
          "ended-" & who, "--", "echo", who & "-ran"], OuterBoundSeconds)
        checkpoint run.output
        check run.code == 0
        check (who & "-ran") in run.output
        check "RUNQUOTA_BRIDGE_LEASE=987654 cannot be used" in run.output
        check "RUNQUOTA_PARENT_LEASE" notin run.output

    test "an expected peak is not sent from inside a bridge, and run " &
        "says why":
      var daemon = startNestedDaemon("rqbrx", 2000)
      defer: daemon.stop()
      # `run --verbose` echoes its command line, so the command builds its
      # marker with printf: "expect-joined-ran" reaches the output only when
      # the command really ran (an `echo expect-joined-ran` passed the check
      # with the command replaced by `true`).
      let script = daemon.writeScript("expect.sh", """
"$RQN_CLI" run --verbose --expect-mem 2GiB --stats-key expect-joined -- printf '%s-ran\n' expect-joined
echo "expect-joined-rc=$?"
""")
      let outer = daemon.runOuter(["jobserver", "--width", "2",
        "--stats-key", "bridge", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "expect-joined-ran" in outer.output
      check "expect-joined-rc=0" in outer.output
      check "runquota run: --expect-mem not sent: the command joins a " &
        "jobserver bridge" in outer.output
      check "expected peak" notin outer.output

    test "a nested run starts with what it has when the grow comes late":
      var daemon = startNestedDaemon("rqbrlate", 8000)
      defer: daemon.stop()
      discard daemon.writeFakeNim()
      daemon.env.del("RUNQUOTA_TEST_GROW_WAIT_MS")
      daemon.env.del("RUNQUOTA_TEST_TOKEN_WAIT_MS")
      var fifo = openJobserverFifo(0)
      defer: fifo.closeJobserverFifo()
      check fifo.openGrowRequests()
      daemon.env["RUNQUOTA_JOBSERVER_FIFO"] = fifo.path
      daemon.env["MAKEFLAGS"] = "-j8 --jobserver-auth=fifo:" & fifo.path
      let start = getMonoTime()
      let run = daemon.runOuter(["run", "--verbose", "--width", "8",
        "--stats-key", "late", "--", daemon.env["RQN_NIM"], "c", "late"], 10)
      let elapsed = inMilliseconds(getMonoTime() - start)
      checkpoint run.output
      check not run.timedOut
      check run.code == 0
      check "asked the jobserver bridge to grow" in run.output
      check "late width=1 parallelBuild=1" in run.output
      # Both polls round their remaining time down to whole milliseconds.
      check elapsed >= 100 + 200 - 2
      check fifo.takeGrowRequests() == 1

    test "a bridge narrowed by an idle gap grows back for a nested run":
      var daemon = startNestedDaemon("rqbrn", 8000)
      defer: daemon.stop()
      daemon.env["RUNQUOTA_TEST_GROW_WAIT_MS"] = "10000"
      discard daemon.writeFakeNim()
      let script = daemon.writeScript("idle.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
"$RQN_CLI" run --width 8 --stats-key first -- "$RQN_NIM" c first
# Once the grow FIFO appears, there are no tokens to collect. Ask at
# once so a delayed client in poll() cannot be mistaken for a blocked
# reader on two consecutive looks and trigger a guessed grow first.
export RUNQUOTA_TEST_TOKEN_WAIT_MS=0
sleep 1
while [ ! -p "${RUNQUOTA_JOBSERVER_FIFO%/*}/grow" ]; do sleep 0.02; done
"$RQN_CLI" run --width 8 --stats-key after-idle -- "$RQN_NIM" c after-idle
sleep 0.3
while [ ! -p "${RUNQUOTA_JOBSERVER_FIFO%/*}/grow" ]; do sleep 0.02; done
"$RQN_CLI" run --width 8 --stats-key after-short -- "$RQN_NIM" c after-short
""")
      let outer = daemon.runOuter(["jobserver", "--verbose", "--width",
        "1:8", "--stats-key", "bridge", "--", "sh", script],
        OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "bridge-width=8" in outer.output
      check "first width=8" in outer.output
      check "after-idle width=8" in outer.output
      check "after-short width=8" in outer.output
      # Not vacuous: the bridge did narrow itself in the idle gaps, so each
      # later run's width came from a grow.
      check outer.output.count("narrowed itself to 1 ") >= 2
      when defined(linux):
        # Linux can distinguish a real request from guessed demand on
        # macOS, where an empty FIFO alone can trigger a grow.
        check outer.output.count("a nested client asked for tokens") >= 2
        if getEnv("RUNQUOTA_TEST_KNOBS") == "1":
          let knob = "RUNQUOTA_TEST_GROW_WAIT_MS=10000 applied"
          check outer.output.count(knob) >= 2

    test "a bridge that cannot grow offers no grow FIFO, so a nested run " &
        "short of tokens starts at once":
      # `--width 1:16` on an 8-CPU budget: granted 8, below its preferred
      # width for good. RunQuota widens a lease toward the width it last
      # asked to grow to whenever CPU is free, and only the bridge's own
      # narrowing lowers that width, so a grow request changes nothing
      # until the bridge narrows itself again. A nested run that finds every
      # token held by a sibling must start at once, not ask and wait two
      # more polls (about 1310 ms for a 1 s command, against 1100 ms).
      # Twice: before the bridge ever narrowed, and after it narrowed over
      # an idle gap and grew back for the second holder, whose own grow
      # must still work (the case above).
      var daemon = startNestedDaemon("rqbrg", 8000)
      defer: daemon.stop()
      daemon.env["RUNQUOTA_TEST_GROW_WAIT_MS"] = "10000"
      discard daemon.writeFakeNim()
      for k in 1 .. 2:
        discard daemon.writeScript("nested" & $k & ".sh",
          """
t0=$(date +%s%N)
"$RQN_CLI" run --verbose --width 8 --stats-key nested""" & $k &
          """ -- "$RQN_NIM" c nested""" & $k &
          """ "$RQN_DIR/sleep1.sh"
t1=$(date +%s%N)
echo "nested""" & $k & """-millis=$(( (t1 - t0) / 1000000 ))"
""")
      discard daemon.writeScript("sleep1.sh", "sleep 1\n")
      let script = daemon.writeScript("full.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
"$RQN_CLI" run --width 8 --stats-key holder1 -- "$RQN_NIM" c holder1 "$RQN_DIR/nested1.sh"
sleep 1
while [ ! -p "${RUNQUOTA_JOBSERVER_FIFO%/*}/grow" ]; do sleep 0.02; done
"$RQN_CLI" run --width 8 --stats-key holder2 -- "$RQN_NIM" c holder2 "$RQN_DIR/nested2.sh"
""")
      let outer = daemon.runOuter(["jobserver", "--verbose", "--width",
        "1:16", "--stats-key", "bridge", "--", "sh", script],
        OuterBoundSeconds)
      checkpoint outer.output
      prerequisite "bridge-width=8" in outer.output,
        "the bridge was not granted the whole 8-CPU budget:\n" & outer.output
      check not outer.timedOut
      check outer.code == 0
      check "holder1 width=8" in outer.output
      check "nested1 width=1" in outer.output
      # The bridge narrowed itself in the gap, and the holder's grow
      # brought it back to the budget.
      check "narrowed itself to 1 " in outer.output
      check "holder2 width=8" in outer.output
      check "nested2 width=1" in outer.output
      # Neither nested run asked: no grow FIFO was there to ask through.
      check "asked the jobserver bridge to grow" notin outer.output
      for line in outer.output.splitLines():
        if line.startsWith("nested") and "-millis=" in line:
          echo "    measured: ", line

    test "control: without the bridge's jobserver the nested run queues " &
        "at the host behind the bridge":
      var daemon = startNestedDaemon("rqbrc", 8000)
      defer: daemon.stop()
      let script = daemon.writeScript("control.sh", """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
env -u MAKEFLAGS -u CARGO_MAKEFLAGS -u RUNQUOTA_JOBSERVER_FIFO timeout -k 2 5 "$RQN_CLI" run --width 1 --stats-key control -- echo control-ran
echo "control-rc=$?"
""")
      # The bridge must hold the whole budget while the nested run asks.
      # A bridge that narrows itself gives its idle width back, and the
      # nested run would then be admitted at the host, which is not what
      # this control is about. So it is told the daemon predates client
      # narrowing (`RUNQUOTA_TEST_ASSUME_DAEMON_MINOR`), as a bridge that
      # keeps its grant.
      let env = newStringTable(modeCaseSensitive)
      for key, value in daemon.env: env[key] = value
      env["RUNQUOTA_TEST_ASSUME_DAEMON_MINOR"] = $(ClientNarrowMinor - 1)
      let outer = daemon.runWith(env, ["jobserver", "--width", "1:8",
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
