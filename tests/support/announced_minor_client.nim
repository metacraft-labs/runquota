## A client that announces a protocol minor of the caller's choice.
##
## What a daemon does for an older client goes by the minor in that client's
## `Hello`, so this build's codec with another number in it stands for one.
## A daemon's answer is decoded by this build, which reads more than the
## older client does: a case must check what the answer leaves out.
##
## Not a test: the runners take only files named `t*.nim`.

import std/[options, os]

import runquota_client
import runquota_core
import runquota_ipc
import runquota_protocol

proc connectAnnouncing*(socket: string; minor: uint16): RunQuotaClient =
  ## A client whose `Hello` announces `minor` and that sends what a client
  ## of that minor sends.
  var connection = connectEndpoint(endpointForPath(socket))
  connection.sendFrame(encodeFrame(rqHello, FrameFlagRequest, 1'u64,
    encodeHello(HelloMessage(clientName: "older", clientVersion: "0",
      minProtocolMajor: RqspProtocolMajor,
      maxProtocolMajor: RqspProtocolMajor,
      processId: uint64(getCurrentProcessId()),
      userId: uint64(currentProcessOwnerId().get),
      desiredCapabilities: "m1-lease " & clientMinorAnnouncement(minor)))))
  var frame: RqspFrame
  var why = okDiagnostic()
  if not connection.receiveFrame(frame, why, 5000):
    raise newException(IOError, why.message)
  var ok: HelloOkMessage
  if not decodeHelloOk(frame.payload, ok):
    raise newException(IOError, "no HelloOk")
  result = RunQuotaClient(connection: connection, nextRequestId: 1'u64,
    state: csConnected, daemonId: ok.daemonId, flow: ok.flow,
    capabilities: ok.capabilities, daemonRunId: ok.daemonRunId)
  result.capabilities.protocolMinor =
    min(result.capabilities.protocolMinor, minor)
