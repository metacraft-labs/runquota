## The log of requests made from inside a lease is bounded by the live
## leases.
##
## The daemon logs one line per (lease, requesting session) the first time a
## request of that session is answered `inside` that lease, and keeps the
## pairs it logged so it logs each once. A pair goes when its lease leaves the
## table, so the set holds pairs of live leases only and does not grow for as
## long as the daemon runs.
##
## * A pair is kept while its lease lives: the requesting request leaving
##   does not drop it, and the same session asking again adds nothing.
## * The lease leaving drops every pair of it, and no other lease's.
##   Mutation: the pairs never dropped -- the set keeps them.
## * An answer naming a lease that has left, or that now has another child,
##   is stored as `unknown` / `gone`, and is neither counted nor logged: the
##   walk ran outside the lock. Mutation: accepted unchecked.
## * A request granted at once is neither counted nor logged.
##
## NO MOCKS: a real `RunQuotaDaemon`, its real lease table and the real
## removal path (`removeLeaseFromTable`).

import std/[os, sets, strutils, tables, unittest]

import runquota_core
import runquota_ipc
import runquota_protocol
import runquota_daemon {.all.}
import runquota_daemon/host_administrator
import runquota_daemon/inside_lease

const GiB = 1024'u64 * 1024'u64 * 1024'u64

let root = getTempDir() / ("runquota-selfwaitlog-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

proc testDaemon(): RunQuotaDaemon =
  initDaemon(DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(4000),
    memoryBytes: bytes(8'u64 * GiB),
    ioSlots: 64'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    pressureSource: pressureSourceUnavailable,
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.db",
    admissionMaxWaitMillis: 120_000'i64))

proc session(daemon: var RunQuotaDaemon; id: uint64): SessionId =
  let key = daemon.joinSessionGroup(PeerIdentity(),
    SessionGroupDeclaration(name: "g" & $id, priority: sessionPriorityNormal))
  daemon.sessions[id] = SessionRow(id: sessionId(id), name: "s" & $id,
    groupKey: key)
  sessionId(id)

proc queue(daemon: var RunQuotaDaemon; session: SessionId;
    label: string): uint64 =
  daemon.createQueuedLease(session, 1'u64, label, "", resourceVector(
    milliCpu(1000), bytes(64'u64 * 1024 * 1024)), priorityNormal,
    leasePurposeWork).id.value

proc running(daemon: var RunQuotaDaemon; session: SessionId; label: string;
             pid, stamp: uint64): uint64 =
  result = daemon.queue(session, label)
  daemon.leases[result].state = leaseStateRunning
  daemon.leases[result].childProcessId = pid
  daemon.leases[result].childStartStamp = stamp

proc insideOf(daemon: RunQuotaDaemon; named: uint64): InsideAnswer =
  ## The answer a walk gives when it matched `named`'s child.
  InsideAnswer(kind: iaInside, leaseId: named,
    childProcessId: daemon.leases[named].childProcessId,
    childStartStamp: daemon.leases[named].childStartStamp)

proc ask(daemon: var RunQuotaDaemon; session: SessionId; label: string;
         answer: InsideAnswer): uint64 =
  ## One request of `session`, stored and noted as the frame loop does.
  result = daemon.queue(session, label)
  daemon.storeInsideLease(result, answer)
  daemon.noteSelfWaits([result])

suite "the self-wait log is bounded by the live leases":
  test "a lease's sessions stay while it lives and go when it leaves":
    var daemon = testDaemon()
    let outerSession = daemon.session(1)
    let innerSession = daemon.session(2)
    let outer = daemon.running(outerSession, "outer", 4001, 70)
    let other = daemon.running(outerSession, "other", 4002, 71)
    let first = daemon.ask(innerSession, "inner-1", daemon.insideOf(outer))
    discard daemon.ask(innerSession, "inner-elsewhere", daemon.insideOf(other))
    check daemon.leases[first].insideLease.label == "outer"
    check 2'u64 in daemon.selfWaitsLogged.getOrDefault(outer)
    check 2'u64 in daemon.selfWaitsLogged.getOrDefault(other)
    # The asking request leaves; the same session asks again: still logged
    # once, counted again.
    daemon.removeLeaseFromTable(first)
    discard daemon.ask(innerSession, "inner-2", daemon.insideOf(outer))
    check daemon.selfWaitsLogged.getOrDefault(outer).len == 1
    check daemon.selfWaitsTotal == 3'u64
    # The outer lease leaves: its entry goes, the other lease's stays.
    daemon.removeLeaseFromTable(outer)
    check outer notin daemon.selfWaitsLogged
    check other in daemon.selfWaitsLogged
    daemon.removeLeaseFromTable(other)
    check daemon.selfWaitsLogged.len == 0

  test "an answer naming a lease that left, or another child, is gone":
    # The walk ran outside the lock; the lease it matched may have ended.
    # Mutation: the answer is accepted without that check.
    var daemon = testDaemon()
    let outerSession = daemon.session(1)
    let innerSession = daemon.session(2)
    let outer = daemon.running(outerSession, "outer", 4001, 70)
    let matched = daemon.insideOf(outer)
    daemon.removeLeaseFromTable(outer)
    let late = daemon.ask(innerSession, "late", matched)
    check daemon.leases[late].insideLease.kind == iaUnknown
    check daemon.leases[late].insideLease.reason == iuGone
    let restarted = daemon.running(outerSession, "restarted", 4003, 72)
    var stale = daemon.insideOf(restarted)
    stale.childStartStamp = 60
    let staleAsk = daemon.ask(innerSession, "stale", stale)
    check daemon.leases[staleAsk].insideLease.reason == iuGone
    check daemon.selfWaitsTotal == 0'u64
    check daemon.selfWaitsLogged.len == 0

  test "a request granted at once is neither counted nor logged":
    # It waited for nothing. Mutation: counted when stored.
    var daemon = testDaemon()
    let outerSession = daemon.session(1)
    let innerSession = daemon.session(2)
    let outer = daemon.running(outerSession, "outer", 4001, 70)
    let request = daemon.queue(innerSession, "at-once")
    daemon.storeInsideLease(request, daemon.insideOf(outer))
    daemon.leases[request].state = leaseStateGranted
    daemon.noteSelfWaits([request])
    check daemon.leases[request].insideLease.kind == iaInside
    check daemon.selfWaitsTotal == 0'u64
    check daemon.selfWaitsLogged.len == 0

  test "an inside request whose lease has left is no longer shown or counted":
    # Stored while its lease ran; the lease then finishes, or leaves the
    # table. Mutation: the stored answer is read as it was stored.
    var daemon = testDaemon()
    let outerSession = daemon.session(1)
    let innerSession = daemon.session(2)
    let outer = daemon.running(outerSession, "outer", 4001, 70)
    let waiting = daemon.ask(innerSession, "waiting", daemon.insideOf(outer))
    check daemon.leases[waiting].state == leaseStateQueued
    check daemon.selfWaitCounts().inside == 1
    check "\"answer\":\"inside\"" in daemon.leasesJson(
      Viewer(administrator: true))
    daemon.leases[outer].state = leaseStateFinished
    check daemon.selfWaitCounts().inside == 0
    check daemon.selfWaitCounts().unknown == 1
    let shown = daemon.leasesJson(Viewer(administrator: true))
    check "\"answer\":\"inside\"" notin shown
    check "\"reason\":\"gone\"" in shown
    daemon.removeLeaseFromTable(outer)
    check daemon.selfWaitCounts().inside == 0

removeDir(root)
