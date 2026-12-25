## Socket write-path gate: the write path over the socket — the FALLBACK path.
##
## NO MOCKS, AND NOTHING SUBSTITUTED. Every arm below runs the real
## ``runquotad`` binary from ``build/bin``, a real Unix-domain socket, the
## real RQSP client library, and a real SQLite store on the real
## filesystem. The rows asserted on are read back out of the database file
## the daemon wrote. The one place a "fixture" appears is where the gate
## requires a state a well-behaved client cannot produce — a truncated
## frame, a lease reported by the session that does not own it, a client
## SIGKILLed mid-execution, a store made unwritable underneath a running
## daemon — and each of those is a real hostile or broken client, not a
## stand-in for one.
##
## WHY THE DAEMON BINARY RATHER THAN ``initDaemon`` IN PROCESS. The
## host-identity record and the attribution work's mutation (15) both say
## the same thing: the daemon-side
## behaviour has to be exercised through ``scripts/build_apps.sh`` and the
## binary on disk, because a mutation that only recompiles the test reports
## green while the code under test never executes.
##
## THE REFUSAL ARMS ARE THE POINT. The campaign's working conventions warn
## that these suites are written from OUTSIDE the API, driving it the way a
## well-behaved client would, and that such a style reaches every
## ACCEPTANCE path and almost no REFUSAL path. Four of the six tests here
## are refusals or degradations, and each is reached by doing something a
## client library cannot be asked to do.
##
## THE CPU PRESSURE INPUT IS PINNED, the one input held fixed: a
## zero-pressure file through the daemon's supported `--cpu-pressure-file`
## override, so the result does not depend on the shared host's load.

import private_broker_owner
import std/[json, options, os, osproc, streams, strutils, tables,
  unittest]


from runquota_ipc import endpointDirectoryPermissions, sendFrame, receiveFrame,
  segmentFileMode
import runquota_client
import runquota_core
import runquota_observation_store
import runquota_protocol
import announced_minor_client
import daemon_binary
import pinned_cpu_pressure
import daemon_endpoint
import owner_uid
import scratch_root
when defined(windows):
  import windows_acl_fixture

const CrashClientEnv = "RUNQUOTA_M13_CRASH_CLIENT"
const CrashReadyEnv = "RUNQUOTA_M13_CRASH_READY"
const CrashCpuMilliPct = 9_500'u32
const CrashRssBytes = 2_250_000_000'u64

