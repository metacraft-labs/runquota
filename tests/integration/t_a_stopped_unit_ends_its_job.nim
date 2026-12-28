## Stopping a systemd unit that runs `runquota run` ends the job, although the
## job is not in the unit.
##
## RunQuota places a job in a cgroup of its own, outside the unit that asked
## for it. `systemctl stop` ends what is IN the unit: the client. The job is
## the client's to end.
##
## WHAT IS GUARDED, each with the change that makes it fail:
## * `systemctl stop`: a job that ignores SIGTERM, and its child, are gone once
##   the stop grace is over. Two parts of the launcher can end it, its wait
##   loop and the helper that outlives a killed launcher. Mutation: the kill
##   left out of BOTH (`waitForCompletion`, `killOwnLeafRaw`'s call).
## * nothing else ends: a process of the test outside the job lives.
##
## SKIPPED, with the reason, where this user has no `systemd-run --user` or no
## delegated cgroup v2 subtree. NO MOCKS: the real CLI and daemon, a real unit.

when defined(linux):
  import std/[os, osproc, posix, strtabs, strutils, times, unittest]

  import cgroup_test_root
  import daemon_binary
  import rqm_daemon

  proc tool(name: string): string =
    ## Its path as found, links not followed: in the Nix coreutils `true` and
    ## `sleep` are links to one program that acts by the name it is called.
    findExe(name, followSymlinks = false)

  proc systemdProblem(): string =
    if tool("systemd-run").len == 0:
      return "no systemd-run on PATH"
    let (output, code) = execCmdEx("systemd-run --user --wait --collect -q -- " &
      quoteShell(tool("true")))
    if code == 0: ""
    else: "systemd-run --user does not work here (exit " & $code & "): " &
      output.strip()

  proc lives(pid: Pid): bool = kill(pid, 0) == 0

  proc within(millis: int; done: proc (): bool): bool =
    let until = epochTime() + millis / 1000
    while true:
      if done(): return true
      if epochTime() > until: return false
      sleep(50)

  proc pidsIn(path: string): seq[Pid] =
    if fileExists(path):
      for word in readFile(path).splitWhitespace:
        result.add(Pid(parseInt(word)))

  suite "a unit that runs runquota":
    test "stopping it ends a job that ignores SIGTERM, and its child":
      var reason = systemdProblem()
      let root = if reason.len == 0: delegatedTestRoot(reason,
        checkLimits = false) else: ""
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        defer:
          let left = removeTestRoot(root)
          check left == ""
        let daemon = startRqmDaemon("rqunit")
        defer: daemon.stop()
        var env = privateEnv(daemon.socket)
        env["RUNQUOTA_CGROUP_ROOT"] = root
        let
          tail = $getpid() & "-" & $int(epochTime() * 1000.0)
          unit = "rq-test-stopped-unit-" & tail
          marker = getTempDir() / ("rq-unit-pids-" & tail)
          script = marker & ".sh"
          bash = tool("bash")
          sleepExe = tool("sleep")
          bystander = startProcess(sleepExe, args = ["120"])
        defer:
          bystander.kill()
          discard bystander.waitForExit()
          bystander.close()
          removeFile(marker)
          removeFile(script)
        var args = @["--user", "--quiet", "--collect", "--unit=" & unit]
        for name, value in env:
          if name.startsWith("RUNQUOTA_") or name in ["PATH", "HOME",
              "TMPDIR", "XDG_RUNTIME_DIR"]:
            args.add("--setenv=" & name & "=" & value)
        # Both ignore SIGTERM, and both end by themselves within a minute, so
        # a failure here leaves nothing behind. A file, because systemd
        # replaces `$` words in a unit's command line.
        writeFile(script, "trap '' TERM\n" & sleepExe & " 25 &\n" &
          "echo $$ $! > " & quoteShell(marker) & ".new\nmv " &
          quoteShell(marker) & ".new " & quoteShell(marker) & "\nwait\n")
        args.add(@["--", cliPath(), "run", "--stats-key", "rq-test-stopped",
          "--mem", "64M", "--stop-grace", "1", "--", bash, script])
        let started = startProcess(tool("systemd-run"), args = args,
          options = {poStdErrToStdOut, poParentStreams})
        check started.waitForExit(20_000) == 0
        started.close()
        check within(20_000, proc (): bool = pidsIn(marker).len == 2)
        let job = pidsIn(marker)
        require job.len == 2
        for pid in job:
          let cgroup = readFile("/proc/" & $pid & "/cgroup").strip()
          checkpoint cgroup
          check lives(pid)
          # The case under test: the job is NOT in the unit. RunQuota's own
          # directory carries the unit's name too, behind `group-`.
          check "/" & unit notin cgroup
        # `systemctl stop` returns when the client has ended, and a client
        # that ends nothing waits for the job. So the time counts from here,
        # and it is far shorter than the job's own.
        let asked = epochTime()
        let (output, code) = execCmdEx("systemctl --user stop " & unit &
          ".service")
        checkpoint output
        check code == 0
        for pid in job:
          check within(5_000, proc (): bool = not lives(pid))
        check epochTime() - asked < 12.0
        check bystander.running
else:
  import ../support/reasoned_skip

  suite "a unit that runs runquota":
    test "Linux only: elsewhere no systemd unit starts a run":
      skipBecause("Linux only: a systemd unit and a cgroup v2 leaf are what " &
        "this case measures, and " & HostOsName & " has neither")
