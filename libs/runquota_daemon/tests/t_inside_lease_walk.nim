## The `inside_lease` walk's answers, over a process table the test writes,
## and the sentence a waiting `inside` request's diagnostic gains.
##
## The walk goes up from the requester by (pid, start stamp) and matches a
## running lease's CHILD. Each case is one way the answer must come out:
##
## * INSIDE at the second hop, with the lease id and the child it matched.
##   Mutation: the walk
##   always answers `not-inside` (`t_inside_lease_is_shown` too).
## * A PID ALONE IS NOT A MATCH: a hop whose pid is a lease child's but whose
##   start stamp is not answers `not-inside`. Mutation: matching by pid alone.
## * NOT-INSIDE at pid 1, and at a process with no parent.
## * UNKNOWN, each with its reason, never `inside` or `not-inside`:
##   `reused-pid` (a parent started after its child), `other-owner` (a hop of
##   another uid before any match), `gone` (the requester is not there),
##   `stamp-unreadable` (a hop's stamp reads 0, or no requester pid),
##   and `other-owner` only for a match ABOVE a hop of another uid: a chain
##   that crosses one (pid 1 at least) and matches nothing is `not-inside`.
##   Mutation: crossing another uid ends the walk -- the crossing case
##   answers `other-owner` (and `t_inside_lease_is_shown`'s control too).
##   `hop-limit` (64 hops), `foreign-pid-namespace` (not walked).
##   Mutation: no reused-pid check -- the chain is followed into the reused
##   pid's ancestry and matches a lease there. Mutation: every `unknown`
##   answered as `not-inside` -- each reason's case fails.
## * OWNERS: the uid is decided before the match, on the same hop: a
##   matching hop of another uid is `other-owner`.
## * ONE HOP: `ppid` and `starttime` are counted from the LAST `)`, so a
##   crafted command name cannot shift them (mutation: the first `(`... `)`
##   pair -- the crafted case fails), and the uid is the real one from
##   `status` (mutation: the effective one -- fails).
## * THE WAITING DETAIL: an `inside` request's queued diagnostic keeps its
##   message and gains the sentence in its detail; any other answer adds
##   nothing. Mutation: the sentence left out.
##
## NO MOCKS of a boundary: the walk is pure over its reader, and the reader
## is the only thing replaced; the real one reads `/proc`
## (`t_inside_lease_is_shown`).

import std/[importutils, locks, strutils, tables, unittest]

import runquota_core
import runquota_ipc
import runquota_protocol
import runquota_daemon {.all.}
import runquota_daemon/inside_lease

const Me = 1000'u64

