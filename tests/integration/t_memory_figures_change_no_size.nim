## THE MEMORY FIGURES ARE FOR READING ONLY: what a finish says of the need
## and of the cgroup's peak changes no reservation, no warning cap and no
## learned figure.
##
## Two commands finish the same runs, one with the figures and one without,
## the figures far above and far below the peak in turn. After every run the
## two learned rows and the next grants must be the same in every field.
##
## Mutation: the peak a finish teaches taken as the larger of the peak and
## the need, or of the peak and the cgroup's.
##
## No mocks: a private `runquotad`, a real socket, the client library.

when defined(posix) or defined(windows):
  import std/[json, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import rqm_daemon

  const
    MiB = 1024'u64 * 1024
    Moments = ["declared_unix_millis", "last_breach_unix_millis",
      "max_peak_unix_millis"]

  proc withoutIdentity(row: JsonNode): JsonNode =
    ## The row without its name and its clock readings.
    result = row.copy()
    result["command_stats_id"] = %""
    for name in Moments:
      result[name] = %0

  suite "the memory figures of a finish size nothing":
    test "the reservation, the cap and the learned row are the same":
      let daemon = startRqmDaemon("rqmfig")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      check client.supportsMemoryFigures()
      var session = client.registerSession(SessionName, "0")
      for round in 1 .. 6:
        checkpoint "round " & $round
        var caps: seq[GrantMemoryCap] = @[]
        var held: seq[JsonNode] = @[]
        for key in ["plain", "figured"]:
          var lease = session.requestLease(request(key, 200 * MiB))
          var cap = lease.memoryCap
          # When a run finished is a clock reading, not a figure.
          cap.previousMaxUnixMillis = 0
          cap.corroboratedPeakOrigin.unixMillis = 0
          caps.add(cap)
          for row in parseJson(client.inspectionJson("leases"))["leases"]:
            if row["id"].getBiggestInt() == int64(lease.id.value):
              held.add(row["resources"])
          let peak = 300 * MiB
          var figures = FinishMemoryFigures()
          if key == "figured":
            let other = if round mod 2 == 0: 5 * MiB else: 6_000 * MiB
            figures = FinishMemoryFigures(needKnown: true, needBytes: other,
              needCoversRun: true, leafPeakKnown: true, leafPeakBytes: other)
          lease.finishWith(succeeded(), peakBytes = peak,
            capBlock = measured(lease.memoryCap.capBytes, peak,
              lease.memoryCap.basis), memoryFigures = figures)
        check held.len == 2
        check held[0] == held[1]
        check caps[0] == caps[1]
        let plain = client.learnedRow("plain")
        let figured = client.learnedRow("figured")
        check not plain.isNil and not figured.isNil
        if not plain.isNil and not figured.isNil:
          check plain.withoutIdentity == figured.withoutIdentity
          # The control: the rows did learn, so equal is not empty.
          check plain.figure("max_observed_peak_bytes") == 300 * MiB
        if round == 6:
          check caps[0].basis == mcbLearned
      # The rounds declare their size, which the daemon takes as it is. A
      # request that declares none is where a learned figure could show.
      var sized: seq[int64] = @[]
      for key in ["plain", "figured"]:
        var bare = resourceRequest("rqm " & key, milliCpu(1000),
          bytes(200 * MiB))
        bare.commandStatsId = key
        var lease = session.requestLease(bare)
        for row in parseJson(client.inspectionJson("leases"))["leases"]:
          if row["id"].getBiggestInt() == int64(lease.id.value):
            sized.add(row["resources"]["memory_bytes"].getBiggestInt())
        lease.release()
      checkpoint "sized " & $sized
      check sized.len == 2
      check sized[0] == sized[1]
      # The control: the learned figure did raise the request.
      check sized[0] > int64(200 * MiB)
      session.closeSession()
else:
  import ../support/reasoned_skip
  platformUnavailable("t_memory_figures_change_no_size", "POSIX and Windows",
    "its fixture starts a private runquotad on a socket or a named pipe")
