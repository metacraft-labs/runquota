## A learned memory cap WARNS; a kill-mode launch is killed only past the
## kill figure, the memory nobody else was promised at the grant (operator
## decision 2026-12-07, "warn first, kill at the budget").
##
## The defect this guards: two legitimate runs were killed at 2 × a peak
## learned from lighter runs of the same command id. Now:
##
## * a real `runquota run` tree whose peak passes its armed learned cap but
##   stays under the kill figure K ends with its own success, the CLI prints
##   the warning naming K, and the daemon records the breach without taking
##   the peak as the command's new maximum. Mutation: enforcing the learned
##   cap in kill mode (the old rule) kills the allocator, and this test goes
##   red on its exit status.
## * a tree that passes K is killed there, and the report says it passed its
##   learned cap first. The daemon records the kill as a breach of the
##   budget; one such kill does not raise the admission figure (since
##   2026-12-10, a second among the last 8 finishes would), and neither
##   does one warned run, whose peak only enters the window.
##
## How it is driven (Linux only, needing a delegated cgroup root of the
## test's own; it skips with the reason without one). A private runquotad
## with a 16 GiB budget. The test holds a 14.5 GiB lease of another command
## in it, so K = max(1 GiB, 16 − 14.5 GiB) = 1.5 GiB. That keeps the real
## memory the trees take near 1.5 GiB on a shared host. Three runs of
## 64 MiB arm a learned cap: 2 × 64 MiB, raised to the 1 GiB floor. Then one
## run allocates 1200 MiB (past the cap, under K) and one 2000 MiB (past K).
## The trees are this test binary's own `--alloc` mode, so no other program
## is involved. `RUNQUOTA_MEMORY_CAP=kill` states the mode, whatever the
## host file says.
##
## No mocks: the built `runquotad` and `runquota`, real cgroup limits.

when defined(linux):
  import std/[json, os, posix, strtabs, strutils, unittest]

  import runquota_client
  import runquota_core
  import rqm_daemon
  import cgroup_test_root

  var MAP_ANONYMOUS_FLAG {.importc: "MAP_ANONYMOUS",
      header: "<sys/mman.h>".}: cint

  proc allocateAndTouch(mib: int): bool =
    ## Anonymous memory the kernel must charge: every page written.
    let size = mib * 1024 * 1024
    let base = mmap(nil, size, PROT_READ or PROT_WRITE,
      MAP_PRIVATE or MAP_ANONYMOUS_FLAG, -1, 0)
    if base == MAP_FAILED:
      return false
    let bytes = cast[ptr UncheckedArray[byte]](base)
    var i = 0
    while i < size:
      bytes[i] = 1
      i += 4096
    true

  # This binary is also the trees' program.
  if paramCount() >= 2 and paramStr(1) == "--alloc":
    if not allocateAndTouch(parseInt(paramStr(2))):
      quit(3)
    echo "allocated"
    quit(0)

  const Key = "rqm-warn-first"

  proc runAlloc(env: StringTableRef; mib: int): tuple[code: int;
      output: string] =
    cli(env, ["run", "--stats-key", Key, "--", getAppFilename(), "--alloc",
      $mib])

  suite "warn first, kill at the budget":
    test "past the learned cap a tree is warned; past K it is killed":
      var rootReason = ""
      let testRoot = delegatedTestRoot(rootReason)
      if testRoot.len == 0:
        echo "SKIPPED: " & rootReason
        skip()
      else:
        defer:
          let left = removeTestRoot(testRoot)
          if left.len > 0: echo "test root left: " & left
        let daemon = startRqmDaemon("rqmwarnfirst")
        defer: daemon.stop()
        var env = privateEnv(daemon.socket)
        env["RUNQUOTA_CGROUP_ROOT"] = testRoot
        env["RUNQUOTA_MEMORY_CAP"] = "kill"

        var client = runquota_client.connectDefault()
        defer: client.close()
        var session = client.registerSession(SessionName, "0")
        # Another command holds 14.5 GiB of the 16 GiB budget: K is 1.5 GiB.
        var hold = session.requestLease(request("rqm-hold", 14848'u64 * MiB))

        for i in 1 .. int(MinLearnedCapFinishes):
          let arming = runAlloc(env, 64)
          checkpoint "arming run " & $i & ":\n" & arming.output
          require arming.code == 0
        let armed = client.learnedRow(Key, "session:runquota run")
        checkpoint $armed
        let maxBefore = armed.figure("max_observed_peak_bytes")
        require maxBefore > 0'u64 and maxBefore < 512'u64 * MiB

        # Past the learned cap (1 GiB), under K (1.5 GiB): warned, not killed.
        let warned = runAlloc(env, 1200)
        checkpoint warned.output
        check warned.code == 0
        check "allocated" in warned.output
        check "memory cap passed (warning)" in warned.output
        check "killed only past 1.5 GiB" in warned.output
        # The floor set this cap, and the report says so rather than "2 ×".
        check "cap 1.0 GiB = the 1.0 GiB floor (2 × the corroborated peak P" in
          warned.output
        let afterWarn = client.learnedRow(Key, "session:runquota run")
        checkpoint $afterWarn
        check afterWarn.figure("max_observed_peak_bytes") == maxBefore
        check afterWarn.figure("last_breach_cap_bytes") == 1'u64 * GiB
        check afterWarn.figure("last_breach_peak_bytes") > 1'u64 * GiB
        # One warned run is not corroborated: admission stays 1.25 × P, the
        # second-largest peak of the window, which is an arming run's.
        let p = afterWarn.figure("corroborated_peak_bytes")
        check p > 0'u64 and p < 512'u64 * MiB
        check afterWarn.figure("conservative_memory_bytes") ==
          p * 125'u64 div 100'u64

        # Past K: killed there, reported as having passed the learned cap.
        let killed = runAlloc(env, 2000)
        checkpoint killed.output
        check killed.code != 0
        check "allocated" notin killed.output
        check "stopped at the memory free when it started" in killed.output
        check "it passed its learned cap of 1.0 GiB first" in killed.output
        let afterKill = client.learnedRow(Key, "session:runquota run")
        checkpoint $afterKill
        check afterKill.figure("max_observed_peak_bytes") == maxBefore
        check afterKill.figure("last_breach_cap_bytes") == 1536'u64 * MiB
        # One kill at K is recorded only.
        check afterKill.figure("conservative_memory_bytes") ==
          afterWarn.figure("conservative_memory_bytes")
        hold.release()
        session.closeSession()
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_rqm_warn_first", "Linux",
    "it drives the launcher's kill at K through cgroup v2 memory limits on a delegated cgroup root; the warn-first policy itself is covered on every platform by tests/unit/t_rqm_launcher_policy.nim")
