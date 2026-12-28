import std/[options, os, sets, tables, strutils, monotimes, times]
when defined(posix):
  from std/posix import EACCES, EPERM, ECONNREFUSED, ENOENT, ENOTDIR,
    ENAMETOOLONG, ETIMEDOUT, ECONNRESET, EPIPE, EAGAIN, Stat, lstat, errno,
    S_ISSOCK

import runquota_client/types as clientTypes
import runquota_client/standalone as clientStandalone
import runquota_client/queued_reason
import runquota_codec
import runquota_core
import runquota_core/measurement
import runquota_core/byte_sizes
import runquota_core/unit_group
import runquota_ipc
import runquota_protocol
import runquota_ladder

export clientTypes
export clientStandalone
export queued_reason

const libraryName* = "runquota_client"

proc handshakeTimeoutMs(): int =
  ## Bound for the quick control handshakes (Hello / RegisterSession /
  ## CloseSession). A runquota daemon that accepts the connection but never
  ## answers — wedged, stale, or protocol-incompatible — must not block the
  ## caller forever; transport I/O fails so the caller can fall back (the engine's
  ## documented ``fallbackToRunQuotaBypass`` path) instead of hanging. The
  ## default is deliberately generous so a merely busy daemon under heavy
  ## parallel load is never mistaken for an unresponsive one; operators can
  ## tune it via ``RUNQUOTA_HANDSHAKE_TIMEOUT_MS`` (``0`` restores the old
  ## unbounded blocking behaviour). The long-running grant stream is never
  ## bounded by this — only the control handshakes are.
  let override = getEnv("RUNQUOTA_HANDSHAKE_TIMEOUT_MS")
  if override.len > 0:
    try:
      return max(0, parseInt(override))
    except ValueError:
      discard
  30_000

type
  RunQuotaClientError* = object of CatchableError
  RunQuotaRefusedError* = object of RunQuotaClientError
    ## THE DAEMON ANSWERED, AND ITS ANSWER WAS NO. Raised when a request --
    ## the opening `Hello` included -- is answered with an RQSP `Error`
    ## frame, so a caller can tell a daemon that is serving and refuses this
    ## client (a denied `Hello`, an incompatible protocol, a rejected
    ## request) from one it could not reach or that never answered (no
    ## listener, a closed connection, a response deadline): those raise the
    ## plain `RunQuotaClientError`, or the endpoint's own `OSError`.
    ##
    ## The difference decides what a launcher may do next. A daemon that
    ## does not answer may be shutting down, and waiting or restarting it is
    ## reasonable; one that refuses is alive and serving its other clients,
    ## and neither waiting nor stopping it changes its answer. `diagnostic`
    ## is the daemon's own, as decoded from the frame; `msg` is its message.
    diagnostic*: Diagnostic

template raiseRefused(refusal: Diagnostic) =
  ## Raises the daemon's refusal as a `RunQuotaRefusedError`. A template, not
  ## a proc returning the exception: this library is a static helper
  ## (`libs/static_helpers.txt`), and the static-helper gate refuses any `ref`
  ## type token in its source, a return type included.
  let refused = refusal
  var error = newException(RunQuotaRefusedError, refused.message)
  error.diagnostic = refused
  raise error

proc libraryInfo*(): clientTypes.LibraryInfo =
  clientTypes.LibraryInfo(name: libraryName)

