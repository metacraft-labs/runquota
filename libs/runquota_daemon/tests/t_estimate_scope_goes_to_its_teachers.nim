## A learned estimate's scope goes only to the owners who taught it.
##
## A learned row's figures are the host's: one command's cost is shared by
## every user who runs it, which is why the estimate path is not scoped by
## owner. Its `scope` is not a figure: it is `session:<name>`, the name of
## the session whose finishes taught the row, an identifying detail of the
## users who ran it (RunQuota-Observation-Store § Scoping on a shared host).
## A row records the owners who taught it (`LearnedEstimateRow.taughtBy`,
## column `taught_by`), and `estimatesJson` names a scope only to those
## owners and to a host administrator. What is asserted, each with the
## mutation it fails under:
##
## * A GUESSED NAME CONFIRMS NOTHING. B opens a session under the name A's
##   rows were taught in and still sees A's row with its scope withheld.
##   Mutation: granting the scope to a caller with an open session of that
##   name (the rule before owners were recorded) names it to B.
## * THE TEACHERS SEE IT. A sees its scope, B sees its own, an administrator
##   sees both. Mutation: an `estimatesJson` that withholds every scope from
##   a non-administrator fails A's and B's own.
## * IT SURVIVES A RESTART. After the store is closed and a new daemon loads
##   it, A still sees its scope and B still does not. Mutation: not writing
##   or not loading `taught_by` withholds A's own scope after the restart.
## * A ROW FROM BEFORE OWNERS WERE RECORDED IS NOBODY'S. Its `taught_by` is
##   empty: only an administrator sees its scope. Mutation: treating an
##   empty list as everybody's names it to A.
##
## No mocks: the daemon's own learn path (`updateEstimateFromFinish`) and its
## real SQLite estimate store, closed and reopened.

import std/[json, options, os, tables, unittest]

import runquota_core
import runquota_core/sqlite_inproc
import runquota_daemon {.all.}
import runquota_daemon/host_administrator
import runquota_ipc
import runquota_persistence
import runquota_protocol

proc peerOf(uid: uint64): PeerIdentity =
  ## A credentialed peer. The SID is what Windows derives the owner from;
  ## POSIX uses the uid. Either way the viewer below is derived from the
  ## same peer, so the test asserts the rule, not one platform's ids.
  PeerIdentity(kind: peerIdentityProcess, userId: uid,
    sid: "S-1-5-21-1000-2000-3000-" & $uid)

proc viewerFor(peer: PeerIdentity): Viewer =
  Viewer(owner: ownerIdOf(peer), administrator: false)

let
  alice = peerOf(1001'u64)
  bob = peerOf(1002'u64)
  administrator = Viewer(administrator: true)

proc testDaemon(root: string): RunQuotaDaemon =
  let config = DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(4000),
    memoryBytes: bytes(8_000_000_000'u64),
    ioSlots: 8'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.db")
  initDaemon(config)

proc openSession(daemon: var RunQuotaDaemon; id: uint64; name: string;
                 peer: PeerIdentity) =
  daemon.sessions[id] = SessionRow(id: sessionId(id), name: name, peer: peer)

proc teach(daemon: var RunQuotaDaemon; session: uint64; command: string;
           peer: PeerIdentity) =
  ## One finished lease of `command` in `session`, with a measured peak:
  ## what makes the daemon learn a row.
  let lease = LeaseRow(sessionId: sessionId(session),
    commandStatsId: command, peer: peer,
    resources: resourceVector(milliCpu(1000), bytes(64'u64 * 1024 * 1024)))
  daemon.updateEstimateFromFinish(lease, LeaseFinishedMessage(
    sessionId: sessionId(session), peakMemoryBytes: 50'u64 * 1024 * 1024))

proc scopes(daemon: RunQuotaDaemon; viewer: Viewer): Table[string, string] =
  ## command id -> the scope the viewer is shown ("" when withheld).
  let answer = parseJson(daemon.estimatesJson(viewer))
  for row in answer["estimates"]:
    let command = row["command_stats_id"].getStr
    if row{"scope_withheld"}.getBool:
      check row["scope"].kind == JNull
      result[command] = ""
    else:
      result[command] = row["scope"].getStr

proc restart(daemon: var RunQuotaDaemon; root: string) =
  ## A clean stop drains every queued row into the store.
  stopEstimateStore(daemon.estimateStore)
  closePooledConnections()
  daemon = testDaemon(root)

suite "a learned estimate's scope goes to the owners who taught it":
  test "teachers and an administrator see it; a guessed name sees nothing":
    let root = getTempDir() / ("rq-estimate-teachers-" &
      $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer:
      closePooledConnections()
      removeDir(root)
    var daemon = testDaemon(root)
    daemon.openSession(1, "alice-private", alice)
    daemon.openSession(2, "bob-own", bob)
    daemon.teach(1, "cmd-a", alice)
    daemon.teach(2, "cmd-b", bob)
    daemon.openSession(4, "legacy", alice)
    daemon.teach(4, "cmd-legacy", alice)
    # The rows were learned: the checks below are not vacuous.
    check daemon.estimates.len == 3
    # BOB GUESSES alice's session name and opens a session under it.
    daemon.openSession(3, "alice-private", bob)

    var bobs = daemon.scopes(viewerFor(bob))
    check bobs["cmd-a"] == ""
    check bobs["cmd-b"] == "session:bob-own"
    var alices = daemon.scopes(viewerFor(alice))
    check alices["cmd-a"] == "session:alice-private"
    check alices["cmd-b"] == ""
    var admins = daemon.scopes(administrator)
    check admins["cmd-a"] == "session:alice-private"
    check admins["cmd-b"] == "session:bob-own"

    # AFTER A RESTART, from the store alone. `legacy` is made a row from
    # before owners were recorded: its `taught_by` is emptied on disk.
    daemon.restart(root)
    let blanked = runSqlite(root / "estimates.db",
      "update learned_estimates set taught_by = '' where scope = " &
      "'session:legacy';")
    check blanked.ok
    daemon.restart(root)
    check daemon.estimates.len == 3
    bobs = daemon.scopes(viewerFor(bob))
    check bobs["cmd-a"] == ""
    check bobs["cmd-b"] == "session:bob-own"
    alices = daemon.scopes(viewerFor(alice))
    check alices["cmd-a"] == "session:alice-private"
    check alices["cmd-legacy"] == ""
    admins = daemon.scopes(administrator)
    check admins["cmd-legacy"] == "session:legacy"
    stopEstimateStore(daemon.estimateStore)
