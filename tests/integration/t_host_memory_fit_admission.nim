## The memory-heavy grant rule through a real `runquotad` and the real
## `runquota` client:
##
## * a memory-heavy request that does not fit the host's available memory
##   plus the floor waits, with the reason "waiting on host memory" and the
##   figures, and is granted at the first admission pass after it fits;
## * the floor, and the warning and critical levels, from the host file,
##   written by `runquota config set` and put in force by its reload;
## * on a ZFS host the ARC's shrinkable part counts as available;
## * a request below the memory-heavy threshold reads nothing;
## * status names the source (`linux-proc-meminfo`) and the last sample, and
##   the daemon reports a pressure signal on Linux.
##
## A PRIVATE DAEMON, ENDPOINT AND HOST FILE, ALWAYS (see
## `t_runquota_config_reload.nim`): nothing here touches the host's daemon or
## its `runquotad.toml`.
##
## THE ONE STAND-IN: on Linux the daemon reads its memory figures from a
## scratch directory laid out as `/proc` (`RUNQUOTA_PROC_ROOT`, which a
## daemon honours only with `RUNQUOTA_ENDPOINT_SCOPE=private`, so these
## daemons run in the private endpoint scope) instead of this host's
## `/proc`. Justified because the cases need the host's available memory to
## be an exact figure, and to change on cue between two admission passes,
## and the real `/proc/meminfo` of a shared machine is neither; nor are the
## ARC figures of a ZFS host. The files are in the kernel's format and the daemon,
## the client, the CLI and the sampler are the shipped ones: only the root
## the sampler reads is replaced. Nothing else the daemon does reads that
## root with these flags (ambient sampling is off).
##
## A SECOND, SMALLER STAND-IN: the daemon's CPU pressure input is pinned to a
## zero-pressure file through its supported `--cpu-pressure-file` override,
## so the result does not depend on the shared host's load.
##
## On macOS the daemon samples the real host (`host_statistics64`), whose
## figures no test controls, so only what holds on any host is asserted
## there: the source, the sample, and one sample per heavy decision.
##
## Each check names the change that makes it fail.

import private_broker_owner
import std/[json, os, osproc, streams, strtabs, strutils, tables, unittest]

from runquota_ipc import endpointDirectoryPermissions, endpointForPath
import runquota_client
import runquota_core
import daemon_binary
import daemon_endpoint
import pinned_cpu_pressure
from runquota_core/child_process import runCapturedProcess
import scratch_root

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  MiB = 1024'u64 * 1024'u64
  KiB = 1024'u64

proc scratchRoot(name: string): string =
  result = getTempDir() / ("rq-memfit-" & $getCurrentProcessId() & "-" & name)
  removeDir(result)
  createDir(result)

proc rendezvousDir(root: string;
                   fixturePolicy: var PrivateBrokerCallerPolicyBinding): string =
  result = root / "ep"
  createDir(result)
  fixturePolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(result))
  setFilePermissions(result, endpointDirectoryPermissions())

