## A learned row that says nothing, or much less than its largest run, never
## makes a sized sub-lease take the whole parent.
##
## THE CASES, under a 1 GiB parent, and the mutation each fails under:
##
## * fewer than three finishes, and three finishes that reported no peak: the
##   learned figure is 0, so the request holds what it declares, and nothing
##   when it declares nothing (mutation: read 0 as the whole parent);
## * seven finishes at 300 MiB and one at 900 MiB: the figure is 1.25 x the
##   second largest, 375 MiB, and two such requests overlap (mutation: size
##   from the largest peak).
##
## No mocks: a private `runquotad`, a real socket, real processes.

when defined(posix):
  import std/unittest

  import runquota_client
  import sized_sub_lease_fixture

  suite "learned rows with little to say":
    let daemon = startSizedDaemon("rqszr")
    try:
      for (key, peaks) in {"two-runs": @[600 * MiB, 600 * MiB],
          "no-peaks": @[0'u64, 0'u64, 0'u64]}:
        test key & ": the declaration decides":
          var client = connectDefault()
          defer: client.close()
          var session = client.registerSession("sized", "1")
          session.teachPeaks(key, peaks)
          var parent = session.statedParent(1 * GiB)
          let reference = parent.parentLeaseReference()
          var first = session.askFor(reference, "undeclared-1", 0, key = key)
          var second = session.askFor(reference, "undeclared-2", 0, key = key)
          check first.granted and second.granted
          check client.rowOf("undeclared-1").memoryHeld == 0
          check client.rowOf("undeclared-2").memoryHeld == 0
          first.lease.release()
          second.lease.release()
          first = session.askFor(reference, "declared-1", 600 * MiB,
            key = key)
          second = session.askFor(reference, "declared-2", 600 * MiB,
            key = key)
          check first.granted
          check not second.granted and not second.denied
          check client.rowOf("declared-1").memoryHeld == 600 * MiB
          first.act(daemon.root)
          check session.awaitGrant(second)
          second.act(daemon.root)
          parent.release()
          session.closeSession()

      test "one large run among eight does not size the next":
        var client = connectDefault()
        defer: client.close()
        var session = client.registerSession("sized", "1")
        session.teachPeaks("spike", [300 * MiB, 300 * MiB, 300 * MiB,
          900 * MiB, 300 * MiB, 300 * MiB, 300 * MiB, 300 * MiB])
        var parent = session.statedParent(1 * GiB)
        let reference = parent.parentLeaseReference()
        var first = session.askFor(reference, "spike-1", 0, key = "spike")
        var second = session.askFor(reference, "spike-2", 0, key = "spike")
        check first.granted and second.granted
        check client.rowOf("spike-1").memoryHeld == 375 * MiB
        check client.rowOf("spike-2").memoryHeld == 375 * MiB
        first.act(daemon.root)
        second.act(daemon.root)
        parent.release()
        session.closeSession()
    finally:
      daemon.stop()
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_shrunken_or_empty_learned_row_sizes_by_the_declaration", "POSIX",
    "its fixture drives a private runquotad over a Unix-domain socket")
