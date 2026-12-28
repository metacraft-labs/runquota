## `runquota run --time-limit DURATION` ends the command when it has run that
## long, counted from its start: SIGTERM, then the stop grace, then its end;
## exit status 124, as `timeout(1)` gives.
##
## WHY IT MUST HOLD: a daemon with `admission.small-jobs-pass` on takes a job
## with a short limit for a short one the first time it sees it. A limit that
## only informs would let any job past a waiting large request.
##
## WHAT IS GUARDED, each with the change that turns it red:
## * A command still running at its limit is told to end, and its status is
##   124 whatever it exits with. Mutation: the limit not enforced (the
##   command runs its 30 s).
## * One that ignores SIGTERM is killed after the stop grace. Mutation: only
##   the signal, no kill.
## * One that ends in time keeps its own status. Mutation: 124 always.
## * Waiting for the lease does not count. Mutation: the limit counted from
##   the request.
## * A lease shows the limit its request stated, with a long stop grace on
##   top. Mutations: the figure not sent; the grace left out.
## * The run is recorded as cancelled (termination `refused`) when it ended with status 0 after being
##   told to end, and as a time-out otherwise, never as a success. Mutation:
##   the finish left as it was.
## * A daemon below `TimeLimitMinor` is not sent the figure, on both request
##   paths: it would refuse the whole request. Mutation: the client's minor
##   check dropped (an old client's bytes are `t_time_limit_codec`'s).
## * The limit holds without a daemon too, under a parent lease, and inside a
##   jobserver bridge. Mutation: the bridge's launch without the limit.
## * A launcher that was stopped before the limit, whose command ignores the
##   stop, still ends it at the limit where no stop grace does. Mutation:
##   any earlier stop drops the limit.
## * What the command started is ended with it where it has a cgroup of its
##   own: a process that ignores SIGTERM after the command obeyed it.
##
## NO MOCKS, ONE STAND-IN: no daemon of an older minor can be started, so the
## case for one lowers the connected client's own record of the daemon's
## minor, as an older `HelloOk` would have (as `t_expected_memory_requests`
## does); the daemon it talks to is real. Otherwise: the shipped `runquota` CLI, its commands `/bin/sh` lines, and a
## real private `runquotad` (`tests/support/private_daemon_fixture`). Times
## are bounded from above generously (a busy host) and from below exactly.

import ../support/reasoned_skip

