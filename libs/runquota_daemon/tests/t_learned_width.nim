## The learned width (`learned_width`, protocol minor `LearnedWidthMinor`):
## what a finish's CPU profile teaches, the width a `preferred-default`
## request is given in place of the client's default, and that it survives a
## restart.
##
## THE RULES, over plain numbers (`learned_width`):
##
## * A run is recorded as its profile's largest sample beside its grant and
##   its owner; a finish with no profile records nothing. Mutation: recording
##   the last sample changes the peak below.
## * Each owner keeps their own last 16 runs. Mutation: one ring for the row
##   lets another owner's runs push an owner's out.
## * Unknown below 3 runs. Mutation: a lower minimum makes two runs known.
## * The 0.9 quantile, nearest rank: of 16 runs, the second highest.
##   Mutation: taking the maximum answers the outlier.
## * A part of a slot over 100 milli-CPUs counts as a slot, at or under it
##   does not, and the width is at least one slot. Mutation: plain rounding
##   up asks 3 slots for a command that keeps 2 busy.
## * THE ANTI-RATCHET RULE. The learned width replaces the default only when a
##   recorded run was granted more than it AND PEAKED AT MOST AT IT in slots
##   rounded as the width is (it left room unused); otherwise the request
##   keeps the larger of the default and the learned width. Mutations:
##   ignoring the grants gives a command held to 4 slots, which filled them, 4
##   instead of the default 8; counting a wider grant as room whether or not
##   it was used gives a command whose one wide run filled 8 slots the 2 its
##   narrow runs were held to; comparing the raw peak finds no room in a run
##   that peaked at 2017 of 4 slots.
## * Only a run judged uncontended shows room: a contended or unjudged run
##   may have peaked low for want of CPU. Mutation: counting every run's
##   room narrows a command whose runs were never judged.
## * Never below the request's minimum.
## * One owner's runs never set another owner's width. Mutation: learning
##   from every owner's runs gives owner 2 a width from owner 1's.
##
## THE WIRING, on a daemon built by `initDaemon`:
##
## * `updateEstimateFromFinish` records a successful, non-resizable host
##   lease's run under the session's scope and the command stats id, at the
##   width it was GRANTED (a lease narrowed since is still learned at its
##   grant), under the lease's owner. A sub-lease, a resizable lease and a
##   failed run record nothing. Mutations: dropping any one of those three
##   exclusions records that run.
## * A row taught only a width holds no memory figure, so `expect-growth`
##   still says nothing is recorded for the command. Mutation: counting
##   every row makes `growthExpectation` answer found.
## * `learnedWidthRange` replaces the preferred width of a request with the
##   `preferred-default` bit, and leaves one without it, one with no stats
##   key, a resizable one, one whose command has no learned width, and one
##   whose learned width chooses the width sent, as sent. Mutation: ignoring
##   the bit replaces an explicit PREF; reporting every known width as a
##   replacement labels a lease learned whose width did not change.
## * `recordWidth` keeps the sent width, and the leases inspection shows
##   both; the estimates inspection shows an owner their own runs only.
## * WITH CAPTURE OFF (the default, and every host's until it is turned on)
##   the daemon takes no ambient samples, so `finishVerdict` judges no run:
##   the runs are recorded, none shows room, and a `preferred-default`
##   request keeps the default. Mutations: an unsampled run judged
##   uncontended, or recorded as uncontended unless judged contended.
## * A second daemon on the same estimate store gives the same width: the
##   runs are persisted with the learned row. Mutation: not loading
##   `width_history` leaves the second daemon with nothing learned.
##
## No mocks: the daemon's own procs, a real SQLite estimate store and its
## writer thread.

import std/[options, os, strutils, tables, unittest]

import runquota_core
import runquota_core/cpu_profile
import runquota_daemon {.all.}
import runquota_daemon/cpu_shape
import runquota_daemon/host_administrator
import runquota_daemon/learned_width
import runquota_ipc
import runquota_persistence
import runquota_protocol

proc runs(pairs: openArray[(uint32, uint32)]; owner = 1'i64;
          uncontended = true): seq[WidthObservation] =
  for (peak, grant) in pairs:
    result.add(WidthObservation(peakMilli: peak, grantMilli: grant,
      ownerId: owner, uncontended: uncontended))