# ---------------------------------------------------------------------------
# The child role: a client that reports and then dies without saying so
# ---------------------------------------------------------------------------
#
# THIS HAS TO BE A SEPARATE PROCESS. "A client dies mid-report" is not
# reproducible in-process: the failure under test is that the daemon never
# hears a LeaseFinished and never hears a CloseSession, and anything the
# test process could do to itself either unwinds cleanly or takes the test
# down with it. So the test re-executes its own binary in a client role and
# SIGKILLs it — no handlers, no unwinding, no goodbye.
proc runCrashClientRole(socketPath, readyPath: string) =
  putEnv("RUNQUOTA_SOCKET", socketPath)
  var client = connectDefault()
  var session = client.registerSession("m13-crash-client", "0.1.0")
  var lease = session.requestLease(resourceRequest(
    "m13-crash-exec", milliCpu(1000),
    bytes(256'u64 * 1024'u64 * 1024'u64)))
  doAssert lease.active
  lease.markStarting()
  lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
  lease.reportObservation(CrashCpuMilliPct, CrashRssBytes,
    uint64(unixMillisNow()))
  # Announced only after the report has been written to the socket, so the
  # parent never kills this process before the thing it is testing has
  # happened.
  writeFile(readyPath, $getCurrentProcessId() & "\n")
  while true:
    sleep(1000)

when isMainModule:
  let crashSocket = getEnv(CrashClientEnv)
  if crashSocket.len > 0:
    runCrashClientRole(crashSocket, getEnv(CrashReadyEnv))
    quit 0

# ---------------------------------------------------------------------------
# Fixture plumbing
# ---------------------------------------------------------------------------

proc scratchRoot(name: string): string =
  # Short on purpose: Nim's `Sockaddr_un_path_length` is 92 on macOS and
  # `toSockAddr` refuses a path at or past it, so 91 characters is the
  # entire budget. A plain macOS `TMPDIR` is 49 of them on its own.
  result = getTempDir() / ("rq-m13-" & $getCurrentProcessId() & "-" & name)
  removeDir(result)
  createDir(result)

proc rendezvousDir(root: string; fixturePolicy: var PrivateBrokerCallerPolicyBinding): string =
  result = root / "ep"
  createDir(result)
  fixturePolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(result))
  # Use the declared fixture policy for this endpoint. Private broker cases
  # bind its independently inspected GID before this mode and all participants.
  setFilePermissions(result, endpointDirectoryPermissions())

proc hostStateDir(root: string): string =
  result = root / "state"
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

type DaemonHandle = object
  process: Process
  startupLines: seq[string]

proc startDaemon(socketPath: string; extraArgs: openArray[string];
                 capture = true): DaemonHandle =
  var args = @["--socket", socketPath] & pinnedCpuPressureArgs()
  # CAPTURE IS TURNED ON unless the case says otherwise: it is off by
  # default (it costs more than the measurement budget allows), and these
  # cases read what the daemon records. A case that passes
  # `--no-write-stats` gets no `capture=on` beside it, which is refused.
  if capture and "--no-write-stats" notin extraArgs:
    args.add(["--measurement", "capture=on"])
  for arg in extraArgs:
    args.add(arg)
  let process = startProcess(daemonPath(), args = args,
    options = {poStdErrToStdOut})
  for _ in 0 ..< 400:
    if endpointIsBound(socketPath): break
    sleep(25)
  # EXACTLY THREE STARTUP LINES, ALWAYS. Before the socket write path it was three when a
  # store path was given and one when it was not; capture is on without any
  # flag now, so there is always a store to report on — including the one
  # `--no-write-stats` turned off. Reading precisely three is itself an
  # assertion: a daemon that printed a different number would leave this
  # read blocked or misaligned.
  var lines: seq[string] = @[]
  lines = readRequiredStartupLines(process, 3, "t_observation_socket_write_path")
  DaemonHandle(process: process, startupLines: lines)

proc stop(handle: var DaemonHandle) =
  if handle.process.running:
    handle.process.terminate()
    discard handle.process.waitForExit(5000)
  if handle.process.running:
    handle.process.kill()
    discard handle.process.waitForExit(5000)
  handle.process.close()

proc observations(client: var RunQuotaClient): JsonNode =
  parseJson(client.inspectionJson("observations"))["observations"]

proc waitForExecutions(path: string; atLeast: int): seq[ExecutionRow] =
  for _ in 0 ..< 120:
    let store = openObservationStore(path)
    if store.captureEnabled:
      result = store.readExecutions()
      if result.len >= atLeast:
        return
    sleep(50)

proc completeOneExecution(client: var RunQuotaClient; label: string;
                          reportFigures = false): uint64 =
  ## One whole execution over the socket, the way a supervising client
  ## drives it: register, request, starting, running, (report), finished.
  var session = client.registerSession("m13-" & label, "0.2.0")
  var lease = session.requestLease(resourceRequest(
    label, milliCpu(1000), bytes(256'u64 * 1024'u64 * 1024'u64)))
  doAssert lease.active
  result = lease.id.value
  lease.markStarting()
  lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
  if reportFigures:
    lease.reportObservation(CrashCpuMilliPct, CrashRssBytes,
      uint64(unixMillisNow()))
  sleep(60)
  lease.finish(outcome = succeeded(),
    peakMemoryBytes = 1_234_567'u64, processCount = 3'u32,
    majorPageFaults = 11'u64)
  lease.release()
  session.closeSession()

proc leaseForKey(client: var RunQuotaClient; session: var RunQuotaSession;
                 label, key: string): RunQuotaLease =
  # THE STATS KEY IS SET EXPLICITLY. `resourceRequest` leaves
  # `commandStatsId` empty, and four executions sharing one empty key would
  # make the rows below indistinguishable from each other — which is the
  # whole of what this test reads them for.
  var request = resourceRequest(label, milliCpu(1000),
    bytes(256'u64 * 1024'u64 * 1024'u64))
  request.commandStatsId = key
  result = session.requestLease(request)
  doAssert result.active
  result.markStarting()
  result.markRunning(childProcessId = uint64(getCurrentProcessId()))

proc finishOneExecution(client: var RunQuotaClient; label, key: string;
                        outcome: LeaseFinish) =
  ## The same whole execution, with the FINISH spelled out by the caller.
  var session = client.registerSession("m13-" & label, "0.2.0")
  var lease = leaseForKey(client, session, label, key)
  lease.finish(outcome = outcome, peakMemoryBytes = 1_234_567'u64,
    processCount = 3'u32, majorPageFaults = 11'u64)
  lease.release()
  session.closeSession()

proc forgeUnevidencedKill(client: var RunQuotaClient;
                          label, key: string): RqspFrame =
  ## The same execution, finished with BYTES THAT NO CLIENT CAN BUILD.
  ##
  ## THE FRAME IS FORGED, AND IT HAS TO BE. This probe used to be one
  ## argument list on the public API: `finish` took the outcome and the
  ## kill evidence as independently defaulted parameters, so "killed for
  ## exceeding memory, exit status 0, no signal" was reachable from a real
  ## client by accident. `LeaseFinish` has nowhere to put that, and the
  ## constructors refuse the zero, so the only remaining producer of these
  ## bytes is something that never went through either — a peer on an
  ## older major version, a corrupted buffer, a fuzzer. That is what this
  ## sends: the wire's three finish integers written by hand as
  ## `oom_killed, 0, 0`.
  ##
  ## THE LEASE IS RELEASED EXPLICITLY afterwards. The daemon answers this
  ## frame with an error rather than an ack, so the lease is still
  ## `running` and still holds capacity; a supervising client that got an
  ## error back would release, and so does this.
  var session = client.registerSession("m13-" & label, "0.2.0")
  var lease = leaseForKey(client, session, label, key)
  var payload = encodeLeaseFinished(LeaseFinishedMessage(
    sessionId: session.id,
    leaseId: lease.id,
    finish: oomKilled(killedWithExitCode(137'u32)),
    peakMemoryBytes: 1_234_567'u64,
    processCount: 3'u32,
    majorPageFaults: 11'u64,
    diagnostic: okDiagnostic()))
  # The exit-status word sits immediately after the two ids and the kind,
  # so zeroing it leaves a kill claim with no evidence at all.
  const ExitStatusAt = 8 + 8 + 4
  doAssert payload[ExitStatusAt] == char(137)
  for i in 0 ..< 4:
    payload[ExitStatusAt + i] = '\0'
  inc client.nextRequestId
  let requestId = client.nextRequestId
  client.connection.sendFrame(encodeFrame(rqLeaseFinished, FrameFlagRequest,
    requestId, payload))
  doAssert client.connection.receiveFrame(result)
  lease.release()
  session.closeSession()

suite "observation_socket_write_path":

  # -------------------------------------------------------------------------
  # Capture on, no store named: the rows are complete, in the derived store
  # -------------------------------------------------------------------------

  test "with capture on and NO store flag a real run produces complete rows":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("on")
    defer: removeScratchRoot(root)
    var endpointPolicy1: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy1)
    let socketPath = rendezvousDir(root, endpointPolicy1) / "d.sock"
    let state = hostStateDir(root)
    let identityFile = state / "host-id"
    # THE DEFAULT STORE PATH IS DERIVED, NOT PASSED. Nothing below names a
    # database: `--host-identity-file` moves the whole host state, and the
    # store follows it. If the daemon needed a path to capture, this path
    # would not exist at the end of the test.
    let expectedDb = state / "observations" / "observations.sqlite3"
    check fileExists(daemonPath())
    check not fileExists(expectedDb)

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath, ["--host-identity-file", identityFile])
    var rows: seq[ExecutionRow] = @[]
    var runs: seq[RunRow] = @[]
    var leaseIdValue = 0'u64
    var reported: JsonNode = nil
    try:
      check daemon.startupLines[1].contains(expectedDb)
      check daemon.startupLines[1].contains("capture enabled")
      check daemon.startupLines[2].contains("hardware profile")

      var client = connectDefault()
      leaseIdValue = client.completeOneExecution("socket-write", true)
      reported = client.observations()
      rows = waitForExecutions(expectedDb, 1)
      runs = openObservationStore(expectedDb).readRuns()
      client.close()
    finally:
      daemon.stop()
      closePooledConnections()

    # The store exists because capture was on, not because anything asked.
    check fileExists(expectedDb)
    check reported != nil
    check reported["capture_enabled"].getBool()
    check reported["write_stats_disabled"].getBool() == false
    check reported["store_path"].getStr() == expectedDb
    # The in-flight report made the round trip and was folded in.
    check reported["accepted"].getInt() == 1
    check reported["rejected"].getInt() == 0

    # COMPLETE AND CORRECT, column by column, against what the client
    # actually did. "A row appeared" is not the gate; these are.
    check runs.len == 1
    check runs[0].tool == "m13-socket-write"
    check runs[0].toolVersion == "0.2.0"
    check runs[0].captureCompleteness == ccComplete

    check rows.len == 1
    let row = rows[0]
    check row.runId == runs[0].runId
    check row.hostId == runs[0].hostId
    check row.hostId == readFile(identityFile).strip()
    check isOpaqueId(row.hostId, "host-")
    check row.hardwareId.isSome
    check row.leaseId == some(int64(leaseIdValue))
    check row.exitStatus == 0
    check row.termination == tExited
    check row.peakRssBytes == 1_234_567
    check row.maxProcesses == 3
    check row.majorPageFaults == 11
    check row.attempt == 1
    check row.captureCompleteness == ccComplete
    check row.droppedObservations == 0
    # DURATION IS A MEASUREMENT OF THE WINDOW THE CLIENT HELD, so it is
    # asserted against the sleep that window contained rather than merely
    # against zero.
    check row.durationMillis >= 50
    check row.finishedAtUnixMillis - row.startedAtUnixMillis ==
      row.durationMillis
    # FROM PEER CREDENTIALS, never from anything the client declared.
    check row.ownerUid == some(callerOwnerUid())
    # Columns the protocol still does not carry are NULL, not zero: a zero
    # here would be indistinguishable from a measured zero.
    check row.cpuUserMillis.isNone
    check row.ioReadBytes.isNone

  # -------------------------------------------------------------------------
  # Figures of part of the tree: the row says `degraded`
  # -------------------------------------------------------------------------

  test "a finish whose figures cover part of the tree is recorded degraded":
    # Mutations: the row's completeness left `complete` whatever the finish
    # says (the first row); the bit sent to an older daemon as well (the
    # third finish's row then says `degraded`, and a real older daemon would
    # have refused the finish).
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("partial")
    defer: removeScratchRoot(root)
    var endpointPolicy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    let socketPath = rendezvousDir(root, endpointPolicy) / "d.sock"
    let state = hostStateDir(root)
    let db = state / "observations" / "observations.sqlite3"
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id"])
    var rows: seq[ExecutionRow] = @[]
    try:
      var client = connectDefault()
      proc signalled(key: string; partialTree: bool;
          memoryCap = FinishMemoryCap(present: false)) =
        var session = client.registerSession("m13-partial", "0.2.0")
        var lease = leaseForKey(client, session, "partial", key)
        lease.finish(outcome = crashed(15'u32),
          peakMemoryBytes = 17_137_664'u64, partialTree = partialTree,
          memoryCap = memoryCap)
        lease.release()
        session.closeSession()
      signalled("partial", true)
      signalled("whole", false)
      # The cap block's tree peak includes page cache on Linux, and clients
      # size later requests from the largest peak recorded, so it is not
      # what the row records. Mutation: recording the larger of the two.
      signalled("capped", true, FinishMemoryCap(present: true,
        capBytes: 8'u64 shl 30, basis: mcbBudget,
        treePeakBytes: 3'u64 shl 30, peakSource: mpsCgroup))
      # Towards a daemon that does not know the bit, one minor below (36),
      # it is not sent.
      client.capabilities.protocolMinor = PartialTreeMinor - 1
      signalled("older-daemon", true)
      rows = waitForExecutions(db, 4)
      client.close()
    finally:
      daemon.stop()
      closePooledConnections()
    check rows.len == 4
    var verdicts = initTable[string, CaptureCompleteness]()
    for row in rows:
      verdicts[row.commandStatsId] = row.captureCompleteness
      check row.peakRssBytes == 17_137_664
    check verdicts.getOrDefault("partial", ccSampled) == ccDegraded
    check verdicts.getOrDefault("whole", ccSampled) == ccComplete
    check verdicts.getOrDefault("capped", ccSampled) == ccDegraded
    check verdicts.getOrDefault("older-daemon", ccSampled) == ccComplete

  # -------------------------------------------------------------------------
  # The memory figures of a finish: recorded and answered, never guessed
  # -------------------------------------------------------------------------

  test "the memory figures of a finish are recorded, and shown as measured":
    # Mutations: the bit sent to an older daemon as well (the last key then
    # has a figure, and a real older daemon would have refused the finish);
    # a lower bound counted in the answer; the answer's figures sent to an
    # older client, which refuses an answer with bytes it does not know.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("figures")
    defer: removeScratchRoot(root)
    var endpointPolicy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    let socketPath = rendezvousDir(root, endpointPolicy) / "d.sock"
    let state = hostStateDir(root)
    let db = state / "observations" / "observations.sqlite3"
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id"])
    var rows: seq[ExecutionRow] = @[]
    var answered: StatsResponseMessage
    var unknown: StatsResponseMessage
    var forOlder: StatsResponseMessage
    try:
      var client = connectDefault()
      proc finished(key: string; figures: FinishMemoryFigures) =
        var session = client.registerSession("m41-figures", "0.2.0")
        var lease = leaseForKey(client, session, "figures", key)
        lease.finish(peakMemoryBytes = 5'u64 shl 20, processCount = 1,
          memoryFigures = figures)
        lease.release()
        session.closeSession()
      finished("both", FinishMemoryFigures(needKnown: true,
        needBytes: 3'u64 shl 20, needCoversRun: true, leafPeakKnown: true,
        leafPeakBytes: 9'u64 shl 20, leafSwapPeakKnown: true,
        leafSwapPeakBytes: 2'u64 shl 20))
      finished("both", FinishMemoryFigures(needKnown: true,
        needBytes: 8'u64 shl 20))
      finished("peak-only", FinishMemoryFigures(leafPeakKnown: true,
        leafPeakBytes: 7'u64 shl 20, leafSwapPeakKnown: true))
      finished("neither", FinishMemoryFigures())
      let minor = client.capabilities.protocolMinor
      client.capabilities.protocolMinor = MemoryFiguresMinor - 1
      finished("older-daemon", FinishMemoryFigures(needKnown: true,
        needBytes: 3'u64 shl 20, needCoversRun: true))
      client.capabilities.protocolMinor = minor
      rows = waitForExecutions(db, 5)
      answered = client.queryStats(statsSubjectDistribution, "both")
      unknown = client.queryStats(statsSubjectDistribution, "peak-only")
      when defined(posix):
        var older = connectAnnouncing(socketPath, MemoryFiguresMinor - 1)
        forOlder = older.queryStats(statsSubjectDistribution, "both")
        older.close()
      client.close()
    finally:
      daemon.stop()
      closePooledConnections()
    check rows.len == 5
    var needs = 0
    for row in rows:
      checkpoint row.commandStatsId
      check row.peakRssBytes == 5 shl 20
      check row.captureReason.isNone
      case row.commandStatsId
      of "both":
        check row.needBytes.isSome
        if row.needCoversRun:
          inc needs
          check row.needBytes == some(3'i64 shl 20)
          check row.leafPeakBytes == some(9'i64 shl 20)
          check row.leafSwapPeakBytes == some(2'i64 shl 20)
        else:
          check row.needBytes == some(8'i64 shl 20)
          check row.leafPeakBytes.isNone
          check row.leafSwapPeakBytes.isNone
      of "peak-only":
        check row.needBytes.isNone
        check row.leafPeakBytes == some(7'i64 shl 20)
        check row.leafSwapPeakBytes == some(0'i64)
      else:
        check row.needBytes.isNone
        check row.leafPeakBytes.isNone
        check row.leafSwapPeakBytes.isNone
    check needs == 1
    check answered.distributions.len == 1
    check answered.distributions[0].sampleCount == 2
    check answered.distributions[0].needRuns == 1
    check answered.distributions[0].needBytesMax == 3'u64 shl 20
    check unknown.distributions.len == 1
    check unknown.distributions[0].sampleCount == 1
    check unknown.distributions[0].needRuns == 0
    when defined(posix):
      # The same runs, and nothing after what the older client knows.
      check forOlder.distributions.len == 1
      check forOlder.distributions[0].sampleCount == 2
      check forOlder.distributions[0].needRuns == 0

  test "the size a caller stated for its run is recorded, and no other":
    # Mutations: the granted memory recorded instead of the stated size; the
    # smaller of the two statements; a marked default, an estimate or a
    # sub-lease's memory taken for a statement; an older client's memory
    # taken for one, although it cannot mark its default; one of the two
    # request paths left out.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("stated")
    defer: removeScratchRoot(root)
    var endpointPolicy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    let socketPath = rendezvousDir(root, endpointPolicy) / "d.sock"
    let state = hostStateDir(root)
    let db = state / "observations" / "observations.sqlite3"
    const MiB = 1'u64 shl 20
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id"])
    var rows: seq[ExecutionRow] = @[]
    var wanted = initTable[string, Option[int64]]()
    try:
      var client = connectDefault()
      proc complete(lease: var RunQuotaLease) =
        doAssert lease.active
        lease.markStarting()
        lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
        lease.finish(peakMemoryBytes = 5 * MiB, processCount = 1)
        lease.release()
      proc run(client: var RunQuotaClient; key: string;
               asked: ResourceRequest; stated: uint64) =
        # Both request paths: one message each.
        for offered in [false, true]:
          var request = asked
          request.commandStatsId = key & (if offered: "-offered" else: "")
          wanted[request.commandStatsId] =
            if stated > 0: some(int64(stated)) else: none(int64)
          var session = client.registerSession("stated", "0.2.0")
          var lease =
            if offered: session.requestLeaseWaiting(request)
            else: session.requestLease(request)
          lease.complete()
          session.closeSession()
      let plain = resourceRequest("stated", milliCpu(1000),
        bytes(200 * MiB))
      client.run("memory", plain, 200 * MiB)
      client.run("larger-peak", plain.withExpectedMemory(300 * MiB),
        300 * MiB)
      client.run("smaller-peak", plain.withExpectedMemory(100 * MiB),
        200 * MiB)
      client.run("default", plain.withDefaultMemory(), 0)
      client.run("default-and-peak", plain.withDefaultMemory()
        .withExpectedMemory(100 * MiB), 100 * MiB)
      client.run("estimate", plain.withEstimate(150 * MiB), 0)
      block:
        var session = client.registerSession("stated", "0.2.0")
        var parent = leaseForKey(client, session, "stated", "parent")
        wanted["parent"] = some(int64(256 * MiB))
        wanted["inside"] = none(int64)
        var inside = session.requestSubLeaseWaiting(
          parent.parentLeaseReference(), "inside", "inside",
          cpuMin = milliCpu(500), cpuPreferred = milliCpu(500),
          memory = bytes(50 * MiB))
        inside.complete()
        parent.finish(peakMemoryBytes = 5 * MiB, processCount = 1)
        parent.release()
        session.closeSession()
      when defined(posix):
        var older = connectAnnouncing(socketPath, SizedSubLeaseMinor - 1)
        older.run("older", plain, 0)
        older.run("older-and-peak", plain.withExpectedMemory(100 * MiB),
          100 * MiB)
        older.close()
      rows = waitForExecutions(db, wanted.len)
      client.close()
    finally:
      daemon.stop()
      closePooledConnections()
    check rows.len == wanted.len
    for row in rows:
      checkpoint row.commandStatsId
      check row.commandStatsId in wanted
      check row.statedMemoryBytes ==
        wanted.getOrDefault(row.commandStatsId, some(-1'i64))

  # -------------------------------------------------------------------------
  # A ROW MUST NOT CARRY A TERMINATION ITS OTHER COLUMNS CONTRADICT
  # -------------------------------------------------------------------------
  #
  # AGAINST THE DAEMON BINARY, and it has to be. The refusal lives in
  # `decodeLeaseFinished`, which runs in `runquotad`; a mutation that only
  # recompiled this file would leave `build/bin/runquotad` in place and
  # read green, which is the trap the host-identity and attribution work
  # both recorded.
  #
  # THE FOURTH PROBE IS THE POINT, and the first three are what make its
  # absence mean something: three honest finishes of three different shapes
  # produce three rows through the same code path, so "no fourth row" is a
  # statement about the refusal rather than about a daemon that recorded
  # nothing.
  #
  # THE FOURTH IS NOW A FORGED FRAME, AND THAT IS THE WHOLE OF THE CHANGE.
  # It used to be a real client call, because `finish` took the conclusion
  # and its evidence as four independent parameters and a contradictory
  # finish was one argument list away. `LeaseFinish` has nowhere to put
  # one, so the bytes have to come from something that never went through
  # a constructor — which is exactly what the refusal is FOR now, and what
  # the daemon answers as a malformed frame rather than acknowledging.

  test "bytes that spell no finish write no row, and say so":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    const
      ExitedKey = "m13-contra-exited"
      OomKey = "m13-contra-oom"
      TimeoutKey = "m13-contra-timeout"
      ContradictoryKey = "m13-contra-impossible"

    let root = scratchRoot("contra")
    defer: removeScratchRoot(root)
    var endpointPolicy2: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy2)
    let socketPath = rendezvousDir(root, endpointPolicy2) / "d.sock"
    let state = hostStateDir(root)
    let identityFile = state / "host-id"
    let expectedDb = state / "observations" / "observations.sqlite3"
    check fileExists(daemonPath())

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath, ["--host-identity-file", identityFile])
    var rows: seq[ExecutionRow] = @[]
    var settled: seq[ExecutionRow] = @[]
    var reported: JsonNode = nil
    var status = DaemonStatusMessage()
    var answer = RqspFrame()
    try:
      var client = connectDefault()

      # (1) AN ORDINARY NON-ZERO EXIT, no kill claimed.
      client.finishOneExecution("contra-exited", ExitedKey, failed(1'u32))
      # (2) A MEMORY KILL, evidenced by the exit status a real OOM kill
      #     leaves behind. A conclusion and evidence that support it.
      client.finishOneExecution("contra-oom", OomKey,
        oomKilled(killedWithExitCode(137'u32)))
      # (3) A DEADLINE, delivered by the signal a deadline is delivered by.
      #     Before `lfTimedOut` existed this row said `signalled` and the
      #     deadline was not recoverable from the store at all.
      client.finishOneExecution("contra-timeout", TimeoutKey,
        timedOut(killedBySignal(9'u32)))
      # (4) A KILL CLAIM WITH ITS EVIDENCE ERASED ON THE WIRE: bytes
      #     asserting both that this process was killed for exceeding
      #     memory and that it exited successfully.
      answer = client.forgeUnevidencedKill("contra-impossible",
        ContradictoryKey)

      rows = waitForExecutions(expectedDb, 3)
      # A WHOLE SECOND FOR A FOURTH ROW TO SHOW UP LATE. Without it "three
      # rows" could be a statement about when the reader looked rather than
      # about what the daemon refused.
      sleep(1000)
      settled = openObservationStore(expectedDb).readExecutions()
      reported = client.observations()
      status = client.daemonStatus()
      client.close()
    finally:
      daemon.stop()
      closePooledConnections()

    # EVERY LEASE WAS GRANTED; THREE OF THE FOUR FINISHED. The fourth's
    # frame was refused, so nothing about it was recorded — and the
    # capacity it held was freed by the release the client sent after
    # reading the error, which is the half that keeps the refusal from
    # stranding a lease.
    check status.totalGranted == 4'u64
    check status.totalFinished == 3'u64

    # AND THE PEER WAS TOLD, in the vocabulary it can act on. The frame is
    # unreadable, so it is answered like any other unreadable frame rather
    # than acknowledged as if it had been understood.
    check answer.header.messageKind == rqError
    check (answer.header.flags and FrameFlagError) != 0'u16
    var errorMessage = ProtocolErrorMessage()
    check decodeProtocolError(answer.payload, errorMessage)
    check errorMessage.diagnostic.code == diagProtocol
    check "evidence" in errorMessage.diagnostic.message

    var byKey = initTable[string, ExecutionRow]()
    for row in settled:
      byKey[row.commandStatsId] = row
    check settled.len == 3
    check byKey.len == 3

    # THE THREE HONEST SHAPES, each recorded as the word its own evidence
    # supports.
    check byKey[ExitedKey].termination == tExited
    check byKey[ExitedKey].exitStatus == 1
    check byKey[OomKey].termination == tOomKilled
    check byKey[OomKey].exitStatus == 137
    # THE DEADLINE SURVIVED THE SIGNAL IT WAS DELIVERED WITH, over the real
    # wire and out of the real database.
    check byKey[TimeoutKey].termination == tTimeout
    # AND SO DID THE SIGNAL NUMBER, which is the only place it can be: the
    # spine has no signal column, so `exit_status` renders the kill as
    # 128 + 9 and a reader gets the 9 back by subtracting. A row saying
    # `timeout` beside `exit_status = 0` would be asserting that this
    # process was killed at a deadline AND exited successfully.
    check byKey[TimeoutKey].exitStatus == 137
    # READ OUT OF SQLITE, NOT COMPUTED HERE: no killed execution in this
    # store reads as a success.
    for row in settled:
      if row.termination in {tSignalled, tOomKilled, tTimeout}:
        check row.exitStatus != 0

    # AND THE FOURTH PRODUCED NOTHING. Not a row with a repaired verdict,
    # not a row with a NULL termination: no row.
    check not byKey.hasKey(ContradictoryKey)

    # COUNTED, NOT HIDDEN (every drop is counted). A peer sent an execution the store does
    # not hold, and this counter is where that loss is visible.
    check reported != nil
    check reported["executions_contradictory"].getInt() == 1
    # AND THE HONEST THREE COST NOTHING: a refusal that fired on everything
    # would satisfy the clause above and empty the store.
    #
    # SEVEN ROWS QUEUED: one `runs` row per registered session (four) plus
    # one `executions` row per accepted finish (three). Eight would mean the
    # contradictory row reached the writer and was lost somewhere later,
    # which is a different defect from the one this test is about.
    check reported["queued"].getInt() == 7
    check reported["dropped"].getInt() == 0
    check reported["write_failures"].getInt() == 0
    # ONE OWNER, RECORDED ONCE. Every connection above is this process, so
    # one `users` row -- written at the first Hello and not again, since the
    # name did not change -- and it is not an observation, so it is not in
    # `queued` above.
    check reported["owner_records_written"].getInt() == 1
    check reported["owner_records_lost"].getInt() == 0

  # -------------------------------------------------------------------------
  # THE GATE: --no-write-stats disables it
  # -------------------------------------------------------------------------

  test "with NO capture switch the host default store is written: capture is on by default":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # THE DEFAULT. Capture is on by default (the operator's decision of
    # 2026-12-04), so a daemon given no switch opens the store beside its
    # host identity file and records there. Falsifying mutation:
    # `capture`'s `defaultOn` back to false, and neither the store file nor
    # the host identity appears and the startup line says "capture off".
    let root = scratchRoot("dflt")
    defer: removeScratchRoot(root)
    var endpointPolicy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    let socketPath = rendezvousDir(root, endpointPolicy) / "d.sock"
    let state = hostStateDir(root)
    let identityFile = state / "host-id"
    let defaultDb = state / "observations" / "observations.sqlite3"

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", identityFile], capture = false)
    var reported: JsonNode = nil
    var status = DaemonStatusMessage()
    try:
      var client = connectDefault()
      discard client.completeOneExecution("socket-write", true)
      reported = client.observations()
      status = client.daemonStatus()
      client.close()
      sleep(1000)
    finally:
      daemon.stop()
      closePooledConnections()

    check fileExists(defaultDb)
    check fileExists(identityFile)
    check reported != nil
    check reported["capture_enabled"].getBool()
    check reported["write_stats_disabled"].getBool() == false
    check reported["measurements"]["capture"].getStr() == "on"
    check status.totalGranted >= 1'u64
    check status.totalFinished >= 1'u64

  test "--no-write-stats writes nothing at all, and the daemon serves anyway":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("off")
    defer: removeScratchRoot(root)
    var endpointPolicy3: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy3)
    let socketPath = rendezvousDir(root, endpointPolicy3) / "d.sock"
    let state = hostStateDir(root)
    let identityFile = state / "host-id"
    let defaultDb = state / "observations" / "observations.sqlite3"

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", identityFile, "--no-write-stats"])
    var reported: JsonNode = nil
    var status = DaemonStatusMessage()
    try:
      check daemon.startupLines[1].contains("--no-write-stats")
      check daemon.startupLines[1].contains("capture disabled")

      var client = connectDefault()
      # THE SAME WORK AS THE ARM ABOVE, so "no rows" is a statement about
      # the switch and not about a run that did nothing.
      discard client.completeOneExecution("socket-write", true)
      reported = client.observations()
      status = client.daemonStatus()
      client.close()
      # A whole extra second for a writer thread that does not exist to
      # flush something it never queued.
      sleep(1000)
    finally:
      daemon.stop()
      closePooledConnections()

    # NOT ONE BYTE ON DISK. Not an empty store, not a store with no rows:
    # the file was never created, and neither was the host identity, which
    # is only needed in order to record.
    check not fileExists(defaultDb)
    check not fileExists(defaultDb & "-wal")
    check not fileExists(identityFile)
    check not fileExists(state / "observations.sqlite")

    check reported != nil
    check reported["capture_enabled"].getBool() == false
    check reported["write_stats_disabled"].getBool()
    check reported["queued"].getInt() == 0
    # THE REPORT WAS DROPPED TOO, not merely unrecorded. `self_*` must not
    # accumulate in a daemon that is not capturing.
    check reported["live_self_reports"].getInt() == 0
    check reported["accepted"].getInt() + reported["rejected"].getInt() >= 1

    # AND ADMISSION KEPT WORKING, which is the half that makes this a
    # switch rather than a kill: the lease was granted, run and finished
    # while capture was off.
    check status.totalGranted >= 1'u64
    check status.totalFinished >= 1'u64

  test "--no-write-stats wins over a named store, and does not blame it":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # THE PRECEDENCE CLAUSE, AGAINST A DAEMON RATHER THAN A CONFIG. The
    # unit file asserts `effectiveObservationDbPath` returns "" for
    # `--observation-db X --no-write-stats`, and that is a statement about
    # a pure function. It cannot see the thing that makes the clause worth
    # having: a store that would ALSO have refused, for a reason of its
    # own. "Capture is off" is then true whichever way the precedence
    # goes, so the only evidence of which rule fired is WHAT THE DAEMON
    # SAYS and WHETHER IT TOUCHED THE FILE.
    let root = scratchRoot("precedence")
    defer: removeScratchRoot(root)
    var endpointPolicy4: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy4)
    let socketPath = rendezvousDir(root, endpointPolicy4) / "d.sock"
    let state = hostStateDir(root)
    let identityFile = state / "host-id"
    # A REAL STORE FROM A NEWER BUILD. It opens far enough to read its
    # `user_version` and is then refused -- the schema-migration refusal, which reports
    # the schema and leaves the file alone.
    let namedDb = state / "from-the-future.sqlite3"
    check openObservationStore(namedDb).captureEnabled
    check runSqlite(namedDb,
      "pragma user_version = " & $(spineSchemaVersion + 7) & ";").ok
    # CHECKPOINTED AND THE JOURNAL REMOVED, so that a `-wal` beside the
    # file afterwards can only have been made by the daemon. Building the
    # fixture with the real store puts the database in WAL mode, and
    # leaving its journal there would make "no journal was created" true
    # of nothing.
    check runSqlite(namedDb, "pragma wal_checkpoint(truncate);").ok
    for suffix in ["-wal", "-shm"]:
      removeFile(namedDb & suffix)
    let untouched = readFile(namedDb)

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--observation-db", namedDb, "--host-identity-file", identityFile,
       "--no-write-stats"])
    var reported: JsonNode = nil
    var status = DaemonStatusMessage()
    try:
      # NAMED AS THE OPERATOR'S DECISION rather than as a broken database.
      #
      # THESE FOUR LINES ARE NOT THE DISCRIMINATING ONES, and saying so is
      # the point: the startup report is written by the `--no-write-stats`
      # branch whether or not the store was opened first, so a daemon with
      # the precedence reversed prints exactly this. What separates the two
      # is below -- the reported store path, and whether a journal appeared
      # beside a file that should never have been touched.
      check daemon.startupLines[1].contains("--no-write-stats")
      check daemon.startupLines[1].contains("capture disabled")
      check not daemon.startupLines[1].contains("refusing to open schema")
      check not daemon.startupLines[1].contains(namedDb)
      check daemon.startupLines[2].contains("--no-write-stats")

      var client = connectDefault()
      discard client.completeOneExecution("precedence", true)
      reported = client.observations()
      status = client.daemonStatus()
      client.close()
    finally:
      daemon.stop()
      closePooledConnections()

    # THE NAMED STORE WAS NEVER OPENED. Not opened and refused -- not
    # opened: no path was configured at all, so there is no store path to
    # report and no journal beside the file.
    check reported != nil
    check reported["write_stats_disabled"].getBool()
    check reported["capture_enabled"].getBool() == false
    check reported["store_path"].getStr() == ""
    check reported["queued"].getInt() == 0
    check reported["live_self_reports"].getInt() == 0
    check readFile(namedDb) == untouched
    check not fileExists(namedDb & "-wal")
    check not fileExists(namedDb & "-shm")
    check not fileExists(identityFile)
    # And admission never noticed any of it.
    check status.totalGranted >= 1'u64
    check status.totalFinished >= 1'u64

  # -------------------------------------------------------------------------
  # DEGRADATION: the shipped default on a host nobody has provisioned yet
  # -------------------------------------------------------------------------

  test "an unprovisioned host state directory degrades capture to off":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # THIS IS THE SHIPPED DEFAULT, NOT AN EDGE CASE, and that is new with
    # the socket write path. The host-wide state directory is created by
    # the install step and
    # by nothing else, so on every host where that step has not run --
    # including the one this suite is running on -- a daemon started with
    # no store flag resolves its default store to a path whose parent it
    # cannot create. Before then that path was reachable only by an operator
    # who passed `--observation-db` at a bad location, which is a choice;
    # now it is what happens by doing nothing.
    #
    # THE FIXTURE IS THE REAL SHAPE, not the real path. `/var/db/runquota`
    # sits under a root-owned directory this test may not write in and must
    # not create, so the fixture reproduces the mechanism -- a default store
    # path derived from a host identity file whose parent cannot be made --
    # rather than the literal location. `defaultObservationDbFile` and its
    # derivation from the identity file are asserted in
    # `tests/unit/t_observation_write_path_rules`.
    let root = scratchRoot("unprovisioned")
    let locked = root / "locked"
    createDir(locked)
    setFilePermissions(locked, {fpUserRead, fpUserExec})
    defer:
      setFilePermissions(locked, {fpUserRead, fpUserWrite, fpUserExec})
      removeScratchRoot(root)
    var endpointPolicy5: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy5)
    let socketPath = rendezvousDir(root, endpointPolicy5) / "d.sock"
    let identityFile = locked / "nostate" / "host-id"
    let expectedDb = locked / "nostate" / "observations" / "observations.sqlite3"

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath, ["--host-identity-file", identityFile])
    var reported: JsonNode = nil
    var status = DaemonStatusMessage()
    try:
      # THE STORE REPORT IS ONE LINE. The startup output is consumed BY
      # COUNT, and this branch is the one that produces a multi-line
      # message: `OSError.msg` on macOS is the failure plus an "Additional
      # info:" line. Unfolded, it makes four startup lines out of three and
      # every reader of the third gets the second half of the second --
      # which is why the assertion is on line THREE being the identity
      # report rather than merely on line two mentioning the failure.
      check daemon.startupLines[1].contains(expectedDb)
      check daemon.startupLines[1].contains("capture disabled")
      check daemon.startupLines[2].startsWith("runquota observation store")
      check daemon.startupLines[2].contains(
        "host identity and hardware profile not recorded")

      var client = connectDefault()
      # AND THE DAEMON IS A LEASE AUTHORITY FIRST. An advisory subsystem
      # may not take out a machine's build capacity, so a whole execution
      # runs -- including the in-flight report -- and nothing raises.
      discard client.completeOneExecution("unprovisioned", true)
      reported = client.observations()
      status = client.daemonStatus()
      client.close()
    finally:
      daemon.stop()
      closePooledConnections()

    # NOTHING WAS CREATED. A path any caller can create is a path any
    # caller can create differently, so the daemon reports and stops.
    check not dirExists(locked / "nostate")
    check not fileExists(expectedDb)

    check reported != nil
    check reported["capture_enabled"].getBool() == false
    # AND IT IS NOT THE OFF SWITCH. Capture off because the host is
    # unprovisioned and capture off because the operator said so are the
    # same state to a consumer and different facts to an operator.
    check reported["write_stats_disabled"].getBool() == false
    check reported["store_path"].getStr() == expectedDb
    check reported["queued"].getInt() == 0
    check reported["live_self_reports"].getInt() == 0
    check status.totalGranted >= 1'u64
    check status.totalFinished >= 1'u64

  test "an untrusted host state directory refuses the identity, not the daemon":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # THE OTHER HALF, and the one that only exists because the store path
    # is now DERIVED from the identity file. The store and the host
    # identity live in the same directory, so a directory that opens fine
    # for SQLite can still be one whose `host-id` any local user could
    # replace. The daemon refuses the identity in that case; deriving the
    # store path is what makes the pair reachable without any flag naming a
    # database.
    let root = scratchRoot("untrusted")
    defer: removeScratchRoot(root)
    var endpointPolicy6: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy6)
    let socketPath = rendezvousDir(root, endpointPolicy6) / "d.sock"
    let state = root / "state"
    createDir(state)
    when defined(windows):
      # WRITABLE BY EVERY USER, the Windows way: the ACE `C:\ProgramData`
      # hands each directory created under it, which is what a bare `mkdir`
      # there produces. A POSIX mode means nothing on NTFS -- Nim's
      # `setFilePermissions` only toggles the read-only attribute -- so the
      # fixture is a DACL, built with `icacls`.
      restrictToOwnerAndSystem(state)
      grantUsersCreate(state)
    else:
      # WORLD-WRITABLE: the `sudo mkdir` an operator ran without the chmod.
      setFilePermissions(state, {fpUserRead, fpUserWrite, fpUserExec,
        fpGroupRead, fpGroupWrite, fpGroupExec,
        fpOthersRead, fpOthersWrite, fpOthersExec})
    let identityFile = state / "host-id"
    let expectedDb = state / "observations" / "observations.sqlite3"

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath, ["--host-identity-file", identityFile])
    var reported: JsonNode = nil
    var status = DaemonStatusMessage()
    try:
      # THE STORE OPENED -- this is not the arm above wearing a different
      # costume -- and capture is off anyway, because the identity was
      # refused.
      check daemon.startupLines[1].contains("capture enabled")
      check daemon.startupLines[2].contains("no host identity")
      when defined(windows):
        check daemon.startupLines[2].contains(
          "writable by a principal other than its owner")
        check daemon.startupLines[2].contains("S-1-5-32-545")
      else:
        check daemon.startupLines[2].contains("group- or world-writable")

      var client = connectDefault()
      discard client.completeOneExecution("untrusted", true)
      reported = client.observations()
      status = client.daemonStatus()
      client.close()
    finally:
      daemon.stop()
      closePooledConnections()

    check reported != nil
    check reported["capture_enabled"].getBool() == false
    check reported["write_stats_disabled"].getBool() == false
    check reported["live_self_reports"].getInt() == 0
    check status.totalFinished >= 1'u64
    # NO IDENTITY WAS MINTED into a directory somebody else can write, and
    # NO ROW was written against one. The store file itself exists because
    # it opened before the identity was judged; what must be empty is the
    # spine.
    check not fileExists(identityFile)
    check fileExists(expectedDb)
    let store = openObservationStore(expectedDb)
    check store.captureEnabled
    check store.readExecutions().len == 0
    check store.readRuns().len == 0
    closePooledConnections(expectedDb)

  test "an already-provisioned host migrates its legacy store into the new subdirectory":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # BEFORE observationDbDirName EXISTED, the default store lived
    # directly beside the identity file. An already-provisioned host's
    # daemon wrote there; this simulates exactly that by naming the OLD
    # path explicitly, the one way this test can put a store where a
    # pre-upgrade daemon would have left it without waiting for a real
    # upgrade.
    let root = scratchRoot("upgrade")
    defer: removeScratchRoot(root)
    var endpointPolicy7: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy7)
    let socketPath = rendezvousDir(root, endpointPolicy7) / "d.sock"
    let state = hostStateDir(root)
    let identityFile = state / "host-id"
    let legacyDb = state / "observations.sqlite3"
    let newDir = state / "observations"
    let newDb = newDir / "observations.sqlite3"

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var oldDaemon = startDaemon(socketPath,
      ["--host-identity-file", identityFile, "--observation-db", legacyDb])
    var legacyRows = 0
    try:
      var client = connectDefault()
      discard client.completeOneExecution("legacy", false)
      discard client.observations()
      # WHILE THE DAEMON IS STILL RUNNING: `stop` is `TerminateProcess` on
      # Windows, with no graceful shutdown to drain the writer's queue
      # into the file first, so a row waited for only after the daemon
      # has already been killed may never land at all.
      legacyRows = waitForExecutions(legacyDb, 1).len
      client.close()
    finally:
      stop(oldDaemon)
      closePooledConnections()
    check fileExists(identityFile)
    check fileExists(legacyDb)
    check not dirExists(newDir)
    check legacyRows == 1

    # THE UPGRADE: the SAME identity file, no --observation-db named --
    # the default resolution now points one directory deeper, and this
    # daemon has never seen this host state directory before.
    var daemon = startDaemon(socketPath, ["--host-identity-file", identityFile])
    var migratedRows = 0
    try:
      check daemon.startupLines[1].contains("capture enabled")
      var client = connectDefault()
      discard client.completeOneExecution("after-upgrade", false)
      discard client.observations()
      migratedRows = waitForExecutions(newDb, 2).len
      client.close()
    finally:
      stop(daemon)
      closePooledConnections()

    # MOVED, NOT COPIED: nothing is left at the old path, and the row
    # from before the upgrade is still there alongside the new one --
    # an upgrade that lost it would read back 1, not 2.
    check not fileExists(legacyDb)
    check fileExists(newDb)
    check migratedRows == 2
    when defined(windows):
      # BORN NARROW: this subdirectory did not exist before this run,
      # so narrowStoreDirectory created it -- even though the host
      # state directory one level up already existed, already
      # provisioned, and is never itself retrofitted.
      check (segmentFileMode(newDir) and 0o077) == 0
    closePooledConnections(newDb)

  # -------------------------------------------------------------------------
  # REFUSAL: a hostile client reporting against somebody else's lease
  # -------------------------------------------------------------------------

  test "a session reporting figures for a lease it does not own is refused":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # A FIXTURE NO CLIENT LIBRARY CAN PRODUCE. `reportObservation` takes a
    # lease and reads the session out of it, so a well-behaved client can
    # never name a lease belonging to somebody else. The frame is therefore
    # built by hand and written straight onto the second connection.
    #
    # WHY IT MATTERS: one host-wide daemon holds every user's leases, so a
    # report accepted across the session boundary lets any local
    # participant subtract fictitious load from another user's
    # `foreign_*` — invisibly, because the arithmetic stays self-consistent
    # and the clamp absorbs the overshoot.
    let root = scratchRoot("own")
    defer: removeScratchRoot(root)
    var endpointPolicy7: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy7)
    let socketPath = rendezvousDir(root, endpointPolicy7) / "d.sock"
    let state = hostStateDir(root)

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id"])
    try:
      var victim = connectDefault()
      var victimSession = victim.registerSession("m13-victim", "0.1.0")
      var victimLease = victimSession.requestLease(resourceRequest(
        "m13-victim-exec", milliCpu(1000),
        bytes(256'u64 * 1024'u64 * 1024'u64)))
      check victimLease.active
      victimLease.markStarting()
      victimLease.markRunning()
      victimLease.reportObservation(CrashCpuMilliPct, CrashRssBytes,
        uint64(unixMillisNow()))

      # The honest report landed. Recorded before the attack so the
      # comparison below is against a known state rather than against zero.
      var settled = victim.observations()
      for _ in 0 ..< 100:
        if settled["accepted"].getInt() >= 1: break
        sleep(20)
        settled = victim.observations()
      check settled["accepted"].getInt() == 1
      check settled["live_self_reports"].getInt() == 1
      let honestCpu = settled["self_cpu_pct"].getFloat()
      let honestRss = settled["self_rss_bytes"].getInt()
      check honestCpu == observedCpuPct(CrashCpuMilliPct)
      check honestRss == int(CrashRssBytes)

      # THE ATTACK. A second connection, its own session, naming the
      # victim's lease id and a figure large enough to swamp the column.
      var attacker = connectDefault()
      var attackerSession = attacker.registerSession("m13-attacker", "0.1.0")
      let forged = LeaseObservationMessage(
        sessionId: attackerSession.id,
        leaseId: victimLease.id,
        cpuMilliPct: 1_600_000'u32,
        rssBytes: 99_000_000_000'u64,
        sampledAtUnixMillis: uint64(unixMillisNow()))
      attacker.connection.sendFrame(encodeFrame(rqLeaseObservation,
        FrameFlagRequest, 9_000_001'u64, encodeLeaseObservation(forged)))

      # AND ONE NAMING ITS OWN SESSION BUT A LEASE THAT DOES NOT EXIST,
      # because "refuse a lease you do not own" implemented as "refuse a
      # lease the session table does not link" would still accept this.
      let phantom = LeaseObservationMessage(
        sessionId: attackerSession.id,
        leaseId: leaseId(victimLease.id.value + 4242'u64),
        cpuMilliPct: 500_000'u32,
        rssBytes: 77_000_000_000'u64,
        sampledAtUnixMillis: uint64(unixMillisNow()))
      attacker.connection.sendFrame(encodeFrame(rqLeaseObservation,
        FrameFlagRequest, 9_000_002'u64, encodeLeaseObservation(phantom)))

      var after = victim.observations()
      for _ in 0 ..< 200:
        if after["rejected"].getInt() >= 2: break
        sleep(20)
        after = victim.observations()

      # BOTH REFUSED, AND NOTHING OF EITHER APPLIED. The count of live
      # reports is not enough on its own — a forged report that REPLACED
      # the victim's would leave the count at one — so the figures
      # themselves are compared.
      check after["rejected"].getInt() == 2
      check after["accepted"].getInt() == 1
      check after["live_self_reports"].getInt() == 1
      check after["self_cpu_pct"].getFloat() == honestCpu
      check after["self_rss_bytes"].getInt() == honestRss

      # ONE SESSION'S RECLAMATION TAKES ITS OWN REPORTS AND NOBODY ELSE'S.
      # The attacker now behaves, takes a lease of its own and reports
      # honestly about it, so there are two live reports under two
      # different owners; then its connection drops with the lease still
      # running, which is the reclamation path. It must carry off exactly
      # its own report and leave the victim's where it was.
      #
      # AN OWNER KEY THAT DID NOT DISTINGUISH SESSIONS — a constant, the
      # store path, the daemon's own id — satisfies every other clause in
      # this file and empties the column for every other client on the
      # host whenever anybody disconnects. That is worse than the leak it
      # replaced, and it is invisible in the data.
      var attackerLease = attackerSession.requestLease(resourceRequest(
        "m13-attacker-exec", milliCpu(1000),
        bytes(256'u64 * 1024'u64 * 1024'u64)))
      check attackerLease.active
      attackerLease.markStarting()
      attackerLease.markRunning()
      attackerLease.reportObservation(1_000'u32, 1_000_000'u64,
        uint64(unixMillisNow()))

      var both = victim.observations()
      for _ in 0 ..< 200:
        if both["live_self_reports"].getInt() >= 2: break
        sleep(20)
        both = victim.observations()
      check both["live_self_reports"].getInt() == 2
      check both["accepted"].getInt() == 2

      # NO CloseSession AND NO LeaseFinished: the connection just goes.
      attacker.close()

      var survivor = victim.observations()
      for _ in 0 ..< 200:
        if survivor["live_self_reports"].getInt() <= 1: break
        sleep(20)
        survivor = victim.observations()
      check survivor["live_self_reports"].getInt() == 1
      check survivor["self_cpu_pct"].getFloat() == honestCpu
      check survivor["self_rss_bytes"].getInt() == honestRss

      # THE ORDINARY EXIT, asserted with the session STILL OPEN. Finishing
      # and releasing a lease must drop that lease's figures on its own; if
      # only the session teardown reaped them, `self_*` would grow across
      # every execution of a long-lived client and drive `foreign_*` to the
      # clamp — the same leak as the crash case, just slower.
      victimLease.finish(outcome = succeeded())
      victimLease.release()
      var settledAfterRelease = victim.observations()
      for _ in 0 ..< 200:
        if settledAfterRelease["live_self_reports"].getInt() == 0: break
        sleep(20)
        settledAfterRelease = victim.observations()
      check settledAfterRelease["live_self_reports"].getInt() == 0
      check settledAfterRelease["self_cpu_pct"].getFloat() == 0.0
      # AND IT WAS THE ORDINARY EXIT, not the crash one. The reaper's
      # counter must still read exactly the ONE report the attacker's
      # session close took with it: a session that is alive has not been
      # reclaimed, and a release that quietly went through the reclamation
      # path would pass the assertion above for the wrong reason.
      check settledAfterRelease["self_reports_reaped"].getInt() == 1

      victimSession.closeSession()
      victim.close()
    finally:
      daemon.stop()
      closePooledConnections()

  # -------------------------------------------------------------------------
  # REFUSAL: a malformed report is rejected whole, never applied in part
  # -------------------------------------------------------------------------

  test "a damaged or oversized report is refused entirely, leaving no half-state":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("bad")
    defer: removeScratchRoot(root)
    var endpointPolicy8: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy8)
    let socketPath = rendezvousDir(root, endpointPolicy8) / "d.sock"
    let state = hostStateDir(root)

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id"])
    try:
      var client = connectDefault()
      var session = client.registerSession("m13-malformed", "0.1.0")
      var lease = session.requestLease(resourceRequest(
        "m13-malformed-exec", milliCpu(1000),
        bytes(256'u64 * 1024'u64 * 1024'u64)))
      check lease.active
      lease.markStarting()
      lease.markRunning()
      lease.reportObservation(CrashCpuMilliPct, CrashRssBytes,
        uint64(unixMillisNow()))

      var settled = client.observations()
      for _ in 0 ..< 100:
        if settled["accepted"].getInt() >= 1: break
        sleep(20)
        settled = client.observations()
      check settled["accepted"].getInt() == 1
      let honestCpu = settled["self_cpu_pct"].getFloat()
      let honestRss = settled["self_rss_bytes"].getInt()

      let wellFormed = encodeLeaseObservation(LeaseObservationMessage(
        sessionId: session.id,
        leaseId: lease.id,
        cpuMilliPct: 1_234_000'u32,
        rssBytes: 88_000_000_000'u64,
        sampledAtUnixMillis: uint64(unixMillisNow())))

      # FOUR DAMAGED FRAMES, chosen so that a decoder applying fields as it
      # reads them would get progressively further into the message. The
      # third truncation has already yielded a session id, a lease id and a
      # CPU figure by the time it fails, which is the state "partially
      # stored" actually means.
      var damaged: seq[string] = @[
        wellFormed[0 ..< 8],        # session id only
        wellFormed[0 ..< 16],       # + lease id
        wellFormed[0 ..< wellFormed.len - 1], # + cpu, + rss, short time
        wellFormed & "\x7f\x7f\x7f" # trailing bytes
      ]
      # AND ONE THAT IS WELL-FORMED BUT LIES ABOUT WHEN IT WAS TAKEN. A
      # frame the decoder accepts and the rule does not: this is the arm a
      # decode-only refusal would miss entirely.
      damaged.add(encodeLeaseObservation(LeaseObservationMessage(
        sessionId: session.id,
        leaseId: lease.id,
        cpuMilliPct: 1_234_000'u32,
        rssBytes: 88_000_000_000'u64,
        sampledAtUnixMillis: uint64(unixMillisNow() + 600_000))))

      # EVERYTHING FROM HERE IS WATCHED FROM A SECOND CONNECTION, and that
      # is load-bearing rather than tidy. The daemon must write NOTHING
      # back on the connection the reports arrived on, and an inspection
      # request issued on that same connection would destroy the evidence:
      # `readResponse` files a frame whose request id it did not ask for
      # into `responseBuffer` and reads on, so a stray error frame is
      # invisible to every client-library call and to every later request.
      # Watching over the reporting connection made the one-way claim
      # unfalsifiable -- a daemon that answered every refusal with an error
      # frame passed this arm unchanged.
      var watcher = connectDefault()

      for i, payload in damaged:
        client.connection.sendFrame(encodeFrame(rqLeaseObservation,
          FrameFlagRequest, 8_000_000'u64 + uint64(i), payload))

      var after = watcher.observations()
      for _ in 0 ..< 200:
        if after["rejected"].getInt() >= damaged.len: break
        sleep(20)
        after = watcher.observations()

      check after["rejected"].getInt() == damaged.len
      check after["accepted"].getInt() == 1
      check after["live_self_reports"].getInt() == 1
      # NOT ONE FIELD OF ANY OF THEM LANDED.
      check after["self_cpu_pct"].getFloat() == honestCpu
      check after["self_rss_bytes"].getInt() == honestRss

      # AND THE DAEMON SAID NOTHING BACK, asserted on the RAW connection.
      # `rqLeaseObservation` is one-way: §"Write Path" forbids an
      # observation from introducing an additional round trip and the
      # never-perturb rule forbids it from blocking the work being observed, so a refusal is
      # COUNTED (above) and never reported. Every one of the frames sent
      # here has been counted by now -- four that would not decode and one
      # the sample-time rule refused, so both refusal branches have run --
      # and there must be no frame of any kind left on the wire. A reply
      # would be the round trip, and a frame a later request has to step
      # over.
      #
      # The extra wait is because the count and the write are not ordered
      # with respect to each other: a daemon that incremented the counter
      # first and wrote afterwards would otherwise be read too early.
      sleep(300)
      var stray: RqspFrame
      check not client.connection.receiveFrame(stray, 500)

      # AND THE CONNECTION IS STILL GOOD. A malformed observation must cost
      # the observation and nothing else: it must not close the session,
      # and the next real request must get its own answer.
      lease.finish(outcome = succeeded())
      lease.release()
      session.closeSession()
      check client.daemonStatus().totalFinished >= 1'u64
      watcher.close()
      client.close()
    finally:
      daemon.stop()
      closePooledConnections()

  # -------------------------------------------------------------------------
  # THE CRASH EXIT: a client that dies mid-report leaks nothing
  # -------------------------------------------------------------------------

  test "a client SIGKILLed mid-execution leaves no self figures and no half-row":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # THE FIXTURE IS A REAL KILLED PROCESS. This is the attribution deferral in
    # its dangerous form: `SelfReport` had no timestamp, no TTL and no
    # liveness handle, and its only exits were an explicit end or a
    # wholesale clear — so a client that reported and never came back
    # leaked its figures into `self_*` for the daemon's whole lifetime,
    # understating every later `foreign_*` until the clamp pinned it to
    # zero. Nothing about that is visible in the data.
    let root = scratchRoot("kill")
    defer: removeScratchRoot(root)
    var endpointPolicy9: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy9)
    let socketPath = rendezvousDir(root, endpointPolicy9) / "d.sock"
    let state = hostStateDir(root)
    let expectedDb = state / "observations" / "observations.sqlite3"
    let readyPath = root / "child-ready"

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id"])
    var child: Process = nil
    try:
      var watcher = connectDefault()

      putEnv(CrashClientEnv, socketPath)
      putEnv(CrashReadyEnv, readyPath)
      child = startProcess(getAppFilename(), options = {poStdErrToStdOut})
      delEnv(CrashClientEnv)
      delEnv(CrashReadyEnv)

      var ready = false
      for _ in 0 ..< 600:
        if fileExists(readyPath):
          ready = true
          break
        sleep(25)
      check ready

      # THE STATE THE LEAK LIVES IN, ASSERTED BEFORE THE KILL. Without
      # this, "no live reports afterwards" is satisfied by a report that
      # never arrived, and the whole test proves nothing.
      var live = watcher.observations()
      for _ in 0 ..< 200:
        if live["live_self_reports"].getInt() >= 1: break
        sleep(20)
        live = watcher.observations()
      check live["accepted"].getInt() == 1
      check live["live_self_reports"].getInt() == 1
      check live["self_cpu_pct"].getFloat() == observedCpuPct(CrashCpuMilliPct)
      check live["self_reports_reaped"].getInt() == 0

      # NO GOODBYE. SIGKILL: no LeaseFinished, no CloseSession, no
      # unwinding, nothing the client could have done on its way out.
      child.kill()
      discard child.waitForExit(5000)
      check not child.running

      var reaped = watcher.observations()
      for _ in 0 ..< 400:
        if reaped["self_reports_reaped"].getInt() >= 1: break
        sleep(25)
        reaped = watcher.observations()

      # THE CRASH EXIT FIRED, and the column it defends is back to zero.
      check reaped["self_reports_reaped"].getInt() == 1
      check reaped["live_self_reports"].getInt() == 0
      check reaped["self_cpu_pct"].getFloat() == 0.0
      check reaped["self_rss_bytes"].getInt() == 0

      # AND NO HALF-ROW. The execution never finished, so no `executions`
      # row may exist for it: a row invented from a lease the daemon
      # reclaimed would be a duration nobody measured. The `runs` row the
      # session opened stays, because a session really was registered.
      sleep(300)
      let store = openObservationStore(expectedDb)
      check store.captureEnabled
      check store.readExecutions().len == 0
      check store.readRuns().len == 1

      # And the daemon is still serving.
      check watcher.daemonStatus().activeSessions >= 0'u32
      watcher.close()
    finally:
      if child != nil:
        if child.running:
          child.kill()
          discard child.waitForExit(5000)
        child.close()
      daemon.stop()
      closePooledConnections()

  # -------------------------------------------------------------------------
  # DEGRADATION: the store becomes unwritable underneath a running daemon
  # -------------------------------------------------------------------------

  test "a store that turns unwritable mid-flight degrades and never fails a client":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # A FIXTURE THE HAPPY PATH CANNOT CONSTRUCT. The schema gate covers a store that is
    # already corrupt when the daemon opens it; this is the other half —
    # a store that was healthy at startup, was written to successfully, and
    # then stopped accepting writes while the daemon was serving. Degrade,
    # never fail, says that must degrade to no capture, and observation
    # never perturbs says it must not perturb
    # the work being observed, so the client's execution has to complete
    # normally with nobody telling it anything went wrong.
    let root = scratchRoot("ro")
    defer: removeScratchRoot(root)
    var endpointPolicy10: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy10)
    let socketPath = rendezvousDir(root, endpointPolicy10) / "d.sock"
    let state = hostStateDir(root)
    let dbPath = state / "observations" / "observations.sqlite3"

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id"])
    try:
      var client = connectDefault()
      # HEALTHY FIRST, so the failure below is a change of state rather
      # than a store that never worked.
      discard client.completeOneExecution("healthy")
      let before = waitForExecutions(dbPath, 1)
      check before.len == 1
      check client.observations()["write_failures"].getInt() == 0

      # THE STORE STOPS ACCEPTING WRITES. Read-only on the database and on
      # its write-ahead log, so `sqlite3` fails the transaction rather than
      # the daemon failing to find the file — a missing file is the schema gate's case
      # and this one is not.
      for suffix in ["", "-wal", "-shm"]:
        if fileExists(dbPath & suffix):
          setFilePermissions(dbPath & suffix, {fpUserRead})
      setFilePermissions(state, {fpUserRead, fpUserExec})

      # THE CLIENT MUST NOT NOTICE. Every call below would raise on any
      # error the daemon reported, so completing at all is the assertion.
      discard client.completeOneExecution("degraded-one")
      discard client.completeOneExecution("degraded-two")
      check client.daemonStatus().totalFinished >= 3'u64

      # Completion queues rows without waiting for storage. Settle both
      # earlier writes before inspecting their loss counters, using the same
      # real stats-query barrier as the third failed write below. Keep the
      # store read-only until all three writes have settled.
      discard client.queryStats(statsSubjectExecutions)
      let degraded = client.observations()
      # THE LOSS IS COUNTED, which is honest completeness: a window that lost rows must be
      # distinguishable from one that had none.
      check degraded["write_failures"].getInt() >= 1
      check degraded["dropped"].getInt() >= 2

      # And admission is untouched.
      discard client.completeOneExecution("degraded-three")
      # A stats query flushes all earlier observations before replying. Keep
      # the store read-only across that barrier; lease completion only queues
      # its row, so restoring permissions earlier lets the writer commit it.
      discard client.queryStats(statsSubjectExecutions)
      let settled = client.observations()
      check settled["dropped"].getInt() >= 3
      # The loss the barrier forced is asserted, not assumed: degraded-three's
      # own write failed too.
      check settled["write_failures"].getInt() >
        degraded["write_failures"].getInt()
      client.close()

      setFilePermissions(state, {fpUserRead, fpUserWrite, fpUserExec})
      for suffix in ["", "-wal", "-shm"]:
        if fileExists(dbPath & suffix):
          setFilePermissions(dbPath & suffix, {fpUserRead, fpUserWrite})
      # THE ROWS THAT WERE ALREADY THERE ARE STILL THERE AND STILL RIGHT.
      # Degradation loses what it could not write; it must not damage what
      # it had (rows are immutable once written).
      let after = openObservationStore(dbPath).readExecutions()
      check after.len == 1
      check after[0].executionId == before[0].executionId
      check after[0].durationMillis == before[0].durationMillis
    finally:
      setFilePermissions(state, {fpUserRead, fpUserWrite, fpUserExec})
      for suffix in ["", "-wal", "-shm"]:
        if fileExists(dbPath & suffix):
          setFilePermissions(dbPath & suffix, {fpUserRead, fpUserWrite})
      daemon.stop()
      closePooledConnections()