proc resourceRequest*(label: string; cpu: MilliCpu;
    memory: Bytes): ResourceRequest =
  ResourceRequest(
    label: label,
    commandStatsId: "",
    resources: resourceVector(cpu, memory),
    deadline: noDeadline(),
    priority: priorityNormal,
    purpose: leasePurposeWork,
    metadata: metadataNone(),
    estimate: ClientEstimate(supplied: false, memoryBytes: 0'u64)
  )

proc withEstimate*(request: ResourceRequest;
                   memoryBytes: uint64): ResourceRequest =
  ## Attaches the client's OWN estimate to a request.
  ##
  ## The daemon takes it at face value: it MUST NOT clamp it, second-guess
  ## it, or validate it against its own learned table, and it is what lets
  ## the estimate arrive WITH the request, so admission costs no round trip
  ## at the moment of asking. The estimate is charged to the ONE host-wide
  ## ledger as declared: an under-declared one frees capacity another user's
  ## request may be granted, so pass a figure you believe.
  result = request
  result.estimate = ClientEstimate(supplied: true, memoryBytes: memoryBytes)

proc withExpectedMemory*(request: ResourceRequest;
                         memoryBytes: uint64): ResourceRequest =
  ## Attaches the peak memory the client EXPECTS the work to reach, for a
  ## command the daemon has not yet measured (`ExpectedMemoryBit`).
  ##
  ## A hint, not an estimate: when no estimate is attached (``withEstimate``)
  ## the daemon admits the request at the larger of its reservation and this
  ## figure, WHETHER OR NOT the command stats id has a learned memory
  ## figure: the learned figure is then not consulted for admission, so a
  ## stale figure here can sit below what the daemon learned (operator
  ## decision 2026-12-10; before it the hint was ignored once a figure was
  ## learned). It is not a memory cap and does not change
  ## ``resources.memory``. Dropped for a daemon below ``ExpectedMemoryMinor``
  ## (``supportsExpectedMemory``).
  result = request
  result.expectedMemory = ExpectedMemory(present: true, bytes: memoryBytes)

proc withStateDependentPeak*(request: ResourceRequest): ResourceRequest =
  ## Says the command's peak memory depends on STATE THE COMMAND DOES NOT
  ## NAME (`StateDependentPeakBit`): an incremental tool whose persistent
  ## output decides how much work a run does. cargo with a kept target
  ## directory is the case that needed it: a run that finds every crate fresh
  ## peaks at about 25 MiB, the next one that compiles at well over 1 GiB,
  ## and nothing in the command line tells the two apart.
  ##
  ## The daemon then grants the lease the memory cap of a command with no
  ## recorded maximum -- the memory free at the grant, or a declared growth
  ## (`runquota expect-growth`) when that is larger -- whatever the command's
  ## history holds, so a run that did no work cannot cap the next one that
  ## does. The finish is learned as always (its peak still raises the
  ## command's recorded maximum, which admission and the reports read). It
  ## changes neither admission nor the reservation. Dropped for a daemon
  ## below ``StateDependentPeakMinor`` (``supportsStateDependentPeak``),
  ## which grants the cap it always did.
  result = request
  result.stateDependentPeak = true

proc withTimeLimit*(request: ResourceRequest; millis: uint64): ResourceRequest =
  ## Says that the caller ENDS THE COMMAND when it has run for `millis`
  ## milliseconds (`TimeLimitBit`), counted from its start. Only a caller that
  ## does so may say it: with `admission.small-jobs-pass` on, a daemon lets a
  ## small job with a limit of 10 minutes or less start while a large request
  ## waits, without having seen the command before. The daemon ends nothing
  ## itself. Dropped for a daemon below ``TimeLimitMinor``.
  result = request
  result.timeLimitMillis = millis

proc withDefaultMemory*(request: ResourceRequest): ResourceRequest =
  ## Says the request's memory is the client's BUILT-IN DEFAULT, a figure
  ## its caller did not choose (`MemoryIsDefaultBit`). Admission reserves it
  ## as before. A build started inside the lease then does not hold its
  ## actions to that figure, which would run them one at a time for no
  ## reason. A caller that states a figure must not say this. Dropped for a
  ## daemon below ``SizedSubLeaseMinor`` (``supportsSizedSubLeases``).
  result = request
  result.memoryIsDefault = true

proc withRequesterRecord*(request: ResourceRequest): ResourceRequest =
  ## Ask that, from the grant on, the daemon's lease file name THIS PROCESS
  ## as the lease's running child (`RequesterRecordBit`), so that a daemon
  ## lost before this client reports the real child leaves the next daemon
  ## charging the lease for as long as this process lives. The lease is
  ## otherwise an ordinary granted lease: released with the connection, and
  ## moved to the real child by `markRunning`. For a client whose work can
  ## start before it reports a child, and which outlives that work
  ## (`runquota nix-build-hook`'s holder); a client that reports its child
  ## before starting work needs nothing of the sort.
  result = request
  result.recordRequester = true

proc withWidthRange*(request: ResourceRequest; minimum, preferred: MilliCpu;
                     resizable = false): ResourceRequest =
  ## Asks for a CPU RANGE: the daemon grants the widest value in
  ## ``minimum .. preferred`` that is free, at least ``minimum``, and the
  ## request waits while not even that fits. The grant's ``resources.cpu`` is
  ## the width chosen.
  ##
  ## ``resizable`` is for a client that follows a moving width -- a jobserver
  ## that issues and withholds tokens -- and then reports with
  ## ``reportResized``. A client that passes the width to its child once, as
  ## a flag, must not set it.
  ##
  ## ``resources.cpu`` is set to ``preferred``: it is what a daemon that
  ## predates ranges is asked for (``sendCandidateOffer`` caps it to that
  ## daemon's CPU budget, so it does not ask for the impossible).
  result = request
  result.resources.cpu = preferred
  # The I/O choice travels in the same block's flags: a range set after
  # `withIoClass` or `withLearnedIoClass` keeps it.
  result.width = WidthRange(present: true, minMilli: minimum.value,
    preferredMilli: preferred.value, resizable: resizable,
    memoryPerSlot: request.width.memoryPerSlot,
    ioChoice: request.width.ioChoice,
    learnedIoClass: request.width.learnedIoClass)

proc acceptingReclaimed*(request: ResourceRequest): ResourceRequest =
  ## Says this client may be given a RECLAIMED grant: one admitted at the
  ## request's minimum width into CPU the daemon predicts the running
  ## leases' tails leave free (``ReclaimedGrantsMinor``). Only a launcher
  ## that runs such a tree at a lower scheduling weight may ask for this --
  ## ``runquota_exec.runWithLease`` does, from ``RunQuotaLease.reclaimed``.
  ##
  ## The flag travels in the width block, so a request for one CPU value
  ## gets a block with both ends equal. A daemon that predates the flag
  ## ignores it (it ignores unknown width flags) and simply never reclaims.
  result = request
  if not result.width.present:
    result.width = WidthRange(present: true,
      minMilli: request.resources.cpu.value,
      preferredMilli: request.resources.cpu.value)
  result.width.acceptsReclaimed = true

proc withPreferredDefault*(request: ResourceRequest): ResourceRequest =
  ## Says the request's preferred width is this client's DEFAULT, not one
  ## its caller chose (`LearnedWidthMinor`): the daemon may put the
  ## command's learned width in its place, never below the minimum. Set it
  ## after ``withWidthRange``, which starts a new range without it. A request
  ## with no range gets one with both ends equal. A daemon that predates the
  ## bit ignores it and grants within the range as sent.
  result = request
  if not result.width.present:
    result.width = WidthRange(present: true,
      minMilli: request.resources.cpu.value,
      preferredMilli: request.resources.cpu.value)
  result.width.preferredDefault = true

proc ensureWidthBlock(request: var ResourceRequest) =
  ## A request for one CPU value gets a block with both ends equal, so a
  ## flag can travel (as ``acceptingReclaimed`` does).
  if not request.width.present:
    request.width = WidthRange(present: true,
      minMilli: request.resources.cpu.value,
      preferredMilli: request.resources.cpu.value)

proc withMemoryPerSlot*(request: ResourceRequest;
                        perSlot: Bytes): ResourceRequest =
  ## States the request's memory PER WHOLE SLOT of its width
  ## (``MemoryPerSlotMinor``) instead of for the whole lease: the daemon
  ## judges a range at its minimum width's memory and reserves, at the
  ## grant, the memory of the widest width in the range that memory leaves
  ## room for, which then caps the range. Without it a range is judged
  ## against one total, so a total sized for the preferred width can refuse
  ## a range whose minimum would fit.
  ##
  ## To a daemon below ``MemoryPerSlotMinor`` the request is sent as the
  ## reservation of its preferred width (``widthForPeer``), which never
  ## reserves less than was meant.
  result = request
  result.resources.memory = perSlot
  result.ensureWidthBlock()
  result.width.memoryPerSlot = true

proc withIoClass*(request: ResourceRequest; io: IoClass): ResourceRequest =
  ## DECLARES the request's I/O class (`--io-class`): `io-heavy` and
  ## `exclusive-io` are charged IO slots as they always were, and the
  ## daemon applies no learned class over it, a declared `normal` included.
  ## A daemon below `IoMinor` reads only the class, as before.
  result = request
  result.resources.ioClass = io
  result.ensureWidthBlock()
  result.width.ioChoice = icDeclared

proc withLearnedIoClass*(request: ResourceRequest;
                         learned: IoClass): ResourceRequest =
  ## Sends the class this client LEARNED for the command (from RunQuota's
  ## figures): judged by the I/O pressure gate only, never charged an IO
  ## slot. ``learned`` is `normal` or `io-heavy`; exclusivity is only ever
  ## declared, so `exclusive-io` is sent as `io-heavy`.
  result = request
  result.ensureWidthBlock()
  result.width.ioChoice = icLearned
  result.width.learnedIoClass = (if learned == ioNormal: ioNormal else: ioHeavy)

proc benchmarkRequest*(request: ResourceRequest): ResourceRequest =
  result = request
  result.purpose = leasePurposeBenchmark

proc forMachine*(request: ResourceRequest; machineId: string): ResourceRequest =
  result = request
  result.resources = result.resources.forMachine(machineId)

proc writeRequestFrame(client: var RunQuotaClient; kind: RqspMessageKind;
    payload: string; requestId: var uint64;
    timeoutMs = 0): FrameWriteOutcome =
  ## Sends one request and says how the write ended. The request counts as
  ## in flight -- and its id is returned in ``requestId`` -- only once the
  ## whole frame was written, so a write that failed takes no slot of
  ## ``flow.maxInflightRequests``. On any failure ``lastDiagnostic`` says
  ## why; a refusal for the in-flight limit raises, since nothing was tried.
  if uint32(client.inflightRequestIds.len) >= client.flow.maxInflightRequests:
    client.lastDiagnostic = diagnostic(diagProtocol, "in-flight request limit exceeded")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  # A request id is never reused, even for a frame that was never sent: ids
  # only have to be unique on the connection.
  inc client.nextRequestId
  requestId = client.nextRequestId
  var frameDiagnostic: Diagnostic
  result = client.connection.writeFrame(
    encodeFrame(kind, FrameFlagRequest, requestId, payload),
    frameDiagnostic, timeoutMs)
  if result == frameWritten:
    client.inflightRequestIds.add(requestId)
  else:
    client.lastDiagnostic = frameDiagnostic

proc requestFrame(client: var RunQuotaClient; kind: RqspMessageKind;
    payload: string; timeoutMs = 0): uint64 =
  if client.writeRequestFrame(kind, payload, result, timeoutMs) != frameWritten:
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc forgetInflight(client: var RunQuotaClient; requestId: uint64) =
  for i, id in client.inflightRequestIds:
    if id == requestId:
      client.inflightRequestIds.delete(i)
      return

proc abandonRequest(client: var RunQuotaClient; requestId: uint64) =
  ## Stops waiting for ``requestId``'s answer: a bounded read gave up on it.
  ##
  ## The request no longer counts as in flight. It used to, for good: a
  ## bounded liveness probe (``daemonStatus(timeoutMs)``) against a daemon
  ## too slow to answer in time kept its slot, so a silence of
  ## ``maxInflightRequests`` probes used the limit up and every request
  ## after it -- the ``GrantNext`` a waiting build sends once the daemon
  ## recovers included -- was refused with "in-flight request limit
  ## exceeded". The answer may still arrive; it is then dropped, not kept
  ## (``keepUnmatchedFrame``).
  client.forgetInflight(requestId)
  client.abandonedRequestIds.incl(requestId)

proc keepUnmatchedFrame(client: var RunQuotaClient; frame: RqspFrame) =
  ## Keeps a frame that answers another request than the one being read for
  ## its own reader, unless that request was abandoned: nobody will read
  ## that answer, so it is dropped rather than buffered forever.
  let requestId = frame.header.requestId
  if client.abandonedRequestIds.missingOrExcl(requestId):
    client.responseBuffer[requestId] = frame

proc readResponse(client: var RunQuotaClient; requestId: uint64;
                  timeoutMs = 0): RqspFrame =
  ## Read the response frame for ``requestId``. ``timeoutMs > 0`` bounds the
  ## read so an unresponsive daemon raises ``RunQuotaClientError`` instead of
  ## blocking forever; callers on the long-running grant stream pass ``0``.
  if client.responseBuffer.hasKey(requestId):
    result = client.responseBuffer[requestId]
    client.responseBuffer.del(requestId)
    client.forgetInflight(requestId)
  else:
    let startedNs = getMonoTime().ticks
    if timeoutMs > 0 and (startedNs < 0 or
        int64(timeoutMs) > (high(int64) - startedNs) div 1_000_000):
      client.lastDiagnostic = diagnostic(diagInvalidArgument,
        "response timeout cannot be represented by the monotonic clock")
      raise newException(RunQuotaClientError, client.lastDiagnostic.message)
    let responseDeadline =
      if timeoutMs > 0: startedNs + int64(timeoutMs) * 1_000_000
      else: 0'i64

    proc failUnanswered(client: var RunQuotaClient) =
      client.abandonRequest(requestId)
      client.lastDiagnostic = diagnostic(diagProtocol,
        "daemon did not answer within " & $timeoutMs & " ms")
      raise newException(RunQuotaClientError, client.lastDiagnostic.message)

    while true:
      var remainingMs = timeoutMs
      if responseDeadline != 0:
        let remainingNs = responseDeadline - getMonoTime().ticks
        if remainingNs <= 0:
          client.failUnanswered()
        remainingMs = int((remainingNs + 999_999) div 1_000_000)
      var frame: RqspFrame
      if not client.connection.receiveFrame(frame, remainingMs):
        # `receiveFrame` says no for an answer that did not come in time, for
        # a closed connection, and for a frame it cannot read. It does not
        # give up on a silent peer before the limit, so the clock tells the
        # first from the others: a busy daemon must not be reported as one
        # that is gone. The exception is a signal that interrupts the wait,
        # which is still reported as closed.
        if responseDeadline != 0 and getMonoTime().ticks >= responseDeadline:
          client.failUnanswered()
        client.abandonRequest(requestId)
        client.lastDiagnostic = diagnostic(diagProtocol, "daemon closed the RQSP connection")
        raise newException(RunQuotaClientError, client.lastDiagnostic.message)
      if frame.header.requestId == requestId:
        result = frame
        client.forgetInflight(requestId)
        break
      client.keepUnmatchedFrame(frame)
  if (result.header.flags and FrameFlagError) != 0 or
      result.header.messageKind == rqError:
    var errorMessage: ProtocolErrorMessage
    if decodeProtocolError(result.payload, errorMessage):
      client.lastDiagnostic = errorMessage.diagnostic
      raiseRefused(errorMessage.diagnostic)
    client.lastDiagnostic = diagnostic(diagProtocol, "invalid RQSP error payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc close*(client: var RunQuotaClient) =
  if client.state == csConnected:
    client.connection.close()
  client.state = csClosed

when defined(runquotaTestKnobs):
  import runquota_core/standard_streams

  const DaemonMinorTestVar = "RUNQUOTA_TEST_DAEMON_MINOR"
    ## Test-only, and compiled only into a test build (`-d:runquotaTestKnobs`,
    ## which `scripts/run_tests.sh` asks `scripts/build_apps.sh` for): a
    ## protocol minor the client records for its daemon instead of the one
    ## `HelloOk` announced, when it is lower. A client decides what to send
    ## from that record alone (`supportsSubLeases` and the like), so this
    ## is how a test makes a client meet an older daemon without building
    ## one. Said on stderr when applied; a shipped binary ignores it.

  proc applyDaemonMinorTestKnob(client: var RunQuotaClient) =
    let text = getEnv(DaemonMinorTestVar).strip()
    if text.len == 0:
      return
    try:
      let minor = parseInt(text)
      if minor < 0 or minor > int(high(uint16)):
        raise newException(ValueError, "out of range")
      let announced = client.capabilities.protocolMinor
      if uint16(minor) < announced:
        client.capabilities.protocolMinor = uint16(minor)
      sayNotice("runquota: test knob " & DaemonMinorTestVar & "=" &
        $minor & " applied (the daemon announced minor " & $announced & ")")
    except ValueError:
      sayNotice("runquota: test knob " & DaemonMinorTestVar & "=" &
        text & " ignored: not a protocol minor")

proc helloOver(connection: LocalConnection; clientName, clientVersion: string;
               helloTimeoutMs: int): RunQuotaClient =
  ## The Hello on a connection already made, bounded by `helloTimeoutMs`
  ## (`0`: unbounded). `connect` and `probeEndpoint` share it, so a probe
  ## says exactly what every client says.
  result = RunQuotaClient(
    connection: connection,
    nextRequestId: 0'u64,
    state: csConnected,
    daemonId: 0'u64,
    daemonVersion: "",
    capabilities: defaultCapabilities("unknown", "unknown", milliCpu(0), bytes(0)),
    flow: defaultFlowControlLimits(),
    lastDiagnostic: okDiagnostic(),
    responseBuffer: initTable[uint64, RqspFrame](),
    inflightRequestIds: @[]
  )
  let pid =
    when declared(getCurrentProcessId):
      uint64(getCurrentProcessId())
    else:
      0'u64
  # THIS PROCESS'S OWNER ID, derived exactly as the daemon derives it from
  # the connection: the uid on POSIX, the hash of the token user SID on
  # Windows (`runquota_core/owner_id`). The daemon records the owner from
  # peer credentials and never from this field; what the field buys is the
  # refusal of a client that declares somebody else. It was `0` on every
  # non-POSIX platform, which made that check `0 == 0` on Windows and the
  # declared owner root. A process whose own token cannot be read declares
  # 0, and a daemon that CAN read it refuses the mismatch.
  let ownerId = currentProcessOwnerId()
  let uid = if ownerId.isSome: uint64(ownerId.get) else: 0'u64
  let hello = HelloMessage(
    clientName: clientName,
    clientVersion: clientVersion,
    minProtocolMajor: RqspProtocolMajor,
    maxProtocolMajor: RqspProtocolMajor,
    processId: pid,
    userId: uid,
    # The namespaces this process runs in, so a daemon in other namespaces
      # (this client in a container, the daemon on the host) knows that the
      # uid and pids above are this process's own view and not the daemon's
      # (`runquota_protocol/client_namespaces`).
      #
      # And the minor this client DECODES (`ClientMinorToken`), so a daemon
      # knows it may add the optional blocks an older client would refuse
      # (the grant's memory cap, `MemoryCapMinor`).
    desiredCapabilities: withNamespaceTokens(
      "m1-lease " & clientMinorAnnouncement(), currentNamespaces())
  )
  # THE CONNECTION IS OPEN FROM HERE ON, AND A FAILED HELLO CLOSES IT. Every
  # step below can raise: the send, the bounded read (a handshake timeout, a
  # daemon that closes), a refusal, an answer that is not `HelloOk`, a
  # `HelloOk` that does not decode. The caller never receives the half-built
  # client on those paths, so nobody else could close it: the descriptor
  # would stay open until the process exits, and the daemon would hold the
  # accepted connection until it noticed the peer was gone. A connection's
  # life is Hello, then requests, then close, so a session that is
  # never established is closed at once. `finally` rather than `except`, so
  # the close also covers anything that is not a `CatchableError`, and the
  # original exception propagates unchanged.
  var established = false
  try:
    let requestId = result.requestFrame(rqHello, encodeHello(hello), helloTimeoutMs)
    let frame = result.readResponse(requestId, helloTimeoutMs)
    if frame.header.messageKind != rqHelloOk:
      result.lastDiagnostic = diagnostic(diagProtocol, "daemon did not answer Hello with HelloOk")
      raise newException(RunQuotaClientError, result.lastDiagnostic.message)
    var helloOk: HelloOkMessage
    if not decodeHelloOk(frame.payload, helloOk):
      result.lastDiagnostic = diagnostic(diagProtocol, "invalid HelloOk payload")
      raise newException(RunQuotaClientError, result.lastDiagnostic.message)
    result.daemonId = helloOk.daemonId
    result.daemonVersion = helloOk.daemonVersion
    result.capabilities = helloOk.capabilities
    result.flow = helloOk.flow
    result.socketClass = helloOk.connectionClass
    result.daemonRunId = helloOk.daemonRunId
    when defined(runquotaTestKnobs):
      result.applyDaemonMinorTestKnob()
    established = true
  finally:
    if not established:
      result.close()

proc connect*(endpoint: Endpoint; clientName = "runquota-nim";
              clientVersion = "0.1.0"): RunQuotaClient =
  helloOver(connectEndpoint(endpoint), clientName, clientVersion,
    handshakeTimeoutMs())

# ---------------------------------------------------------------------------
# Which socket: the shared one, or the socket of the class `RUNQUOTA_CLASS`
# names.
#
# Each `[reservation.<class>]` of the host file has its own daemon socket
# beside the shared endpoint (`runquota_ipc.classEndpoint`), and the socket's
# permissions decide who may claim the class. So the client picks the socket
# by the class: when the class's socket exists it connects THERE, and a
# refusal is an error naming the socket and the class -- never a quiet
# fallback to the shared socket, where the work would run outside its
# reservation. When it does not exist the client connects to the shared
# endpoint: a daemon with class sockets then refuses the class there and says
# the host declares no such class, and a daemon that predates class sockets
# (`ClassSocketsMinor`) is sent the class block as at minor 12, since it has
# no other trust model to offer.
# ---------------------------------------------------------------------------

const classEnvVarName = "RUNQUOTA_CLASS"

type
  ClassRefusalCause* = enum
    ## WHY the class could not be reached, so a launcher can act on the
    ## kind of failure without reading the message or asking the
    ## filesystem again. The message says the same in words.
    ##
    ## The cause is read from the failure itself -- the `connect(2)`'s own
    ## errno, the exception the Hello raised -- never from a second look at
    ## the path afterwards: a separate `access(2)` answers for the process's
    ## REAL ids, not the effective ones `connect(2)` is judged by, and
    ## answers "refused" for a socket that this client's own trust check
    ## refused before any connect was made.
    crcInvalidClass
      ## The class outside the class-name rule. Kept first, so a zeroed
      ## error is never read as a kernel denial or as a refusal a retry
      ## could change.
    crcUnsupportedEndpoint
      ## The endpoint is of a kind that has no class sockets at all
      ## (`endpointUnsupported`: what `defaultEndpoint` answers on a
      ## platform with neither Unix sockets nor named pipes). No connect
      ## was made (`failedEndpoint` empty, `osError` 0), and neither a
      ## daemon, a retry nor another class name changes it. It was
      ## `crcInvalidClass`, whose hint told the user to name a valid class.
    crcPathTooLong
      ## A path the client had to connect to does not fit the platform's
      ## socket address (`sun_path`, or `windowsPipeNameLimit` UTF-16 code
      ## units for a pipe name, both checked before any connect or open;
      ## `tryConnectDefault` reads an `EndpointPathTooLongError` raised
      ## outside `connectForClass` the same way, `asClassRefusal`): the class
      ## socket's own path (`failedEndpoint` empty: nothing was tried), or
      ## the shared endpoint's when the class has no socket
      ## (`failedEndpoint` names it). No connect was made, so `osError` is
      ## 0. No daemon can ever answer there: neither another process nor a
      ## retry changes it, only a shorter endpoint directory does. A pipe
      ## name holding a NUL character (`runquota_ipc.pipeNameHoldsNul`) is
      ## refused for this cause too: it cannot be represented either, since
      ## Windows would read it only up to the NUL.
    crcUntrusted
      ## This client's own trust check refused the path before connecting:
      ## not a socket (a link, a file), a directory or socket whose owner,
      ## group or mode the endpoint policy does not accept.
    crcKernelDenied
      ## The kernel refused the `connect(2)` with `EACCES` or `EPERM`
      ## (`osError`): the socket's owner, group and mode, or a directory on
      ## its path, deny this process's credentials. The one cause that
      ## depends on which process connects.
    crcDaemonRefused
      ## A daemon answered the Hello with an RQSP `Error` frame: it is
      ## serving and its answer is no.
    crcWrongClass
      ## A daemon answered, for another class (or none): the path is not
      ## that class's socket.
    crcNoAnswer
      ## Nobody answered: no socket (and, without one, no daemon at the
      ## shared endpoint either), nothing listening, a connection closed or
      ## timed out before `HelloOk`, a backlog that stayed full, or an
      ## answer that was not a `HelloOk`. A daemon that is exiting or not
      ## yet started looks like this, so it is the one cause a launcher may
      ## answer by starting or waiting for a daemon and trying once more.

  ClassSocketRefusedError* = object of RunQuotaClientError
    ## The class this process names cannot be reached: its socket refused
    ## this process or failed its trust check, or there is no socket for
    ## the class and no daemon at the shared endpoint either
    ## (`connectForClass` lists every case). Carries the socket and the
    ## class in its message and fields (`socketPath` is empty only when
    ## the path could not be derived, as for an invalid class name); a
    ## launcher must not run the work unleased or on the shared socket
    ## instead.
    socketPath*: string
    className*: string
    cause*: ClassRefusalCause
      ## Why (`ClassRefusalCause`).
    failedEndpoint*: string
      ## The path whose connect or Hello failed: the class socket, or the
      ## shared endpoint when the class has no socket and the client went
      ## there. Empty when no connect was attempted (an invalid class).
      ## A launcher that judges the failure by its path (whose group would
      ## admit this process) looks HERE, not at `socketPath`, which may
      ## name a socket that does not exist.
    osError*: int32
      ## The OS error code of the failed connect (`errno` on POSIX, the
      ## Windows error), 0 when the failure was not an OS error.

proc classSocketRefusal(path, className, why: string;
                        wentToShared: bool): string =
  ## The refusal's message. `wentToShared`: the class had no socket, so the
  ## client went on to the shared endpoint and that is what failed; the
  ## message must not then say the client does not fall back to it.
  "cannot claim class " & className &
    (if path.len > 0: " at its socket " & path else: "") & ": " & why &
    ". Who may claim a class is decided by the host file's [reservation." &
    className & "] (socket-owner, socket-group and socket-mode; " &
    "allowed-users and allowed-groups on Windows)" &
    (if wentToShared: ""
      else: "; the client does not fall back to the shared socket") &
    ". Unset " & classEnvVarName & " to run without the class"

template raiseClassRefused(path, className, why: string;
                           refusalCause: ClassRefusalCause; failedAt = "";
                           errorCode = 0'i32) =
  var error = newException(ClassSocketRefusedError,
    classSocketRefusal(path, className, why,
      wentToShared = failedAt.len > 0 and failedAt != path))
  error.socketPath = path
  error.className = className
  error.cause = refusalCause
  error.failedEndpoint = failedAt
  error.osError = errorCode
  raise error

type ConnectAttempt = object
  ## One `connect` (the connect and its Hello) to one endpoint: the client,
  ## or why there is none, read from what the attempt raised. (An object
  ## rather than the exception itself: this library is a static helper, and
  ## the static-helper gate refuses `ref` type tokens in its source.)
  connected: bool
  client: RunQuotaClient
  cause: ClassRefusalCause
  osError: int32
    ## The OS error code when the attempt raised an OS error, else 0.
  message: string
    ## What the attempt raised, said by itself.

proc attemptConnect(endpoint: Endpoint;
                    clientName, clientVersion: string): ConnectAttempt =
  try:
    result.client = connect(endpoint, clientName, clientVersion)
    result.connected = true
  except RunQuotaRefusedError as error:
    # An RQSP `Error` frame: the daemon answered, and its answer was no.
    result.cause = crcDaemonRefused
    result.message = error.msg.strip()
  except EndpointBusyError as error:
    # Listening, but its backlog stayed full for the whole budget.
    result.cause = crcNoAnswer
    result.message = error.msg.strip()
  except EndpointTrustError as error:
    # This client refused the path (`connectEndpoint`'s trust checks)
    # before the kernel was asked anything.
    result.cause = crcUntrusted
    result.message = error.msg.strip()
  except EndpointPathTooLongError as error:
    # The path cannot be put in a socket address, so no `connect(2)` was
    # made. Before this cause existed it fell through to "no answer", and a
    # launcher that retries on no answer retried for nothing.
    result.cause = crcPathTooLong
    result.message = error.msg.strip()
  except OSError as error:
    # The `connect(2)` itself (or a write to a peer that has gone). Only
    # the kernel's refusal of these credentials is a denial; every other
    # errno means nobody served the connection.
    result.osError = error.errorCode
    result.message = error.msg.strip()
    let code = result.osError
    when defined(windows):
      result.cause =
        if code == 5'i32: crcKernelDenied # ERROR_ACCESS_DENIED
        else: crcNoAnswer
    else:
      result.cause =
        if code == EACCES or code == EPERM: crcKernelDenied
        else: crcNoAnswer
  except CatchableError as error:
    # The Hello's own failures: a connection closed or timed out before
    # its answer, an answer that is not a `HelloOk`.
    result.cause = crcNoAnswer
    result.message = error.msg.strip()

proc classSocketExists(endpoint: Endpoint): bool =
  ## Whether there is anything at the class socket's path. Only a plain
  ## absence counts as "no socket": a path that cannot be looked at (a
  ## directory this user cannot search) is a socket the user is refused,
  ## and the connect that follows names that.
  case endpoint.kind
  of endpointUnixSocket:
    when defined(posix):
      var info: Stat
      if lstat(endpoint.path.cstring, info) == 0:
        return true
      return errno != ENOENT and errno != ENOTDIR
    else:
      fileExists(endpoint.path)
  of endpointNamedPipe:
    # A pipe cannot be listed cheaply here; the connect decides, and a
    # missing pipe (ERROR_FILE_NOT_FOUND) is the shared-socket case.
    true
  of endpointUnsupported:
    false

proc connectForClass*(className: string; endpoint = defaultEndpoint();
                      clientName = "runquota-nim";
                      clientVersion = "0.1.0"): RunQuotaClient =
  ## Connect for work in `className` ("" for none): to the class's socket
  ## beside `endpoint` when it exists, else to `endpoint` itself.
  ##
  ## ONCE A CLASS IS NAMED, EVERY FAILURE IS A CLASS REFUSAL
  ## (`ClassSocketRefusedError`, naming the socket and the class): a class
  ## outside the class-name rule, a socket path too long for the platform,
  ## a socket that refuses the connect, a Hello refused or unanswered there,
  ## a `HelloOk` for another class, and -- when the class has no socket --
  ## no daemon at the shared endpoint either. Work that asked for a
  ## reservation must not end up running unleased, outside every budget,
  ## because the daemon that would have refused it was not reachable. With
  ## no class, it raises what `connect` raises.
  ##
  ## The error's `cause`, `failedEndpoint` and `osError` say which path
  ## failed and how (`ClassRefusalCause`), read from the failure itself.
  if className.len == 0:
    return connect(endpoint, clientName, clientVersion)
  let problem = classNameProblem(className)
  if problem.len > 0:
    raiseClassRefused("", className, "the class " & classEnvVarName &
      " names is invalid: " & problem, crcInvalidClass)
  proc fallbackToSharedEndpoint(classSocketPath: string): RunQuotaClient =
    # NO SOCKET FOR THE CLASS: the shared endpoint, where a daemon with
    # class sockets answers that the host declares no such class and one
    # that predates them serves the class as at minor 12. No daemon there
    # either is a refusal, not standalone mode: see above. Like every other
    # class refusal it names the class socket it looked for, which is the
    # path the operator needs (a cleanly stopped daemon unlinked it), and
    # the shared endpoint that did not answer either. The failure's own
    # path is the SHARED endpoint's, and its cause is that connect's: a
    # shared socket that refuses this process's credentials is a kernel
    # denial there, not a missing class socket.
    let shared = attemptConnect(endpoint, clientName, clientVersion)
    if shared.connected:
      return shared.client
    let said =
      case shared.cause
      of crcKernelDenied, crcUntrusted, crcDaemonRefused:
        "there is no socket there, and the shared endpoint " &
          endpoint.path & " refused this process (" & shared.message & ")"
      of crcPathTooLong:
        # Nothing was asked: the shared endpoint's path cannot even be put
        # in a socket address, so no daemon can ever be reached there.
        "there is no socket there, and the shared endpoint's path " &
          endpoint.path & " does not fit this platform's socket address, " &
          "so no daemon can be reached there (" & shared.message & ")"
      else:
        "there is no socket there, and no daemon answered " &
          "at the shared endpoint " & endpoint.path & " either (" &
          shared.message & ")"
    raiseClassRefused(classSocketPath, className, said, shared.cause,
      endpoint.path, shared.osError)
  var classSocket: Endpoint
  try:
    classSocket = classEndpoint(endpoint, className)
  except ClassEndpointError as error:
    # `classEndpoint` refuses two things: an endpoint kind with no class
    # sockets, and a derived path that does not fit the platform.
    raiseClassRefused(classSocketPathFor(endpoint.path, className,
      endpoint.kind, endpoint.rendezvousPath), className, error.msg,
      (if endpoint.kind == endpointUnsupported: crcUnsupportedEndpoint
        else: crcPathTooLong))
  if not classSocketExists(classSocket):
    return fallbackToSharedEndpoint(classSocket.path)
  when defined(posix):
    if classSocket.kind == endpointUnixSocket:
      var info: Stat
      if lstat(classSocket.path.cstring, info) == 0 and
          not S_ISSOCK(info.st_mode):
        raiseClassRefused(classSocket.path, className,
          "it is not a socket (a symbolic link or another kind of file), " &
          "so it is not the daemon's", crcUntrusted, classSocket.path)
  let attempt = attemptConnect(classSocket, clientName, clientVersion)
  if not attempt.connected:
    let code = attempt.osError
    when defined(windows):
      # A NAMED PIPE'S "EXISTS" CHECK IS ONLY EVER THIS CONNECT ATTEMPT
      # (`classSocketExists`'s own comment: it cannot list one cheaply, so
      # its `endpointNamedPipe` arm always answers `true` and leaves the
      # real check to here). `ERROR_FILE_NOT_FOUND` (2) and
      # `ERROR_PATH_NOT_FOUND` (3) are that check failing -- no daemon ever
      # created this class's pipe -- which is exactly the POSIX branch
      # above treats as "no socket for the class", not a refusal: a
      # Windows daemon never serves class sockets at all
      # (`runquota_protocol.ClassSocketsServed`), so naming any class there
      # used to refuse the connection outright instead of ever reaching
      # the shared endpoint a real daemon was serving.
      #
      # THIS FALLBACK IS WHY, ON WINDOWS, A CLASS IS CLAIMABLE BY ANYONE ON
      # THE SHARED PIPE, AS AT MINOR 12, UNTIL WINDOWS SERVES CLASS PIPES.
      # `connectEndpoint`'s owner check, which guards the shared pipe
      # against squatting by another account's server, answers WHICH daemon this client trusts on either pipe; it does not
      # give classes their own access control on Windows, because there is
      # no class pipe here for a daemon to serve one on. Any account
      # already trusted to open the shared pipe at all can register for,
      # and so claim, any class through it.
      if code == 2'i32 or code == 3'i32:
        return fallbackToSharedEndpoint(classSocket.path)
    # An OS error is said in the OS's words; a daemon that answered and
    # refused, never answered, or answered with something that is not a
    # `HelloOk` is said in its own.
    let why =
      if code != 0: osErrorMsg(OSErrorCode(code)).strip()
      else: attempt.message
    raiseClassRefused(classSocket.path, className, why, attempt.cause,
      classSocket.path, code)
  result = attempt.client
  if result.socketClass != className:
    let answered = result.socketClass
    result.connection.close()
    result.state = csClosed
    raiseClassRefused(classSocket.path, className,
      "the daemon there answered " &
      (if answered.len > 0: "for class " & answered else: "for no class") &
      ", so it is not that class's socket", crcWrongClass, classSocket.path)

proc connectDefault*(): RunQuotaClient =
  ## Connect for this process's work: the socket of the class
  ## `RUNQUOTA_CLASS` names, or the shared endpoint (`connectForClass`).
  connectForClass(getEnv(classEnvVarName).strip())

# ---------------------------------------------------------------------------
# Why a launcher has no session, and what it may do about it.
#
# A launcher (`runquota run`, `acquire -- CMD`, `jobserver`, an embedding
# build engine) that cannot get a session runs its command UNLEASED. That is
# right when no daemon exists at all -- standalone mode, which stays quiet so
# a wrapper can be adopted on hosts without RunQuota -- and wrong to do in
# silence when an endpoint EXISTS and refuses the client: a process started
# before its user joined the rendezvous group is refused by the socket's mode
# (`EACCES`), and then competed for the host outside every budget without a
# word. So the failure is classified here, once, for every launcher:
#
# * every kind but `cfkAbsent` is warned about, always, in one line naming
#   the endpoint, the error and what it usually means;
# * `RUNQUOTA_STRICT` turns every kind, absence included, into a refusal:
#   the launcher exits 1 and the command is not started.
# ---------------------------------------------------------------------------

const
  StrictEnvVar* = "RUNQUOTA_STRICT"
    ## Set to anything but empty or `0`: a launcher that cannot get a lease
    ## refuses to run its command instead of running it unleased.
  StrictRefusalExitCode* = 1
    ## The status a strict launcher exits with. It is the one `run`,
    ## `acquire` and `jobserver` already use when no lease could be had and
    ## the command did not run.

type
  ConnectFailureKind* = enum
    cfkNone         ## connected: there is no failure
    cfkAbsent       ## no endpoint at the path (ENOENT, ENOTDIR)
    cfkRefused      ## the endpoint exists and may not be used (EACCES, EPERM)
    cfkNotListening ## a socket file with nothing listening (ECONNREFUSED)
    cfkUntrusted    ## the endpoint failed the trust checks
    cfkDenied       ## a daemon answered and refused this client at Hello
    cfkClassRefused ## the socket of the class RUNQUOTA_CLASS names refused
                    ## this process: never run unleased instead
    cfkOther        ## anything else: a handshake timeout, a transport error

  ConnectFailure* = object
    ## Why `tryConnectDefault` got no session.
    kind*: ConnectFailureKind
    endpoint*: string
      ## The path (or pipe name) whose connect failed; empty when even the
      ## endpoint could not be resolved. For a class refusal it is the
      ## refusal's `failedEndpoint` -- the SHARED endpoint when the class has
      ## no socket and the client went there -- and the class socket only
      ## when no connect was tried at all.
    errorName*: string
      ## `EACCES`, `ECONNREFUSED`, ... for an OS error; otherwise a short
      ## name of the failure (`trust check`, `Hello refused`, ...). A class
      ## refusal's starts `class <name> refused`.
    detail*: string
      ## The error's own text.
    classCause*: ClassRefusalCause
      ## Why the class could not be reached (`ClassRefusalCause`). Meaningful
      ## only when `kind` is `cfkClassRefused`; a launcher decides from it,
      ## never from the message.
    classSocket*: string
      ## The class socket looked for, when `kind` is `cfkClassRefused` and a
      ## path could be derived. It differs from `endpoint` when the class
      ## has no socket and the shared endpoint is what failed.
    osError*: int32
      ## The OS error code of the failed connect, 0 when the failure was not
      ## an OS error (as `ClassSocketRefusedError.osError`).
    pathTooLong*: bool
      ## The path does not fit the platform's socket address, so no connect
      ## was made: an `EndpointPathTooLongError`, or a class refusal whose
      ## `classCause` is `crcPathTooLong` (set whenever that is the cause,
      ## whichever route raised it). Said
      ## outright rather than read from `osError`, whose code for it
      ## (`ENAMETOOLONG`, or Windows' 206 for a pipe name) depends on which
      ## check refused it, not on the host.
    recreated*: bool
      ## `cfkUntrusted` only: the endpoint was attested from outside this
      ## process's user namespace, and the attested socket has since been
      ## recreated (a daemon restart). `detail` then says so, and that the
      ## sandbox must be relaunched; under `RUNQUOTA_STRICT` it is the whole
      ## refusal (`unleasedFallback`).
    unmappedIdentity*: bool
      ## `cfkUntrusted` only: the endpoint was refused for an owner or a group
      ## this process's user namespace cannot name. Only `failureHint` reads
      ## it.

  UnleasedFallback* = object
    ## What a launcher does after `tryConnectDefault` failed.
    run*: bool
      ## Run the command unleased (`true`), or refuse and exit
      ## `StrictRefusalExitCode` without starting it (`false`).
    message*: string
      ## One line for standard error, or empty when there is nothing to say
      ## (an absent endpoint outside strict mode: standalone mode).

proc osErrorName(code: int32): string =
  ## The symbolic name of the OS errors a connect can end in. Anything else
  ## is spelled by number; its text still comes from the OS.
  when defined(windows):
    case code
    of 2: "ERROR_FILE_NOT_FOUND"
    of 3: "ERROR_PATH_NOT_FOUND"
    of 5: "ERROR_ACCESS_DENIED"
    of 123: "ERROR_INVALID_NAME"
    of 206: "ERROR_FILENAME_EXCED_RANGE"
    of 231: "ERROR_PIPE_BUSY"
    else: "error " & $code
  else:
    if code == EACCES: "EACCES"
    elif code == EPERM: "EPERM"
    elif code == ECONNREFUSED: "ECONNREFUSED"
    elif code == ENOENT: "ENOENT"
    elif code == ENOTDIR: "ENOTDIR"
    elif code == ENAMETOOLONG: "ENAMETOOLONG"
    elif code == ETIMEDOUT: "ETIMEDOUT"
    elif code == ECONNRESET: "ECONNRESET"
    elif code == EPIPE: "EPIPE"
    elif code == EAGAIN: "EAGAIN"
    else: "errno " & $code

proc osErrorKind(code: int32): ConnectFailureKind =
  when defined(windows):
    case code
    of 2, 3: cfkAbsent
    of 5: cfkRefused
    else: cfkOther
  else:
    if code == ENOENT or code == ENOTDIR: cfkAbsent
    elif code == EACCES or code == EPERM: cfkRefused
    elif code == ECONNREFUSED: cfkNotListening
    else: cfkOther

proc oneLine(text: string): string =
  text.replace('\n', ' ').replace('\r', ' ').strip()

proc osConnectFailure*(endpoint: string; code: int32; message: string;
                       pathTooLong: bool): ConnectFailure =
  ## The `ConnectFailure` `tryConnectDefault` reports for an `OSError` with
  ## `code` and `message` raised while connecting to `endpoint`.
  ## `pathTooLong` says the error was an `EndpointPathTooLongError`, whose
  ## own message names the path and its length; the OS's text for its code
  ## would only say "File name too long".
  var text = ""
  if code != 0 and not pathTooLong:
    text = osErrorMsg(OSErrorCode(code)).oneLine()
  if text.len == 0:
    text = oneLine(message)
  ConnectFailure(
    kind: (if code != 0: osErrorKind(code) else: cfkOther),
    endpoint: endpoint,
    errorName: (if code != 0: osErrorName(code) else: "error"),
    detail: text, osError: code, pathTooLong: pathTooLong)

proc asClassRefusal*(failure: ConnectFailure;
                     className: string): ConnectFailure =
  ## `failure` (any kind but `cfkClassRefused`) as the class refusal it is
  ## when `className` was named: `tryConnectDefault` never runs work that
  ## named a class unleased, whatever failed. Its cause is read from the
  ## failure the same way `connectForClass` reads a connect's.
  ##
  ## A PATH TOO LONG IS `crcPathTooLong` HERE TOO (`pathTooLong`). Its
  ## error code (`ENAMETOOLONG`, or 206 for a pipe name) reads as
  ## `cfkOther`, and as "no answer" it told the user to start a daemon, and
  ## a launcher retried, for a path no daemon can ever listen at. As in
  ## `connectForClass`, no connect was made, so `osError` is 0.
  let pathTooLong = failure.pathTooLong
  let cause =
    if pathTooLong: crcPathTooLong
    else:
      case failure.kind
      of cfkRefused: crcKernelDenied
      of cfkUntrusted: crcUntrusted
      of cfkDenied: crcDaemonRefused
      of cfkAbsent, cfkNotListening, cfkOther, cfkNone, cfkClassRefused:
        crcNoAnswer
  ConnectFailure(kind: cfkClassRefused, endpoint: failure.endpoint,
    errorName: "class " & className & " refused",
    detail: failure.errorName & (if failure.detail.len > 0:
      ": " & failure.detail else: ""),
    classCause: cause, osError: (if pathTooLong: 0'i32 else: failure.osError),
    pathTooLong: pathTooLong)

proc tryConnectDefault*(client: var RunQuotaClient;
                        failure: var ConnectFailure): bool =
  ## `connectDefault` that answers instead of raising: `true` with `client`
  ## connected, or `false` with `failure` saying why. Nothing it can raise
  ## escapes, so a launcher's fallback sees every failure classified.
  failure = ConnectFailure(kind: cfkNone)
  var endpoint = ""
  try:
    let resolved = defaultEndpoint()
    endpoint = resolved.path
    client = connectForClass(getEnv(classEnvVarName).strip(), resolved)
    return true
  except ClassSocketRefusedError as error:
    # NEVER RUN UNLEASED FOR THIS: the work named a class, and running it
    # outside the class's reservation is exactly what the refusal is for.
    #
    # THE PATH NAMED IS THE ONE WHOSE CONNECT FAILED (`failedEndpoint`).
    # When the class has no socket the client went on to the shared
    # endpoint, and a refusal there is the shared endpoint's: naming the
    # absent class socket instead sent the operator to a file that does not
    # exist, with a hint about a daemon that was in fact running.
    let failedAt =
      if error.failedEndpoint.len > 0: error.failedEndpoint
      else: error.socketPath
    failure = ConnectFailure(kind: cfkClassRefused, endpoint: failedAt,
      errorName: "class " & error.className & " refused" &
        (if error.osError != 0: ", " & osErrorName(error.osError) else: ""),
      detail: oneLine(error.msg), classCause: error.cause,
      classSocket: error.socketPath, osError: error.osError,
      # The flag and the cause say the same thing on every route, so a
      # caller reading either gets one answer.
      pathTooLong: error.cause == crcPathTooLong)
  except RunQuotaRefusedError as error:
    failure = ConnectFailure(kind: cfkDenied, endpoint: endpoint,
      errorName: "Hello refused", detail: oneLine(error.msg))
  except EndpointTrustError as error:
    failure = ConnectFailure(kind: cfkUntrusted, endpoint: endpoint,
      errorName: "trust check", detail: oneLine(error.msg),
      recreated: error.recreated, unmappedIdentity: error.unmappedIdentity)
  except OSError as error:
    failure = osConnectFailure(endpoint, error.errorCode, error.msg,
      error of EndpointPathTooLongError)
  except CatchableError as error:
    failure = ConnectFailure(kind: cfkOther, endpoint: endpoint,
      errorName: "error", detail: oneLine(error.msg))
  # WITH A CLASS NAMED, NOTHING THAT FAILED IS RUN UNLEASED -- not even a
  # failure before `connectForClass` was reached (an endpoint that could not
  # be resolved): the work asked for a reservation.
  let className = getEnv(classEnvVarName).strip()
  if className.len > 0 and failure.kind != cfkClassRefused:
    failure = asClassRefusal(failure, className)
  false

proc strictRequested*(): bool =
  ## Whether `RUNQUOTA_STRICT` asks for strict mode: any value but empty or
  ## `0`. A typo must not quietly mean "off", so anything set counts.
  let value = getEnv(StrictEnvVar).strip()
  value.len > 0 and value != "0"

proc failureHint*(failure: ConnectFailure): string =
  ## What the failure usually means, and what to do about it.
  case failure.kind
  of cfkRefused:
    "This process does not carry the group that may connect to the " &
      "socket (for example, its user was added to the group after the " &
      "session started); start a new login session."
  of cfkNotListening:
    "No daemon is listening there: it is stopped, or exited and left its " &
      "socket behind; start it (`runquota daemon start` or the host service)."
  of cfkAbsent:
    "No daemon is provisioned at that path."
  of cfkClassRefused:
    # THE HINT FOLLOWS THE CAUSE (`classCause`), read from the connect that
    # failed, at the path that failed (`endpoint`). One hint for every class
    # refusal told a process that lacked a group to start a daemon that was
    # running, and told one whose daemon was down to ask the operator.
    let path =
      if failure.endpoint.len > 0: failure.endpoint else: "the class socket"
    let viaShared = failure.classSocket.len > 0 and
      failure.endpoint.len > 0 and failure.endpoint != failure.classSocket
    let lead =
      if viaShared:
        "The class has no socket of its own (" & failure.classSocket &
          "), so the client went to the shared endpoint " & path & ". "
      else: ""
    let remedy =
      case failure.classCause
      of crcKernelDenied:
        "This process does not carry the group that may connect to " & path &
          " (for example, its user was added to the group after the " &
          "session started); start a new login session. If its user is " &
          "not in that group, the host file decides who may claim the " &
          "class, so ask its operator."
      of crcNoAnswer:
        "No daemon answered at " & path & ": start it (`runquota daemon " &
          "start` or the host service), or wait for the one that is " &
          "starting."
      of crcDaemonRefused:
        "The daemon at " & path & " answered and refused this client: the " &
          "host file decides who may claim the class, so ask its operator."
      of crcUntrusted:
        "This client refused " & path & " before connecting: it is not the " &
          "daemon's socket, or its owner, group or mode is not one the " &
          "endpoint policy accepts. Ask the host's operator."
      of crcWrongClass:
        "The socket at " & path & " answers for another class, so it is " &
          "not this class's socket; ask the host's operator."
      of crcPathTooLong:
        "A socket path there does not fit the platform; shorten the " &
          "endpoint's directory (RUNQUOTA_SOCKET, RUNQUOTA_USER_ENDPOINT_DIR " &
          "or --socket), or remove the NUL character from a pipe name that " &
          "holds one."
      of crcInvalidClass:
        "Name a valid class in RUNQUOTA_CLASS."
      of crcUnsupportedEndpoint:
        "This platform has no RunQuota endpoint (neither Unix sockets nor " &
          "named pipes), so no daemon can serve a class here."
    lead & remedy & " Or unset RUNQUOTA_CLASS to run the work without the " &
      "class."
  of cfkUntrusted:
    # THE CHECK'S OWN WORDS NAME AN ID, NOT THE CAUSE: "owned by uid 65534"
    # reads as a fault of the host. Where the namespace is the cause, say so,
    # and name the remedies, both of which act outside it. Attesting comes
    # first: it keeps the sandbox, which is usually there on purpose. A
    # recreated socket has its own remedy in `detail`.
    if failure.unmappedIdentity and not failure.recreated:
      "This process is in a user namespace that does not map the daemon's " &
        "account, so the socket's owner cannot be checked from inside it " &
        "(/proc/self/uid_map reads \"0 0 4294967295\" when there is no such " &
        "namespace). A sandbox setting of a systemd user unit, such as " &
        "PrivateTmp, ProtectHome or PrivateNetwork, creates one. Attest the " &
        "socket from outside the namespace (`runquota endpoint attest " &
        "--help`), or remove the setting where its isolation is not needed."
    else:
      ""
  of cfkDenied, cfkOther, cfkNone:
    ""

proc failureReason*(failure: ConnectFailure): string =
  ## `cannot use the RunQuota daemon at <path>: <NAME> (<text>)` -- the part
  ## of the warning and of the strict refusal that names what went wrong.
  result = "cannot use the RunQuota daemon at " &
    (if failure.endpoint.len > 0: failure.endpoint
      else: "an endpoint that could not be resolved") &
    ": " & failure.errorName
  if failure.detail.len > 0:
    result.add " (" & failure.detail & ")"

proc withHint(text: string; failure: ConnectFailure): string =
  let hint = failureHint(failure)
  if hint.len > 0: text & " " & hint else: text

proc unleasedFallback*(launcher: string; failure: ConnectFailure;
                       strict = strictRequested()): UnleasedFallback =
  ## The one decision every launcher takes after `tryConnectDefault` failed:
  ## whether to run the command unleased, and the line to print first.
  ## `launcher` prefixes the line (`runquota run`, `repro`).
  if failure.kind == cfkClassRefused:
    # A CLASS THAT MAY NOT BE CLAIMED IS NOT A DAEMON THAT IS NOT THERE: the
    # work asked for a reservation it is not allowed, and running it
    # unleased would put it outside every budget instead.
    return UnleasedFallback(run: false, message: withHint(launcher & ": " &
      failureReason(failure) & "; not running the command.", failure))
  if strict and failure.recreated:
    # THE CAUSE IS NAMED, AND IT IS THE WHOLE LINE: the endpoint was
    # attested from outside this user namespace and the daemon has since
    # been restarted, so no retry inside the namespace can succeed; only a
    # relaunch, whose launcher attests the new socket, can.
    return UnleasedFallback(run: false,
      message: launcher & ": " & failure.detail)
  if strict:
    return UnleasedFallback(run: false, message: withHint(launcher & ": " &
      StrictEnvVar & " is set and no lease can be had: " &
      failureReason(failure) & "; not running the command.", failure))
  if failure.kind in {cfkNone, cfkAbsent}:
    return UnleasedFallback(run: true, message: "")
  UnleasedFallback(run: true, message: withHint(launcher & ": warning: " &
    failureReason(failure) & "; running the command without a lease.",
    failure) & " Set " & StrictEnvVar & "=1 to refuse instead.")

proc attestationNotice*(client: RunQuotaClient; launcher: string): string =
  ## The line a launcher writes on standard error, under `--verbose` or
  ## `RUNQUOTA_STRICT`, when its connection relied on an attestation made
  ## outside this process's user namespace (`runquota_ipc`'s
  ## `endpoint_attestation`); empty for every ordinary connection.
  let attested = client.connection.attested
  if not attested.used:
    return ""
  trustingNotice(launcher, attested.socketPath, attested.device,
    attested.inode, attested.descriptor)

const
  ProjectEnvVar* = "RUNQUOTA_PROJECT"
    ## The project this process's sessions work for, declared for sizing
    ## (`runquota profile`, `runquota sizing`). Unset: not declared.
  EntryPointEnvVar* = "RUNQUOTA_ENTRY_POINT"
    ## The entry point (`build`, `test`, a CI job name) they run under.
  SessionGroupEnvVar* = "RUNQUOTA_SESSION"
    ## The session group this process's sessions join: the handle
    ## `<host>:<window>` of the agent session it runs under, exported
    ## by the launcher. Unset or empty: the systemd service the process runs
    ## in, else the user's `interactive` group.
  SessionPriorityEnvVar* = "RUNQUOTA_SESSION_PRIORITY"
    ## `urgent`, `high`, `normal` or `low`: the group's priority if this
    ## session is the one that creates it.
  SessionCacheTtlEnvVar* = "RUNQUOTA_SESSION_CACHE_TTL"
    ## Seconds until the group's provider prompt cache expires: the group's
    ## cache deadline (now + TTL) if this session creates it.
  ClassEnvVar* = classEnvVarName
    ## The class of the session's group (`ci`, a VM pool's class): the
    ## class the group joins if this session creates it. A class may hold a
    ## reservation in the host file. Unset or empty: no class.

proc supportsClientNarrowing*(client: RunQuotaClient): bool =
  ## Whether the daemon lets a resizable lease's holder lower its own target
  ## and declare its plan (``ClientNarrowMinor``).
  client.capabilities.protocolMinor >= ClientNarrowMinor

proc supportsLearnedWidth*(client: RunQuotaClient): bool =
  ## Whether the daemon puts a command's learned width in place of a
  ## preferred width marked as the client's default (``LearnedWidthMinor``).
  client.capabilities.protocolMinor >= LearnedWidthMinor

proc supportsNegotiatedWidths*(client: RunQuotaClient): bool =
  ## Whether the daemon understands CPU ranges on host leases and the resize
  ## messages. Below ``NegotiatedWidthsMinor`` a request asks for one value.
  client.capabilities.protocolMinor >= NegotiatedWidthsMinor

proc supportsMemoryPerSlot*(client: RunQuotaClient): bool =
  ## Whether the daemon reads a request's memory per slot
  ## (``withMemoryPerSlot``): its `HelloOk` reported ``MemoryPerSlotMinor``
  ## or later.
  client.capabilities.protocolMinor >= MemoryPerSlotMinor

proc supportsExpectedMemory*(client: RunQuotaClient): bool =
  ## Whether the daemon reads an expected peak on a request
  ## (``withExpectedMemory``): its `HelloOk` reported ``ExpectedMemoryMinor``
  ## or later. Below it the hint is not sent.
  client.capabilities.protocolMinor >= ExpectedMemoryMinor

proc supportsStateDependentPeak*(client: RunQuotaClient): bool =
  ## Whether the daemon reads a request's state-dependent-peak bit
  ## (``withStateDependentPeak``): its `HelloOk` reported
  ## ``StateDependentPeakMinor`` or later. Below it the bit is not sent.
  client.capabilities.protocolMinor >= StateDependentPeakMinor

proc supportsSizedSubLeases*(client: RunQuotaClient): bool =
  ## Whether the daemon reads a sized sub-lease (``offerSubLease``,
  ## ``memorySized``) and a request's default-memory bit
  ## (``withDefaultMemory``): its `HelloOk` reported ``SizedSubLeaseMinor``
  ## or later. Below it neither is sent.
  client.capabilities.protocolMinor >= SizedSubLeaseMinor

proc supportsTimeLimit*(client: RunQuotaClient): bool =
  ## The daemon reads a request's stated time limit (``withTimeLimit``).
  client.capabilities.protocolMinor >= TimeLimitMinor

proc expectedForDaemon(client: RunQuotaClient;
                       expected: ExpectedMemory): ExpectedMemory =
  ## The expected peak as this daemon may be sent it: unchanged at
  ## ``ExpectedMemoryMinor`` or above, absent below it, where the requester
  ## flag announcing it would make the daemon refuse the whole frame.
  if client.supportsExpectedMemory(): expected
  else: ExpectedMemory(present: false, bytes: 0'u64)

proc slotsOf(milli: uint32): uint64 =
  ## Whole slots a width occupies: a part of a slot counts as one.
  (uint64(milli) + 999'u64) div 1000'u64

proc widthForPeer*(width: WidthRange; peerMinor: uint16; peerCpuSlots: uint32;
                   resources: var ResourceVector): WidthRange =
  ## The width as a daemon at protocol minor `peerMinor` can be asked for
  ## it. One below `NegotiatedWidthsMinor` gets no range: it is asked for
  ## ``resources.cpu`` (the preferred width), capped to its CPU budget but
  ## never below the minimum, so a range it cannot express does not turn
  ## into a request it must refuse.
  ##
  ## A per-slot memory figure (``withMemoryPerSlot``) sent to a daemon below
  ## ``MemoryPerSlotMinor`` becomes the reservation of the width that daemon
  ## is asked for at most -- the preferred one, capped as above -- because
  ## such a daemon ignores the flag and would read the per-slot figure as the
  ## whole lease's.
  result = width
  if width.present and width.memoryPerSlot and
      peerMinor < MemoryPerSlotMinor:
    result.memoryPerSlot = false
  if width.present and peerMinor < NegotiatedWidthsMinor:
    if peerCpuSlots > 0'u32 and resources.cpu.value > peerCpuSlots:
      resources.cpu = milliCpu(max(peerCpuSlots, width.minMilli))
    result = WidthRange(present: false)
  if width.present and width.memoryPerSlot and
      peerMinor < MemoryPerSlotMinor:
    let slots = slotsOf(
      if peerMinor < NegotiatedWidthsMinor: resources.cpu.value
      else: width.preferredMilli)
    let perSlot = resources.memory.value
    resources.memory = bytes(
      if slots > 0'u64 and perSlot > high(uint64) div slots: high(uint64)
      else: perSlot * slots)

proc forDaemon(client: RunQuotaClient; width: WidthRange;
               resources: var ResourceVector): WidthRange =
  widthForPeer(width, client.capabilities.protocolMinor,
    client.capabilities.cpuSlots.value, resources)

proc supportsSizing*(client: RunQuotaClient): bool =
  ## Whether the daemon understands sizing (`SizingMinor`): the sizing block
  ## of `RegisterSession`, the sizing bits of the finish and `QuerySizing`.
  client.capabilities.protocolMinor >= SizingMinor

proc sizingDeclaration(value: string): string =
  ## A declared project or entry point, bounded so the daemon cannot refuse
  ## the registration over it: cut at `MaxSizingDeclarationBytes`, at a
  ## character boundary.
  if value.len <= MaxSizingDeclarationBytes:
    return value
  var cut = MaxSizingDeclarationBytes
  while cut > 0 and (ord(value[cut]) and 0xC0) == 0x80:
    dec cut
  value[0 ..< cut]

proc supportsSessionGroups*(client: RunQuotaClient): bool =
  ## Whether the daemon understands session groups: its `HelloOk` reported
  ## protocol minor `SessionGroupsMinor` or later. An older daemon refuses a
  ## `RegisterSession` that names a group and closes the connection on
  ## `UpdateSessionGroup`.
  client.capabilities.protocolMinor >= SessionGroupsMinor

proc supportsClasses*(client: RunQuotaClient): bool =
  ## Whether the daemon understands classes (`ClassesMinor`): the class
  ## block of `RegisterSession`. An older daemon would refuse it.
  client.capabilities.protocolMinor >= ClassesMinor

proc sessionGroupFromEnvironment*(className = ""): SessionGroupDeclaration =
  ## The group the launcher exported, read from `RUNQUOTA_SESSION`,
  ## `RUNQUOTA_SESSION_PRIORITY` and `RUNQUOTA_SESSION_CACHE_TTL`.
  ## `className` is the class the caller was given, for one that takes it from
  ## its command line; empty, `RUNQUOTA_CLASS` says it.
  ##
  ## A PRIORITY OR TTL THAT DOES NOT PARSE IS IGNORED, and the daemon's
  ## default applies. Every RunQuota client below a launcher reads these, and
  ## failing every one of them over an attribute would stop the session's
  ## builds over what is only a scheduling preference; a group NAME that
  ## cannot be one is different (it would merge or split sessions), and
  ## `registerSession` refuses it.
  result.priority = sessionPriorityNormal
  result.name = getEnv(SessionGroupEnvVar)
  # THE CLASS IS READ WITH OR WITHOUT A GROUP: a session that names a class
  # and no group joins its owner's group named after the class.
  result.className =
    if className.len > 0: className else: getEnv(ClassEnvVar).strip()
  # NO NAME, AND NO CLASS TO NAME THE GROUP: the service unit this process
  # runs in, whose environment did not carry one (`unit_group`).
  if result.name.len == 0 and result.className.len == 0:
    let unit = unitSessionGroup()
    if sessionGroupNameProblem(unit).len == 0:
      result.name = unit
  if result.name.len == 0:
    return
  var priority: SessionPriority
  if parseSessionPriority(getEnv(SessionPriorityEnvVar).strip(), priority):
    result.priorityPresent = true
    result.priority = priority
  let ttlText = getEnv(SessionCacheTtlEnvVar).strip()
  if ttlText.len > 0:
    try:
      let ttlSeconds = parseBiggestUInt(ttlText)
      # Bounded so the deadline stays representable; a TTL of a million
      # years is not a cache deadline anybody means.
      if ttlSeconds <= 1_000_000_000'u64:
        result.cacheDeadlinePresent = true
        result.cacheDeadlineUnixMillis =
          uint64(epochTime() * 1000.0) + uint64(ttlSeconds) * 1000'u64
    except ValueError:
      discard

proc supportsRunAttribution*(client: RunQuotaClient): bool =
  ## Whether the daemon reads a session's attribution block
  ## (`RunAttributionMinor`).
  client.capabilities.protocolMinor >= RunAttributionMinor

proc registerSession*(client: var RunQuotaClient; name, version: string;
                      group: SessionGroupDeclaration;
                      project = ""; entryPoint = "";
                      attribution = RunAttribution()): RunQuotaSession =
  ## Register a session in `group` (`sessionGroupFromEnvironment` for the one
  ## the launcher exported; a declaration with an empty name for the user's
  ## interactive group).
  ##
  ## A DAEMON THAT PREDATES SESSION GROUPS IS SENT NONE. It would refuse the
  ## registration, and its admission has no groups to put the session in;
  ## the session is served as that daemon serves every session.
  if group.name.len > 0:
    let problem = sessionGroupNameProblem(group.name)
    if problem.len > 0:
      client.lastDiagnostic = diagnostic(diagInvalidArgument,
        "invalid session group " & SessionGroupEnvVar & ": " & problem)
      raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  if group.className.len > 0:
    # A CLASS THAT CANNOT BE ONE IS REFUSED, like a group name: it decides
    # which reservation the session's work is admitted under, so a typo
    # would silently put a CI job outside its reservation.
    let problem = classNameProblem(group.className)
    if problem.len > 0:
      client.lastDiagnostic = diagnostic(diagInvalidArgument,
        "invalid class " & ClassEnvVar & ": " & problem)
      raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  # AN ATTRIBUTION THE DAEMON WOULD REFUSE IS REFUSED HERE, as a group name
  # is: the daemon would refuse the whole registration over it.
  let attributionRefusal = attributionProblem(attribution)
  if attributionRefusal.len > 0:
    client.lastDiagnostic = diagnostic(diagInvalidArgument,
      "invalid run attribution: " & attributionRefusal)
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  var msg = RegisterSessionMessage(name: name, version: version,
      metadata: metadataNone())
  # A DAEMON THAT PREDATES ATTRIBUTION IS SENT NONE (it would refuse the
  # block); its run's workspace, commit and branch stay NULL, as they were.
  if client.supportsRunAttribution():
    msg.attribution = attribution
  if client.supportsSessionGroups():
    msg.group = group
    # A DAEMON THAT PREDATES CLASSES IS SENT NONE (it would refuse the
    # block); the session is then served outside every reservation, as
    # that daemon serves every session.
    if not client.supportsClasses():
      msg.group.className = ""
  # THE SIZING DECLARATIONS: the caller's, else the launcher's variables.
  # Not a measurement (one pair of strings per session) and so not behind
  # `sizing-data`; sent only to a daemon that reads them.
  if client.supportsSizing():
    msg.project = sizingDeclaration(
      if project.len > 0: project else: getEnv(ProjectEnvVar, ""))
    msg.entryPoint = sizingDeclaration(
      if entryPoint.len > 0: entryPoint else: getEnv(EntryPointEnvVar, ""))
  let requestId = client.requestFrame(rqRegisterSession, encodeRegisterSession(
      msg), handshakeTimeoutMs())
  let frame = client.readResponse(requestId, handshakeTimeoutMs())
  if frame.header.messageKind != rqSessionRegistered:
    client.lastDiagnostic = diagnostic(diagProtocol, "daemon did not register the session")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  var registered: SessionRegisteredMessage
  if not decodeSessionRegistered(frame.payload, registered):
    client.lastDiagnostic = diagnostic(diagProtocol, "invalid SessionRegistered payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  # The group this session is in, as far as this client can tell without
  # asking: the name it declared (or `interactive`), and the priority it
  # would start the group with. `groupPriorityInForce` asks for the real one.
  let groupName =
    if group.name.len > 0: group.name
    elif msg.group.className.len > 0: msg.group.className
    else: InteractiveSessionGroup
  let declared =
    if group.name.len == 0 and msg.group.className.len > 0:
      sessionPriorityNormal
    elif group.name.len == 0: sessionPriorityNormal
    elif group.priorityPresent: group.priority
    else: sessionPriorityNormal
  RunQuotaSession(client: addr client, id: registered.sessionId, active: true,
    groupName: groupName, declaredGroupPriority: declared)

proc registerSession*(client: var RunQuotaClient; name,
    version: string; project = ""; entryPoint = "";
    attribution = RunAttribution()): RunQuotaSession =
  ## Register a session in the group the launcher exported
  ## (`RUNQUOTA_SESSION`), or the user's interactive group when it exported
  ## none. ``project`` / ``entryPoint`` override `RUNQUOTA_PROJECT` /
  ## `RUNQUOTA_ENTRY_POINT`.
  client.registerSession(name, version, sessionGroupFromEnvironment(),
    project, entryPoint, attribution)

proc updateSessionGroup*(client: var RunQuotaClient;
                         update: UpdateSessionGroupMessage):
    SessionGroupUpdatedMessage =
  ## Change the priority or cache deadline of a session group this process's
  ## user owns. Needs no session: a launcher that holds no lease may call it.
  ## Raises `RunQuotaClientError` when the daemon refuses (another user's
  ## group, or no open session names it) or predates session groups.
  if not client.supportsSessionGroups():
    client.lastDiagnostic = diagnostic(diagUnavailable,
      "the daemon (" & client.daemonVersion & ", protocol minor " &
        $client.capabilities.protocolMinor & ") predates session groups",
      "session groups need protocol minor " & $SessionGroupsMinor)
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  let requestId = client.requestFrame(rqUpdateSessionGroup,
    encodeUpdateSessionGroup(update), handshakeTimeoutMs())
  let frame = client.readResponse(requestId, handshakeTimeoutMs())
  if frame.header.messageKind != rqSessionGroupUpdated:
    client.lastDiagnostic = diagnostic(diagProtocol,
      "daemon did not answer UpdateSessionGroup")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  if not decodeSessionGroupUpdated(frame.payload, result):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid SessionGroupUpdated payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc currentGroupPriority*(client: var RunQuotaClient; group: string;
                           priority: var SessionPriority): bool =
  ## The priority the daemon holds for `group` (a group this process's user
  ## owns) at this moment, asked with an `UpdateSessionGroup` that changes
  ## nothing (its answer carries the attributes in force). False, leaving
  ## `priority` alone, when the daemon predates session groups or refuses.
  if not client.supportsSessionGroups():
    return false
  try:
    let answer = client.updateSessionGroup(UpdateSessionGroupMessage(
      group: group, priority: sessionPriorityNormal,
      cacheDeadlineChange: cacheDeadlineKeep))
    priority = answer.priority
    true
  except RunQuotaClientError:
    false

proc groupPriorityNow*(session: var RunQuotaSession): SessionPriority =
  ## The priority the daemon holds for this session's group now, asked
  ## every time (one round trip), and remembered for
  ## `groupPriorityInForce`. A daemon that predates session groups, or a
  ## refusal, gives the last one known, else the declared priority.
  result =
    if session.groupPriorityKnown: session.groupPriority
    else: session.declaredGroupPriority
  if not session.client.isNil:
    var answer = result
    if session.client[].currentGroupPriority(session.groupName, answer):
      result = answer
  session.groupPriority = result
  session.groupPriorityKnown = true

proc groupPriorityInForce*(session: var RunQuotaSession): SessionPriority =
  ## The priority the daemon holds for this session's group. A group
  ## outlives its sessions and its launcher may have changed the priority
  ## since this process's environment was written, so the declared value is
  ## only the fallback. Asked once per session (`groupPriorityNow`) and
  ## remembered: for what must be current at a given moment (a cgroup
  ## weight a launcher writes), ask `groupPriorityNow` instead.
  if session.groupPriorityKnown:
    return session.groupPriority
  session.groupPriorityNow()

proc closeSession*(session: var RunQuotaSession) =
  if not session.active:
    return
  let msg = CloseSessionMessage(sessionId: session.id)
  let requestId = session.client[].requestFrame(rqCloseSession,
      encodeCloseSession(msg), handshakeTimeoutMs())
  let frame = session.client[].readResponse(requestId, handshakeTimeoutMs())
  if frame.header.messageKind != rqSessionClosed:
    session.client[].lastDiagnostic = diagnostic(diagProtocol, "daemon did not close the session")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  var closed: SessionClosedMessage
  if not decodeSessionClosed(frame.payload, closed) or closed.sessionId.value !=
      session.id.value:
    session.client[].lastDiagnostic = diagnostic(diagProtocol, "invalid SessionClosed payload")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  session.active = false

proc requestLease*(session: var RunQuotaSession;
    request: ResourceRequest; timeoutMs = 0): RunQuotaLease =
  ## Optional transport bound for an immediate lease decision. Zero preserves
  ## the existing blocking contract; this is not a workload/deadline budget.
  ## Each frame write/read is bounded by the selected IPC implementation.
  ## Finite uncertainty closes the connection and invalidates this session;
  ## no late grant is accepted or reused. Other sessions on this connection
  ## also lose transport access. The daemon must reclaim them on disconnect.
  ## The bound is per frame write plus a read budget (each IPC header/payload
  ## read can consume the remaining read budget), not one end-to-end timeout.
  if timeoutMs < 0 or int64(timeoutMs) > int64(high(int32)):
    session.client[].lastDiagnostic = diagnostic(diagInvalidArgument,
      "lease request timeout is outside the supported transport range")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  when defined(windows):
    if timeoutMs > 0:
      session.client[].lastDiagnostic = diagnostic(diagInvalidArgument,
        "finite lease-request writes require POSIX socket transport")
      raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  if not session.active:
    session.client[].lastDiagnostic = diagnostic(diagInvalidArgument, "session is not active")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  var resources = request.resources
  let width = session.client[].forDaemon(request.width, resources)
  let msg = LeaseRequestMessage(
    sessionId: session.id,
    label: request.label,
    commandStatsId: request.commandStatsId,
    resources: resources,
    deadline: request.deadline,
    priority: request.priority,
    purpose: request.purpose,
    metadata: request.metadata,
    estimate: request.estimate,
    width: width,
    recordRequester: request.recordRequester and
      session.client[].capabilities.protocolMinor >= DaemonRunMinor,
    expectedMemory: session.client[].expectedForDaemon(request.expectedMemory),
    # An older daemon refuses the whole request over a requester flag it
      # does not know, so the bit goes only where it is read.
    stateDependentPeak: request.stateDependentPeak and
      session.client[].supportsStateDependentPeak(),
    memoryIsDefault: request.memoryIsDefault and
      session.client[].supportsSizedSubLeases(),
    timeLimitMillis:
      if session.client[].supportsTimeLimit(): request.timeLimitMillis
      else: 0'u64
  )
  var validDenial = false
  try:
    let requestId = session.client[].requestFrame(rqRequestLease,
        encodeLeaseRequest(msg), timeoutMs)
    let frame = session.client[].readResponse(requestId, timeoutMs)
    case frame.header.messageKind
    of rqLeaseGranted:
      var granted: LeaseGrantedMessage
      if not decodeLeaseGranted(frame.payload, granted):
        session.client[].lastDiagnostic = diagnostic(diagProtocol, "invalid LeaseGranted payload")
        raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
      RunQuotaLease(
        session: addr session,
        id: granted.leaseId,
        resources: granted.resources,
        active: true,
        state: leaseClientGranted,
        reclaimed: granted.reclaimed,
        memoryCap: granted.memoryCap
      )
    of rqLeaseDenied:
      var denied: LeaseDeniedMessage
      if decodeLeaseDenied(frame.payload, denied):
        validDenial = true
        session.client[].lastDiagnostic = denied.diagnostic
        raise newException(RunQuotaClientError, denied.diagnostic.message)
      session.client[].lastDiagnostic = diagnostic(diagProtocol, "invalid LeaseDenied payload")
      raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
    else:
      session.client[].lastDiagnostic = diagnostic(diagProtocol, "daemon did not answer with a lease decision")
      raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  except CatchableError:
    if timeoutMs > 0 and not validDenial:
      session.active = false
      session.client[].close()
    raise

proc toCandidate*(clientCandidateId: uint64;
    request: ResourceRequest): LeaseCandidate =
  LeaseCandidate(
    clientCandidateId: clientCandidateId,
    label: request.label,
    commandStatsId: request.commandStatsId,
    resources: request.resources,
    deadline: request.deadline,
    priority: request.priority,
    purpose: request.purpose,
    metadata: request.metadata,
    estimate: request.estimate,
    width: request.width,
    recordRequester: request.recordRequester,
    expectedMemory: request.expectedMemory,
    stateDependentPeak: request.stateDependentPeak,
    memoryIsDefault: request.memoryIsDefault,
    timeLimitMillis: request.timeLimitMillis
  )

proc sendCandidateOffer*(session: var RunQuotaSession;
                         candidates: openArray[LeaseCandidate]): uint64 =
  if not session.active:
    session.client[].lastDiagnostic = diagnostic(diagInvalidArgument, "session is not active")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  if uint32(candidates.len) > session.client[].flow.maxCandidatesPerBatch:
    session.client[].lastDiagnostic = diagnostic(diagInvalidArgument, "candidate batch exceeds flow-control limit")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  var copied: seq[LeaseCandidate] = @[]
  for candidate in candidates:
    var entry = candidate
    entry.width = session.client[].forDaemon(entry.width, entry.resources)
    entry.recordRequester = entry.recordRequester and
      session.client[].capabilities.protocolMinor >= DaemonRunMinor
    entry.expectedMemory = session.client[].expectedForDaemon(
      entry.expectedMemory)
    entry.stateDependentPeak = entry.stateDependentPeak and
      session.client[].supportsStateDependentPeak()
    entry.memoryIsDefault = entry.memoryIsDefault and
      session.client[].supportsSizedSubLeases()
    if not session.client[].supportsTimeLimit(): entry.timeLimitMillis = 0'u64
    copied.add(entry)
  let msg = CandidateOfferMessage(sessionId: session.id, candidates: copied)
  session.client[].requestFrame(rqOfferCandidates, encodeCandidateOffer(msg))

proc decodeDecisionBatch(session: var RunQuotaSession; frame: RqspFrame): seq[OfferedLease] =
  if frame.header.messageKind != rqLeaseDecisionBatch:
    session.client[].lastDiagnostic = diagnostic(diagProtocol, "daemon did not answer with a lease decision batch")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  var batch: LeaseDecisionBatchMessage
  if not decodeLeaseDecisionBatch(frame.payload, batch) or
      batch.sessionId.value != session.id.value:
    session.client[].lastDiagnostic = diagnostic(diagProtocol, "invalid LeaseDecisionBatch payload")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  for decision in batch.decisions:
    let active = decision.kind == leaseDecisionGranted or decision.kind == leaseDecisionQueued
    result.add(OfferedLease(
      clientCandidateId: decision.clientCandidateId,
      lease: RunQuotaLease(
        session: addr session,
        id: decision.leaseId,
        resources: decision.resources,
        active: active,
        state: if decision.kind == leaseDecisionGranted: leaseClientGranted else: leaseClientQueued,
        reclaimed: decision.kind == leaseDecisionGranted and decision.reclaimed,
        memoryCap:
      if decision.kind == leaseDecisionGranted: decision.memoryCap
          else: GrantMemoryCap(known: false)
      ),
      queued: decision.kind == leaseDecisionQueued,
      diagnostic: decision.diagnostic
    ))

proc receiveCandidateDecisions*(session: var RunQuotaSession;
    requestId: uint64): seq[OfferedLease] =
  session.decodeDecisionBatch(session.client[].readResponse(requestId))

proc offerCandidates*(session: var RunQuotaSession;
                      candidates: openArray[LeaseCandidate]): seq[OfferedLease] =
  let requestId = session.sendCandidateOffer(candidates)
  session.receiveCandidateDecisions(requestId)

proc pollNextGrant*(session: var RunQuotaSession): seq[OfferedLease] =
  let msg = GrantNextMessage(sessionId: session.id)
  let requestId = session.client[].requestFrame(rqGrantNext, encodeGrantNext(msg))
  session.decodeDecisionBatch(session.client[].readResponse(requestId))

type
  GrantPollKind* = enum
    ## Result of one bounded ``pollNextGrantBounded`` attempt.
    ##
    ## ``grantPollFrame`` — the daemon answered the outstanding GrantNext
    ##   with a decision batch (which may be *empty* while the candidate is
    ##   still legitimately queued).  A received frame — empty or not — is
    ##   proof the daemon is alive (liveness), so callers treat it as a
    ##   reason to reset any "unresponsive" deadline, NOT as silence.
    ## ``grantPollTimeout`` — no complete frame arrived within the bounded
    ##   read window.  The GrantNext stays outstanding (its request id is
    ##   parked on the session) so the next bounded read continues waiting
    ##   on the same request rather than emitting a fresh GrantNext.  A
    ##   timeout is *ambiguous* on its own (a merely-slow daemon vs a
    ##   wedged one); callers disambiguate with a ``daemonStatus`` liveness
    ##   probe before concluding the daemon is unresponsive.  With
    ##   ``writeDeferred`` the GrantNext could not even be SENT within the
    ##   bound (see ``GrantPollFrame.writeDeferred``): the same silence, met
    ##   one step earlier.
    grantPollFrame
    grantPollTimeout

  GrantPollFrame* = object
    kind*: GrantPollKind
    decisions*: seq[OfferedLease] ## valid when ``kind == grantPollFrame``.
    writeDeferred*: bool
      ## ``kind == grantPollTimeout`` only: this attempt had to send a new
      ## GrantNext and could not write ANY of it within the bound -- the
      ## daemon was not draining its socket. Nothing was sent, the stream is
      ## intact, and no request is parked, so the next attempt sends one.
      ## It is reported as a timeout and not raised because to the caller it
      ## is the same thing: a daemon that did not answer within the bound,
      ## which the caller's liveness probe and silence deadline already
      ## judge. Raising failed the work that was waiting for the grant on
      ## the first slow moment of a loaded host, though nothing was lost.

proc pollNextGrantBounded*(session: var RunQuotaSession;
                           timeoutMs: int): GrantPollFrame =
  ## Bounded variant of ``pollNextGrant`` used by long waits that must stay
  ## observable and must distinguish a *queued-but-alive* daemon from a
  ## *silent* one.
  ##
  ## A single GrantNext is kept outstanding across attempts: the first call
  ## sends one and parks its request id on the session; while the daemon
  ## stays silent each subsequent call re-reads that same request id with a
  ## fresh bounded window (no new GrantNext is sent, so a wedged daemon can
  ## never accumulate buffered late responses).  As soon as the daemon
  ## answers, the parked id is cleared and the next call issues a new
  ## GrantNext.
  ##
  ## ``timeoutMs <= 0`` falls back to a single blocking round-trip
  ## (equivalent to ``pollNextGrant``) so callers that want the legacy
  ## behaviour still work.
  ##
  ## The bound covers the write of a new GrantNext too. A write that runs
  ## out of it before sending anything is a timeout with ``writeDeferred``,
  ## not an error: the connection is intact and the next call sends the
  ## request. A write that runs out after part of the frame has broken the
  ## stream (the socket is shut down) and raises, like any other transport
  ## failure; so does a closed peer.
  if not session.active:
    session.client[].lastDiagnostic =
      diagnostic(diagInvalidArgument, "session is not active")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  if timeoutMs <= 0:
    return GrantPollFrame(kind: grantPollFrame,
        decisions: session.pollNextGrant())
  if session.pendingGrantRequestId == 0'u64:
    let msg = GrantNextMessage(sessionId: session.id)
    var sentId: uint64
    case session.client[].writeRequestFrame(rqGrantNext, encodeGrantNext(msg),
        sentId, timeoutMs)
    of frameWritten:
      session.pendingGrantRequestId = sentId
    of frameWriteTimedOutUnsent:
      # Nothing parked, nothing in flight: ``writeRequestFrame`` counts a
      # request only once it is written, so the next call simply sends it.
      return GrantPollFrame(kind: grantPollTimeout, writeDeferred: true)
    of frameWriteTimedOutPartial, frameWritePeerClosed:
      # The connection is lost. Say how: the detail is what tells a frame
      # cut off part-way from a write that sent nothing.
      let lost = session.client[].lastDiagnostic
      raise newException(RunQuotaClientError,
        if lost.detail.len > 0: lost.message & ": " & lost.detail
        else: lost.message)
  let requestId = session.pendingGrantRequestId
  # If the response was already buffered by an earlier read, take it now.
  if session.client[].responseBuffer.hasKey(requestId):
    let frame = session.client[].readResponse(requestId)
    session.pendingGrantRequestId = 0'u64
    return GrantPollFrame(kind: grantPollFrame,
      decisions: session.decodeDecisionBatch(frame))
  # Bounded read for THIS request id.  Buffer any other frames we see so a
  # later read can match them.  A read that returns no frame is reported as
  # a timeout, leaving the GrantNext outstanding.
  var frame: RqspFrame
  if not session.client[].connection.receiveFrame(frame, timeoutMs):
    # No complete frame within the window.  This is EITHER a clean timeout
    # (the daemon is alive but the candidate is still queued and it sent
    # nothing) OR a closed connection.  We do NOT decide that here: the
    # caller runs a ``daemonStatus`` liveness probe to disambiguate.  The
    # request id stays parked so we keep waiting on the same GrantNext.
    return GrantPollFrame(kind: grantPollTimeout)
  if frame.header.requestId != requestId:
    session.client[].keepUnmatchedFrame(frame)
    # We received *a* frame (liveness) but not the one we wanted; report it
    # as a timeout for this request so the caller resets its clock on the
    # next bounded read picking up the right id — but the parked id stays.
    return GrantPollFrame(kind: grantPollTimeout)
  session.client[].forgetInflight(requestId)
  session.pendingGrantRequestId = 0'u64
  if (frame.header.flags and FrameFlagError) != 0 or
      frame.header.messageKind == rqError:
    var errorMessage: ProtocolErrorMessage
    if decodeProtocolError(frame.payload, errorMessage):
      session.client[].lastDiagnostic = errorMessage.diagnostic
      raiseRefused(errorMessage.diagnostic)
    session.client[].lastDiagnostic =
      diagnostic(diagProtocol, "invalid RQSP error payload")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  GrantPollFrame(kind: grantPollFrame, decisions: session.decodeDecisionBatch(frame))

type
  QueuedWaitHook* = proc (queuedMillis: int64) {.closure.}
    ## Called by the `...Waiting` requests after each poll while the request
    ## stays queued, with how long it has been queued. A caller that talks
    ## to a person (a terminal) uses it to say the command is waiting for a
    ## lease rather than hung; it must not touch the session.

  QueuedReasonHook* = proc (queuedMillis: int64; reason: Diagnostic) {.closure.}
    ## Called by the `...Waiting` requests after each poll while the request
    ## stays queued, with how long it has been queued and the daemon's
    ## current reason for the wait: the queued decision's diagnostic, then
    ## what the `explain` inspection of the session shows, asked again at
    ## most every `reasonRefreshMillis` (`refreshQueuedReason`). In a session
    ## with so many leases that the answer passes `MaxReasonAnswerBytes`, the
    ## reason stays the last one known. The hook must not touch the session.

proc inspectionJson*(client: var RunQuotaClient; subject: string;
                     sessionId = sessionId(0);
                     keepBytes = high(int)): string =
  ## The daemon's answer as JSON text. A daemon at `InspectionPartsMinor` or
  ## above sends a long one in parts, which are joined here. Of an answer
  ## longer than `keepBytes` only the beginning is kept (`keepPart`).
  let msg = InspectionRequestMessage(subject: subject, sessionId: sessionId,
    acceptsParts: client.capabilities.protocolMinor >= InspectionPartsMinor)
  let requestId = client.requestFrame(rqInspectionRequest,
      encodeInspectionRequest(msg))
  # The parts are read one after another with nothing between them, so none
  # can be kept for another reader (`keepUnmatchedFrame`).
  while true:
    let frame = client.readResponse(requestId)
    if frame.header.messageKind != rqInspectionResponse:
      client.lastDiagnostic = diagnostic(diagProtocol, "daemon did not answer with inspection data")
      raise newException(RunQuotaClientError, client.lastDiagnostic.message)
    var response: InspectionResponseMessage
    if not decodeInspectionResponse(frame.payload, response) or
        response.inParts != msg.acceptsParts:
      client.lastDiagnostic = diagnostic(diagProtocol, "invalid InspectionResponse payload")
      raise newException(RunQuotaClientError, client.lastDiagnostic.message)
    result.keepPart(response.json, keepBytes)
    if not response.more:
      break

proc queuedMillisSince(start: MonoTime): int64 =
  inMilliseconds(getMonoTime() - start)

proc refreshQueuedReason(session: var RunQuotaSession; leaseId: uint64;
                         reason: var Diagnostic) =
  ## Asks the daemon why lease `leaseId` still waits, between polls, when no
  ## request of this session is outstanding. An inquiry that fails or is
  ## not answered with the lease keeps `reason`: the reason is information,
  ## and the wait is not ended for want of it. A connection broken by the
  ## inquiry is reported by the next poll, as it would have been anyway.
  try:
    let answer = session.client[].inspectionJson("explain", session.id,
      keepBytes = MaxReasonAnswerBytes)
    let current = queuedReasonFrom(answer, leaseId)
    if current.isSome:
      reason = current.get()
  except CatchableError:
    discard

proc requestLeaseWaiting*(session: var RunQuotaSession; request: ResourceRequest;
                          pollMillis = 50; maxPolls = 0;
                          cancelled: proc (): bool {.nimcall, gcsafe.} = nil;
                          whileQueued: QueuedWaitHook = nil;
                          whyQueued: QueuedReasonHook = nil;
                          reasonRefreshMillis = 2000): RunQuotaLease =
  ## Offers `request` and waits for its grant, polling every `pollMillis`.
  ## `cancelled`, when given, is asked before each poll: once it answers
  ## true the wait stops with `RunQuotaClientError` and the request is left
  ## queued for the daemon to drop when this connection closes (the caller
  ## closes it). A caller whose reason to wait can disappear -- the nix
  ## build hook's holder, whose hook went away -- uses it so a queued
  ## request does not outlive that reason until it is granted.
  ## `whileQueued`, when given, is called after each poll while the request
  ## stays queued (see `QueuedWaitHook`). `whyQueued`, when given, is called
  ## at the same moments with the daemon's reason for the wait (see
  ## `QueuedReasonHook`).
  if not session.active:
    session.client[].lastDiagnostic = diagnostic(diagInvalidArgument, "session is not active")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  let candidateId = session.client[].nextRequestId + 1'u64
  let requestId = session.sendCandidateOffer([toCandidate(candidateId, request)])
  let decisions = session.receiveCandidateDecisions(requestId)
  var queued = false
  var queuedLeaseId = 0'u64
  var reason: Diagnostic
  for decision in decisions:
    if decision.clientCandidateId == candidateId:
      if not decision.lease.active:
        session.client[].lastDiagnostic = decision.diagnostic
        raise newException(RunQuotaClientError, decision.diagnostic.message)
      if decision.queued:
        queued = true
        queuedLeaseId = decision.lease.id.value
        reason = decision.diagnostic
        break
      return decision.lease
  if not queued:
    session.client[].lastDiagnostic = diagnostic(diagProtocol, "daemon omitted lease decision")
    raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)
  let queuedAt = getMonoTime()
  # The queued decision's own reason is current: the first inquiry is due
  # one refresh interval later.
  var reasonAskedAt = queuedAt
  var polls = 0
  while maxPolls <= 0 or polls < maxPolls:
    if cancelled != nil and cancelled():
      session.client[].lastDiagnostic = diagnostic(diagDenied,
        "the wait for a lease grant was cancelled")
      raise newException(RunQuotaClientError,
        session.client[].lastDiagnostic.message)
    if polls > 0 and not whileQueued.isNil:
      whileQueued(queuedMillisSince(queuedAt))
    if polls > 0 and not whyQueued.isNil:
      if inMilliseconds(getMonoTime() - reasonAskedAt) >= reasonRefreshMillis:
        session.refreshQueuedReason(queuedLeaseId, reason)
        reasonAskedAt = getMonoTime()
      whyQueued(queuedMillisSince(queuedAt), reason)
    let grants = session.pollNextGrant()
    for grant in grants:
      if grant.clientCandidateId == candidateId and not grant.queued:
        # A DENIAL IS NOT A GRANT. A queued lease is denied on a later poll
        # when a host-configuration reload shrank the budget below it
        # (`reloadHostConfig` in `runquota_daemon`); returning its inactive
        # lease here would hand the caller a lease it was never granted.
        if not grant.lease.active:
          session.client[].lastDiagnostic = grant.diagnostic
          raise newException(RunQuotaClientError, grant.diagnostic.message)
        return grant.lease
    inc polls
    sleep(pollMillis)
  session.client[].lastDiagnostic = diagnostic(diagDenied, "timed out waiting for lease grant")
  raise newException(RunQuotaClientError, session.client[].lastDiagnostic.message)

# ---------------------------------------------------------------------------
# Negotiated widths: resizing a running lease
# ---------------------------------------------------------------------------

proc resizeExchange(lease: var RunQuotaLease; kind: RqspMessageKind;
                    payload: string): LeaseResizeMessage =
  let session = lease.session
  let requestId = session.client[].requestFrame(kind, payload)
  let frame = session.client[].readResponse(requestId)
  if frame.header.messageKind != rqLeaseResize or
      not decodeLeaseResize(frame.payload, result) or
      result.leaseId.value != lease.id.value:
    session.client[].lastDiagnostic = diagnostic(diagProtocol,
      "daemon did not answer with LeaseResize")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)

proc checkResizable(lease: RunQuotaLease) =
  if lease.session.isNil or not lease.active:
    # THE DIAGNOSTIC IS SET HERE TOO, not only the exception: a caller that
    # maps a failure by `lastDiagnostic` (the C ABI) would otherwise read
    # whatever an earlier call left there.
    if not lease.session.isNil:
      lease.session.client[].lastDiagnostic = diagnostic(diagInvalidArgument,
        "lease is not active")
    raise newException(RunQuotaClientError, "lease is not active")
  if not lease.session.client[].supportsNegotiatedWidths():
    lease.session.client[].lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "daemon (protocol minor " &
      $lease.session.client[].capabilities.protocolMinor &
      ") predates negotiated widths")
    raise newException(RunQuotaClientError,
      lease.session.client[].lastDiagnostic.message)

proc reportResized*(lease: var RunQuotaLease;
                    current: MilliCpu): LeaseResizeMessage =
  ## Tell the daemon the width this lease's jobserver holds now (tokens in
  ## circulation plus the implicit one) and learn the target in force. A
  ## resizable client calls it periodically while its command runs: RQSP is
  ## request and response, so this is how a target set in an admission pass
  ## reaches it. The daemon charges max(target, current).
  lease.checkResizable()
  lease.resizeExchange(rqLeaseResized, encodeLeaseResized(LeaseResizedMessage(
    sessionId: lease.session.id, leaseId: lease.id,
    cpuCurrentMilli: current.value)))

proc requestGrow*(lease: var RunQuotaLease;
                  wanted: MilliCpu): LeaseResizeMessage =
  ## Ask that the lease grow towards ``wanted`` (clamped to its range) when
  ## admission finds free CPU for it. Answers with the target in force now;
  ## the growth itself arrives in a later ``reportResized`` answer.
  lease.checkResizable()
  lease.resizeExchange(rqLeaseGrowRequest,
    encodeLeaseGrowRequest(LeaseGrowRequestMessage(
      sessionId: lease.session.id, leaseId: lease.id,
      cpuWantedMilli: wanted.value)))

proc checkClientNarrowing(lease: RunQuotaLease) =
  lease.checkResizable()
  if not lease.session.client[].supportsClientNarrowing():
    lease.session.client[].lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "daemon (protocol minor " &
      $lease.session.client[].capabilities.protocolMinor &
      ") predates client-initiated narrowing; the lease keeps its target " &
      "until the daemon narrows it")
    raise newException(RunQuotaClientError,
      lease.session.client[].lastDiagnostic.message)

proc narrowTo*(lease: var RunQuotaLease;
               target: MilliCpu): LeaseResizeMessage =
  ## Give width back: lower this resizable lease's target to ``target``
  ## (the daemon clamps it up to the lease's minimum and to what its
  ## sub-leases hold). The charge follows as the jobserver's tokens come
  ## back -- keep calling ``reportResized`` -- and the floor (the width the
  ## daemon never narrows the lease below) comes down to the new target if
  ## it was higher; it never rises: growing again is ``requestGrow``, and
  ## what that gains is lent. A target at or above the one in force leaves
  ## the target and the floor as they are, and caps the width the daemon
  ## widens the lease to. Answers with the target in force.
  lease.checkClientNarrowing()
  lease.resizeExchange(rqLeaseNarrow, encodeLeaseNarrow(LeaseNarrowMessage(
    sessionId: lease.session.id, leaseId: lease.id,
    cpuTargetMilli: target.value)))

proc declarePlan*(lease: var RunQuotaLease;
                  phases: openArray[LeasePlanPhase]): LeaseResizeMessage =
  ## State the width this resizable lease plans to use from now on, phase by
  ## phase (an ``expectedMillis`` of 0 runs to the end). Advice to the
  ## daemon's predictive admission only: it moves nothing, and the holder
  ## moves its target at each phase boundary with ``narrowTo`` or
  ## ``requestGrow``. Replaces any earlier plan. At most
  ## ``MaxLeasePlanPhases`` phases; more is refused here, before anything is
  ## sent.
  lease.checkClientNarrowing()
  if phases.len > MaxLeasePlanPhases:
    lease.session.client[].lastDiagnostic = diagnostic(diagInvalidArgument,
      "a plan holds at most " & $MaxLeasePlanPhases & " phases, got " &
      $phases.len)
    raise newException(RunQuotaClientError,
      lease.session.client[].lastDiagnostic.message)
  lease.resizeExchange(rqDeclareLeasePlan,
    encodeDeclareLeasePlan(DeclareLeasePlanMessage(
      sessionId: lease.session.id, leaseId: lease.id, phases: @phases)))

# ---------------------------------------------------------------------------
# Nested bridges: sub-leases of a parent lease
# ---------------------------------------------------------------------------

const ParentLeaseEnvVar* = "RUNQUOTA_PARENT_LEASE"
  ## Set by a supervising client for the process tree it launched, to the
  ## lease that tree runs under (`parentLeaseValue`). A client that finds it
  ## asks for a sub-lease of that lease instead of a host lease, rather than
  ## queueing on the host behind its own parent.

const ParentCpuMilliEnvVar* = "RUNQUOTA_PARENT_CPU_MILLI"
  ## Set beside `RUNQUOTA_PARENT_LEASE`, by the same supervising client, to
  ## the CPU (milli-CPU) that lease was granted. The parent's width is known
  ## only to the parent and the daemon, and the daemon refuses a sub-lease
  ## whose minimum exceeds it as one that can never be granted; a nested
  ## client clamps its minimum to this value instead
  ## (`clampMinToParent`). Without it the minimum is sent as asked.

const ParentMemoryBytesEnvVar* = "RUNQUOTA_PARENT_MEMORY_BYTES"
  ## Set beside `RUNQUOTA_PARENT_CPU_MILLI`, by the same supervising client,
  ## to the memory (bytes) that lease was granted; 0 for a lease that holds
  ## none of its own (a sub-lease asked for without `--mem`). The daemon
  ## refuses a sub-lease asking for more memory than its parent holds as one
  ## that can never be granted. A daemon at `FreeMemoryClampMinor` clamps a
  ## request marked clampable itself, to the parent's FREE memory, and the
  ## client does not read this. Against an older daemon a nested client asks
  ## for at most this value instead (`clampMemoryToParent`), and says so.
  ## Without it the memory is then sent as asked.
  ##
  ## WHY CLAMP RATHER THAN REFUSE. A lease's memory is what admission
  ## reserved for it, not a limit its tree is held to: memory caps are
  ## advisory. A plain `runquota run` declares a default nobody chose, so a
  ## build step inside it that declared more of its own was refused against
  ## a figure that limits nothing, while the host had already admitted the
  ## parent whose reservation the step runs in. This is the CPU minimum's
  ## clamp, applied to memory.

const BridgeLeaseEnvVar* = "RUNQUOTA_BRIDGE_LEASE"
  ## Set by a `runquota jobserver` bridge for its command, to the id of the
  ## bridge's own lease. Only a supervising client that joins the bridge
  ## (takes its width as the bridge's jobserver tokens) reads it, to report
  ## itself as a reporting-only sub-lease of that lease. It is deliberately
  ## not `RUNQUOTA_PARENT_LEASE`: the bridge has already handed its whole
  ## width out as tokens, so a sub-lease that took width from the bridge's
  ## lease would count the same slots twice.

type ParentLeaseRef* = object
  ## A lease named across a connection: its id and the daemon run it was
  ## granted under. Lease ids restart with every daemon run, so the id alone
  ## would name whatever lease of the NEXT run has the same number
  ## (the user book's "Running leases across a restart"). ``runId`` is 0
  ## when the reference names no run: it was written by a launcher older than
  ## `DaemonRunMinor`, or under a daemon below it. A daemon at that minor
  ## refuses such a reference with `invalid argument`.
  id*: LeaseId
  runId*: uint64

proc `$`*(parent: ParentLeaseRef): string =
  ## `<lease id>@<run id in 16 hex digits>`, or the bare decimal id for a
  ## reference that names no run: the spelling of the variable, and the
  ## spelling diagnostics use.
  if parent.runId == 0'u64: $parent.id.value
  else: $parent.id.value & "@" & toHex(parent.runId, 16).toLowerAscii()

proc parseParentLease*(text: string): Option[ParentLeaseRef] =
  ## A `RUNQUOTA_PARENT_LEASE` value: `<lease id>@<run id>` (16 hex digits),
  ## or a bare decimal lease id from a launcher that predates run
  ## identifiers. Anything else is none: the variable is a scheduling hint
  ## inherited through arbitrary process trees, and a malformed one must not
  ## make every client below it fail.
  ##
  ## THE NEW SPELLING IS NOT A DECIMAL NUMBER ON PURPOSE. A client older
  ## than run identifiers reads it as malformed, so as absent, and takes a
  ## host lease: it never names a lease of another run by its bare id.
  let value = text.strip()
  let at = value.find('@')
  let idText = if at < 0: value else: value[0 ..< at]
  if idText.len == 0 or idText.len > 20:
    return none(ParentLeaseRef)
  for ch in idText:
    if ch notin {'0' .. '9'}:
      return none(ParentLeaseRef)
  var parsed: ParentLeaseRef
  try:
    let id = parseBiggestUInt(idText)
    if id == 0'u64: return none(ParentLeaseRef)
    parsed.id = leaseId(uint64(id))
  except ValueError:
    return none(ParentLeaseRef)
  if at >= 0:
    let runText = value[at + 1 .. ^1]
    if runText.len != 16:
      return none(ParentLeaseRef)
    for ch in runText:
      if ch notin HexDigits:
        return none(ParentLeaseRef)
    try:
      parsed.runId = uint64(fromHex[BiggestUInt](runText))
    except ValueError:
      return none(ParentLeaseRef)
    if parsed.runId == 0'u64:
      return none(ParentLeaseRef)
  some(parsed)

proc parentLeaseFromEnvironment*(): Option[ParentLeaseRef] =
  ## The parent lease named by `RUNQUOTA_PARENT_LEASE`, or none
  ## (`parseParentLease`).
  parseParentLease(getEnv(ParentLeaseEnvVar))

proc parentLeaseReference*(lease: RunQuotaLease): ParentLeaseRef =
  ## The reference to `lease` that a tree launched under it inherits: its id
  ## and the run of the daemon that granted it.
  ParentLeaseRef(id: lease.id, runId: lease.session[].client[].daemonRunId)

proc parentLeaseValue*(lease: RunQuotaLease): string =
  ## `RUNQUOTA_PARENT_LEASE`'s value for a tree launched under `lease`.
  $lease.parentLeaseReference()

proc parentCpuMilliFromEnvironment*(): Option[uint32] =
  ## The parent's granted CPU named by `RUNQUOTA_PARENT_CPU_MILLI`, or none
  ## (absent, malformed or zero): a hint, so a bad value is ignored, never
  ## fatal.
  let text = getEnv(ParentCpuMilliEnvVar).strip()
  if text.len == 0 or text.len > 10 or not text.allCharsInSet({'0' .. '9'}):
    return none(uint32)
  try:
    let value = parseBiggestUInt(text)
    if value == 0'u64 or value > uint64(high(uint32)): none(uint32)
    else: some(uint32(value))
  except ValueError:
    none(uint32)

proc clampMinToParent*(minMilli: uint32): uint32 =
  ## A sub-lease's minimum, clamped to the parent's granted CPU when the
  ## supervisor that set `RUNQUOTA_PARENT_LEASE` also said what that was
  ## (`RUNQUOTA_PARENT_CPU_MILLI`); unchanged otherwise.
  let parentCpu = parentCpuMilliFromEnvironment()
  if parentCpu.isSome: min(minMilli, parentCpu.get()) else: minMilli

proc parseParentMemoryBytes*(text: string): Option[uint64] =
  ## A `RUNQUOTA_PARENT_MEMORY_BYTES` value: a decimal byte count, 0
  ## included (a parent that holds no memory of its own), or none when it
  ## is absent or malformed. A hint, so a bad value is ignored, never fatal,
  ## and the request is then sent as asked.
  let value = text.strip()
  if value.len == 0 or value.len > 20 or not value.allCharsInSet({'0' .. '9'}):
    return none(uint64)
  try:
    some(uint64(parseBiggestUInt(value)))
  except ValueError:
    none(uint64)

proc parentMemoryBytesFromEnvironment*(): Option[uint64] =
  ## The parent's granted memory named by `RUNQUOTA_PARENT_MEMORY_BYTES`
  ## (`parseParentMemoryBytes`).
  parseParentMemoryBytes(getEnv(ParentMemoryBytesEnvVar))

type MemoryClamp* = object
  ## What a nested client asks for as its sub-lease's memory
  ## (`clampMemoryToParent`, `subLeaseMemory`).
  requested*: uint64
    ## What its caller asked for.
  bytes*: uint64
    ## What it asks the daemon for.
  clamped*: bool
    ## Whether `bytes` is below `requested` because the parent holds less
    ## (the client's own clamp, to the parent's total memory).
  clampable*: bool
    ## Whether the request is marked for the DAEMON to clamp to the
    ## parent's free memory (`FreeMemoryClampMinor`); `bytes` is then
    ## `requested`, and the grant says what was given.

proc clampMemoryTo*(requested: uint64; parentBytes: Option[uint64]):
    MemoryClamp =
  ## `requested`, lowered to `parentBytes` when that is known and smaller.
  ## A request of 0 (no memory of its own, as every reporting-only
  ## sub-lease asks) is never changed.
  result = MemoryClamp(requested: requested, bytes: requested)
  if parentBytes.isSome and requested > parentBytes.get():
    result.bytes = parentBytes.get()
    result.clamped = true

proc clampMemoryToParent*(requested: uint64): MemoryClamp =
  ## A sub-lease's memory, clamped to the parent's granted memory when the
  ## supervisor that set `RUNQUOTA_PARENT_LEASE` also said what that was
  ## (`RUNQUOTA_PARENT_MEMORY_BYTES`); unchanged otherwise.
  clampMemoryTo(requested, parentMemoryBytesFromEnvironment())

proc memoryClampNotice*(clamp: MemoryClamp; granted: uint64;
                        parentText: string): string =
  ## The one line a clamping client prints (after its own name and ": ")
  ## once its sub-lease is GRANTED, naming the memory `granted`; "" when it
  ## was given what it asked for. `parentText` names the parent lease
  ## (`$ParentLeaseRef`). Printed only after the grant: a parent the daemon
  ## refuses as unusable sends the client to a host lease with the memory
  ## asked for, and a notice printed before would then be false.
  if granted >= clamp.requested:
    return ""
  "--mem " & formatBinaryBytes(clamp.requested) & " is more than parent " &
    "lease " & parentText &
    (if clamp.clampable: " has free"
      else: " holds (" & formatBinaryBytes(clamp.bytes) & ")") &
    "; granted " & formatBinaryBytes(granted)

proc bridgeLeaseFromEnvironment*(): Option[ParentLeaseRef] =
  ## The bridge lease named by `RUNQUOTA_BRIDGE_LEASE`, or none (absent or
  ## malformed). Spelled as `RUNQUOTA_PARENT_LEASE` is (`parseParentLease`):
  ## the bridge's lease id and the daemon run that granted it.
  parseParentLease(getEnv(BridgeLeaseEnvVar))

proc supportsSubLeases*(client: RunQuotaClient): bool =
  ## Whether the daemon understands `RequestSubLease`. Below
  ## `SubLeaseMinor` a client takes a host lease instead.
  client.capabilities.protocolMinor >= SubLeaseMinor

proc supportsFreeMemoryClamp*(client: RunQuotaClient): bool =
  ## Whether the daemon clamps a sub-lease's memory marked clampable to the
  ## parent's free memory (`FreeMemoryClampMinor`). Below it the mark is
  ## never sent: an older daemon refuses the trailing flags word.
  client.capabilities.protocolMinor >= FreeMemoryClampMinor

proc subLeaseMemory*(client: RunQuotaClient; requested: uint64): MemoryClamp =
  ## What a supervising client asks for as a sub-lease's memory when its
  ## caller asked for `requested`. A daemon at `FreeMemoryClampMinor` is
  ## sent `requested` marked clampable, and grants at most what the parent
  ## has FREE, 0 included, so the child never queues on memory: the parent's
  ## other sub-leases are known only to the daemon. An older daemon is sent
  ## `requested` clamped to the parent's total memory by the client itself
  ## (`clampMemoryToParent`). A request of 0 is sent as 0, unmarked.
  ##
  ## WHY THE FREE MEMORY. Memory caps are advisory, and a plain `runquota
  ## run` declares 128 MiB that nobody chose; clamped to the parent's whole
  ## memory, every child of it held all of it, and siblings ran one at a
  ## time.
  if requested > 0'u64 and client.supportsFreeMemoryClamp():
    MemoryClamp(requested: requested, bytes: requested, clampable: true)
  else:
    clampMemoryToParent(requested)

proc subLeaseUpgradeRefusal*(client: RunQuotaClient;
                             parent: ParentLeaseRef): string =
  ## What a supervising client says when it was started under `parent` and
  ## its daemon predates sub-leases (`supportsSubLeases` is false). It exits
  ## 1 then rather than take a host lease: that lease would queue behind the
  ## reservation its own ancestor holds, for ever when the ancestor holds
  ## the whole budget. Names the daemon's minor and the remedy; the caller
  ## prefixes its own name.
  "the daemon speaks protocol minor " & $client.capabilities.protocolMinor &
    ", which predates sub-leases, so " & ParentLeaseEnvVar & "=" & $parent &
    " cannot be used, and a host lease would wait behind the reservation " &
    "that parent already holds; upgrade runquotad to protocol minor " &
    $SubLeaseMinor & " or later"

proc offerSubLease*(session: var RunQuotaSession; parent: ParentLeaseRef;
                    clientCandidateId: uint64;
                    label, commandStatsId: string;
                    cpuMin, cpuPreferred: MilliCpu;
                    memory: Bytes;
                    memoryClampable = false;
                    memorySized = false): seq[OfferedLease] =
  ## Ask for a sub-lease of `parent` with a CPU range WITHOUT waiting: the
  ## daemon's decision batch as it answers, which holds one decision for
  ## `clientCandidateId` -- granted, queued or denied -- exactly as
  ## `offerCandidates` answers a host lease. A queued sub-lease is delivered
  ## later by `pollNextGrant` under the same candidate id, and a denial
  ## decided later (the parent ended) the same way. For a scheduler that
  ## keeps many requests outstanding and must not block on one; a caller
  ## that has nothing else to do uses `requestSubLeaseWaiting`.
  ##
  ## Raises `RunQuotaClientError` with `lastDiagnostic` set when the daemon
  ## refuses the request outright: `diagInvalidArgument` means the PARENT is
  ## unusable (unknown, ended, or another owner's) and the caller may fall
  ## back to a host lease; `diagUnsupportedVersion` that the daemon predates
  ## sub-leases.
  ##
  ## `memoryClampable` asks the daemon to clamp `memory` to the parent's
  ## free memory instead of queueing or denying it (`subLeaseMemory`). It
  ## is sent only to a daemon at `FreeMemoryClampMinor` or above; to an
  ## older one the request goes unmarked.
  ##
  ## `memorySized` is a build engine's request: `memory` is what the action
  ## declares (0 for nothing), and the daemon holds the larger of it and
  ## the command's learned figure against the parent, up to all of the
  ## parent's memory, when the parent's own memory is a figure somebody
  ## chose (`SubLeaseSizedBit`). When the figure is above the parent's
  ## memory, the decision's diagnostic says so, with a grant as well. To a
  ## daemon below `SizedSubLeaseMinor` the request goes with 0 bytes. It
  ## cannot be combined with `memoryClampable`.
  if memorySized and memoryClampable:
    session.client[].lastDiagnostic = diagnostic(diagInvalidArgument,
      "a sub-lease's memory cannot be both sized and clampable")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  let sized = memorySized and session.client[].supportsSizedSubLeases()
  if not session.active:
    session.client[].lastDiagnostic = diagnostic(diagInvalidArgument,
      "session is not active")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  if not session.client[].supportsSubLeases():
    session.client[].lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "daemon (protocol minor " &
      $session.client[].capabilities.protocolMinor &
      ") predates sub-leases")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  let msg = RequestSubLeaseMessage(
    sessionId: session.id,
    parentLeaseId: parent.id,
    # The run the parent was granted under, to a daemon that reads it. One
      # below `DaemonRunMinor` knows no runs and refuses trailing bytes.
    parentRunId: parent.runId,
    sendParentRunId:
      session.client[].capabilities.protocolMinor >= DaemonRunMinor,
    clientCandidateId: clientCandidateId,
    label: label,
    commandStatsId: commandStatsId,
    cpuMinMilli: cpuMin.value,
    cpuPreferredMilli: cpuPreferred.value,
    memoryBytes: if memorySized and not sized: 0'u64 else: memory.value,
    memorySized: sized,
    memoryClampable: memoryClampable and
      session.client[].supportsFreeMemoryClamp())
  let requestId = session.client[].requestFrame(rqRequestSubLease,
    encodeRequestSubLease(msg))
  session.decodeDecisionBatch(session.client[].readResponse(requestId))

proc requestSubLeaseWaiting*(session: var RunQuotaSession;
                             parent: ParentLeaseRef;
                             label, commandStatsId: string;
                             cpuMin, cpuPreferred: MilliCpu;
                             memory: Bytes;
                             pollMillis = 50; maxPolls = 0;
                             whileQueued: QueuedWaitHook = nil;
                             memoryClampable = false;
                             memorySized = false;
                             whyQueued: QueuedReasonHook = nil;
                             reasonRefreshMillis = 2000): RunQuotaLease =
  ## Ask for a sub-lease of `parent` with a CPU range, waiting while the
  ## parent's other sub-leases hold what it needs. The grant's
  ## `resources.cpu` is the width the daemon fitted into the range.
  ##
  ## On refusal raises `RunQuotaClientError` with `lastDiagnostic` set:
  ## `diagInvalidArgument` means the PARENT is unusable (unknown, ended, or
  ## another owner's) and the caller may fall back to a host lease;
  ## `diagDenied` means the request can never fit the parent.
  let candidateId = session.client[].nextRequestId + 1'u64
  let decisions = session.offerSubLease(parent, candidateId, label,
    commandStatsId, cpuMin, cpuPreferred, memory, memoryClampable,
    memorySized)
  var queued = false
  var queuedLeaseId = 0'u64
  var reason: Diagnostic
  for decision in decisions:
    if decision.clientCandidateId == candidateId:
      if not decision.lease.active:
        session.client[].lastDiagnostic = decision.diagnostic
        raise newException(RunQuotaClientError, decision.diagnostic.message)
      if decision.queued:
        queued = true
        queuedLeaseId = decision.lease.id.value
        reason = decision.diagnostic
        break
      return decision.lease
  if not queued:
    session.client[].lastDiagnostic = diagnostic(diagProtocol,
      "daemon omitted the sub-lease decision")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  let queuedAt = getMonoTime()
  # The queued decision's own reason is current: the first inquiry is due
  # one refresh interval later.
  var reasonAskedAt = queuedAt
  var polls = 0
  while maxPolls <= 0 or polls < maxPolls:
    if polls > 0 and not whileQueued.isNil:
      whileQueued(queuedMillisSince(queuedAt))
    if polls > 0 and not whyQueued.isNil:
      if inMilliseconds(getMonoTime() - reasonAskedAt) >= reasonRefreshMillis:
        session.refreshQueuedReason(queuedLeaseId, reason)
        reasonAskedAt = getMonoTime()
      whyQueued(queuedMillisSince(queuedAt), reason)
    for grant in session.pollNextGrant():
      if grant.clientCandidateId == candidateId and not grant.queued:
        # A later denial (the parent ended while this waited) arrives here
        # as an inactive decision, never as a grant.
        if not grant.lease.active:
          session.client[].lastDiagnostic = grant.diagnostic
          raise newException(RunQuotaClientError, grant.diagnostic.message)
        return grant.lease
    inc polls
    sleep(pollMillis)
  session.client[].lastDiagnostic = diagnostic(diagDenied,
    "timed out waiting for sub-lease grant")
  raise newException(RunQuotaClientError,
    session.client[].lastDiagnostic.message)

const
  ReportingSubLeaseCpuMilli* = 1'u32
    ## What a reporting-only sub-lease asks for: what it uses of its parent,
    ## which is nothing. One thousandth of a slot, the smallest range the
    ## daemon accepts (`0 < minimum`). Its work runs on width that is
    ## already accounted for elsewhere (a jobserver token, a parent's
    ## implicit slot); the sub-lease exists only so the run is recorded.
  ReportingSubLeaseMemoryBytes* = 0'u64
    ## The memory a reporting-only sub-lease asks for: none, so it runs
    ## inside the parent's reservation. It was 4 KiB, which a parent holding
    ## no memory of its own can never hold: a bridge that is itself a
    ## sub-lease (a CI step's lease, a bridge under it) had every report
    ## denied.
  ReportingSubLeaseWaitMillis* = 2000
    ## How long a reporting-only sub-lease may queue before it is abandoned
    ## and the work runs unreported. The work must never wait on its own
    ## record.

proc requestReportingSubLease*(session: var RunQuotaSession;
                               parent: ParentLeaseRef;
                               label, commandStatsId: string): RunQuotaLease =
  ## A REPORTING-ONLY sub-lease of `parent`: one that reserves nothing
  ## (`ReportingSubLeaseCpuMilli`, `ReportingSubLeaseMemoryBytes`) and exists
  ## so that the work is started, finished with its totals and recorded
  ## under `commandStatsId` like any lease. Being a sub-lease, it takes
  ## nothing from the host ledger.
  ##
  ## Abandoned when not granted within `ReportingSubLeaseWaitMillis`. Raises
  ## `RunQuotaClientError` on a refusal, a denial or that timeout; the caller
  ## then runs its work unreported, never on a host lease. A request
  ## abandoned while queued stays queued in the session (which then refuses
  ## `CloseSession`); closing the CONNECTION withdraws it, so a caller that
  ## gives up closes the client.
  const pollMillis = 50
  session.requestSubLeaseWaiting(parent, label, commandStatsId,
    milliCpu(ReportingSubLeaseCpuMilli), milliCpu(ReportingSubLeaseCpuMilli),
    bytes(ReportingSubLeaseMemoryBytes), pollMillis = pollMillis,
    maxPolls = max(1, ReportingSubLeaseWaitMillis div pollMillis))

# ---------------------------------------------------------------------------
# Virtual machines (`VirtualMachinesMinor`)
# ---------------------------------------------------------------------------

proc supportsVirtualMachines*(client: RunQuotaClient): bool =
  ## Whether the daemon understands `RegisterVirtualMachine` and the host
  ## link.
  client.capabilities.protocolMinor >= VirtualMachinesMinor

proc registerVirtualMachineWaiting*(session: var RunQuotaSession;
    name, label: string; resources: ResourceVector;
    pollMillis = 50; maxPolls = 0): RunQuotaLease =
  ## Register a VM of `resources`' shape (CPU = its vCPUs, memory = its RAM,
  ## on `resources.machineId`) and wait until the host grants it. The lease
  ## holds the VM's memory for as long as it lives, and its CPU charge is
  ## the daemon's to move (full shape until the VM's guest daemon links).
  ## Raises `RunQuotaClientError` with `lastDiagnostic` set on refusal.
  if not session.active:
    session.client[].lastDiagnostic = diagnostic(diagInvalidArgument,
      "session is not active")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  if not session.client[].supportsVirtualMachines():
    session.client[].lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "daemon (protocol minor " &
      $session.client[].capabilities.protocolMinor &
      ") predates virtual machine registration")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  let candidateId = session.client[].nextRequestId + 1'u64
  let requestId = session.client[].requestFrame(rqRegisterVirtualMachine,
    encodeRegisterVirtualMachine(RegisterVirtualMachineMessage(
      sessionId: session.id, clientCandidateId: candidateId, name: name,
      label: label, resources: resources)))
  var queued = false
  for decision in session.decodeDecisionBatch(
      session.client[].readResponse(requestId)):
    if decision.clientCandidateId == candidateId:
      if not decision.lease.active:
        session.client[].lastDiagnostic = decision.diagnostic
        raise newException(RunQuotaClientError, decision.diagnostic.message)
      if not decision.queued:
        return decision.lease
      queued = true
  if not queued:
    session.client[].lastDiagnostic = diagnostic(diagProtocol,
      "daemon omitted the registration decision")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  var polls = 0
  while maxPolls <= 0 or polls < maxPolls:
    for grant in session.pollNextGrant():
      if grant.clientCandidateId == candidateId and not grant.queued:
        if not grant.lease.active:
          session.client[].lastDiagnostic = grant.diagnostic
          raise newException(RunQuotaClientError, grant.diagnostic.message)
        return grant.lease
    inc polls
    sleep(pollMillis)
  session.client[].lastDiagnostic = diagnostic(diagDenied,
    "timed out waiting for the virtual machine's registration")
  raise newException(RunQuotaClientError,
    session.client[].lastDiagnostic.message)

proc markVirtualMachineStarted*(lease: var RunQuotaLease; processId: uint64;
                                linkKind = vmLinkNone; vsockCid = 0'u32) =
  ## The registered VM runs as host process `processId`; its guest daemon
  ## will link from `vsockCid`. Moves the lease to running, with the VM
  ## process as the child the daemon watches.
  let msg = VirtualMachineStartedMessage(sessionId: lease.session[].id,
    leaseId: lease.id, processId: processId, linkKind: linkKind,
    vsockCid: vsockCid)
  let requestId = lease.session[].client[].requestFrame(
    rqVirtualMachineStarted, encodeVirtualMachineStarted(msg))
  let frame = lease.session[].client[].readResponse(requestId)
  var ack: VirtualMachineStartedAckMessage
  if frame.header.messageKind != rqVirtualMachineStartedAck or
      not decodeVirtualMachineStartedAck(frame.payload, ack) or
      ack.leaseId.value != lease.id.value:
    lease.session[].client[].lastDiagnostic = diagnostic(diagProtocol,
      "daemon did not acknowledge VirtualMachineStarted")
    raise newException(RunQuotaClientError,
      lease.session[].client[].lastDiagnostic.message)
  lease.state = leaseClientRunning

# ---------------------------------------------------------------------------
# Domain extensions: the write path
# ---------------------------------------------------------------------------

proc declareExtension*(session: var RunQuotaSession;
                       extensionId, owner: string; schemaVersion: int64;
                       steps: openArray[LadderStep]): string =
  ## Register an extension, returning "" on acceptance and the daemon's
  ## outcome name on refusal.
  ##
  ## THE LADDER IS DATA. A product declares its table's steps as
  ## operations (create the table, add a column, create an index;
  ## `runquota_ladder`) and never writes SQL. A daemon at
  ## `ExtensionSchemaMinor` or above receives the steps and composes
  ## the DDL itself. An older daemon still runs SQL text, so it is sent the
  ## DDL this library's copy of RunQuota's composer renders from the same
  ## steps, which is RunQuota's composition and not text the product wrote.
  ## A ladder that breaks a rule of the data form is refused here, as
  ## ``refused-format``, before anything is sent.
  ##
  ## A RELEASE (`releaseColumn`) composes no DDL: the mark is data the
  ## daemon records with the ladder, which a daemon below
  ## `LadderReleaseMinor` can neither read nor record. A ladder whose steps
  ## up to the version release a column is therefore refused here against
  ## such a daemon, as ``refused-unstorable-version``, and nothing is sent;
  ## a product that must run there declares the version before the release.
  ##
  ## OVER THE SOCKET, for the same reason ``queryStats`` is: this library
  ## does not link the observation store and must not. A product owns its
  ## extension's schema; RunQuota owns where and how it is stored, and the
  ## only place those two meet is here.
  ##
  ## REQUEST/RESPONSE, unlike a row. This is not an observation: it
  ## happens once per client, and its answer decides whether any row may be
  ## sent at all. Making it one-way would leave a client writing rows into
  ## a table that was refused, and finding out never.
  let version = int(max(0'i64, schemaVersion))
  # REFUSED HERE IN THE STORE'S OWN ORDER, with its own outcomes, so a
  # client cannot tell a local refusal from the daemon's: an id that breaks
  # the name rule, then a version the ladder cannot reach, then a ladder
  # that breaks a rule of the data form.
  if not isExtensionIdentifier(extensionId):
    return "refused-identifier"
  if version < 1 or version > steps.len:
    return "refused-unstorable-version"
  if ladderRefusal(extensionId, steps, version).len > 0:
    return "refused-format"
  let daemonMinor = session.client[].capabilities.protocolMinor
  if hasRunTable(steps, version) and daemonMinor < RunExtensionMinor:
    # A RUN-KEYED TABLE IS NOTHING AN OLDER DAEMON CAN STORE: it would
    # refuse kind 5, and the DDL composed for it names no execution, which
    # an older store's shape gate refuses. Nothing is sent.
    session.client[].lastDiagnostic = diagnostic(diagProtocol,
      "the ladder creates a run-keyed table, which the daemon's protocol " &
      "minor " & $daemonMinor & " predates (" & $RunExtensionMinor & ")")
    return "refused-unstorable-version"
  if hasReleases(steps, version) and daemonMinor < LadderReleaseMinor:
    session.client[].lastDiagnostic = diagnostic(diagProtocol,
      "the ladder releases a column, which the daemon's protocol minor " &
      $daemonMinor & " predates (" & $LadderReleaseMinor & ")")
    return "refused-unstorable-version"
  var msg = DeclareExtensionMessage(
    sessionId: session.id,
    extensionId: extensionId,
    owner: owner,
    schemaVersion: uint32(version))
  if daemonMinor >= ExtensionSchemaMinor:
    # Only the steps the version reaches: a later step is not part of this
    # declaration, and one past a wire bound would make it undecodable.
    msg.declarative = true
    msg.steps = steps[0 ..< version]
  else:
    msg.migrations = composeSteps(extensionId, steps, 0, version)
  let requestId = session.client[].requestFrame(rqDeclareExtension,
    encodeDeclareExtension(msg))
  let frame = session.client[].readResponse(requestId)
  if frame.header.messageKind != rqExtensionDeclared:
    session.client[].lastDiagnostic = diagnostic(diagProtocol,
      "daemon did not answer the extension declaration")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  var declared: ExtensionDeclaredMessage
  if not decodeExtensionDeclared(frame.payload, declared):
    session.client[].lastDiagnostic = diagnostic(diagProtocol,
      "invalid ExtensionDeclared payload")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  if declared.accepted: "" else: declared.outcome

proc recordExtensionRow*(session: var RunQuotaSession; leaseId: uint64;
                         extensionId: string; schemaVersion: int64;
                         columns: openArray[string];
                         values: openArray[ExtensionCellWire]) =
  ## Attach one extension row to the execution the named lease produced.
  ##
  ## ONE BUFFERED WRITE AND NO ROUND TRIP, exactly like ``lease.observe``.
  ## Nothing is read back and no in-flight slot is consumed: §"Write Path"
  ## forbids an observation from introducing an additional round trip and
  ## recording one must never block the work being observed.
  ##
  ## SILENT ON A DEAD CONNECTION, deliberately. A failed send is a lost
  ## observation, and losing one is always preferable to perturbing the
  ## work being observed.
  var columnNames: seq[string] = @[]
  for name in columns:
    columnNames.add(name)
  var cells: seq[ExtensionCellWire] = @[]
  for cell in values:
    cells.add(cell)
  let msg = ExtensionRowMessage(
    sessionId: session.id,
    leaseId: leaseId(leaseId),
    extensionId: extensionId,
    schemaVersion: uint32(max(0'i64, schemaVersion)),
    columns: columnNames,
    values: cells)
  inc session.client[].nextRequestId
  let requestId = session.client[].nextRequestId
  try:
    session.client[].connection.sendFrame(
      encodeFrame(rqExtensionRow, FrameFlagRequest, requestId,
        encodeExtensionRow(msg)))
  except CatchableError:
    discard

proc supportsRunExtensions*(client: RunQuotaClient): bool =
  ## Whether the daemon understands run-keyed extensions
  ## (`RunExtensionMinor`).
  client.capabilities.protocolMinor >= RunExtensionMinor

proc recordRunExtensionRow*(session: var RunQuotaSession; rowIndex: uint32;
                            extensionId: string; schemaVersion: int64;
                            columns: openArray[string];
                            values: openArray[ExtensionCellWire]) =
  ## Attach one row of a RUN-KEYED extension to the run this session
  ## registered. ``rowIndex`` numbers the row within the run; with the run
  ## it is the row's key, so a second row with the same index is the same
  ## row and is ignored by the store.
  ##
  ## One buffered write and no round trip, silent on a dead connection,
  ## exactly like ``recordExtensionRow``. Sent to no daemon below
  ## `RunExtensionMinor`, which would not know the message.
  if session.client.isNil or not session.client[].supportsRunExtensions():
    return
  let msg = RunExtensionRowMessage(
    sessionId: session.id,
    rowIndex: rowIndex,
    extensionId: extensionId,
    schemaVersion: uint32(max(0'i64, schemaVersion)),
    columns: @columns,
    values: @values)
  inc session.client[].nextRequestId
  let requestId = session.client[].nextRequestId
  try:
    session.client[].connection.sendFrame(
      encodeFrame(rqRunExtensionRow, FrameFlagRequest, requestId,
        encodeRunExtensionRow(msg)))
  except CatchableError:
    discard

proc queryStats*(client: var RunQuotaClient; subject: StatsSubject;
                 statsKey = ""; scope = statsScopeWireOwner;
                 span = profileSpanWireSingle; limit = 0'u32;
                 extensionId = ""; extensionColumns: openArray[string] = [];
                 sessionId = sessionId(0)): StatsResponseMessage =
  ## Ask ``runquotad`` a question about the recorded rows.
  ##
  ## OVER THE SOCKET, WHICH IS THE WHOLE POINT OF THIS PROC EXISTING. This
  ## library does not link the observation store and MUST NOT: ``runquotad``
  ## is the only sanctioned reader, and a client that opened the database
  ## file would be a second reader of a schema RunQuota owns, past every
  ## scoping rule the daemon applies. That is not merely discouraged; it is
  ## checked by inspection (``t_observation_store_reader_boundary``).
  ##
  ## The uid this answer is scoped to is NOT a parameter. It comes from the
  ## connection's peer credentials on the daemon side; a caller can widen
  ## to ``statsScopeWireHost``, which is explicit and available, but it
  ## cannot name somebody else.
  var columns: seq[string] = @[]
  for name in extensionColumns:
    columns.add(name)
  let msg = StatsQueryMessage(
    sessionId: sessionId,
    subject: subject,
    statsKey: statsKey,
    scope: scope,
    span: span,
    limit: limit,
    extensionId: extensionId,
    extensionColumns: columns
  )
  let requestId = client.requestFrame(rqStatsQuery, encodeStatsQuery(msg))
  let frame = client.readResponse(requestId)
  if frame.header.messageKind != rqStatsResponse:
    client.lastDiagnostic = diagnostic(diagProtocol,
      "daemon did not answer with stats data")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  if not decodeStatsResponse(frame.payload, result):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid StatsResponse payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc release*(lease: var RunQuotaLease) =
  if not lease.active:
    return
  let msg = ReleaseLeaseMessage(sessionId: lease.session[].id,
      leaseId: lease.id)
  let requestId = lease.session[].client[].requestFrame(rqReleaseLease,
      encodeReleaseLease(msg))
  let frame = lease.session[].client[].readResponse(requestId)
  if frame.header.messageKind != rqLeaseReleased:
    lease.session[].client[].lastDiagnostic = diagnostic(diagProtocol, "daemon did not release the lease")
    raise newException(RunQuotaClientError, lease.session[].client[].lastDiagnostic.message)
  var released: LeaseReleasedMessage
  if not decodeLeaseReleased(frame.payload, released) or
      released.leaseId.value != lease.id.value:
    lease.session[].client[].lastDiagnostic = diagnostic(diagProtocol, "invalid LeaseReleased payload")
    raise newException(RunQuotaClientError, lease.session[].client[].lastDiagnostic.message)
  lease.active = false
  lease.state = leaseClientReleased

proc markStarting*(lease: var RunQuotaLease) =
  if not lease.active:
    return
  let msg = LeaseStartingMessage(sessionId: lease.session[].id,
      leaseId: lease.id)
  let requestId = lease.session[].client[].requestFrame(rqLeaseStarting,
      encodeLeaseStarting(msg))
  let frame = lease.session[].client[].readResponse(requestId)
  if frame.header.messageKind != rqLeaseStartingAck:
    lease.session[].client[].lastDiagnostic = diagnostic(diagProtocol, "daemon did not mark the lease starting")
    raise newException(RunQuotaClientError, lease.session[].client[].lastDiagnostic.message)
  var acknowledged: LeaseStartingAckMessage
  if not decodeLeaseStartingAck(frame.payload, acknowledged) or
      acknowledged.leaseId.value != lease.id.value:
    lease.session[].client[].lastDiagnostic = diagnostic(diagProtocol, "invalid LeaseStartingAck payload")
    raise newException(RunQuotaClientError, lease.session[].client[].lastDiagnostic.message)
  lease.state = leaseClientStarting

proc markRunning*(lease: var RunQuotaLease; childProcessId = 0'u64;
                  processGroupId = 0'u64; cleanupRegistered = false;
                  witnessPath = "") =
  ## Report the lease's child. `witnessPath` is the cgroup directory this
  ## client created for the child's tree and for nothing else, or "" (see
  ## `runquota_process.witnessPath`). It is not sent to a daemon that cannot
  ## read it (`LeaseWitnessMinor`). The daemon checks it and shows a refusal
  ## in `runquota leases --json`; a refusal is not an error here.
  if not lease.active:
    return
  let msg = LeaseRunningMessage(
    sessionId: lease.session[].id,
    leaseId: lease.id,
    childProcessId: childProcessId,
    processGroupId: processGroupId,
    cleanupRegistered: cleanupRegistered,
    witnessPath:
    if lease.session[].client[].capabilities.protocolMinor >=
          LeaseWitnessMinor: witnessPath
      else: ""
  )
  let requestId = lease.session[].client[].requestFrame(rqLeaseRunning,
      encodeLeaseRunning(msg))
  let frame = lease.session[].client[].readResponse(requestId)
  if frame.header.messageKind != rqLeaseRunningAck:
    lease.session[].client[].lastDiagnostic = diagnostic(diagProtocol, "daemon did not mark the lease running")
    raise newException(RunQuotaClientError, lease.session[].client[].lastDiagnostic.message)
  var acknowledged: LeaseRunningAckMessage
  if not decodeLeaseRunningAck(frame.payload, acknowledged) or
      acknowledged.leaseId.value != lease.id.value:
    lease.session[].client[].lastDiagnostic = diagnostic(diagProtocol, "invalid LeaseRunningAck payload")
    raise newException(RunQuotaClientError, lease.session[].client[].lastDiagnostic.message)
  lease.state = leaseClientRunning

proc reportObservation*(lease: var RunQuotaLease; cpuMilliPct: uint32;
                        rssBytes: uint64; sampledAtUnixMillis: uint64) =
  ## Report what this client has MEASURED about its own running child.
  ##
  ## ONE BUFFERED WRITE AND NO ROUND TRIP. Nothing is read back, no request
  ## id is registered, and no in-flight slot is consumed: §"Write Path"
  ## forbids an observation from introducing an additional round trip, and
  ## recording one must never block the work being observed. A
  ## caller sends this from the loop it already runs while waiting for its
  ## child, next to the telemetry sample it already takes.
  ##
  ## THE FIGURES MUST BE MEASURED. Passing the lease's requested resources
  ## here would put a reservation into `self_*` — a number nobody measured,
  ## in a column whose entire purpose is to be one — and the daemon has no
  ## way to tell the two apart. `runquota_process` samples the child's
  ## resident size and CPU time while it waits; that is the source.
  ##
  ## SILENT ON A DEAD CONNECTION, deliberately. A failed send is a lost
  ## observation, and losing an observation is always preferable to
  ## perturbing the work being observed. The caller finds out about a dead
  ## daemon on the next message it actually needs an answer to.
  if not lease.active:
    return
  let msg = LeaseObservationMessage(
    sessionId: lease.session[].id,
    leaseId: lease.id,
    cpuMilliPct: cpuMilliPct,
    rssBytes: rssBytes,
    sampledAtUnixMillis: sampledAtUnixMillis
  )
  inc lease.session[].client[].nextRequestId
  let requestId = lease.session[].client[].nextRequestId
  try:
    lease.session[].client[].connection.sendFrame(
      encodeFrame(rqLeaseObservation, FrameFlagRequest, requestId,
        encodeLeaseObservation(msg)))
  except CatchableError:
    discard

proc supportsPressure*(client: RunQuotaClient): bool =
  ## Whether the daemon understands build-wait pressure reports, queries and
  ## the expected-duration question of the finish: its `HelloOk` reported
  ## protocol minor `PressureMinor` or later.
  client.capabilities.protocolMinor >= PressureMinor

proc reportPressure*(session: var RunQuotaSession;
                     report: PressureReportMessage): bool =
  ## Send one build-wait pressure report for this session: what the
  ## invocation accumulated since its previous report (see
  ## ``PressureReportMessage``). At most ``MaxPressureWaitsPerReport`` of
  ## ``report.waits`` are sent; the caller keeps the rest for its next
  ## report.
  ##
  ## ONE-WAY, as ``reportObservation`` is: nothing is read back and no
  ## in-flight slot is used, so a report never makes the build wait. A
  ## daemon below ``PressureMinor`` is sent nothing (it would close the
  ## connection on the unknown kind). Returns whether the report was
  ## written; a failed write is a lost report, never an error.
  if not session.active or session.client.isNil or
      not session.client[].supportsPressure():
    return false
  var msg = report
  msg.sessionId = session.id
  inc session.client[].nextRequestId
  let requestId = session.client[].nextRequestId
  try:
    session.client[].connection.sendFrame(
      encodeFrame(rqPressureReport, FrameFlagRequest, requestId,
        encodePressureReport(msg)))
    true
  except CatchableError:
    false

proc supportsIdentity*(client: RunQuotaClient): bool =
  ## Whether the daemon understands identity declarations and a finish
  ## naming its task: its `HelloOk` reported `IdentityMinor` or later.
  client.capabilities.protocolMinor >= IdentityMinor

proc sendDeclaration(session: var RunQuotaSession;
                     msg: DeclareIdentityMessage): bool =
  ## One one-way `DeclareIdentity`. A failed write is a lost declaration:
  ## the id is then not cached, so the next `declareTask` sends it again.
  inc session.client[].nextRequestId
  let requestId = session.client[].nextRequestId
  try:
    session.client[].connection.sendFrame(
      encodeFrame(rqDeclareIdentity, FrameFlagRequest, requestId,
        encodeDeclareIdentity(msg)))
    true
  except CatchableError:
    false

proc declareTask*(session: var RunQuotaSession; canonicalRemote, kind,
                  name: string): string =
  ## The id of the task ``kind``/``name`` in the repository whose canonical
  ## remote is ``canonicalRemote`` (``canonicalRemote``/``localRemote`` in
  ## `runquota_core/identity_ids`, or "" for the empty repository), for a
  ## ``finish(taskId = ...)``. The repository's and then the task's content
  ## are declared to the daemon the first time this connection names them,
  ## and only the ids are sent after that.
  ##
  ## ONE-WAY, as ``reportPressure`` is: nothing is read back, so declaring
  ## adds no round trip. Returns "" -- name no task -- when the daemon is
  ## below ``IdentityMinor``, when the content is not canonical or is out of
  ## bounds (the daemon would refuse it, and then refuse the execution that
  ## named it), when this connection has declared as many identities as a
  ## daemon keeps, or when a declaration could not be written.
  if not session.active or session.client.isNil or
      not session.client[].supportsIdentity():
    return ""
  if not isCanonicalRemote(canonicalRemote) or
      not validTaskContent(kind, name):
    return ""
  let repository = repositoryId(canonicalRemote)
  let task = taskId(repository, kind, name)
  let client = session.client
  if task in client[].declaredIdentities:
    return task
  let needed = (if repository in client[].declaredIdentities: 1 else: 2)
  if client[].declaredIdentities.len + needed >
      MaxDeclaredIdentitiesPerConnection:
    return ""
  if repository notin client[].declaredIdentities:
    if not session.sendDeclaration(DeclareIdentityMessage(
        sessionId: session.id, id: repository, kind: ikRepository,
        canonicalRemote: canonicalRemote)):
      return ""
    client[].declaredIdentities.incl(repository)
  if not session.sendDeclaration(DeclareIdentityMessage(
      sessionId: session.id, id: task, kind: ikTask,
      repositoryId: repository, taskKind: kind, name: name)):
    return ""
  client[].declaredIdentities.incl(task)
  task

proc supportsRecordBenchmark*(client: RunQuotaClient): bool =
  ## Whether the daemon answers `RecordBenchmark`: its `HelloOk` reported
  ## protocol minor `RecordBenchmarkMinor` or later.
  client.capabilities.protocolMinor >= RecordBenchmarkMinor

proc recordBenchmark*(session: var RunQuotaSession;
                      msg: RecordBenchmarkMessage;
                      timeoutMs = 0): BenchmarkRecordedMessage =
  ## `runquota bench record`: sends a benchmark record for the daemon to
  ## stamp with its host, hardware, the caller and the time, and write.
  ## ``msg.taskId`` is a task of kind `bench` declared on this session's
  ## connection (``declareTask``). A refusal (capture off, a token that has
  ## expired or names another host, a caller that may not attest, a record
  ## the store refuses) raises ``RunQuotaClientError`` with the daemon's
  ## diagnostic.
  if session.client.isNil:
    raise newException(RunQuotaClientError, "the session has no client")
  let client = session.client
  if not client[].supportsRecordBenchmark():
    client[].lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "the RunQuota daemon cannot record benchmarks (protocol minor " &
      $client[].capabilities.protocolMinor & ", needs " &
      $RecordBenchmarkMinor & ")")
    raise newException(RunQuotaClientError, client[].lastDiagnostic.message)
  let requestId = client[].requestFrame(rqRecordBenchmark,
    encodeRecordBenchmark(msg), timeoutMs)
  let frame = client[].readResponse(requestId, timeoutMs)
  if frame.header.messageKind != rqBenchmarkRecorded or
      not decodeBenchmarkRecorded(frame.payload, result):
    client[].lastDiagnostic = diagnostic(diagProtocol,
      "invalid BenchmarkRecorded payload")
    raise newException(RunQuotaClientError, client[].lastDiagnostic.message)

proc queryPressure*(client: var RunQuotaClient; scope = psAll;
                    groupName = ""; timeoutMs = 0): string =
  ## The daemon's build-wait pressure figures as JSON (`QueryPressure`).
  ## Raises ``RunQuotaClientError`` for a daemon below ``PressureMinor``.
  if not client.supportsPressure():
    client.lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "the RunQuota daemon predates build-wait pressure (protocol minor " &
      $client.capabilities.protocolMinor & ", needs " & $PressureMinor & ")")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  let requestId = client.requestFrame(rqQueryPressure,
    encodeQueryPressure(QueryPressureMessage(scope: scope,
      groupName: groupName)), timeoutMs)
  let frame = client.readResponse(requestId, timeoutMs)
  var answer: PressureAnswerMessage
  if frame.header.messageKind != rqPressureAnswer or
      not decodePressureAnswer(frame.payload, answer):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid PressureAnswer payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  answer.json

proc querySizing*(client: var RunQuotaClient; query: QuerySizingMessage;
                  timeoutMs = 0): string =
  ## The daemon's sizing answer as JSON (`QuerySizing`): profiles, a replay
  ## at N CPUs, or one page of the sizing export. Raises
  ## ``RunQuotaClientError`` for a daemon below ``SizingMinor`` or a
  ## refusal (the diagnostic says why).
  if not client.supportsSizing():
    client.lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "the RunQuota daemon predates sizing (protocol minor " &
      $client.capabilities.protocolMinor & ", needs " & $SizingMinor & ")")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  let requestId = client.requestFrame(rqQuerySizing,
    encodeQuerySizing(query), timeoutMs)
  let frame = client.readResponse(requestId, timeoutMs)
  var answer: SizingAnswerMessage
  if frame.header.messageKind != rqSizingAnswer or
      not decodeSizingAnswer(frame.payload, answer):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid SizingAnswer payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  answer.json

proc supportsFinishTotals*(client: RunQuotaClient): bool =
  ## Whether the daemon reads the totals block of `LeaseFinished`: its
  ## `HelloOk` reported protocol minor `FinishTotalsMinor` or later.
  client.capabilities.protocolMinor >= FinishTotalsMinor

proc supportsIo*(client: RunQuotaClient): bool =
  ## Whether the daemon reads a finish's I/O series and wait, and answers
  ## with learned I/O classes (`IoMinor`).
  client.capabilities.protocolMinor >= IoMinor

proc supportsMemoryCap*(client: RunQuotaClient): bool =
  ## Whether the daemon computes memory caps and reads what a launcher
  ## reports of one (the `lfCapExceeded` finish, the finish's memory-cap
  ## block, `ExpectGrowth`): its `HelloOk` reported `MemoryCapMinor` or
  ## later.
  client.capabilities.protocolMinor >= MemoryCapMinor

proc supportsPartialTree*(client: RunQuotaClient): bool =
  ## Whether the daemon reads a finish that says its figures cover only part
  ## of the tree (`PartialTreeMinor`).
  client.capabilities.protocolMinor >= PartialTreeMinor

proc supportsMemoryFigures*(client: RunQuotaClient): bool =
  ## Whether the daemon reads a finish with the tree's memory figures
  ## (`MemoryFiguresMinor`).
  client.capabilities.protocolMinor >= MemoryFiguresMinor

proc finishForDaemon*(outcome: LeaseFinish; memoryCapSupported: bool):
    LeaseFinish =
  ## The finish as a daemon of that minor can read it. A daemon below
  ## `MemoryCapMinor` refuses the `lfCapExceeded` ordinal as malformed, and a
  ## refused finish strands the lease; what it CAN read of a cap kill is the
  ## truth one level up: the tree was killed for memory (`lfOomKilled`), with
  ## the same kill evidence. Such a daemon granted no cap, so this arises
  ## only for a run whose cap came from `RUNQUOTA_MEMORY_CAP`.
  if outcome.kind == lfCapExceeded and not memoryCapSupported:
    oomKilled(outcome.kill)
  else:
    outcome

proc finish*(lease: var RunQuotaLease; outcome = succeeded();
             finishDiagnostic = okDiagnostic();
             peakMemoryBytes = 0'u64; processCount = 0'u32;
             majorPageFaults = 0'u64; pressureEvents = 0'u32;
             totals = FinishTotals(known: false);
             cpuProfile = noCpuProfile();
             askExpectedDuration = false;
             sizing = noFinishSizing();
             memoryCap = FinishMemoryCap(present: false);
             taskId = ""; partialTree = false;
             memoryFigures = FinishMemoryFigures()) =
  ## Report how this execution ended, and free what it held.
  ##
  ## ONE PARAMETER SAYS WHY IT ENDED, and it is a ``LeaseFinish``. It used
  ## to be four -- an outcome, an exit code, a signal and an
  ## ``hardLimitOrOom`` flag -- which between them could describe a
  ## process that was killed for exceeding memory AND exited successfully.
  ## The daemon had to refuse that at runtime because this signature let a
  ## caller write it by accident. It no longer can: the conclusion and the
  ## evidence for it arrive together or not at all, and the constructors
  ## in ``runquota_protocol`` are the only way to pair them.
  ##
  ## ``totals`` and ``cpuProfile`` are what the launcher measured of the
  ## tree (``runquota_process``'s ``ProcessCompletion``). They are dropped,
  ## not sent, to a daemon older than ``FinishTotalsMinor``, which would
  ## refuse the whole finish as malformed: losing a measurement is always
  ## preferable to losing the record of the execution.
  ##
  ## ``sizing`` (memory profile, IO bytes, the leases this execution waited
  ## on) is dropped, not sent, to a daemon older than ``SizingMinor``, for
  ## the same reason.
  ##
  ## ``askExpectedDuration`` asks the daemon for its expected uncontended
  ## duration of the command (build-wait pressure needs it to tell a slowed
  ## run from a long one); the answer lands in
  ## ``lease.expectedUncontendedMillis``. Asked only of a daemon at
  ## ``PressureMinor`` or above, which is the first that understands the
  ## question.
  ##
  ## ``memoryCap`` is what the launcher saw of the tree's memory cap: sent
  ## only to a daemon at ``MemoryCapMinor``, which is also the first that
  ## reads ``lfCapExceeded`` (``finishForDaemon`` says what an older one is
  ## told instead).
  ##
  ## ``taskId`` names the task this execution ran, as ``declareTask``
  ## returned it on this connection; sent only to a daemon at
  ## ``IdentityMinor``. A task not declared on this connection costs the
  ## execution's row (counted by the daemon), never the finish.
  ##
  ## ``partialTree`` says the figures cover only part of the tree
  ## (``runquota_process.figuresCoverPartOfTree``): the daemon then records
  ## the execution ``degraded`` and learns its peak only as a lower bound.
  ## Sent only to a daemon at ``PartialTreeMinor``.
  ##
  ## ``memoryFigures`` are recorded with the execution and used for nothing.
  ## Dropped, not sent, to a daemon older than ``MemoryFiguresMinor``.
  if not lease.active:
    return
  let capSupported = lease.session[].client[].supportsMemoryCap()
  let carriesTotals = lease.session[].client[].supportsFinishTotals()
  let asks = askExpectedDuration and
    lease.session[].client[].supportsPressure()
  let msg = LeaseFinishedMessage(
    sessionId: lease.session[].id,
    leaseId: lease.id,
    finish: finishForDaemon(outcome, capSupported),
    peakMemoryBytes: peakMemoryBytes,
    processCount: processCount,
    majorPageFaults: majorPageFaults,
    pressureEvents: pressureEvents,
    diagnostic: finishDiagnostic,
    totals: (if carriesTotals: totals else: FinishTotals(known: false)),
    cpuProfile: (if carriesTotals: cpuProfile else: noCpuProfile()),
    sizing: (if not lease.session[].client[].supportsSizing():
    noFinishSizing()
  elif not lease.session[].client[].supportsIo():
    # An older daemon refuses the I/O section's presence bit.
    (var older = sizing; older.ioProfile = noIoProfile(); older)
  else: sizing),
    wantExpectedDuration: asks,
    memoryCap: (if capSupported: memoryCap
    else: FinishMemoryCap(present: false)),
    taskId: (if lease.session[].client[].supportsIdentity(): taskId else: ""),
    partialTree: partialTree and
      lease.session[].client[].supportsPartialTree(),
    memoryFigures: (if lease.session[].client[].supportsMemoryFigures():
      memoryFigures else: FinishMemoryFigures())
  )
  let requestId = lease.session[].client[].requestFrame(rqLeaseFinished,
      encodeLeaseFinished(msg))
  let frame = lease.session[].client[].readResponse(requestId)
  if frame.header.messageKind != rqLeaseFinishedAck:
    lease.session[].client[].lastDiagnostic = diagnostic(diagProtocol, "daemon did not record LeaseFinished")
    raise newException(RunQuotaClientError, lease.session[].client[].lastDiagnostic.message)
  var acknowledged: LeaseFinishedAckMessage
  if not decodeLeaseFinishedAck(frame.payload, acknowledged) or
      acknowledged.leaseId.value != lease.id.value:
    lease.session[].client[].lastDiagnostic = diagnostic(diagProtocol, "invalid LeaseFinishedAck payload")
    raise newException(RunQuotaClientError, lease.session[].client[].lastDiagnostic.message)
  if acknowledged.expectedKnown:
    lease.expectedUncontendedMillis = acknowledged.expectedUncontendedMillis
  lease.state = leaseClientFinished

proc expectGrowth*(client: var RunQuotaClient; commandStatsId: string;
                   action: ExpectGrowthAction; sizeBytes = 0'u64;
                   timeoutMs = 0): GrowthExpectationMessage =
  ## Declare (`egSet`), clear (`egReset`) or read (`egQuery`) the expected
  ## memory growth of a command (`runquota expect-growth`), and return the
  ## command's cap figures after the request. Raises
  ## ``RunQuotaClientError`` for a daemon below ``MemoryCapMinor`` or a
  ## refusal (the diagnostic says why).
  if not client.supportsMemoryCap():
    client.lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "the RunQuota daemon predates memory caps (protocol minor " &
      $client.capabilities.protocolMinor & ", needs " & $MemoryCapMinor & ")")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  let requestId = client.requestFrame(rqExpectGrowth,
    encodeExpectGrowth(ExpectGrowthMessage(commandStatsId: commandStatsId,
      action: action, sizeBytes: sizeBytes)), timeoutMs)
  let frame = client.readResponse(requestId, timeoutMs)
  if frame.header.messageKind != rqGrowthExpectation or
      not decodeGrowthExpectation(frame.payload, result):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid GrowthExpectation payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc supportsFleetExport*(client: RunQuotaClient): bool =
  ## Whether the daemon answers `ExportSince` and `AckExport`: its
  ## `HelloOk` reported protocol minor `FleetExportMinor` or later.
  client.capabilities.protocolMinor >= FleetExportMinor

proc requireFleetExport(client: var RunQuotaClient) =
  if not client.supportsFleetExport():
    client.lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "the RunQuota daemon cannot export to the fleet store (protocol " &
      "minor " & $client.capabilities.protocolMinor & ", needs " &
      $FleetExportMinor & ")")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc exportSince*(client: var RunQuotaClient; maxEntries = 0'u32;
                  timeoutMs = 0): ExportAnswerMessage =
  ## The next fleet artifacts from the ship journal (`runquota fleet
  ## ship`). Host administrator only; a refusal raises
  ## ``RunQuotaClientError`` with the daemon's diagnostic.
  client.requireFleetExport()
  let requestId = client.requestFrame(rqExportSince,
    encodeExportSince(ExportSinceMessage(maxEntries: maxEntries)), timeoutMs)
  let frame = client.readResponse(requestId, timeoutMs)
  if frame.header.messageKind != rqExportAnswer or
      not decodeExportAnswer(frame.payload, result):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid ExportAnswer payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc supportsFleetBackfill*(client: RunQuotaClient): bool =
  ## Whether the daemon answers `BackfillJournal`: its `HelloOk` reported
  ## protocol minor `FleetBackfillMinor` or later.
  client.capabilities.protocolMinor >= FleetBackfillMinor

proc backfillJournal*(client: var RunQuotaClient; sinceUnixMillis: int64;
                      timeoutMs = 0): BackfillAnswerMessage =
  ## `runquota fleet ship --backfill-since`: has the daemon journal every
  ## row of its host started at or after `sinceUnixMillis`, so the next
  ## exports ship it. Host administrator only; a refusal raises
  ## ``RunQuotaClientError`` with the daemon's diagnostic.
  if sinceUnixMillis < 0:
    client.lastDiagnostic = diagnostic(diagInvalidArgument,
      "a backfill starts at an instant, not before the epoch")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  if not client.supportsFleetBackfill():
    client.lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "the RunQuota daemon cannot backfill the ship journal (protocol " &
      "minor " & $client.capabilities.protocolMinor & ", needs " &
      $FleetBackfillMinor & ")")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  let requestId = client.requestFrame(rqBackfillJournal,
    encodeBackfillJournal(BackfillJournalMessage(
      sinceUnixMillis: sinceUnixMillis)), timeoutMs)
  let frame = client.readResponse(requestId, timeoutMs)
  if frame.header.messageKind != rqBackfillAnswer or
      not decodeBackfillAnswer(frame.payload, result):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid BackfillAnswer payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc supportsFleetConsent*(client: RunQuotaClient): bool =
  ## Whether the daemon answers `ShareConsent`: its `HelloOk` reported
  ## protocol minor `FleetConsentMinor` or later.
  client.capabilities.protocolMinor >= FleetConsentMinor

proc shareConsent*(client: var RunQuotaClient; on: bool;
                   timeoutMs = 0): ShareAnswerMessage =
  ## `runquota fleet share on|off`: opens or closes the CALLER's consent to
  ## ship their rows to the fleet store. The daemon acts on the owner of
  ## this connection, from its peer credentials; no owner is sent. ``off``
  ## also records the erasure of the caller's rows that started before now.
  ## A refusal (an owner the host's ``[fleet]`` lists, no ``[fleet]``,
  ## capture off) raises ``RunQuotaClientError`` with the daemon's
  ## diagnostic.
  if not client.supportsFleetConsent():
    client.lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "the RunQuota daemon cannot record fleet consent (protocol minor " &
      $client.capabilities.protocolMinor & ", needs " & $FleetConsentMinor &
      ")")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  let requestId = client.requestFrame(rqShareConsent,
    encodeShareConsent(ShareConsentMessage(on: on)), timeoutMs)
  let frame = client.readResponse(requestId, timeoutMs)
  if frame.header.messageKind != rqShareAnswer or
      not decodeShareAnswer(frame.payload, result):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid ShareAnswer payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc ackExport*(client: var RunQuotaClient; msg: AckExportMessage;
                timeoutMs = 0) =
  ## Records the shipper's outcome: the hub committed up to `msg.seq`, or
  ## the attempt failed. Host administrator only.
  client.requireFleetExport()
  let requestId = client.requestFrame(rqAckExport, encodeAckExport(msg),
    timeoutMs)
  let frame = client.readResponse(requestId, timeoutMs)
  if frame.header.messageKind != rqExportAcked:
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid ExportAcked answer")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc supportsPoolDeclarations*(client: RunQuotaClient): bool =
  ## Whether the daemon this client is connected to understands
  ## `DeclarePools`: its `HelloOk` reported protocol minor
  ## `PoolDeclarationsMinor` or later.
  client.capabilities.protocolMinor >= PoolDeclarationsMinor

proc declarePools*(session: var RunQuotaSession;
                   pools: openArray[NamedPoolCapWire]): PoolsDeclaredMessage =
  ## State the named pools this session's work uses and the capacity each is
  ## expected to have (`DeclarePools`). The daemon admits against a declared
  ## capacity only for a pool neither its host file nor a `runquotad` flag
  ## sizes, and only while a session that declared it is open; the answer
  ## says, per pool, the cap in force and where it comes from.
  ##
  ## NOTHING IS SENT TO A DAEMON THAT PREDATES THE MESSAGE. Such a daemon
  ## closes the connection on an unknown message kind, and every session on
  ## the connection with it, so the daemon's minor is checked first and the
  ## call raises `RunQuotaClientError` (`diagUnsupportedVersion`) with the
  ## connection intact.
  if not session.client[].supportsPoolDeclarations():
    session.client[].lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "the running runquotad (protocol minor " &
      $session.client[].capabilities.protocolMinor & ") predates pool " &
      "declarations, so it admits only the pools its host file or --pool " &
      "flags size")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  var msg = DeclarePoolsMessage(sessionId: session.id)
  for pool in pools:
    msg.pools.add(pool)
  let requestId = session.client[].requestFrame(rqDeclarePools,
    encodeDeclarePools(msg), handshakeTimeoutMs())
  let frame = session.client[].readResponse(requestId, handshakeTimeoutMs())
  if frame.header.messageKind != rqPoolsDeclared:
    session.client[].lastDiagnostic = diagnostic(diagProtocol,
      "daemon did not answer DeclarePools")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)
  if not decodePoolsDeclared(frame.payload, result):
    session.client[].lastDiagnostic = diagnostic(diagProtocol,
      "invalid PoolsDeclared payload")
    raise newException(RunQuotaClientError,
      session.client[].lastDiagnostic.message)

