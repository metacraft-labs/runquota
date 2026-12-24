## Runs that never report how they ended teach the daemon nothing: a client
## that disappears while its lease runs (killed, crashed, its connection
## lost) leaves the command's learned memory figure as it was, and the next
## request is still admitted at it.
##
## The other ends a run can have are reported by its launcher, and
## `libs/runquota_daemon/tests/t_failed_runs_never_lower_the_learned_figure`
## holds a case for each. This one has no message to hold a rule to, so it
## is shown on a real daemon: a real client closes its connection, and the
## daemon marks the lease lost.
##
## Mutation that turns it red: the daemon folding a finish with a peak of
## its own making into the learned row when it marks a lease lost.
##
## THE RUNS' FIGURES ARE CHOSEN, as `tests/support/rqm_daemon.nim` explains.
## No mocks. POSIX only, as that daemon fixture's `learnedRow` check is run
## over a Unix-domain socket here; the code under test is the same on every
## platform.

when defined(posix):
  import std/[json, os, unittest]

  import runquota_client
  import runquota_core
  import runquota_protocol
  import rqm_daemon

  const
    Key = "never-reports"
    Peak = 4'u64 * GiB
    Lost = 2 * 8 # more than a window of them

  proc lostLeases(client: var RunQuotaClient): int =
    for lease in parseJson(client.inspectionJson("leases"))["leases"]:
      if lease["state"].getStr() == "supervisor_lost":
        inc result

  suite "runs that never report":
    test "sixteen lost clients leave the figure and the next lease as they were":
      let daemon = startRqmDaemon("rqmlost")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession(SessionName, "0")
      for _ in 1 .. 3:
        var lease = session.requestLease(request(Key, 1'u64 * GiB))
        lease.finishWith(succeeded(), peakBytes = Peak)
      let before = client.learnedRow(Key)
      check before.figure("conservative_memory_bytes") == 5'u64 * GiB

      var seen = 0
      for _ in 1 .. Lost:
        var other = connectDefault()
        var otherSession = other.registerSession(SessionName, "0")
        var lease = otherSession.requestLease(request(Key, 64'u64 * MiB, 100))
        lease.markStarting()
        # This process stands for the child, so the lost lease stays listed.
        lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
        other.close()
        for _ in 1 .. 200:
          if client.lostLeases() > seen: break
          sleep(10)
        # ANTI-VACUITY: the daemon did see a running lease lose its client.
        check client.lostLeases() == seen + 1
        inc seen

      check client.learnedRow(Key) == before
      var unsized = resourceRequest("next", milliCpu(100), bytes(64'u64 * MiB))
      unsized.commandStatsId = Key
      var next = session.requestLease(unsized)
      check next.resources.memory.value == 5'u64 * GiB
      next.release()
      session.closeSession()
