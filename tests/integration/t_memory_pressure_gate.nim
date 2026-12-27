## The memory-pressure gate (Linux PSI memory `full` avg10 as an admission
## input), against a real private `runquotad`.
##
## Before it, a host could stall on memory -- every task waiting on reclaim
## for minutes while `MemAvailable` still showed plenty free -- and the
## daemon kept granting: the memory-heavy fit rule asks what is free, not
## whether the host is already stalling.
##
## WHAT IS GUARDED, each with the mutation that turns it red:
##
## 1. OFF BY DEFAULT: without the `memory-pressure` measurement a pinned
##    figure far above high holds nothing, nothing is read, and `status
##    --json` has `memory_pressure_gate: null` and the text no gate line.
##    Mutation: the measurement on by default, or the signal read
##    regardless of it.
## 2. ABOVE HIGH IT CLOSES AND HOLDS AN ORDINARY REQUEST, with the wait
##    lines word for word (`waiting on memory pressure (full 80% > 40%)`,
##    and `... (next request in NNs)` for the oldest); a release goes on;
##    below low, once closed for `memory-pressure-min-hold`, it opens and
##    the oldest request is granted first. The file's `some` line is 0
##    throughout. Mutations: the gate reading `some` (it never closes);
##    min-hold ignored (the request is granted well before it).
## 3. A SUB-LEASE OF A RUNNING LEASE IS GRANTED WHILE IT IS CLOSED.
##    Mutation: sub-leases held.
## 4. THE OPENING WINDOW: two fitting requests, the second waits with
##    `waiting on memory pressure (opened NNs ago: one grant per 2s)` until
##    the step has passed; after the window, everything that fits is
##    granted at once. Mutation: the opening window ignored.
## 5. NO FILE, OR A FILE WITHOUT A `full` LINE: nothing is held, the
##    status says `available: false` and `memory_pressure_gate: unavailable`,
##    and the daemon says so once. Mutations: holding on an unavailable
##    reading; logging it on every read.
## 6. THE STATUS: `status --json`'s `memory_pressure_gate` member
##    (`available`, `full_avg10`, `closed`, `since_unix_millis`, `high`,
##    `low`) and the text's `memory_pressure_gate:` line, open and closed;
##    the older `memory_pressure: {...}` line (the host memory inspection)
##    is still printed, unchanged. Mutations: a member missing or misnamed;
##    the gate line printed under the older label.
##
## The max hold, the class-reserved pass and the starvation rule beside the
## gate are `libs/runquota_daemon/tests/t_memory_pressure_admission`, where
## the decided times can pass without waiting for them.
##
## NO MOCKS: the built `runquotad` and `runquota`, a real socket, the real
## client library. The one substitution is the memory signal, which the
## daemon reads from a file this test writes (`--memory-psi-file`, in
## `/proc/pressure/memory`'s format): a test of the gate cannot depend on
## the shared host's own memory. The gate's times are host-file keys kept
## to seconds.

