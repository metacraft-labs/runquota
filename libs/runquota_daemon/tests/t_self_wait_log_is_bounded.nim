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
##
## NO MOCKS: a real `RunQuotaDaemon`, its real lease table and the real
## removal path (`removeLeaseFromTable`).

import std/[os, sets, tables, unittest]

import runquota_core
import runquota_ipc
import runquota_protocol
import runquota_daemon {.all.}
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

suite "the self-wait log is bounded by the live leases":
  test "a lease's pairs stay while it lives and go when it leaves":
    var daemon = testDaemon()
    let outerSession = daemon.session(1)
    let innerSession = daemon.session(2)
    let outer = daemon.queue(outerSession, "outer")
    let other = daemon.queue(outerSession, "other")
    let first = daemon.queue(innerSession, "inner-1")
    daemon.storeInsideLease(first, InsideAnswer(kind: iaInside,
      leaseId: outer, label: "outer"))
    let elsewhere = daemon.queue(innerSession, "inner-elsewhere")
    daemon.storeInsideLease(elsewhere, InsideAnswer(kind: iaInside,
      leaseId: other, label: "other"))
    check (outer, 2'u64) in daemon.selfWaitsLogged
    check (other, 2'u64) in daemon.selfWaitsLogged
    # The asking request leaves; the same session asks again: still one pair.
    daemon.removeLeaseFromTable(first)
    let second = daemon.queue(innerSession, "inner-2")
    daemon.storeInsideLease(second, InsideAnswer(kind: iaInside,
      leaseId: outer, label: "outer"))
    check daemon.selfWaitsLogged.len == 2
    check daemon.selfWaitsTotal == 3'u64
    # The outer lease leaves: its pair goes, the other lease's stays.
    daemon.removeLeaseFromTable(outer)
    check (outer, 2'u64) notin daemon.selfWaitsLogged
    check (other, 2'u64) in daemon.selfWaitsLogged
    daemon.removeLeaseFromTable(other)
    check daemon.selfWaitsLogged.len == 0

removeDir(root)
