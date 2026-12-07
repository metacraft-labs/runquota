## A learned estimate's scope goes only to the owners who taught it.
##
## A learned row's figures are the host's: one command's cost is shared by
## every user who runs it, which is why the estimate path is not scoped by
## owner. Its `scope` is not a figure: it is `session:<name>`, the name of
## the session whose finishes taught the row, an identifying detail of the
## users who ran it (RunQuota-Observation-Store § Scoping on a shared host).
## A row records the owners who taught it (`LearnedEstimateRow.taughtBy`,
## column `taught_by`), and `estimatesJson` names a row's scope only to
## the owners who taught THAT row and to a host administrator. What is
## asserted, each with the mutation it fails under:
##
## * A GUESSED NAME DOES NOT NAME ANOTHER OWNER'S ROW. B opens a session
##   under the name A's row was taught in, and even teaches a row of its own
##   there for another command; A's row still comes back withheld to B.
##   Mutations: granting the scope to a caller with an open session of that
##   name (the rule before owners were recorded), or to anyone who taught
##   some row under the scope, names it to B.
## * WITHHELD ROWS COME LAST, AND IN THE ORDER OF WHAT THEY SHOW. A
##   withheld row is listed after every row the viewer may name, and the
##   withheld rows are ordered by their own text (command id first), never
##   by key: in key order a withheld row's place would bound the hidden
##   name. Mutations: listing in key order puts A's `session:alice-private`
##   row before B's `session:bob-own`; not sorting the withheld rows lists
##   A's `session:aaa` row (`zzz-cmd`) before `cmd-a`.
## * A CPU ESTIMATE'S KEY FOLLOWS ITS OWN TEACHERS. A CPU estimate A taught
##   comes back to B with `key` null and `scope_withheld`, and to A and the
##   administrator with its key. Mutation: granting the CPU key to anyone
##   with an owner id (or to anyone who taught a memory row of that scope)
##   names it to B.
##
##   NOT HIDDEN, by the host-wide design of the estimate path: a withheld
##   row shows its command id, and a row's figures are shared by everyone
##   who runs that command under that session name. So B, guessing a name,
##   can confirm it by finishing (or merely being granted) that command in
##   a session of that name: the shared row's figures or its sample count
##   show whether A's row existed.
## * THE TEACHERS SEE IT. A sees its scope, B sees its own, an administrator
##   sees both. Mutation: an `estimatesJson` that withholds every scope from
##   a non-administrator fails A's and B's own.
## * IT SURVIVES A RESTART. After the store is closed and a new daemon loads
##   it, A still sees its scope and B still does not. Mutation: not writing
##   or not loading `taught_by` withholds A's own scope after the restart.
## * THE SESSION THAT SET A ROW'S PEAK FOLLOWS ITS SCOPE. `max_peak_session`
##   is the session the scope names, so it is null wherever the scope is
##   withheld and shown wherever the scope is. Mutation: rendering it
##   unconditionally shows `alice-private` to bob.
## * A ROW FROM BEFORE OWNERS WERE RECORDED IS NOBODY'S. Its `taught_by` is
##   empty: only an administrator sees its scope. Mutation: treating an
##   empty list as everybody's names it to A.
##
## No mocks: the daemon's own learn path (`updateEstimateFromFinish`) and its
## real SQLite estimate store, closed and reopened.

import std/[json, options, os, strutils, tables, unittest]

