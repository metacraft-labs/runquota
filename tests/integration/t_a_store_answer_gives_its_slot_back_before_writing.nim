## A store answer gives its slot back BEFORE it is written: a client that
## stops reading its answer holds no place another client needs.
##
## THE PROPERTY, AS AN ORDER, with no time threshold. Stats answers have ONE
## slot. Client A asks for a ranking larger than the socket's buffer and
## reads nothing; once its answer has begun to arrive (A's socket is
## readable), the daemon is writing it and cannot finish. Client B then asks
## for a small ranking:
##
## * B is answered while A still reads nothing;
## * A then reads its whole answer: A's connection was never closed, so B was
##   not answered only because A's write timed out.
##
## With the slot held through the write, B waits until A's answer times out
## (`RUNQUOTA_ANSWER_TIMEOUT_MS`), the daemon closes A, and A's late read
## fails.
##
## SIZING has TWO slots: two clients each ask for an export page (up to
## 768 KiB) and read nothing; once both pages have begun to arrive, a third
## client's sizing request, refused before the store is read but inside the
## slot, must be answered; then both pages are read whole.
##
## ANTI-VACUITY. A's answer must not fit the socket: its encoded length must
## exceed three times `net.core.wmem_default`, and stay under one frame (a
## larger answer is refused with a short error). On macOS, which has no
## such setting, the bound is a local stream socket's send and receive
## space together (`net.local.stream.sendspace` + `recvspace`). The
## ranking's limit is chosen from a control ranking's size per entry. A
## must have begun receiving before B asks, so B cannot have gone first.
##
## FALSIFYING MUTATIONS (the kit applies each; each must fail): giving the
## stats slot back after the write, as before; the same for sizing.
##
## NO MOCKS: a real private `runquotad`, the ordinary client library, a real
## store. ISOLATION: `private_daemon_fixture`'s fresh 0700 directory and
## private endpoint policy; only processes this file started are signalled.

