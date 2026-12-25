## THE PUBLISHED STATS TABLE'S DECISIVE NEGATIVE CONTROL: with the table
## forcibly EMPTIED, every
## store gate and every client gate still passes.
##
## THIS IS THE CLAUSE THAT MAKES THE TABLE A CACHE. A published aggregate
## that is merely fast is an optimisation; one that can be dropped, resized
## or zeroed without any correctness argument at all is a cache, and only the
## second can be reasoned about without the socket interface having to agree
## with it. So the test is not "the reader survives an empty table" — that is
## a unit assertion and lives in ``t_stats_table_rules`` — but "every answer
## this system gives is the same answer with the table gone".
##
## THREE STATES, AND THE COMPARISON IS THE ASSERTION:
##
##   1. **resident** — the daemon has published, the client resolves its
##      estimate from the segment, ``esTable``;
##   2. **emptied** — every entry zeroed behind the daemon's back, header
##      intact; the client resolves the SAME NUMBER over the socket,
##      ``esSocket``;
##   3. **off** — a daemon started with ``RUNQUOTA_STATS_TABLE=off`` that
##      never publishes at all; same number again, ``esSocket``.
##
## The three are required to agree on every number and to DISAGREE on the
## source. Both halves matter: without the second, a client that never
## consulted the table would pass this test trivially, which is the
## anti-evidence shape this campaign keeps finding.
##
## MUTATION (4) OF THE GATE — "make an estimate resolvable ONLY when
## resident" — fails here and nowhere else.
##
## NO MOCKS: the real daemon binary, a real socket, the shipped client-side
## resolution (``runquota_cli_support.openPublishedTable`` and
## ``socketEstimateFallback``, the same two procs the CLI calls), and the
## shipped ``runquota acquire`` for the end-to-end arm. The daemon's CPU
## pressure input is pinned to a zero-pressure file through its supported
## ``--cpu-pressure-file`` override, so the result does not depend on the
## shared host's load.

import private_broker_owner
import std/[json, os, osproc, streams, strutils, times, unittest]

from runquota_ipc import endpointDirectoryPermissions
import runquota_cli_support
import runquota_client
import runquota_core
import runquota_protocol
import runquota_stats_table
import daemon_binary
import pinned_cpu_pressure
import scratch_root
import daemon_endpoint

const
  MiB = 1024'u64 * 1024'u64
  CacheKey = "m13b-cache-control-key"
  ObservedPeakBytes = 512'u64 * MiB
  CorroboratingRuns = 3

proc scratchRoot(name: string): string =
  result = getTempDir() / ("rq-c-" & $getCurrentProcessId() & "-" & name)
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
  var args = @["--socket", socketPath,
    "--memory-pressure-source", "unavailable"]
  # Pinned in a per-process temp directory rather than beside the socket,
  # whose directory is the endpoint's.
  args.add(pinnedCpuPressureArgs())
  # Admission here must depend on the ledger alone, not on how much
  # memory this machine happens to have free: on Linux and macOS the host
  # source holds a memory-heavy request the host's free memory does not fit
  # (the memory-heavy grant rule, tests/integration/t_host_memory_fit_admission).
  # CAPTURE IS TURNED ON unless the case says otherwise: it is off by
  # default (it costs more than the measurement budget allows), and these
  # cases read what the daemon records. A case that passes
  # `--no-write-stats` gets no `capture=on` beside it, which is refused.
  if capture and "--no-write-stats" notin extraArgs:
    args.add(["--measurement", "capture=on"])
  for arg in extraArgs: args.add(arg)
  let process = startProcess(daemonPath(), args = args,
    options = {poStdErrToStdOut})
  for _ in 0 ..< 400:
    if endpointIsBound(socketPath): break
    sleep(25)
  discard readRequiredStartupLines(process, 3, "t_stats_table_cache_control")
  DaemonHandle(process: process)

proc stop(handle: var DaemonHandle) =
  if handle.process.running:
    handle.process.terminate()
    discard handle.process.waitForExit(5000)
  if handle.process.running:
    handle.process.kill()
    discard handle.process.waitForExit(5000)
  handle.process.close()

