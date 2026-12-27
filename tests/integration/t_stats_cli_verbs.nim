## `runquota stats` end to end: the real CLI binary, the real daemon, the
## real socket, the real SQLite store.
##
## NO MOCKS, AND NOTHING SUBSTITUTED. Every arm starts `build/bin/runquotad`
## as a process, and every answer asserted on was produced by running
## `build/bin/runquota` as a process and reading its stdout, its stderr and
## its EXIT STATUS. Nothing here calls the rendering functions in-process:
## the point of this surface is what an operator or an agent sees at a
## terminal, and a test that called the renderer directly would pass with
## the verb unwired from `runThinApp`. The one input held fixed is the
## daemon's CPU pressure, pinned to a zero-pressure file through its
## supported `--cpu-pressure-file` override, so the result does not depend
## on the shared host's load.
##
## WHY ROWS ARE ALSO WRITTEN DIRECTLY, the same justification
## `t_observation_query_interface` gives, because it is the same fixture
## problem. Three states under test are states no well-behaved client can
## produce: a store holding two hardware profiles (one machine has one
## current profile), a row owned by another uid (one test process runs
## under one uid), and a row whose termination is `oom_killed` and whose
## capture grade is `degraded` (this test is not going to arrange an OOM
## kill). Those rows are inserted through the store library — the same
## insert path the daemon uses — and are the FIXTURE. Everything ASSERTED
## came back out of the CLI process.
##
## TWO CLAUSES THIS FILE EXISTS FOR:
##
## 1. An empty result must never look like a healthy one. Written as a
##    DISCRIMINATION rather than an assertion about one run — the same
##    command is run against a capture-off daemon, an empty one and a
##    populated one, and the three must differ in status, in text and in
##    exit code. A gate that only checked the capture-off arm would pass
##    against a CLI that printed "capture-off" unconditionally.
##
## 2. `stats export` writes NOTHING but JSON to stdout, on every path
##    including the failing ones. That is what makes `stats export | jq`
##    safe to write, and the error paths are precisely the ones a caller
##    has not tried yet.

import private_broker_owner
import std/[json, options, os, osproc, streams, strutils, unittest]


from runquota_ipc import endpointDirectoryPermissions
import runquota_client
import runquota_core
from runquota_ipc import resolveOwnerName
import runquota_observation_store
import runquota_protocol
import daemon_binary
import daemon_endpoint
import pinned_cpu_pressure
import owner_uid
from runquota_core/child_process import runCapturedProcess
import scratch_root
import strict_utf8

const
  SeedKey = "cli/seed-suite"
  OtherKey = "cli/owned-by-someone-else"
  OomKey = "cli/oom-victim"
  NeverKey = "cli/never-recorded"
  SummaryKey = "cli/summarised"
  OtherUid = 4043'i64
  OtherOwnerName = "fixture-other-owner"
  MiB = 1024'u64 * 1024'u64

# ---------------------------------------------------------------------------
# Fixture plumbing
# ---------------------------------------------------------------------------

proc scratchRoot(name: string): string =
  result = getTempDir() / ("rq-cli-" & $getCurrentProcessId() & "-" & name)
  removeDir(result)
  createDir(result)

proc rendezvousDir(root: string; fixturePolicy: var PrivateBrokerCallerPolicyBinding): string =
  result = root / "ep"
  createDir(result)
  fixturePolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(result))
  setFilePermissions(result, endpointDirectoryPermissions())

proc hostStateDir(root: string): string =
  result = root / "state"
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

type DaemonHandle = object
  process: Process

proc startDaemon(socketPath: string; extraArgs: openArray[string];
                 capture = true): DaemonHandle =
  var args = @["--socket", socketPath]
  # Pinned in a per-process temp directory rather than beside the socket,
  # whose directory is the endpoint's.
  args.add(pinnedCpuPressureArgs())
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
  discard readRequiredStartupLines(process, 3, "t_stats_cli_verbs")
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
  outText: string
  errText: string
  code: int

proc runCli(args: varargs[string]): CliResult =
  ## The SHIPPED binary, as a process, with stdout and stderr kept APART.
  ## Keeping them apart is the assertion, not a convenience: `stats
  ## export` promises stdout is nothing but JSON, and a test that merged
  ## the streams could not tell a violation from a pass.
  var argv: seq[string] = @[]
  for arg in args:
    argv.add(arg)
  #
  # `runCapturedProcess` keeps them apart itself; this used to redirect them
  # into two files through `/bin/sh -c`, which is not a path on Windows.
  let captured = runCapturedProcess(cliPath(), argv, options = {})
  doAssert captured.failure.len == 0, captured.failure
  result = CliResult(outText: captured.output, errText: captured.error,
    code: captured.exitCode)

