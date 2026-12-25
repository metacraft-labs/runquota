## Driving SIZED sub-leases (`SubLeaseSizedBit`) against a real `runquotad`,
## as a build engine does: many requests outstanding on one session, each
## granted action a real process, and what every lease holds read back from
## the daemon's own `leases` answer rather than from the client.
##
## No mocks: the built `runquotad`, a real socket, the client library.

when defined(posix):
  import std/[json, os, osproc, strutils, tables]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import private_daemon_fixture

  export private_daemon_fixture

  const
    MiB* = 1024'u64 * 1024'u64
    GiB* = 1024'u64 * MiB

  type
    Ask* = object
      ## One sub-lease request and the last decision about it.
      candidateId*: uint64
      label*: string
      lease*: RunQuotaLease
      granted*, denied*: bool
      diagnostic*: Diagnostic
        ## Of the last decision: why it waits, or what came with the grant.

    SizedDaemon* = object
      root*, socket*: string
      process*: Process

  var nextCandidate = 1_000_000'u64
    ## Above the ids the client library derives from its request counter.
  var decided = initTable[uint64, OfferedLease]()
    ## Decisions read by a poll for one request that belong to another: a
    ## `GrantNext` answers for the whole session.

  proc useEndpoint*(socket: string) =
    ## Point this process's client library at `socket`, as the private
    ## fixture's environment does for a child. An inherited session group
    ## or parent lease names state of another daemon.
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)
    for key in ["RUNQUOTA_SESSION", "RUNQUOTA_CLASS",
        "RUNQUOTA_PARENT_LEASE"]:
      delEnv(key)

  proc startSizedDaemon*(prefix: string): SizedDaemon =
    ## 8 CPUs and 32 GiB: no case below is held back by the host budget.
    result.root = scratchDir(prefix)
    result.socket = result.root / "d.sock"
    result.process = launchOwned(result.root, result.socket,
      privateEnv(result.socket), daemonArgs(result.root, result.socket,
        ["--cpu-milli", "8000", "--memory-bytes", $(32'u64 * GiB)]))
    useEndpoint(result.socket)

  proc stop*(daemon: SizedDaemon) =
    stopOwned(daemon.process)
    removeDir(daemon.root)

  proc statedParent*(session: var RunQuotaSession; memory: uint64;
                     cpuMilli = 4000'u32): RunQuotaLease =
    ## A host lease whose memory its caller stated.
    session.requestLease(resourceRequest("parent", milliCpu(cpuMilli),
      bytes(memory)))

  proc take(ask: var Ask; decision: OfferedLease) =
    ask.diagnostic = decision.diagnostic
    if decision.queued: return
    if decision.lease.active:
      ask.lease = decision.lease
      ask.granted = true
    else:
      ask.denied = true

  proc askFor*(session: var RunQuotaSession; parent: ParentLeaseRef;
               label: string; memory: uint64; minMilli = 1000'u32;
               prefMilli = 0'u32; key = ""; sized = true;
               clampable = false): Ask =
    ## One request, answered at once: granted, denied or queued.
    ## `prefMilli` 0 means the minimum.
    inc nextCandidate
    result = Ask(candidateId: nextCandidate, label: label)
    for decision in session.offerSubLease(parent, result.candidateId, label,
        key, milliCpu(minMilli), milliCpu(max(minMilli, prefMilli)),
        bytes(memory), memoryClampable = clampable, memorySized = sized):
      if decision.clientCandidateId == result.candidateId:
        result.take(decision)

  proc poll*(session: var RunQuotaSession; ask: var Ask) =
    ## One `GrantNext`; what it, or an earlier one, decided about `ask`.
    for decision in session.pollNextGrant():
      if not decision.queued:
        decided[decision.clientCandidateId] = decision
    var decision: OfferedLease
    if decided.pop(ask.candidateId, decision):
      ask.take(decision)

  proc awaitGrant*(session: var RunQuotaSession; ask: var Ask;
                   budgetMillis = 60_000): bool =
    ## Bounded, so a request that is never granted fails the case.
    var waited = 0
    while not ask.granted and not ask.denied and waited < budgetMillis:
      session.poll(ask)
      if not ask.granted:
        sleep(20)
        waited += 20
    ask.granted

  proc act*(ask: var Ask; root: string; peak = 0'u64) =
    ## Run the action a granted request is for: a real process that writes
    ## its label to `root/ran`, reported to the daemon from start to end.
    ## `peak` is the memory it reports.
    prerequisite ask.granted, ask.label & " was not granted"
    ask.lease.markStarting()
    let child = startProcess("/bin/sh", args = ["-c",
      "echo \"$1\" >> \"$2\"", "sh", ask.label, root / "ran"])
    ask.lease.markRunning(childProcessId = uint64(child.processID))
    let code = child.waitForExit(30_000)
    child.close()
    prerequisite code == 0, ask.label & " exited " & $code
    ask.lease.finish(outcome = succeeded(), peakMemoryBytes = peak,
      processCount = 1'u32)
    ask.lease.release()

  proc ran*(root: string): seq[string] =
    ## The labels of the actions that ran, in order.
    if fileExists(root / "ran"): readFile(root / "ran").splitLines()[0 .. ^2]
    else: @[]

  proc teachPeaks*(session: var RunQuotaSession; key: string;
                   peaks: openArray[uint64]) =
    ## Successful finishes of `key`, each reporting one of `peaks`: what the
    ## daemon learns the command's memory from.
    for peak in peaks:
      var request = resourceRequest("teach", milliCpu(100), bytes(MiB))
      request.commandStatsId = key
      var lease = session.requestLease(request)
      lease.markStarting()
      lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
      lease.finish(outcome = succeeded(), peakMemoryBytes = peak,
        processCount = 1'u32)
      lease.release()

  proc leaseRow*(client: var RunQuotaClient; id: LeaseId): JsonNode =
    ## The daemon's own row of a lease, or nil.
    for lease in parseJson(client.inspectionJson("leases"))["leases"]:
      if lease["id"].getBiggestInt() == int64(id.value): return lease
    nil

  proc rowOf*(client: var RunQuotaClient; label: string): JsonNode =
    ## The row of the one lease labelled `label`, queued ones included.
    for lease in parseJson(client.inspectionJson("leases"))["leases"]:
      if lease["label"].getStr() == label: return lease
    nil

  proc holders*(client: var RunQuotaClient): seq[string] =
    ## The labels of the sub-leases that hold something of a parent now.
    for lease in parseJson(client.inspectionJson("leases"))["leases"]:
      if lease["parent_lease_id"].getBiggestInt() != 0 and
          lease["state"].getStr() in ["granted", "starting", "running"]:
        result.add(lease["label"].getStr())

  proc hostLeases*(client: var RunQuotaClient): int =
    ## Leases that are not sub-leases: what the host ledger holds.
    for lease in parseJson(client.inspectionJson("leases"))["leases"]:
      if lease["parent_lease_id"].getBiggestInt() == 0: inc result

  proc memoryHeld*(row: JsonNode): uint64 =
    uint64(row["resources"]["memory_bytes"].getBiggestInt())