proc supportsRetirement*(client: RunQuotaClient): bool =
  ## Whether the daemon this client is connected to understands
  ## `RetireDaemon`: its `HelloOk` reported protocol minor `RetirementMinor`
  ## or later.
  client.capabilities.protocolMinor >= RetirementMinor

proc retireDaemon*(client: var RunQuotaClient; expectedImageDigest = "";
                   reason = ""; timeoutMs = 0): DaemonRetirementMessage =
  ## Ask the daemon to make way for another build of itself (`RetireDaemon`).
  ## With `expectedImageDigest` (`imageDigestOf` the runquotad the caller
  ## would start) a daemon running that image answers `retirementCurrent` and
  ## stays; with none it retires whatever it runs. A retiring daemon exits
  ## once no client connection is open -- this one included, so the caller
  ## closes it when it has read the answer.
  ##
  ## NOTHING IS SENT TO A DAEMON THAT PREDATES THE MESSAGE, for the reason
  ## `declarePools` gives: it would close the connection. The call raises
  ## `RunQuotaClientError` (`diagUnsupportedVersion`) instead, naming the
  ## daemon's version and minor.
  if not client.supportsRetirement():
    client.lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "the running runquotad (" & client.daemonVersion & ", protocol minor " &
      $client.capabilities.protocolMinor & ") predates RetireDaemon, so it " &
      "cannot be asked to make way; it keeps serving until it exits")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  let requestId = client.requestFrame(rqRetireDaemon, encodeRetireDaemon(
    RetireDaemonMessage(expectedImageDigest: expectedImageDigest,
      reason: reason)), timeoutMs)
  let frame = client.readResponse(requestId, timeoutMs)
  if frame.header.messageKind != rqDaemonRetirement:
    client.lastDiagnostic = diagnostic(diagProtocol,
      "daemon did not answer RetireDaemon")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  if not decodeDaemonRetirement(frame.payload, result):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid DaemonRetirement payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc releaseLostLease*(client: var RunQuotaClient;
                       lease: LeaseId; force = false): LostLeaseReleaseMessage =
  ## Ask the daemon to end a `supervisor_lost` lease that waits for something
  ## the daemon cannot see an end of (`ReleaseLostLease`). Only a host
  ## administrator may; the answer says so for anybody else. Without `force`
  ## a lease whose work may still run is refused. Raises
  ## `RunQuotaClientError` when the daemon predates the message.
  if client.capabilities.protocolMinor < LeaseWitnessMinor:
    client.lastDiagnostic = diagnostic(diagUnsupportedVersion,
      "the running runquotad (" & client.daemonVersion & ", protocol minor " &
      $client.capabilities.protocolMinor & ") predates ReleaseLostLease")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  let requestId = client.requestFrame(rqReleaseLostLease,
    encodeReleaseLostLease(ReleaseLostLeaseMessage(leaseId: lease,
      force: force)))
  let frame =
    try:
      client.readResponse(requestId)
    except RunQuotaClientError as err:
      if force and client.lastDiagnostic.code == diagProtocol:
        # `force` is a byte that a daemon from before it takes for a
        # malformed message. It has no protocol minor of its own to ask for.
        client.lastDiagnostic = diagnostic(diagUnsupportedVersion,
          "the running runquotad (" & client.daemonVersion & ", protocol " &
          "minor " & $client.capabilities.protocolMinor & ") does not " &
          "know --force, so nothing was released; without the flag it " &
          "releases a lost lease even while its work may still run")
        raise newException(RunQuotaClientError, client.lastDiagnostic.message)
      raise err
  if frame.header.messageKind != rqLostLeaseRelease or
      not decodeLostLeaseRelease(frame.payload, result):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "daemon did not answer ReleaseLostLease")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc reloadHostConfig*(client: var RunQuotaClient): HostConfigReloadedMessage =
  ## Ask the daemon to re-read its host budget file and put it in force
  ## (`ReloadHostConfig`). Raises `RunQuotaClientError` with the daemon's
  ## reason when the file does not parse -- the budget in force is then
  ## unchanged -- and when the daemon predates the message.
  let requestId = client.requestFrame(rqReloadHostConfig, "")
  let frame =
    try:
      client.readResponse(requestId)
    except RunQuotaClientError as err:
      if client.lastDiagnostic.code in {diagProtocol, diagUnsupportedMessage}:
        # An older daemon refuses a message kind it does not know: below
        # `UnsupportedMessageMinor` by closing the connection or answering
        # "unsupported RQSP message" (`diagProtocol`), from that minor on by
        # answering `diagUnsupportedMessage`. Every daemon at or above that
        # minor knows `ReloadHostConfig`, so today only the first form
        # occurs; both are matched so the check does not depend on that.
        client.lastDiagnostic = diagnostic(diagUnsupportedVersion,
          "the running runquotad does not support ReloadHostConfig (" &
          err.msg & "); it is older than this client, so restart it to " &
          "apply the host configuration")
        raise newException(RunQuotaClientError, client.lastDiagnostic.message)
      raise
  if frame.header.messageKind != rqHostConfigReloaded:
    client.lastDiagnostic = diagnostic(diagProtocol,
      "daemon did not answer ReloadHostConfig")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  if not decodeHostConfigReloaded(frame.payload, result):
    client.lastDiagnostic = diagnostic(diagProtocol,
      "invalid HostConfigReloaded payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

proc daemonStatus*(client: var RunQuotaClient;
                   timeoutMs = 0): DaemonStatusMessage =
  ## Round-trip a StatusRequest.  ``timeoutMs > 0`` bounds the write and read so a
  ## wedged daemon (accepts the connection but never answers) raises
  ## ``RunQuotaClientError`` instead of blocking forever — this is what
  ## makes ``daemonStatus`` usable as a *liveness probe*: a bounded
  ## successful round-trip proves the daemon is alive, while a timeout (or
  ## a closed connection) is detectable as silence.  ``timeoutMs == 0``
  ## keeps the legacy unbounded behaviour.
  let requestId = client.requestFrame(rqStatusRequest, "", timeoutMs)
  let frame = client.readResponse(requestId, timeoutMs)
  if frame.header.messageKind != rqStatusResponse:
    client.lastDiagnostic = diagnostic(diagProtocol, "daemon did not answer with status")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)
  if not decodeStatus(frame.payload, result):
    client.lastDiagnostic = diagnostic(diagProtocol, "invalid StatusResponse payload")
    raise newException(RunQuotaClientError, client.lastDiagnostic.message)

