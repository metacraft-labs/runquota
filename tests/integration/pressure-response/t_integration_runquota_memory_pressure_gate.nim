## Real daemon and SQLite integration; no mocks. The persistence probe opens
## the database read-only so polling cannot create the asynchronous writer's
## database before its schema and journal are initialized. The CPU pressure
## input is pinned to a zero-pressure file through the daemon's supported
## `--cpu-pressure-file` override, so the result does not depend on the
## shared host's load.
import private_broker_owner
import std/[os, osproc, streams, strutils, unittest]

import runquota_client
import runquota_core
import runquota_core/child_process
when defined(linux):
  import runquota_host_linux
elif defined(windows):
  import runquota_host_windows
import runquota_host_macos
import runquota_process
import runquota_protocol
from runquota_ipc import endpointDirectoryPermissions
import daemon_binary
import pinned_cpu_pressure
import scratch_root

const FixtureArg = "--pressure-fixture"

const FixtureBallastBytes = 8 * 1024 * 1024
  ## The fixture child touches this much anonymous memory so the telemetry
  ## sampler has a resident footprint worth learning from. The daemon turns
  ## the reported peak into a conservative estimate, and the estimate has to
  ## come out larger than the memory budget still free further down, or the
  ## admission decision this suite checks cannot happen.

const MinObservedBallastBytes = FixtureBallastBytes div 2
  ## Acceptance floor for a telemetry sample: proof that the child is past
  ## its own startup and has faulted in the ballast. A child that has merely
  ## been forked reports around 1 MiB, and accepting that (the previous
  ## ``> 1 MiB`` floor did) teaches the daemon an estimate far too small to
  ## exceed the free budget below. Half the ballast keeps a wide margin over
  ## the startup footprint without demanding that every last page stayed
  ## resident.

if commandLineParams().len == 1 and commandLineParams()[0] == FixtureArg:
  var ballast = newSeq[byte](FixtureBallastBytes)
  for i in countup(0, ballast.high, 4096):
    ballast[i] = byte(i and 0xff)
  sleep(30_000)
  doAssert ballast.len > 0
  quit 0

proc waitForDaemon(socketPath: string) =
  putEnv("RUNQUOTA_SOCKET", socketPath)
  var lastError = ""
  for _ in 0 ..< 100:
    try:
      var client = connectDefault()
      client.close()
      return
    except CatchableError as error:
      lastError = error.msg
      sleep(50)
  raise newException(OSError, "runquotad did not become ready: " & lastError)

proc writePressure(path, level: string) =
  writeFile(path, level & "\n")

proc mib(value: uint64): uint64 =
  value * 1024'u64 * 1024'u64

const
  DaemonMemoryBudgetMiB = 1000'u64
  HeavyLeaseMemoryMiB = 998'u64
  FreeBudgetAfterHeavyLeaseBytes =
    mib(DaemonMemoryBudgetMiB) - mib(HeavyLeaseMemoryMiB)
    ## What the daemon still has to give once the heavy lease holds its
    ## reservation. The learned-estimate candidate near the end of the test
    ## asks for less than this and is expected to be queued anyway, so the
    ## learned estimate must come out larger than this remainder — see the
    ## check that asserts exactly that before the candidate is offered.

