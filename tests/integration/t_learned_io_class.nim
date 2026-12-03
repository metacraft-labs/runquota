## The learned I/O class (reprobuild-pm Build-Engine-And-Scheduler.md,
## § Resource Vectors, "The learned I/O class", with the 2026-12-01
## amendments), against a real private `runquotad`.
##
## A command whose finishes show an I/O rate above `admission.io-heavy-rate`
## is learned io-heavy, and the daemon applies that class to its requests
## that declare none. A learned class is judged by the I/O pressure gate
## only and charges no IO slot; a declared class keeps the IO-slot charge.
##
## WHAT IS GUARDED, each with the mutation that breaks it:
##
## 1. TWO LEARNED IO-HEAVY LEASES RUN TOGETHER on a host with one IO slot
##    and an open gate, and each says `io_class: io-heavy`,
##    `io_class_learned: true`. Mutations: charging the learned class an IO
##    slot (writing it into `resources.ioClass`) queues the second; not
##    applying it leaves `io_class: normal`.
## 2. TWO DECLARED IO-HEAVY LEASES SERIALISE on that one slot: the second
##    waits until the first is released. Mutation: treating a declared
##    class as learned grants both.
## 3. A CLOSED I/O GATE HOLDS THE LEARNED ONE ("waiting on I/O pressure",
##    learned), and a request of the same command that DECLARES `normal`
##    is not raised by learning. Mutations: not consulting the effective
##    class in the gate; applying learning over an explicit `normal`.
## 4. A COMMAND WITH LITTLE I/O IS NOT CLASSED, and nothing is learned
##    from a finish without I/O totals.
##
## NO MOCKS: the built `runquotad`, a real socket, the real client library.
## The finishes that teach the daemon carry I/O totals the test chooses,
## through the real finish message (a launcher reporting a real tree's
## bytes is `libs/runquota_process/tests/t_exit_io_totals.nim`); the I/O
## pressure signal is a file this test writes (`--io-pressure-file`).

