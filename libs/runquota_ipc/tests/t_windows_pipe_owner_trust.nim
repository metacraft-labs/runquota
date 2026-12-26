## A client refuses a Windows named pipe owned by an account it does not
## trust -- the fix for squatting on the host-wide pipe and on the per-class
## pipes.
##
## THE ATTACK THIS GUARDS AGAINST. Any local account can create a named pipe
## at an unclaimed name first (NPFS names are first-come). Before this fix,
## `connectEndpoint` opened a pipe and trusted whatever answered Hello,
## verifying nothing about who owned it -- the shared "host-wide" pipe when
## no legitimate daemon had claimed it yet, and EVERY `class-<name>` pipe on
## Windows, which no daemon here ever creates at all
## (`runquota_protocol.ClassSocketsServed`). `trustedDaemonOwnerSids` fixes
## this with two anchors that never come from the connection itself:
## `LocalSystem` (`S-1-5-18`) and this process's own account.
##
## THE FAKE PIPE IS NOT RUNQUOTA'S OWN SERVER CODE. A real attacker would not
## call `createServerPipe` either: `foreign_pipe_windows` calls
## `CreateNamedPipeW` itself and gives the pipe to `Everyone`, never this
## account and never `LocalSystem`, with a DACL that grants `Everyone` full
## access so the test's own connect attempt is never blocked by Windows's OWN
## access check before ever reaching the code under test. Making such a pipe
## needs an elevated administrator; without that these cases FAIL and say so.
##
## NO MOCKS of the code under test: the real `connectEndpoint` /
## `connectDefault`, a real named pipe, real `GetSecurityInfo`.
when defined(windows):
  import std/[os, strutils, times, unittest, winlean]

  import runquota_client
  import runquota_ipc
  import foreign_pipe_windows

  proc uniqueFakePipeName(): string =
    r"\\.\pipe\runquota-owner-trust-test-" & $getCurrentProcessId() &
      "-" & $epochTime().int64

  suite "a Windows client refuses a pipe owned by an untrusted account":
    test "connectEndpoint refuses it outright -- not ERROR_FILE_NOT_FOUND, no fallback":
      let path = uniqueFakePipeName()
      let serverHandle = plantForeignPipe(path)
      defer: discard closeHandle(serverHandle)
      let endpoint = Endpoint(kind: endpointNamedPipe, path: path)
      var refused = false
      var refusalMsg = ""
      try:
        discard connectEndpoint(endpoint)
      except EndpointTrustError as error:
        refused = true
        refusalMsg = error.msg
      except OSError as error:
        checkpoint "expected EndpointTrustError, got a plain OSError " &
          "(errorCode " & $error.errorCode & "): " & error.msg
      check refused
      check "owned by" in refusalMsg

    test "connectForClass's fallback refuses a wrongly-owned shared pipe FOR THE OWNER REASON":
      ## The SAME connectEndpoint the class-pipe path falls back to
      ## (condition 3: one CreateFileW, one check, both callers). Pointing
      ## the shared endpoint at the malicious pipe and asking for a class
      ## whose own pipe genuinely does not exist must still end in a
      ## refusal -- but ClassSocketRefusedError alone does not prove THIS
      ## check ran: a garbage pipe that never answers the handshake also
      ## ends in ClassSocketRefusedError (confirmed: this test's own
      ## refusal happens even with the owner check reverted, because
      ## `connect()`'s handshake with a non-responding fake pipe fails on
      ## its own). The message must name the owner mismatch, or this test
      ## would stay green for the wrong reason.
      let path = uniqueFakePipeName()
      let serverHandle = plantForeignPipe(path)
      defer: discard closeHandle(serverHandle)
      let endpoint = Endpoint(kind: endpointNamedPipe, path: path)
      var refusalMsg = ""
      try:
        discard connectForClass("ci", endpoint)
        fail()
      except ClassSocketRefusedError as error:
        refusalMsg = error.msg
      check "owned by" in refusalMsg

when not defined(windows):
  import ../../../tests/support/reasoned_skip
  platformUnavailable(
    "t_windows_pipe_owner_trust", "Windows",
    "it squats a Windows named pipe; POSIX endpoints are Unix-domain sockets whose owner and mode are checked elsewhere")
