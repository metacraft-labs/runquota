## A sized sub-lease whose figure is above its parent's memory takes all of
## that memory: it runs, beside no other that holds memory, and says why.
##
## WHY NOT A DENIAL. Memory figures are admission declarations. Refusing the
## action would fail a build that ran before, and a host lease instead would
## wait for capacity its own parent holds.
##
## THE CASES, and the mutation each fails under:
##
## * under a 1 GiB parent a request of 2 GiB is granted 1 GiB, two of 300 MiB
##   wait until it has ended, no host lease is taken, and the sentence that
##   comes with the grant names both figures (mutations: deny it; fall back
##   to a host lease);
## * the same request behind one that holds memory says so while it waits.
##
## No mocks: a private `runquotad`, a real socket, real processes.

when defined(posix):
  import std/[json, strutils, unittest]

  import runquota_client
  import runquota_core
  import sized_sub_lease_fixture

  suite "a sized sub-lease larger than its parent":
    let daemon = startSizedDaemon("rqszl")
    try:
      test "runs alone, inside the parent, and says why":
        var client = connectDefault()
        defer: client.close()
        var session = client.registerSession("sized", "1")
        var parent = session.statedParent(1 * GiB)
        let reference = parent.parentLeaseReference()
        var big = session.askFor(reference, "big", 2 * GiB)
        var one = session.askFor(reference, "one", 300 * MiB)
        var two = session.askFor(reference, "two", 300 * MiB)
        check big.granted
        check not one.granted and not two.granted
        check client.holders() == @["big"]
        check client.rowOf("big").memoryHeld == 1 * GiB
        check client.rowOf("big")["sized_memory_bytes"].getBiggestInt() ==
          int64(2 * GiB)
        check client.hostLeases() == 1
        checkpoint big.diagnostic.message
        check big.diagnostic.code == diagOk
        check "2 GiB" in big.diagnostic.message
        check "1 GiB" in big.diagnostic.message
        check "2 GiB" notin one.diagnostic.detail
        big.act(daemon.root)
        check session.awaitGrant(one)
        check session.awaitGrant(two)
        check client.holders().len == 2
        one.act(daemon.root)
        two.act(daemon.root)
        check daemon.root.ran() == @["big", "one", "two"]
        parent.release()
        session.closeSession()

      test "says so while it waits behind another":
        var client = connectDefault()
        defer: client.close()
        var session = client.registerSession("sized", "1")
        var parent = session.statedParent(1 * GiB)
        let reference = parent.parentLeaseReference()
        var holder = session.askFor(reference, "holder", 300 * MiB)
        var big = session.askFor(reference, "big", 2 * GiB)
        check holder.granted
        check not big.granted and not big.denied
        checkpoint big.diagnostic.detail
        check "2 GiB" in big.diagnostic.detail
        holder.act(daemon.root)
        check session.awaitGrant(big)
        big.act(daemon.root)
        parent.release()
        session.closeSession()
    finally:
      daemon.stop()
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_sized_sub_lease_larger_than_its_parent_runs_alone", "POSIX",
    "its fixture drives a private runquotad over a Unix-domain socket")
