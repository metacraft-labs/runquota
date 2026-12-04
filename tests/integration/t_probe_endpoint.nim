## `probeEndpoint` tells a daemon that is gone from one that is there and
## does not answer, and never waits longer than it was given.
##
## WHO DEPENDS ON THIS. `runquota daemon stop --wait` waits for the daemon it
## asked to stop to go, at most `--timeout` seconds. It used to probe with
## `daemonReachable`, which answers false on ANY failure: a daemon that
## accepted the connection and never answered the Hello was reported as
## "has stopped" with exit 0 while it was still running, and each probe could
## wait the whole handshake bound (30 s by default, unbounded when it is set
## to 0), so `--timeout 15` could take 45 s or never return.
##
## NO MOCK OF THE DAEMON. The silent peer below is not a stand-in for
## `runquotad`: it is the thing the probe must recognise, a socket that
## accepts and says nothing, which a wedged daemon is from the outside and
## which no real daemon can be made into on purpose. The answering case runs
## against the shipped `runquotad`, in `t_daemon_retirement`, which starts
## one. The silent and stale-socket cases are POSIX only: they need a
## Unix socket bound by hand, and Windows names its endpoints as pipes.

import std/[monotimes, os, times, unittest]

from runquota_ipc import endpointForPath
import runquota_client

when defined(posix):
  import std/net
  from std/posix import Stat, lstat, S_ISSOCK

proc probeRoot(name: string): string =
  ## An endpoint directory every client trusts: this process's own, with
  ## the owner-only mode of a private endpoint (`RUNQUOTA_ENDPOINT_SCOPE`
  ## below). A socket in a directory the client distrusts is refused before
  ## any connection is attempted, which is not what these cases are about.
  # Short on purpose: `Sockaddr_un_path_length` is 92 on macOS.
  result = getTempDir() / ("rq-probe-" & $getCurrentProcessId() & "-" & name)
  removeDir(result)
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

when defined(posix):
  proc listenSilently(path: string): Socket =
    ## A Unix socket at `path` with the mode a private endpoint's socket
    ## has, listening. The kernel completes a connection from the backlog;
    ## nothing ever accepts it, reads the Hello or answers it.
    result = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_IP)
    result.bindUnix(path)
    setFilePermissions(path, {fpUserRead, fpUserWrite})
    result.listen()

putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")

suite "probing a daemon endpoint":
  test "nobody listening is reported as gone":
    let root = probeRoot("none")
    defer: removeDir(root)
    check probeEndpoint(endpointForPath(root / "d.sock"), 1_000) ==
      probeNobodyListens

  test "a socket file a dead listener left behind is reported as gone":
    when defined(posix):
      let root = probeRoot("stale")
      defer: removeDir(root)
      let path = root / "d.sock"
      var listener = listenSilently(path)
      listener.close()
      var info: Stat
      # The socket file outlived its listener.
      require lstat(path.cstring, info) == 0 and S_ISSOCK(info.st_mode)
      check probeEndpoint(endpointForPath(path), 1_000) == probeNobodyListens
    else:
      echo "SKIPPED: a stale endpoint needs a Unix socket bound by hand; " &
        "Windows names its endpoints as pipes"
      skip()

  test "a peer that accepts and never answers is still there, and is " &
      "given up on within the time allowed":
    when defined(posix):
      let root = probeRoot("silent")
      defer: removeDir(root)
      let path = root / "d.sock"
      var listener = listenSilently(path)
      defer: listener.close()
      let started = getMonoTime()
      check probeEndpoint(endpointForPath(path), 300) == probeSilent
      let took = (getMonoTime() - started).inMilliseconds
      checkpoint "the probe took " & $took & " ms"
      check took >= 250        # it did wait for an answer
      check took < 10_000      # but not the 30 s handshake bound
    else:
      echo "SKIPPED: a silent peer needs a Unix socket bound by hand; " &
        "Windows names its endpoints as pipes"
      skip()

  test "a probe given no time left still tells gone from there":
    when defined(posix):
      let root = probeRoot("zero")
      defer: removeDir(root)
      let path = root / "d.sock"
      var listener = listenSilently(path)
      defer: listener.close()
      # `0` is the handshake's "unbounded"; the probe must not pass it on.
      let started = getMonoTime()
      check probeEndpoint(endpointForPath(path), 0) == probeSilent
      check (getMonoTime() - started).inMilliseconds < 10_000
    else:
      echo "SKIPPED: a silent peer needs a Unix socket bound by hand; " &
        "Windows names its endpoints as pipes"
      skip()
