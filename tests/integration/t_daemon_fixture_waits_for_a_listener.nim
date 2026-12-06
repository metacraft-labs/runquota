## THE FIXTURE'S BIND WAIT RETURNS WHEN THE SOCKET LISTENS, NOT WHEN IT EXISTS.
##
## `runquota_ipc.bindEndpoint` calls `bind(2)` -- the socket inode appears at
## the path -- then sets the socket's mode, then `listen(2)`. A `connect`
## between the first and the last is refused with `ECONNREFUSED`.
## `private_daemon_fixture.awaitSocket` used to return as soon as the inode
## existed, so a caller that connected next could land in that window, and
## on a loaded host one did: `t_build_wait_pressure` failed with
## `Connection refused` straight after a successful wait.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * While a socket is bound and not yet listening, the wait does not
##   return true, although the socket inode exists. Mutation: going back to
##   `isSocket` in `awaitSocket` -- the first case then sees `true` at once.
## * Once the socket listens, the wait returns true and a connect is
##   accepted. Mutation: a probe that never reports success.
## * A process that exits without ever listening ends the wait with false,
##   at once, even though it left its socket inode behind. Mutation:
##   dropping the `daemon.running` check -- the wait then runs out its whole
##   budget instead of returning early.
##
## WHY A STAND-IN AND NOT `runquotad`. The window in the real daemon lasts a
## `chmod` and a `listen`, microseconds on an idle host, and nothing outside
## the daemon can hold it open. Holding it open is what makes this
## deterministic instead of a race that is lost now and then. So the listener
## here is this test binary, in a helper mode that binds and then listens as
## `bindEndpoint` does -- leaving out the mode change between them, which has
## no bearing on whether a connect is accepted -- and stops between `bind`
## and `listen` until the test lets it go. The kernel state the wait is asked
## about -- a bound AF_UNIX stream socket that is not listening -- is the real
## one; only who holds it is different. The wait itself, its probe and its
## budget are the real fixture code, not stand-ins.

when defined(posix):
  import std/[net, os, osproc, times, unittest]

  import daemon_endpoint
  import private_daemon_fixture

  const
    HelperBindBudgetMillis = 30_000
      ## How long the helper gets to bind on a loaded host.
    HeldWindowBudgetMillis = 500
      ## The bind wait given while the helper holds the window. Its length
      ## does not decide the outcome: the helper cannot listen until the
      ## test creates the `go` file, so no budget makes the wait succeed.

  if paramCount() >= 3 and paramStr(1) == "--bind-then-listen-on-go":
    # The helper: bind, then wait for `go` (or exit without listening when
    # `go` is "exit"), then listen and stay until terminated.
    let path = paramStr(2)
    let go = paramStr(3)
    var socket = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
    socket.bindUnix(path)
    if go == "exit":
      quit(0)
    while not fileExists(go):
      sleep(10)
    socket.listen()
    while true:
      sleep(1000)

  proc startHelper(socket, go: string): Process =
    startProcess(getAppFilename(),
      args = ["--bind-then-listen-on-go", socket, go], options = {})

  proc awaitInode(socket: string): bool =
    var waited = 0
    while waited < HelperBindBudgetMillis:
      if isSocket(socket): return true
      sleep(25)
      waited += 25

  suite "the fixture's bind wait waits for a listener":
    test "bound but not listening: not ready; listening: ready":
      let root = scratchDir("rqlis")
      defer: removeDir(root)
      let socket = root / "l.sock"
      let go = root / "go"
      let helper = startHelper(socket, go)
      defer: stopOwned(helper)
      prerequisite awaitInode(socket), "the helper never bound " & socket
      # What the old wait answered: a socket exists ...
      check isSocket(socket)
      # ... and a connect to it now is refused, the `t_build_wait_pressure`
      # failure.
      check not endpointAcceptsConnections(socket)
      # The wait does not call that ready, and returns because its budget
      # ran out, not because the helper went away.
      check not awaitSocket(helper, socket, HeldWindowBudgetMillis)
      check helper.running
      # Let it listen: now the wait returns, and a connect is accepted.
      writeFile(go, "")
      check awaitSocket(helper, socket)
      check endpointAcceptsConnections(socket)

    test "a process that exits without listening ends the wait at once":
      let root = scratchDir("rqlix")
      defer: removeDir(root)
      let socket = root / "l.sock"
      let helper = startHelper(socket, "exit")
      defer: stopOwned(helper)
      discard helper.waitForExit(HelperBindBudgetMillis)
      prerequisite not helper.running, "the helper did not exit"
      # Its socket inode is still there, so the old wait would have said
      # ready.
      check isSocket(socket)
      let started = epochTime()
      check not awaitSocket(helper, socket)
      # The early return, not the 30 s default budget.
      check epochTime() - started < 5.0
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_daemon_fixture_waits_for_a_listener", "Linux and macOS",
    "it tests the private-daemon fixture, which waits for a Unix-domain socket")
