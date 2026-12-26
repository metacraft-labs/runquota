## A sized sub-lease is raised only by a learned figure its own owner taught.
##
## What an engine's action declares is a reservation that the command's
## learned figure may raise (`sizedSubLeaseBytes`). For a sized sub-lease
## that figure counts only when the session's own owner alone taught the
## row (`LearnedEstimateRow.taughtBy`); otherwise the declaration stands. A
## host lease reads the row as before. What is asserted, each with the
## mutation it fails under:
##
## * THE OWNER'S OWN FIGURE RAISES IT. A row only alice taught raises
##   alice's sized request above its declaration. Mutation: never using the
##   figure for a sub-lease.
## * A ROW ANOTHER OWNER ALSO TAUGHT DOES NOT. After bob teaches the same
##   row (same session name, same command), alice's sized request holds its
##   declaration, and nothing when it declares nothing. Mutation: dropping
##   the owner rule, or not passing it from `sizedSubLeaseBytes`.
## * A ROW NOBODY IS RECORDED FOR DOES NOT, and neither does a session whose
##   owner is not known. Mutation: treating an empty `taughtBy`, or an
##   unknown owner, as the session's own.
## * A HOST LEASE IS AS BEFORE: it is raised by each of those rows.
##   Mutation: applying the owner rule to host leases.
##
## No mocks: the daemon's own learn path (`updateEstimateFromFinish`) and
## its admission sizing.

import std/[options, os, tables, unittest]

import runquota_core
import runquota_core/sqlite_inproc
import runquota_daemon {.all.}
import runquota_ipc
import runquota_persistence
import runquota_protocol

const MiB = 1024'u64 * 1024'u64

proc peerOf(uid: uint64): PeerIdentity =
  ## A credentialed peer; POSIX derives the owner from the uid, Windows from
  ## the SID.
  PeerIdentity(kind: peerIdentityProcess, userId: uid,
    sid: "S-1-5-21-1000-2000-3000-" & $uid)

let
  alice = peerOf(1001'u64)
  bob = peerOf(1002'u64)
  nobody = PeerIdentity()

proc testDaemon(root: string): RunQuotaDaemon =
  initDaemon(DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(4000),
    memoryBytes: bytes(8_000_000_000'u64),
    ioSlots: 8'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 64,
    observationDbPath: root / "observations.db"))

proc openSession(daemon: var RunQuotaDaemon; id: uint64; name: string;
                 peer: PeerIdentity) =
  daemon.sessions[id] = SessionRow(id: sessionId(id), name: name, peer: peer)

proc teach(daemon: var RunQuotaDaemon; session: uint64; command: string;
           peer: PeerIdentity; peak: uint64) =
  ## Three finished leases of `command` in `session` with the same peak:
  ## enough for a learned figure.
  for run in 0 ..< 3:
    let lease = LeaseRow(sessionId: sessionId(session),
      commandStatsId: command, peer: peer,
      resources: resourceVector(milliCpu(1000), bytes(64'u64 * MiB)))
    daemon.updateEstimateFromFinish(lease, LeaseFinishedMessage(
      sessionId: sessionId(session), peakMemoryBytes: peak), false)

proc asked(memory: uint64): ResourceVector =
  resourceVector(milliCpu(1000), bytes(memory))

proc hostFigure(daemon: RunQuotaDaemon; session: uint64; command: string;
                memory: uint64): uint64 =
  daemon.effectiveResources(sessionId(session), command, asked(memory),
    ClientEstimate()).memory.value

suite "a sized sub-lease counts only its own owner's figure":
  let root = getTempDir() / ("rq-sized-own-figure-" & $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  var daemon = testDaemon(root)

  test "the owner's own figure raises the declaration":
    daemon.openSession(1, "build", alice)
    daemon.teach(1, "cc", alice, 600 * MiB)
    let learned = daemon.estimates[estimateTableKey("session:build",
      "cc")].conservativeMemoryBytes
    # The row has a figure above the declaration: the checks are not vacuous.
    check learned > 100 * MiB
    check daemon.sizedSubLeaseBytes(sessionId(1), "cc", asked(100 * MiB)) ==
      learned
    check daemon.sizedSubLeaseBytes(sessionId(1), "cc", asked(0)) == learned
    check daemon.hostFigure(1, "cc", 100 * MiB) == learned

  test "a row another owner also taught leaves the declaration":
    daemon.openSession(2, "build", bob)
    daemon.teach(2, "cc", bob, 600 * MiB)
    let row = daemon.estimates[estimateTableKey("session:build", "cc")]
    check row.taughtBy.len == 2
    check daemon.sizedSubLeaseBytes(sessionId(1), "cc", asked(100 * MiB)) ==
      100 * MiB
    check daemon.sizedSubLeaseBytes(sessionId(1), "cc", asked(0)) == 0
    check daemon.sizedSubLeaseBytes(sessionId(2), "cc", asked(100 * MiB)) ==
      100 * MiB
    # A host lease reads the row as before.
    check daemon.hostFigure(1, "cc", 100 * MiB) == row.conservativeMemoryBytes
    check row.conservativeMemoryBytes > 100 * MiB

  test "a row nobody is recorded for, or an unknown owner, leaves it":
    daemon.openSession(3, "old", nobody)
    daemon.teach(3, "ld", nobody, 600 * MiB)
    let row = daemon.estimates[estimateTableKey("session:old", "ld")]
    check row.taughtBy.len == 0
    check row.conservativeMemoryBytes > 100 * MiB
    daemon.openSession(4, "old", alice)
    check daemon.sizedSubLeaseBytes(sessionId(4), "ld", asked(100 * MiB)) ==
      100 * MiB
    check daemon.hostFigure(4, "ld", 100 * MiB) == row.conservativeMemoryBytes
    # alice's own row, read from a session whose owner is not known.
    daemon.openSession(5, "mine", alice)
    daemon.teach(5, "as", alice, 600 * MiB)
    daemon.openSession(6, "mine", nobody)
    check daemon.sizedSubLeaseBytes(sessionId(5), "as", asked(100 * MiB)) >
      100 * MiB
    check daemon.sizedSubLeaseBytes(sessionId(6), "as", asked(100 * MiB)) ==
      100 * MiB

  stopEstimateStore(daemon.estimateStore)
  closePooledConnections()
  removeDir(root)
