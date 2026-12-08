## A nested client that asks for more memory than its parent lease has free
## gets a sub-lease of what the parent has free, and says so once.
##
## WHY. RunQuota's memory figures are admission declarations, and the caps
## derived from them are advisory. A plain `runquota run` declares 128 MiB
## unless told otherwise, a figure nobody chose. A build step inside it
## that ran `runquota acquire --mem 2gib -- ...` was denied (exit 1, its
## command never ran) against a limit that limits nothing. Clamping to the
## parent's WHOLE memory removed the denial but serialised siblings: each
## child held all 128 MiB, so three concurrent steps under a 4-slot parent
## ran one at a time. So the client marks the request's memory clampable
## (the protocol minor `FreeMemoryClampMinor`), and the daemon, which alone
## knows what the parent's other sub-leases hold, clamps it to the parent's
## FREE memory, 0 included: a child never queues on memory. Against an
## older daemon the client clamps to the parent's total memory itself, from
## `RUNQUOTA_PARENT_MEMORY_BYTES`.
##
## THE CASES, each under an outer `runquota run` whose lease declares the
## default 128 MiB:
##
## * `acquire --mem 2gib`, `run --mem 2GiB` and `jobserver --mem 2GiB`
##   (the bridge, which takes a sub-lease of its parent the same way) run
##   their commands under a sub-lease of the outer lease whose memory equals
##   the outer lease's (all of it is free), read back from `runquota leases
##   --json` while the sub-lease is held. Each prints the clamp notice
##   exactly once.
## * SIBLINGS DO NOT SERIALISE: three concurrent `acquire --cpu 1000 --mem
##   2gib` under a `run --width 4` parent all run at once (peak concurrency
##   3 of 3); the first holds 128 MiB and the others what is left, 0.
## * AGAINST AN OLDER DAEMON (the client told the daemon is one minor below
##   `FreeMemoryClampMinor`, `RUNQUOTA_TEST_DAEMON_MINOR`): the client
##   clamps to the parent's total memory, each child holds all 128 MiB, and
##   the same three run one at a time (peak 1 of 3). This is the old path,
##   and the control that shows the first case measures the daemon's clamp.
## * CONTROL, within the parent: `acquire --mem 64MiB` asks for 64 MiB,
##   gets it, and prints no notice. Without it the first case could pass by
##   every sub-lease simply being given its parent's memory.
## * CONTROL, no figure from the parent and an older daemon: with
##   `RUNQUOTA_PARENT_MEMORY_BYTES` removed and the client told the daemon
##   predates the clamp, the request is sent as asked and the daemon's
##   denial stands (exit 1, command not run), as for CPU without
##   `RUNQUOTA_PARENT_CPU_MILLI`. This shows the outer lease really is
##   smaller than the request, so the first case exercises the clamp.
## * NO FIGURE FROM THE PARENT, current daemon: the daemon clamps all the
##   same, since it knows the parent; the variable matters only for an
##   older daemon.
## * A PARENT THAT HOLDS NO MEMORY OF ITS OWN (a nested `run` without
##   `--mem`) exports 0, and a client below it asking for 1 GiB runs inside
##   the reservation above it, at 0, with the notice.
## * THE NOTICE IS ON STDERR: each of the three, with its two streams
##   written to separate files, prints the notice on stderr, and its stdout
##   holds exactly what its command printed.
## * A PARENT THE DAEMON CANNOT USE (it names another daemon run): each of
##   the three falls back to a host lease sent the `--mem` asked for,
##   unclamped, and prints no clamp notice. A notice printed before the
##   sub-lease request was refused would be false.
##
## No mocks: the shipped `runquota` and `runquotad`, a private daemon, and
## `/bin/sh` scripts standing in for a build step.

