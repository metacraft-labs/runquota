## The `interactive` group is a CATCH-ALL: every session that declares no
## group joins its user's `interactive` group, so on an agent host it holds
## unrelated work (ssh-started steps, a gate run by hand, a terminal). Two
## rules made it starve every lane of the same user:
##
## * it had priority `high`, so every one of its requests went ahead of
##   every `normal` lane group's;
## * the `arrival` key ranks the group that became busy first, and a
##   catch-all pooling many sessions never stops being busy, so even at
##   `normal` its requests kept the front.
##
## Observed on a shared build host, 2026-12-10: the group had 37 sessions,
## 30 requests queued and 5 running, holding 62 GB. A registered lane had
## no grant all afternoon, its runs queued 28-29 min and timed out, and a
## push's pre-push gate edges waited 44 min.
##
## THE RULE (since 2026-12-10): the catch-all has priority `normal`, and
## each of its requests takes its place in arrival order from its own
## arrival, as if it were a group of its own.
## Mutations: the old `high` default turns (i) red; keeping the group's
## arrival for the catch-all turns (ii) red.
##
## In-process, against the daemon's own admission pass, as
## `t_class_reservation_ledger` does. No mocks.

import std/[os, tables, unittest]

import runquota_core
import runquota_ipc
import runquota_protocol
import runquota_daemon {.all.}

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  Cpu = 1000'u32

var scratchRoots: seq[string] = @[]

proc testDaemon(tag: string): RunQuotaDaemon =
  let root = getTempDir() / ("runquota-catchall-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  scratchRoots.add(root)
  initDaemon(DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(2000),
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
    # No request starves in these cases: the order alone decides.
    admissionMaxWaitMillis: 3_600_000'i64))

proc session(daemon: var RunQuotaDaemon; id: uint64; group: string): SessionId =
  ## A session placed the way `RegisterSession` places one: an empty name
  ## joins the user's catch-all `interactive` group.
  let key = daemon.joinSessionGroup(PeerIdentity(),
    SessionGroupDeclaration(name: group))
  daemon.sessions[id] = SessionRow(id: sessionId(id), name: group,
    groupKey: key)
  sessionId(id)

proc ask(daemon: var RunQuotaDaemon; session: SessionId): uint64 =
  ## One CPU, as a gate's recipe-compile edge asks, and an admission pass.
  let resources = resourceVector(milliCpu(Cpu), bytes(GiB))
  let lease = daemon.createQueuedLease(session, 1'u64, "t", "", resources,
    priorityNormal, leasePurposeWork)
  discard daemon.tryPromoteQueued()
  lease.id.value

proc granted(daemon: RunQuotaDaemon; id: uint64): bool =
  daemon.leases.hasKey(id) and daemon.leases[id].state.isResourceActive

suite "the catch-all group":
  test "it is normal priority, not high (i)":
    var daemon = testDaemon("priority")
    let ssh = daemon.session(1, "")
    check daemon.sessionGroups[daemon.sessions[1'u64].groupKey].name ==
      InteractiveSessionGroup
    check daemon.sessionGroups[daemon.sessions[1'u64].groupKey].priority ==
      sessionPriorityNormal
    discard ssh

  test "a lane's request goes ahead of a later catch-all request (ii)":
    var daemon = testDaemon("arrival")
    let ssh = daemon.session(1, "")
    let lane = daemon.session(2, "ahfix-c")
    # The catch-all fills the host and stays busy from here on.
    let first = daemon.ask(ssh)
    let second = daemon.ask(ssh)
    check daemon.granted(first) and daemon.granted(second)
    # The lane asks, then another ssh-started step asks.
    let laneAsk = daemon.ask(lane)
    let later = daemon.ask(ssh)
    check not daemon.granted(laneAsk)
    check not daemon.granted(later)
    # One CPU frees: the lane asked first, so the lane gets it.
    daemon.releaseLease(leaseId(first))
    discard daemon.tryPromoteQueued()
    check daemon.granted(laneAsk)
    check not daemon.granted(later)

  test "control: a named group keeps its place while it stays busy":
    # The group-arrival rule itself is unchanged for registered groups.
    var daemon = testDaemon("named")
    let busy = daemon.session(1, "lane-a")
    let other = daemon.session(2, "lane-b")
    let first = daemon.ask(busy)
    discard daemon.ask(busy)
    let otherAsk = daemon.ask(other)
    let later = daemon.ask(busy)
    daemon.releaseLease(leaseId(first))
    discard daemon.tryPromoteQueued()
    check daemon.granted(later)
    check not daemon.granted(otherAsk)

for root in scratchRoots:
  removeDir(root)
