## Which sub-lease requests may go ahead of one that waits for its parent's
## memory.
##
## WHY. Requests of one parent are granted in arrival order. Once sub-leases
## hold memory, an action waiting for memory would hold back every action
## behind it, those that need none included, and leave the parent's CPU
## idle. So a request that holds no memory may pass, as long as it leaves the
## waiter's minimum CPU free: it then takes nothing the waiter waits for.
##
## THE CASES, under a parent of 4 CPUs and 1 GiB with a holder of 1 CPU and
## 800 MiB, and the mutation each fails under:
##
## (a) behind a waiter for memory, a request that holds none is granted at
##     once, a clampable one with 0 bytes; one that would hold memory is not,
##     though it fits (mutation: every later request waits);
## (b) a request waits when it would leave less than the waiter's minimum,
##     and a range is narrowed to what may be taken (mutation: do not keep
##     the minimum free);
## (c) nothing passes a first waiter that also waits for CPU (mutation: let a
##     request pass because it holds no memory);
## (d) with waiters of minimum 2 and 1 CPU and 3 free, a request of 1 passes:
##     only the first one's minimum is kept (mutation: keep their sum);
## (e) under an endless stream of requests without memory, one of them long,
##     the waiter is granted as soon as the holder ends, before any of the
##     stream does (mutation: do not keep the minimum free), and is not
##     passed over for good (mutation: the same, and go on letting requests
##     pass while the waiter lacks CPU).
##
## No mocks: a private `runquotad`, a real socket, real processes.

when defined(posix):
  import std/[monotimes, os, times, unittest]

  import runquota_client
  import runquota_core
  import sized_sub_lease_fixture

  template scene(body: untyped) {.dirty.} =
    var client = connectDefault()
    defer: client.close()
    var session = client.registerSession("sized", "1")
    var parent = session.statedParent(1 * GiB)
    let reference = parent.parentLeaseReference()
    body
    parent.release()
    session.closeSession()

  suite "who may pass a waiter for memory":
    let daemon = startSizedDaemon("rqszp")
    try:
      test "(a) a request that holds no memory passes, one that does waits":
        scene:
          var holder = session.askFor(reference, "holder", 800 * MiB)
          var waiter = session.askFor(reference, "waiter", 600 * MiB)
          check holder.granted
          check not waiter.granted
          var small = session.askFor(reference, "small", 100 * MiB)
          check not small.granted
          var free = session.askFor(reference, "free", 0)
          check free.granted
          var clamped = session.askFor(reference, "clamped", 100 * MiB,
            sized = false, clampable = true)
          check clamped.granted
          check client.rowOf("clamped").memoryHeld == 0
          check client.holders().len == 3
          free.act(daemon.root)
          clamped.act(daemon.root)
          holder.act(daemon.root)
          check session.awaitGrant(waiter)
          waiter.act(daemon.root)
          check session.awaitGrant(small)
          small.act(daemon.root)

      test "(b) the waiter's minimum CPU stays free":
        scene:
          var holder = session.askFor(reference, "holder", 800 * MiB)
          var waiter = session.askFor(reference, "waiter", 600 * MiB,
            minMilli = 2000)
          check holder.granted
          check not waiter.granted
          var wide = session.askFor(reference, "wide", 0, minMilli = 2000)
          check not wide.granted
          var ranged = session.askFor(reference, "ranged", 0,
            minMilli = 1000, prefMilli = 3000)
          check ranged.granted
          check ranged.lease.resources.cpu.value == 1000'u32
          # The holder ends while the other still runs: the waiter starts.
          holder.act(daemon.root)
          check session.awaitGrant(waiter, budgetMillis = 10_000)
          ranged.act(daemon.root)
          waiter.act(daemon.root)
          check session.awaitGrant(wide)
          wide.act(daemon.root)

      test "(c) nothing passes a waiter that also waits for CPU":
        scene:
          var holder = session.askFor(reference, "holder", 800 * MiB,
            minMilli = 3000)
          var waiter = session.askFor(reference, "waiter", 600 * MiB,
            minMilli = 2000)
          var free = session.askFor(reference, "free", 0)
          check holder.granted
          check not waiter.granted
          check not free.granted
          check client.holders() == @["holder"]
          holder.act(daemon.root)
          check session.awaitGrant(waiter)
          check session.awaitGrant(free)
          waiter.act(daemon.root)
          free.act(daemon.root)

      test "(d) only the first waiter's minimum is kept":
        scene:
          var holder = session.askFor(reference, "holder", 800 * MiB)
          var first = session.askFor(reference, "first", 600 * MiB,
            minMilli = 2000)
          var second = session.askFor(reference, "second", 600 * MiB)
          check holder.granted
          check not first.granted and not second.granted
          var free = session.askFor(reference, "free", 0)
          check free.granted
          free.act(daemon.root)
          # Each then has its turn.
          holder.act(daemon.root)
          check session.awaitGrant(first)
          first.act(daemon.root)
          check session.awaitGrant(second)
          second.act(daemon.root)

      test "(e) an endless stream of requests does not starve it":
        scene:
          var holder = session.askFor(reference, "holder", 800 * MiB)
          var waiter = session.askFor(reference, "waiter", 600 * MiB,
            minMilli = 2000)
          check holder.granted
          check not waiter.granted
          # As wide as the waiter, and it would keep its CPU: it may not pass.
          var long = session.askFor(reference, "long", 0, minMilli = 2000)
          check not long.granted
          var stream: seq[Ask] = @[]

          proc turn(session: var RunQuotaSession; stream: var seq[Ask]): bool =
            ## End the oldest running request of the stream, with more of them
            ## waiting than the parent has CPUs, so that the CPU it frees is
            ## asked for before it is free. False when none runs.
            while stream.len < 6:
              stream.add(session.askFor(reference, "stream", 0))
            for ask in stream.mitems:
              if not ask.granted: session.poll(ask)
            for i in 0 ..< stream.len:
              if stream[i].granted:
                stream[i].lease.release()
                stream.delete(i)
                return true

          var passed = 0
          var start = getMonoTime()
          while passed < 12 and
              getMonoTime() - start < initDuration(seconds = 60):
            if session.turn(stream): inc passed else: sleep(5)
          # The stream really does pass the waiter.
          check passed == 12
          check not waiter.granted
          holder.act(daemon.root)
          # Nothing of the stream ends here.
          check session.awaitGrant(waiter, budgetMillis = 5_000)
          if not waiter.granted:
            # Late, or never? The stream goes on.
            start = getMonoTime()
            while not waiter.granted and
                getMonoTime() - start < initDuration(seconds = 60):
              if not session.turn(stream): sleep(5)
              session.poll(waiter)
            checkpoint "granted while the stream went on: " & $waiter.granted
            check waiter.granted
          if waiter.granted:
            check waiter.lease.resources.cpu.value == 2000'u32
            waiter.lease.release()
          check session.awaitGrant(long)
          long.lease.release()
          for ask in stream.mitems:
            check session.awaitGrant(ask)
            ask.lease.release()
          if not waiter.granted:
            check session.awaitGrant(waiter)
            waiter.lease.release()
    finally:
      daemon.stop()
else:
  import ../support/reasoned_skip
  platformUnavailable("t_who_may_pass_a_memory_waiter", "POSIX",
    "its fixture drives a private runquotad over a Unix-domain socket")