when defined(posix):
  import std/[json, monotimes, os, osproc, sequtils, streams, strtabs, strutils, times,
    unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol

  import daemon_binary
  import private_daemon_fixture
  when defined(linux):
    import cgroup_test_root

  const Budget = 60_000

  type Ran = tuple[code: int; output: string; millis: int64]

  proc run(env: StringTableRef; root: string; args: openArray[string]): Ran =
    let began = getMonoTime()
    let step = startProcess(cliPath(), workingDir = root, env = env,
      args = @["run"] & @args, options = {poStdErrToStdOut})
    result.code = step.waitForExit(Budget)
    result.millis = (getMonoTime() - began).inMilliseconds
    if step.running: step.kill()
    result.output = step.outputStream.readAll()
    step.close()
    checkpoint("exit " & $result.code & " after " & $result.millis & " ms:\n" &
      result.output)

  const
    Stubborn = "trap '' TERM; while :; do sleep 0.1; done"
    CleanEnd = "trap 'exit 0' TERM; while :; do sleep 0.1; done"

  suite "run --time-limit":
    test "enforced with and without a daemon":
      let root = scratchDir("rqtl")
      let socket = root / "rq.sock"
      let env = privateEnv(socket)
      for leased in [false, true]:
        checkpoint(if leased: "with a daemon" else: "without a daemon")
        var daemon: Process
        if leased:
          daemon = launchOwned(root, socket, env, daemonArgs(root, socket,
            ["--cpu-milli", "1000", "--memory-bytes", $(1 shl 30)]),
            what = "the private daemon")
        defer:
          if leased: stopOwned(daemon)
        block atTheLimit:
          let got = env.run(root, ["--time-limit", "1s", "--", "sleep", "30"])
          check got.code == 124
          check got.millis in 1000 .. 25_000
          check "--time-limit of 1s" in got.output
        block cleanEnd:
          let got = env.run(root, ["--time-limit", "1s", "--", "/bin/sh", "-c",
            CleanEnd])
          check got.code == 124
        block stubborn:
          let got = env.run(root, ["--time-limit", "1s", "--stop-grace", "1",
            "--", "/bin/sh", "-c", Stubborn])
          check got.code == 124
          check got.millis in 2000 .. 30_000
        block inTime:
          let got = env.run(root, ["--time-limit", "60s", "--", "/bin/sh",
            "-c", "exit 7"])
          check got.code == 7
          check "--time-limit" notin got.output

    test "a stop the command ignores does not lift the limit":
      # Without a daemon the step has no cgroup of its own, so the stop
      # grace ends nothing.
      let root = scratchDir("rqtl4")
      let env = privateEnv(root / "rq.sock")
      let began = getMonoTime()
      let step = startProcess(cliPath(), workingDir = root, env = env,
        args = ["run", "--time-limit", "4s", "--stop-grace", "1", "--",
          "/bin/sh", "-c", "trap '' TERM; echo up > ready; " &
            "while :; do sleep 0.1; done"], options = {poStdErrToStdOut})
      defer: step.close()
      for _ in 0 ..< 60:
        if fileExists(root / "ready"): break
        sleep(50)
      check fileExists(root / "ready")
      step.terminate()
      check step.waitForExit(Budget) == 124
      check (getMonoTime() - began).inMilliseconds in 5000 .. 40_000

    test "in a jobserver bridge and under a parent lease":
      let root = scratchDir("rqtl5")
      let socket = root / "rq.sock"
      let env = privateEnv(socket)
      let daemon = launchOwned(root, socket, env, daemonArgs(root, socket,
        ["--cpu-milli", "2000", "--memory-bytes", $(1 shl 30)]),
        what = "the private daemon")
      defer: stopOwned(daemon)
      let inner = quoteShell(cliPath()) & " run --time-limit 1s -- sleep 30"
      for outer in [@["jobserver", "--width", "2"], @["run", "--width", "2"]]:
        checkpoint("inside runquota " & outer[0])
        let began = getMonoTime()
        let step = startProcess(cliPath(), workingDir = root, env = env,
          args = outer & @["--", "/bin/sh", "-c", inner],
          options = {poStdErrToStdOut})
        let code = step.waitForExit(Budget)
        let took = (getMonoTime() - began).inMilliseconds
        let said = step.outputStream.readAll()
        step.close()
        checkpoint(said)
        check code == 124
        check took in 1000 .. 25_000
        check "--time-limit of 1s" in said

    test "recorded as cancelled or timed out, never as a success":
      let root = scratchDir("rqtl6")
      let socket = root / "rq.sock"
      let env = privateEnv(socket)
      # The fixture's daemon records nothing; this one must.
      var args = daemonArgs(root, socket,
        ["--cpu-milli", "1000", "--memory-bytes", $(1 shl 30),
         "--observation-db", root / "observations.sqlite3",
         "--measurement", "capture=on"])
      args.keepItIf(it != "--no-write-stats")
      let daemon = launchOwned(root, socket, env, args,
        what = "the private daemon")
      defer: stopOwned(daemon)
      var capture = false
      for _ in 0 ..< 600:
        capture = "\"capture_enabled\":true" in
          cli(env, ["observations", "--json"]).output
        if capture: break
        sleep(50)
      check capture
      for (key, script, expected) in [
          ("limit/clean", CleanEnd, "refused"),
          ("limit/killed", "sleep 30", "timeout")]:
        check env.run(root, ["--time-limit", "1s", "--stats-key", key, "--",
          "/bin/sh", "-c", script]).code == 124
        var rows: seq[string]
        for _ in 0 ..< 200:
          rows = @[]
          for line in cli(env, ["stats", "export", key]).output.splitLines():
            if line.startsWith("{"): rows.add line
          if rows.len > 0: break
          sleep(50)
        check rows.len == 1
        if rows.len == 1:
          checkpoint(key & ": " & rows[0])
          check parseJson(rows[0]){"termination"}.getStr == expected

    test "a daemon below the minor is not sent the limit":
      let root = scratchDir("rqtl8")
      let socket = root / "rq.sock"
      let env = privateEnv(socket)
      let daemon = launchOwned(root, socket, env, daemonArgs(root, socket,
        ["--cpu-milli", "4000", "--memory-bytes", $(1 shl 30)]),
        what = "the private daemon")
      defer: stopOwned(daemon)
      for key in ["RUNQUOTA_SESSION", "RUNQUOTA_SESSION_PRIORITY",
          "RUNQUOTA_PARENT_LEASE", "RUNQUOTA_CLASS"]:
        delEnv(key)
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
      putEnv("RUNQUOTA_SOCKET", socket)
      for old in [false, true]:
        checkpoint(if old: "an older daemon" else: "this daemon")
        var client = connectDefault()
        defer: client.close()
        if old:
          client.capabilities.protocolMinor = TimeLimitMinor - 1
        check client.supportsTimeLimit() == not old
        var session = client.registerSession("time limit test", "0")
        let request = resourceRequest("limited", milliCpu(1000),
          bytes(1'u64 shl 20)).withTimeLimit(60_000)
        var direct = session.requestLease(request)
        var offered = session.requestLeaseWaiting(request)
        var seen = 0
        for row in parseJson(client.inspectionJson("leases"))["leases"]:
          if row["id"].getBiggestInt() in [BiggestInt(direct.id.value),
              BiggestInt(offered.id.value)]:
            inc seen
            if old: check row["time_limit_millis"].kind == JNull
            else: check row["time_limit_millis"].getInt() == 60_000
        check seen == 2
        direct.release()
        offered.release()
        session.closeSession()

    test "what the command started ends with it in its own cgroup":
      # The command obeys the SIGTERM; its child ignores it. Only a real cgroup
      # shows this: Linux, where this session may give a step one of its own.
      when defined(linux):
        var reason = ""
        let cgroups = delegatedTestRoot(reason)
        if cgroups.len == 0:
          skipBecause(reason)
        elif sharesLeaves(cgroups):
          discard removeTestRoot(cgroups)
          skipBecause("this test runs in a unit with a limit, where steps " &
            "share one cgroup; a unit without MemoryMax= gives each its own")
        else:
          let root = scratchDir("rqtl7")
          let socket = root / "rq.sock"
          let env = privateEnv(socket)
          env["RUNQUOTA_CGROUP_ROOT"] = cgroups
          let daemon = launchOwned(root, socket, env, daemonArgs(root, socket,
            ["--cpu-milli", "1000", "--memory-bytes", $(1 shl 30)]),
            what = "the private daemon")
          defer: stopOwned(daemon)
          # The child ends by itself after 20 s, and holds none of the step's
          # output, so a limit that leaves it alive fails here and does not
          # hang.
          let got = env.run(root, ["--time-limit", "2s", "--stop-grace", "1",
            "--", "/bin/sh", "-c", "(trap '' TERM; i=0; while [ $i -lt 200 ];" &
              " do i=$((i+1)); date +%s%N > beat; sleep 0.1; done) " &
              ">/dev/null 2>&1 & cat /proc/self/cgroup > where; wait"])
          check got.code == 124
          check cgroups.extractFilename in readFile(root / "where")
          # Before the child's own end.
          check got.millis < 15_000
          let last = readFile(root / "beat")
          check last.len > 0
          sleep(1000)
          check readFile(root / "beat") == last
          check removeTestRoot(cgroups) == ""
      else:
        skipBecause("a step has no cgroup of its own on this system")

    test "the wait does not count, and the lease shows the limit":
      let root = scratchDir("rqtl2")
      let socket = root / "rq.sock"
      let env = privateEnv(socket)
      let daemon = launchOwned(root, socket, env, daemonArgs(root, socket,
        ["--cpu-milli", "1000", "--memory-bytes", $(1 shl 30)]),
        what = "the private daemon")
      defer: stopOwned(daemon)
      # The one CPU is taken for 4 s; the second step's limit is 2 s.
      let holder = startProcess(cliPath(), workingDir = root, env = env,
        args = ["run", "--", "sleep", "4"], options = {poStdErrToStdOut})
      defer: holder.close()
      var held = false
      for _ in 0 ..< 200:
        held = cli(env, ["leases", "--json"]).output.contains("running")
        if held: break
        sleep(50)
      check held
      let waiting = startProcess(cliPath(), workingDir = root, env = env,
        args = ["run", "--time-limit", "2s", "--", "/bin/sh", "-c",
          "echo started; exit 3"], options = {poStdErrToStdOut})
      defer: waiting.close()
      var shown = false
      for _ in 0 ..< 60:
        shown = cli(env, ["leases", "--json"]).output.contains(
          "\"time_limit_millis\":2000")
        if shown: break
        sleep(50)
      check shown
      check waiting.waitForExit(Budget) == 3
      # A stop grace of over a minute is part of what the daemon is told.
      let long = startProcess(cliPath(), workingDir = root, env = env,
        args = ["run", "--time-limit", "2s", "--stop-grace", "100", "--",
          "sleep", "1"], options = {poStdErrToStdOut})
      defer: long.close()
      shown = false
      for _ in 0 ..< 60:
        shown = cli(env, ["leases", "--json"]).output.contains(
          "\"time_limit_millis\":102000")
        if shown: break
        sleep(50)
      check shown
      check long.waitForExit(Budget) == 0
      check holder.waitForExit(Budget) == 0

    test "a duration that is none is refused before the command runs":
      let root = scratchDir("rqtl3")
      let env = privateEnv(root / "rq.sock")
      for bad in ["10", "0s", "-1m", "soon", "8d", ""]:
        checkpoint("'" & bad & "'")
        let got = env.run(root, ["--time-limit", bad, "--", "/bin/sh", "-c",
          "echo ran"])
        check got.code == 2
        check "--time-limit" in got.output
        check "\nran" notin "\n" & got.output
else:
  platformUnavailable("t_run_time_limit", "Linux and macOS",
    "the cases drive /bin/sh steps against a private Unix-socket daemon")