# ---------------------------------------------------------------------------
# Standalone mode: no daemon at all
# ---------------------------------------------------------------------------

proc daemonReachable*(endpoint: Endpoint): bool =
  ## Whether a ``runquotad`` answers at ``endpoint`` RIGHT NOW.
  ##
  ## A full Hello handshake rather than a socket-file test: a stale socket
  ## inode outlives the daemon that bound it, and a client that treated the
  ## file's existence as an answer would take the daemon path and fail the
  ## work — the one outcome a missing daemon must never cause.
  try:
    var client = connect(endpoint)
    client.close()
    true
  except CatchableError:
    false

type
  EndpointProbe* = enum
    ## What one connection attempt learned about the daemon at an endpoint.
    probeNobodyListens
      ## The connection could not be made: no daemon is bound there (a
      ## socket file a dead daemon left behind refuses the connection too),
      ## or the endpoint is one this client refuses to connect through, the
      ## same failures that make `daemonReachable` answer false.
    probeAnswered
      ## A daemon accepted the connection and answered the Hello.
    probeSilent
      ## Something is there but did not answer within the bound: it did not
      ## take the connection (a full listen backlog, every pipe instance
      ## busy), or took it and did not answer the Hello -- a daemon that is
      ## wedged, still busy, or closing connections because it is about to
      ## exit. Still there.

