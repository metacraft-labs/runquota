## The pure parts of `runquota jobserver` and of the sub-lease wire form:
## token arithmetic, the `MAKEFLAGS` the command receives, the width flags
## removed from make and ninja, joining an inherited bridge, `--mem` sizes,
## `RUNQUOTA_PARENT_LEASE` parsing and the `RequestSubLease` codec.
##
## NO MOCKS: every case is a value in and a value out. The behaviour against
## real tools and a real daemon is in `tests/integration/t_jobserver_command.nim`
## and `tests/integration/t_sub_lease_admission.nim`.
import std/[options, os, osproc, posix, strutils, unittest]

import runquota_client
import runquota_core
import runquota_protocol
import runquota_cli_support/jobserver_command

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
    backoff.noteGrow()
    # Narrowed back with none of its tokens taken: wait one poll.
    backoff.noteNarrowed(1_000)
    check backoff.waitMillis == ResizePollMillis
    check not backoff.mayGrow(1_000 + ResizePollMillis - 1)
    check backoff.mayGrow(1_000 + ResizePollMillis)
    var expected = ResizePollMillis
    for _ in 1 .. 20:
      backoff.noteGrow()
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

  test "the wait resets as soon as a token from a grow is taken":
    var backoff: GrowBackoff
    for _ in 1 .. 6:
      backoff.noteGrow()
      backoff.noteNarrowed(0)
    check backoff.waitMillis == ResizePollMillis * 32
    backoff.noteGrow()
    backoff.noteGrowTokenTaken()
    check backoff.waitMillis == 0
    check backoff.mayGrow(0)
    # The grow was used, so narrowing afterwards (the work ended) starts
    # no wait, and the next unused grow waits one poll again.
    backoff.noteNarrowed(10_000)
    check backoff.mayGrow(10_000)
    backoff.noteGrow()
    backoff.noteNarrowed(20_000)
    check backoff.waitMillis == ResizePollMillis
    # A token taken with no grow standing changes nothing.
    backoff.noteGrowTokenTaken()
    check backoff.waitMillis == ResizePollMillis

  test "a command that never reads a token asks to grow about " &
      "log2(30 s / poll) times per 30 s, on a host that is always free":
    # The macOS bridge on a free host with `sleep` under it, tick by tick
    # (`OwedPollMillis * 4`): every token out counts as demand, so after a
    # poll of it the bridge asks to grow and is widened at once; the new
    # tokens then sit unused, and after a poll of that it narrows back.
    const Tick = 20
    var backoff: GrowBackoff
    var widened = false
    var since = 0 # when the current condition began
    var grows: seq[int] = @[]
    var now = 0
    while now < 120_000:
      if widened:
        # Every token idle: narrow after one poll of it.
        if now - since >= ResizePollMillis:
          backoff.noteNarrowed(now)
          widened = false
          since = now
      else:
        # Every token out: demand for one poll, then grow when allowed.
        if now - since >= ResizePollMillis and backoff.mayGrow(now):
          backoff.noteGrow()
          grows.add now
          widened = true
          since = now
      now += Tick
    proc inWindow(fromMs: int): int =
      for at in grows:
        if at >= fromMs and at < fromMs + 30_000: inc result
    # log2(30 s / 100 ms) is about 8.2; the first window also holds the
    # first ask, which waits for nothing.
    checkpoint "grows at " & $grows
    check inWindow(0) <= 10
    check inWindow(0) >= 7
    # Once at the cap, one ask per 30 s plus its two polls.
    check inWindow(60_000) <= 1
    check inWindow(90_000) <= 1
    # Without the backoff the same loop asks about every 200 ms.
    check grows.len < 20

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
      # Its own other pipe is not the FIFO.
      check not tokenReaderWaiting(reader.processID, fifo.path & ".other")
      sleeper.terminate()
      check fifo.issueTokens(1) == 1
      check reader.waitForExit(5000) == 0
      discard sleeper.waitForExit(5000)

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
