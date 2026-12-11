## The published aggregate is a FOLD: the daemon reads a key's history from
## the store once, not at every publication.
##
## THE DEFECT THIS EXISTS FOR. Every finish dirties its stats key, and the
## publisher used to compute the key's published figures with
## ``estimateFor``, which reads, parses and sorts EVERY execution row of the
## key. A publication therefore cost time in proportion to the key's
## history, so capture cost more with every build: measured with 64
## single-key launches per round, the capturing daemon's extra CPU per round
## grew roughly fivefold over 24 rounds, and the publisher was 11% of that
## daemon's CPU after about 1000 rows. That is most of why capture failed
## the measurement overhead gate.
##
## WHY COUNTERS AND NOT A TIME BOUND. The cost is CPU on a background
## thread; a bound on it would pass or fail with the host's load. What
## distinguishes the two designs exactly is how often the store is read:
## once per key (and again only after retention or a merge), against once
## per publication. The daemon reports it (``aggregate_publication``
## ``fold_seeds``), and the clauses below hold it to EQUALITY with the
## number of keys, so both a regression to re-reading (one seed per
## publication) and bypassing the fold altogether (no seed at all) fail.
##
## THE FIGURES MUST NOT CHANGE. The fold is a faster way of computing the
## figures ``estimateFor`` answers, not a different definition, so every
## clause also checks the published count and peak against the socket's
## answer for the same key, including after a restart, where the new
## daemon's fold is seeded from the rows the old one wrote.
##
## NO MOCKS. The real ``runquotad`` from ``build/bin``, a real socket, a
## real store file, the shipped client library and the published segment.
##
## THE HOST DOES NOT DECIDE ADMISSION. What is measured is publication, so
## nothing about the host may decide whether a lease is granted. The daemon's
## CPU pressure input is pinned at zero (``pinnedCpuPressureArgs``), and its
## memory is taken out of admission the same way. It runs with a host file
## that sets no memory floor and no warning or critical level, so the fit rule
## holds no request, and with no memory pressure source. These are the
## daemon's supported configuration, not stand-ins. The case once failed on a
## desktop Mac with about 2.7 GiB available against the default 2 GiB floor:
## its leases waited on host memory while nothing it measures was wrong. A
## named memory prerequisite would only have renamed that failure. Linux
## could point the daemon at a procfs root of the test's own, but macOS reads
## ``host_statistics64``, so the host file is the lever on every platform.

import private_broker_owner
import std/[json, os, osproc, times, unittest]

from runquota_ipc import endpointDirectoryPermissions, defaultStatsTablePath,
  unixEndpoint
import runquota_client
import runquota_core
import runquota_protocol
import runquota_stats_table
import daemon_binary
import scratch_root
import daemon_endpoint
import pinned_cpu_pressure

const
  MiB = 1024'u64 * 1024'u64
  BusyKey = "rqe-m22-fold-busy-key"
  OtherKey = "rqe-m22-fold-other-key"
  FirstDaemonFinishes = 40
    ## Enough publications (each finish is made its own, see
    ## `finishAndAwaitPublication`) that "one store read per publication"
    ## and "one per key" cannot be confused.
  SecondDaemonFinishes = 5
  OtherKeyFinishes = 3
  LargestPeakIndex = 17
    ## The finish whose peak is the largest, placed mid-run so a fold that
    ## kept only the first or the last row's peak publishes the wrong one.

proc scratchRoot(name: string): string =
  # Short on purpose: `Sockaddr_un_path_length` is 92 on macOS.
  result = getTempDir() / ("rq-f-" & $getCurrentProcessId() & "-" & name)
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

type DaemonHandle = object
  process: Process

