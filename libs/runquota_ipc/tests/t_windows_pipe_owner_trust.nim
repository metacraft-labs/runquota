## A client refuses a Windows named pipe owned by an account it does not
## trust -- the fix for the squatting half of
## `reprobuild-pm/issues/2026-11-12-the-windows-host-wide-pipe-is-neither-shared-nor-protected-against-squatting.md`
## and of ct-review's finding on the per-class pipe.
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
## call `createServerPipe` either: this file declares its own
## `CreateNamedPipeW` and builds the owning account with an SDDL string
## (`ConvertStringSecurityDescriptorToSecurityDescriptorW`, `O:WD` --
## `Everyone`, never this account and never `LocalSystem`), with a DACL
## that grants `Everyone` full access so the test's own connect attempt is
## never blocked by Windows's OWN access check before ever reaching the
## code under test.
##
## NO MOCKS of the code under test: the real `connectEndpoint` /
## `connectDefault`, a real named pipe, real `GetSecurityInfo`.
when defined(windows):
  import std/[os, strutils, times, unittest, winlean]

  import runquota_client
  import runquota_ipc

  proc createNamedPipeW(
    lpName: WideCString; dwOpenMode, dwPipeMode, nMaxInstances,
    nOutBufferSize, nInBufferSize, nDefaultTimeOut: int32;
    lpSecurityAttributes: pointer): Handle {.
    stdcall, dynlib: "kernel32.dll", importc: "CreateNamedPipeW".}
  proc convertStringSecurityDescriptorToSecurityDescriptorW(
    sddl: WideCString; revision: int32; descriptor: ptr pointer;
    size: ptr int32): WINBOOL {.
    stdcall, dynlib: "advapi32.dll",
    importc: "ConvertStringSecurityDescriptorToSecurityDescriptorW".}

  type
    SecurityAttributes = object
      length: int32
      descriptor: pointer
      inheritHandle: int32

  const
    PipeAccessDuplex = 0x00000003'i32
    FirstPipeInstance = 0x00080000'i32
    PipeTypeByte = 0'i32
    PipeUnlimitedInstances = 255'i32
    DefaultBufferSize = 4096'i32
    # Owner Everyone (WD), DACL grants Everyone generic-all (GA): a pipe no
    # legitimate RunQuota daemon would ever create, and open to any local
    # account's connect attempt -- an attacker gains nothing by being
    # choosier than this, and the test must reach the code under test's
    # OWN refusal, not Windows's.
    MaliciousOwnerSddl = "O:WDD:(A;;GA;;;WD)"

  proc uniqueFakePipeName(): string =
    r"\\.\pipe\runquota-owner-trust-test-" & $getCurrentProcessId() &
      "-" & $epochTime().int64

  proc createMaliciousPipe(path: string): Handle =
    var descriptor: pointer = nil
    var size: int32 = 0
    doAssert convertStringSecurityDescriptorToSecurityDescriptorW(
      newWideCString(MaliciousOwnerSddl), 1'i32, addr descriptor,
      addr size) != 0, "building the malicious pipe's security descriptor"
    var attrs = SecurityAttributes(length: int32(sizeof(SecurityAttributes)),
      descriptor: descriptor, inheritHandle: 0)
    result = createNamedPipeW(newWideCString(path),
      PipeAccessDuplex or FirstPipeInstance, PipeTypeByte,
      PipeUnlimitedInstances, DefaultBufferSize, DefaultBufferSize, 0'i32,
      addr attrs)
    doAssert result != INVALID_HANDLE_VALUE,
      "creating the malicious pipe: " & $osLastError()

  suite "a Windows client refuses a pipe owned by an untrusted account":
    test "connectEndpoint refuses it outright -- not ERROR_FILE_NOT_FOUND, no fallback":
      let path = uniqueFakePipeName()
      let serverHandle = createMaliciousPipe(path)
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
      let serverHandle = createMaliciousPipe(path)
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
