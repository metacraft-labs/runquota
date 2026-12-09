## Memory per slot (`MemoryPerSlotMinor`) against a real private `runquotad`
## with a small memory budget: 8 CPUs and 2 GiB, so the budget holds four
## slots of the jobserver's default 512 MiB.
##
## THE DEFECT GUARDED: `runquota jobserver --width 1:32` sent the reservation of its PREFERRED
## width (32 x 512 MiB = 16 GiB) with the whole range, so the daemon refused
## the range although its minimum fits ("lease request exceeds machine memory
## budget: local (requested 16 GiB, budget 2 GiB)").
##
## WHAT IS GUARDED, each with the mutation that breaks it:
##
## 1. The CLI case of the issue: `jobserver --width 1:32` on the 2 GiB budget
##    is granted 4 slots holding 2 GiB, and its range is capped at 4.
##    Mutation: the jobserver sending `hostMemoryFor(preferred)` without
##    `withMemoryPerSlot` (the defect) is refused, exit 1; with the
##    older-daemon ladder after the refusal it gets a FIXED lease of 4
##    (minimum 4000, not resizable), which the range checks catch.
## 2. A per-slot range is judged at its minimum and granted the widest width
##    whose memory the ledger has room for: 1..32 at 512 MiB gets 4 slots and
##    2 GiB; with 1 GiB held by another lease it gets 2 slots and 1 GiB.
##    A range whose MINIMUM's memory exceeds the budget (5..8 slots, 2.5 GiB)
##    is refused. Mutation: `perSlotRequested` not applied (the per-slot
##    figure judged as the minimum's total) admits it; `fitMemoryWidth` not
##    capping the memory width grants 8 slots.
## 3. The cap holds after the grant: a resizable per-slot lease granted
##    below its memory width (CPU short) widens to the width its memory
##    covers and no further when the CPU frees. Mutation: leaving
##    `growWantedMilli` uncapped widens it to 8.
## 4. A ranged request with one memory TOTAL is judged as before: 16 GiB on
##    the 2 GiB budget is still refused (the control for 2: only the flag
##    changes the judgement).
## 5. Against a daemon below `MemoryPerSlotMinor` the jobserver sends the
##    range as one total and, when it is refused, walks the width ladder:
##    granted 4 slots holding 2 GiB. Mutation: returning on the range's
##    refusal exits 1.
##
## NO MOCKS: the built `runquotad` and `runquota`, a real socket, the real
## client library. The CPU pressure signal is the fixture's absent file (no
## host pressure), as in every private-daemon test.
##
## ONE TEST HOOK, JUSTIFIED. Case 5 sets `RUNQUOTA_TEST_NO_MEMORY_PER_SLOT=1`,
## which makes the bridge send what it sends a daemon below
## `MemoryPerSlotMinor`. No test can start a daemon of an older minor, and a
## daemon at the minor reads a request without the flag exactly as an older
## one reads any request: as one total.

