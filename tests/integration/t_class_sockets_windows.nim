## `connectForClass`'s Windows fallback, against a REAL daemon that serves no
## class sockets at all (`ClassSocketsServed = defined(linux)`: never true
## here).
##
## THE BUG. `classSocketExists` cannot list a named pipe cheaply, so its
## `endpointNamedPipe` arm always answers `true` and defers to the connect
## attempt -- its own comment says a missing pipe there (`ERROR_FILE_NOT_FOUND`)
## "is the shared-socket case". `connectForClass`'s `except OSError` handler
## did not read that far: it turned EVERY `OSError` from the class-pipe
## connect, including `ERROR_FILE_NOT_FOUND`, into a `ClassSocketRefusedError`
## -- the same refusal a host that actually denies the class would raise. On
## Windows, naming ANY `RUNQUOTA_CLASS` then refused the connection outright,
## never falling back to the shared endpoint a real daemon was serving right
## there.
##
## NO MOCKS: a real `runquotad` (`windows_daemon_fixture`, a named pipe no
## other run collides with), asked to connect for a class it was never told
## to serve.
when defined(windows):
  import std/[os, osproc, strutils, unittest, winlean]

  import runquota_client
  import runquota_ipc
  import windows_daemon_fixture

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
    # Owner Everyone (WD), DACL grants Everyone generic-all (GA): what any
    # local account can squat the class pipe's name with, same as
    # `t_windows_pipe_owner_trust.nim`'s malicious pipe.
    MaliciousOwnerSddl = "O:WDD:(A;;GA;;;WD)"

  proc squatClassPipe(path: string): Handle =
    var descriptor: pointer = nil
    var size: int32 = 0
    doAssert convertStringSecurityDescriptorToSecurityDescriptorW(
      newWideCString(MaliciousOwnerSddl), 1'i32, addr descriptor,
      addr size) != 0, "building the squatted class pipe's security descriptor"
    var attrs = SecurityAttributes(length: int32(sizeof(SecurityAttributes)),
      descriptor: descriptor, inheritHandle: 0)
    result = createNamedPipeW(newWideCString(path),
      PipeAccessDuplex or FirstPipeInstance, PipeTypeByte,
      PipeUnlimitedInstances, DefaultBufferSize, DefaultBufferSize, 0'i32,
      addr attrs)
    doAssert result != INVALID_HANDLE_VALUE,
      "creating the squatted class pipe: " & $osLastError()

  suite "connectForClass falls back to the shared pipe on Windows":
    test "a class pipe that was never created connects through the shared endpoint instead of being refused":
      var daemon = startDaemon("rqm-class-win", 4000)
      defer: stop(daemon)
      let endpoint = Endpoint(kind: endpointNamedPipe, path: daemon.pipe)
      var client: RunQuotaClient
      var refused = false
      var refusalMsg = ""
      try:
        client = connectForClass("ci", endpoint)
      except ClassSocketRefusedError as error:
        refused = true
        refusalMsg = error.msg
      if refused:
        checkpoint "connectForClass refused the class instead of falling " &
          "back to the shared pipe: " & refusalMsg
        fail()
      else:
        defer: client.close()
        check client.state == csConnected

    test "a class whose name is actually invalid is still refused (the fallback is not a blanket pass)":
      var daemon = startDaemon("rqm-class-win-bad", 4000)
      defer: stop(daemon)
      let endpoint = Endpoint(kind: endpointNamedPipe, path: daemon.pipe)
      expect ClassSocketRefusedError:
        discard connectForClass("has a space", endpoint)

    test "a squatted class pipe is refused outright, never falling back to the legitimate shared daemon behind it":
      ## ct-review's re-read: the earlier adversarial test
      ## (`t_windows_pipe_owner_trust.nim`) squats the SHARED pipe itself;
      ## this pins the other half -- a squatted CLASS pipe in front of a
      ## real, otherwise-healthy daemon serving the shared endpoint right
      ## there. `connectForClass`'s owner-mismatch path
      ## (`requireTrustedPipeOwner` raising `EndpointTrustError`, whose
      ## `errorCode` stays 0) never matches the `ERROR_FILE_NOT_FOUND`/
      ## `ERROR_PATH_NOT_FOUND` check that triggers `fallbackToSharedEndpoint`,
      ## so the legitimate daemon is never dialed for this class at all --
      ## proven below by the refusal message, which `fallbackToSharedEndpoint`
      ## only ever adds to AFTER it has tried and failed to reach the shared
      ## endpoint (`runquota_client.nim`'s own text, "and no daemon
      ## answered at the shared endpoint ... either").
      var daemon = startDaemon("rqm-class-win-squat", 4000)
      defer: stop(daemon)
      let endpoint = Endpoint(kind: endpointNamedPipe, path: daemon.pipe)
      let classPipePath = classSocketPathFor(daemon.pipe, "ci",
        endpointNamedPipe)
      let squatter = squatClassPipe(classPipePath)
      defer: discard closeHandle(squatter)
      var refusalMsg = ""
      try:
        discard connectForClass("ci", endpoint)
        fail()
      except ClassSocketRefusedError as error:
        refusalMsg = error.msg
      checkpoint "refusal: " & refusalMsg
      check "owned by" in refusalMsg
      check "no daemon answered at the shared endpoint" notin refusalMsg
      # The legitimate daemon behind the squatter was never touched by this
      # attempt: still alive, still answering, and nothing it never leased
      # got recorded as leased.
      let stillRunning = daemon.process.running
      check stillRunning
      check noLeases(daemon)

when not defined(windows):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_class_sockets_windows", "Windows",
    "it tests connectForClass's named-pipe fallback, which exists only on Windows")
