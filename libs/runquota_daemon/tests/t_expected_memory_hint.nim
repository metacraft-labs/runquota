## The expected peak (`ExpectedMemory`, protocol minor 20) in
## `effectiveResources`: a hint a client states for a command RunQuota has
## not yet measured.
##
## THE RULE, one case each:
##
## * no learned row for the command in the session's scope: the effective
##   memory is the larger of the reservation and the hint, and the hint is
##   reported as applied only when it was the larger;
## * a learned row with a non-zero memory figure: the hint STILL sizes
##   admission, larger or smaller than the learned figure (operator
##   decision 2026-12-10: an explicit declaration wins for admission; the
##   learned figure keeps setting the cap). The row itself is untouched;
## * a learned row whose memory figure is still zero counts as no history;
## * a request with no command stats id has no key, so never has history:
##   the hint applies;
## * a supplied client estimate is used exactly as sent, and the hint is not
##   consulted;
## * the hint is not capped at the machine budget (unlike a learned figure):
##   `possible` refuses one no machine can hold.
##
## Pure daemon state, built the way `t_learned_estimate_capped_at_capacity`
## builds it: a real `RunQuotaDaemon` over scratch stores, with a learned row
## placed in its table directly instead of grown from finishes. That is the
## state a finish leaves (`updateEstimateFromFinish` writes exactly this
## row), and growing it from real finishes would test the learning rules,
## which have their own tests, rather than admission. No mocks.