when defined(linux):
  import std/[json, monotimes, os, osproc, strutils, times, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import daemon_binary
  import private_daemon_fixture

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    BudgetMilli = 8000
    MinHoldMillis = 2000
    OpenStepMillis = 2000
    ClosedLine = "waiting on memory pressure (full 80% > 40%)"
    NextPrefix = "waiting on memory pressure (next request in "
    OpenedPrefix = "waiting on memory pressure (opened "
    OpenedSuffix = "s ago: one grant per 2s)"
    GateKeys = "memory-pressure-min-hold = \"2s\"\n" &
      "memory-pressure-open-step = \"2s\"\n" &
      "memory-pressure-max-hold = \"600s\"\n"

  proc writePsi(root: string; some, full: float64) =
    ## The memory signal, both lines, through a rename so the daemon never
    ## reads half a file.
    let path = root / "memory-pressure"
    writeFile(path & ".tmp", "some avg10=" & formatFloat(some, ffDecimal, 2) &
      " avg60=0.00 avg300=0.00 total=0\n" &
      "full avg10=" & formatFloat(full, ffDecimal, 2) &
      " avg60=0.00 avg300=0.00 total=0\n")
    moveFile(path & ".tmp", path)

  proc startDaemon(root, socket: string; measured: bool;
                   keys = GateKeys): Process =
    writeFile(root / "host.toml", "schema = \"runquota.host-config.v1\"\n" &
      "[admission]\n" & keys)
    var extra = @["--cpu-milli", $BudgetMilli,
      "--memory-bytes", $(64'u64 * GiB)]
    if measured:
      extra.add(["--measurement", "memory-pressure=on"])
    launchOwned(root, socket, privateEnv(socket),
      daemonArgs(root, socket, extra))

  proc useDaemon(socket: string) =
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)
    delEnv("RUNQUOTA_SESSION")
    delEnv("RUNQUOTA_SESSION_PRIORITY")
    delEnv("RUNQUOTA_PARENT_LEASE")

  proc request(cpuMilli: uint32): ResourceRequest =
    resourceRequest("mem", milliCpu(cpuMilli), bytes(GiB))

  proc offerOne(session: var RunQuotaSession;
                request: ResourceRequest): OfferedLease =
    let offered = session.offerCandidates([toCandidate(1'u64, request)])
    doAssert offered.len == 1
    offered[0]

  proc nextGrant(session: var RunQuotaSession; millis: int): RunQuotaLease =
    let deadline = getMonoTime() + initDuration(milliseconds = millis)
    while getMonoTime() < deadline:
      for grant in session.pollNextGrant():
        if not grant.queued and grant.lease.active:
          return grant.lease
      sleep(20)

  proc status(client: var RunQuotaClient): JsonNode =
    parseJson(client.inspectionJson("status"))

  proc leaseRow(client: var RunQuotaClient; id: LeaseId): JsonNode =
    for row in parseJson(client.inspectionJson("leases"))["leases"]:
      if row["id"].getBiggestInt() == BiggestInt(id.value):
        return row
    newJNull()

  proc waitLine(client: var RunQuotaClient; id: LeaseId): string =
    client.leaseRow(id)["diagnostic"]["message"].getStr()

  proc statusLines(socket: string): seq[string] =
    ## `runquota status`, the text form, line by line.
    cli(privateEnv(socket), ["status"]).output.splitLines()

  proc gateLines(lines: openArray[string]): seq[string] =
    ## The gate's own lines: those with the label that are not the older
    ## JSON line of the host memory inspection.
    for line in lines:
      if line.startsWith("memory_pressure_gate: "):
        result.add(line)

  proc unixMillisNow(): int64 =
    int64(epochTime() * 1000.0)

  proc settle() =
    ## Past the read interval (500 ms), so the next pass reads the file.
    sleep(600)

  suite "the memory-pressure gate":
    test "off by default: a high pinned figure holds nothing":
      let root = scratchDir("rqmemoff")
      let socket = root / "d.sock"
      writePsi(root, 0.0, 95.0)
      var daemon = startDaemon(root, socket, measured = false)
      defer: stopOwned(daemon)
      useDaemon(socket)
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("mem-off", "1")
      # `requestLease` cannot wait: a held request would be refused.
      var first = session.requestLease(request(1000))
      var second = session.requestLease(request(1000))
      check first.active
      check second.active
      check client.status()["memory_pressure_gate"].kind == JNull
      check gateLines(statusLines(socket)).len == 0
      second.release()
      first.release()
      session.closeSession()

    test "above high it closes; releases go on; below low after min-hold, open":
      let root = scratchDir("rqmemgate")
      let socket = root / "d.sock"
      writePsi(root, 0.0, 0.0)
      var daemon = startDaemon(root, socket, measured = true)
      defer: stopOwned(daemon)
      useDaemon(socket)
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("mem-gate", "1")
      var running = session.requestLease(request(1000))
      check running.active
      # `some` stays 0: only a gate that reads `full` closes.
      writePsi(root, 0.0, 80.0)
      settle()
      let start = getMonoTime()
      let first = session.offerOne(request(1000))
      check first.queued
      let second = session.offerOne(request(1000))
      check second.queued
      let oldestLine = client.waitLine(first.lease.id)
      checkpoint oldestLine
      check oldestLine.startsWith(NextPrefix)
      check oldestLine.endsWith("s)")
      check client.waitLine(second.lease.id) == ClosedLine
      check client.status()["memory_pressure_gate"]["closed"].getBool()
      # A release goes on while the gate is closed.
      running.release()
      check client.leaseRow(first.lease.id)["state"].getStr() == "queued"
      check client.leaseRow(second.lease.id)["state"].getStr() == "queued"
      # Below low at once: the gate still waits for its smallest closed
      # time, then the oldest request goes first.
      writePsi(root, 0.0, 5.0)
      var opened = session.nextGrant(MinHoldMillis + 4000)
      let waited = (getMonoTime() - start).inMilliseconds
      checkpoint "granted after " & $waited & " ms"
      check opened.active
      check opened.id.value == first.lease.id.value
      check waited >= MinHoldMillis - 100
      var next = session.nextGrant(OpenStepMillis + 4000)
      check next.active
      check next.id.value == second.lease.id.value
      check not client.status()["memory_pressure_gate"]["closed"].getBool()
      if next.active: next.release()
      if opened.active: opened.release()
      session.closeSession()

    test "a sub-lease of a running lease is granted while it is closed":
      let root = scratchDir("rqmemsub")
      let socket = root / "d.sock"
      writePsi(root, 0.0, 0.0)
      var daemon = startDaemon(root, socket, measured = true)
      defer: stopOwned(daemon)
      useDaemon(socket)
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("mem-sub", "1")
      var parent = session.requestLease(request(4000))
      check parent.active
      writePsi(root, 0.0, 80.0)
      settle()
      # A new top-level request: its pass reads the signal and is held.
      var held = session.offerOne(request(1000))
      check held.queued
      check client.status()["memory_pressure_gate"]["closed"].getBool()
      var granted = false
      try:
        var sub = session.requestSubLeaseWaiting(parent.parentLeaseReference(),
          "sub", "", milliCpu(1000), milliCpu(1000), bytes(0'u64),
          pollMillis = 20, maxPolls = 100)
        granted = sub.active
        sub.release()
      except RunQuotaClientError:
        checkpoint "sub-lease not granted: " & client.lastDiagnostic.message
      check granted
      check client.leaseRow(held.lease.id)["state"].getStr() == "queued"
      # The held request is still queued: it is withdrawn (released) before
      # the session closes, which the daemon refuses while the session owns
      # a lease that has not finished.
      held.lease.release()
      parent.release()
      session.closeSession()

    test "after opening, one grant per step, then all that fit":
      let root = scratchDir("rqmemopen")
      let socket = root / "d.sock"
      writePsi(root, 0.0, 0.0)
      var daemon = startDaemon(root, socket, measured = true)
      defer: stopOwned(daemon)
      useDaemon(socket)
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("mem-open", "1")
      writePsi(root, 0.0, 80.0)
      settle()
      let a = session.offerOne(request(1000))
      let b = session.offerOne(request(1000))
      check a.queued
      check b.queued
      writePsi(root, 0.0, 5.0)
      var first = session.nextGrant(MinHoldMillis + 4000)
      check first.active
      check first.id.value == a.lease.id.value
      let line = client.waitLine(b.lease.id)
      checkpoint line
      check line.startsWith(OpenedPrefix)
      check line.endsWith(OpenedSuffix)
      # Not within half a step of the first grant ...
      var early = session.nextGrant(OpenStepMillis div 2)
      check not early.active
      # ... but once the step has passed.
      var second = session.nextGrant(OpenStepMillis + 3000)
      check second.active
      check second.id.value == b.lease.id.value
      # Past the window (min-hold after the opening), everything that fits,
      # at once: `requestLease` cannot wait.
      sleep(500)
      var c = session.requestLease(request(1000))
      var d = session.requestLease(request(1000))
      check c.active
      check d.active
      d.release()
      c.release()
      if second.active: second.release()
      if first.active: first.release()
      session.closeSession()

    test "no reading: nothing held, status unavailable, the log says it once":
      let root = scratchDir("rqmemnone")
      let socket = root / "d.sock"
      # No `root/memory-pressure` at all.
      var daemon = startDaemon(root, socket, measured = true)
      var stopped = false
      defer:
        if not stopped: stopOwned(daemon)
      useDaemon(socket)
      var client = connectDefault()
      var session = client.registerSession("mem-none", "1")
      var first = session.requestLease(request(1000))
      check first.active
      let gate = client.status()["memory_pressure_gate"]
      check not gate["available"].getBool()
      check gate["full_avg10"].kind == JNull
      check not gate["closed"].getBool()
      check gateLines(statusLines(socket)) ==
        @["memory_pressure_gate: unavailable"]
      # A file the parser cannot read a `full` figure from: the same.
      writeFile(root / "memory-pressure",
        "some avg10=90.00 avg60=0.00 avg300=0.00 total=0\n")
      settle()
      var second = session.requestLease(request(1000))
      check second.active
      settle()
      var third = session.requestLease(request(1000))
      check third.active
      check not client.status()["memory_pressure_gate"]["available"].getBool()
      third.release()
      second.release()
      first.release()
      session.closeSession()
      client.close()
      daemon.terminate()
      discard daemon.waitForExit(10_000)
      let log = daemon.output()
      daemon.close()
      stopped = true
      checkpoint log
      check log.count("memory pressure is unavailable") == 1

    test "the status member and line, open and closed":
      let root = scratchDir("rqmemstat")
      let socket = root / "d.sock"
      writePsi(root, 0.0, 0.0)
      let beforeStart = unixMillisNow()
      var daemon = startDaemon(root, socket, measured = true)
      defer: stopOwned(daemon)
      let afterStart = unixMillisNow()
      useDaemon(socket)
      var client = connectDefault()
      defer: client.close()
      var gate = client.status()["memory_pressure_gate"]
      check gate["available"].getBool()
      check gate["full_avg10"].getFloat() == 0.0
      check not gate["closed"].getBool()
      check gate["high"].getFloat() == 40.0
      check gate["low"].getFloat() == 15.0
      # Open since the first reading, taken at start.
      check gate["since_unix_millis"].getBiggestInt() >= beforeStart
      check gate["since_unix_millis"].getBiggestInt() <= afterStart
      var lines = statusLines(socket)
      check gateLines(lines) ==
        @["memory_pressure_gate: open (full 0.0%, closes above 40.0%, " &
          "opens below 15.0%)"]
      var session = client.registerSession("mem-status", "1")
      writePsi(root, 0.0, 80.0)
      settle()
      let beforeClose = unixMillisNow()
      var held = session.offerOne(request(1000))
      let afterClose = unixMillisNow()
      check held.queued
      gate = client.status()["memory_pressure_gate"]
      check gate["available"].getBool()
      check gate["full_avg10"].getFloat() == 80.0
      check gate["closed"].getBool()
      check gate["since_unix_millis"].getBiggestInt() >= beforeClose
      check gate["since_unix_millis"].getBiggestInt() <= afterClose
      lines = statusLines(socket)
      check gateLines(lines) ==
        @["memory_pressure_gate: closed (full 80.0%, closes above 40.0%, " &
          "opens below 15.0%)"]
      # The older line is still there, unchanged: the label
      # `memory_pressure:` is the host memory inspection's JSON.
      var firstLabelled = ""
      for line in lines:
        if line.startsWith("memory_pressure: "):
          firstLabelled = line
          break
      check firstLabelled.startsWith("memory_pressure: {")
      # The held request is still queued: withdrawn before the session
      # closes, as above.
      held.lease.release()
      session.closeSession()
else:
  import ../support/reasoned_skip
  platformUnavailable("t_memory_pressure_gate", "Linux",
    "the gate reads Linux PSI only; on macOS and Windows the daemon " &
    "refuses the memory-pressure measurement (t_memory_pressure, " &
    "t_measurement_switches)")
