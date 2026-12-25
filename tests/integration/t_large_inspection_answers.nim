## An inspection answer larger than one frame reaches the client.
##
## THE RULE. A frame carries at most 1 MiB. A client that says it joins
## parts gets a longer answer whole, in several frames; one that does not say
## so gets an error that names the size, and its connection stays usable.
## Before, the daemon wrote one frame the client had to refuse, so
## `runquota estimates --json` failed on a host that knew enough commands.
##
## Mutations: sending the answer in one frame fails the first case; no size
## check in the daemon's `sendResponse` fails the second.
##
## NO MOCKS. A real private `runquotad` that loads a store with thousands of
## recorded commands, the shipped CLI, and the ordinary client library, which
## plays the older client by sending the request without the parts byte.
## ISOLATION: `private_daemon_fixture`'s fresh 0700 directory and private
## endpoint policy; only processes this file started are signalled.

when defined(posix):
  import std/[json, os, strutils, unittest]

  import daemon_binary
  import private_daemon_fixture
  import runquota_client
  import runquota_core
  import runquota_ipc
  import runquota_persistence
  import runquota_protocol

  const Commands = 5_000

  proc commandName(index: int): string =
    "a-recorded-command-" & align($index, 6, '0')

  proc recordCommands(path: string) =
    let store = startEstimateStore(path, queueCapacity = Commands)
    for index in 0 ..< Commands:
      discard store.enqueueEstimateWrite(LearnedEstimateRow(
        scope: "some-session", commandStatsId: commandName(index),
        conservativeMemoryBytes: 64'u64 shl 20,
        recentPeakMemoryBytes: 32'u64 shl 20, sampleCount: 3,
        updatedUnixMillis: 1_790_000_000_000'u64))
    store.stopEstimateStore()

  proc inspectAsOlderClient(client: var RunQuotaClient;
      subject: string): RqspFrame =
    inc client.nextRequestId
    var why: Diagnostic
    let request = encodeInspectionRequest(InspectionRequestMessage(
      subject: subject))
    require client.connection.writeFrame(encodeFrame(rqInspectionRequest,
      FrameFlagRequest, client.nextRequestId, request), why) == frameWritten
    require client.connection.receiveFrame(result, why, timeoutMs = 60_000)
    check result.header.requestId == client.nextRequestId

  suite "large inspection answers":
    let root = scratchDir("rqlarge")
    let socket = root / "d.sock"
    let env = privateEnv(socket)
    let estimates = root / "est.sqlite"
    recordCommands(estimates)

    test "the store holds every recorded command before the daemon reads it":
      check loadLearnedEstimates(estimates).len == Commands

    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    let daemon = launchOwned(root, socket, env,
      daemonArgs(root, socket))

    test "the shipped CLI prints an answer of several frames whole":
      let shown = cli(env, ["estimates", "--json"])
      check shown.code == 0
      check shown.output.len > int(DefaultMaxFrameBytes)
      let answer = parseJson(shown.output)
      check answer.kind == JObject
      check shown.output.count("a-recorded-command-") >= Commands
      check commandName(0) in shown.output
      check commandName(Commands - 1) in shown.output

    test "a client that does not join parts is told why, and stays connected":
      var client = connect(unixEndpoint(socket))
      defer: client.close()
      let refused = client.inspectAsOlderClient("estimates")
      check refused.header.messageKind == rqError
      var error: ProtocolErrorMessage
      check decodeProtocolError(refused.payload, error)
      check "one frame carries at most" in error.diagnostic.message
      # The same connection still answers, in the old form.
      let small = client.inspectAsOlderClient("topology")
      check small.header.messageKind == rqInspectionResponse
      var answer: InspectionResponseMessage
      check decodeInspectionResponse(small.payload, answer)
      check not answer.inParts
      check parseJson(answer.json).kind == JObject
      # And the library's own call on it, which joins parts.
      check parseJson(client.inspectionJson("estimates")).kind == JObject

    daemon.stopOwned()
    removeDir(root)
