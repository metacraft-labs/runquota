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
  import std/[os, unittest]

  import runquota_client
  import runquota_ipc
  import windows_daemon_fixture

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