proc conservativeEstimate(observedPeakMemoryBytes: uint64): uint64 =
  max(observedPeakMemoryBytes, (observedPeakMemoryBytes * 125'u64) div 100'u64)

proc req(label: string; memoryMiB: uint64;
    commandStatsId = ""): ResourceRequest =
  result = resourceRequest(label, milliCpu(500), bytes(mib(memoryMiB)))
  result.commandStatsId = commandStatsId

proc candidate(id: uint64; request: ResourceRequest): LeaseCandidate =
  toCandidate(id, request)

proc findDecision(decisions: seq[OfferedLease];
    candidateId: uint64): OfferedLease =
  for decision in decisions:
    if decision.clientCandidateId == candidateId:
      return decision
  raise newException(ValueError, "missing decision for candidate " & $candidateId)

proc waitForGrant(session: var RunQuotaSession;
    candidateId: uint64): RunQuotaLease =
  for _ in 0 ..< 100:
    for grant in session.pollNextGrant():
      if grant.clientCandidateId == candidateId and not grant.queued:
        return grant.lease
    sleep(50)
  raise newException(OSError, "grant did not arrive for candidate " & $candidateId)

proc launchForLease(lease: var RunQuotaLease): LaunchedProcess =
  result = launchProcess(getAppFilename(), [FixtureArg])
  lease.markStarting()
  lease.markRunning(childProcessId = result.info.processId,
      cleanupRegistered = true)

proc waitForProcessTelemetry(processId: uint64): HostProcessTreeTelemetrySample =
  ## Polls until the fixture child's ballast is resident. Sampling is much
  ## cheaper than starting a process, so the first sample routinely lands
  ## while the child is still between fork and its own first instruction;
  ## returning that sample reports a startup footprint as the child's peak.
  for _ in 0 ..< 200:
    result =
      # Each host's own backend. This had no Windows arm, so on Windows it
      # asked the macOS sampler -- which is a stub there -- and could never
      # observe the child.
      when defined(linux):
        sampleLinuxProcessTreeTelemetry("/proc", processId)
      elif defined(windows):
        sampleWindowsProcessTreeTelemetry(processId)
      else:
        sampleMacosProcessTreeTelemetry(processId)
    if result.diagnostic.code == diagOk and result.rootAlive and
        result.processCount > 0 and
        result.residentMemoryBytes >= MinObservedBallastBytes:
      return
    sleep(50)
  raise newException(OSError, "process telemetry was not observed")

proc finishLaunched(lease: var RunQuotaLease; child: var LaunchedProcess;
                    peakMemoryBytes: uint64; processCount: uint32) =
  if child.running:
    child.terminate()
    discard child.waitForExit(3000)
  child.close()
  lease.finish(peakMemoryBytes = peakMemoryBytes, processCount = processCount)

proc persistedEstimate(dbPath, commandStatsId: string):
    tuple[value: uint64; diagnostic: string] =
  ## The same defect `runquota_persistence.runSqlite` had, in the test that
  ## checks its output: `execProcess` reads stdout and no other stream, and the
  ## explicit `options` replaces its `poStdErrToStdOut` default, so `sqlite3`'s
  ## diagnostics sat on a pipe nobody read. Past the 65_536 bytes a pipe holds
  ## that is a hang, not a failure.
  try:
    let captured = runCapturedProcess(
      "sqlite3",
      args = [
        "-readonly", dbPath,
        "select conservative_memory_bytes from learned_estimates " &
          "where command_stats_id = '" & commandStatsId & "' limit 1;"
      ],
      options = {poUsePath}
    )
    if not captured.ok:
      result.diagnostic = "sqlite3 exit " & $captured.exitCode & ": " &
        captured.failure & captured.error
      return
    let output = captured.output.strip()
    if output.len == 0:
      result.diagnostic = "query returned no learned estimate"
      return
    result.value = parseUInt(output.splitLines()[0])
  except CatchableError as error:
    result.diagnostic = error.msg

proc waitForPersistedEstimate(dbPath, commandStatsId: string): uint64 =
  var lastDiagnostic = ""
  for _ in 0 ..< 100:
    let probe = persistedEstimate(dbPath, commandStatsId)
    if probe.value > 0:
      return probe.value
    lastDiagnostic = probe.diagnostic
    sleep(50)
  raise newException(OSError,
    "learned estimate was not persisted: " & lastDiagnostic)

suite "integration_runquota_memory_pressure_gate":
  test "polling does not create the writer's absent database":
    let socketDir = getTempDir() / ("runquota-estimate-probe-" &
        $getCurrentProcessId())
    if dirExists(socketDir): removeScratchRoot(socketDir)
    createDir(socketDir)
    defer: removeScratchRoot(socketDir)
    let dbPath = socketDir / "absent.sqlite"
    require findExe("sqlite3").len > 0
    let probe = persistedEstimate(dbPath, "not-written-yet")
    check probe.value == 0
    check "unable to open database file" in probe.diagnostic
    check not fileExists(dbPath)

  test "real daemon gates memory-heavy work and persists learned estimates":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let socketDir = getTempDir() / ("runquota-m4-" & $getCurrentProcessId())
    let socketPath = socketDir / "runquotad.sock"
    let pressurePath = socketDir / "pressure.txt"
    let estimateDb = socketDir / "estimates.sqlite"
    if dirExists(socketDir):
      removeScratchRoot(socketDir)
    createDir(socketDir)
    let endpointPolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(socketDir))
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    # Use the declared fixture policy for this endpoint. Private broker cases
    # bind its independently inspected GID before this mode and all participants.
    setFilePermissions(socketDir, endpointDirectoryPermissions())
    writePressure(pressurePath, "low")
    check fileExists(daemonPath())

    let daemon = startProcess(
      daemonPath(),
      args = @[
        "--socket", socketPath,
        # The host state -- identity and observation store -- in the scratch
          # directory, never the machine's: without it this daemon read and wrote
          # the host-wide store other daemons on the host are using.
      "--host-identity-file", socketPath.parentDir / "host-id",
      "--cpu-milli", "2000",
      "--memory-bytes", $mib(DaemonMemoryBudgetMiB),
      "--memory-pressure-source", "deterministic-file",
      "--memory-pressure-file", pressurePath,
      "--memory-pressure-required",
      "--memory-pressure-heavy-bytes", $mib(256),
      "--estimate-db", estimateDb
    ] & pinnedCpuPressureArgs(socketDir),
      options = {poStdErrToStdOut}
    )
    var persistenceFailed = false
    try:
      waitForDaemon(socketPath)

      var client = connectDefault()
      check client.capabilities.hardMemoryLimitMode == memoryLimitAdvisory
      check client.capabilities.memoryPressureRequired
      var session = client.registerSession("m4-pressure", "0.1.0")

      let first = session.offerCandidates([
        candidate(101, req("low-pressure-heavy", 400, "learned-stat"))
      ])
      var learnedLease = first.findDecision(101).lease
      check not first.findDecision(101).queued
      var learnedChild = learnedLease.launchForLease()

      writePressure(pressurePath, "warning")
      let warning = session.offerCandidates([
        candidate(102, req("warning-heavy", HeavyLeaseMemoryMiB))
      ])
      let warningDecision = warning.findDecision(102)
      check warningDecision.queued
      check warningDecision.diagnostic.message.contains("host memory pressure")
      check learnedChild.running

      let small = session.offerCandidates([
        candidate(103, req("warning-small", 64))
      ])
      var smallLease = small.findDecision(103).lease
      check not small.findDecision(103).queued
      var smallChild = smallLease.launchForLease()
      smallLease.finishLaunched(smallChild, mib(32), 1'u32)

      writePressure(pressurePath, "critical")
      let critical = session.offerCandidates([
        candidate(104, req("critical-heavy", 300))
      ])
      let criticalDecision = critical.findDecision(104)
      check criticalDecision.queued
      check criticalDecision.diagnostic.detail.contains("pressureCritical")
      var criticalLease = criticalDecision.lease
      criticalLease.release()

      writePressure(pressurePath, "low")
      let learnedTelemetry = waitForProcessTelemetry(
          learnedChild.info.processId)
      let learnedConservative = conservativeEstimate(
          learnedTelemetry.residentMemoryBytes)
      learnedLease.finishLaunched(
        learnedChild,
        learnedTelemetry.residentMemoryBytes,
        learnedTelemetry.processCount
      )

      # NO LEARNED FIGURE FROM A SINGLE RUN: the admission figure is 1.25 ×
      # the second-largest peak of the command's recent runs, defined once
      # three are recorded. Two more runs of the command at the same peak
      # corroborate it. Each asks for 1 MiB, which fits what the heavy lease
      # leaves free, and is admitted because the key has no learned figure
      # until the third finish. EACH STATES A PEAK OF 1 MiB: the first run's
      # peak is recorded, and a run that states nothing is not started into
      # less room than that, so it would wait for the heavy lease to end.
      for teachId in [108'u64, 109'u64]:
        let teach = session.offerCandidates([
          candidate(teachId, req("learned-teach", 1, "learned-stat")
          .withExpectedMemory(mib(1)))
        ])
        check not teach.findDecision(teachId).queued
        var teachLease = teach.findDecision(teachId).lease
        var teachChild = teachLease.launchForLease()
        teachLease.finishLaunched(teachChild,
          learnedTelemetry.residentMemoryBytes,
          learnedTelemetry.processCount)

      # Candidate 106 asks for 1 MiB, which fits the budget the heavy lease
      # leaves free. Queueing it is therefore only possible if the learned
      # estimate inflates it past that remainder; without this the check
      # below would pass or fail on how much memory the child happened to
      # have faulted in when it was sampled.
      check learnedConservative > FreeBudgetAfterHeavyLeaseBytes

      let repeated = session.offerCandidates([
        candidate(106, req("learned-repeat", 1, "learned-stat"))
      ])
      let repeatedDecision = repeated.findDecision(106)
      check repeatedDecision.queued
      # Queued for the budget the learned estimate consumed, not because
      # host pressure or benchmark isolation happened to hold it back.
      check repeatedDecision.diagnostic.message.contains("resource budget")
      check repeatedDecision.lease.resources.memory.value >= learnedConservative
      check client.inspectionJson("estimates").contains("learned-stat")

      let persisted = try:
          waitForPersistedEstimate(estimateDb, "learned-stat")
        except OSError:
          persistenceFailed = true
          try:
            checkpoint("daemon observation counters: " & client.inspectionJson("observations"))
            checkpoint("daemon learned estimates: " & client.inspectionJson("estimates"))
          except CatchableError as diagnosticError:
            checkpoint("daemon inspection failed: " & diagnosticError.msg)
          raise
      check persisted >= learnedConservative

      var warningLease = session.waitForGrant(102)
      warningLease.release()

      var repeatedLease = repeatedDecision.lease
      repeatedLease.release()

      writePressure(pressurePath, "unavailable")
      let unavailable = session.offerCandidates([
        candidate(107, req("unavailable-required-heavy", 300))
      ])
      let unavailableDecision = unavailable.findDecision(107)
      check unavailableDecision.queued
      check unavailableDecision.diagnostic.detail.contains("required memory-pressure signal unavailable")
      var unavailableLease = unavailableDecision.lease
      unavailableLease.release()

      session.closeSession()
      client.close()
    finally:
      if daemon.running:
        daemon.terminate()
        discard daemon.waitForExit(3000)
      if daemon.running:
        daemon.kill()
        discard daemon.waitForExit(3000)
      if persistenceFailed and not daemon.running:
        checkpoint("daemon output: " & daemon.outputStream.readAll())
        let evidenceDir = getCurrentDir() / "build" / "diagnostics" /
          ("estimate-persistence-" & $getCurrentProcessId())
        createDir(evidenceDir)
        for suffix in ["", "-wal", "-shm"]:
          if fileExists(estimateDb & suffix):
            copyFile(estimateDb & suffix, evidenceDir / ("estimates.sqlite" & suffix))
        checkpoint("preserved estimate database: " & evidenceDir)
      daemon.close()
      if dirExists(socketDir):
        removeScratchRoot(socketDir)