proc testDaemon(root: string): RunQuotaDaemon =
  initDaemon(DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(32000),
    memoryBytes: bytes(8_000_000_000'u64),
    ioSlots: 8'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.db"))

proc profileOf(samples: openArray[uint16]): CpuProfile =
  CpuProfile(intervalMillis: 1000'u32, samples: @samples)

proc finishWith(profile: CpuProfile;
                outcome = succeeded()): LeaseFinishedMessage =
  LeaseFinishedMessage(sessionId: sessionId(7), finish: outcome,
    cpuProfile: profile)

proc defaultRange(minMilli, preferredMilli: uint32; marked = true;
                  resizable = false): WidthRange =
  WidthRange(present: true, minMilli: minMilli,
    preferredMilli: preferredMilli, preferredDefault: marked,
    resizable: resizable)

proc userPeer(uid: uint64): PeerIdentity =
  PeerIdentity(kind: peerIdentityUser, userId: uid, groupId: uid)

suite "the learned width's rules":
  test "a run's peak is its profile's largest sample":
    check profilePeakMilli(noCpuProfile()) == 0'u32
    check profilePeakMilli(profileOf([100'u16, 5900, 6010, 300])) == 6010'u32
    var history: seq[WidthObservation]
    check not history.noteWidth(0'u32, 8000'u32, 1'i64, true)
    check not history.noteWidth(2000'u32, 0'u32, 1'i64, true)
    check history.len == 0
    for i in 1 .. WidthHistory + 3:
      check history.noteWidth(uint32(i) * 100'u32, 8000'u32, 1'i64, true)
    check history.len == WidthHistory
    # The oldest go first.
    check history[0].peakMilli == 400'u32

  test "each owner keeps their own last runs":
    var history: seq[WidthObservation]
    for i in 1 .. 3:
      discard history.noteWidth(1000'u32, 8000'u32, 1'i64, true)
    for i in 1 .. WidthHistory + 5:
      discard history.noteWidth(2000'u32, 8000'u32, 2'i64, true)
    check learnedWidth(history, 1'i64).runs == 3
    check learnedWidth(history, 2'i64).runs == WidthHistory
    check history.len == 3 + WidthHistory

  test "unknown below three runs":
    check not learnedWidth(runs([(2000'u32, 8000'u32), (2000'u32, 8000'u32)]),
      1'i64).known
    let three = learnedWidth(runs([(2000'u32, 8000'u32), (2000'u32, 8000'u32),
      (2000'u32, 8000'u32)]), 1'i64)
    check three.known
    check three.widthMilli == 2000'u32

  test "the 0.9 quantile, nearest rank":
    var history: seq[WidthObservation]
    for i in 1 .. 14:
      history.add(WidthObservation(peakMilli: 2000'u32, grantMilli: 8000'u32,
        ownerId: 1'i64, uncontended: true))
    history.add(WidthObservation(peakMilli: 5000'u32, grantMilli: 8000'u32,
      ownerId: 1'i64, uncontended: true))
    history.add(WidthObservation(peakMilli: 30000'u32, grantMilli: 8000'u32,
      ownerId: 1'i64, uncontended: true))
    let learned = learnedWidth(history, 1'i64)
    # Rank 15 of 16: the second highest, not the outlier.
    check learned.peakMilli == 5000'u32
    check learned.widthMilli == 5000'u32

  test "a part of a slot counts only above the noise":
    proc widthOf(peak: uint32): uint32 =
      learnedWidth(runs([(peak, 32000'u32), (peak, 32000'u32),
        (peak, 32000'u32)]), 1'i64).widthMilli
    check widthOf(2003'u32) == 2000'u32
    check widthOf(2100'u32) == 2000'u32
    check widthOf(2101'u32) == 3000'u32
    check widthOf(50'u32) == 1000'u32

  test "the learned width replaces the default only where room was left unused":
    # A single-threaded command run at the default: room unused, one slot.
    let single = learnedWidth(runs([(1003'u32, 8000'u32), (998'u32, 8000'u32),
      (1001'u32, 8000'u32)]), 1'i64)
    check single.roomShown
    check single.preferredFor(1000'u32, 8000'u32) == 1000'u32
    # A command held to 4 slots that filled them: no room shown, so the
    # default stands.
    let held = learnedWidth(runs([(3990'u32, 4000'u32), (3950'u32, 4000'u32),
      (3999'u32, 4000'u32)]), 1'i64)
    check held.widthMilli == 4000'u32
    check not held.roomShown
    check held.preferredFor(1000'u32, 8000'u32) == 8000'u32
    # A command that used far more than its grants asks for what it used.
    let opaque = learnedWidth(runs([(30000'u32, 8000'u32),
      (29000'u32, 8000'u32), (30500'u32, 8000'u32)]), 1'i64)
    check not opaque.roomShown
    check opaque.preferredFor(1000'u32, 8000'u32) == 31000'u32
    # Never below the minimum.
    check single.preferredFor(2000'u32, 8000'u32) == 2000'u32
    # Nothing learned: as sent.
    check LearnedWidth().preferredFor(1000'u32, 8000'u32) == 8000'u32

  test "a run's peak counts as unused room in slots, rounded as the width":
    # Peaks just over two CPUs under a 4-slot grant: two slots used, two
    # left. Mutation: comparing the raw peak finds 2017 > 2000 and no room.
    let learned = learnedWidth(runs([(2017'u32, 4000'u32), (2002'u32, 4000'u32),
      (2006'u32, 4000'u32)]), 1'i64)
    check learned.widthMilli == 2000'u32
    check learned.roomShown
    check learned.preferredFor(1000'u32, 8000'u32) == 2000'u32

  test "a wide run that filled its grant is no room left unused":
    # Fifteen runs held to 2 slots on a busy host, one granted 8 that filled
    # them. The quantile is 2 slots; the one wide grant was USED, so it is
    # not evidence the command needs only 2, and the default stands.
    var history: seq[WidthObservation]
    for i in 1 .. 15:
      discard history.noteWidth(2000'u32, 2000'u32, 1'i64, true)
    discard history.noteWidth(8000'u32, 8000'u32, 1'i64, true)
    let learned = learnedWidth(history, 1'i64)
    check learned.widthMilli == 2000'u32
    check not learned.roomShown
    check learned.preferredFor(1000'u32, 8000'u32) == 8000'u32

  test "sixteen runs at the learned width go back to the default":
    var history: seq[WidthObservation]
    discard history.noteWidth(1000'u32, 8000'u32, 1'i64, true)
    for i in 1 .. WidthHistory:
      discard history.noteWidth(1000'u32, 1000'u32, 1'i64, true)
    let learned = learnedWidth(history, 1'i64)
    check learned.widthMilli == 1000'u32
    check not learned.roomShown
    check learned.preferredFor(1000'u32, 8000'u32) == 8000'u32

  test "only a run judged uncontended shows room left unused":
    # A run that shared a busy host may have peaked at one slot of eight
    # because the other seven were taken. Contended or not judged at all
    # (capture off), it shows no room, and the default stands; one
    # uncontended run that left the room is enough. Mutation: counting
    # every run's room, judged or not, narrows the unjudged command to one.
    let unjudged = learnedWidth(runs([(1003'u32, 8000'u32), (998'u32, 8000'u32),
      (1001'u32, 8000'u32)], uncontended = false), 1'i64)
    check unjudged.known
    check unjudged.widthMilli == 1000'u32
    check not unjudged.roomShown
    check unjudged.preferredFor(1000'u32, 8000'u32) == 8000'u32
    var mixed = runs([(1003'u32, 8000'u32), (998'u32, 8000'u32)],
      uncontended = false)
    mixed.add(runs([(1001'u32, 8000'u32)]))
    check learnedWidth(mixed, 1'i64).roomShown
    check learnedWidth(mixed, 1'i64).preferredFor(1000'u32, 8000'u32) ==
      1000'u32

  test "one owner's runs never set another's width":
    let history = runs([(1000'u32, 8000'u32), (1000'u32, 8000'u32),
      (1000'u32, 8000'u32)], owner = 1'i64)
    check learnedWidth(history, 1'i64).known
    check not learnedWidth(history, 2'i64).known
    check learnedWidth(history, 2'i64).preferredFor(1000'u32, 8000'u32) ==
      8000'u32

suite "the learned width in the daemon":
  test "a finish teaches it, intake applies it, a restart keeps it":
    let root = getTempDir() / ("rq-learned-width-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    var daemon = testDaemon(root)
    let peer = userPeer(4242'u64)
    let owner = ownerIdOf(peer).get
    daemon.sessions[7'u64] = SessionRow(id: sessionId(7), name: "runquota run",
      peer: peer)
    # Granted 8, narrowed to a charge of 2: learned at the grant.
    let host = LeaseRow(sessionId: sessionId(7), commandStatsId: "run/tool@p",
      grantCpuMilli: 8000'u32, peer: peer,
      resources: resourceVector(milliCpu(2000), bytes(1_000_000'u64)))
    var sub = host
    sub.parentLeaseId = 3'u64
    sub.commandStatsId = "run/sub@p"
    var resizable = host
    resizable.resizable = true
    resizable.commandStatsId = "run/resizable@p"
    var failing = host
    failing.commandStatsId = "run/failing@p"
    for peak in [2040'u16, 1980, 2010]:
      daemon.updateEstimateFromFinish(host,
        finishWith(profileOf([500'u16, peak])), cvUncontended)
      daemon.updateEstimateFromFinish(sub,
        finishWith(profileOf([500'u16, peak])), cvUncontended)
      daemon.updateEstimateFromFinish(resizable,
        finishWith(profileOf([500'u16, peak])), cvUncontended)
      daemon.updateEstimateFromFinish(failing,
        finishWith(profileOf([500'u16, peak]), failed(1'u32)), cvUncontended)
    # A finish with no profile teaches nothing about width.
    daemon.updateEstimateFromFinish(host, finishWith(noCpuProfile()),
      cvUncontended)
    let scope = daemon.sessions[7'u64].sessionScope()
    let key = estimateTableKey(scope, "run/tool@p")
    check daemon.estimates[key].widthHistory == runs([(2040'u32, 8000'u32),
      (1980'u32, 8000'u32), (2010'u32, 8000'u32)], owner)
    for other in ["run/sub@p", "run/resizable@p", "run/failing@p"]:
      check not daemon.estimates.hasKey(estimateTableKey(scope, other))
    # Taught only a width: no memory figure for `expect-growth` to report.
    check daemon.estimates[key].sampleCount == 0'u32
    check not daemon.growthExpectation("run/tool@p").found

    var sent = 0'u32
    let replaced = daemon.learnedWidthRange(sessionId(7), "run/tool@p",
      defaultRange(1000'u32, 8000'u32), sent)
    check replaced.preferredMilli == 2000'u32
    check replaced.minMilli == 1000'u32
    check sent == 8000'u32
    # An explicit PREF, no stats key, a resizable range, or a command with
    # nothing learned: as sent.
    check daemon.learnedWidthRange(sessionId(7), "run/tool@p",
      defaultRange(1000'u32, 8000'u32, marked = false), sent).preferredMilli ==
      8000'u32
    check sent == 0'u32
    check daemon.learnedWidthRange(sessionId(7), "",
      defaultRange(1000'u32, 8000'u32), sent).preferredMilli == 8000'u32
    check daemon.learnedWidthRange(sessionId(7), "run/tool@p",
      defaultRange(1000'u32, 8000'u32, resizable = true),
      sent).preferredMilli == 8000'u32
    check daemon.learnedWidthRange(sessionId(7), "run/other@p",
      defaultRange(1000'u32, 8000'u32), sent).preferredMilli == 8000'u32
    # A learned width that chooses the width sent is no replacement.
    check daemon.learnedWidthRange(sessionId(7), "run/tool@p",
      defaultRange(1000'u32, 2000'u32), sent).preferredMilli == 2000'u32
    check sent == 0'u32
    # A malformed range is left for `widthRefusal`.
    check daemon.learnedWidthRange(sessionId(7), "run/tool@p",
      defaultRange(3000'u32, 2000'u32), sent).preferredMilli == 2000'u32
    # Another owner's session under the same launcher learns nothing from
    # this owner's runs.
    daemon.sessions[8'u64] = SessionRow(id: sessionId(8), name: "runquota run",
      peer: userPeer(4343'u64))
    check daemon.learnedWidthRange(sessionId(8), "run/tool@p",
      defaultRange(1000'u32, 8000'u32), sent).preferredMilli == 8000'u32
    check sent == 0'u32

    # Queued with the replaced range, the lease says so.
    let queued = daemon.createQueuedLease(sessionId(7), 1'u64, "run tool",
      "run/tool@p", resourceVector(milliCpu(8000), bytes(1_000_000'u64)),
      priorityNormal, leasePurposeWork)
    discard daemon.learnedWidthRange(sessionId(7), "run/tool@p",
      defaultRange(1000'u32, 8000'u32), sent)
    daemon.recordWidth(queued.id.value, replaced, 0'u64, sent)
    check daemon.leases[queued.id.value].cpuPreferredMilli == 2000'u32
    check daemon.leases[queued.id.value].preferredWidthLearned
    check daemon.leases[queued.id.value].preferredWidthSentMilli == 8000'u32
    let leases = daemon.leasesJson(Viewer(administrator: true))
    check "\"preferred_width_learned\":true" in leases
    check "\"preferred_sent_milli\":8000" in leases
    let mine = daemon.estimatesJson(Viewer(owner: some(owner)))
    check "\"learned_width\":{\"owners\":[{\"owner_id\":" & $owner &
      ",\"known\":true,\"width_milli\":2000" in mine
    let theirs = daemon.estimatesJson(Viewer(owner: some(owner + 1)))
    check "\"learned_width\":{\"owners\":[]}" in theirs

    # The writer flushes what it holds when it stops; a second daemon on the
    # same store reads the runs back.
    stopEstimateStore(daemon.estimateStore)
    var again = testDaemon(root)
    again.sessions[7'u64] = SessionRow(id: sessionId(7), name: "runquota run",
      peer: peer)
    check again.learnedWidthRange(sessionId(7), "run/tool@p",
      defaultRange(1000'u32, 8000'u32), sent).preferredMilli == 2000'u32
    stopEstimateStore(again.estimateStore)

  test "with capture off, a run is not judged and the default stands":
    # The daemon judges contention from its ambient CPU samples, which it
    # takes only while capture is on; this daemon's capture is off, as it
    # is by default. Its runs are recorded and their width is known, but
    # none shows room left unused, so a `preferred-default` request keeps
    # the default and is not labelled learned. Mutations: judging an
    # unsampled run uncontended, or recording a run as uncontended unless it
    # was judged contended, narrows the request to 2 slots.
    let root = getTempDir() /
      ("rq-learned-width-off-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)
    defer: removeDir(root)
    var daemon = testDaemon(root)
    defer: stopEstimateStore(daemon.estimateStore)
    let peer = userPeer(4242'u64)
    daemon.sessions[7'u64] = SessionRow(id: sessionId(7), name: "runquota run",
      peer: peer)
    let host = LeaseRow(sessionId: sessionId(7), commandStatsId: "run/off@p",
      grantCpuMilli: 8000'u32, peer: peer,
      resources: resourceVector(milliCpu(8000), bytes(1_000_000'u64)))
    for peak in [2040'u16, 1980, 2010]:
      var finish = finishWith(profileOf([500'u16, peak, peak, peak]))
      finish.totals = FinishTotals(known: true,
        cpuUserMicros: 8_000_000'u64, durationMillis: 4_000'u64)
      let verdict = daemon.finishVerdict(finish)
      check verdict == cvUnknown
      daemon.updateEstimateFromFinish(host, finish, verdict)
    let key = estimateTableKey(daemon.sessions[7'u64].sessionScope(),
      "run/off@p")
    check daemon.estimates[key].widthHistory.len == 3
    let learned = learnedWidth(daemon.estimates[key].widthHistory,
      ownerIdOf(peer).get)
    check learned.known
    check learned.widthMilli == 2000'u32
    check not learned.roomShown
    var sent = 0'u32
    check daemon.learnedWidthRange(sessionId(7), "run/off@p",
      defaultRange(1000'u32, 8000'u32), sent).preferredMilli == 8000'u32
    check sent == 0'u32
