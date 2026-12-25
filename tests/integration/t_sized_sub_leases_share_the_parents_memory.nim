## A build engine's sub-leases hold memory inside their parent.
##
## WHY. They held none, so `runquota run --width 4 --mem 1GiB` around a build
## let four actions of 600 MiB run at once: the lease said 1 GiB and the tree
## used 2.4. A SIZED sub-lease (`SubLeaseSizedBit`) holds the larger of what
## its action declares and what the daemon learned of its command, and waits
## until the parent has that much free.
##
## THE CASES, under a parent of 4 CPUs and 1 GiB, and the mutation each fails
## under:
##
## * two requests of 600 MiB never overlap, and both run (mutation: grant
##   every sized request 0 bytes);
## * CONTROL: two of 300 MiB overlap (mutation: give every sized request the
##   whole parent);
## * nothing declared, a learned figure of 600 MiB: they never overlap either
##   (mutation: use only the declared figure);
## * the learned figure does not lower a larger declaration, so a sub-lease
##   never holds less than its action declares (mutation: use only the
##   learned figure);
## * ONE RULE WITH HOST LEASES: the same command with the same memory gets
##   the same figure as a host lease and as a sub-lease.
##
## No mocks: a private `runquotad`, a real socket, real processes.

when defined(posix):
  import std/[json, unittest]

  import runquota_client
  import runquota_core
  import sized_sub_lease_fixture

  suite "sized sub-leases share the parent's memory":
    let daemon = startSizedDaemon("rqszs")
    try:
      test "two that do not fit together run one after the other":
        var client = connectDefault()
        defer: client.close()
        var session = client.registerSession("sized", "1")
        var parent = session.statedParent(1 * GiB)
        let reference = parent.parentLeaseReference()
        var first = session.askFor(reference, "first", 600 * MiB)
        var second = session.askFor(reference, "second", 600 * MiB)
        check first.granted
        check not second.granted and not second.denied
        check client.holders() == @["first"]
        check client.rowOf("first").memoryHeld == 600 * MiB
        check client.rowOf("first")["memory_sized"].getBool()
        check client.rowOf("second")["sized_memory_bytes"].getBiggestInt() ==
          int64(600 * MiB)
        check client.leaseRow(parent.id)["memory_is_figure"].getBool()
        first.act(daemon.root)
        check session.awaitGrant(second)
        check client.holders() == @["second"]
        second.act(daemon.root)
        check daemon.root.ran() == @["first", "second"]
        parent.release()
        session.closeSession()

      test "control: two that fit together overlap":
        var client = connectDefault()
        defer: client.close()
        var session = client.registerSession("sized", "1")
        var parent = session.statedParent(1 * GiB)
        let reference = parent.parentLeaseReference()
        var first = session.askFor(reference, "small-1", 300 * MiB)
        var second = session.askFor(reference, "small-2", 300 * MiB)
        check first.granted and second.granted
        check client.holders().len == 2
        check client.rowOf("small-2").memoryHeld == 300 * MiB
        first.act(daemon.root)
        second.act(daemon.root)
        parent.release()
        session.closeSession()

      test "a learned figure sizes a request that declares nothing":
        var client = connectDefault()
        defer: client.close()
        var session = client.registerSession("sized", "1")
        # 1.25 x the second largest of three: 600 MiB.
        session.teachPeaks("learned", [480 * MiB, 480 * MiB, 480 * MiB])
        var parent = session.statedParent(1 * GiB)
        let reference = parent.parentLeaseReference()
        var first = session.askFor(reference, "learned-1", 0, key = "learned")
        var second = session.askFor(reference, "learned-2", 0,
          key = "learned")
        check first.granted
        check not second.granted and not second.denied
        check client.rowOf("learned-1").memoryHeld == 600 * MiB
        first.act(daemon.root, peak = 480 * MiB)
        check session.awaitGrant(second)
        second.act(daemon.root, peak = 480 * MiB)
        # A larger declaration is not lowered to it.
        var declared = session.askFor(reference, "declared", 800 * MiB,
          key = "learned")
        check declared.granted
        check client.rowOf("declared").memoryHeld == 800 * MiB
        declared.act(daemon.root, peak = 480 * MiB)
        parent.release()
        # A host lease of the same command is sized the same way.
        for (memory, expected) in [(100 * MiB, 600 * MiB),
            (800 * MiB, 800 * MiB)]:
          var request = resourceRequest("host", milliCpu(1000), bytes(memory))
          request.commandStatsId = "learned"
          var host = session.requestLease(request)
          check client.leaseRow(host.id).memoryHeld == expected
          host.release()
          var inner = session.statedParent(1 * GiB)
          var sub = session.askFor(inner.parentLeaseReference(), "sub",
            memory, key = "learned")
          check client.rowOf("sub").memoryHeld == expected
          sub.act(daemon.root, peak = 480 * MiB)
          inner.release()
        session.closeSession()
    finally:
      daemon.stop()
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_sized_sub_leases_share_the_parents_memory", "POSIX",
    "its fixture drives a private runquotad over a Unix-domain socket")