import std/[os, strutils, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_protocol
import runquota_persistence

const
  MiB = 1024'u64 * 1024'u64
  GiB = 1024'u64 * MiB
  Budget = 16'u64 * GiB
  Reservation = 128'u64 * MiB

proc testDaemon(root: string): RunQuotaDaemon =
  removeDir(root)
  createDir(root)
  let config = DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(4000),
    memoryBytes: bytes(Budget),
    ioSlots: 8'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.db")
  initDaemon(config)

proc seedLearned(daemon: var RunQuotaDaemon; session: SessionRow;
                 commandStatsId: string; memory: uint64) =
  let key = estimateTableKey(sessionScope(session), commandStatsId)
  daemon.estimates[key] = LearnedEstimateRow(
    scope: sessionScope(session),
    commandStatsId: commandStatsId,
    conservativeMemoryBytes: memory,
    recentPeakMemoryBytes: memory,
    sampleCount: 1'u32)

proc hint(bytes: uint64): ExpectedMemory =
  ExpectedMemory(present: true, bytes: bytes)

template withDaemon(tag: string; body: untyped) =
  let root = getTempDir() / ("runquota-expected-memory-" & tag)
  defer:
    try: removeDir(root) except CatchableError: discard
  var daemon {.inject.} = testDaemon(root)
  let session {.inject.} = SessionRow(id: sessionId(7'u64),
    name: "runquota run")
  daemon.sessions[session.id.value] = session
  let requested {.inject.} =
    resourceVector(milliCpu(1000), bytes(Reservation))
  body

suite "the expected peak sizes admission, with or without a learned figure":

  test "no learned row: the hint is the effective memory":
    withDaemon("no-row"):
      var applied = false
      let effective = daemon.effectiveResources(session.id, "fresh",
        requested, ClientEstimate(), hint(3'u64 * GiB), applied)
      check effective.memory.value == 3'u64 * GiB
      check applied
      # The CPU and the rest of the vector are the request's.
      check effective.cpu.value == 1000'u32

  test "no learned row: a hint below the reservation leaves the reservation":
    withDaemon("no-row-small"):
      var applied = true
      let effective = daemon.effectiveResources(session.id, "fresh",
        requested, ClientEstimate(), hint(16'u64 * MiB), applied)
      check effective.memory.value == Reservation
      check not applied

  test "no hint and no row: exactly the reservation, nothing applied":
    withDaemon("no-hint"):
      var applied = true
      let effective = daemon.effectiveResources(session.id, "fresh",
        requested, ClientEstimate(), ExpectedMemory(), applied)
      check effective.memory.value == Reservation
      check not applied

  test "a hint LARGER than the learned figure sizes admission":
    withDaemon("row-larger-hint"):
      daemon.seedLearned(session, "known", 900'u64 * MiB)
      var applied = false
      let effective = daemon.effectiveResources(session.id, "known",
        requested, ClientEstimate(), hint(4'u64 * GiB), applied)
      check effective.memory.value == 4'u64 * GiB
      check applied

  test "a hint SMALLER than the learned figure sizes admission":
    # A shared key's learned figure may belong to unlike runs; the caller's
    # statement about this run wins. Mutation: the old "ignored once the key
    # has history" admits at 900 MiB.
    withDaemon("row-smaller-hint"):
      daemon.seedLearned(session, "known", 900'u64 * MiB)
      var applied = false
      let effective = daemon.effectiveResources(session.id, "known",
        requested, ClientEstimate(), hint(300'u64 * MiB), applied)
      check effective.memory.value == 300'u64 * MiB
      check applied
      # The learned row is not touched by the hint.
      check daemon.estimates[estimateTableKey(sessionScope(session),
        "known")].conservativeMemoryBytes == 900'u64 * MiB

  test "the xps-nixos push: --mem 12 admits at 12 GiB over a learned 23.72":
    # xps-nixos, 2026-12-10: `heavy/git-push@agent-harbor` had learned
    # 25 473 648 640 bytes (1.25 x a failed run's pooled tree peak), so
    # every push waited for 25.7 GiB of host memory although heavy-slot
    # passed --mem 12. The learned figure is clamped to this daemon's
    # 16 GiB budget; the declaration still wins.
    withDaemon("xps-push"):
      daemon.seedLearned(session, "heavy/git-push@agent-harbor",
        25_473_648_640'u64)
      var applied = false
      let effective = daemon.effectiveResources(session.id,
        "heavy/git-push@agent-harbor", requested, ClientEstimate(),
        hint(12'u64 * GiB), applied)
      check effective.memory.value == 12'u64 * GiB
      check applied

  test "a learned row and a hint below the reservation: the reservation":
    withDaemon("row-below-reservation"):
      daemon.seedLearned(session, "tiny", 4'u64 * GiB)
      var applied = true
      let effective = daemon.effectiveResources(session.id, "tiny",
        requested, ClientEstimate(), hint(16'u64 * MiB), applied)
      check effective.memory.value == Reservation
      check not applied

  test "a learned row with a zero memory figure counts as no history":
    withDaemon("row-zero"):
      daemon.seedLearned(session, "unmeasured", 0'u64)
      var applied = false
      let effective = daemon.effectiveResources(session.id, "unmeasured",
        requested, ClientEstimate(), hint(2'u64 * GiB), applied)
      check effective.memory.value == 2'u64 * GiB
      check applied

  test "another scope's learned row is not this session's history":
    withDaemon("other-scope"):
      let other = SessionRow(id: sessionId(8'u64), name: "reprobuild action")
      daemon.sessions[other.id.value] = other
      daemon.seedLearned(other, "shared-key", 900'u64 * MiB)
      var applied = false
      let effective = daemon.effectiveResources(session.id, "shared-key",
        requested, ClientEstimate(), hint(2'u64 * GiB), applied)
      check effective.memory.value == 2'u64 * GiB
      check applied

  test "an empty command stats id has no history: the hint applies":
    withDaemon("no-key"):
      var applied = false
      let effective = daemon.effectiveResources(session.id, "",
        requested, ClientEstimate(), hint(2'u64 * GiB), applied)
      check effective.memory.value == 2'u64 * GiB
      check applied

  test "a supplied estimate is used as sent and the hint is not consulted":
    withDaemon("estimate"):
      var applied = true
      let effective = daemon.effectiveResources(session.id, "fresh",
        requested, ClientEstimate(supplied: true, memoryBytes: 512'u64 * MiB),
        hint(3'u64 * GiB), applied)
      check effective.memory.value == 512'u64 * MiB
      check not applied
      # A supplied estimate SMALLER than the reservation is still exact.
      let lower = daemon.effectiveResources(session.id, "fresh",
        requested, ClientEstimate(supplied: true, memoryBytes: 1'u64 * MiB),
        hint(3'u64 * GiB), applied)
      check lower.memory.value == 1'u64 * MiB
      check not applied

  test "a hint above the budget is not capped, and is refused as such":
    withDaemon("over-budget"):
      var applied = false
      let effective = daemon.effectiveResources(session.id, "fresh",
        requested, ClientEstimate(), hint(64'u64 * GiB), applied)
      check effective.memory.value == 64'u64 * GiB
      check applied
      var reason = ""
      check not daemon.possible(effective, "?", reason)
      check "exceeds machine memory budget" in reason

  test "the five-argument form is the request without a hint":
    withDaemon("no-hint-overload"):
      daemon.seedLearned(session, "known", 900'u64 * MiB)
      check daemon.effectiveResources(session.id, "known", requested,
        ClientEstimate()).memory.value == 900'u64 * MiB
      check daemon.effectiveResources(session.id, "fresh", requested,
        ClientEstimate()).memory.value == Reservation
