## What one poll of a waiting client costs the daemon, by queue length.
## A real private runquotad and real client connections; no mocks. The cost is
## the daemon's own CPU time (its /proc stat), so host load enters only through
## the admission passes that fall due meanwhile, one per interval at most. The
## least of five rounds is judged: one undisturbed round shows the cost.
##
## THE DEFECT it guards against: every poll of a waiting client ran a whole
## admission pass, which walks the lease table for each waiting request. The
## cost of one poll grew with the queue, and the daemon stopped answering in
## time. Mutation: every poll due for a pass.

import ../support/reasoned_skip

when defined(linux):
  import std/[monotimes, os, osproc, posix, strutils, times, unittest]
  import runquota_client, runquota_core, runquota_ipc
  import ../support/private_daemon_fixture

  proc cpuSeconds(pid: int): float =
    let text = readFile("/proc/" & $pid & "/stat")
    let fields = text[text.rfind(')') + 2 .. ^1].splitWhitespace()
    (parseFloat(fields[11]) + parseFloat(fields[12])) /
      float(sysconf(SC_CLK_TCK))

  type Client = ref object
    client: RunQuotaClient
    session: RunQuotaSession

  proc join(endpoint: Endpoint): Client =
    new result
    result.client = connect(endpoint)
    result.session = result.client.registerSession("waiter", "1")

  test "with 400 clients waiting, a poll costs the daemon well under a ms":
    # 401 connections, held here and in the daemon.
    var files: RLimit
    doAssert getrlimit(RLIMIT_NOFILE, files) == 0
    if files.rlim_cur < 1024:
      skipBecause("needs 1024 open files, the limit is " & $files.rlim_cur)
    else:
      let root = scratchDir("rqw")
      let socket = root / "d.sock"
      let env = privateEnv(socket)
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
      putEnv("RUNQUOTA_SOCKET", socket)
      writeFile(root / "host.toml", "")
      let daemon = launchOwned(root, socket, env,
        daemonArgs(root, socket, ["--cpu-milli", "1000",
          "--memory-bytes", "8589934592"]))
      defer:
        stopOwned(daemon)
        removeDir(root)
      let endpoint = unixEndpoint(socket)
      var clients: seq[Client]
      let request = resourceRequest("w", milliCpu(1000), bytes(1048576))
      clients.add(join(endpoint))
      let first = clients[0].session.offerCandidates([toCandidate(1, request)])
      doAssert first.len == 1 and first[0].lease.active and not first[0].queued
      var cost: seq[float]
      for waiting in [50, 100, 200, 400]:
        while clients.len <= waiting:
          clients.add(join(endpoint))
          let offered = clients[^1].session.offerCandidates(
            [toCandidate(1, request)])
          doAssert offered.len == 1 and offered[0].queued
        const polls = 500 # a clock tick of 10 ms is then 0.02 ms per poll
        var least, wall = Inf
        for round in 1 .. 5:
          let before = cpuSeconds(daemon.processID)
          let started = getMonoTime()
          for i in 1 .. polls:
            doAssert clients[1 + i mod waiting].session.pollNextGrant().len == 0
          wall = min(wall, float(inMicroseconds(getMonoTime() - started)) /
            1000.0 / float(polls))
          least = min(least,
            (cpuSeconds(daemon.processID) - before) * 1000.0 / float(polls))
        cost.add(least)
        echo "waiting=", waiting,
          " cpu_ms_per_poll=", cost[^1].formatFloat(ffDecimal, 3),
          " wall_ms_per_poll=", wall.formatFloat(ffDecimal, 3),
          " one_round_of_all_s=",
          (wall * float(waiting) / 1000).formatFloat(ffDecimal, 2)
      # Measured, without a pass and with one: 0.1 and 4.8 ms in a debug build,
      # under 0.03 and 0.76 ms in a release build.
      const limit = when defined(release): 0.2 else: 0.5
      check cost[3] <= limit
else:
  platformUnavailable("t_waiting_clients_cost", "Linux",
    "the daemon's CPU time is read from /proc")