proc probeEndpoint*(endpoint: Endpoint; withinMs: int): EndpointProbe =
  ## Connect, say Hello and close, the connect and the answer together
  ## taking at most `withinMs` (at least 1 ms) and never longer than the
  ## handshake bound every client uses. Unlike `daemonReachable`, it tells a daemon that
  ## is gone from one that is there and does not answer in time: a caller
  ## waiting for a daemon to go must not take the second for the first.
  let usual = handshakeTimeoutMs()
  let bound =
    if usual == 0: max(withinMs, 1) # `0` is "unbounded"; the caller is not
    else: clamp(withinMs, 1, usual)
  let started = getMonoTime()
  var connection: LocalConnection
  try:
    # The connect shares the budget: a daemon whose backlog or pipe
    # instances stay busy is THERE, not gone.
    connection = connectEndpoint(endpoint, rendezvousPolicy(),
      busyBudgetMillis = int64(bound))
  except EndpointBusyError:
    return probeSilent
  except CatchableError:
    return probeNobodyListens
  let helloBound =
    max(1, bound - int(inMilliseconds(getMonoTime() - started)))
  try:
    var client = helloOver(connection, "runquota-nim", "0.1.0", helloBound)
    client.close()
    probeAnswered
  except CatchableError:
    # `helloOver` closed the connection on its way out.
    probeSilent

