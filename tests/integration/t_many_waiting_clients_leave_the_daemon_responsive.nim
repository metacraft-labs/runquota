## A long queue does not make the daemon slow for everyone.
##
## THE DEFECT. Each client that waits for a lease asks the daemon 20 times a
## second, and every ask ran an admission pass over the whole queue under the
## daemon's one lock. With 160 clients waiting, the daemon used one whole
## core and `runquota daemon status` took two seconds; on a loaded host 5 to
## 15. Callers that give up after ten seconds then ran without a lease.
##
## THE RULE. Waiting clients share passes (`pollPassDue`), so with 160 of
## them the daemon answers `daemon status` quickly and uses well under half a
## core. And the queue still moves: once the running lease ends, a waiting
## client is granted at once.
##
## Mutation: a pass at every poll breaks both bounds.
##
## NO MOCKS. A real private `runquotad` with one CPU, one `runquota run`
## that holds it and 160 that wait. ISOLATION: `private_daemon_fixture`'s
## fresh 0700 directory and private endpoint policy; only processes this file
## started are signalled. Linux and macOS: the daemon's CPU time is read from
## `/proc/<pid>/stat`
## (https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html) on Linux and
## from `proc_pid_rusage` (`<libproc.h>`) on macOS.

when defined(linux) or defined(macosx):
  import std/[algorithm, monotimes, os, osproc, posix, strutils, times,
    unittest]

  import daemon_binary
  import private_daemon_fixture

  const
    Waiting = 160
    Probes = 15
    StatusMedianMillis = 200.0
    HalfACore = 0.5

  when defined(linux):
    proc cpuSeconds(pid: int): float =
      ## User and system time of `pid`. The fields are counted after the
      ## command name, which may itself hold spaces and parentheses.
      let stat = readFile("/proc" / $pid / "stat")
      let fields = stat[stat.rfind(')') + 2 .. ^1].splitWhitespace()
      (parseFloat(fields[11]) + parseFloat(fields[12])) /
        float(sysconf(SC_CLK_TCK))
  else:
    type
      RusageInfoV0 {.importc: "struct rusage_info_v0",
                     header: "<sys/resource.h>", bycopy.} = object
        ri_user_time {.importc.}: uint64
        ri_system_time {.importc.}: uint64

      MachTimebase {.importc: "mach_timebase_info_data_t",
                     header: "<mach/mach_time.h>", bycopy.} = object
        numer {.importc.}: uint32
        denom {.importc.}: uint32

    const RusageInfoV0Flavor = 0.cint # RUSAGE_INFO_V0

    proc procPidRusage(pid, flavor: cint; buffer: pointer): cint {.
      importc: "proc_pid_rusage", header: "<libproc.h>".}

    proc machTimebaseInfo(info: ptr MachTimebase): cint {.
      importc: "mach_timebase_info", header: "<mach/mach_time.h>".}

    proc cpuSeconds(pid: int): float =
      ## User and system time of `pid`, its own and not its children's, as
      ## on Linux. The kernel counts them in Mach absolute-time ticks, which
      ## the timebase turns into nanoseconds.
      var usage: RusageInfoV0
      doAssert procPidRusage(cint(pid), RusageInfoV0Flavor, addr usage) == 0,
        "proc_pid_rusage of " & $pid & " failed"
      var timebase: MachTimebase
      doAssert machTimebaseInfo(addr timebase) == 0 and timebase.denom != 0
      float(usage.ri_user_time + usage.ri_system_time) *
        float(timebase.numer) / float(timebase.denom) / 1e9

  when defined(macosx):
    # A process may hold 256 descriptors by default on macOS (1024 on Linux),
    # and 161 clients' pipes and the daemon's connections to them pass that.
    # The soft limit is raised to the hard one, at most 4096, before the
    # daemon and the clients start, so that they have it too.
    block:
      var limit: RLimit
      doAssert getrlimit(RLIMIT_NOFILE, limit) == 0
      let wanted = min(limit.rlim_max, 4096)
      if limit.rlim_cur < wanted:
        limit.rlim_cur = wanted
        doAssert setrlimit(RLIMIT_NOFILE, limit) == 0,
          "cannot raise the descriptor limit to " & $wanted

  proc millisSince(began: MonoTime): float =
    float((getMonoTime() - began).inMicroseconds) / 1000.0

  proc queuedNow(env: auto): int =
    cli(env, ["leases", "--json"]).output.count("\"state\":\"queued\"")

  let root = scratchDir("rqmanywait")
  let socket = root / "d.sock"
  let env = privateEnv(socket)
  let daemon = launchOwned(root, socket, env,
    daemonArgs(root, socket, ["--cpu-milli", "1000",
      "--memory-bytes", $(64'u64 * 1024 * 1024 * 1024)]))
  var clients: seq[Process]

  proc client(command: openArray[string]): Process =
    result = startProcess(cliPath(), args = @["run", "--width", "1",
      "--mem", "1MiB", "--stats-key", "many-waiting", "--"] & @command,
      env = env, options = {poStdErrToStdOut})
    clients.add(result)

  suite "many waiting clients":
    test "status is quick, the daemon is nearly idle, and the queue moves":
      let release = root / "release"
      let holder = client(["/bin/sh", "-c",
        "while [ ! -e '" & release & "' ]; do sleep 0.05; done"])
      var running = false
      for _ in 0 ..< 200:
        if "\"state\":\"running\"" in cli(env, ["leases", "--json"]).output:
          running = true
          break
        sleep(25)
      check running
      for _ in 1 .. Waiting:
        discard client(["/bin/sh", "-c", "echo x >> '" & root / "ran" & "'"])
      var queued = 0
      for _ in 0 ..< 300:
        queued = queuedNow(env)
        if queued == Waiting: break
        sleep(100)
      check queued == Waiting

      let cpuBefore = cpuSeconds(daemon.processID)
      let began = getMonoTime()
      var latencies: seq[float]
      for _ in 1 .. Probes:
        let asked = getMonoTime()
        check cli(env, ["daemon", "status"]).code == 0
        latencies.add(asked.millisSince())
        sleep(100)
      let used = (cpuSeconds(daemon.processID) - cpuBefore) /
        (began.millisSince() / 1000.0)
      latencies.sort()
      echo "daemon status with ", Waiting, " waiting: median ",
        formatFloat(latencies[Probes div 2], ffDecimal, 1), " ms, most ",
        formatFloat(latencies[^1], ffDecimal, 1), " ms; the daemon used ",
        formatFloat(used, ffDecimal, 2), " cores"
      check latencies[Probes div 2] < StatusMedianMillis
      check used < HalfACore
      # All of them still waited while it was measured.
      check queuedNow(env) == Waiting

      # The one lease ends: the first waiting client runs at once.
      writeFile(release, "")
      check holder.waitForExit(10_000) == 0
      let freed = getMonoTime()
      while not fileExists(root / "ran") and freed.millisSince() < 10_000:
        sleep(5)
      echo "the first waiting client ran ",
        formatFloat(freed.millisSince(), ffDecimal, 1), " ms after"
      check freed.millisSince() < 2_000

  for process in clients:
    if process.running: process.terminate()
  for process in clients:
    discard process.waitForExit(5_000)
    process.close()
  daemon.stopOwned()
  removeDir(root)
else:
  import ../support/reasoned_skip
  platformUnavailable("t_many_waiting_clients_leave_the_daemon_responsive",
    "Linux and macOS", "the daemon's CPU time is read from /proc on Linux " &
    "and from proc_pid_rusage on macOS")
