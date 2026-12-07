## A nested client that asks for more memory than its parent lease holds
## gets a sub-lease of exactly the parent's memory, and says so once.
##
## WHY. RunQuota's memory figures are admission declarations, and the caps
## derived from them are advisory. A plain `runquota run` declares 128 MiB
## unless told otherwise, a figure nobody chose. A build step inside it
## that ran `runquota acquire --mem 2gib -- ...` was denied (exit 1, its
## command never ran) against a limit that limits nothing. A nested
## client's minimum CPU is already clamped to its parent's grant, which the
## parent's supervisor exports in `RUNQUOTA_PARENT_CPU_MILLI`; the memory
## is clamped the same way, from `RUNQUOTA_PARENT_MEMORY_BYTES`.
##
## THE CASES, each under an outer `runquota run --width 1` whose lease
## declares the default 128 MiB:
##
## * `acquire --mem 2gib`, `run --mem 2GiB` and `jobserver --mem 2GiB`
##   (the bridge, which takes a sub-lease of its parent the same way) run
##   their commands under a sub-lease of the outer lease whose memory equals
##   the outer lease's, read back from `runquota leases --json` while the
##   sub-lease is held. Each prints the clamp notice exactly once.
## * CONTROL, within the parent: `acquire --mem 64MiB` asks for 64 MiB,
##   gets it, and prints no notice. Without it the first case could pass by
##   every sub-lease simply being given its parent's memory.
## * CONTROL, no figure from the parent: with `RUNQUOTA_PARENT_MEMORY_BYTES`
##   removed, the request is sent as asked and the daemon's denial stands
##   (exit 1, command not run), as for CPU without
##   `RUNQUOTA_PARENT_CPU_MILLI`. This shows the outer lease really is
##   smaller than the request, so the first case exercises the clamp.
## * A PARENT THAT HOLDS NO MEMORY OF ITS OWN (a nested `run` without
##   `--mem`) exports 0, and a client below it asking for 1 GiB runs inside
##   the reservation above it, at 0, with the notice.
##
## No mocks: the shipped `runquota` and `runquotad`, a private daemon, and
## `/bin/sh` scripts standing in for a build step.

when defined(posix):
  import std/[json, os, strutils, unittest]

  import nested_clients_fixture

  const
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

    test "control: without the parent's memory the request is denied, " &
        "as before":
      var daemon = startNestedDaemon("rqmcn", 1000)
      defer: daemon.stop()
      let script = daemon.writeScript("unclamped.sh", """
env -u RUNQUOTA_PARENT_MEMORY_BYTES "$RQN_CLI" acquire --mem 2gib --stats-key unclamped -- touch "$RQN_DIR/unclamped-ran"
echo "unclamped-rc=$?"
""")
      let outer = daemon.runOuter(["run", "--width", "1", "--stats-key",
        "outer", "--", "sh", script], OuterBoundSeconds)
      checkpoint outer.output
      check not outer.timedOut
      check outer.code == 0
      check "unclamped-rc=1" in outer.output
      check "exceeds its parent's memory" in outer.output
      check ClampNotice notin outer.output
      check not fileExists(daemon.root / "unclamped-ran")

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
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_nested_client_memory_is_clamped_to_its_parent", "POSIX",
    "its fixtures drive a private runquotad over a Unix-domain socket and POSIX process APIs")