proc flushStandaloneAtExit*(capture: var StandaloneCapture;
                            endpoint: Endpoint): StandaloneFlushReason =
  ## THE SINGLE BEST-EFFORT FLUSH, over the socket and nowhere else.
  ##
  ## One connect attempt, one frame, no reply waited for, and no retry: a
  ## client that retried would be blocking its own exit on a daemon that by
  ## hypothesis is not there. If the connection fails — the usual case,
  ## since nothing has changed since the client gave up at startup — the
  ## observations are dropped and counted.
  ##
  ## THE ONE PLACE THIS COULD HAVE OPENED THE DATABASE, and it does not.
  ## Everything below is transport. The specification forbids a client
  ## writing the store to compensate for a missing daemon, and this is the
  ## moment at which a client would be most tempted to: it has real rows in
  ## hand, it is about to throw them away, and the file is right there.
  let plan = capture.planExitFlush()
  if not plan.attempt:
    return plan.reason
  var delivered = false
  try:
    var client = connect(endpoint)
    try:
      inc client.nextRequestId
      client.connection.sendFrame(encodeFrame(rqDeferredObservations,
        FrameFlagRequest, client.nextRequestId,
        encodeDeferredObservations(plan.message)))
      delivered = true
    finally:
      client.close()
  except CatchableError:
    delivered = false
  capture.finishExitFlush(delivered)
  plan.reason