when defined(linux) or defined(macosx):
  import std/[net, options, os, osproc, posix, strtabs, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_ipc
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import named_host_file
  import pinned_cpu_pressure
  import private_daemon_fixture

  const
    GiB = 1024'i64 * 1024 * 1024
    MiB = 1024'i64 * 1024
    Keys = 40_000
    PerBatch = 2_000
    ControlLimit = 1_000
    TargetBytes = 900_000
    AnswerTimeoutMillis = 60_000

  proc startDaemon(root, socket: string): Process =
    var env = privateEnv(socket)
    env["RUNQUOTA_ANSWER_TIMEOUT_MS"] = $AnswerTimeoutMillis
    var args = @["--socket", socket,
      "--host-config", namedHostFile(root / "host.toml"),
      "--host-identity-file", root / "host-id",
      "--observation-db", root / "observations.sqlite3",
      "--estimate-db", root / "est.sqlite",
      "--cpu-milli", "4000",
      "--memory-bytes", $(8 * GiB),
      "--memory-pressure-source", "unavailable",
      "--ambient-sample-interval-millis", "0",
      "--measurement", "capture=on"]
    args.add(pinnedCpuPressureArgs(root))
    startProcess(daemonPath(), env = env, args = args,
      options = {poParentStreams})

  proc captureOn(): bool =
    for _ in 0 ..< 600:
      try:
        var client = runquota_client.connectDefault()
        defer: client.close()
        if "\"capture_enabled\":true" in client.inspectionJson("observations"):
          return true
      except CatchableError:
        discard
      sleep(50)

  proc seedKeys(store: ObservationStore) =
    ## `Keys` executions, one per stats key, so a host ranking has `Keys`
    ## entries to give.
    var hostId, hardwareId: string
    for pair in store.readHostHardware():
      hostId = pair.hostId
      hardwareId = pair.hardwareId
      break
    doAssert hostId.len > 0, "the daemon wrote no host row"
    let base = unixMillisNow() - 3_600_000
    for b in 0 ..< Keys div PerBatch:
      let runId = "keys-" & $b
      let started = base + int64(b) * 1_000
      var runs = @[RunRow(runId: runId, hostId: hostId, tool: "synthetic",
        toolVersion: "1", invocationKind: "build",
        startedAtUnixMillis: started, captureCompleteness: ccComplete,
        project: some("keys"), entryPoint: some("build"))]
      var execs: seq[ExecutionRow] = @[]
      for e in 0 ..< PerBatch:
        let n = b * PerBatch + e
        execs.add(ExecutionRow(executionId: runId & "-" & $e, hostId: hostId,
          hardwareId: some(hardwareId), runId: runId,
          commandStatsId: "slot-key-" & $n,
          startedAtUnixMillis: started + int64(e),
          finishedAtUnixMillis: started + int64(e) + 100,
          durationMillis: 100 + int64(n mod 997), exitStatus: 0,
          termination: tExited, attempt: 1, peakRssBytes: 64 * MiB,
          captureCompleteness: ccComplete))
      doAssert store.appendBatch(runs, execs), store.lastError

  proc rankingQuery(limit: int): string =
    encodeStatsQuery(StatsQueryMessage(subject: statsSubjectRanking,
      scope: statsScopeWireHost, span: profileSpanWireAll,
      limit: uint32(limit)))

  proc readable(client: var RunQuotaClient; timeoutMs: cint): bool =
    var fds = [TPollfd(fd: cint(client.connection.socket.getFd),
      events: POLLIN)]
    poll(addr fds[0], 1, timeoutMs) == 1 and (fds[0].revents and POLLIN) != 0

  when defined(linux):
    const BufferName = "wmem_default"

    proc wmemDefault(): int =
      parseInt(readFile("/proc/sys/net/core/wmem_default").strip)
  else:
    const BufferName = "net.local.stream sendspace + recvspace"

    proc sysctlByNameT(name: cstring; oldp: pointer; oldlenp: ptr csize_t;
                       newp: pointer; newlen: csize_t): cint {.
      importc: "sysctlbyname", header: "<sys/sysctl.h>".}

    proc sysctlNumber(name: string): int =
      ## A numeric sysctl, 4 or 8 bytes wide: the kernel says how many it
      ## wrote, and the low ones come first (Apple's CPUs are little-endian).
      var value = 0'u64
      var size = csize_t(sizeof(value))
      doAssert sysctlByNameT(name.cstring, addr value, addr size, nil, 0) == 0,
        "sysctl " & name & " cannot be read"
      doAssert size == 4 or size == 8, "sysctl " & name & " is " & $size &
        " bytes wide"
      if size == 4: int(value and 0xFFFF_FFFF'u64) else: int(value)

    proc wmemDefault(): int =
      ## macOS: the bytes a local stream socket holds before its writer
      ## blocks: its send space and the peer's receive space together, the
      ## same role Linux's default plays for the guard below.
      sysctlNumber("net.local.stream.sendspace") +
        sysctlNumber("net.local.stream.recvspace")

  suite "a store answer gives its slot back before writing":
    let root = scratchDir("rqslotw")
    let socket = root / "d.sock"
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", socket)
    putEnv("RUNQUOTA_MEMORY_CAP", "none")
    var daemon = startDaemon(root, socket)
    prerequisite awaitSocket(daemon, socket),
      "the daemon did not bind " & socket
    prerequisite captureOn(), "capture never came on"
    stopOwned(daemon)
    seedKeys(openObservationStore(root / "observations.sqlite3"))
    daemon = startDaemon(root, socket)
    prerequisite awaitSocket(daemon, socket),
      "the daemon did not restart on " & socket
    prerequisite captureOn(), "capture never came back on"

    # THE CONTROL: the size of one ranking entry, read normally.
    var control = runquota_client.connectDefault()
    let controlAnswer = control.queryStats(statsSubjectRanking,
      scope = statsScopeWireHost, span = profileSpanWireAll,
      limit = uint32(ControlLimit))
    control.close()
    prerequisite controlAnswer.rankings.len == ControlLimit,
      "the control ranking gave " & $controlAnswer.rankings.len & " entries"
    let perEntry = encodeStatsResponse(controlAnswer).len div ControlLimit
    let bigLimit = min(Keys, TargetBytes div max(perEntry, 1))
    echo "    one entry " & $perEntry & " bytes; large ranking limit " &
      $bigLimit & "; " & BufferName & " " & $wmemDefault()

    test "a client that stops reading holds no stats slot":
      var a = connect(unixEndpoint(socket))
      defer: a.close()
      inc a.nextRequestId
      let aRequest = a.nextRequestId
      a.connection.sendFrame(encodeFrame(rqStatsQuery, FrameFlagRequest,
        aRequest, rankingQuery(bigLimit)))
      # VACUITY GUARD: A's answer has begun; the daemon is in its write.
      require a.readable(cint(AnswerTimeoutMillis div 2))

      var b = runquota_client.connectDefault()
      var bAnswered = false
      var bError = ""
      try:
        bAnswered = b.queryStats(statsSubjectRanking,
          scope = statsScopeWireHost, span = profileSpanWireAll,
          limit = 10).rankings.len == 10
      except CatchableError as error:
        bError = error.msg
      b.close()
      checkpoint "B: " & (if bError.len > 0: bError else: $bAnswered)

      # Only now does A read. Whole means its connection was never closed.
      var frame: RqspFrame
      var why: Diagnostic
      let aRead = a.connection.receiveFrame(frame, why, timeoutMs = 30_000)
      var answer: StatsResponseMessage
      let aDecoded = aRead and frame.header.messageKind == rqStatsResponse and
        decodeStatsResponse(frame.payload, answer)
      checkpoint "A read " & $aRead & ", kind " &
        (if aRead: $frame.header.messageKind else: "-") & ", " &
        $answer.rankings.len & " entries, " & $frame.payload.len & " bytes"
      check bAnswered
      check aDecoded
      check frame.header.requestId == aRequest
      check answer.rankings.len == bigLimit
      # VACUITY GUARD: the answer could not have fit the socket.
      check frame.payload.len > 3 * wmemDefault()

    test "two clients that stop reading hold no sizing slot":
      proc exportQuery(): string =
        encodeQuerySizing(QuerySizingMessage(what: swExport, project: "keys",
          sinceMillis: 7'u64 * 24 * 3_600_000, allUsers: true))
      var first = connect(unixEndpoint(socket))
      defer: first.close()
      var second = connect(unixEndpoint(socket))
      defer: second.close()
      var asked: array[2, uint64]
      inc first.nextRequestId
      asked[0] = first.nextRequestId
      first.connection.sendFrame(encodeFrame(rqQuerySizing, FrameFlagRequest,
        asked[0], exportQuery()))
      inc second.nextRequestId
      asked[1] = second.nextRequestId
      second.connection.sendFrame(encodeFrame(rqQuerySizing, FrameFlagRequest,
        asked[1], exportQuery()))
      # VACUITY GUARD: both pages have begun; both sizing slots' answers are
      # in their writes.
      require first.readable(cint(AnswerTimeoutMillis div 2))
      require second.readable(cint(AnswerTimeoutMillis div 2))

      # A sizing request refused for naming no project: refused inside the
      # slot, before the store is read.
      var third = runquota_client.connectDefault()
      var refused = false
      var thirdError = ""
      try:
        discard third.querySizing(QuerySizingMessage(what: swSizing,
          cpus: @[1'u32]))
      except RunQuotaClientError as error:
        thirdError = error.msg
        refused = third.lastDiagnostic.code == diagInvalidArgument
      third.close()
      checkpoint "third: " & thirdError

      var pages: array[2, int]
      var whole: array[2, bool]
      for i, client in [addr first, addr second]:
        var frame: RqspFrame
        var why: Diagnostic
        let read = client[].connection.receiveFrame(frame, why,
          timeoutMs = 30_000)
        var answer: SizingAnswerMessage
        whole[i] = read and frame.header.messageKind == rqSizingAnswer and
          frame.header.requestId == asked[i] and
          decodeSizingAnswer(frame.payload, answer)
        pages[i] = frame.payload.len
      checkpoint "pages " & $pages[0] & " and " & $pages[1] & " bytes"
      check refused
      check whole[0]
      check whole[1]
      # VACUITY GUARD: neither page could have fit the socket.
      check pages[0] > 3 * wmemDefault()
      check pages[1] > 3 * wmemDefault()

    stopOwned(daemon)
    removeDir(root)
else:
  import ../support/reasoned_skip
  platformUnavailable("t_a_store_answer_gives_its_slot_back_before_writing",
    "Linux and macOS", "it reads the host's default socket buffer size, " &
    "from /proc on Linux and from sysctl on macOS")
