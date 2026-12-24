## The pure parts of `runquota jobserver` and of the sub-lease wire form:
## token arithmetic, the `MAKEFLAGS` the command receives, the width flags
## removed from make and ninja, joining an inherited bridge, `--mem` sizes,
## `RUNQUOTA_PARENT_LEASE` parsing and the `RequestSubLease` codec.
##
## NO MOCKS, EXCEPT TWO STAND-INS, BOTH JUSTIFIED. Every other case runs
## the real code against real values, processes and `/proc`.
##
## 1. A MODEL OF A HOST AND A COMMAND. The self-narrowing decisions
##    (`decideDemand`) are driven tick by tick against a small model of a
##    free host (a grow granted at once, a narrowing clamped to the minimum)
##    and of a command holding a fixed number of tokens. Only that model can
##    run minutes of polls in microseconds and count exactly how often the
##    reader check ran; the function under test is the one the bridge calls,
##    and the same behaviour against a real daemon, make and ninja is in
##    `tests/integration/t_jobserver_self_narrowing.nim`.
## 2. A SCRATCH PROCFS (`procRoot`). How `holdsFile` reads a process whose
##    leader called `pthread_exit` is checked against real processes as this
##    user sees them. Root's view, where the leader's `fd` directory opens
##    empty, cannot be had without privilege: under `unshare -r`, uid 0 in a
##    user namespace still gets EACCES there, since that directory belongs
##    to the initial namespace's root. So the entries `holdsFile` reads --
##    each task's `stat`, `status` and `fd` -- are laid out in a scratch
##    directory as root would see them, with each `fd` entry a symlink to a
##    real FIFO, compared by device and inode as `/proc`'s own are. The
##    function under test is the one the bridge calls, with `/proc` as its
##    root. A scratch tree also models a kernel built without kallsyms,
##    where a live task has no `wchan` file. A process cannot turn that
##    kernel option off on a running host.
##
## The rest against real tools and a real daemon is in
## `tests/integration/t_jobserver_command.nim` and
## `tests/integration/t_sub_lease_admission.nim`.
import std/[options, os, osproc, posix, strutils, unittest]

import runquota_client
import runquota_core
import runquota_protocol
import runquota_cli_support/jobserver_command
when defined(posix):
  from runquota_cli_support/bridge_join import askBridgeToGrow
when defined(linux):
  from std/tempfiles import createTempDir

suite "token arithmetic":
  test "an N-slot grant serves N - 1 tokens; the command holds the Nth":
    check tokensForSlots(1) == 0
    check tokensForSlots(2) == 1
    check tokensForSlots(4) == 3
    check tokensForSlots(16) == 15
    check tokensForSlots(0) == 0

suite "MAKEFLAGS for the command":
  test "the bridge's jobserver replaces any inherited one and any count":
    check bridgeMakeflags("", 4, "/t/fifo") ==
      " -j4 --jobserver-auth=fifo:/t/fifo"
    check bridgeMakeflags(" -k -j9 --jobserver-auth=fifo:/old", 2, "/t/f") ==
      " -k -j2 --jobserver-auth=fifo:/t/f"
    check bridgeMakeflags("ks --jobserver-fds=3,4 -j --jobs=3", 3, "/f") ==
      " ks -j3 --jobserver-auth=fifo:/f"
    check bridgeMakeflags("--jobserver-auth=5,6", 1, "/f") ==
      " -j1 --jobserver-auth=fifo:/f"

  test "the FIFO a MAKEFLAGS names, and joining an inherited bridge":
    check fifoNamedByMakeflags(" -j4 --jobserver-auth=fifo:/a/b") == "/a/b"
    check fifoNamedByMakeflags(" -j4 --jobserver-auth=3,4") == ""
    check fifoNamedByMakeflags("") == ""
    check joinsInheritedBridge(" -j4 --jobserver-auth=fifo:/a/b", "/a/b")
    # A tool in between started a jobserver of its own: not ours to join.
    check not joinsInheritedBridge(" -j4 --jobserver-auth=fifo:/x", "/a/b")
    check not joinsInheritedBridge(" -j4 --jobserver-auth=fifo:/a/b", "")
    check not joinsInheritedBridge("", "/a/b")

suite "explicit widths that would override the jobserver":
  proc stripped(line: string): string =
    var removed: seq[string] = @[]
    stripWidthFlags(line.splitWhitespace(), removed).join(" ")

  test "make and ninja lose -j in every spelling":
    check stripped("make -j") == "make"
    check stripped("make -j8 all") == "make all"
    check stripped("make -j 8 all") == "make all"
    check stripped("make -j all") == "make all"
    check stripped("make --jobs=4 -k") == "make -k"
    check stripped("make --jobs 4") == "make"
    check stripped("gmake -j3") == "gmake"
    check stripped("/usr/bin/make -j3 x") == "/usr/bin/make x"
    check stripped("ninja -j 8 -C build") == "ninja -C build"
    check stripped("ninja -j8") == "ninja"

  test "nothing else is touched":
    check stripped("cargo build -j 8") == "cargo build -j 8"
    check stripped("make -k -C dir") == "make -k -C dir"
    check stripped("make -- -j8") == "make -- -j8"
    check stripped("make -jx") == "make -jx"
    check stripped("make") == "make"

suite "arguments":
  test "--mem sizes":
    var value = 0'u64
    check parseMemorySize("1024", value) and value == 1024'u64
    check parseMemorySize("2GiB", value) and value == 2'u64 shl 30
    check parseMemorySize("512MiB", value) and value == 512'u64 shl 20
    check parseMemorySize("3K", value) and value == 3072'u64
    check not parseMemorySize("0", value)
    check not parseMemorySize("", value)
    check not parseMemorySize("1.5GiB", value)
    check not parseMemorySize("GiB", value)
    check not parseMemorySize("-1", value)

  test "the verb's arguments":
    var options: JobserverOptions
    var error = ""
    check parseJobserverArgs(@["--width", "2:6", "--mem", "1GiB",
      "--stats-key", "k", "--", "cargo", "build"], options, error)
    check options.minWidth == 2 and options.preferredWidth == 6
    check options.memoryGiven and options.memoryBytes == 1'u64 shl 30
    check options.statsKey == "k"
    check options.command == @["cargo", "build"]
    check not parseJobserverArgs(@["--width", "0", "--", "x"], options, error)
    check not parseJobserverArgs(@["--mem", "0", "--", "x"], options, error)
    check not parseJobserverArgs(@["--", ], options, error)
    check not parseJobserverArgs(@["--what", "--", "x"], options, error)