proc deferredRecord*(label, commandStatsId: string;
                     startedAtUnixMillis, finishedAtUnixMillis: uint64;
                     finish: LeaseFinish;
                     peakRssBytes: uint64; processCount: uint32;
                     majorPageFaults = 0'u64): DeferredExecutionRecord =
  ## One buffered execution, from figures the client MEASURED about a child
  ## it ran itself. Same rule as ``reportObservation``: never a request's
  ## reserved resources, which is a number nobody measured.
  ##
  ## THE SAME ``LeaseFinish`` THE LEASED PATH SENDS, so a standalone row
  ## and an admitted row cannot describe the same death with different
  ## words -- and so the impossible states are impossible on both paths
  ## from one type rather than from two rules kept in step by hand.
  DeferredExecutionRecord(
    label: label,
    commandStatsId: commandStatsId,
    startedAtUnixMillis: startedAtUnixMillis,
    finishedAtUnixMillis: finishedAtUnixMillis,
    finish: finish,
    peakRssBytes: peakRssBytes,
    processCount: processCount,
    majorPageFaults: majorPageFaults
  )

template withLease*(session: var RunQuotaSession; request: ResourceRequest;
    body: untyped) =
  var lease {.inject.} = requestLease(session, request)
  try:
    body
  finally:
    release(lease)

# ---------------------------------------------------------------------------
# Build-wait pressure of a one-command client (`runquota run`, `runquota
# jobserver`)
# ---------------------------------------------------------------------------

type
  SingleCommandPressure* = object
    ## The build-wait pressure of a client that runs ONE command under one
    ## lease. With one command, *some* and *full* are the same thing: the
    ## command is the only ready-or-running one, so it held the invocation
    ## up exactly while it waited for its lease. Such a client knows no
    ## expected uncontended duration, so it reports the queue part only and
    ## says so (`queue_only`); while the command runs it is counted as not
    ## held up.
    ##
    ## Two reports, each covering its own stretch of wall time, so the
    ## daemon's decaying averages place the wait where it happened: one at
    ## the grant (registration to grant, the queue wait held up) and one at
    ## the end (grant to end, nothing held up).
    enabled*: bool
      ## The `pressure-reports` measurement switch, read once at start.
    registeredAt*: MonoTime
    requestedAt*: MonoTime
    requestedAtUnixMillis*: uint64
    grantedAt*: MonoTime
    granted*: bool

proc pressureReportsEnabled*(): bool =
  ## Whether this client takes build-wait pressure: the `pressure-reports`
  ## measurement, from `RUNQUOTA_MEASUREMENT` (off by default).
  measurePressureReports in clientMeasurements()

proc micros(a, b: MonoTime): uint64 =
  let ns = (b - a).inNanoseconds
  if ns <= 0: 0'u64 else: uint64(ns div 1000)

proc startSingleCommandPressure*(): SingleCommandPressure =
  ## Call right after the session is registered.
  result.enabled = pressureReportsEnabled()
  result.registeredAt = getMonoTime()
  result.requestedAt = result.registeredAt
  result.requestedAtUnixMillis = uint64(max(0'i64,
    (getTime() - fromUnix(0)).inMilliseconds))

proc noteRequested*(pressure: var SingleCommandPressure) =
  ## Call just before the lease is asked for.
  pressure.requestedAt = getMonoTime()
  pressure.requestedAtUnixMillis = uint64(max(0'i64,
    (getTime() - fromUnix(0)).inMilliseconds))

proc reportGranted*(pressure: var SingleCommandPressure;
                    session: var RunQuotaSession) =
  ## Call once the lease is granted: reports the queue wait.
  if pressure.granted:
    return
  pressure.granted = true
  pressure.grantedAt = getMonoTime()
  if not pressure.enabled:
    return
  let queued = micros(pressure.requestedAt, pressure.grantedAt)
  var report = PressureReportMessage(queueOnly: true,
    wallMicros: micros(pressure.registeredAt, pressure.grantedAt),
    someMicros: queued, fullMicros: queued)
  if queued >= 1_000_000'u64:
    report.waits.add(PressureWait(
      startedAtUnixMillis: pressure.requestedAtUnixMillis,
      lengthMillis: queued div 1000'u64, kind: pwkQueue))
  discard session.reportPressure(report)

proc reportEnded*(pressure: var SingleCommandPressure;
                  session: var RunQuotaSession) =
  ## Call when the command has ended, before the session closes: reports
  ## the running time, in which the one command held nothing up.
  if not pressure.enabled or not pressure.granted:
    return
  discard session.reportPressure(PressureReportMessage(queueOnly: true,
    wallMicros: micros(pressure.grantedAt, getMonoTime())))