proc table(rows: openArray[(uint64, ProcessHop)]): HopReader =
  var known = initTable[uint64, ProcessHop]()
  for (pid, hop) in rows:
    known[pid] = hop
  result = proc (processId: uint64): ProcessHop {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      known.getOrDefault(processId, ProcessHop(found: false))

proc hop(parent, stamp: uint64; uid = Me): ProcessHop =
  ProcessHop(found: true, parentId: parent, startStamp: stamp, userId: uid,
    userKnown: true)

# A chain 40 -> 30 -> 20 -> 1, each started after its parent.
let chain = table([(40'u64, hop(30, 400)), (30'u64, hop(20, 300)),
  (20'u64, hop(1, 200)), (1'u64, hop(0, 1))])

suite "the inside_lease walk":
  test "a requester that is not the process that said Hello: reused-pid":
    # Its pid now names a later process. Mutation: the requester's stamp is
    # not compared.
    let answer = walkAncestors(40, 399, Me, [LeaseChild(leaseId: 7,
      processId: 20, startStamp: 200)], chain)
    check answer.kind == iaUnknown
    check answer.reason == iuReusedPid

  test "a requester whose grandparent is a running lease's child is inside it":
    let answer = walkAncestors(40, 400, Me, [LeaseChild(leaseId: 7,
      processId: 20,
      startStamp: 200)], chain)
    check answer.kind == iaInside
    check answer.leaseId == 7'u64
    # The child it matched, so the daemon can check it under the lock.
    check answer.childProcessId == 20'u64
    check answer.childStartStamp == 200'u64
    check answer.insideLeaseJson == "{\"answer\":\"inside\",\"lease\":7}"

  test "a pid that is a lease child's with another start stamp is no match":
    let answer = walkAncestors(40, 400, Me, [LeaseChild(leaseId: 7,
      processId: 20,
      startStamp: 199)], chain)
    check answer.kind == iaNotInside

  test "the walk ends not-inside at pid 1 and at a process with no parent":
    check walkAncestors(40, 400, Me, [], chain).kind == iaNotInside
    let orphan = table([(9'u64, hop(0, 50))])
    check walkAncestors(9, 50, Me, [], orphan).kind == iaNotInside
    check walkAncestors(9, 50, Me, [], orphan).insideLeaseJson ==
      "{\"answer\":\"not-inside\"}"

  test "a parent that started after its child ends the walk: reused-pid":
    # 30's parent pid 20 now names a process started after 30.
    let reused = table([(40'u64, hop(30, 400)), (30'u64, hop(20, 300)),
      (20'u64, hop(1, 350)), (1'u64, hop(0, 1))])
    let answer = walkAncestors(40, 400, Me, [LeaseChild(leaseId: 7,
      processId: 20,
      startStamp: 350)], reused)
    check answer.kind == iaUnknown
    check answer.reason == iuReusedPid
    check answer.insideLeaseJson ==
      "{\"answer\":\"unknown\",\"reason\":\"reused-pid\"}"

  test "a chain that crosses another uid and matches nothing: not-inside":
    # Every real chain reaches a process of another owner: pid 1.
    let rooted = table([(40'u64, hop(30, 400)), (30'u64, hop(20, 300)),
      (20'u64, hop(1, 200, 0)), (1'u64, hop(0, 1, 0))])
    check walkAncestors(40, 400, Me, [], rooted).kind == iaNotInside

  test "a lease above a hop of another uid is not attributed: other-owner":
    let crossed = table([(40'u64, hop(30, 400)), (30'u64, hop(20, 300, 0)),
      (20'u64, hop(1, 200)), (1'u64, hop(0, 1, 0))])
    let answer = walkAncestors(40, 400, Me, [LeaseChild(leaseId: 7,
      processId: 20,
      startStamp: 200)], crossed)
    check answer.kind == iaUnknown
    check answer.reason == iuOtherOwner

  test "an other-owner answer names no lease, label or owner":
    # The requester learns only that a lease of its own owner lies above a
    # process of another uid: not which lease, nor whose process.
    let crossed = table([(40'u64, hop(30, 400)), (30'u64, hop(20, 300, 0)),
      (20'u64, hop(1, 200)), (1'u64, hop(0, 1, 0))])
    let answer = walkAncestors(40, 400, Me, [LeaseChild(leaseId: 7,
      processId: 20,
      startStamp: 200)], crossed)
    check answer.reason == iuOtherOwner
    check answer.leaseId == 0'u64
    check answer.label == ""
    check answer.insideLeaseJson ==
      "{\"answer\":\"unknown\",\"reason\":\"other-owner\"}"
    check answer.insideLeaseSentence == ""

  test "a hop whose uid cannot be read: unknown, never not-inside":
    var blind = hop(20, 300)
    blind.userKnown = false
    let chain = table([(40'u64, hop(30, 400)), (30'u64, blind),
      (20'u64, hop(1, 200)), (1'u64, hop(0, 1, 0))])
    let answer = walkAncestors(40, 400, Me, [], chain)
    check answer.kind == iaUnknown
    check answer.reason == iuStampUnreadable

  test "a requester that is gone, or a stamp that reads 0: unknown":
    check walkAncestors(41, 410, Me, [], chain).reason == iuGone
    check walkAncestors(41, 410, Me, [], chain).kind == iaUnknown
    let blind = table([(40'u64, hop(30, 400)), (30'u64, hop(20, 0))])
    check walkAncestors(40, 400, Me, [], blind).reason == iuStampUnreadable
    check walkAncestors(0, 400, Me, [], chain).reason == iuStampUnreadable

  test "64 hops without an answer: hop-limit":
    var rows: seq[(uint64, ProcessHop)] = @[]
    for i in 0'u64 ..< 70'u64:
      rows.add((100'u64 + i, hop(101'u64 + i, 1000'u64 - i)))
    let answer = walkAncestors(100, 1000, Me, [], table(rows))
    check answer.kind == iaUnknown
    check answer.reason == iuHopLimit

  test "the matching hop itself of another uid: other-owner, not inside":
    # The uid is decided before the match, on the same hop.
    let theirs = table([(40'u64, hop(30, 400)), (30'u64, hop(20, 300)),
      (20'u64, hop(1, 200, 0)), (1'u64, hop(0, 1, 0))])
    let answer = walkAncestors(40, 400, Me, [LeaseChild(leaseId: 7,
      processId: 20,
      startStamp: 200)], theirs)
    check answer.kind == iaUnknown
    check answer.reason == iuOtherOwner

  test "a peer in another pid namespace is not walked":
    let answer = insideLeaseAnswer(40, 400, Me, true, [LeaseChild(leaseId: 7,
      processId: 40, startStamp: 400)])
    check answer.kind == iaUnknown
    check answer.reason == iuForeignPidNamespace

  test "a request not yet answered reads as unknown, pending":
    check InsideAnswer().isUnknown
    check InsideAnswer().insideLeaseJson ==
      "{\"answer\":\"unknown\",\"reason\":\"pending\"}"

suite "the leases a walk can match":
  test "a lease held in-process is no ancestor of its own client":
    # Its client reported itself as the child: that process holds the lease
    # and asks again; it is not inside it. A launched child's lease stays.
    var daemon: RunQuotaDaemon
    let me = PeerIdentity(processId: 40, userId: Me)
    daemon.leases[1] = LeaseRow(id: leaseId(1), state: leaseStateRunning,
      peer: me, childProcessId: 40, childStartStamp: 400)
    daemon.leases[2] = LeaseRow(id: leaseId(2), state: leaseStateRunning,
      peer: me, childProcessId: 41, childStartStamp: 410)
    let children = daemon.runningLeaseChildren(me)
    check children.len == 2
    check walkAncestors(40, 400, Me, children, chain).kind == iaNotInside

  test "a process its in-process holder launched is inside that lease":
    # 40 holds lease 1 in-process and launched 50, which holds nothing and
    # asks: 50 runs in lease 1's tree. The skip is at hop 0 only.
    # Mutation: the in-process lease skipped at every hop.
    var daemon: RunQuotaDaemon
    let holder = PeerIdentity(processId: 40, userId: Me)
    daemon.leases[1] = LeaseRow(id: leaseId(1), state: leaseStateRunning,
      peer: holder, childProcessId: 40, childStartStamp: 400)
    let tree = table([(50'u64, hop(40, 500)), (40'u64, hop(30, 400)),
      (30'u64, hop(20, 300)), (20'u64, hop(1, 200)), (1'u64, hop(0, 1))])
    let answer = walkAncestors(50, 500, Me,
      daemon.runningLeaseChildren(PeerIdentity(processId: 50, userId: Me)),
      tree)
    check answer.kind == iaInside
    check answer.leaseId == 1'u64

  test "a child its client launched under a second lease is still inside it":
    # The client 40 holds lease 1 in-process and launched 41 under lease 2;
    # a request from 50, below 41, is inside lease 2.
    var daemon: RunQuotaDaemon
    let client = PeerIdentity(processId: 40, userId: Me)
    daemon.leases[1] = LeaseRow(id: leaseId(1), state: leaseStateRunning,
      peer: client, childProcessId: 40, childStartStamp: 400)
    daemon.leases[2] = LeaseRow(id: leaseId(2), state: leaseStateRunning,
      peer: client, childProcessId: 41, childStartStamp: 410)
    let tree = table([(50'u64, hop(41, 500)), (41'u64, hop(40, 410)),
      (40'u64, hop(30, 400)), (30'u64, hop(20, 300)), (20'u64, hop(1, 200)),
      (1'u64, hop(0, 1))])
    let answer = walkAncestors(50, 500, Me,
      daemon.runningLeaseChildren(PeerIdentity(processId: 50, userId: Me)),
      tree)
    check answer.kind == iaInside
    check answer.leaseId == 2'u64

suite "the walk runs outside the daemon lock":
  when defined(linux):
    test "every hop is read while the lock is free":
      # Only the running leases' children are copied under the lock. A reader
      # that tries the lock at each hop finds it free, and it is called.
      # Mutations: the walk under the lock (a hop finds it held); no walk at
      # all (no hop is read).
      privateAccess(SharedDaemon)
      initLock(sharedDaemon.lock)
      sharedDaemon.daemon.leases[7] = LeaseRow(id: leaseId(7),
        state: leaseStateRunning, peer: PeerIdentity(processId: 5, userId: Me),
        childProcessId: 20, childStartStamp: 200)
      var hops = 0
      var held = 0
      let reader: HopReader = proc (processId: uint64): ProcessHop {.closure,
          gcsafe.} =
        {.cast(gcsafe).}:
          inc hops
          if tryAcquire(sharedDaemon.lock):
            release(sharedDaemon.lock)
          else:
            inc held
          chain(processId)
      # AT THE CALL SITE: the frame loop's own call, as a host-lease request
      # makes it. A frame of any other kind walks nothing.
      var context = ConnectionContext(peer: PeerIdentity(processId: 40,
        userId: Me), peerStartStamp: 400)
      context.walkBeforeTheLock(rqStatusRequest, reader)
      check hops == 0
      check context.insideAnswer.kind == iaPending
      context.walkBeforeTheLock(rqRequestLease, reader)
      check hops == 3
      check held == 0
      check context.insideAnswer.kind == iaInside
      check context.insideAnswer.leaseId == 7'u64
      hops = 0
      context.walkBeforeTheLock(rqOfferCandidates, reader)
      check hops == 3
      check held == 0
      sharedDaemon.daemon.leases.del(7)
  else:
    # ELSEWHERE THE WALK IS NOT BUILT (`insideLeaseAnswer` walks only when
    # defined(linux)): no hop is read, not even through a reader a test
    # gives, and a host-lease request's answer is unknown, for a stamp no
    # hop could be read for. A frame of any other kind still walks nothing.
    test "elsewhere no hop is read: unknown, stamp-unreadable":
      privateAccess(SharedDaemon)
      initLock(sharedDaemon.lock)
      sharedDaemon.daemon.leases[7] = LeaseRow(id: leaseId(7),
        state: leaseStateRunning, peer: PeerIdentity(processId: 5, userId: Me),
        childProcessId: 20, childStartStamp: 200)
      var hops = 0
      let reader: HopReader = proc (processId: uint64): ProcessHop {.closure,
          gcsafe.} =
        {.cast(gcsafe).}:
          inc hops
          chain(processId)
      var context = ConnectionContext(peer: PeerIdentity(processId: 40,
        userId: Me), peerStartStamp: 400)
      context.walkBeforeTheLock(rqStatusRequest, reader)
      check hops == 0
      check context.insideAnswer.kind == iaPending
      for kind in [rqRequestLease, rqOfferCandidates]:
        context.walkBeforeTheLock(kind, reader)
        check hops == 0
        check context.insideAnswer.kind == iaUnknown
        check context.insideAnswer.reason == iuStampUnreadable
        check context.insideAnswer.shownReason == iuStampUnreadable
      sharedDaemon.daemon.leases.del(7)

suite "reading one hop":
  # A stat line: pid, (comm), state, ppid, then fields 5..21, then
  # starttime (field 22) and more.
  proc statLine(comm: string; ppid, start: int): string =
    var tail: seq[string] = @[]
    for field in 5 .. 21:
      tail.add($field)
    "4242 (" & comm & ") S " & $ppid & " " & tail.join(" ") & " " & $start &
      " 999 0"

  test "ppid and starttime are counted from the LAST ')'":
    let plain = parseStatHop(statLine("sh", 17, 5000))
    check plain.ok
    check plain.parentId == 17'u64
    check plain.startStamp == 5000'u64
    # A command name built to shift the fields: without the last ')' the
    # ppid would read as 1 and the stamp as another field.
    let crafted = parseStatHop(statLine("x) S 1 2 3 (y", 17, 5000))
    check crafted.ok
    check crafted.parentId == 17'u64
    check crafted.startStamp == 5000'u64

  test "a stat text cut short or with no ')' is not read":
    check not parseStatHop("4242 sh S 17").ok
    check not parseStatHop("4242 (sh) S 17 5 6").ok

  test "the uid is the REAL one, not the effective one":
    let uid = parseRealUid("Name:\tsh\nUid:\t1000\t0\t0\t0\nGid:\t100\n")
    check uid.ok
    check uid.userId == 1000'u64
    check not parseRealUid("Name:\tsh\n").ok

suite "the waiting detail of an inside request":
  let waits = diagnostic(diagDenied, "waiting for resource budget",
    "cpu 1000 of 2000 free")

  test "an inside request keeps its message and gains the sentence":
    let lease = LeaseRow(queueDiagnostic: waits, insideLease: InsideAnswer(
      kind: iaInside, leaseId: 7, label: "outer"))
    let shown = lease.leaseDecision(leaseDecisionQueued).diagnostic
    check shown.message == waits.message
    check shown.detail.startsWith(waits.detail & "; ")
    check "this request comes from inside lease 7 (\"outer\") and names " &
      "no parent" in shown.detail
    check "RUNQUOTA_PARENT_LEASE" in shown.detail

  test "any other answer adds nothing":
    for answer in [InsideAnswer(kind: iaNotInside), InsideAnswer(),
        unknownAnswer(iuHopLimit)]:
      let lease = LeaseRow(queueDiagnostic: waits, insideLease: answer)
      check lease.leaseDecision(leaseDecisionQueued).diagnostic.detail ==
        waits.detail
