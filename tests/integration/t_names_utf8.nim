## Text other tools read, besides the lease label: the session name
## (`runquota sessions --json`), the session group name (`runquota status
## --json`), and the command stats id (`runquota leases --json`, `runquota
## estimates --json`). Before this, any bytes passed, and one client could
## make those listings unreadable for every strict reader that sees them.
## Pinned:
##
## - a session name or a session group name that is not UTF-8 is REFUSED at
##   RegisterSession, by the daemon itself (the group is sent as a raw frame,
##   past the client's own check). Controls: valid non-ASCII names register.
##   Fails if either check is removed;
## - a command stats id is a hint and never fails a request: one that is not
##   UTF-8 is REPAIRED (U+FFFD), and one over the cap is cut before the
##   character the cap would split. Fails if the decoder keeps the bytes;
## - an estimate an OLDER daemon stored under such an id does not stop the
##   daemon: it starts, the listing is valid UTF-8, and the stored row is
##   left as it was (repaired when printed, never on loading). Fails if the
##   listing prints the stored bytes.
##
## NO MOCKS: a real daemon, its real estimate database, the shipped CLI.

import ../support/reasoned_skip

when defined(linux) or defined(macosx):
  import std/[os, osproc, strtabs, strutils, unittest]

  import runquota_client
  import runquota_codec
  import runquota_core
  import runquota_ipc
  import runquota_persistence
  import runquota_protocol
  import private_daemon_fixture
  import strict_utf8

  const
    MiB = 1024'u64 * 1024'u64
    Rule = "must be valid UTF-8"
    Replacement = "\xEF\xBF\xBD"
    BadNames = ["bad\xFFname", "x\xED\xA0\x80", "cut\xE2\x82"]

  type
    Fixture = object
      root, socket: string
      env: StringTableRef
      daemon: Process

  proc startFixture(tag: string; seed: proc (root: string) = nil): Fixture =
    result.root = scratchDir(tag)
    result.socket = result.root / "rq.sock"
    result.env = privateEnv(result.socket)
    if not seed.isNil:
      seed(result.root)
    let args = daemonArgs(result.root, result.socket,
      ["--cpu-milli", "4000", "--memory-bytes", $(4096'u64 * MiB)])
    result.daemon = launchOwned(result.root, result.socket, result.env, args,
      what = "the private daemon")
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", result.socket)
    putEnv("RUNQUOTA_MEMORY_CAP", "none")
    delEnv("RUNQUOTA_SESSION")
    delEnv("RUNQUOTA_SESSION_PRIORITY")
    delEnv("RUNQUOTA_PARENT_LEASE")

  proc registerRaw(client: var RunQuotaClient; name, group: string): (
      RqspMessageKind, string) =
    ## RegisterSession as a frame of its own, so the daemon sees a group
    ## name the client library would refuse to send. The answer's kind, and
    ## the refusal's message when it is one.
    inc client.nextRequestId
    var why: Diagnostic
    let payload = encodeRegisterSession(RegisterSessionMessage(name: name,
      version: "1", metadata: metadataNone(),
      group: SessionGroupDeclaration(name: group)))
    require client.connection.writeFrame(encodeFrame(rqRegisterSession,
      FrameFlagRequest, client.nextRequestId, payload), why) == frameWritten
    var answer: RqspFrame
    require client.connection.receiveFrame(answer, why, timeoutMs = 30_000)
    var refusal: ProtocolErrorMessage
    if answer.header.messageKind == rqError and
        decodeProtocolError(answer.payload, refusal):
      return (answer.header.messageKind, refusal.diagnostic.message)
    (answer.header.messageKind, "")

  suite "names_utf8":
    test "a_session_or_group_name_that_is_not_utf8_is_refused_at_registration":
      var fixture = startFixture("names-utf8-register")
      defer: stopOwned(fixture.daemon)
      var client = runquota_client.connectDefault()
      defer: client.close()
      for bad in BadNames:
        # The session name, through the client library.
        var nameText = ""
        try:
          discard client.registerSession(bad, "1")
        except RunQuotaClientError:
          nameText = client.lastDiagnostic.message
          check client.lastDiagnostic.code == diagInvalidArgument
        check ("a session name " & Rule) in nameText
        check bad notin nameText
        # The group name, past the client's check: the daemon's own.
        let (kind, groupText) = client.registerRaw("names-utf8", bad)
        check kind == rqError
        check ("a session group name " & Rule) in groupText
        # The client library refuses it before sending it.
        var clientText = ""
        try:
          discard client.registerSession("names-utf8", "1",
            SessionGroupDeclaration(name: bad))
        except RunQuotaClientError:
          clientText = client.lastDiagnostic.message
        check ("a session group name " & Rule) in clientText
      # CONTROLS: valid non-ASCII names register and are listed as text.
      let (kind, text) = client.registerRaw("outil-\xC3\xA9", "lane-\xC3\xA9")
      check kind == rqSessionRegistered
      check text.len == 0
      let (code, status) = cli(fixture.env, ["status", "--json"])
      check code == 0
      check strictUtf8(status)
      check "lane-\xC3\xA9" in status
      # The session's own name is listed by `sessions`, not by `status`.
      let (sessionsCode, sessions) = cli(fixture.env, ["sessions", "--json"])
      check sessionsCode == 0
      check strictUtf8(sessions)
      check "outil-\xC3\xA9" in sessions
      check "lane-\xC3\xA9" in sessions

    test "a_command_stats_id_that_is_not_utf8_or_too_long_is_repaired_not_refused":
      var fixture = startFixture("names-utf8-stats-id")
      defer: stopOwned(fixture.daemon)
      var client = runquota_client.connectDefault()
      defer: client.close()
      var session = client.registerSession("names-utf8", "1")
      var broken = resourceRequest("broken-id", milliCpu(1000'u32),
        bytes(64'u64 * MiB))
      broken.commandStatsId = "k\xFFk"
      # A two-byte character across the 64-byte cap: bytes 63 and 64.
      var long = resourceRequest("long-id", milliCpu(1000'u32),
        bytes(64'u64 * MiB))
      long.commandStatsId = repeat('x', 63) & "\xC3\xA9" & "tail"
      var first = session.requestLease(broken)
      var second = session.requestLease(long)
      check first.active and second.active
      let (code, listing) = cli(fixture.env, ["leases", "--json"])
      check code == 0
      check strictUtf8(listing)
      check ("\"k" & Replacement & "k\"") in listing
      check ("\"" & repeat('x', 63) & "\"") in listing
      first.release()
      second.release()

    test "an_estimate_an_older_daemon_stored_under_a_broken_id_is_shown_repaired":
      const OldId = "old\xFFid"
      const GoodId = "fine-\xC3\xA9"
      proc seed(root: string) =
        let store = startEstimateStore(root / "est.sqlite")
        for id in [OldId, GoodId]:
          discard store.enqueueEstimateWrite(LearnedEstimateRow(
            scope: "old\xFEscope", commandStatsId: id,
            conservativeMemoryBytes: 64'u64 shl 20,
            recentPeakMemoryBytes: 32'u64 shl 20, sampleCount: 3,
            updatedUnixMillis: 1_790_000_000_000'u64,
            maxPeakSession: "s\xFF"))
        store.stopEstimateStore()
      var fixture = startFixture("names-utf8-old-estimate", seed)
      defer: stopOwned(fixture.daemon)
      let (code, listing) = cli(fixture.env, ["estimates", "--json"])
      check code == 0
      check strictUtf8(listing)
      check ("old" & Replacement & "id") in listing
      # CONTROL: a valid stored id is shown exactly.
      check GoodId in listing
      # Repaired when printed, never on loading: the stored key is as it was.
      var stored: seq[string] = @[]
      for row in loadLearnedEstimates(fixture.root / "est.sqlite"):
        stored.add(row.commandStatsId)
      check OldId in stored
else:
  platformUnavailable("t_names_utf8", "Linux and macOS",
    "the cases drive a private Unix-socket daemon; the checks themselves " &
    "are platform-neutral")