proc startDaemon(socketPath, stateDir: string): DaemonHandle =
  ## Capture on (it is off by default); the store is named explicitly so the
  ## second daemon reads exactly the rows the first one wrote, and so no
  ## run of this test touches a store outside its scratch directory.
  # The CPU pressure input is pinned at zero, as in every test that starts
  # a daemon: this one measures what a publication reads, and the host's
  # real load must not decide whether a lease is admitted on time.
  # The host's memory is taken out of admission for the same reason (see
  # "THE HOST DOES NOT DECIDE ADMISSION" above).
  createDir(stateDir)
  let hostConfig = stateDir / "host.toml"
  writeFile(hostConfig, "schema = \"runquota.host-config.v1\"\n" &
    "[memory]\nfloor_bytes = 0\nwarning = \"100\"\ncritical = \"100\"\n")
  let process = startProcess(daemonPath(),
    args = @["--socket", socketPath,
             "--host-config", hostConfig,
             "--memory-pressure-source", "unavailable",
             "--host-identity-file", stateDir / "host-id",
             "--observation-db", stateDir / "observations.sqlite3",
             "--estimate-db", stateDir / "estimates.sqlite3",
             "--measurement", "capture=on",
             "--ambient-sample-interval-millis", "0"] &
      pinnedCpuPressureArgs(stateDir),
    options = {poStdErrToStdOut})
  for _ in 0 ..< 400:
    if endpointIsBound(socketPath): break
    sleep(25)
  discard readRequiredStartupLines(process, 3,
    "t_publication_folds_instead_of_rereading")
  DaemonHandle(process: process)

proc stop(handle: var DaemonHandle) =
  if handle.process.running:
    handle.process.terminate()
    discard handle.process.waitForExit(5000)
  if handle.process.running:
    handle.process.kill()
    discard handle.process.waitForExit(5000)
  handle.process.close()

proc peakFor(index: int): uint64 =
  if index == LargestPeakIndex: 900'u64 * MiB
  else: uint64(10 + index mod 7) * MiB