proc completeOneExecution(client: var RunQuotaClient; statsKey: string;
                          peakBytes: uint64) =
  var session = client.registerSession("m13b-cache", "0.1.0")
  var request = resourceRequest(statsKey, milliCpu(1000), bytes(64'u64 * MiB))
  request.commandStatsId = statsKey
  var lease = session.requestLease(request)
  doAssert lease.active
  lease.markStarting()
  lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
  sleep(20)
  lease.finish(outcome = succeeded(),
    peakMemoryBytes = peakBytes, processCount = 1'u32, majorPageFaults = 0'u64)
  lease.release()
  session.closeSession()

proc completeCorroboratedExecutions(client: var RunQuotaClient;
                                    statsKey: string; peakBytes: uint64) =
  ## Three executions at the same peak: a learned admission figure needs
  ## three runs of the command to agree (the second-largest peak of its
  ## recent runs), so the learned fallback below is in play only then.
  for _ in 1 .. CorroboratingRuns:
    completeOneExecution(client, statsKey, peakBytes)

proc publicationsSettled(client: var RunQuotaClient; finishes: int;
                         timeoutMs: int): bool =
  ## EVERY PUBLICATION THE FINISHES ASKED FOR HAS LANDED. The publisher
  ## coalesces only a key that is still pending when it is dirtied again, so
  ## finishes that arrive while it is publishing an earlier one dirty the
  ## key anew, and that later publication rewrites the entry whenever it
  ## lands. One finish asked for one publication; three can ask for two,
  ## and the entry is resident after the first. Emptying the table before
  ## the second has landed lets the daemon publish the key back into it
  ## (CI, macOS arm64, PR #57: "emptied: esTable"), which is the daemon
  ## doing its job and not the state this control is about. So the
  ## resident/emptied comparison starts only once the daemon's own counters
  ## say nothing is left to publish: every request was either coalesced
  ## into another, dropped, or published. `inspectionJson` does not flush
  ## the writer, so reading the counters does not change them.
  let deadline = epochTime() + float(timeoutMs) / 1000.0
  while true:
    let publication = parseJson(client.inspectionJson("observations"))[
      "observations"]["aggregate_publication"]
    let requested = publication["requested"].getInt()
    if requested >= finishes and
        publication["published"].getInt() +
          publication["coalesced"].getInt() +
          publication["dropped"].getInt() >= requested:
      return true
    if epochTime() >= deadline:
      echo "  publication not settled: " & $publication
      return false
    sleep(5)

type StoreGateAnswers = object
  ## THE STORE GATES, as the query interface stated them: a resource distribution over a
  ## stats key, rows for the human surfaces, and the unknown-versus-zero
  ## distinction. Captured as a value so the two runs can be compared field
  ## by field rather than re-asserted by hand in each state.
  distributionKnown: bool
  peakRssBytesMax: uint64
  sampleCount: uint64
  profileCarried: bool
  executionsSeen: int
  rankingSeen: int
  coldStartUnknown: bool
  bareLeaseMemoryBytes: uint64
    ## THE DAEMON'S OWN ADMISSION PATH, with NO client estimate supplied, so
    ## the daemon's LEARNED table is the fallback. This is the clause that
    ## covers "the daemon MUST NOT read the published table back as
    ## authority": if any daemon-side decision consulted the segment, this
    ## number would move when the segment is emptied, and every other clause
    ## here would still pass because none of them goes through admission
    ## without an estimate.

proc readStoreGates(client: var RunQuotaClient; statsKey: string):
    StoreGateAnswers =
  let distribution = client.queryStats(statsSubjectDistribution,
    statsKey = statsKey)
  result.distributionKnown = distribution.knowledge == statsKnowledgeWireKnown
  for entry in distribution.distributions:
    if entry.knowledge == statsKnowledgeWireKnown:
      result.peakRssBytesMax = entry.peakRssBytesMax
      result.sampleCount = entry.sampleCount
      result.profileCarried = entry.profile.hostId.len > 0 and
        entry.profile.profileIdPresent
  result.executionsSeen = client.queryStats(statsSubjectExecutions,
    statsKey = statsKey, scope = statsScopeWireHost).executions.len
  result.rankingSeen = client.queryStats(statsSubjectRanking,
    scope = statsScopeWireHost, limit = 32'u32).rankings.len
  # COLD START IS PART OF THE GATE, and it is the one a table could most
  # easily corrupt: a key with no history must stay distinguishable from a
  # key known to cost zero.
  result.coldStartUnknown = client.queryStats(statsSubjectDistribution,
    statsKey = statsKey & "-never-seen").knowledge == statsKnowledgeWireUnknown
  # THE SAME SESSION NAME the teaching execution used, and it has to be: the
  # daemon's learned estimates are keyed by session SCOPE, so a bare request
  # under a different name finds nothing and this clause would compare two
  # untouched defaults instead of two fallbacks.
  var session = client.registerSession("m13b-cache", "0.1.0")
  var bare = resourceRequest("bare", milliCpu(1000), bytes(1'u64 * MiB))
  bare.commandStatsId = statsKey
  var lease = session.requestLease(bare)
  doAssert lease.active
  result.bareLeaseMemoryBytes = lease.resources.memory.value
  lease.release()
  session.closeSession()

type ClientGateAnswer = object
  source: EstimateSource
  memoryBytes: uint64
  leaseMemoryBytes: uint64

proc readClientGate(client: var RunQuotaClient; statsKey: string):
    ClientGateAnswer =
  ## THE SHIPPED CLIENT-SIDE RESOLUTION, not a copy of it: these are the two
  ## procs `runquota acquire` calls.
  var table = openPublishedTable()
  defer: table.close()
  result.source = table.resolveAdmissionEstimate(statsKey,
    socketEstimateFallback(addr client), result.memoryBytes)
  var session = client.registerSession("m13b-client-gate", "0.1.0")
  var request = resourceRequest("gate", milliCpu(1000), bytes(1'u64 * MiB))
  request.commandStatsId = statsKey
  if result.source != esNone:
    request = request.withEstimate(result.memoryBytes)
  var lease = session.requestLease(request)
  doAssert lease.active
  result.leaseMemoryBytes = lease.resources.memory.value
  lease.release()
  session.closeSession()

proc emptyTheTable(path: string) =
  ## FORCIBLY EMPTIED: every entry zeroed, the header left intact, behind the
  ## daemon's back and without telling it. A client cannot do this in a
  ## deployment — the segment is `0640` and daemon-owned — and that is
  ## precisely why it is the control: it produces a state the system must
  ## survive and no well-behaved participant can construct.
  ##
  ## IN PLACE, NOT ``writeFile``: the daemon has this file MAPPED while it
  ## runs. Rewriting it truncates it first, which Windows refuses outright
  ## for a file with a mapped section, and which on POSIX leaves the
  ## daemon's own mapping of the truncated range faulting until the rewrite
  ## lands -- a crash of the publisher, which is not the state under test.
  ## Zeros written over the entries are.
  let size = int(getFileSize(path))
  doAssert size > StatsEntriesOff
  var file = open(path, fmReadWriteExisting)
  defer: file.close()
  file.setFilePos(StatsEntriesOff)
  file.write(newString(size - StatsEntriesOff))

proc reservedByAcquire(memoryArgs: openArray[string]; key: string): uint64 =
  ## What the daemon reserves for a shipped `runquota acquire` with these
  ## memory arguments, as the daemon itself lists it: the leased command is
  ## `runquota leases --json`, so the lease in question is held while it is
  ## listed. 0 when the lease is not in the list, which is echoed.
  const Label = "acquire-stated-memory"
  let (output, code) = execCmdEx(quoteShellCommand(@[cliPath(), "acquire",
    "--cpu", "1000"] & @memoryArgs & @["--label", Label, "--stats-key", key,
    "--", cliPath(), "leases", "--json"]))
  let at = output.find('{')
  if code == 0 and at >= 0:
    for lease in parseJson(output[at .. output.rfind('}')])["leases"]:
      if lease{"label"}.getStr() == Label:
        return uint64(lease["resources"]["memory_bytes"].getBiggestInt())
  echo "  no lease labelled " & Label & " (exit " & $code & "): " & output

suite "stats_table_cache_control":

  test "acquire: a recorded peak raises a stated --mem and never lowers it":
    ## The table and the socket answer the largest RECORDED peak of a key.
    ## A recorded peak can be too low, so it must not take away memory the
    ## caller asked for. Without `--mem` the estimate stands alone, as before.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("stated")
    defer: removeScratchRoot(root)
    var endpointPolicy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    let endpointDir = rendezvousDir(root, endpointPolicy)
    let socketPath = endpointDir / "d.sock"
    let state = hostStateDir(root)
    require fileExists(daemonPath())
    require fileExists(cliPath())
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id",
       "--memory-bytes", $(4096'u64 * MiB),
       "--ambient-sample-interval-millis", "0"])
    try:
      var client = connectDefault()
      completeCorroboratedExecutions(client, CacheKey, ObservedPeakBytes)
      check readStoreGates(client, CacheKey).peakRssBytesMax ==
        ObservedPeakBytes
      # Above the recorded peak: the stated size stands.
      check reservedByAcquire(["--mem", "2GiB"], CacheKey) == 2048'u64 * MiB
      # Below it: the recorded peak raises it.
      check reservedByAcquire(["--mem", "1MiB"], CacheKey) ==
        ObservedPeakBytes
      # Not stated: the recorded peak alone, above and below the default.
      check reservedByAcquire([], CacheKey) == ObservedPeakBytes
      const SmallKey = CacheKey & "-small"
      completeCorroboratedExecutions(client, SmallKey, 64'u64 * MiB)
      check readStoreGates(client, SmallKey).peakRssBytesMax == 64'u64 * MiB
      check reservedByAcquire([], SmallKey) == 64'u64 * MiB
      # No history: the stated size.
      check reservedByAcquire(["--mem", "2GiB"], CacheKey & "-new") ==
        2048'u64 * MiB
      client.close()
    finally:
      daemon.stop()
      delEnv("RUNQUOTA_SOCKET")

  test "EMPTIED: every store gate and every client gate still passes, unchanged":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("empty")
    defer: removeScratchRoot(root)
    var endpointPolicy1: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy1)
    let endpointDir = rendezvousDir(root, endpointPolicy1)
    let socketPath = endpointDir / "d.sock"
    let state = hostStateDir(root)
    require fileExists(daemonPath())
    require fileExists(cliPath())

    putEnv("RUNQUOTA_SOCKET", socketPath)
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id",
       "--ambient-sample-interval-millis", "0"])
    try:
      let tablePath = endpointDir / "stats-table"
      check fileExists(tablePath)

      var client = connectDefault()
      completeCorroboratedExecutions(client, CacheKey, ObservedPeakBytes)
      # These real store queries settle the queued observation before the
      # resident/emptied comparison. The publication suite separately tests
      # automatic publication without a setup query.
      let storeBefore = readStoreGates(client, CacheKey)
      # ...and this settles the PUBLICATIONS: no publication the three
      # finishes asked for may still be on its way into the table when it is
      # emptied below (`publicationsSettled`).
      require publicationsSettled(client, CorroboratingRuns, 10_000)

      # A matching slot is resident only when it carries a known estimate.
      var table = openPublishedTable()
      var estimate: PublishedEstimate
      var resident = false
      for _ in 0 ..< 400:
        table.close()
        table = openPublishedTable()
        if table.available and
            table.lookupEstimate(CacheKey, estimate) == stlHit and
            estimate.knowledge == statsTableKnown:
          resident = true
          break
        sleep(25)
      table.close()
      check resident

      # ---------------------------------------------------------------
      # STATE 1: RESIDENT.
      # ---------------------------------------------------------------
      let clientBefore = readClientGate(client, CacheKey)
      let cliBefore = execProcess(cliPath(),
        args = ["acquire", "--cpu", "1000", "--mem", "1MiB",
                "--stats-key", CacheKey],
        env = nil, options = {poStdErrToStdOut})
      echo "  resident: " & $clientBefore.source & " " &
        $clientBefore.memoryBytes

      # THE FIXTURE MUST BE REAL. Every clause below compares two states, and
      # comparing two vacuous states is the easiest way to pass a control
      # like this without testing anything.
      check storeBefore.distributionKnown
      check storeBefore.peakRssBytesMax == ObservedPeakBytes
      check storeBefore.sampleCount >= 1'u64
      check storeBefore.profileCarried
      check storeBefore.executionsSeen >= 1
      check storeBefore.rankingSeen >= 1
      check storeBefore.coldStartUnknown
      # The learned fallback really is in play, so comparing it later is not
      # comparing two defaults: 512 MiB observed becomes 640 MiB learned.
      check storeBefore.bareLeaseMemoryBytes > 1'u64 * MiB
      check clientBefore.source == esTable
      check clientBefore.memoryBytes == ObservedPeakBytes
      check clientBefore.leaseMemoryBytes == ObservedPeakBytes
      check cliBefore.contains("granted")

      # ---------------------------------------------------------------
      # STATE 2: EMPTIED.
      # ---------------------------------------------------------------
      emptyTheTable(tablePath)
      var afterEmpty = openPublishedTable()
      var gone: PublishedEstimate
      check afterEmpty.available
      check afterEmpty.lookupEstimate(CacheKey, gone) == stlAbsent
      afterEmpty.close()

      let storeAfter = readStoreGates(client, CacheKey)
      let clientAfter = readClientGate(client, CacheKey)
      let cliAfter = execProcess(cliPath(),
        args = ["acquire", "--cpu", "1000", "--mem", "1MiB",
                "--stats-key", CacheKey],
        env = nil, options = {poStdErrToStdOut})
      echo "  emptied:  " & $clientAfter.source & " " &
        $clientAfter.memoryBytes

      # EVERY STORE GATE, UNCHANGED. Field by field rather than "still
      # answers something": a daemon that had started consulting its own
      # published table would answer differently here, and a coarse check
      # would not see it.
      check storeAfter.distributionKnown == storeBefore.distributionKnown
      check storeAfter.peakRssBytesMax == storeBefore.peakRssBytesMax
      check storeAfter.sampleCount == storeBefore.sampleCount
      check storeAfter.profileCarried == storeBefore.profileCarried
      check storeAfter.executionsSeen >= storeBefore.executionsSeen
      check storeAfter.rankingSeen == storeBefore.rankingSeen
      check storeAfter.coldStartUnknown == storeBefore.coldStartUnknown
      check storeAfter.bareLeaseMemoryBytes == storeBefore.bareLeaseMemoryBytes

      # EVERY CLIENT GATE, UNCHANGED IN THE ANSWER...
      check clientAfter.memoryBytes == clientBefore.memoryBytes
      check clientAfter.leaseMemoryBytes == clientBefore.leaseMemoryBytes
      check cliAfter.contains("granted")
      # ...AND CHANGED IN THE SOURCE, which is what says the fast path was
      # really the thing that went away rather than something the client had
      # never used.
      check clientAfter.source == esSocket
      check clientAfter.source != clientBefore.source

      client.close()
    finally:
      daemon.stop()
      delEnv("RUNQUOTA_SOCKET")

  test "OFF: a daemon that never publishes answers exactly the same":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    ## "Skipped in a degraded mode without any correctness argument at all"
    ## is one of the things being a cache is supposed to buy, and an option
    ## nobody can exercise is a claim rather than a property.
    let root = scratchRoot("off")
    defer: removeScratchRoot(root)
    var endpointPolicy2: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy2)
    let endpointDir = rendezvousDir(root, endpointPolicy2)
    let socketPath = endpointDir / "d.sock"
    let state = hostStateDir(root)
    require fileExists(daemonPath())

    putEnv("RUNQUOTA_SOCKET", socketPath)
    putEnv("RUNQUOTA_STATS_TABLE", "off")
    var daemon = startDaemon(socketPath,
      ["--host-identity-file", state / "host-id",
       "--ambient-sample-interval-millis", "0"])
    try:
      # NOTHING WAS PUBLISHED AT ALL: there is no segment to read.
      check not fileExists(endpointDir / "stats-table")

      var client = connectDefault()
      completeCorroboratedExecutions(client, CacheKey, ObservedPeakBytes)

      let storeGates = readStoreGates(client, CacheKey)
      let clientGate = readClientGate(client, CacheKey)
      echo "  off:      " & $clientGate.source & " " & $clientGate.memoryBytes

      check storeGates.distributionKnown
      check storeGates.peakRssBytesMax == ObservedPeakBytes
      check storeGates.sampleCount >= 1'u64
      check storeGates.profileCarried
      check storeGates.executionsSeen >= 1
      check storeGates.rankingSeen >= 1
      check storeGates.coldStartUnknown
      check storeGates.bareLeaseMemoryBytes > 1'u64 * MiB

      check clientGate.source == esSocket
      check clientGate.memoryBytes == ObservedPeakBytes
      check clientGate.leaseMemoryBytes == ObservedPeakBytes

      client.close()
    finally:
      daemon.stop()
      delEnv("RUNQUOTA_STATS_TABLE")
      delEnv("RUNQUOTA_SOCKET")