proc completeOneExecution(client: var RunQuotaClient; statsKey: string;
                          sleepMillis: int) =
  var session = client.registerSession("cli-stats", "0.1.0")
  var request = resourceRequest(statsKey, milliCpu(1000), bytes(64'u64 * MiB))
  request.commandStatsId = statsKey
  var lease = session.requestLease(request)
  doAssert lease.active
  lease.markStarting()
  lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
  sleep(sleepMillis)
  lease.finish(outcome = succeeded(), peakMemoryBytes = 5_000_000'u64,
    processCount = 1'u32, majorPageFaults = 0'u64)
  lease.release()
  session.closeSession()

proc waitForExecutions(path: string; atLeast: int): seq[ExecutionRow] =
  ## A QUERY FIRST, THEN THE FILE. The daemon flushes its observation
  ## writer before answering any stats query, so asking once turns "wait
  ## for a background drain that ticks every 25ms" into "wait for
  ## nothing". Polling the file alone loses that race on a loaded host --
  ## observed returning 1 of 3 rows after a full ten-second budget at load
  ## 114, which reports a fixture's timing as the product's failure.
  for _ in 0 ..< 200:
    discard runCli("stats", "capture", "--json")
    let store = openObservationStore(path)
    if store.captureEnabled:
      result = store.readExecutions()
      if result.len >= atLeast:
        return
    sleep(50)

type SyntheticRow = object
  suffix: string
  statsKey: string
  profileId: string
  ownerUid: Option[int64]
  durationMillis: int64
  termination: Termination
  exitStatus: int64
  completeness: CaptureCompleteness
  leaseId: Option[int64]
    ## None as in a row recorded without a daemon.
  startedAt: int64
    ## 0: the fixture default, ``30_000 + index``. A case that inserts rows
    ## from several runs sets it, so "newest" is a fact of the fixture and
    ## not of insertion order.
  peakRss: int64
    ## 0: the fixture default, ``1_000 + index``.
  needBytes: Option[int64]
  needCoversRun: bool
  leafPeakBytes: Option[int64]

proc insertSynthetic(store: ObservationStore; hostId, runId: string;
                     rows: openArray[SyntheticRow]) =
  for index, row in rows:
    let started =
      if row.startedAt > 0: row.startedAt else: 30_000 + int64(index)
    doAssert store.insertExecution(ExecutionRow(
      executionId: "exec-cli-" & row.suffix & "-" & $index,
      hostId: hostId,
      hardwareId: some(row.profileId),
      runId: runId,
      commandStatsId: row.statsKey,
      leaseId: row.leaseId,
      startedAtUnixMillis: started,
      finishedAtUnixMillis: started + row.durationMillis,
      durationMillis: row.durationMillis,
      exitStatus: row.exitStatus,
      termination: row.termination,
      attempt: 1,
      retryOf: none(string),
      peakRssBytes:
        (if row.peakRss > 0: row.peakRss else: 1_000 + int64(index)),
      cpuUserMillis: none(int64),
      cpuSysMillis: none(int64),
      maxProcesses: 1,
      majorPageFaults: 0,
      ioReadBytes: none(int64),
      ioWriteBytes: none(int64),
      captureCompleteness: row.completeness,
      droppedObservations: 0,
      needBytes: row.needBytes,
      needCoversRun: row.needCoversRun,
      leafPeakBytes: row.leafPeakBytes,
      ownerUid: row.ownerUid)), store.lastError

proc retiredHardware(): HardwareProfile =
  ## A second hardware identity on the daemon's host, as a host whose
  ## hardware changed holds one.
  HardwareProfile(
    cpuModel: "CLI Retired Builder 64", physicalCores: 64,
    logicalCores: 64, ramBytes: 256_000_000_000'i64, swapBytes: 0,
    diskClass: dcNvme, fsType: "ext4", arch: "x86_64", os: "linux",
    osVersion: "6.0", kernelVersion: "6.0", virtualization: "none",
    cpuShareGroup: "")

proc ndjson(answer: CliResult): seq[JsonNode] =
  for line in answer.outText.splitLines():
    if line.len > 0:
      result.add(parseJson(line))

suite "stats_cli_verbs":

  # -------------------------------------------------------------------------
  # CLAUSE 1: capture-off, empty and populated are three different answers.
  # -------------------------------------------------------------------------

  test "capture-off, empty and populated are three different answers":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let offRoot = scratchRoot("off")
    let onRoot = scratchRoot("on")
    defer: removeScratchRoot(offRoot)
    defer: removeScratchRoot(onRoot)
    check fileExists(cliPath())

    # ---- capture OFF -----------------------------------------------------
    var endpointPolicy1: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy1)
    let offSocket = rendezvousDir(offRoot, endpointPolicy1) / "d.sock"
    let offState = hostStateDir(offRoot)
    putEnv("RUNQUOTA_SOCKET", offSocket)
    var offDaemon = startDaemon(offSocket,
      ["--host-identity-file", offState / "host-id",
       "--ambient-sample-interval-millis", "0",
       "--no-write-stats"])
    var offExport, offSummary, offTop, offCapture: CliResult
    try:
      offExport = runCli("stats", "export")
      offSummary = runCli("stats", "summary", SeedKey)
      offTop = runCli("stats", "top", "--json")
      offCapture = runCli("stats", "capture", "--json")
    finally:
      offDaemon.stop()

    # NOT AN EMPTY TABLE AND NOT A ZERO. stdout is empty, so a `jq` pipe
    # sees nothing -- and the EXIT CODE is what stops that nothing from
    # being read as good news.
    check offExport.code == 4
    check offExport.outText.len == 0
    check "capture: OFF" in offExport.errText
    check "capture-off" in offExport.errText
    check "NOT an empty result" in offExport.errText
    check offTop.code == 4
    check offSummary.code == 4
    check "capture-off" in offSummary.outText
    check offCapture.code == 4
    let offTopJson = parseJson(offTop.outText)
    check offTopJson["status"].getStr == "capture-off"
    check offTopJson["capture_enabled"].getBool == false
    check offTopJson["exit_code"].getInt == 4

    # ---- capture ON, store empty ----------------------------------------
    var endpointPolicy2: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy2)
    let onSocket = rendezvousDir(onRoot, endpointPolicy2) / "d.sock"
    require privateEndpointGroup(offSocket.parentDir) == privateEndpointGroup(
        onSocket.parentDir)
    let onState = hostStateDir(onRoot)
    let dbPath = onState / "observations" / "observations.sqlite3"
    putEnv("RUNQUOTA_SOCKET", onSocket)
    var onDaemon = startDaemon(onSocket,
      ["--host-identity-file", onState / "host-id",
       "--ambient-sample-interval-millis", "0"])
    try:
      let emptyExport = runCli("stats", "export")
      let emptyCapture = runCli("stats", "capture", "--json")
      check emptyCapture.code == 0
      check parseJson(emptyCapture.outText)["capture_enabled"].getBool

      # CAPTURE IS ON HERE, and that is the whole difference. The store is
      # as empty as the one above and the answer is a different one.
      check emptyExport.code == 3
      check emptyExport.outText.len == 0
      check "capture: ON" in emptyExport.errText
      check "no-data" in emptyExport.errText

      # NON-VACUITY FOR THE CAPTURE-OFF ARM: the same command answers
      # differently here, so that assertion discriminates.
      check emptyExport.code != offExport.code
      check emptyExport.errText != offExport.errText

      # ---- capture ON, populated ----------------------------------------
      var client = connectDefault()
      client.completeOneExecution(SeedKey, 30)
      client.completeOneExecution(SeedKey, 15)
      check waitForExecutions(dbPath, 2).len >= 2
      client.close()

      let liveExport = runCli("stats", "export")
      check liveExport.code == 0
      let rows = liveExport.ndjson
      check rows.len >= 2
      check "status: ok" in liveExport.errText

      # THREE STATES, THREE EXIT CODES, in one assertion so that a CLI
      # which collapsed any two of them fails here.
      check offExport.code == 4
      check emptyExport.code == 3
      check liveExport.code == 0
    finally:
      onDaemon.stop()
      # `waitForExecutions` opened `dbPath` IN THIS PROCESS, on a pooled
      # connection `onDaemon.stop()` does not touch.
      closePooledConnections(dbPath)

  # -------------------------------------------------------------------------
  # CLAUSE 2: stdout is JSON and nothing else, on every path.
  # -------------------------------------------------------------------------

  test "stats export writes only JSON to stdout, including when it fails":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("stream")
    defer: removeScratchRoot(root)
    var endpointPolicy3: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy3)
    let socketPath = rendezvousDir(root, endpointPolicy3) / "d.sock"
    let state = hostStateDir(root)
    let dbPath = state / "observations" / "observations.sqlite3"
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id",
       "--ambient-sample-interval-millis", "0"])
    try:
      var client = connectDefault()
      client.completeOneExecution(SeedKey, 10)
      check waitForExecutions(dbPath, 1).len >= 1
      client.close()

      # Every row parses as JSON on its own -- which is what NDJSON means
      # and what makes `| jq` work without buffering.
      let good = runCli("stats", "export")
      check good.code == 0
      check good.ndjson.len >= 1

      # A REFUSED INVOCATION PUTS NOTHING ON STDOUT. The usage text is
      # help, and help in the data stream is corruption.
      let refused = runCli("stats", "export", "--limit", "999999")
      check refused.code == 2
      check refused.outText.len == 0
      check refused.errText.len > 0

      let misspelt = runCli("stats", "exprot")
      check misspelt.code == 2
      check misspelt.outText.len == 0

      # An unknown key is a status, not a row, and still no stdout.
      let absent = runCli("stats", "export", NeverKey)
      check absent.code == 3
      check absent.outText.len == 0
      check "unknown-key" in absent.errText
    finally:
      daemon.stop()
      closePooledConnections(dbPath)

  # -------------------------------------------------------------------------
  # A refused argument names itself; a valid verb is never "unrecognised".
  # -------------------------------------------------------------------------

  test "a refused --limit names the bound and never calls the verb unrecognised":
    # REGRESSION (`stats export --limit 700`).
    # Every refusal used to print "unrecognised 'stats' invocation" -- for a
    # verb that exists, with a flag that exists, refused only because its
    # VALUE crossed the export ceiling. The reader learnt nothing about the
    # ceiling and concluded the command was broken. A DISCRIMINATION, not
    # one assertion: the ceiling itself is accepted and answered by a live
    # daemon, the value one above it is refused naming the ceiling, and
    # only a genuinely unknown verb or flag is called unrecognised.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("limit")
    defer: removeScratchRoot(root)
    var endpointPolicyLimit: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicyLimit)
    let socketPath = rendezvousDir(root, endpointPolicyLimit) / "d.sock"
    let state = hostStateDir(root)
    let dbPath = state / "observations" / "observations.sqlite3"
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id",
       "--ambient-sample-interval-millis", "0"])
    try:
      var client = connectDefault()
      client.completeOneExecution(SeedKey, 10)
      check waitForExecutions(dbPath, 1).len >= 1
      client.close()

      # The ceiling is a valid value: a real answer, rows on stdout.
      let atCeiling = runCli("stats", "export", "--limit", "600")
      check atCeiling.code == 0
      check atCeiling.ndjson.len >= 1

      # `top` has no frame-derived ceiling; the same value is not refused.
      let topWide = runCli("stats", "top", "--limit", "700")
      check topWide.code == 0
      check "unrecognised" notin topWide.errText

      proc checkRefusal(answer: CliResult; mustName: openArray[string]) =
        check answer.code == 2
        check answer.outText.len == 0
        check "unrecognised" notin answer.errText
        for fragment in mustName:
          check fragment in answer.errText

      # One past the ceiling, and the value from the issue's report.
      checkRefusal(runCli("stats", "export", "--limit", "601"),
        ["--limit", "601", "600"])
      checkRefusal(runCli("stats", "export", "--limit", "700"),
        ["--limit", "700", "600"])
      checkRefusal(runCli("stats", "export", "--limit", "0"),
        ["--limit", "0", "600"])
      # Not a number, and a number past uint32: refused by name rather than
      # escaping as a raw parse exception or wrapping to some other limit.
      checkRefusal(runCli("stats", "export", "--limit", "many"),
        ["--limit", "many"])
      checkRefusal(runCli("stats", "top", "--limit", "99999999999"),
        ["--limit", "99999999999"])
      checkRefusal(runCli("stats", "top", "--limit"), ["--limit"])

      # The word "unrecognised" is reserved for what really is.
      let badVerb = runCli("stats", "exprot")
      check badVerb.code == 2
      check badVerb.outText.len == 0
      check "unrecognised" in badVerb.errText
      check "exprot" in badVerb.errText
      let badFlag = runCli("stats", "export", "--limt", "5")
      check badFlag.code == 2
      check badFlag.outText.len == 0
      check "unrecognised" in badFlag.errText
      check "--limt" in badFlag.errText
    finally:
      daemon.stop()
      closePooledConnections(dbPath)

  # -------------------------------------------------------------------------
  # Scope, hardware and the facts a row carries.
  # -------------------------------------------------------------------------

  test "an exported row is self-describing and scoped to the caller":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("rows")
    defer: removeScratchRoot(root)
    var endpointPolicy4: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy4)
    let socketPath = rendezvousDir(root, endpointPolicy4) / "d.sock"
    let state = hostStateDir(root)
    let dbPath = state / "observations" / "observations.sqlite3"
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id",
       "--ambient-sample-interval-millis", "0"])
    try:
      var client = connectDefault()
      client.completeOneExecution(SeedKey, 20)
      let realRows = waitForExecutions(dbPath, 1)
      check realRows.len >= 1
      let hostId = realRows[0].hostId
      let liveProfileId = realRows[0].hardwareId.get
      let runId = realRows[0].runId
      client.close()

      let store = openObservationStore(dbPath)
      check store.captureEnabled
      let retiredProfileId = store.ensureHostHardware(hostId,
        retiredHardware(), 1)
      check retiredProfileId == profileHash(retiredHardware())
      # The other owner is a fixture and needs its `users` row before an
      # execution may name it (schema version 6); the caller's was recorded
      # by the daemon from the connection above.
      check store.recordUser(OtherUid, pkUid, $OtherUid,
        some(OtherOwnerName))
      store.insertSynthetic(hostId, runId, [
        SyntheticRow(suffix: "other", statsKey: OtherKey,
          profileId: liveProfileId, ownerUid: some(OtherUid),
          durationMillis: 500, termination: tExited, exitStatus: 0,
          completeness: ccComplete),
        SyntheticRow(suffix: "oom", statsKey: OomKey,
          profileId: liveProfileId, ownerUid: some(callerOwnerUid()),
          durationMillis: 700, termination: tOomKilled, exitStatus: 0,
          completeness: ccDegraded),
        SyntheticRow(suffix: "retired", statsKey: SeedKey,
          profileId: retiredProfileId, ownerUid: some(callerOwnerUid()),
          durationMillis: 100, termination: tExited, exitStatus: 0,
          completeness: ccComplete)])

      # SELF-DESCRIBING: the row carries the opaque stats key AND the
      # context that explains it. A caller cannot join to `runs` or
      # `hardware_identities` themselves -- the daemon is the only reader -- so
      # a row that carried only ids would be unusable.
      let oom = runCli("stats", "export", OomKey).ndjson
      check oom.len == 1
      let row = oom[0]
      check row["command_stats_id"].getStr == OomKey
      check row["run_tool"].getStr.len > 0
      check row["cpu_model"].getStr.len > 0
      check row["logical_cores"].getInt > 0
      check row["os"].getStr.len > 0
      check row["hardware_id"].getStr == liveProfileId

      # THE TERMINATION IS THE ANSWER TO "WAS THAT AN OOM", and it is not
      # inferable from the exit status, which is 0 on this row.
      check row["termination"].getStr == "oom_killed"
      check row["exit_status"].getInt == 0
      check row["capture_completeness"].getStr == "degraded"

      # NUMBERS ARE NUMBERS. If these came back as JSON strings every jq
      # comparison against them would silently be a string comparison.
      check row["duration_millis"].kind == JInt
      check row["peak_rss_bytes"].kind == JInt

      # THE UNWRITTEN COLUMNS ARE PRESENT AND NULL -- not absent, which
      # would send a reader looking for a flag that produces them, and not
      # zero, which would be a measurement nobody took.
      check row["cpu_user_millis"].kind == JNull
      check row["cpu_sys_millis"].kind == JNull
      check row["io_read_bytes"].kind == JNull
      check row["io_write_bytes"].kind == JNull
      for column in ["need_bytes", "need_covers_run", "leaf_peak_bytes",
          "leaf_swap_peak_bytes", "stated_memory_bytes", "capture_reason"]:
        checkpoint column
        check row[column].kind == JNull

      # WHO THE OWNER IS travels with the row, from `users`: the caller's
      # name is whatever the daemon resolved for the principal the peer
      # credentials named -- the login name, or the Windows DOMAIN and
      # account -- and NULL, not absent, where the account does not resolve.
      check row["owner_uid"].getInt == int(callerOwnerUid())
      check row.hasKey("owner_name")
      let expectedName = resolveOwnerName(callerOwnerPrincipal())
      if expectedName.isSome:
        check row["owner_name"].kind == JString
        check row["owner_name"].getStr == expectedName.get
      else:
        check row["owner_name"].kind == JNull

      # SCOPED TO THE CALLER, from peer credentials. The other uid's row
      # really is in the store, which is what makes its absence a
      # statement about scoping rather than about an empty table.
      let mine = runCli("stats", "export", OtherKey)
      check mine.code == 3
      check mine.outText.len == 0
      check "no-rows-in-scope" in mine.errText
      let widened = runCli("stats", "export", OtherKey, "--all-users")
      check widened.code == 0
      check widened.ndjson.len == 1
      check widened.ndjson[0]["owner_uid"].getInt == int(OtherUid)
      check widened.ndjson[0]["owner_name"].getStr == OtherOwnerName

      # PROFILE SCOPING: the retired profile's row is reachable only by
      # widening, and when it comes back it names its own hardware.
      let narrow = runCli("stats", "export", SeedKey)
      var narrowProfiles: seq[string] = @[]
      for entry in narrow.ndjson:
        if entry["hardware_id"].getStr notin narrowProfiles:
          narrowProfiles.add(entry["hardware_id"].getStr)
      check narrowProfiles == @[liveProfileId]
      let wide = runCli("stats", "export", SeedKey, "--all-profiles")
      var wideProfiles: seq[string] = @[]
      for entry in wide.ndjson:
        if entry["hardware_id"].getStr notin wideProfiles:
          wideProfiles.add(entry["hardware_id"].getStr)
      check retiredProfileId in wideProfiles
      check liveProfileId in wideProfiles
      # And the hardware travels with the row, so the two are visibly not
      # the same measurement.
      for entry in wide.ndjson:
        if entry["hardware_id"].getStr == retiredProfileId:
          check entry["cpu_model"].getStr == "CLI Retired Builder 64"
    finally:
      daemon.stop()
      closePooledConnections(dbPath)

  # -------------------------------------------------------------------------
  # `top` still ranks within a profile and never across one.
  # -------------------------------------------------------------------------

  test "top ranks within a hardware profile and never pools two":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("top")
    defer: removeScratchRoot(root)
    var endpointPolicy5: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy5)
    let socketPath = rendezvousDir(root, endpointPolicy5) / "d.sock"
    let state = hostStateDir(root)
    let dbPath = state / "observations" / "observations.sqlite3"
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id",
       "--ambient-sample-interval-millis", "0"])
    try:
      var client = connectDefault()
      client.completeOneExecution(SeedKey, 20)
      let realRows = waitForExecutions(dbPath, 1)
      check realRows.len >= 1
      let hostId = realRows[0].hostId
      let liveProfileId = realRows[0].hardwareId.get
      let runId = realRows[0].runId
      client.close()

      let store = openObservationStore(dbPath)
      let retiredProfileId = store.ensureHostHardware(hostId,
        retiredHardware(), 1)
      check retiredProfileId == profileHash(retiredHardware())
      store.insertSynthetic(hostId, runId, [
        SyntheticRow(suffix: "r1", statsKey: SeedKey,
          profileId: retiredProfileId, ownerUid: some(callerOwnerUid()),
          durationMillis: 100, termination: tExited, exitStatus: 0,
          completeness: ccComplete),
        SyntheticRow(suffix: "r2", statsKey: SeedKey,
          profileId: retiredProfileId, ownerUid: some(callerOwnerUid()),
          durationMillis: 120, termination: tExited, exitStatus: 0,
          completeness: ccComplete)])

      let wide = runCli("stats", "top", SeedKey, "--all-profiles", "--json")
      check wide.code == 0
      let parsed = parseJson(wide.outText)
      # TWO ANSWERS, NOT ONE BIGGER ONE, nested under the profile they
      # were measured on so pooling is something the reader has to write.
      check parsed["profiles"].len == 2
      var total = 0
      for group in parsed["profiles"]:
        for entry in group["rankings"]:
          # The blended answer -- 1 live + 2 retired for this key --
          # appears in NEITHER group.
          check entry["sample_count"].getInt != 3
          total += entry["sample_count"].getInt
      check total == 3
      check "never combined" in wide.outText
    finally:
      daemon.stop()
      closePooledConnections(dbPath)

  # -------------------------------------------------------------------------
  # A key an older daemon stored with a byte that is not UTF-8 is shown with
  # U+FFFD: `stats top --json` stays readable for strict readers.
  # -------------------------------------------------------------------------

  test "a stored key that is not UTF-8 is shown repaired, never as its bytes":
    const OldKey = "old\xFFkey"
    const Replacement = "\xEF\xBF\xBD"
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("utf8key")
    defer: removeScratchRoot(root)
    var endpointPolicy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    let socketPath = rendezvousDir(root, endpointPolicy) / "d.sock"
    let state = hostStateDir(root)
    let dbPath = state / "observations" / "observations.sqlite3"
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id",
       "--ambient-sample-interval-millis", "0"])
    try:
      var client = connectDefault()
      client.completeOneExecution(SeedKey, 20)
      let realRows = waitForExecutions(dbPath, 1)
      check realRows.len >= 1
      client.close()
      # The row as a daemon from before stats ids were repaired stored it:
      # through the store library, as the daemon writes, on the live
      # profile and owned by the caller, so `top` shows it.
      let store = openObservationStore(dbPath)
      store.insertSynthetic(realRows[0].hostId, realRows[0].runId, [
        SyntheticRow(suffix: "u1", statsKey: OldKey,
          profileId: realRows[0].hardwareId.get,
          ownerUid: some(callerOwnerUid()), durationMillis: 100,
          termination: tExited, exitStatus: 0, completeness: ccComplete)])
      let top = runCli("stats", "top", "--json")
      check top.code == 0
      check strictUtf8(top.outText)
      check ("old" & Replacement & "key") in top.outText
      # CONTROL: the valid key beside it is shown exactly.
      check SeedKey in top.outText
      # Asked for by its bytes, the key is repaired on the wire (the
      # concepts page's consequence): the answer is valid UTF-8 too.
      let named = runCli("stats", "top", OldKey, "--json")
      check strictUtf8(named.outText)
      check "\xFF" notin named.outText
    finally:
      daemon.stop()
      closePooledConnections(dbPath)

  # -------------------------------------------------------------------------
  # `summary`: the baseline, the flakiness and the last pass in one step.
  # -------------------------------------------------------------------------

  test "a summary of rows too wide for one answer covers fewer of them":
    # Mutation: `summaryRows` asking once.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("wide")
    defer: removeScratchRoot(root)
    var policy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(policy)
    let socketPath = rendezvousDir(root, policy) / "d.sock"
    let state = hostStateDir(root)
    let dbPath = state / "observations" / "observations.sqlite3"
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id",
       "--ambient-sample-interval-millis", "0"])
    try:
      var client = connectDefault()
      client.completeOneExecution(SeedKey, 20)
      let realRows = waitForExecutions(dbPath, 1)
      check realRows.len >= 1
      client.close()
      let me = some(callerOwnerUid())
      let store = openObservationStore(dbPath)
      check store.insertRun(RunRow(runId: "run-wide",
        hostId: realRows[0].hostId, tool: "fixture", toolVersion: "1",
        invocationKind: "test", startedAtUnixMillis: 1_000,
        gitBranch: some(repeat('b', 600)),
        captureCompleteness: ccComplete, ownerUid: me))
      var rows: seq[SyntheticRow] = @[]
      for index in 0 ..< 600:
        rows.add(SyntheticRow(suffix: "wide", statsKey: "wide-key",
          profileId: realRows[0].hardwareId.get, ownerUid: me,
          durationMillis: 100, termination: tExited,
          completeness: ccComplete, startedAt: 40_000 + index))
      store.insertSynthetic(realRows[0].hostId, "run-wide", rows)

      # The control: 600 of these rows do not fit.
      check runCli("stats", "export", "wide-key", "--limit", "600").code == 4
      let answer = runCli("stats", "summary", "wide-key", "--json")
      check answer.code == 0
      let parsed = parseJson(answer.outText)
      let read = parsed["rows_read"].getInt
      check read > 0 and read < 600
      check parsed["limit"].getInt == read
      check ("newest " & $read & " rows") in answer.outText
      check parsed["profiles"][0]["runs"].getInt == read
    finally:
      daemon.stop()
      closePooledConnections(dbPath)

  test "summary answers baseline, outcomes and last pass per hardware profile":
    # THE FIXTURE IS WORKED OUT BY HAND, so every figure asserted below is
    # one a reader can recompute. On the live profile, two runs:
    #
    #   run A, commit aaaa: exited 0 in 100, 200, 300 ms; exited 1 in 400 ms
    #   run B, commit bbbb: exited 0 in 500 ms; OOM-killed (degraded) after
    #                       900 ms with a 9 MB peak; exited 0 in 600 ms;
    #                       exited 0 after 5000 ms under a lease, degraded
    #                       (what it started ran on); exited 0 in 700 ms
    #                       without a daemon, so degraded too
    #   run C, commit cccc: exited 0 in 800 ms. The daemon dropped 3 other
    #                       observations of this run, so the RUN is degraded
    #
    # Durations are taken over the runs that ended by themselves with their
    # tree (not the 900 ms and not the 5000 ms), nearest-rank: of 100..800,
    # p50 is the 4th = 400 and p90 the 8th = 800, and max is 800. Peak memory
    # is over every row: 9 MB. Outcomes: 8 ok, 1 failed, 1 oom_killed. The
    # newest pass is the
    # 600 ms row at bbbb; the newest failure is the OOM at bbbb, and the
    # exit-1 row at aaaa is older. On a retired profile: two passes, 50 and
    # 70 ms, which must never be folded into the figures above.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("summary")
    defer: removeScratchRoot(root)
    var endpointPolicy6: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy6)
    let socketPath = rendezvousDir(root, endpointPolicy6) / "d.sock"
    let state = hostStateDir(root)
    let dbPath = state / "observations" / "observations.sqlite3"
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id",
       "--ambient-sample-interval-millis", "0"])
    try:
      var client = connectDefault()
      client.completeOneExecution(SeedKey, 20)
      let realRows = waitForExecutions(dbPath, 1)
      check realRows.len >= 1
      let hostId = realRows[0].hostId
      let liveProfileId = realRows[0].hardwareId.get
      let me = some(callerOwnerUid())
      client.close()

      let store = openObservationStore(dbPath)
      let retiredProfileId = store.ensureHostHardware(hostId,
        retiredHardware(), 1)
      for (runId, commit) in [("run-summary-a", "aaaa"),
                              ("run-summary-b", "bbbb")]:
        check store.insertRun(RunRow(runId: runId, hostId: hostId,
          tool: "fixture", toolVersion: "1", invocationKind: "test",
          startedAtUnixMillis: 1_000, gitCommit: some(commit),
          captureCompleteness: ccComplete, ownerUid: me))
      proc row(suffix: string; profile: string; started, millis: int64;
               termination = tExited; exitStatus = 0'i64;
               completeness = ccComplete; peak = 0'i64;
               lease = none(int64); need = -1'i64;
               covers = false; leafPeak = -1'i64): SyntheticRow =
        SyntheticRow(suffix: suffix, statsKey: SummaryKey, profileId: profile,
          ownerUid: me, durationMillis: millis, termination: termination,
          exitStatus: exitStatus, completeness: completeness, leaseId: lease,
          startedAt: started, peakRss: peak,
          needBytes: (if need >= 0: some(need) else: none(int64)),
          needCoversRun: covers,
          leafPeakBytes: (if leafPeak >= 0: some(leafPeak)
          else: none(int64)))
      store.insertSynthetic(hostId, "run-summary-a", [
        row("a1", liveProfileId, 41_000, 100),
        row("a2", liveProfileId, 41_001, 200),
        row("a3", liveProfileId, 41_002, 300),
        row("a4", liveProfileId, 41_003, 400, exitStatus = 1),
        row("r1", retiredProfileId, 41_004, 50),
        row("r2", retiredProfileId, 41_005, 70)])
      store.insertSynthetic(hostId, "run-summary-b", [
        row("b4", liveProfileId, 41_900, 5_000, completeness = ccDegraded,
          lease = some(4'i64)),
        row("b5", liveProfileId, 41_901, 700, completeness = ccDegraded),
        row("b1", liveProfileId, 42_000, 500, need = 3 * 1024, covers = true,
          leafPeak = 9 * 1024),
        row("b2", liveProfileId, 42_001, 900, termination = tOomKilled,
          completeness = ccDegraded, peak = 9_000_000, need = 8 * 1024),
        row("b3", liveProfileId, 42_002, 600, need = 2 * 1024, covers = true,
          leafPeak = 4 * 1024)])
      check store.insertRun(RunRow(runId: "run-summary-c", hostId: hostId,
        tool: "fixture", toolVersion: "1", invocationKind: "test",
        startedAtUnixMillis: 1_000, gitCommit: some("cccc"),
        captureCompleteness: ccDegraded, droppedObservations: 3,
        ownerUid: me))
      store.insertSynthetic(hostId, "run-summary-c", [
        row("c1", liveProfileId, 41_950, 800, lease = some(5'i64))])

      let narrow = runCli("stats", "summary", SummaryKey, "--json")
      check narrow.code == 0
      let parsed = parseJson(narrow.outText)
      check parsed["verb"].getStr == "summary"
      check parsed["status"].getStr == "ok"
      check parsed["profiles"].len == 1
      let live = parsed["profiles"][0]
      check live["profile"]["profile_id"].getStr == liveProfileId
      check live["runs"].getInt == 10
      check live["complete_runs"].getInt == 7
      check live["timed_runs"].getInt == 8
      check live["duration_millis"]["p50"].getInt == 400
      check live["duration_millis"]["p90"].getInt == 800
      check live["duration_millis"]["max"].getInt == 800
      check live["peak_rss_bytes"].getInt == 9_000_000
      # THE NEED over the two runs that were read to their end: the third
      # is only a lower bound, however large.
      check live["need_bytes"].getInt == 3 * 1024
      check live["need_runs"].getInt == 2
      check live["leaf_peak_bytes"].getInt == 9 * 1024
      check live["ended"]["ok"].getInt == 8
      check live["ended"]["failed"].getInt == 1
      check live["ended"]["oom_killed"].getInt == 1
      check live["last_pass"]["started_at_unix_millis"].getInt == 42_002
      check live["last_pass"]["git_commit"].getStr == "bbbb"
      check live["last_fail"]["started_at_unix_millis"].getInt == 42_001
      check live["last_fail"]["termination"].getStr == "oom_killed"
      check live["last_fail"]["git_commit"].getStr == "bbbb"

      # THE CONTROL for run C: its run really reads `degraded`, its execution
      # does not.
      let rowsOfC = runCli("stats", "export", SummaryKey)
      var seenC = 0
      for line in rowsOfC.outText.splitLines():
        if "cccc" in line:
          inc seenC
          let exported = parseJson(line)
          check exported["run_capture_completeness"].getStr == "degraded"
          check exported["capture_completeness"].getStr == "complete"
      check seenC == 1

      # NEVER POOLED: widened, the retired profile is its own answer, and no
      # profile carries the blended count of 12.
      let wide = runCli("stats", "summary", SummaryKey, "--all-profiles",
        "--json")
      check wide.code == 0
      let wideParsed = parseJson(wide.outText)
      check wideParsed["profiles"].len == 2
      for group in wideParsed["profiles"]:
        check group["runs"].getInt != 12
        if group["profile"]["profile_id"].getStr == retiredProfileId:
          check group["runs"].getInt == 2
          check group["duration_millis"]["p50"].getInt == 50
          check group["duration_millis"]["max"].getInt == 70
          check group["last_fail"].kind == JNull
          # NOT MEASURED IS NOT ZERO.
          check group["need_bytes"].kind == JNull
          check group["need_runs"].getInt == 0
          check group["leaf_peak_bytes"].kind == JNull

      # ONE LINE PER PROFILE in text, after the status header, carrying the
      # same figures as the JSON.
      let text = runCli("stats", "summary", SummaryKey, "--all-profiles")
      check text.code == 0
      var profileLines: seq[string] = @[]
      for line in text.outText.splitLines():
        if line.startsWith("profile "):
          profileLines.add(line)
      check profileLines.len == 2
      var liveLine = ""
      for line in profileLines:
        if liveProfileId in line: liveLine = line
      check "n 10 (7 complete, 8 timed)" in liveLine
      check "p50 400ms" in liveLine
      check "p90 800ms" in liveLine
      check "ok 8" in liveLine
      check "oom_killed 1" in liveLine
      check "with page cache 9 KiB" in liveLine
      check "need 3 KiB (n 2)" in liveLine
      for line in profileLines:
        if liveProfileId notin line:
          check "need" notin line and "page cache" notin line
      check "last pass" in liveLine and "bbbb" in liveLine

      # THE WINDOW IS STATED, and says when it binds.
      let windowed = runCli("stats", "summary", SummaryKey, "--limit", "3",
        "--json")
      check windowed.code == 0
      let windowParsed = parseJson(windowed.outText)
      check windowParsed["rows_read"].getInt == 3
      check windowParsed["profiles"][0]["runs"].getInt == 3
      check "newest 3" in windowed.outText

      # The statuses and refusals of the other verbs, unchanged.
      let absent = runCli("stats", "summary", NeverKey)
      check absent.code == 3
      check "unknown-key" in absent.outText
      let keyless = runCli("stats", "summary")
      check keyless.code == 2
      check keyless.outText.len == 0
      check "KEY" in keyless.errText
      let tooMany = runCli("stats", "summary", SummaryKey, "--limit", "601")
      check tooMany.code == 2
      check "600" in tooMany.errText
    finally:
      daemon.stop()
      closePooledConnections(dbPath)
