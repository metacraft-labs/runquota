## The first-run memory cap (basis `budget`) leaves out the memory other
## classes keep: B − H, where H is the memory every OTHER lease holds plus
## the reserved memory of every class the lease is not in that the class
## does not hold. Reserved memory is never lent, so a lease outside a class
## may not be capped above what admission could ever grant it.
##
## Why: the `budget` cap is the memory admission had not promised to anyone
## else when the lease was granted, and admission (`fitsNow`, through
## `protectedFrom`) keeps every other class's unheld reserved memory from a
## request. A cap that left that memory in would sit above anything
## admission could ever grant the lease.
##
## * test_first_run_cap_excludes_an_idle_reservation: 8 GiB host, class `ci`
##   reserves 4 GiB and holds nothing; an unclassed first-run lease of 1 GiB
##   gets a cap of at most 4 GiB (it got 8 GiB before the fix).
## * test_first_run_cap_counts_a_partly_held_reservation_once: `ci` reserves
##   4 GiB and holds 1 GiB of it; an unclassed first-run lease is capped at
##   exactly 8 − (1 + 3) = 4 GiB. The memory `ci` holds is counted once, as
##   another lease's memory, not again as part of the reservation.
## * Control, test_first_run_cap_without_reservation_is_the_budget: the same
##   lease on a host with no reservation gets 8 GiB, basis `budget`.
## * Control, test_class_lease_cap_includes_its_own_reservation: a first-run
##   lease of `ci` itself may use its own reservation: cap 8 GiB.
##
## NO MOCKS: a real `RunQuotaDaemon` object; the lease is queued and granted
## through the daemon's own admission pass, as a request handler does, and
## the cap read is the one the grant computed.

import std/[os, tables, unittest]

import runquota_core
import runquota_protocol
import runquota_ipc
import runquota_daemon {.all.}
import runquota_daemon/host_config

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  Cpu = 1000'u32

proc testDaemon(tag: string;
                reservations: openArray[(string, ClassReservation)] = []):
                RunQuotaDaemon =
  let root = getTempDir() / ("runquota-firstcap-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  var table = initOrderedTable[string, ClassReservation]()
  for (name, r) in reservations:
    table[name] = r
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
    admissionMaxWaitMillis: 120_000'i64,
    reservations: table,
    oversubscriptionPermille: 0'u32))

proc session(daemon: var RunQuotaDaemon; id: uint64; group: string;
             className = ""): SessionId =
  let key = daemon.joinSessionGroup(PeerIdentity(),
    SessionGroupDeclaration(name: group, priority: sessionPriorityNormal,
      className: className))
  daemon.sessions[id] = SessionRow(id: sessionId(id), name: group,
    groupKey: key)
  sessionId(id)

proc firstRunCap(daemon: var RunQuotaDaemon; session: SessionId;
                 memory: uint64): GrantMemoryCap =
  ## Queue a lease for a command with no learned row and no declaration,
  ## run the admission pass, and return the cap its grant carries.
  var reason = ""
  let resources = resourceVector(milliCpu(Cpu), bytes(memory))
  doAssert daemon.possible(resources, "?", reason,
    daemon.sessionClass(session)), reason
  let lease = daemon.createQueuedLease(session, 1'u64, "t", "first-run",
    resources, priorityNormal, leasePurposeWork)
  discard daemon.tryPromoteQueued()
  doAssert daemon.leases[lease.id.value].state.isResourceActive
  daemon.leases[lease.id.value].memoryCap

suite "the first-run memory cap and class reservations":
  test "test_first_run_cap_excludes_an_idle_reservation":
    var daemon = testDaemon("idle", [("ci",
      ClassReservation(cpuMilli: 0, memoryBytes: 4'u64 * GiB, lend: true))])
    let other = daemon.session(1, "other")
    let cap = daemon.firstRunCap(other, 1'u64 * GiB)
    check cap.known
    check cap.basis == mcbBudget
    # 8 GiB budget, nothing held, 4 GiB kept for `ci`: at most 4 GiB.
    checkpoint "cap granted outside `ci`: " & $cap.capBytes & " bytes"
    check cap.capBytes <= 4'u64 * GiB

  test "test_first_run_cap_counts_a_partly_held_reservation_once":
    var daemon = testDaemon("partial", [("ci",
      ClassReservation(cpuMilli: 0, memoryBytes: 4'u64 * GiB, lend: true))])
    let ci = daemon.session(1, "job", "ci")
    discard daemon.firstRunCap(ci, 1'u64 * GiB)
    check daemon.classUsage.getOrDefault("ci", MachineUsage()).memory ==
      1'u64 * GiB
    let other = daemon.session(2, "other")
    let cap = daemon.firstRunCap(other, 1'u64 * GiB)
    check cap.known
    check cap.basis == mcbBudget
    # 8 GiB budget less the 1 GiB the `ci` lease holds less the 3 GiB of
    # `ci`'s reservation it does not hold.
    checkpoint "cap granted outside `ci`: " & $cap.capBytes & " bytes"
    check cap.capBytes == 4'u64 * GiB

  test "test_first_run_cap_without_reservation_is_the_budget":
    var daemon = testDaemon("none")
    let other = daemon.session(1, "other")
    let cap = daemon.firstRunCap(other, 1'u64 * GiB)
    check cap.known
    check cap.basis == mcbBudget
    check cap.capBytes == 8'u64 * GiB

  test "test_class_lease_cap_includes_its_own_reservation":
    var daemon = testDaemon("own", [("ci",
      ClassReservation(cpuMilli: 0, memoryBytes: 4'u64 * GiB, lend: true))])
    let ci = daemon.session(1, "job", "ci")
    let cap = daemon.firstRunCap(ci, 1'u64 * GiB)
    check cap.known
    check cap.basis == mcbBudget
    check cap.capBytes == 8'u64 * GiB