proc completeOneExecution(client: var RunQuotaClient; statsKey: string;
                          peakBytes: uint64) =
  var session = client.registerSession("rqe-m22-fold", "0.1.0")
  var request = resourceRequest(statsKey, milliCpu(100), bytes(64'u64 * MiB))
  request.commandStatsId = statsKey
  var lease = session.requestLease(request)
  doAssert lease.active
  lease.markStarting()
  lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
  lease.finish(outcome = succeeded(), peakMemoryBytes = peakBytes,
    processCount = 1'u32, majorPageFaults = 0'u64)
  lease.release()
  session.closeSession()

proc waitForCount(path, statsKey: string; count: uint64; timeoutMs: int;
                  estimate: var PublishedEstimate): bool =
  ## Until the table holds ``count`` samples for the key: the publisher is
  ## asynchronous, and the clauses are about what it published once it had
  ## caught up, not about how quickly.
  let deadline = epochTime() + float(timeoutMs) / 1000.0
  while epochTime() < deadline:
    var table = openStatsTable(path)
    if table.available and
        table.lookupEstimate(statsKey, estimate) == stlHit and
        estimate.sampleCount == count:
      table.close()
      return true
    table.close()
    sleep(25)
  checkpoint "published " & statsKey & ": sampleCount " &
    $estimate.sampleCount & ", wanted " & $count
  false

proc socketFigures(client: var RunQuotaClient; statsKey: string):
    tuple[samples, peak: uint64] =
  ## THE ANSWER OF RECORD: what the socket says about the same key.
  let answer = client.queryStats(statsSubjectDistribution, statsKey = statsKey)
  for entry in answer.distributions:
    if entry.knowledge == statsKnowledgeWireKnown:
      return (samples: uint64(entry.sampleCount), peak: entry.peakRssBytesMax)
  (samples: 0'u64, peak: 0'u64)

proc publication(client: var RunQuotaClient): JsonNode =
  parseJson(client.inspectionJson("observations"))["observations"][
    "aggregate_publication"]

proc finishAndAwaitPublication(client: var RunQuotaClient; statsKey: string;
                               peakBytes: uint64) =
  ## ONE PUBLICATION PER FINISH. The publisher coalesces the keys dirtied
  ## within one 25 ms pass, so finishes sent back to back publish once
  ## (measured on runquota `agents` @ `d436958`: 40 finishes, 1
  ## publication), and "one store read per key" would then be true of the
  ## old design too. Waiting for the daemon's own count to move after each
  ## finish makes every finish its own publication, whatever the host's
  ## speed. `inspectionJson` does not flush the writer, so reading the
  ## count does not change it.
  let before = publication(client)["published"].getInt()
  completeOneExecution(client, statsKey, peakBytes)
  let deadline = epochTime() + 10.0
  while publication(client)["published"].getInt() <= before:
    # A publisher that stopped publishing is a failure here, not a wait
    # that quietly runs out and lets the next finish coalesce. The failure
    # carries the daemon's whole `observations` subject: whether the
    # finish dirtied the key at all (`requested`, `coalesced`, `dropped`;
    # nothing is dirtied once `capture_enabled` is off) or was dirtied and
    # never published, and the store's status and last write error.
    if epochTime() >= deadline:
      doAssert false,
        "no publication within 10 s of a finish (published stayed " &
          $before & "); observations: " &
          client.inspectionJson("observations")
    sleep(5)

suite "publication folds instead of re-reading":

  test "one store read per key, the socket's figures, across a restart":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("fold")
    defer: removeScratchRoot(root)
    var endpointPolicy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    let endpointDir = rendezvousDir(root, endpointPolicy)
    let socketPath = endpointDir / "d.sock"
    let state = hostStateDir(root)
    require fileExists(daemonPath())
    putEnv("RUNQUOTA_SOCKET", socketPath)
    let tablePath = defaultStatsTablePath(unixEndpoint(socketPath))

    var daemon = startDaemon(socketPath, state)
    try:
      var client = connectDefault()
      for i in 0 ..< FirstDaemonFinishes:
        finishAndAwaitPublication(client, BusyKey, peakFor(i))
      var published: PublishedEstimate
      require waitForCount(tablePath, BusyKey, uint64(FirstDaemonFinishes),
        10_000, published)
      let first = publication(client)
      checkpoint "first daemon: " & $first
      # ONE PUBLICATION PER FINISH, so the next clause is not vacuously
      # true.
      check first["published"].getInt() >= FirstDaemonFinishes
      # ONE READ OF THE STORE FOR ONE KEY, however many publications.
      check first["fold_seeds"].getInt() == 1
      check first["fold_seed_failures"].getInt() == 0
      let overSocket = socketFigures(client, BusyKey)
      check overSocket.samples == uint64(FirstDaemonFinishes)
      check overSocket.peak == peakFor(LargestPeakIndex)
      check published.sampleCount == overSocket.samples
      check published.memoryBytes == overSocket.peak

      # A SECOND KEY IS A SECOND READ, and only one.
      for i in 0 ..< OtherKeyFinishes:
        completeOneExecution(client, OtherKey, peakFor(i))
      var other: PublishedEstimate
      require waitForCount(tablePath, OtherKey, uint64(OtherKeyFinishes),
        10_000, other)
      check publication(client)["fold_seeds"].getInt() == 2
      check other.memoryBytes == socketFigures(client, OtherKey).peak
      client.close()
    finally:
      daemon.stop()

    # A NEW DAEMON ON THE SAME STORE seeds its fold from the rows the first
    # one wrote, so its first publication already counts them.
    daemon = startDaemon(socketPath, state)
    try:
      var client = connectDefault()
      for i in 0 ..< SecondDaemonFinishes:
        finishAndAwaitPublication(client, BusyKey, peakFor(i))
      let total = uint64(FirstDaemonFinishes + SecondDaemonFinishes)
      var published: PublishedEstimate
      require waitForCount(tablePath, BusyKey, total, 10_000, published)
      let second = publication(client)
      checkpoint "second daemon: " & $second
      check second["published"].getInt() >= SecondDaemonFinishes
      check second["fold_seeds"].getInt() == 1
      let overSocket = socketFigures(client, BusyKey)
      check overSocket.samples == total
      check published.sampleCount == overSocket.samples
      check published.memoryBytes == overSocket.peak
      check published.memoryBytes == peakFor(LargestPeakIndex)
      client.close()
    finally:
      daemon.stop()
