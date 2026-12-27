import std/[json, strutils, unittest]

import runquota_client
import runquota_codec
import runquota_core
import runquota_protocol

suite "RQSP protocol and codec":
  test "frame header round trips request metadata":
    let payload = encodeHello(HelloMessage(
      clientName: "test",
      clientVersion: "0.1.0",
      minProtocolMajor: RqspProtocolMajor,
      maxProtocolMajor: RqspProtocolMajor,
      processId: 10'u64,
      userId: 20'u64,
      desiredCapabilities: "m1"
    ))
    let encoded = encodeFrame(rqHello, FrameFlagRequest, 7'u64, payload)
    var frame: RqspFrame
    check decodeFrame(encoded, frame)
    check frame.header.messageKind == rqHello
    check frame.header.requestId == 7'u64
    var hello: HelloMessage
    check decodeHello(frame.payload, hello)
    check hello.clientName == "test"

  test "a header of an unknown kind keeps its request id and frame length":
    # What lets the daemon answer an unknown `msg_type` with
    # `UnsupportedMessage` and keep the connection: the raw decode still
    # yields the request id and payload length, so the frame can be skipped
    # and answered. `decodeFrameHeader` still refuses it, as it always did.
    var encoded = encodeFrame(rqStatusRequest, FrameFlagRequest, 41'u64,
      "abcd")
    let unknownKind = uint16(ord(high(RqspMessageKind))) + 1'u16
    encoded[8] = char(unknownKind and 0xFF'u16)
    encoded[9] = char(unknownKind shr 8)
    let headerBytes = encoded.substr(0, int(RqspHeaderLen) - 1)
    var header: FrameHeader
    var kindRaw: uint16
    var kindKnown = true
    check decodeFrameHeaderRaw(headerBytes, header, kindRaw, kindKnown)
    check not kindKnown
    check kindRaw == unknownKind
    check header.requestId == 41'u64
    check header.payloadLen == 4'u32
    check not decodeFrameHeader(headerBytes, header)
    # A known kind decodes the same through both.
    let known = encodeFrame(rqStatusRequest, FrameFlagRequest, 42'u64, "")
    check decodeFrameHeaderRaw(known, header, kindRaw, kindKnown)
    check kindKnown and header.messageKind == rqStatusRequest
    check RqspProtocolMinor >= UnsupportedMessageMinor

  test "binary envelope keeps metadata separate from JSON views":
    let envelope = BinaryEnvelope(
      tag: envelopeProtocolPayload,
      version: 1'u16,
      metadata: cborMetadataPlaceholder("opaque"),
      payload: "payload"
    )
    var decoded: BinaryEnvelope
    check decodeEnvelope(encodeEnvelope(envelope), decoded) == codecOk
    check decoded.metadata.kind == metadataCborPlaceholder
    check decoded.payload == "payload"
    check inspectionResourceJson(resourceVector(milliCpu(1000), bytes(128))) ==
      "{\"machine_id\":\"local\",\"cpu_milli\":1000,\"memory_bytes\":128,\"hard_memory_limit_bytes\":0,\"io_class\":\"normal\",\"process_count\":1,\"named_pools\":[]}"

  test "a supplied estimate of zero survives the wire as SUPPLIED":
    # PRESENCE IS A FIELD, NOT A SENTINEL, and this is the case that says
    # so: an encoding that used "memoryBytes == 0" to mean "none supplied"
    # would decode this as absent, and the daemon would then fall back to
    # its learned table for a request that explicitly declared zero. That
    # is the second-guessing the pass-through rule forbids, arriving below
    # the level the rule is written at.
    var request = LeaseRequestMessage(
      sessionId: sessionId(1),
      label: "zero-estimate",
      commandStatsId: "codec-key",
      resources: resourceVector(milliCpu(1000), bytes(1024)),
      deadline: noDeadline(),
      priority: priorityNormal,
      purpose: leasePurposeWork,
      metadata: metadataNone(),
      estimate: ClientEstimate(supplied: true, memoryBytes: 0'u64)
    )
    var decodedRequest: LeaseRequestMessage
    check decodeLeaseRequest(encodeLeaseRequest(request), decodedRequest)
    check decodedRequest.estimate.supplied
    check decodedRequest.estimate.memoryBytes == 0'u64

    # And an absent estimate stays absent, so the two are distinguishable
    # in both directions rather than merely in one.
    request.estimate = ClientEstimate(supplied: false, memoryBytes: 0'u64)
    check decodeLeaseRequest(encodeLeaseRequest(request), decodedRequest)
    check not decodedRequest.estimate.supplied

    # The batched path carries it too. It is a separate encoder and a
    # separate decoder, which is how a field ends up on one path only.
    let candidate = toCandidate(7'u64, ResourceRequest(
      label: "batched",
      commandStatsId: "codec-key",
      resources: resourceVector(milliCpu(1000), bytes(1024)),
      deadline: noDeadline(),
      priority: priorityNormal,
      purpose: leasePurposeWork,
      metadata: metadataNone(),
      estimate: ClientEstimate(supplied: true, memoryBytes: 0'u64)))
    var offer: CandidateOfferMessage
    check decodeCandidateOffer(encodeCandidateOffer(CandidateOfferMessage(
      sessionId: sessionId(1), candidates: @[candidate])), offer)
    check offer.candidates.len == 1
    check offer.candidates[0].estimate.supplied
    check offer.candidates[0].estimate.memoryBytes == 0'u64

  test "a lease request with no client estimate still decodes, as MINOR 4 promised":
    # The query-interface work added `ClientEstimate` to `LeaseRequestMessage`
    # and shipped it as protocol MINOR 4, with a comment calling the change
    # purely additive -- while the decoder read the field unconditionally and
    # rejected a frame that ended before it. A genuinely older client's
    # payload therefore FAILED to decode against a version number promising
    # it would not.
    #
    # THE FIXTURE IS THE OLD ENCODER, WRITTEN OUT. Re-encoding with the
    # current one and truncating would be a test of `encodeLeaseRequest`'s
    # field order; what has to decode is the byte sequence a pre-MINOR-4 peer
    # really produces, which is every field up to and including the metadata
    # and then nothing.
    var writer = writer()
    writer.writeU64(1'u64)
    writer.writeString("pre-m13a")
    writer.writeBytes("codec-key")
    writer.writeResourceVector(resourceVector(milliCpu(1000), bytes(4096)))
    writer.writeDeadline(noDeadline())
    writer.writeU32(uint32(ord(priorityNormal)))
    writer.writeU32(uint32(ord(leasePurposeWork)))
    writer.writeMetadata(metadataNone())
    let legacyPayload = writer.data

    # The fixture is really the OLD shape and not the new one -- otherwise
    # this test would be asserting that the current encoder decodes, which
    # nobody doubts.
    check legacyPayload.len < encodeLeaseRequest(LeaseRequestMessage(
      sessionId: sessionId(1), label: "pre-m13a", commandStatsId: "codec-key",
      resources: resourceVector(milliCpu(1000), bytes(4096)),
      deadline: noDeadline(), priority: priorityNormal,
      purpose: leasePurposeWork, metadata: metadataNone(),
      estimate: ClientEstimate(supplied: false, memoryBytes: 0'u64))).len

    var decoded: LeaseRequestMessage
    check decodeLeaseRequest(legacyPayload, decoded)
    check decoded.label == "pre-m13a"
    check decoded.commandStatsId == "codec-key"
    check decoded.resources.memory.value == 4096'u64
    # AND IT TAKES THE NOT-SUPPLIED BRANCH, which is the half that makes
    # this genuinely additive rather than merely tolerant: the daemon's
    # learned estimate remains the fallback for this request, exactly as it
    # was before the field existed.
    check not decoded.estimate.supplied
    check decoded.estimate.memoryBytes == 0'u64

    # A TRUNCATED estimate is still a refusal. Tolerating an ABSENT field is
    # not the same as tolerating a MALFORMED one, and a decoder that
    # conflated them would accept a frame it had only partly understood.
    var truncated = writer.data
    truncated.add('\1') # `supplied`, with the u64 that must follow
    var rejected: LeaseRequestMessage
    check not decodeLeaseRequest(truncated, rejected)

    # ...and trailing bytes after a complete estimate are still refused.
    check not decodeLeaseRequest(encodeLeaseRequest(LeaseRequestMessage(
      sessionId: sessionId(1), label: "pre-m13a", commandStatsId: "codec-key",
      resources: resourceVector(milliCpu(1000), bytes(4096)),
      deadline: noDeadline(), priority: priorityNormal,
      purpose: leasePurposeWork, metadata: metadataNone(),
      estimate: ClientEstimate(supplied: false, memoryBytes: 0'u64))) & "junk",
      rejected)

  test "a stats query and its answer round trip with the profile attached":
    let query = StatsQueryMessage(
      sessionId: sessionId(0),
      subject: statsSubjectDistribution,
      statsKey: "codec-stats-key",
      scope: statsScopeWireHost,
      span: profileSpanWireAll,
      limit: 5'u32
    )
    var decodedQuery: StatsQueryMessage
    check decodeStatsQuery(encodeStatsQuery(query), decodedQuery)
    check decodedQuery.subject == statsSubjectDistribution
    check decodedQuery.statsKey == "codec-stats-key"
    check decodedQuery.scope == statsScopeWireHost
    check decodedQuery.span == profileSpanWireAll

    let response = StatsResponseMessage(
      subject: statsSubjectDistribution,
      statsKey: "codec-stats-key",
      knowledge: statsKnowledgeWireUnknown,
      scopeApplied: statsScopeWireHost,
      spanApplied: profileSpanWireSingle,
      ownerUidPresent: false,
      ownerUid: 0'u64,
      captureEnabled: true,
      distributions: @[ResourceDistributionWire(
        profile: ProfileIdentityWire(hostId: "host-x",
          profileIdPresent: true, profileId: "profile-x",
          profileHash: "abcd", cpuModel: "Codec CPU", logicalCores: 12'u64),
        knowledge: statsKnowledgeWireUnknown,
        sampleCount: 0'u64, durationMillisMin: 0'u64,
        durationMillisP50: 0'u64, durationMillisP90: 0'u64,
        durationMillisMax: 0'u64, peakRssBytesMax: 0'u64)],
      executions: @[],
      rankings: @[],
      diagnostic: okDiagnostic()
    )
    var decodedResponse: StatsResponseMessage
    check decodeStatsResponse(encodeStatsResponse(response), decodedResponse)
    # AN UNKNOWN ANSWER STILL CARRIES ITS HARDWARE IDENTITY ACROSS THE
    # WIRE, and is still unknown rather than a distribution of zeros.
    check decodedResponse.knowledge == statsKnowledgeWireUnknown
    check decodedResponse.distributions.len == 1
    check decodedResponse.distributions[0].profile.profileId == "profile-x"
    check decodedResponse.distributions[0].profile.cpuModel == "Codec CPU"
    check decodedResponse.distributions[0].profile.logicalCores == 12'u64
    check decodedResponse.distributions[0].knowledge ==
      statsKnowledgeWireUnknown
    check decodedResponse.distributions[0].sampleCount == 0'u64

  test "an extension row whose columns and values disagree is REFUSED":
    # A REFUSAL NO ROUND TRIP CAN REACH, which is why it needed a payload
    # built by hand. `encodeStatsResponse` always writes the two counts
    # from the two sequences it was given, so encode-then-decode can never
    # produce a mispaired row -- and a check nothing constructs the fixture
    # for is a check that has never run. The refusal matters because
    # RunQuota does not know what these columns MEAN (extensions are opaque): it cannot
    # repair a mispairing, and zipping as far as it goes would turn a
    # product's fact into a different fact.
    proc mispaired(columns, values: seq[string]): string =
      var w = writer()
      w.writeU32(uint32(ord(statsSubjectExtensionRows)))
      w.writeBytes("pairing-key")
      w.writeU32(uint32(ord(statsKnowledgeWireKnown)))
      w.writeU32(uint32(ord(statsScopeWireOwner)))
      w.writeU32(uint32(ord(profileSpanWireSingle)))
      w.writeBool(true)
      w.writeU64(4001'u64)
      w.writeBool(true)
      w.writeU32(0'u32) # distributions
      w.writeU32(0'u32) # executions
      w.writeU32(0'u32) # rankings
      w.writeU32(1'u32) # one extension row
      w.writeString("host-pairing")
      w.writeString("exec-pairing")
      w.writeBytes("pairing-key")
      # The profile identity, inline: its writer is private to the
      # protocol module, and the point of this test is to emit bytes the
      # encoder would never emit.
      w.writeString("host-pairing")
      w.writeBool(true)
      w.writeString("profile-pairing")
      w.writeString("hash-pairing")
      w.writeString("Pairing CPU")
      w.writeU64(8'u64)
      w.writeBool(true)
      w.writeU64(4001'u64)
      w.writeU32(uint32(columns.len))
      for name in columns:
        w.writeString(name)
      w.writeU32(uint32(values.len))
      for value in values:
        w.writeString(value)
      w.writeDiagnostic(okDiagnostic())
      w.data

    var decoded: StatsResponseMessage
    # MORE COLUMNS THAN VALUES, and the other way round: a check written as
    # `values.len < columns.len` would pass one and not the other, so both
    # directions are pinned.
    check not decodeStatsResponse(
      mispaired(@["probe_label", "probe_count"], @["only-one"]), decoded)
    check not decodeStatsResponse(
      mispaired(@["probe_label"], @["first", "second"]), decoded)
    # NON-VACUITY: the same builder with the counts AGREEING decodes, so
    # the two refusals above are about the pairing rule and not about a
    # payload this test cannot build correctly at all.
    check decodeStatsResponse(
      mispaired(@["probe_label", "probe_count"], @["a", "7"]), decoded)
    check decoded.extensionRows.len == 1
    check decoded.extensionRows[0].columns == @["probe_label", "probe_count"]
    check decoded.extensionRows[0].values == @["a", "7"]

  test "compatibility rejects unsupported major versions":
    ## THE FIXTURE IS MAJOR 1, AND THAT IS THE POINT OF THE BUMP. RQSP 2
    ## changed the shape and the meaning of ``LeaseFinished`` -- the
    ## finish now carries the evidence for its own conclusion and the
    ## trailing ``hardLimitOrOom`` byte is gone -- so a version-1 peer's
    ## payload is a different length and its fields mean different things.
    ## No reading of it is compatible, and this is where that is refused:
    ## at the handshake, before a lease exists, rather than at a
    ## ``LeaseFinished`` whose refusal would strand one.
    ##
    ## IT USED TO NAME MAJOR 2 AS THE UNSUPPORTED ONE, when 2 was simply
    ## "one past the end". Leaving it there after the bump would have made
    ## the clause assert that the daemon refuses ITSELF.
    proc verdict(major: uint16): CompatibilityResult =
      compatible(HelloMessage(
        clientName: "peer",
        clientVersion: "0.0.1",
        minProtocolMajor: major,
        maxProtocolMajor: major,
        processId: 1'u64,
        userId: 1'u64,
        desiredCapabilities: ""
      ))

    let old = verdict(1'u16)
    check not old.compatible
    check old.diagnostic.code == diagUnsupportedVersion

    let ahead = verdict(RqspProtocolMajor + 1'u16)
    check not ahead.compatible

    # AND THE ACCEPTING CASE, without which the two refusals above are
    # satisfied by a handshake that refuses everyone.
    let current = verdict(RqspProtocolMajor)
    check current.compatible
    check current.selectedMajor == RqspProtocolMajor
    check current.selectedMinor == RqspProtocolMinor

  test "lease lifecycle messages keep child completion explicit":
    let running = LeaseRunningMessage(
      sessionId: sessionId(1),
      leaseId: leaseId(2),
      childProcessId: 123'u64,
      processGroupId: 456'u64,
      cleanupRegistered: false
    )
    var decodedRunning: LeaseRunningMessage
    check decodeLeaseRunning(encodeLeaseRunning(running), decodedRunning)
    check decodedRunning.leaseId.value == 2'u64
    check decodedRunning.childProcessId == 123'u64

    let finished = LeaseFinishedMessage(
      sessionId: sessionId(1),
      leaseId: leaseId(2),
      finish: crashed(11'u32),
      peakMemoryBytes: 4096'u64,
      processCount: 2'u32,
      majorPageFaults: 3'u64,
      pressureEvents: 1'u32,
      diagnostic: diagnostic(diagCancelled, "child crashed")
    )
    var decodedFinished: LeaseFinishedMessage
    check decodeLeaseFinished(encodeLeaseFinished(finished),
      decodedFinished) == lfdOk
    check decodedFinished.finish.kind == lfCrashed
    check decodedFinished.finish.crashSignal == 11'u32
    check decodedFinished.peakMemoryBytes == 4096'u64

    # EVERY KIND ROUND-TRIPS, INCLUDING BOTH SHAPES OF KILL EVIDENCE. The
    # wire carries three integers and the type carries one variant, so a
    # per-kind round trip is the only thing that shows the two agree about
    # which integer means what -- a single crashed fixture would be
    # satisfied by an encoder that wrote the signal into the exit-status
    # slot for every arm.
    for probe in [succeeded(), failed(7'u32), crashed(11'u32),
                  oomKilled(killedWithExitCode(137'u32)),
                  oomKilled(killedBySignal(9'u32)),
                  timedOut(killedWithExitCode(124'u32)),
                  timedOut(killedBySignal(15'u32)),
                  cancelled(), launchFailed()]:
      var back: LeaseFinishedMessage
      let payload = encodeLeaseFinished(LeaseFinishedMessage(
        sessionId: sessionId(1), leaseId: leaseId(2), finish: probe,
        diagnostic: okDiagnostic()))
      check decodeLeaseFinished(payload, back) == lfdOk
      check back.finish.kind == probe.kind
      check back.finish.wireExitCode == probe.wireExitCode
      check back.finish.wireSignal == probe.wireSignal

  test "status reports supervisor-lost and finished leases separately":
    let status = DaemonStatusMessage(
      activeSessions: 0'u32,
      activeLeases: 1'u32,
      queuedLeases: 0'u32,
      supervisorLostLeases: 1'u32,
      finishedLeases: 0'u32,
      totalGranted: 3'u64,
      totalFinished: 0'u64
    )
    var decoded: DaemonStatusMessage
    check decodeStatus(encodeStatus(status), decoded)
    check decoded.supervisorLostLeases == 1'u32
    check decoded.finishedLeases == 0'u32
    check inspectionStatusJson(decoded) ==
      "{\"active_sessions\":0,\"active_leases\":1,\"queued_leases\":0,\"supervisor_lost_leases\":1,\"finished_leases\":0,\"total_granted\":3,\"total_finished\":0}"

  test "candidate offer truncates an over-long commandStatsId instead of rejecting":
    # Regression: a caller that defaults ``commandStatsId`` to a long, unique
    # action id (> MaxCommandStatsIdBytes) must NOT hard-fail the decode. For a
    # batched ``OfferCandidates`` message that rejected the WHOLE batch — every
    # staged launch failed and the caller's build scheduler stalled with "no
    # progress" — and it was asymmetric with ``label`` (no length cap). The
    # over-long stats hint is now truncated; the candidate still decodes.
    let longId = "reprobuild.test_execute." &
      "t_workspace_pre_push_passes_when_clean_and_published_and_locked"
    check longId.len > MaxCommandStatsIdBytes
    var request = resourceRequest(longId, milliCpu(1000), bytes(128))
    request.commandStatsId = longId
    let offer = CandidateOfferMessage(
      sessionId: sessionId(1),
      candidates: @[toCandidate(7'u64, request)])
    var decoded: CandidateOfferMessage
    check decodeCandidateOffer(encodeCandidateOffer(offer), decoded)
    check decoded.candidates.len == 1
    # ``label`` is preserved in full (it carries no cap); only the stats hint
    # is truncated to the protocol maximum.
    check decoded.candidates[0].label == longId
    check decoded.candidates[0].commandStatsId.len == MaxCommandStatsIdBytes
    check decoded.candidates[0].commandStatsId == longId[0 ..< MaxCommandStatsIdBytes]

  test "a command stats id that is not UTF-8 is repaired, and cut at a character, never refused":
    # The id is a grouping hint: a byte that is not UTF-8 becomes U+FFFD,
    # and the cap never splits a character (`wireStatsId`).
    const Replacement = "\xEF\xBF\xBD"
    check wireStatsId("plain") == "plain"
    check wireStatsId("k\xFFk") == "k" & Replacement & "k"
    # A two-byte character on bytes 63 and 64: cut before it.
    check wireStatsId(repeat('x', 63) & "\xC3\xA9tail") == repeat('x', 63)
    # A repair that grows past the cap is cut too.
    check wireStatsId(repeat('\xFF', 30)).len ==
      (MaxCommandStatsIdBytes div 3) * 3
    var request = resourceRequest("label", milliCpu(1000), bytes(128))
    request.commandStatsId = repeat('x', 63) & "\xC3\xA9" & "\xFF"
    let offer = CandidateOfferMessage(sessionId: sessionId(1),
      candidates: @[toCandidate(7'u64, request)])
    var decoded: CandidateOfferMessage
    check decodeCandidateOffer(encodeCandidateOffer(offer), decoded)
    check decoded.candidates.len == 1
    check decoded.candidates[0].commandStatsId == repeat('x', 63)
    # ExpectGrowth repairs but does not cut: the daemon refuses a long id.
    let growth = ExpectGrowthMessage(commandStatsId: "g\xFF",
      action: egQuery)
    var decodedGrowth: ExpectGrowthMessage
    check decodeExpectGrowth(encodeExpectGrowth(growth), decodedGrowth)
    check decodedGrowth.commandStatsId == "g" & Replacement

  test "RetireDaemon and its answer round trip, and an unknown decision is refused":
    # The request a client sends to make a daemon from another build make way,
    # and the answer it acts on.
    let request = RetireDaemonMessage(
      expectedImageDigest: "sha256:" & repeat('a', 64),
      reason: "repro 0.2.17 adopting the per-user daemon")
    var decodedRequest: RetireDaemonMessage
    check decodeRetireDaemon(encodeRetireDaemon(request), decodedRequest)
    check decodedRequest == request
    # The unconditional form (`runquota daemon stop`) is the empty digest.
    check decodeRetireDaemon(encodeRetireDaemon(RetireDaemonMessage()),
      decodedRequest)
    check decodedRequest.expectedImageDigest.len == 0
    # Trailing bytes are a malformed frame, not a longer message.
    check not decodeRetireDaemon(encodeRetireDaemon(request) & "x",
      decodedRequest)

    for decision in RetirementDecision:
      let answer = DaemonRetirementMessage(decision: decision,
        daemonProcessId: 4242'u64, daemonImageDigest: "sha256:" & repeat('b',
            64),
        otherConnections: 3'u32, detail: "exits once its 3 other client " &
          "connection(s) close")
      var decodedAnswer: DaemonRetirementMessage
      check decodeDaemonRetirement(encodeDaemonRetirement(answer),
        decodedAnswer)
      check decodedAnswer == answer
    # A decision ordinal this build does not know must not be read as one it
    # does: a client that took it for `retirementRetiring` would wait for an
    # exit that is not coming.
    var unknown = encodeDaemonRetirement(DaemonRetirementMessage(
      decision: retirementRetiring))
    unknown[0] = char(ord(high(RetirementDecision)) + 1)
    var refused: DaemonRetirementMessage
    check not decodeDaemonRetirement(unknown, refused)

  test "the daemon announces RetireDaemon by its protocol minor":
    # A client asks only a daemon whose HelloOk minor says it understands
    # the message; an older one closes the connection on an unknown kind.
    check RetirementMinor > PoolDeclarationsMinor
    check RqspProtocolMinor >= RetirementMinor
    check defaultCapabilities("linux", "unix-socket", milliCpu(1000),
      bytes(1)).protocolMinor >= RetirementMinor
    var kind: RqspMessageKind
    check messageKindFromWire(37'u16, kind) and kind == rqRetireDaemon
    check messageKindFromWire(38'u16, kind) and kind == rqDaemonRetirement

suite "the release of a lost lease (LeaseWitnessMinor)":
  test "both messages come back as they went, on their own kinds":
    var kind: RqspMessageKind
    check messageKindFromWire(72'u16, kind) and kind == rqReleaseLostLease
    check messageKindFromWire(73'u16, kind) and kind == rqLostLeaseRelease
    let request = ReleaseLostLeaseMessage(leaseId: leaseId(0x0102030405'u64))
    var asked: ReleaseLostLeaseMessage
    check decodeReleaseLostLease(encodeReleaseLostLease(request), asked)
    check asked.leaseId.value == request.leaseId.value
    check not decodeReleaseLostLease(encodeReleaseLostLease(request) & "x",
      asked)
    check not decodeReleaseLostLease("1234567", asked)
    # `force` is a byte of its own, sent only when it is asked for.
    check encodeReleaseLostLease(request).len == 8
    let forced = encodeReleaseLostLease(ReleaseLostLeaseMessage(
      leaseId: request.leaseId, force: true))
    check decodeReleaseLostLease(forced, asked)
    check asked.force
    check decodeReleaseLostLease(encodeReleaseLostLease(request), asked)
    check not asked.force
    for wrong in ["\0", "\2", "\1\1"]:
      checkpoint escape(wrong)
      check not decodeReleaseLostLease(encodeReleaseLostLease(request) & wrong,
        asked)
    for outcome in LostLeaseReleaseOutcome:
      let answer = LostLeaseReleaseMessage(outcome: outcome, detail: "why")
      var read: LostLeaseReleaseMessage
      check decodeLostLeaseRelease(encodeLostLeaseRelease(answer), read)
      check read == answer

  test "a quoted line cannot turn or hide its text":
    check lineQuoted("plain é ⇒ \"x\"") == jsonEscape("plain é ⇒ \"x\"")
    for (text, code) in {"\x7F": "007F", "\u0085": "0085", "\u061C": "061C",
        "\u200E": "200E", "\u2028": "2028", "\u202E": "202E",
        "\u2066": "2066", "\u2069": "2069"}:
      checkpoint code
      check lineQuoted("a" & text & "b") == "\"a\\u" & code & "b\""
      check parseJson(lineQuoted("a" & text & "b")).getStr() ==
        "a" & text & "b"
    # Their neighbours stay, and so does text cut in the middle.
    for text in ["\u00A0", "\u200D", "\u202F", "\u2065", "\u206A", "\xE2",
        "\xE2\x80", "\xC2"]:
      check lineQuoted(text) == "\"" & text & "\""

  test "an outcome this build does not know is no release":
    var wire = encodeLostLeaseRelease(LostLeaseReleaseMessage(detail: "x"))
    wire[0] = char(ord(high(LostLeaseReleaseOutcome)) + 1)
    var read: LostLeaseReleaseMessage
    check not decodeLostLeaseRelease(wire, read)
    check not decodeLostLeaseRelease("", read)
    check not decodeLostLeaseRelease(encodeLostLeaseRelease(
      LostLeaseReleaseMessage(detail: "x")) & "y", read)

suite "the I/O choice in the width flags (IoMinor)":
  # Bits 2-3 of the width block's flags: who chose the I/O class. A
  # declared class rides in `resources.ioClass` (charged); a learned one
  # only in the flags (never charged). Mutations: writing a learned class
  # into `resources.ioClass` makes the ledger charge it; dropping the bits
  # in the decoder makes every choice `icNone`.
  proc requestWith(width: WidthRange; io = ioNormal): LeaseRequestMessage =
    var resources = resourceVector(milliCpu(1000), bytes(128))
    resources.ioClass = io
    LeaseRequestMessage(sessionId: sessionId(1), label: "x",
      commandStatsId: "k", resources: resources, deadline: noDeadline(),
      priority: priorityNormal, purpose: leasePurposeWork,
      metadata: metadataNone(), width: width)

  test "every choice round-trips":
    for (choice, learned, io) in [(icNone, ioNormal, ioNormal),
        (icDeclared, ioNormal, ioExclusive), (icLearned, ioNormal, ioNormal),
        (icLearned, ioHeavy, ioNormal)]:
      let width = WidthRange(present: true, minMilli: 1000,
        preferredMilli: 1000, ioChoice: choice, learnedIoClass: learned)
      var decoded: LeaseRequestMessage
      check decodeLeaseRequest(encodeLeaseRequest(requestWith(width, io)),
        decoded)
      check decoded.width.ioChoice == choice
      check decoded.resources.ioClass == io
      if choice == icLearned:
        check decoded.width.learnedIoClass == learned

  test "no choice writes the flags a minor-14 client wrote":
    let plain = WidthRange(present: true, minMilli: 1000, preferredMilli: 1000,
      acceptsReclaimed: true)
    var chosen = plain
    chosen.ioChoice = icDeclared
    let a = encodeLeaseRequest(requestWith(plain))
    let b = encodeLeaseRequest(requestWith(chosen))
    check a.len == b.len
    var differing = 0
    for i in 0 ..< a.len:
      if a[i] != b[i]: inc differing
    # Only the flags word's low byte changes.
    check differing == 1

  test "a range set after the class keeps the class's choice":
    # `withWidthRange` builds a new width block; the I/O choice rides in
    # its flags and must survive it. Mutation: building the block without
    # it lets the daemon apply a learned class over a declared one.
    let declared = resourceRequest("x", milliCpu(1000), bytes(128)).
      withIoClass(ioNormal).withWidthRange(milliCpu(1000), milliCpu(4000))
    check declared.width.ioChoice == icDeclared
    let learned = resourceRequest("x", milliCpu(1000), bytes(128)).
      withLearnedIoClass(ioHeavy).withWidthRange(milliCpu(1000),
        milliCpu(2000))
    check learned.width.ioChoice == icLearned
    check learned.width.learnedIoClass == ioHeavy