import runquota_core
import runquota_core/sqlite_inproc
import runquota_daemon {.all.}
import runquota_daemon/cpu_shape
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
    sessionId: sessionId(session), peakMemoryBytes: 50'u64 * 1024 * 1024),
    cvUnknown)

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
    # A row whose key sorts first and whose text sorts last.
    daemon.openSession(5, "aaa", alice)
    daemon.teach(5, "zzz-cmd", alice)
    # A CPU estimate alice taught.
    daemon.foldCpuEstimateFromFinish(LeaseRow(sessionId: sessionId(1),
      commandStatsId: "cmd-cpu", peer: alice,
      resources: resourceVector(milliCpu(1000), bytes(64'u64 * 1024 * 1024))),
      LeaseFinishedMessage(sessionId: sessionId(1), totals: FinishTotals(
        known: true, cpuUserMicros: 900_000'u64, durationMillis: 1_000'u64)),
      cvUnknown)
    check daemon.cpuEstimates.len == 1
    # The rows were learned: the checks below are not vacuous.
    check daemon.estimates.len == 4
    # BOB GUESSES alice's session name, opens a session under it, and
    # teaches a row of its own there for another command.
    daemon.openSession(3, "alice-private", bob)
    daemon.teach(3, "cmd-guess", bob)
    check daemon.estimates.len == 5

    var bobs = daemon.scopes(viewerFor(bob))
    check bobs["cmd-a"] == ""
    check bobs["cmd-b"] == "session:bob-own"
    check bobs["cmd-guess"] == "session:alice-private"
    # Withheld rows last: every named row precedes every withheld one, though
    # `session:alice-private` sorts before `session:bob-own`.
    let bobsAnswer = parseJson(daemon.estimatesJson(viewerFor(bob)))
    var seenWithheld = false
    var withheldCommands: seq[string] = @[]
    for row in bobsAnswer["estimates"]:
      if row{"scope_withheld"}.getBool:
        seenWithheld = true
        withheldCommands.add(row["command_stats_id"].getStr)
      else:
        check not seenWithheld
    check seenWithheld
    check withheldCommands == @["cmd-a", "cmd-legacy", "zzz-cmd"]
    # The CPU estimate alice taught: withheld from bob, named to alice.
    let bobsCpu = bobsAnswer["cpu_estimates"]
    check bobsCpu.len == 1
    check bobsCpu[0]["key"].kind == JNull
    check bobsCpu[0]{"scope_withheld"}.getBool
    check bobsCpu[0]["command_stats_id"].getStr == "cmd-cpu"
    check not ($bobsCpu).contains("alice-private")
    let alicesCpu = parseJson(daemon.estimatesJson(viewerFor(alice)))[
      "cpu_estimates"]
    check alicesCpu[0]["key"].getStr == "session:alice-private\0cmd-cpu"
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
    check daemon.estimates.len == 5
    bobs = daemon.scopes(viewerFor(bob))
    check bobs["cmd-a"] == ""
    check bobs["cmd-b"] == "session:bob-own"
    alices = daemon.scopes(viewerFor(alice))
    check alices["cmd-a"] == "session:alice-private"
    check alices["cmd-legacy"] == ""
    admins = daemon.scopes(administrator)
    check admins["cmd-legacy"] == "session:legacy"
    stopEstimateStore(daemon.estimateStore)

  proc teachPeak(daemon: var RunQuotaDaemon; session: uint64; command: string;
                 peer: PeerIdentity) =
    ## A SUCCESSFUL finish whose launcher measured the tree's peak (a memory
    ## cap block): the only finish that records which session set a row's
    ## peak (`learnFromFinish`, CapProvenanceMinor).
    let lease = LeaseRow(sessionId: sessionId(session),
      commandStatsId: command, peer: peer,
      resources: resourceVector(milliCpu(1000), bytes(64'u64 * 1024 * 1024)))
    daemon.updateEstimateFromFinish(lease, LeaseFinishedMessage(
      sessionId: sessionId(session), finish: succeeded(),
      peakMemoryBytes: 50'u64 * 1024 * 1024,
      memoryCap: FinishMemoryCap(present: true,
        treePeakBytes: 50'u64 * 1024 * 1024)), cvUnknown)

  test "the session that set a row's peak follows its scope":
    let root = getTempDir() / ("rq-estimate-peak-session-" &
      $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer:
      closePooledConnections()
      removeDir(root)
    var daemon = testDaemon(root)
    daemon.openSession(1, "alice-private", alice)
    daemon.teachPeak(1, "cmd-a", alice)
    # A row both taught: bob first, then alice's finish under the same name.
    daemon.openSession(2, "shared", bob)
    daemon.teachPeak(2, "cmd-shared", bob)
    daemon.openSession(3, "shared", alice)
    daemon.teachPeak(3, "cmd-shared", alice)
    proc peakSessions(viewer: Viewer): Table[string, JsonNode] =
      for row in parseJson(daemon.estimatesJson(viewer))["estimates"]:
        result[row["command_stats_id"].getStr] = row["max_peak_session"]
    let admins = peakSessions(administrator)
    # The rows recorded a session: the checks below are not vacuous.
    check admins["cmd-a"].getStr == "alice-private"
    check admins["cmd-shared"].getStr == "shared"
    let bobs = peakSessions(viewerFor(bob))
    check bobs["cmd-a"].kind == JNull
    # A row bob taught too: its scope is his to see, and so is its peak's.
    check bobs["cmd-shared"].getStr == "shared"
    check peakSessions(viewerFor(alice))["cmd-a"].getStr == "alice-private"