when defined(posix):
  import std/[json, os, osproc, streams, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import daemon_binary
  import private_daemon_fixture

  const
    MiB = 1024'u64 * 1024'u64
    GiB = 1024'u64 * MiB
    BudgetMilli = 8000
    BudgetMemory = 2'u64 * GiB

  var
    root: string
    socket: string
    daemon: Process

  root = scratchDir("rqmps")
  socket = root / "d.sock"
  daemon = launchOwned(root, socket, privateEnv(socket),
    daemonArgs(root, socket,
      ["--cpu-milli", $BudgetMilli, "--memory-bytes", $BudgetMemory]))
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_SOCKET", socket)
  for key in ["RUNQUOTA_SESSION", "RUNQUOTA_SESSION_PRIORITY",
      "RUNQUOTA_PARENT_LEASE", "RUNQUOTA_JOBSERVER_FIFO", "MAKEFLAGS",
      "MFLAGS", "CARGO_MAKEFLAGS"]:
    delEnv(key)

  proc rowOf(client: var RunQuotaClient; lease: RunQuotaLease): JsonNode =
    for row in parseJson(client.inspectionJson("leases"))["leases"]:
      if row["id"].getBiggestInt() == BiggestInt(lease.id.value):
        return row
    raise newException(KeyError, "lease " & $lease.id.value & " not listed")

  proc perSlot(minMilli, prefMilli: uint32; resizable = false):
      ResourceRequest =
    resourceRequest("per-slot", milliCpu(prefMilli), bytes(512'u64 * MiB))
      .withWidthRange(milliCpu(minMilli), milliCpu(prefMilli), resizable)
      .withMemoryPerSlot(bytes(512'u64 * MiB))

  suite "memory per slot":
    test "the daemon announces memory per slot":
      var client = connectDefault()
      defer: client.close()
      check client.supportsMemoryPerSlot()
      check client.capabilities.protocolMinor >= MemoryPerSlotMinor

    test "jobserver --width 1:32 is granted the width a 2 GiB budget holds":
      let cli = cliPath()
      var process = startProcess(cli, args = ["jobserver", "--width", "1:32",
        "--", "sh", "-c", "echo W=[$RUNQUOTA_RUN_WIDTH]; " &
        quoteShell(cli) & " leases --json"],
        options = {poStdErrToStdOut})
      let output = process.outputStream.readAll()
      let code = process.waitForExit()
      process.close()
      checkpoint output
      check code == 0
      check "exceeds machine memory budget" notin output
      check "W=[4]" in output
      let at = output.find("{\"leases\"")
      check at >= 0
      if at >= 0:
        let rows = parseJson(output[at .. ^1].strip())["leases"]
        check rows.len == 1
        if rows.len == 1:
          check rows[0]["resources"]["memory_bytes"].getBiggestInt() ==
            BiggestInt(BudgetMemory)
          check rows[0]["width"]["preferred_milli"].getInt() == 4000
          check rows[0]["width"]["granted_milli"].getInt() == 4000
          # ONE RESIZABLE REQUEST FOR THE RANGE, not the older daemons'
          # ladder: the ladder also ends at 4 slots on this budget, but as a
          # fixed lease of 4 (minimum 4000, not resizable).
          check rows[0]["width"]["min_milli"].getInt() == 1000
          check rows[0]["width"]["resizable"].getBool()

    test "to an older daemon the range is one total, then the ladder":
      # RUNQUOTA_TEST_NO_MEMORY_PER_SLOT=1: the bridge acts as it does with
      # a daemon below MemoryPerSlotMinor (no test can start one). The range
      # with the preferred width's 16 GiB is refused, and the ladder, each
      # width with its own memory, is granted 4 slots holding 2 GiB, not
      # resizable. Mutation: returning on the range's refusal (as before the
      # fix) exits 1.
      let cli = cliPath()
      putEnv("RUNQUOTA_TEST_NO_MEMORY_PER_SLOT", "1")
      var process = startProcess(cli, args = ["jobserver", "--verbose",
        "--width", "1:32", "--", "sh", "-c",
        "echo W=[$RUNQUOTA_RUN_WIDTH]; " & quoteShell(cli) & " leases --json"],
        options = {poStdErrToStdOut})
      let output = process.outputStream.readAll()
      let code = process.waitForExit()
      process.close()
      delEnv("RUNQUOTA_TEST_NO_MEMORY_PER_SLOT")
      checkpoint output
      check code == 0
      check "RUNQUOTA_TEST_NO_MEMORY_PER_SLOT=1 applied" in output
      check "the range was refused" in output
      check "exceeds machine memory budget" in output
      check "W=[4]" in output
      let at = output.find("{\"leases\"")
      check at >= 0
      if at >= 0:
        let rows = parseJson(output[at .. ^1].splitLines()[0])["leases"]
        check rows.len == 1
        if rows.len == 1:
          check rows[0]["resources"]["memory_bytes"].getBiggestInt() ==
            BiggestInt(BudgetMemory)
          check rows[0]["width"]["resizable"].getBool() == false

    test "a per-slot range gets the widest width its memory fits":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("per-slot", "1")
      var whole = session.requestLease(perSlot(1000, 32000))
      check whole.resources.cpu.value == 4000'u32
      check client.rowOf(whole)["resources"]["memory_bytes"].getBiggestInt() ==
        BiggestInt(BudgetMemory)
      whole.release()
      # 1 GiB held by a 1-slot neighbour: 1 GiB left, 2 slots of 512 MiB,
      # although 7 CPUs are free.
      var neighbour = session.requestLease(resourceRequest("neighbour",
        milliCpu(1000), bytes(GiB)))
      var half = session.requestLease(perSlot(1000, 32000))
      check half.resources.cpu.value == 2000'u32
      check client.rowOf(half)["resources"]["memory_bytes"].getBiggestInt() ==
        BiggestInt(GiB)
      check client.rowOf(half)["width"]["preferred_milli"].getInt() == 2000
      half.release()
      neighbour.release()
      session.closeSession()

    test "a per-slot range is judged at its minimum width's memory":
      # Minimum 5 slots x 512 MiB = 2.5 GiB, above the 2 GiB budget: refused
      # as a fixed request of 5 slots and 2.5 GiB would be, never admitted
      # on the per-slot figure alone (which would then be granted 2.5 GiB
      # on a 2 GiB ledger).
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("per-slot", "1")
      var refused = false
      try:
        var lease = session.requestLease(perSlot(5000, 8000))
        lease.release()
      except RunQuotaClientError:
        refused = true
      check refused
      check "exceeds machine memory budget" in client.lastDiagnostic.message
      session.closeSession()

    test "a per-slot lease widens only to the width its memory covers":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("per-slot", "1")
      # 6 CPUs and 512 MiB held: 2 CPUs and 1.5 GiB free. The range 1..8 is
      # granted 2 slots and reserves 3 slots' memory.
      var neighbour = session.requestLease(resourceRequest("neighbour",
        milliCpu(6000), bytes(512'u64 * MiB)))
      var lease = session.requestLease(perSlot(1000, 8000, resizable = true))
      check lease.resources.cpu.value == 2000'u32
      let row = client.rowOf(lease)
      check row["resources"]["memory_bytes"].getBiggestInt() ==
        BiggestInt(3'u64 * 512'u64 * MiB)
      check row["width"]["preferred_milli"].getInt() == 3000
      check row["width"]["wanted_milli"].getInt() == 3000
      # The CPU frees: it widens to 3, not to the 8 it asked for.
      neighbour.release()
      check client.rowOf(lease)["width"]["target_milli"].getInt() == 3000
      let answer = lease.reportResized(milliCpu(2000))
      check answer.cpuTargetMilli == 3000'u32
      lease.release()
      session.closeSession()

    test "a ranged request with one memory total is judged as before":
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("total", "1")
      var refused = false
      try:
        var lease = session.requestLease(resourceRequest("total",
          milliCpu(32000), bytes(16'u64 * GiB)).withWidthRange(
            milliCpu(1000), milliCpu(32000)))
        lease.release()
      except RunQuotaClientError:
        refused = true
      check refused
      check "exceeds machine memory budget" in client.lastDiagnostic.message
      session.closeSession()

  stopOwned(daemon)
  removeDir(root)

else:
  # A file with no case here would print nothing and exit 0, which the
  # runner refuses (scripts/test_case_verdict.sh): it reports one skipped
  # case carrying its capability record instead.
  import ../support/reasoned_skip
  platformUnavailable(
    "t_memory_per_slot", "POSIX",
    "not ported: it drives `runquota jobserver` against a private runquotad on a Unix-domain socket (private_daemon_fixture); the Windows named-pipe daemon has its own fixture (windows_daemon_fixture) and this file has no cases on it")