when defined(posix):
  import std/[json, os, strtabs, strutils, unittest]

  import nested_clients_fixture
  import runquota_protocol

  const
    OlderMinor = FreeMemoryClampMinor - 1'u16
      ## A daemon that predates the free-memory clamp, as the client is told
      ## through `RUNQUOTA_TEST_DAEMON_MINOR`.
    OuterBoundSeconds = 60
      ## Far above the few seconds the nested runs take on a loaded host.
    ParentMemory = 128'i64 * 1024 * 1024
      ## What a plain `runquota run` declares (`RunLeaseMemoryBytes`).
    ClampNotice = "is more than parent lease"
      ## The stable part of the one-line notice a clamping client prints.

  proc noticeCount(output, who: string): int =
    ## Lines that are `who`'s clamp notice.
    for line in output.splitLines():
      if line.startsWith(who & ": --mem ") and ClampNotice in line:
        inc result

  suite "a nested client's memory is clamped to its parent's":
    test "acquire, run and jobserver above the parent's memory run at it":
      var daemon = startNestedDaemon("rqmcl", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("clamp.sh", """
echo "outer-mem=$RUNQUOTA_PARENT_MEMORY_BYTES"
"$RQN_CLI" acquire --mem 2gib --stats-key m-acquire -- sh -c '"$RQN_CLI" leases --json > "$RQN_DIR/acquire.json"; echo m-acquire-ran'
echo "m-acquire-rc=$?"
"$RQN_CLI" run --width 1 --mem 2GiB --stats-key m-run -- sh -c '"$RQN_CLI" leases --json > "$RQN_DIR/run.json"; echo m-run-ran'
echo "m-run-rc=$?"
"$RQN_CLI" jobserver --width 1 --mem 2GiB --stats-key m-jobserver -- sh -c '"$RQN_CLI" leases --json > "$RQN_DIR/jobserver.json"; echo m-jobserver-ran'
echo "m-jobserver-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check ("outer-mem=" & $ParentMemory) in outer.output
      for (who, key, file) in [("runquota acquire", "m-acquire", "acquire.json"),
                               ("runquota run", "m-run", "run.json"),
                               ("runquota jobserver", "m-jobserver",
                                "jobserver.json")]:
        checkpoint who
        check (key & "-ran") in outer.output
        check (key & "-rc=0") in outer.output
        check outer.output.noticeCount(who) == 1
        let leases = readJsonFile(daemon.root / file)
        checkpoint file & ": " & (if leases.isNil: "missing" else: $leases)
        let parent = leases.leaseByStatsKey("outer")
        let inner = leases.leaseByStatsKey(key)
        check parent.memoryOf == ParentMemory
        # A sub-lease of the outer lease, holding exactly its memory.
        check inner.parentOf == parent.idOf
        check inner.memoryOf == ParentMemory
        check leases.hostLeaseCount == 1

    test "control: a request within the parent's memory is sent as asked, " &
        "with no notice":
      var daemon = startNestedDaemon("rqmcw", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("within.sh", """
"$RQN_CLI" acquire --mem 64MiB --stats-key within -- sh -c '"$RQN_CLI" leases --json > "$RQN_DIR/within.json"; echo within-ran'
echo "within-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "within-ran" in outer.output
      check "within-rc=0" in outer.output
      check ClampNotice notin outer.output
      let leases = readJsonFile(daemon.root / "within.json")
      checkpoint (if leases.isNil: "missing" else: $leases)
      let inner = leases.leaseByStatsKey("within")
      check inner.parentOf == leases.leaseByStatsKey("outer").idOf
      check inner.memoryOf == 64'i64 * 1024 * 1024

    test "control: an older daemon without the parent's memory denies " &
        "the request, as before":
      var daemon = startNestedDaemon("rqmcn", 1000)
      defer: daemon.stop()
      daemon.env["RQN_OLD_MINOR"] = $OlderMinor
      let script = daemon.writeScript("unclamped.sh", """
env -u RUNQUOTA_PARENT_MEMORY_BYTES RUNQUOTA_TEST_DAEMON_MINOR="$RQN_OLD_MINOR" "$RQN_CLI" acquire --mem 2gib --stats-key unclamped -- touch "$RQN_DIR/unclamped-ran"
echo "unclamped-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check ("RUNQUOTA_TEST_DAEMON_MINOR=" & $OlderMinor & " applied") in
        outer.output
      check "unclamped-rc=1" in outer.output
      check "exceeds its parent's memory" in outer.output
      check ClampNotice notin outer.output
      check not fileExists(daemon.root / "unclamped-ran")

    test "without the parent's memory a current daemon clamps all the same":
      var daemon = startNestedDaemon("rqmcd", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("daemonclamp.sh", """
env -u RUNQUOTA_PARENT_MEMORY_BYTES "$RQN_CLI" acquire --mem 2gib --stats-key dclamp -- sh -c '"$RQN_CLI" leases --json > "$RQN_DIR/dclamp.json"; echo dclamp-ran'
echo "dclamp-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "dclamp-ran" in outer.output
      check "dclamp-rc=0" in outer.output
      check outer.output.noticeCount("runquota acquire") == 1
      let leases = readJsonFile(daemon.root / "dclamp.json")
      checkpoint (if leases.isNil: "missing" else: $leases)
      let inner = leases.leaseByStatsKey("dclamp")
      check inner.parentOf == leases.leaseByStatsKey("outer").idOf
      check inner.memoryOf == ParentMemory

    proc siblingsUnderWidth4(daemon: var NestedDaemon; olderDaemon: bool):
        tuple[outer: OuterRun, peak, jobs: int] =
      ## Three concurrent `acquire --cpu 1000 --mem 2gib` under an outer
      ## `run --width 4` (128 MiB), each recording its start and end in
      ## `overlap.log` around a one-second sleep; with `olderDaemon` each is
      ## told its daemon is one minor below `FreeMemoryClampMinor`.
      if olderDaemon:
        daemon.env["RQN_KNOB"] = "RUNQUOTA_TEST_DAEMON_MINOR=" & $OlderMinor
      else:
        daemon.env["RQN_KNOB"] = "RQN_NO_KNOB=1"
      let script = daemon.writeScript("siblings.sh", """
for i in 1 2 3; do
  env "$RQN_KNOB" "$RQN_CLI" acquire --cpu 1000 --mem 2gib --stats-key "sib$i" -- sh -c 'echo "+ $(date +%s%N)" >> "$RQN_DIR/overlap.log"; sleep 1; echo "- $(date +%s%N)" >> "$RQN_DIR/overlap.log"' &
done
wait
""")
      let outer = daemon.runOuter(["run", "--width", "4", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      let (peak, jobs) = peakConcurrency(daemon.root / "overlap.log")
      (outer, peak, jobs)

    test "three siblings above the parent's memory run at once":
      var daemon = startNestedDaemon("rqmcp", 4000)
      defer: daemon.stop()
      let (outer, peak, jobs) = daemon.siblingsUnderWidth4(false)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check jobs == 3
      check peak == 3
      check outer.output.noticeCount("runquota acquire") == 3
      # What was GRANTED: one sibling holds all 128 MiB and the others
      # what was left of it, 0.
      check outer.output.count("granted 128.0 MiB") == 1
      check outer.output.count("granted 0 bytes") == 2

    test "against an older daemon the siblings are clamped to the " &
        "parent's total memory and run one at a time":
      var daemon = startNestedDaemon("rqmco", 4000)
      defer: daemon.stop()
      let (outer, peak, jobs) = daemon.siblingsUnderWidth4(true)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check ("RUNQUOTA_TEST_DAEMON_MINOR=" & $OlderMinor & " applied") in
        outer.output
      check jobs == 3
      check peak == 1
      check outer.output.noticeCount("runquota acquire") == 3
      check outer.output.count("granted 128.0 MiB") == 3

    test "under a parent that holds no memory of its own, the request " &
        "is clamped to 0":
      var daemon = startNestedDaemon("rqmcz", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("zero.sh", """
"$RQN_CLI" run --width 1 --stats-key middle -- sh -c 'echo "middle-mem=$RUNQUOTA_PARENT_MEMORY_BYTES"; "$RQN_CLI" acquire --mem 1GiB --stats-key bottom -- sh -c "\"\$RQN_CLI\" leases --json > \"\$RQN_DIR/zero.json\"; echo bottom-ran"; echo "bottom-rc=$?"'
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "middle-mem=0" in outer.output
      check "bottom-ran" in outer.output
      check "bottom-rc=0" in outer.output
      check outer.output.noticeCount("runquota acquire") == 1
      let leases = readJsonFile(daemon.root / "zero.json")
      checkpoint (if leases.isNil: "missing" else: $leases)
      let middle = leases.leaseByStatsKey("middle")
      let bottom = leases.leaseByStatsKey("bottom")
      check middle.memoryOf == 0
      check bottom.parentOf == middle.idOf
      check bottom.memoryOf == 0

    test "the notice is on stderr, and the command's stdout is untouched":
      # `runOuter` merges the outer client's streams, so each nested client
      # writes its own two streams to separate files here.
      var daemon = startNestedDaemon("rqmcs", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("streams.sh", """
"$RQN_CLI" acquire --mem 2gib --stats-key s-acquire -- echo s-acquire-stdout > "$RQN_DIR/acquire.out" 2> "$RQN_DIR/acquire.err"
echo "s-acquire-rc=$?"
"$RQN_CLI" run --width 1 --mem 2GiB --stats-key s-run -- echo s-run-stdout > "$RQN_DIR/run.out" 2> "$RQN_DIR/run.err"
echo "s-run-rc=$?"
"$RQN_CLI" jobserver --width 1 --mem 2GiB --stats-key s-jobserver -- echo s-jobserver-stdout > "$RQN_DIR/jobserver.out" 2> "$RQN_DIR/jobserver.err"
echo "s-jobserver-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      for (who, key, stem) in [("runquota acquire", "s-acquire", "acquire"),
                               ("runquota run", "s-run", "run"),
                               ("runquota jobserver", "s-jobserver",
                                "jobserver")]:
        checkpoint who
        check (key & "-rc=0") in outer.output
        let errPath = daemon.root / (stem & ".err")
        let outPath = daemon.root / (stem & ".out")
        let errText = if fileExists(errPath): readFile(errPath) else: ""
        let outText = if fileExists(outPath): readFile(outPath) else: ""
        checkpoint "stderr: " & errText
        checkpoint "stdout: " & outText
        check errText.noticeCount(who) == 1
        # Exactly what the command printed: no notice, nothing else.
        check outText == key & "-stdout\n"

    test "a parent the daemon cannot use: no notice, and a host lease " &
        "with the memory asked for":
      # The parent named by the environment does not exist, so the daemon
      # refuses it as unusable and each client falls back to a host lease.
      # That lease is sent the `--mem` asked for, unclamped, so a clamp
      # notice printed before the refusal would be false.
      var daemon = startNestedDaemon("rqmcu", 1000)
      defer: daemon.stop()
      let asked = 64'i64 * 1024 * 1024
      for (verb, key) in [("acquire", "u-acquire"), ("run", "u-run"),
                          ("jobserver", "u-jobserver")]:
        let who = "runquota " & verb
        checkpoint who
        var env = newStringTable(modeCaseSensitive)
        for k, v in daemon.env: env[k] = v
        env["RUNQUOTA_PARENT_LEASE"] = "9999@0123456789abcdef"
        env["RUNQUOTA_PARENT_MEMORY_BYTES"] = "0"
        let file = key & ".json"
        var args = @[verb]
        if verb != "acquire": args.add @["--width", "1"]
        args.add @["--mem", "64MiB", "--stats-key", key, "--", "sh", "-c",
          "\"$RQN_CLI\" leases --json > \"$RQN_DIR/" & file & "\"; echo " &
            key & "-ran"]
        let run = daemon.runWith(env, args, OuterBoundSeconds)
        checkpoint run.output
        check not run.timedOut
        check run.code == 0
        check (key & "-ran") in run.output
        # The unusable-parent path really was taken.
        check "cannot be used" in run.output
        check "taking a host lease" in run.output
        check ClampNotice notin run.output
        let leases = readJsonFile(daemon.root / file)
        checkpoint file & ": " & (if leases.isNil: "missing" else: $leases)
        let lease = leases.leaseByStatsKey(key)
        check lease.parentOf == 0
        check lease.memoryOf == asked
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_nested_client_memory_is_clamped_to_its_parent", "POSIX",
    "its fixtures drive a private runquotad over a Unix-domain socket and POSIX process APIs")