suite "RUNQUOTA_PARENT_LEASE":
  test "a positive decimal lease id, anything else is absent":
    for (text, want) in [("12", 12'u64), (" 7 ", 7'u64),
        ("18446744073709551615", high(uint64))]:
      putEnv(ParentLeaseEnvVar, text)
      let parsed = parentLeaseFromEnvironment()
      # A bare id is a reference from a launcher that predates run ids: it
      # names no run.
      check parsed.isSome and parsed.get().id.value == want and
        parsed.get().runId == 0'u64
    for text in ["", "0", "-3", "abc", "12a", "18446744073709551616",
        "123456789012345678901"]:
      putEnv(ParentLeaseEnvVar, text)
      check parentLeaseFromEnvironment().isNone
    delEnv(ParentLeaseEnvVar)
    check parentLeaseFromEnvironment().isNone

  test "a lease id with the daemon run it was granted under":
    let parsed = parseParentLease("42@00000000deadbeef")
    check parsed.isSome
    check parsed.get().id.value == 42'u64
    check parsed.get().runId == 0xdeadbeef'u64
    # The spelling round-trips, and a reference with no run is the bare id.
    check $parsed.get() == "42@00000000deadbeef"
    check $ParentLeaseRef(id: leaseId(9), runId: 0'u64) == "9"
    check parseParentLease("7@FFFFFFFFFFFFFFFF").get().runId == high(uint64)
    # A run that is not 16 hex digits, or is 0, is malformed: absent.
    for text in ["42@", "42@deadbeef", "42@00000000deadbeefx",
        "42@0000000000000000", "@00000000deadbeef", "42@00000000deadbeeg",
        "0@00000000deadbeef"]:
      check parseParentLease(text).isNone

suite "RequestSubLease wire form":
  test "round trip, and the minor that announces it":
    let msg = RequestSubLeaseMessage(sessionId: sessionId(3),
      parentLeaseId: leaseId(41), clientCandidateId: 9, label: "jobserver x",
      commandStatsId: "run/cargo@p", cpuMinMilli: 1000,
      cpuPreferredMilli: 4000, memoryBytes: 0)
    var decoded: RequestSubLeaseMessage
    check decodeRequestSubLease(encodeRequestSubLease(msg), decoded)
    check decoded.sessionId.value == 3'u64
    check decoded.parentLeaseId.value == 41'u64
    check decoded.clientCandidateId == 9'u64
    check decoded.label == "jobserver x"
    check decoded.commandStatsId == "run/cargo@p"
    check decoded.cpuMinMilli == 1000'u32
    check decoded.cpuPreferredMilli == 4000'u32
    check decoded.memoryBytes == 0'u64
    check not decoded.sendParentRunId
    check not decodeRequestSubLease(encodeRequestSubLease(msg) & "x", decoded)
    check not decodeRequestSubLease(
      encodeRequestSubLease(msg)[0 .. ^2], decoded)
    # `DaemonRunMinor`: the parent's run trails the request, exactly 8 bytes.
    var withRun = msg
    withRun.parentRunId = 0x1122334455667788'u64
    withRun.sendParentRunId = true
    let wire = encodeRequestSubLease(withRun)
    check wire.len == encodeRequestSubLease(msg).len + 8
    check decodeRequestSubLease(wire, decoded)
    check decoded.sendParentRunId
    check decoded.parentRunId == 0x1122334455667788'u64
    check decoded.parentLeaseId.value == 41'u64
    check not decodeRequestSubLease(wire & "x", decoded)
    check RqspProtocolMinor >= DaemonRunMinor
    var kind: RqspMessageKind
    check messageKindFromWire(41'u16, kind) and kind == rqRequestSubLease
    check RqspProtocolMinor >= SubLeaseMinor

suite "following a moving width":
  test "a target is whole slots, never more than it allows, never below 1":
    check slotsForTarget(8000) == 8
    check slotsForTarget(2500) == 2
    check slotsForTarget(999) == 1
    check slotsForTarget(0) == 1
    check slotsForTarget(high(uint32)) == int(high(uint32) div 1000'u32)

  # The bridge is a POSIX FIFO (`openJobserverFifo` exists only where
  # `defined(posix)`), so this case has no Windows form: the Windows legs build
  # this file and must not reference it.
  when defined(posix):
    test "widening issues tokens at once; narrowing takes only returned ones":
      var fifo = openJobserverFifo(1)
      defer: fifo.closeJobserverFifo()
      check fifo.served == 1
      check fifo.issueTokens(6) == 6
      check fifo.served == 7
      # A client takes five tokens, as five running jobs would.
      let reader = posix.open(fifo.path.cstring, O_RDONLY or O_NONBLOCK)
      check reader >= 0
      var held: array[5, char]
      check posix.read(reader, addr held[0], held.len) == 5
      # Narrowing to 2 slots (1 token) owes 6, but only the 2 tokens back in
      # the FIFO can be taken: the five held are not the bridge's to take.
      check fifo.withholdTokens(6) == 2
      check fifo.served == 5
      # Nothing more is there; a bounded wait returns empty-handed.
      check fifo.withholdTokens(4, waitMillis = 20) == 0
      # Three jobs finish and hand their tokens back: the bridge keeps them.
      let writer = posix.open(fifo.path.cstring, O_WRONLY or O_NONBLOCK)
      check posix.write(writer, addr held[0], 3) == 3
      check fifo.withholdTokens(4, waitMillis = 20) == 3
      check fifo.served == 2
      discard posix.close(reader)
      discard posix.close(writer)

suite "giving unused width back":
  test "at least half the tokens unused, and at least one":
    check idleEnoughToNarrow(7, 7)
    check idleEnoughToNarrow(7, 4)
    check not idleEnoughToNarrow(7, 3)
    check idleEnoughToNarrow(2, 1)
    check idleEnoughToNarrow(1, 1)
    # A 1-slot bridge serves no token: nothing to give back.
    check not idleEnoughToNarrow(0, 0)
    check not idleEnoughToNarrow(4, 0)

  test "the minimum plus the tokens in use, never below one":
    check narrowedSlots(1, 7, 7) == 1
    check narrowedSlots(1, 7, 6) == 2
    check narrowedSlots(2, 7, 4) == 5
    check narrowedSlots(0, 3, 3) == 1
    # More counted in the FIFO than served (a token returned between the
    # two looks) is no token in use, not a negative one.
    check narrowedSlots(1, 2, 3) == 1

  test "demand to grow: a reader seen waiting, or on macOS every token out":
    # Linux observes the reader: every token out is not enough alone.
    check demandSeen(evidenceObservedReader, idle = 0, readerWaiting = true)
    check not demandSeen(evidenceObservedReader, idle = 0,
      readerWaiting = false)
    check not demandSeen(evidenceObservedReader, idle = 1,
      readerWaiting = true)
    # macOS cannot observe one, so every token out for the poll counts as a
    # waiting reader; a token still in the FIFO never does.
    check demandSeen(evidenceAllTokensOut, idle = 0, readerWaiting = false)
    check not demandSeen(evidenceAllTokensOut, idle = 2,
      readerWaiting = false)
    # Where neither holds, nothing is ever demand (and nothing narrows).
    check not demandSeen(evidenceNone, idle = 0, readerWaiting = true)

  test "growth backs off: each unused grow doubles the wait, up to 30 s":
    var backoff: GrowBackoff
    check backoff.mayGrow(0)
    backoff.noteGrow(0)
    # Narrowed back with none of its tokens taken: wait one poll.
    backoff.noteNarrowed(1_000)
    check backoff.waitMillis == ResizePollMillis
    check not backoff.mayGrow(1_000 + ResizePollMillis - 1)
    check backoff.mayGrow(1_000 + ResizePollMillis)
    var expected = ResizePollMillis
    for _ in 1 .. 20:
      backoff.noteGrow(0)
      backoff.noteNarrowed(5_000)
      expected = min(expected * 2, MaxGrowBackoffMillis)
      check backoff.waitMillis == expected
    check backoff.waitMillis == MaxGrowBackoffMillis
    check not backoff.mayGrow(5_000 + MaxGrowBackoffMillis - 1)
    check backoff.mayGrow(5_000 + MaxGrowBackoffMillis)

  test "a narrowing with no grow standing does not back off":
    var backoff: GrowBackoff
    backoff.noteNarrowed(1_000)
    check backoff.waitMillis == 0
    check backoff.mayGrow(1_000)

  test "only a token taken from the grow resets the wait, not tokens held":
    var backoff: GrowBackoff
    for _ in 1 .. 6:
      backoff.noteGrow(2)
      backoff.noteNarrowed(0)
    check backoff.waitMillis == ResizePollMillis * 32
    # The command held 2 when the grow was asked and still holds 2: it took
    # none of the grow's tokens.
    backoff.noteGrow(2)
    backoff.noteInUse(2)
    backoff.noteInUse(1)
    check backoff.standing
    backoff.noteNarrowed(1_000)
    check backoff.waitMillis == ResizePollMillis * 64
    # It holds 3 after this grow: one of the grow's was taken.
    backoff.noteGrow(2)
    backoff.noteInUse(3)
    check not backoff.standing
    check backoff.waitMillis == 0
    check backoff.mayGrow(0)
    # The grow was used, so narrowing afterwards (the work ended) starts no
    # wait, and the next unused grow waits one poll again.
    backoff.noteNarrowed(10_000)
    check backoff.mayGrow(10_000)
    backoff.noteGrow(0)
    backoff.noteNarrowed(20_000)
    check backoff.waitMillis == ResizePollMillis
    # More in use with no grow standing changes nothing.
    backoff.noteInUse(5)
    check backoff.waitMillis == ResizePollMillis

  # THE DECISION PATH ITSELF (`decideDemand`), driven tick by tick as the
  # bridge's loop drives it (`OwedPollMillis * 4`), against a model of a free
  # host and of a command that holds `holds` tokens and never takes another:
  # the daemon grants a grow at once, in the grow request's own pass, and
  # clamps a narrowing to the minimum. The model, not a mock of any
  # component: `decideDemand` is the function the bridge calls.
  type Run = object
    grows: seq[int] ## when each grow was asked, in ms
    narrowings: int
    looks: int      ## how often the reader check ran

  proc drive(evidence: ReaderEvidence; holds, millis: int;
             readerWaits = true; startTarget = 8): Run =
    const Tick = 20
    var narrowing = initSelfNarrowing(1, 8, evidence)
    var target = startTarget
    var looks = 0
    var now = 0
    while now < millis:
      let tokens = target - 1
      let idle = max(0, tokens - holds)
      let step = narrowing.decideDemand(tokens, idle, target, int64(now),
        proc (): bool =
        inc looks
        readerWaits)
      case step.action
      of demandNone: discard
      of demandNarrow:
        let inForce = max(1, step.slots)
        narrowing.noteNarrowAnswer(step.slots, inForce, int64(now))
        target = inForce
        inc result.narrowings
      of demandGrow:
        result.grows.add now
        target = step.slots
      now += Tick
    result.looks = looks

  proc inWindow(run: Run; fromMs: int): int =
    for at in run.grows:
      if at >= fromMs and at < fromMs + 30_000: inc result

  test "a command that never reads a token asks to grow about " &
      "log2(30 s / poll) times per 30 s, demand guessed as on macOS":
    let run = drive(evidenceAllTokensOut, holds = 0, millis = 120_000)
    checkpoint "grows at " & $run.grows
    # log2(30 s / 100 ms) is about 8.2; the first window also holds the
    # first ask, which waits for nothing.
    check run.inWindow(0) <= 10
    check run.inWindow(0) >= 7
    # Once at the cap, one ask per 30 s plus its polls.
    check run.inWindow(60_000) <= 1
    check run.inWindow(90_000) <= 1
    # Every grow went unused, and each was narrowed back.
    check run.narrowings >= run.grows.len

  test "a make holding 2 tokens, demand guessed as on macOS, backs off":
    let run = drive(evidenceAllTokensOut, holds = 2, millis = 30_000)
    checkpoint "grows at " & $run.grows
    # Resetting on any token in use asked every two polls: about 75.
    check run.grows.len <= 10

  test "on Linux a reader that waits but wants no token (ninja) backs off":
    let run = drive(evidenceObservedReader, holds = 2, millis = 30_000)
    checkpoint "grows at " & $run.grows & ", " & $run.looks & " looks"
    check run.grows.len <= 10
    # The reader check ran at most once per poll, and only while a grow
    # could be asked.
    check run.looks <= 30_000 div ResizePollMillis
    check run.looks > 0

  test "at full width the reader check never runs":
    # Every token held: nothing to narrow, and no grow can be asked.
    let run = drive(evidenceObservedReader, holds = 7, millis = 10_000)
    check run.looks == 0
    check run.grows.len == 0
    check run.narrowings == 0

  test "a reader seen waiting grows the lease back after one poll":
    # Narrowed to 1 first (nothing held), then the reader waits.
    let run = drive(evidenceObservedReader, holds = 0, millis = 1_000)
    check run.narrowings >= 1
    check run.grows.len >= 1
    # No reader waiting: narrowed, and never grown.
    let quiet = drive(evidenceObservedReader, holds = 0, millis = 1_000,
      readerWaits = false)
    check quiet.narrowings == 1
    check quiet.grows.len == 0

  test "a narrowing the daemon clamped is not asked for again":
    var narrowing = initSelfNarrowing(1, 8, evidenceObservedReader)
    var asked = 0
    var now = 0'i64
    var target = 8
    while now < 2_000:
      # Seven tokens, all unused: narrowing to 1 is wanted every poll.
      let step = narrowing.decideDemand(target - 1, target - 1, target, now,
        proc (): bool = false)
      if step.action == demandNarrow:
        inc asked
        # The daemon clamps it to 3 (what the lease's sub-leases hold).
        narrowing.noteNarrowAnswer(step.slots, 3, now)
        target = 3
      now += 20
    check asked == 1
    # The daemon then narrows the lease below the clamp, for a waiter: a
    # target it moved may be narrowed again, once.
    target = 2
    while now < 4_000:
      let step = narrowing.decideDemand(target - 1, target - 1, target, now,
        proc (): bool = false)
      if step.action == demandNarrow:
        inc asked
        narrowing.noteNarrowAnswer(step.slots, 2, now)
      now += 20
    check asked == 2

  test "a grow that RunQuota narrowed back may be asked for again":
    # Narrowed to 1, a reader waits: the bridge asks to grow, and the free
    # host widens it to 8 at once. The command takes every token.
    var narrowing = initSelfNarrowing(1, 8, evidenceObservedReader)
    var target = 1
    var now = 0'i64
    var grows: seq[int64] = @[]
    proc tick(narrowing: var SelfNarrowing; target: var int; now: int64;
              grows: var seq[int64]) =
      # Every token out, a reader waiting.
      let step = narrowing.decideDemand(target - 1, 0, target, now,
        proc (): bool = true)
      if step.action == demandGrow:
        grows.add now
        target = step.slots
    while now < 1_000:
      narrowing.tick(target, now, grows)
      now += 20
    check grows.len == 1
    check target == 8
    # RunQuota narrows the lent width back to 4 for a waiter. The work it
    # waited for ends, and the command still wants every token it can get:
    # the bridge asks again, rather than waiting on a grow it already had.
    target = 4
    let narrowedAt = now
    while now < narrowedAt + 1_000:
      narrowing.tick(target, now, grows)
      now += 20
    checkpoint "grows at " & $grows
    check grows.len == 2
    check target == 8
    # The tokens of the first grow were taken, so no backoff applies: the
    # second ask comes after one poll of demand, not later.
    if grows.len == 2:
      check grows[1] - narrowedAt <= 3 * ResizePollMillis

  test "a re-armed grow whose tokens went unused still backs off":
    # The command holds 1 token and never takes another, but a reader is
    # seen waiting (ninja). Each grow is granted (8), looked at once with
    # none of its tokens taken, and narrowed back to 2 by RunQuota for a
    # waiter. The ask is re-armed each time, but waits out the backoff.
    var narrowing = initSelfNarrowing(1, 8, evidenceObservedReader)
    var target = 2
    var now = 0'i64
    var grows: seq[int64] = @[]
    var grown = false
    while now < 3_000:
      let tokens = target - 1
      let idle = tokens - 1
      let step = narrowing.decideDemand(tokens, idle, target, now,
        proc (): bool = true)
      if grown:
        # RunQuota takes the lent width back before the bridge narrows.
        target = 2
        grown = false
      elif step.action == demandGrow:
        grows.add now
        target = step.slots
        grown = true
      now += 20
    checkpoint "grows at " & $grows
    # Re-armed: more than the one ask a bridge that never re-arms makes.
    check grows.len >= 2
    # Backed off: waits of 1, 2, 4, 8, 16 polls. Without it, about 20.
    check grows.len <= 7

  test "a clamped target the lease left and came back to may be narrowed":
    var narrowing = initSelfNarrowing(1, 8, evidenceObservedReader)
    var asked = 0
    var now = 0'i64
    var target = 8
    # Every token unused at 8: narrowed, and clamped to 3 by sub-leases.
    while now < 1_000:
      let step = narrowing.decideDemand(target - 1, target - 1, target, now,
        proc (): bool = false)
      if step.action == demandNarrow:
        inc asked
        narrowing.noteNarrowAnswer(step.slots, 3, now)
        target = 3
      now += 20
    check asked == 1
    # RunQuota widens it to 5, and the command uses every token there.
    target = 5
    while now < 2_000:
      discard narrowing.decideDemand(target - 1, 0, target, now,
        proc (): bool = false)
      now += 20
    # Back at 3, every token unused again; what clamped it may be gone, so
    # the bridge asks once more.
    target = 3
    while now < 3_000:
      let step = narrowing.decideDemand(target - 1, target - 1, target, now,
        proc (): bool = false)
      if step.action == demandNarrow:
        inc asked
        narrowing.noteNarrowAnswer(step.slots, 3, now)
      now += 20
    check asked == 2

  test "no evidence, no narrowing and no growth":
    let run = drive(evidenceNone, holds = 0, millis = 2_000)
    check run.narrowings == 0
    check run.grows.len == 0

  test "a nested client's request grows a narrowed bridge at the first look":
    # Guessed demand waits for a second look a poll later; a request from a
    # nested client is certain, and a client starts within about a poll.
    var narrowing = initSelfNarrowing(1, 8, evidenceObservedReader)
    # Narrowed itself from 8 to 1: only that lowers the width RunQuota grows
    # the lease towards, so only now can a grow request change anything.
    narrowing.noteNarrowAnswer(1, 1, 0, before = 8)
    var looks = 0
    let step = narrowing.decideDemand(0, 0, 1, 0,
      proc (): bool =
      inc looks
      false,
      requested = true)
    check step.action == demandGrow
    check step.slots == 8
    check step.requested
    # Certain demand needs no reader check.
    check looks == 0
    # A request while that grow still waits at the daemon is not resent.
    let again = narrowing.decideDemand(0, 0, 1, 20, proc (): bool = false,
      requested = true)
    check again.action == demandNone

  test "a request is not held back by the backoff, and not asked at full " &
      "width":
    var narrowing = initSelfNarrowing(1, 8, evidenceObservedReader)
    narrowing.noteNarrowAnswer(1, 1, 0, before = 8)
    narrowing.backoff.waitMillis = MaxGrowBackoffMillis
    narrowing.backoff.notBefore = 1_000_000
    check narrowing.decideDemand(0, 0, 1, 0, proc (): bool = true,
      requested = true).action == demandGrow
    var full = initSelfNarrowing(1, 8, evidenceObservedReader)
    full.noteNarrowAnswer(1, 1, 0, before = 8)
    check full.decideDemand(7, 0, 8, 0, proc (): bool = true,
      requested = true).action == demandNone
    var off = initSelfNarrowing(1, 8, evidenceNone)
    off.noteNarrowAnswer(1, 1, 0, before = 8)
    check off.decideDemand(0, 0, 1, 0, proc (): bool = true,
      requested = true).action == demandNone

  test "grow requests are taken only between a narrowing of the bridge's " &
      "own and its next grow":
    # RunQuota grows a lease toward the width it last asked to grow to
    # whenever CPU is free; only the bridge's own narrowing lowers that
    # width. Granted 8 of a 1..16 range, never narrowed: a grow request
    # changes nothing, so there is no FIFO and a request is not acted on.
    var wide = initSelfNarrowing(1, 16, evidenceObservedReader)
    check not wide.growRequestsUseful(8)
    check wide.decideDemand(7, 0, 8, 0, proc (): bool = false,
      requested = true).action == demandNone
    # Narrowed itself to 1: a request may help.
    wide.noteNarrowAnswer(1, 1, 0, before = 8)
    check wide.growRequestsUseful(1)
    let grow = wide.decideDemand(0, 0, 1, 10, proc (): bool = false,
      requested = true)
    check grow.action == demandGrow
    check grow.slots == 16
    # Waiting at the daemon, granted short of 16 (clamped to the budget at
    # 8), or taken back by RunQuota: the lease already grows toward 16, so
    # nothing until the bridge narrows itself again.
    check not wide.growRequestsUseful(1)
    check not wide.growRequestsUseful(8)
    check wide.decideDemand(7, 0, 8, 20, proc (): bool = false,
      requested = true).action == demandNone
    check wide.decideDemand(3, 0, 4, 40, proc (): bool = false,
      requested = true).action == demandNone
    wide.noteNarrowAnswer(1, 1, 60, before = 4)
    check wide.growRequestsUseful(1)
    # At its preferred width, or with narrowing off, never.
    var full = initSelfNarrowing(1, 8, evidenceObservedReader)
    full.noteNarrowAnswer(1, 1, 0, before = 8)
    check not full.growRequestsUseful(8)
    full.enabled = false
    check not full.growRequestsUseful(1)

  test "a grown token's grace doubles with the backoff, from one poll to " &
      "the cap":
    var backoff: GrowBackoff
    check growGraceMillis(backoff) == ResizePollMillis
    backoff.waitMillis = ResizePollMillis
    check growGraceMillis(backoff) == 2 * ResizePollMillis
    backoff.waitMillis = 4 * ResizePollMillis
    check growGraceMillis(backoff) == 8 * ResizePollMillis
    backoff.waitMillis = MaxGrowBackoffMillis
    check growGraceMillis(backoff) == MaxGrowBackoffMillis

  test "a lost daemon restores only what the bridge's own narrowing took":
    # Never narrowed itself: a target the daemon set is kept.
    var never = initSelfNarrowing(1, 8, evidenceObservedReader)
    check never.widthAfterDaemonLost(3, 8) == 3
    # Narrowed itself from 8 to 1: back to 8.
    var own = initSelfNarrowing(1, 8, evidenceObservedReader)
    own.noteNarrowAnswer(1, 1, 0, before = 8)
    check own.widthAfterDaemonLost(1, 8) == 8
    # The daemon had narrowed it to 4 first, then the bridge to 1: back to
    # 4, where the daemon had put it.
    var both = initSelfNarrowing(1, 8, evidenceObservedReader)
    both.noteNarrowAnswer(1, 1, 0, before = 4)
    check both.widthAfterDaemonLost(1, 8) == 4
    # A narrowing the daemon clamped to where it was is no narrowing.
    var clamped = initSelfNarrowing(1, 8, evidenceObservedReader)
    clamped.noteNarrowAnswer(1, 3, 0, before = 3)
    check clamped.widthAfterDaemonLost(3, 8) == 3
    # Never above the grant.
    var wide = initSelfNarrowing(1, 8, evidenceObservedReader)
    wide.noteNarrowAnswer(1, 1, 0, before = 8)
    check wide.widthAfterDaemonLost(1, 6) == 6

  test "a target the daemon lowered after the bridge's own narrowing wins":
    # Narrowed itself 8 -> 1, grew back to 8, then RunQuota narrowed it to 2
    # for a waiter, and the daemon is lost: 2 is a target the daemon set,
    # kept as a bridge without self-narrowing keeps it. At the first
    # implementation the bridge restored 8.
    var narrowing = initSelfNarrowing(1, 8, evidenceObservedReader)
    narrowing.noteNarrowAnswer(1, 1, 0, before = 8)
    narrowing.noteDaemonTarget(before = 8, after = 2)
    check narrowing.widthAfterDaemonLost(2, 8) == 2
    # Its own narrowing after that restores up to the daemon's 2, no more.
    narrowing.noteNarrowAnswer(1, 1, 100, before = 2)
    check narrowing.widthAfterDaemonLost(1, 8) == 2
    # The daemon widening it changes nothing to restore.
    var widened = initSelfNarrowing(1, 8, evidenceObservedReader)
    widened.noteNarrowAnswer(1, 1, 0, before = 8)
    widened.noteDaemonTarget(before = 1, after = 8)
    check widened.widthAfterDaemonLost(1, 8) == 8
    # A daemon narrowing before any of the bridge's own is kept as before.
    var daemonOnly = initSelfNarrowing(1, 8, evidenceObservedReader)
    daemonOnly.noteDaemonTarget(before = 8, after = 3)
    check daemonOnly.widthAfterDaemonLost(3, 8) == 3

  when defined(linux):
    test "an absent or zero wait channel is unknown only for a sleeper":
      check classifyWait("pipe_read\n", "S") == waitOnPipe
      # What Linux 6.18.55 reports for a thread blocked on the jobserver's
      # FIFO, in a `read` and in `select`/`poll` (make, ninja): without them
      # the bridge never sees a waiting reader there.
      check classifyWait("anon_pipe_read", "S") == waitOnPipe
      check classifyWait("poll_schedule_timeout.constprop.0", "S") ==
        waitOnPipe
      check classifyWait("do_poll.constprop.0", "S") == waitOnPipe
      check classifyWait("do_nanosleep", "S") == waitNo
      # A failed ptrace check shows `0`, a kernel without kallsyms has
      # no file. Both need the thread's state to distinguish a sleeper.
      check classifyWait("0", "R") == waitNo
      check classifyWait("0", "S") == waitUnknown
      check classifyWait("0", "D") == waitUnknown
      check classifyWait("0", "") == waitNo
      check classifyWait("", "S") == waitUnknown
      check classifyWait("", "D") == waitUnknown
      check classifyWait("", "R") == waitNo
      check classifyWait("", "") == waitNo

    test "only a thread whose wait stays hidden look after look blinds " &
        "the watch":
      # A hidden wait reads `0` at every look while the thread sleeps. A
      # thread caught queued on its way to sleep reads `0` until the
      # scheduler dequeues it (up to 183 ms measured on a loaded host), and
      # on a loaded host another thread may be caught at the next look.
      # Neither of those is a hidden wait.
      const a = "/proc/10/task/10"
      const b = "/proc/10/task/11"
      const poll = 100'i64
      var waits: UnknownWaits
      check not waits.noteLook(@[], 0)
      # Other threads at each look, or the same one with a gap: never.
      check not waits.noteLook(@[a], 100)
      check not waits.noteLook(@[b], 200)
      check not waits.noteLook(@[a], 300)
      check not waits.noteLook(@[], 400)
      # The same thread at every look, whatever else reads `0` beside it:
      # not before both the looks and the time are reached.
      var now = 1_000'i64
      check not waits.noteLook(@[a], now)
      while now + poll < 1_000 + UnknownWaitMillis:
        now += poll
        check not waits.noteLook(@[a, b], now)
      now = 1_000 + UnknownWaitMillis
      check waits.noteLook(@[a], now)
      # A look at which it reads anything else starts it again.
      check not waits.noteLook(@[b], now + poll)
      # Looks that span the time but are too few (a bridge whose own polls
      # were held up) are not enough either.
      var sparse: UnknownWaits
      check not sparse.noteLook(@[a], 0)
      check not sparse.noteLook(@[a], 2 * UnknownWaitMillis)
      check sparse.noteLook(@[a], 2 * UnknownWaitMillis + poll)
      check UnknownWaitLooks == 3

  test "which evidence each platform has":
    when defined(linux):
      check PlatformReaderEvidence == evidenceObservedReader
    elif defined(macosx):
      check PlatformReaderEvidence == evidenceAllTokensOut
    else:
      check PlatformReaderEvidence == evidenceNone

  when defined(posix):
    test "the unused tokens are counted without taking any":
      var fifo = openJobserverFifo(5)
      defer: fifo.closeJobserverFifo()
      check fifo.idleTokens() == 5
      check fifo.idleTokens() == 5
      let reader = posix.open(fifo.path.cstring, O_RDONLY or O_NONBLOCK)
      check reader >= 0
      var held: array[2, char]
      check posix.read(reader, addr held[0], held.len) == 2
      check fifo.idleTokens() == 3
      check fifo.served == 5
      discard posix.close(reader)

    # THE COUNT IS READ THROUGH A READ-ONLY DESCRIPTOR, on every POSIX
    # platform. XNU answers FIONREAD on a FIFO descriptor opened read-write
    # twice, the read side's count overwritten by the write side's (always
    # 0): `fifo_ioctl` in
    # https://github.com/apple-oss-distributions/xnu/blob/main/bsd/miscfs/fifofs/fifo_vnops.c
    # A 0 reads as "every token in use", so a macOS bridge counting through
    # its read-write descriptor never narrowed. Linux answers either
    # descriptor; one method serves both.
    test "the idle count goes through a read-only descriptor":
      var fifo = openJobserverFifo(5)
      defer: fifo.closeJobserverFifo()
      check fifo.countFd >= 0
      check fifo.countFd != fifo.fd
      check (fcntl(fifo.countFd, F_GETFL) and O_ACCMODE) == O_RDONLY
      check (fcntl(fifo.countFd, F_GETFD) and FD_CLOEXEC) != 0
      check fifo.idleTokens() == 5
      # The count needs only the read-only descriptor. Linux would answer
      # through the read-write one too, so without this a count taken
      # through `fd` again would pass here and fail only on macOS.
      var countOnly = fifo
      countOnly.fd = -1
      check countOnly.idleTokens() == 5
      # Tokens the bridge itself moves are counted, both ways.
      check fifo.withholdTokens(2) == 2
      check fifo.idleTokens() == 3
      check fifo.issueTokens(4) == 4
      check fifo.idleTokens() == 7
      # As are tokens a client of the command takes and hands back.
      let reader = posix.open(fifo.path.cstring, O_RDONLY or O_NONBLOCK)
      check reader >= 0
      var held: array[6, char]
      check posix.read(reader, addr held[0], held.len) == 6
      check fifo.idleTokens() == 1
      let writer = posix.open(fifo.path.cstring, O_WRONLY or O_NONBLOCK)
      check writer >= 0
      check posix.write(writer, addr held[0], 6) == 6
      check fifo.idleTokens() == 7
      discard posix.close(writer)
      discard posix.close(reader)
      # Closing the FIFO closes the counting descriptor too.
      let counting = fifo.countFd
      fifo.closeJobserverFifo()
      check fifo.countFd == -1
      check fcntl(counting, F_GETFD) == -1

    # A NARROWING TAKES THE IDLE TOKENS OUT FIRST (`narrowIdleOut`), then
    # asks, and the loop then brings the tokens in circulation to whatever
    # target is in force (`settleTokens`). The FIFO is real; the daemon's
    # answer is a closure. JUSTIFIED STAND-IN: the order is what is under
    # test -- what the FIFO holds AT THE MOMENT the narrowing is asked, and
    # a clamp or a failure at exactly that moment -- and a real daemon
    # answers over a socket at an instant this test cannot pin. The same
    # path against a real daemon is in t_jobserver_self_narrowing.nim (a
    # clamped narrowing, a lost daemon).
    test "a narrowing withholds the idle tokens before it asks":
      var fifo = openJobserverFifo(7) # 8 slots
      defer: fifo.closeJobserverFifo()
      var seenServed, seenIdle = -1
      let outcome = fifo.narrowIdleOut(8, 1,
        proc (asked: int): int =
        seenServed = fifo.served
        seenIdle = fifo.idleTokens()
        asked)
      # When it asked, every idle token was already out of the FIFO and no
      # longer counted as served: the target asked is what is still out.
      check seenServed == 0
      check seenIdle == 0
      check outcome.withheld == 7
      check outcome.asked == 1
      check outcome.inForce == 1
      fifo.settleTokens(outcome.inForce)
      check fifo.served + 1 == 1

    test "a reader that took the idle tokens first leaves nothing to ask":
      var fifo = openJobserverFifo(3) # 4 slots
      defer: fifo.closeJobserverFifo()
      let reader = posix.open(fifo.path.cstring, O_RDONLY or O_NONBLOCK)
      check reader >= 0
      var held: array[3, char]
      # Counted idle a moment ago; read by the command since.
      check posix.read(reader, addr held[0], held.len) == 3
      var asked = 0
      let outcome = fifo.narrowIdleOut(4, 1,
        proc (slots: int): int =
        inc asked
        slots)
      check asked == 0
      check outcome.withheld == 0
      check outcome.inForce == 4
      # Nothing owed: the command holds what it was given.
      check fifo.served == 3
      discard posix.close(reader)

    test "a clamped narrowing gives the tokens back, and so does a failed one":
      var fifo = openJobserverFifo(7) # 8 slots
      defer: fifo.closeJobserverFifo()
      # Clamped to 3 (sub-leases hold that much): two of the seven come back.
      let clamped = fifo.narrowIdleOut(8, 1, proc (asked: int): int = 3)
      check clamped.withheld == 7
      check clamped.asked == 1
      check clamped.inForce == 3
      check fifo.served == 0
      fifo.settleTokens(clamped.inForce)
      check fifo.served == 2
      check fifo.idleTokens() == 2
      # Refused: the target in force stays 3, and the loop's settle puts
      # back the two tokens taken out before the request failed.
      var failed = false
      var servedWhenAsked = -1
      try:
        discard fifo.narrowIdleOut(3, 1,
          proc (asked: int): int =
          servedWhenAsked = fifo.served
          raise newException(RunQuotaClientError, "refused"))
      except RunQuotaClientError:
        failed = true
      check failed
      check servedWhenAsked == 0
      check fifo.served == 0
      fifo.settleTokens(3)
      check fifo.served == 2
      check fifo.idleTokens() == 2
      # Owed the other way: a target below what is served withholds the
      # tokens that are back in the FIFO.
      fifo.settleTokens(1)
      check fifo.served == 0

    # GROW REQUESTS ARE READ AT EVERY TURN (`growRequestsThisTurn`), and
    # those that arrive while the bridge is still moving its tokens to a
    # target are dropped, not kept for a later turn as demand that skips the
    # backoff.
    test "grow requests are drained every turn, and dropped while unsettled":
      var fifo = openJobserverFifo(0)
      defer: fifo.closeJobserverFifo()
      check fifo.openGrowRequests()
      check askBridgeToGrow(fifo.path)
      check askBridgeToGrow(fifo.path)
      check not fifo.growRequestsThisTurn(settled = false)
      # Drained: nothing is left for the next settled turn.
      check not fifo.growRequestsThisTurn(settled = true)
      check askBridgeToGrow(fifo.path)
      check fifo.growRequestsThisTurn(settled = true)
      check not fifo.growRequestsThisTurn(settled = true)
      fifo.closeGrowRequests()
      check not askBridgeToGrow(fifo.path)
      check not fifo.growRequestsThisTurn(settled = true)

  when defined(linux):
    test "a process blocked reading the FIFO is a waiting reader":
      var fifo = openJobserverFifo(0)
      defer: fifo.closeJobserverFifo()
      # A process that holds the FIFO open and sleeps: not waiting for it.
      let sleeper = startProcess("/bin/sh", args = ["-c",
        "exec 3<>" & quoteShell(fifo.path) & "; exec sleep 5"],
        options = {})
      defer: sleeper.close()
      # A process blocked in read(2) on it, as a jobserver client is.
      let reader = startProcess("/bin/sh", args = ["-c",
        "exec head -c 1 " & quoteShell(fifo.path) & " >/dev/null"],
        options = {})
      defer: reader.close()
      var seenReader = false
      for _ in 0 ..< 100:
        if tokenReaderWaiting(reader.processID, fifo.path):
          seenReader = true
          break
        sleep(20)
      check seenReader
      check not tokenReaderWaiting(sleeper.processID, fifo.path)
      # Another bridge's FIFO, which it does not hold, is not the one it
      # waits on: a real FIFO, so the check compares two files that exist.
      var other = openJobserverFifo(0)
      defer: other.closeJobserverFifo()
      var otherInfo: Stat
      check stat(other.path.cstring, otherInfo) == 0
      check S_ISFIFO(otherInfo.st_mode)
      check not tokenReaderWaiting(reader.processID, other.path)
      sleeper.terminate()
      check fifo.issueTokens(1) == 1
      check reader.waitForExit(5000) == 0
      discard sleeper.waitForExit(5000)

    test "the walk for holders backs off while none holds the FIFO":
      var fifo = openJobserverFifo(0)
      defer: fifo.closeJobserverFifo()
      let idle = startProcess("/bin/sh", args = ["-c", "exec sleep 5"],
        options = {})
      defer: idle.close()
      var watch = initReaderWatch(idle.processID, fifo.path)
      check watch.look(0) == lookNotWaiting
      check watch.walkInterval == HolderRebuildMillis
      check watch.look(HolderRebuildMillis) == lookNotWaiting
      check watch.walkInterval == 2 * HolderRebuildMillis
      check watch.look(3 * HolderRebuildMillis) == lookNotWaiting
      check watch.walkInterval == MaxHolderRebuildMillis
      check watch.look(3 * HolderRebuildMillis + MaxHolderRebuildMillis) ==
        lookNotWaiting
      check watch.walkInterval == MaxHolderRebuildMillis
      check watch.holderCount == 0
      idle.terminate()
      discard idle.waitForExit(5000)

    test "a cached holder that let the FIFO go is not taken for a reader":
      # Found holding the FIFO at a walk; before the next walk it closes it
      # and blocks reading another pipe. Counted from the cache alone, that
      # read was taken for a reader waiting on the bridge.
      var fifo = openJobserverFifo(0)
      defer: fifo.closeJobserverFifo()
      var other = openJobserverFifo(0)
      defer: other.closeJobserverFifo()
      let holder = startProcess("/bin/sh", args = ["-c",
        "exec 3<>" & quoteShell(fifo.path) & "; sleep 0.5; exec 3>&-; " &
        "exec head -c 1 <>" & quoteShell(other.path)], options = {})
      defer: holder.close()
      var watch = initReaderWatch(holder.processID, fifo.path)
      var found = false
      for _ in 0 ..< 20:
        watch = initReaderWatch(holder.processID, fifo.path)
        discard watch.look(0)
        # The shell, and the `sleep` it started with the FIFO inherited.
        if watch.holderCount >= 1:
          found = true
          break
        sleep(10)
      check found
      let cached = watch.holderCount
      # Now it reads the other pipe, and no walk is due before 1 s.
      sleep(1_000)
      check watch.look(10) == lookNotWaiting
      # Checked when it seemed to wait, and dropped.
      check watch.holderCount < cached
      check other.issueTokens(1) == 1
      check holder.waitForExit(5000) == 0

    test "a zombie in the tree does not make the watch blind":
      # The shell forks `sleep 0` and then becomes `sleep 5`, which never
      # reaps it: a zombie, whose /proc/<pid>/fd is root's and 0500.
      var fifo = openJobserverFifo(0)
      defer: fifo.closeJobserverFifo()
      let parent = startProcess("/bin/sh", args = ["-c",
        "sleep 0 & exec sleep 5"], options = {})
      defer: parent.close()
      var zombie = ""
      for _ in 0 ..< 100:
        for child in readFile("/proc/" & $parent.processID & "/task/" &
            $parent.processID & "/children").splitWhitespace():
          let stat = try: readFile("/proc/" & child & "/stat")
                     except IOError: ""
          if ") Z " in stat: zombie = child
        if zombie.len > 0: break
        sleep(20)
      check zombie.len > 0
      var info: Stat
      check stat(fifo.path.cstring, info) == 0
      # Its `fd` cannot be opened, yet it holds nothing and hides nothing.
      check holdsFile(zombie, info.st_dev, info.st_ino) == holdNo
      var watch = initReaderWatch(parent.processID, fifo.path)
      check watch.look(0) == lookNotWaiting
      check not watch.isBlind
      parent.terminate()
      discard parent.waitForExit(5000)

    test "a process whose main thread has exited is seen through its " &
        "live thread":
      # The leader calls pthread_exit while another thread opens the FIFO
      # and blocks reading it. The leader then reads Z with no memory map
      # and /proc/<pid>/fd is root's, as for a zombie, but the process
      # lives and waits for a token: it holds the FIFO (`holdsFile`), and
      # the watch sees the reader, neither blind nor taking it for nothing.
      if findExe("python3").len == 0:
        skip()
      else:
        var fifo = openJobserverFifo(0)
        defer: fifo.closeJobserverFifo()
        let script = "import ctypes, os, sys, threading\n" &
          "def reader():\n" &
          "    fd = os.open(sys.argv[1], os.O_RDWR)\n" &
          "    os.read(fd, 1)\n" &
          "threading.Thread(target=reader).start()\n" &
          "ctypes.CDLL(None).pthread_exit(None)\n"
        let process = startProcess(findExe("python3"),
          args = ["-c", script, fifo.path], options = {})
        defer: process.close()
        let pid = $process.processID
        var info: Stat
        check stat(fifo.path.cstring, info) == 0
        var leaderGone = false
        var held = holdNo
        var seen = lookNotWaiting
        for _ in 0 ..< 250:
          let stat = try: readFile("/proc/" & pid & "/stat")
                     except IOError: ""
          leaderGone = ") Z " in stat
          if leaderGone:
            held = holdsFile(pid, info.st_dev, info.st_ino)
            var watch = initReaderWatch(process.processID, fifo.path)
            seen = watch.look(0)
            if seen == lookWaiting and held == holdYes: break
          sleep(20)
        check leaderGone
        check held == holdYes
        check seen == lookWaiting
        check fifo.issueTokens(1) == 1
        check process.waitForExit(5000) == 0

    # AS ROOT, THE LEADER'S `fd` OPENS AND IS EMPTY. A leader that called
    # pthread_exit has no descriptor table. Its /proc/<pid>/fd is root's and
    # 0500, so for this user it is unreadable, but for root (or a process
    # with CAP_DAC_READ_SEARCH, as in a root CI container) it opens and
    # lists nothing. The live threads must be read either way.
    #
    # JUSTIFIED STAND-IN: root's view cannot be had without privilege. Under
    # `unshare -r`, uid 0 in a user namespace still gets EACCES on that
    # directory (measured on a Linux 6.12 workstation: the leader's `fd` belongs
    # to the initial namespace's root, over which the namespace holds no
    # capability). So the procfs entries `holdsFile` reads -- each task's
    # `stat`, `status` and `fd` -- are laid out in a scratch directory
    # (`procRoot`) as root would see them, and the `fd` entry of the live
    # thread is a symlink to a real FIFO, compared by device and inode as
    # /proc's own are. The real, unprivileged view is the case above.
    when defined(linux):
      proc fakeTask(dir, state: string; hasMap: bool;
                    fds: openArray[string] = []; started = 0) =
        ## One task directory as procfs shows it: `stat` with `state` in
        ## field 3, `status` with `VmSize` only while it has a memory map,
        ## and an `fd` directory whose entries link to `fds`.
        createDir(dir / "fd")
        var fields = @[state]
        for i in 1 .. 25: fields.add "0"
        fields[19] = $started
        writeFile(dir / "stat", "4242 (python3) " & fields.join(" ") & "\n")
        writeFile(dir / "status", "Name:\tpython3\nState:\t" & state &
          "\n" & (if hasMap: "VmSize:\t  10000 kB\n" else: "") &
          "Threads:\t2\n")
        for i, target in fds:
          createSymlink(target, dir / "fd" / $(i + 3))

      test "a sleeping FIFO holder without wchan blinds the watch only " &
          "after three looks spanning a second":
        var fifo = openJobserverFifo(0)
        defer: fifo.closeJobserverFifo()
        let root = createTempDir("rqproc", "")
        defer: removeDir(root)
        let leader = root / "4242"
        let task = leader / "task" / "4242"
        fakeTask(leader, "S", true, [fifo.path])
        fakeTask(task, "R", true)
        writeFile(task / "children", "")
        let worker = leader / "task" / "4243"
        fakeTask(worker, "S", true)
        var watch = initReaderWatch(4242, fifo.path, procRoot = root)
        check watch.look(0) == lookNotWaiting
        check watch.holderCount == 1
        check watch.look(500) == lookNotWaiting
        # The worker exits. Its replacement has the same tid, so only
        # the start time shows that the first two looks belong to another
        # thread. The running leader must never count.
        fakeTask(worker, "S", true, started = 42)
        check watch.look(1_000) == lookNotWaiting
        check watch.look(1_500) == lookNotWaiting
        check watch.look(2_000) == lookBlind

      test "a leader that has left is read through its live threads even " &
          "when its own fd directory opens empty (root's view)":
        var fifo = openJobserverFifo(0)
        defer: fifo.closeJobserverFifo()
        var info: Stat
        check stat(fifo.path.cstring, info) == 0
        let root = createTempDir("rqproc", "")
        defer: removeDir(root)
        # pthread_exit'ed leader 4242, empty `fd`; live thread 4243 holds
        # the FIFO.
        fakeTask(root / "4242", "Z", hasMap = false)
        fakeTask(root / "4242" / "task" / "4242", "Z", hasMap = false)
        fakeTask(root / "4242" / "task" / "4243", "S", hasMap = true,
          [fifo.path])
        check holdsFile("4242", info.st_dev, info.st_ino, root) == holdYes
        # A live leader whose table is empty holds nothing, and its threads
        # (which share that table) are not consulted.
        fakeTask(root / "7", "S", hasMap = true)
        fakeTask(root / "7" / "task" / "8", "S", hasMap = true, [fifo.path])
        check holdsFile("7", info.st_dev, info.st_ino, root) == holdNo
        # Every thread has left: nothing is held.
        fakeTask(root / "9", "Z", hasMap = false)
        fakeTask(root / "9" / "task" / "9", "Z", hasMap = false)
        fakeTask(root / "9" / "task" / "10", "Z", hasMap = false)
        check holdsFile("9", info.st_dev, info.st_ino, root) == holdNo

suite "a range asked of an older daemon":
  test "below the negotiated-widths minor, the range becomes one value":
    var resources = resourceVector(milliCpu(16000), bytes(1024'u64))
    let range = WidthRange(present: true, minMilli: 2000,
      preferredMilli: 16000, resizable: true)
    # Minor 5, 8-slot budget: asked for 8 (capped), no block written.
    check not widthForPeer(range, 5, 8000, resources).present
    check resources.cpu.value == 8000'u32
    # Never below the minimum, even when the budget is smaller.
    resources.cpu = milliCpu(16000)
    discard widthForPeer(WidthRange(present: true, minMilli: 4000,
      preferredMilli: 16000), 5, 2000, resources)
    check resources.cpu.value == 4000'u32
    # At minor 6 the range travels unchanged.
    resources.cpu = milliCpu(16000)
    check widthForPeer(range, NegotiatedWidthsMinor, 8000, resources) == range
    check resources.cpu.value == 16000'u32

  test "memory per slot reaches an older daemon as the preferred width's":
    # An older daemon ignores the flag and would read 512 MiB as the whole
    # lease's: it is sent the preferred width's total instead, never less
    # than was meant, and no flag.
    const MiB = 1024'u64 * 1024'u64
    let range = WidthRange(present: true, minMilli: 1000,
      preferredMilli: 32000, resizable: true, memoryPerSlot: true)
    var resources = resourceVector(milliCpu(32000), bytes(512'u64 * MiB))
    let older = widthForPeer(range, MemoryPerSlotMinor - 1, 8000, resources)
    check older.present
    check not older.memoryPerSlot
    check older.minMilli == 1000'u32 and older.preferredMilli == 32000'u32
    check resources.memory.value == 32'u64 * 512'u64 * MiB
    # Below negotiated widths: one value, capped to the budget, and the
    # memory of that value.
    resources = resourceVector(milliCpu(32000), bytes(512'u64 * MiB))
    check not widthForPeer(range, 5, 8000, resources).present
    check resources.cpu.value == 8000'u32
    check resources.memory.value == 8'u64 * 512'u64 * MiB
    # At the minor the flag and the per-slot figure travel unchanged.
    resources = resourceVector(milliCpu(32000), bytes(512'u64 * MiB))
    check widthForPeer(range, MemoryPerSlotMinor, 8000, resources) == range
    check resources.memory.value == 512'u64 * MiB

suite "RUNQUOTA_JOBSERVER_TREE":
  test "a bridge appends its own FIFO path to the inherited list":
    check treeWith("", "/tmp/a/fifo") == "/tmp/a/fifo"
    check treeWith("/x/fifo", "/tmp/b/fifo") == "/x/fifo:/tmp/b/fifo"

  test "a ':' or '%' in a path is encoded, so no path splits the list":
    check treeItem("/tmp/a:b/fifo") == "/tmp/a%3Ab/fifo"
    check treeItem("/t%/f") == "/t%25/f"
    check treeItem("/t%3A/f") == "/t%253A/f"
    check treeWith("/x/fifo", "/tmp/a:b/fifo") == "/x/fifo:/tmp/a%3Ab/fifo"