when defined(posix):
  import std/[json, monotimes, os, osproc, strutils, times, unittest]

  import runquota_client
  import runquota_core
  import runquota_core/cpu_profile
  import runquota_protocol
  import daemon_binary
  import private_daemon_fixture

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    MiB = 1024'u64 * 1024'u64

  proc writePsi(path: string; full: float64) =
    # The same figure on both lines: the gate reads one of them
    # (`io_pressure.LinuxIoPressureLine`), and this case is not about which.
    writeFile(path & ".tmp", "some avg10=" & formatFloat(full, ffDecimal, 2) &
      " avg60=0.00 avg300=0.00 total=0\n" &
      "full avg10=" & formatFloat(full, ffDecimal, 2) &
      " avg60=0.00 avg300=0.00 total=0\n")
    moveFile(path & ".tmp", path)

  let root = scratchDir("rqlearnio")
  let socket = root / "d.sock"
  writeFile(root / "host.toml", "schema = \"runquota.host-config.v1\"\n")
  writePsi(root / "io-pressure", 0.0)
  var daemon = launchOwned(root, socket, privateEnv(socket),
    daemonArgs(root, socket,
      ["--cpu-milli", "8000", "--memory-bytes", $(64'u64 * GiB),
       # ONE IO SLOT, the default, named so the case does not depend on it.
       "--io-slots", "1",
       "--measurement", "io-pressure=on"]))
  # THE DAEMON STOPS HOWEVER THE CASES END: a setup step that raises (a
  # refused finish, say) must not leave a private daemon behind.
  try:
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)
    delEnv("RUNQUOTA_SESSION")
    delEnv("RUNQUOTA_SESSION_PRIORITY")

    proc request(key: string): ResourceRequest =
      result = resourceRequest("io", milliCpu(1000), bytes(GiB))
      result.commandStatsId = key

    proc teach(session: var RunQuotaSession; key: string; bytes: uint64;
               ioKnown = true) =
      ## One finish of `key` that ran 1 s and moved `bytes`.
      var lease = session.requestLease(request(key))
      doAssert lease.active
      # A finish is for a lease that ran: say so first, as a launcher does.
      lease.markRunning()
      var sizing = noFinishSizing()
      sizing.io = IoTotals(known: ioKnown, readBytes: bytes div 2,
        writeBytes: bytes - bytes div 2)
      lease.finish(succeeded(), totals = FinishTotals(known: true,
        cpuUserMicros: 200_000, durationMillis: 1000), sizing = sizing)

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

    proc leaseRow(client: var RunQuotaClient; id: LeaseId): JsonNode =
      for row in parseJson(client.inspectionJson("leases"))["leases"]:
        if row["id"].getBiggestInt() == BiggestInt(id.value):
          return row
      newJNull()

    suite "the learned I/O class":
      var client = connectDefault()
      var session = client.registerSession("learn-io", "1")
      # 1 GiB/s: far above the default 64 MiB/s.
      session.teach("heavy-writer", 1024'u64 * MiB)
      session.teach("light-writer", 4'u64 * MiB)
      session.teach("no-io-reported", 1024'u64 * MiB, ioKnown = false)

      test "two learned io-heavy leases run together on one IO slot":
        var a = session.requestLease(request("heavy-writer"))
        var b = session.requestLease(request("heavy-writer"))
        check a.active
        check b.active
        for lease in [a, b]:
          let row = client.leaseRow(lease.id)
          check row["io_class"].getStr() == "io-heavy"
          check row["io_class_learned"].getBool()
          # Charged as sent: normal.
          check row["resources"]["io_class"].getStr() == "normal"
        a.release()
        b.release()

      test "two declared io-heavy leases serialise on one IO slot":
        var a = session.requestLease(
          request("declared").withIoClass(ioHeavy))
        check a.active
        check not client.leaseRow(a.id)["io_class_learned"].getBool()
        check client.leaseRow(a.id)["resources"]["io_class"].getStr() ==
          "io-heavy"
        let b = session.offerOne(request("declared").withIoClass(ioHeavy))
        check b.queued
        a.release()
        var granted = session.nextGrant(3000)
        check granted.active
        if granted.active: granted.release()

      test "a closed gate holds the learned class; a declared normal is not raised":
        writePsi(root / "io-pressure", 80.0)
        sleep(600)
        let held = session.offerOne(request("heavy-writer"))
        check held.queued
        let row = client.leaseRow(held.lease.id)
        check row["diagnostic"]["message"].getStr() == "waiting on I/O pressure"
        check "learned" in row["diagnostic"]["detail"].getStr()
        var declaredNormal = session.requestLease(
          request("heavy-writer").withIoClass(ioNormal))
        check declaredNormal.active
        check client.leaseRow(declaredNormal.id)["io_class"].getStr() == "normal"
        declaredNormal.release()
        writePsi(root / "io-pressure", 0.0)
        sleep(600)
        var granted = session.nextGrant(3000)
        check granted.active
        if granted.active: granted.release()

      test "little I/O, or none reported, is not classed":
        var light = session.requestLease(request("light-writer"))
        check client.leaseRow(light.id)["io_class"].getStr() == "normal"
        light.release()
        var unknown = session.requestLease(request("no-io-reported"))
        check client.leaseRow(unknown.id)["io_class"].getStr() == "normal"
        check not client.leaseRow(unknown.id)["io_class_learned"].getBool()
        unknown.release()

      test "the estimate shows what was learned":
        let estimates = parseJson(client.inspectionJson("estimates"))
        var found = false
        for row in estimates["cpu_estimates"]:
          if row["key"].getStr().endsWith("heavy-writer"):
            found = true
            check row["learned_io_class"].getStr() == "io-heavy"
            check row["conservative_io_rate_bytes"].getBiggestInt() >=
              BiggestInt(1000'u64 * MiB)
        check found

      session.closeSession()
      client.close()
  finally:
    daemon.terminate()
    discard daemon.waitForExit(5000)
    daemon.close()
else:
  import std/unittest
  suite "the learned I/O class":
    test "two learned io-heavy leases run together on one IO slot":
      # POSIX ONLY HERE: the fixture launches a private daemon on a Unix
      # socket; the class logic is the daemon's, shared by every OS.
      skip()