proc hostStateDir(root: string): string =
  result = root / "state"
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc writeMeminfo(procRoot: string; total, available: uint64) =
  ## proc_meminfo(5): figures in kibibytes, written `kB`. Replaced by a
  ## rename, so the daemon never reads half a file.
  let tmp = procRoot / "meminfo.tmp"
  writeFile(tmp, "MemTotal:       " & $(total div KiB) & " kB\n" &
    "MemFree:        " & $(available div (2'u64 * KiB)) & " kB\n" &
    "MemAvailable:   " & $(available div KiB) & " kB\n" &
    "Buffers:          10240 kB\n" &
    "Cached:          204800 kB\n")
  moveFile(tmp, procRoot / "meminfo")

proc writeArcstats(procRoot: string; size, cMin, evictable: uint64) =
  ## The OpenZFS kstat table, `name type data`, as
  ## `/proc/spl/kstat/zfs/arcstats` prints it; `evictable` is split evenly
  ## over the four evictable buffer figures.
  let dir = procRoot / "spl" / "kstat" / "zfs"
  createDir(dir)
  let quarter = evictable div 4
  writeFile(dir / "arcstats",
    "13 1 0x01 147 39984 7523681234 912837461234\n" &
    "name                            type data\n" &
    "hits                            4    81234567\n" &
    "misses                          4    123456\n" &
    "c                               4    " & $size & "\n" &
    "c_min                           4    " & $cMin & "\n" &
    "c_max                           4    " & $(4'u64 * size) & "\n" &
    "size                            4    " & $size & "\n" &
    "mru_evictable_data              4    " & $quarter & "\n" &
    "mru_evictable_metadata          4    " & $quarter & "\n" &
    "mfu_evictable_data              4    " & $quarter & "\n" &
    "mfu_evictable_metadata          4    " & $(evictable - 3 * quarter) & "\n")

type DaemonHandle = object
  process: Process

proc startDaemon(socketPath, hostConfig, stateDir, procRoot: string;
                 metricsFile = ""; budgetFlags = true;
                 cgroupFs = ""): DaemonHandle =
  ## The default memory-pressure source, `host`, which is what the rule
  ## applies to. Budgets far above any request here, so the ledger never
  ## holds one: every hold below is the memory rule's.
  var args = @["--socket", socketPath, "--host-config", hostConfig,
    "--host-identity-file", stateDir / "host-id",
    "--ambient-sample-interval-millis", "0", "--no-write-stats"] &
    pinnedCpuPressureArgs(stateDir)
  if budgetFlags:
    args.add(["--memory-bytes", $(256'u64 * GiB), "--cpu-milli", "64000"])
  if metricsFile.len > 0:
    args.add(["--metrics-textfile", metricsFile,
      "--metrics-interval-millis", "100"])
  let env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    env[key] = value
  if procRoot.len > 0:
    env["RUNQUOTA_PROC_ROOT"] = procRoot
  if cgroupFs.len > 0:
    env["RUNQUOTA_CGROUP_FS_ROOT"] = cgroupFs
  let process = startProcess(daemonPath(), args = args, env = env,
    options = {poStdErrToStdOut})
  var started = false
  try:
    for _ in 0 ..< 400:
      if endpointIsBound(socketPath): break
      sleep(25)
    doAssert endpointIsBound(socketPath), "runquotad did not bind " & socketPath
    discard readRequiredStartupLines(process, 3, "t_host_memory_fit_admission")
    started = true
  finally:
    if not started:
      process.kill()
      discard process.waitForExit(5000)
      process.close()
  DaemonHandle(process: process)

proc stop(handle: var DaemonHandle) =
  if handle.process.running:
    handle.process.terminate()
    discard handle.process.waitForExit(5000)
  if handle.process.running:
    handle.process.kill()
    discard handle.process.waitForExit(5000)
  handle.process.close()

type CliResult = object
  output: string
  code: int

proc runCli(args: varargs[string]): CliResult =
  var argv: seq[string] = @[]
  for arg in args:
    argv.add(arg)
  let captured = runCapturedProcess(cliPath(), argv, options = {})
  doAssert captured.failure.len == 0, captured.failure
  result = CliResult(output: captured.output & captured.error,
    code: captured.exitCode)
  checkpoint "runquota " & argv.join(" ") & " -> " & $result.code & "\n" &
    result.output

proc offer(session: var RunQuotaSession; id: uint64;
           memory: uint64): OfferedLease =
  let decisions = session.offerCandidates([toCandidate(id,
    resourceRequest("job-" & $id, milliCpu(1000), bytes(memory)))])
  doAssert decisions.len == 1
  decisions[0]

const LongestRestBetweenPolledPassesMillis = 500
  ## A poll runs an admission pass only when one is due: at most this long
  ## after the last pass (`PollPassRestMaxMicros` of the daemon).

proc pollFor(session: var RunQuotaSession; id: uint64): OfferedLease =
  ## The decision for candidate `id` from one `GrantNext` that runs an
  ## admission pass. These tests change the host's figures without the daemon
  ## being told, so only a pass started by a poll sees them, and several
  ## count the samples of ONE pass. Hence the wait, not a loop of polls. A
  ## candidate with no news this pass is still queued.
  sleep(LongestRestBetweenPolledPassesMillis + 10)
  for decision in session.pollNextGrant():
    if decision.clientCandidateId == id:
      return decision
  OfferedLease(clientCandidateId: id, queued: true)

proc collectDecisions(session: var RunQuotaSession;
                      decided: var Table[uint64, OfferedLease]) =
  ## One poll in a loop that gathers several grants. The pause lets the next
  ## pass become due: a loop without one can be over before that.
  sleep(25)
  for decision in session.pollNextGrant():
    decided[decision.clientCandidateId] = decision

proc pressure(client: var RunQuotaClient): JsonNode =
  parseJson(client.inspectionJson("pressure"))["pressure"]

when defined(linux):
  suite "memory-heavy grants on Linux: the request must fit what is free":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    var policy: PrivateBrokerCallerPolicyBinding
    let root = scratchRoot("linux")
    # The private endpoint scope: the positive signal that lets a daemon take
    # RUNQUOTA_PROC_ROOT. The CLI and the client inherit it.
    let hadScope = existsEnv("RUNQUOTA_ENDPOINT_SCOPE")
    let previousScope = getEnv("RUNQUOTA_ENDPOINT_SCOPE")
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    let socket = rendezvousDir(root, policy) / "d.sock"
    let state = hostStateDir(root)
    let procRoot = root / "proc"
    createDir(procRoot)
    # The cgroup v2 filesystem the daemon reads a placement leaf's
    # `memory.current` from (`RUNQUOTA_CGROUP_FS_ROOT`, honoured only in the
    # private scope, as RUNQUOTA_PROC_ROOT is).
    let cgroupFs = root / "cgroupfs"
    createDir(cgroupFs)
    let file = root / "runquotad.toml"
    writeFile(file, "schema = \"runquota.host-config.v1\"\n")
    putEnv("RUNQUOTA_SOCKET", socket)
    # 64 GiB of memory, 20 GiB of it available: 69% in use, below the
    # default warning share of 70%.
    writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)
    let metrics = root / "runquota.prom"
    var daemon = startDaemon(socket, file, state, procRoot, metrics,
      cgroupFs = cgroupFs)
    var client = connect(endpointForPath(socket))
    var session = client.registerSession("memfit", "1")

    # THIS PROCESS STANDS FOR A LEASE WHOSE TREE HAS GROWN (`grown`): 1 TiB
    # resident under the scratch /proc, more than any reservation here, so
    # such a lease has no untouched part. The set-aside cases model a
    # lease's use by lowering the sample, and its reservation must not also
    # count as not yet used.
    block:
      let own = procRoot / $getCurrentProcessId()
      createDir(own / "task" / $getCurrentProcessId())
      writeFile(own / "status", "Name:\ttest\nPPid:\t1\nVmRSS:\t" &
        $(1024'u64 * 1024'u64 * 1024'u64) & " kB\n")
      writeFile(own / "task" / $getCurrentProcessId() / "children", "")

    proc grown(lease: var RunQuotaLease) =
      ## The lease's tree has grown to its whole reservation: it reports
      ## this test process (alive throughout) as its child.
      lease.markStarting()
      lease.markRunning(uint64(getCurrentProcessId()))

    proc metricsShow(line: string): bool =
      ## Whether the textfile, rewritten every 100 ms, shows `line` within
      ## a few seconds.
      for _ in 0 ..< 60:
        let text = try: readFile(metrics) except IOError, OSError: ""
        if (line & "\n") in text:
          return true
        sleep(100)
      false

    test "Linux reports a memory pressure signal, from /proc/meminfo":
      # Fails when the Linux host source is still the macOS stub
      # (`memory_pressure_available: false`, source
      # `macos-memory_pressure`), the issue this rule closes.
      check client.capabilities.memoryPressureAvailable
      let status = runCli("status")
      check "memory_pressure_available: true" in status.output
      check "\"source\":\"linux-proc-meminfo\"" in status.output
      check "macos-memory_pressure" notin status.output
      let before = client.pressure()
      check before["source"].getStr == "linux-proc-meminfo"
      check before["level"].getStr == "notSampled"
      check before["last_sample"].kind == JNull
      check before["floor_bytes"].getBiggestInt == int64(2'u64 * GiB)
      check before["warning_pct"].getFloat == 90.0
      check before["critical_pct"].getFloat == 95.0

    test "metrics carry no memory level before a sample":
      # Fails when the gauges are exported before any heavy decision.
      check metricsShow("runquota_host_cpu_budget_cpus 64.000")
      check "runquota_host_memory_pressure_level" notin readFile(metrics)

    test "a request below the memory-heavy threshold reads nothing":
      # Fails when every request samples the host, or the threshold is not
      # applied before the sample.
      let samplesBefore = client.pressure()["samples"].getInt
      var held: seq[RunQuotaLease] = @[]
      for id in 1'u64 .. 5'u64:
        let decision = session.offer(id, 511'u64 * MiB)
        check decision.lease.active and not decision.queued
        held.add(decision.lease)
      check client.pressure()["samples"].getInt == samplesBefore
      check client.pressure()["level"].getStr == "notSampled"
      for lease in held.mitems:
        lease.release()

    test "a heavy request waiting for the budget reads nothing":
      # The grant decision is what costs a sample: a request the ledger
      # cannot grant yet is not one, however many passes it waits through.
      # Fails when the rule samples before the ledger check (every pass of
      # a queue of heavy requests would read the host).
      # A light lease holding the whole CPU budget makes the ledger hold the
      # heavy request; host memory (20 GiB free) would admit it.
      var cpuHog = session.offerCandidates([toCandidate(5,
        resourceRequest("cpu-hog", milliCpu(64000), bytes(256'u64 * MiB)))])[0]
      check cpuHog.lease.active and not cpuHog.queued
      let samplesBefore = client.pressure()["samples"].getInt
      let waiting = session.offer(6, 8'u64 * GiB)
      check waiting.queued
      check waiting.diagnostic.message == "waiting for resource budget"
      for _ in 0 ..< 5:
        check session.pollFor(6).queued
      check client.pressure()["samples"].getInt == samplesBefore
      # Once the budget frees, the grant decision samples once.
      cpuHog.lease.release()
      var granted = session.pollFor(6)
      check granted.lease.active and not granted.queued
      check client.pressure()["samples"].getInt == samplesBefore + 1
      granted.lease.release()

    test "a heavy request that does not fit waits, and is granted when it fits":
      # 20 GiB available, floor 2 GiB: an 18 GiB request fits exactly, an
      # 18 GiB + 1 MiB one does not.
      # Fails when the fit rule is absent (the request is granted on its
      # reservation alone), when the floor is not added, or when a held
      # request is not reconsidered at the next pass.
      let tooBig = session.offer(10, 18'u64 * GiB + MiB)
      check tooBig.queued
      check tooBig.diagnostic.message == "waiting on host memory"
      check "does not fit" in tooBig.diagnostic.detail
      check "available 20.00 GiB" in tooBig.diagnostic.detail
      check "request 18.00 GiB, floor 2.00 GiB" in tooBig.diagnostic.detail
      check "source linux-proc-meminfo" in tooBig.diagnostic.detail
      let afterHold = client.pressure()
      check afterHold["level"].getStr == "pressureLow"
      check afterHold["last_sample"]["available_bytes"].getBiggestInt ==
        int64(20'u64 * GiB)
      check afterHold["last_sample"]["total_bytes"].getBiggestInt ==
        int64(64'u64 * GiB)
      # Still held at the next pass: nothing changed.
      check session.pollFor(10).queued
      # Memory frees up outside RunQuota: the next pass grants it.
      writeMeminfo(procRoot, 64'u64 * GiB, 21'u64 * GiB)
      var granted = session.pollFor(10)
      check granted.lease.active and not granted.queued
      granted.lease.release()

    test "one pass judges two heavy requests against one sample":
      # 30 GiB available (53% in use), floor 2 GiB: either 16 GiB request
      # fits alone, both together do not.
      # Fails when each grant in a pass is judged against the full sample
      # (both granted), or the pass reads the host once per request.
      writeMeminfo(procRoot, 64'u64 * GiB, 30'u64 * GiB)
      let samplesBefore = client.pressure()["samples"].getInt
      let decisions = session.offerCandidates([
        toCandidate(20, resourceRequest("a", milliCpu(1000), bytes(16'u64 *
            GiB))),
        toCandidate(21, resourceRequest("b", milliCpu(1000), bytes(16'u64 * GiB)))])
      check decisions.len == 2
      var grantedCount = 0
      var queuedDetail = ""
      var leases: seq[RunQuotaLease] = @[]
      for decision in decisions:
        if decision.lease.active and not decision.queued:
          inc grantedCount
          leases.add(decision.lease)
        elif decision.queued:
          queuedDetail = decision.diagnostic.detail
      check grantedCount == 1
      check "granted earlier in this admission pass" in queuedDetail
      check client.pressure()["samples"].getInt == samplesBefore + 1
      for lease in leases.mitems:
        lease.release()
      var second = session.pollFor(21)
      if second.queued:
        second = session.pollFor(21)
      check second.lease.active and not second.queued
      second.lease.release()

    test "the floor comes from the host file, by config set and reload":
      # 10 GiB available, 54 of 64 GiB in use (84%): set the warning share
      # out of the way first, then a 9 GiB request fits only once the floor
      # is 1 GiB or less.
      # Fails when `[memory] floor_bytes` is not read, or a reload does not
      # recompute it.
      writeMeminfo(procRoot, 64'u64 * GiB, 10'u64 * GiB)
      check runCli("config", "set", "memory.critical", "99",
        "--file", file).code == 0
      check runCli("config", "set", "memory.warning", "95",
        "--file", file).code == 0
      let held = session.offer(30, 9'u64 * GiB)
      check held.queued
      check "floor 2.00 GiB" in held.diagnostic.detail
      let set = runCli("config", "set", "memory.floor_bytes", "1GiB",
        "--file", file)
      check set.code == 0
      check "runquotad reloaded its host configuration" in set.output
      check "floor_bytes = 1073741824   # 1 GiB" in readFile(file)
      check client.pressure()["floor_bytes"].getBiggestInt == int64(GiB)
      var granted = session.pollFor(30)
      check granted.lease.active and not granted.queued
      granted.lease.release()
      let show = runCli("config", "show", "--file", file)
      check "memory.floor_bytes = 1073741824 (1 GiB)" in show.output
      check "memory.warning = 95.0" in show.output
      check "memory.critical = 99.0" in show.output

    test "the warning and critical levels stop a heavy request that fits":
      # Floor 0, so only the level can hold the request.
      # Fails when rule 2 is not applied, applied only at critical, or the
      # levels are not read from the host file.
      check runCli("config", "set", "memory.floor_bytes", "0",
        "--file", file).code == 0
      check runCli("config", "set", "memory.warning", "70",
        "--file", file).code == 0
      check runCli("config", "set", "memory.critical", "85",
        "--file", file).code == 0
      # 18 of 64 GiB available: 71.9% in use, warning.
      writeMeminfo(procRoot, 64'u64 * GiB, 18'u64 * GiB)
      let warned = session.offer(40, 1'u64 * GiB)
      check warned.queued
      check warned.diagnostic.message == "waiting on host memory"
      check "level warning" in warned.diagnostic.detail
      check "does not fit" notin warned.diagnostic.detail
      check client.pressure()["level"].getStr == "pressureWarning"
      # The sample's time is exported, so a dashboard can tell an old
      # sample from a current one.
      check metricsShow("# TYPE runquota_host_memory_sample_timestamp_seconds gauge")
      # 8 of 64 GiB available: 87.5% in use, critical.
      writeMeminfo(procRoot, 64'u64 * GiB, 8'u64 * GiB)
      let stillHeld = session.pollFor(40)
      check stillHeld.queued
      let critical = client.pressure()
      check critical["level"].getStr == "pressureCritical"
      check critical["last_sample"]["used_pct"].getFloat == 87.5
      # Metrics tell the levels apart too.
      check metricsShow("runquota_host_memory_pressure_level 2")
      check metricsShow("runquota_host_memory_available_bytes " &
        $(8'u64 * GiB))
      # Raising the warning share above the use releases it.
      check runCli("config", "set", "memory.critical", "90",
        "--file", file).code == 0
      check runCli("config", "set", "memory.warning", "88",
        "--file", file).code == 0
      var granted = session.pollFor(40)
      check granted.lease.active and not granted.queued
      granted.lease.release()

    test "on a ZFS host the ARC's evictable part above c_min counts as available":
      # MemAvailable 3 GiB of 64 (but the levels set to 99 to isolate the
      # fit rule), floor 2 GiB: a 4 GiB request does not fit MemAvailable,
      # and fits once arcstats shows 6 GiB of ARC over a 2 GiB c_min.
      # Fails when arcstats is not read, or c_min is not subtracted.
      check runCli("config", "set", "memory.critical", "99",
        "--file", file).code == 0
      check runCli("config", "set", "memory.warning", "99",
        "--file", file).code == 0
      check runCli("config", "unset", "memory.floor_bytes",
        "--file", file).code == 0
      writeMeminfo(procRoot, 64'u64 * GiB, 3'u64 * GiB)
      let held = session.offer(50, 4'u64 * GiB)
      check held.queued
      check "available 3.00 GiB" in held.diagnostic.detail
      # An ARC at its minimum gives nothing back.
      writeArcstats(procRoot, 2'u64 * GiB, 2'u64 * GiB, 2'u64 * GiB)
      check session.pollFor(50).queued
      # 6 GiB above c_min, but only 512 MiB of it evictable: still held.
      writeArcstats(procRoot, 8'u64 * GiB, 2'u64 * GiB, 512'u64 * MiB)
      check session.pollFor(50).queued
      writeArcstats(procRoot, 8'u64 * GiB, 2'u64 * GiB, 7'u64 * GiB)
      var granted = session.pollFor(50)
      check granted.lease.active and not granted.queued
      let sample = client.pressure()["last_sample"]
      check sample["base_available_bytes"].getBiggestInt == int64(3'u64 * GiB)
      check sample["reclaimable_cache_bytes"].getBiggestInt ==
        int64(6'u64 * GiB)
      check sample["available_bytes"].getBiggestInt == int64(9'u64 * GiB)
      granted.lease.release()
      removeDir(procRoot / "spl")

    test "a request that can never fit host memory is refused when offered":
      # Request plus floor above the host's total memory: no amount of
      # freed memory admits it, so it is refused like a request larger than
      # the budget, not left to wait. Fails when it is queued.
      writeMeminfo(procRoot, 64'u64 * GiB, 60'u64 * GiB)
      let refused = session.offer(55, 63'u64 * GiB)
      check not refused.queued and not refused.lease.active
      check refused.diagnostic.message.startsWith(
        "lease request exceeds host memory")
      check "floor" in refused.diagnostic.message
      # One that fits total memory with its floor still waits normally.
      var fits = session.offer(56, 62'u64 * GiB)
      check fits.queued
      writeMeminfo(procRoot, 64'u64 * GiB, 64'u64 * GiB)
      var granted = session.pollFor(56)
      check granted.lease.active and not granted.queued
      granted.lease.release()
      # The total is the latest sample's (a VM's memory can be resized): once
      # a pass has read 128 GiB, the 63 GiB request fits with its floor.
      # Fails when the total is fixed at start.
      writeMeminfo(procRoot, 128'u64 * GiB, 100'u64 * GiB)
      var sampled = session.offer(57, 1'u64 * GiB)
      check sampled.lease.active and not sampled.queued
      sampled.lease.release()
      var nowFits = session.offer(58, 63'u64 * GiB)
      check nowFits.lease.active and not nowFits.queued
      nowFits.lease.release()
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)
      var shrunk = session.offer(59, 1'u64 * GiB)
      check shrunk.lease.active and not shrunk.queued
      shrunk.lease.release()

    test "a starved heavy request waiting on leases' memory keeps it from lighter requests":
      # A 6 GiB lease is granted and its tree grows: 5 GiB stays available.
      # An 8 GiB request then waits (it needs 10 GiB with the floor). Its
      # shortfall is memory RunQuota's own lease holds, so it is curable.
      #  * Not yet starved, it sets nothing aside: a light request (256 MiB,
      #    below the memory-heavy threshold) is granted. Fails when a held
      #    request sets memory aside before it is starved (the head-of-order
      #    rule this replaced).
      #  * Starved (max-wait 1s here), its request plus the floor is set
      #    aside, and light requests wait, with a reason naming the lease
      #    they wait behind. Fails when nothing is set aside.
      #  * When the lease ends and its memory comes back, it is granted, and
      #    then the light requests are.
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)
      check runCli("config", "set", "memory.warning", "99",
        "--file", file).code == 0
      check runCli("config", "set", "admission.max-wait", "1s",
        "--file", file).code == 0
      var holder = session.offer(69, 6'u64 * GiB)
      check holder.lease.active and not holder.queued
      holder.lease.grown()
      writeMeminfo(procRoot, 64'u64 * GiB, 5'u64 * GiB)
      let heavy = session.offer(70, 8'u64 * GiB)
      check heavy.queued
      check heavy.diagnostic.message == "waiting on host memory"
      var early = session.offer(71, 256'u64 * MiB)
      check early.lease.active and not early.queued
      early.lease.release()
      sleep(1200)
      var lights: seq[uint64] = @[]
      for i in 0 ..< 4:
        let id = 72'u64 + uint64(i)
        let light = session.offer(id, 256'u64 * MiB)
        check light.queued
        check light.diagnostic.message == "waiting on host memory"
        check "set aside for lease " in light.diagnostic.detail
        check "10.00 GiB" in light.diagnostic.detail
        lights.add(id)
      holder.lease.release()
      writeMeminfo(procRoot, 64'u64 * GiB, 11'u64 * GiB)
      # Each GrantNext delivers at most one grant: collect them all.
      var decided: Table[uint64, OfferedLease]
      for _ in 0 ..< 40:
        session.collectDecisions(decided)
        if decided.len == 1 + lights.len: break
      var leases: seq[RunQuotaLease] = @[]
      for id in @[70'u64] & lights:
        check decided.hasKey(id)
        if decided.hasKey(id):
          var decision = decided[id]
          check decision.lease.active and not decision.queued
          leases.add(decision.lease)
      for lease in leases.mitems:
        lease.release()
      check runCli("config", "unset", "admission.max-wait",
        "--file", file).code == 0
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)

    test "a starved heavy request held by memory used outside RunQuota sets nothing aside":
      # 9 GiB available and no lease holds memory: the 8 GiB request's
      # shortfall is outside RunQuota, which no light request's waiting can
      # free. It waits, and light requests keep being granted. Fails when
      # it sets memory aside (it would stall every light request on the
      # host behind memory RunQuota cannot give back).
      writeMeminfo(procRoot, 64'u64 * GiB, 9'u64 * GiB)
      check runCli("config", "set", "admission.max-wait", "1s",
        "--file", file).code == 0
      let heavy = session.offer(80, 8'u64 * GiB)
      check heavy.queued
      sleep(1200)
      # The light leases stay held: granted after the request starved, they
      # must not make its outside-memory shortfall look curable (10 <= 9 +
      # 1.5 GiB once six are held). Fails when every held lease counts.
      var held: seq[RunQuotaLease] = @[]
      for i in 0 ..< 6:
        var light = session.offer(81'u64 + uint64(i), 256'u64 * MiB)
        checkpoint "light " & $i & ": " & light.diagnostic.detail
        check light.lease.active and not light.queued
        held.add(light.lease)
      check session.pollFor(80).queued
      for lease in held.mitems:
        lease.release()
      writeMeminfo(procRoot, 64'u64 * GiB, 11'u64 * GiB)
      var granted = session.pollFor(80)
      for _ in 0 ..< 10:
        if not granted.queued: break
        granted = session.pollFor(80)
      check granted.lease.active and not granted.queued
      granted.lease.release()
      check runCli("config", "unset", "admission.max-wait",
        "--file", file).code == 0
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)

    test "two starved requests curable from one lease set aside only what it can cure":
      # A 6 GiB lease holds the memory, 5 GiB is available, and two 8 GiB
      # requests starve. Only the first (in admission order) is set aside:
      # 10 <= 5 + 6, but 20 > 11. Fails when each is judged alone (20 GiB set
      # aside, and the two block each other when the lease ends).
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)
      check runCli("config", "set", "admission.max-wait", "1s",
        "--file", file).code == 0
      var holder = session.offer(90, 6'u64 * GiB)
      check holder.lease.active and not holder.queued
      holder.lease.grown()
      writeMeminfo(procRoot, 64'u64 * GiB, 5'u64 * GiB)
      check session.offer(91, 8'u64 * GiB).queued
      check session.offer(92, 8'u64 * GiB).queued
      sleep(1200)
      let light = session.offer(93, 256'u64 * MiB)
      check light.queued
      checkpoint light.diagnostic.detail
      check "(8.00 GiB) and one floor of 2.00 GiB" in light.diagnostic.detail
      check light.diagnostic.detail.count("lease ") == 1
      holder.lease.release()
      writeMeminfo(procRoot, 64'u64 * GiB, 11'u64 * GiB)
      var decided: Table[uint64, OfferedLease]
      for _ in 0 ..< 40:
        session.collectDecisions(decided)
        if decided.hasKey(91) and decided.hasKey(93): break
      check decided.hasKey(91)
      check decided.hasKey(93)
      var leases: seq[RunQuotaLease] = @[]
      for id in [91'u64, 93'u64]:
        if decided.hasKey(id):
          var d = decided[id]
          check d.lease.active and not d.queued
          leases.add(d.lease)
      # The second is still waiting; withdrawn so the next case starts clean.
      writeMeminfo(procRoot, 64'u64 * GiB, 30'u64 * GiB)
      for _ in 0 ..< 40:
        session.collectDecisions(decided)
        if decided.hasKey(92): break
      if decided.hasKey(92):
        var d = decided[92]
        leases.add(d.lease)
      for lease in leases.mitems:
        lease.release()
      check runCli("config", "unset", "admission.max-wait",
        "--file", file).code == 0
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)

    test "an unreadable meminfo is an unavailable signal, not zero free":
      # Fails when a sample that could not be taken holds every heavy
      # request (or grants one under --memory-pressure-required, which this
      # daemon does not set).
      removeFile(procRoot / "meminfo")
      var granted = session.offer(60, 4'u64 * GiB)
      check granted.lease.active and not granted.queued
      let status = client.pressure()
      check status["level"].getStr == "pressureUnavailable"
      check not status["available"].getBool
      granted.lease.release()
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)

    # UNTOUCHED RESERVATIONS. A held lease's reservation less its tree's
    # current use is not free memory, though the sample still counts it.
    # Each lease runs a real `sleep` (the daemon watches a real pid), and
    # what the daemon reads about its tree is laid out under the scratch
    # /proc (`writeProcess`) and the scratch cgroup filesystem.

    proc startChild(): Process =
      startProcess("/bin/sh", args = ["-c", "exec sleep 600"],
        options = {poParentStreams})

    proc endChild(child: var Process) =
      child.kill()
      discard child.waitForExit(5000)
      child.close()

    proc writeProcess(pid: int; rss: uint64; children: seq[int] = @[];
                      cgroup = "/user.slice/user-1000.slice/session-1.scope") =
      ## `<procRoot>/<pid>/status` (proc_pid_status(5): `VmRSS` in kB),
      ## `task/<pid>/children` (proc(5): space-separated child pids) and
      ## `cgroup` (cgroup v2: `0::<path>`), as the kernel writes them.
      let dir = procRoot / $pid
      createDir(dir / "task" / $pid)
      writeFile(dir / "status", "Name:\tsleep\nPPid:\t1\nVmRSS:\t" &
        $(rss div KiB) & " kB\n")
      var line = ""
      for child in children: line.add($child & " ")
      writeFile(dir / "task" / $pid / "children", line)
      writeFile(dir / "cgroup", "0::" & cgroup & "\n")

    proc writeLeaf(path: string; current: uint64) =
      ## `memory.current` of a cgroup under the scratch cgroup filesystem.
      createDir(cgroupFs / path)
      writeFile(cgroupFs / path / "memory.current", $current & "\n")

    proc runningLease(id: uint64; memory: uint64;
                      child: Process): RunQuotaLease =
      ## A heavy lease granted and reported running with `child`'s pid.
      var decision = session.offer(id, memory)
      doAssert decision.lease.active and not decision.queued,
        decision.diagnostic.detail
      result = decision.lease
      result.markStarting()
      result.markRunning(uint64(child.processID))

    test "a held lease's unused reservation is not free memory":
      # 30 GiB available: a 12 GiB lease is granted. Its tree (the child and
      # a grandchild) has used 1 GiB, and the host now shows 20 GiB
      # available, which still counts the 11 GiB the lease has not touched.
      # A second 12 GiB request (plus the 2 GiB floor) does not fit in the
      # 9 GiB left. Fails when the rule judges against the sample alone
      # (the second request is granted into the first one's reservation).
      writeMeminfo(procRoot, 64'u64 * GiB, 30'u64 * GiB)
      var child = startChild()
      var lease = runningLease(270, 12'u64 * GiB, child)
      writeProcess(child.processID, 512'u64 * MiB, @[4100001])
      writeProcess(4100001, 512'u64 * MiB)
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)
      let held = session.offer(271, 12'u64 * GiB)
      checkpoint held.diagnostic.message & ": " & held.diagnostic.detail
      check held.queued
      check held.diagnostic.message == "waiting on host memory"
      check "reserved but not yet used by 1 lease" in held.diagnostic.detail
      check "11.00 GiB" in held.diagnostic.detail
      let status = client.pressure()
      check status["untouched_reserved_bytes"].getBiggestInt ==
        int64(11'u64 * GiB)
      check status["untouched_leases"].getInt == 1
      # NEGATIVE CONTROL: the tree has now used its whole reservation, so
      # nothing is deducted and the same sample admits the request.
      writeProcess(child.processID, 6'u64 * GiB, @[4100001])
      writeProcess(4100001, 6'u64 * GiB)
      var granted = session.pollFor(271)
      check granted.lease.active and not granted.queued
      granted.lease.release()
      lease.release()
      child.endChild()

    test "a lease that ends gives back its unused reservation":
      # Fails when an ended lease's untouched memory is still deducted.
      writeMeminfo(procRoot, 64'u64 * GiB, 30'u64 * GiB)
      var child = startChild()
      var lease = runningLease(272, 12'u64 * GiB, child)
      writeProcess(child.processID, 1'u64 * GiB)
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)
      check session.offer(273, 12'u64 * GiB).queued
      lease.release()
      child.endChild()
      var granted = session.pollFor(273)
      check granted.lease.active and not granted.queued
      check client.pressure()["untouched_leases"].getInt == 0
      granted.lease.release()

    test "memory used outside leases counts through the sample, once":
      # The lease's tree has used its whole 12 GiB. A process outside any
      # lease (an agent session, not in the tree) uses 6 GiB: that lowers
      # MemAvailable, which is the only place it is counted.
      # Fails when unleased memory is ignored (a drop to 13 GiB available
      # would still admit 12 GiB + floor), or when it is counted as part of
      # a lease's tree.
      writeMeminfo(procRoot, 64'u64 * GiB, 30'u64 * GiB)
      var child = startChild()
      var lease = runningLease(274, 12'u64 * GiB, child)
      writeProcess(child.processID, 12'u64 * GiB)
      writeProcess(4100002, 6'u64 * GiB)
      writeMeminfo(procRoot, 64'u64 * GiB, 13'u64 * GiB)
      let held = session.offer(275, 12'u64 * GiB)
      checkpoint held.diagnostic.message & ": " & held.diagnostic.detail
      check held.queued
      check "does not fit" in held.diagnostic.detail
      check "not yet used" notin held.diagnostic.detail
      check client.pressure()["untouched_reserved_bytes"].getBiggestInt == 0
      # Control: the same unleased process, more memory available.
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)
      var granted = session.pollFor(275)
      check granted.lease.active and not granted.queued
      granted.lease.release()
      lease.release()
      child.endChild()

    test "with placement on, current use is the placement leaf's memory.current":
      # A `cap-` leaf holds one tree. Its tree's VmRSS says 12 GiB, the leaf
      # says 1 GiB: the leaf decides, so 11 GiB is untouched.
      # Fails when the leaf is not read (the VmRSS figure would admit the
      # request).
      let leaf = "/user.slice/user-1000.slice/user@1000.service/" &
        "runquota.slice/group-memfit/cap-777-1"
      writeMeminfo(procRoot, 64'u64 * GiB, 30'u64 * GiB)
      var child = startChild()
      var lease = runningLease(276, 12'u64 * GiB, child)
      writeProcess(child.processID, 12'u64 * GiB, cgroup = leaf)
      writeLeaf(leaf, 1'u64 * GiB)
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)
      check session.offer(277, 12'u64 * GiB).queued
      # Control: the leaf has used it all.
      writeLeaf(leaf, 12'u64 * GiB)
      var granted = session.pollFor(277)
      check granted.lease.active and not granted.queued
      granted.lease.release()
      lease.release()
      child.endChild()

    test "leases in one shared leaf are judged together":
      # Two 8 GiB leases of one group share its `shared` leaf, which holds
      # 10 GiB: 6 GiB of their 16 is untouched. 24 GiB available less 6
      # leaves 18, so a 12 GiB request (+2 floor) fits; at 19 available it
      # does not. Fails when each lease is charged the whole leaf (no
      # deduction at all), or when the leaf is not shared between them.
      let leaf = "/user.slice/user-1000.slice/user@1000.service/" &
        "runquota.slice/group-memfit/shared"
      writeMeminfo(procRoot, 64'u64 * GiB, 40'u64 * GiB)
      var first = startChild()
      var second = startChild()
      var a = runningLease(278, 8'u64 * GiB, first)
      var b = runningLease(279, 8'u64 * GiB, second)
      writeProcess(first.processID, 5'u64 * GiB, cgroup = leaf)
      writeProcess(second.processID, 5'u64 * GiB, cgroup = leaf)
      writeLeaf(leaf, 10'u64 * GiB)
      writeMeminfo(procRoot, 64'u64 * GiB, 19'u64 * GiB)
      let held = session.offer(280, 12'u64 * GiB)
      checkpoint held.diagnostic.message & ": " & held.diagnostic.detail
      check held.queued
      check "6.00 GiB reserved but not yet used by 2 leases" in
        held.diagnostic.detail
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)
      var granted = session.pollFor(280)
      check granted.lease.active and not granted.queued
      granted.lease.release()
      a.release()
      b.release()
      first.endChild()
      second.endChild()

    test "a cgroup that is not a placement leaf is not read":
      # With placement off the child sits in its launcher's cgroup, which
      # also holds work outside the lease (here 30 GiB in memory.current).
      # The tree's VmRSS (1 GiB) decides. Fails when any cgroup is read.
      let scope = "/user.slice/user-1000.slice/user@1000.service/" &
        "app.slice/run-agent.scope"
      writeMeminfo(procRoot, 64'u64 * GiB, 30'u64 * GiB)
      var child = startChild()
      var lease = runningLease(281, 12'u64 * GiB, child)
      writeProcess(child.processID, 1'u64 * GiB, cgroup = scope)
      writeLeaf(scope, 30'u64 * GiB)
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)
      let held = session.offer(282, 12'u64 * GiB)
      checkpoint held.diagnostic.message & ": " & held.diagnostic.detail
      check held.queued
      check "11.00 GiB reserved but not yet used by 1 lease" in
        held.diagnostic.detail
      lease.release()
      child.endChild()
      var granted = session.pollFor(282)
      check granted.lease.active and not granted.queued
      granted.lease.release()
      writeMeminfo(procRoot, 64'u64 * GiB, 20'u64 * GiB)

    session.closeSession()
    client.close()
    daemon.stop()
    if hadScope: putEnv("RUNQUOTA_ENDPOINT_SCOPE", previousScope)
    else: delEnv("RUNQUOTA_ENDPOINT_SCOPE")
    restorePrivateBrokerPolicy(policy)
    restorePrivateBrokerOwner(privateOwner)
    removeScratchRoot(root)

when defined(linux):
  suite "a daemon outside the private scope ignores RUNQUOTA_PROC_ROOT":
    test "neither its memory budget nor its samples come from the variable":
      # A daemon on a shared endpoint scope (here a scratch socket in the
      # host scope, as the per-user shared daemon runs) must read the real
      # /proc for both: the built-in memory budget (75% of physical memory)
      # and the fit rule's sample. Fails when the variable is honoured
      # without RUNQUOTA_ENDPOINT_SCOPE=private, for either.
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let hadScope = existsEnv("RUNQUOTA_ENDPOINT_SCOPE")
      let previousScope = getEnv("RUNQUOTA_ENDPOINT_SCOPE")
      delEnv("RUNQUOTA_ENDPOINT_SCOPE")
      defer:
        if hadScope: putEnv("RUNQUOTA_ENDPOINT_SCOPE", previousScope)
      var policy: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(policy)
      let root = scratchRoot("shared-scope")
      defer: removeScratchRoot(root)
      let socket = rendezvousDir(root, policy) / "d.sock"
      let state = hostStateDir(root)
      let procRoot = root / "proc"
      createDir(procRoot)
      # A fake host of 4 TiB, almost all free: its figures must not appear.
      writeMeminfo(procRoot, 4096'u64 * GiB, 4000'u64 * GiB)
      let file = root / "runquotad.toml"
      writeFile(file, "schema = \"runquota.host-config.v1\"\n[memory]\n" &
        "floor_bytes = 0\nwarning = \"100\"\ncritical = \"100\"\n")
      putEnv("RUNQUOTA_SOCKET", socket)
      var real = 0'u64
      for line in readFile("/proc/meminfo").splitLines():
        if line.startsWith("MemTotal:"):
          real = parseBiggestUInt(line.splitWhitespace()[1]).uint64 * KiB
      var daemon = startDaemon(socket, file, state, procRoot,
        budgetFlags = false)
      defer: daemon.stop()
      var client = connect(endpointForPath(socket))
      defer: client.close()
      # The built-in budget is a share of the REAL physical memory.
      let topology = parseJson(client.inspectionJson("topology"))
      var budget = 0'u64
      for machine in topology["machines"]:
        if machine["id"].getStr == "local":
          budget = uint64(machine["memory_bytes"].getBiggestInt)
      check budget > 0'u64
      check budget < real
      # And the sample a heavy decision takes is the real host's.
      var session = client.registerSession("memfit-shared", "1")
      var heavy = session.offer(1, 512'u64 * MiB)
      check heavy.lease.active and not heavy.queued
      let sample = client.pressure()["last_sample"]
      check uint64(sample["total_bytes"].getBiggestInt) == real
      heavy.lease.release()
      session.closeSession()

when defined(macosx):
  suite "memory-heavy grants on macOS: the source is host_statistics64":
    test "status names the source and the sample a heavy decision took":
      # Fails when the macOS source still starts `memory_pressure -Q`
      # (source `macos-memory_pressure`), or samples for a light request.
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      var policy: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(policy)
      let root = scratchRoot("macos")
      defer: removeScratchRoot(root)
      let socket = rendezvousDir(root, policy) / "d.sock"
      let state = hostStateDir(root)
      let file = root / "runquotad.toml"
      # Floor 0 and levels at 100: on any host the 512 MiB request fits.
      writeFile(file, "schema = \"runquota.host-config.v1\"\n[memory]\n" &
        "floor_bytes = 0\nwarning = \"100\"\ncritical = \"100\"\n")
      putEnv("RUNQUOTA_SOCKET", socket)
      var daemon = startDaemon(socket, file, state, "")
      defer: daemon.stop()
      var client = connect(endpointForPath(socket))
      defer: client.close()
      var session = client.registerSession("memfit", "1")
      check client.capabilities.memoryPressureAvailable
      var light = session.offer(1, 256'u64 * MiB)
      check light.lease.active and not light.queued
      check client.pressure()["samples"].getInt == 0
      var heavy = session.offer(2, 512'u64 * MiB)
      check heavy.lease.active and not heavy.queued
      let status = client.pressure()
      check status["source"].getStr == "macos-host-statistics"
      check status["samples"].getInt == 1
      check status["available"].getBool
      let sample = status["last_sample"]
      check sample["total_bytes"].getBiggestInt > 0
      check sample["available_bytes"].getBiggestInt > 0
      check sample["available_bytes"].getBiggestInt <=
        sample["total_bytes"].getBiggestInt
      light.lease.release()
      heavy.lease.release()
      session.closeSession()

when not (defined(linux) or defined(macosx)):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_host_memory_fit_admission", "Linux and macOS",
    "the memory-heavy grant rule exists only on Linux and macOS")
