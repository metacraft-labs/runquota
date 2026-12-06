## How a `runquota run` or `runquota acquire` finds and uses the jobserver
## bridge it runs inside: which variable decides, what it opens, and the
## token round trip. Against real FIFOs and files in a scratch directory;
## nothing here starts a daemon.
##
## WHICH VARIABLE DECIDES. The first of `MAKEFLAGS` and `CARGO_MAKEFLAGS`
## that names any jobserver at all decides whether this process is inside
## the bridge, and only that one. A make between the bridge and this
## process that started its own jobserver rewrites `MAKEFLAGS` and leaves
## `CARGO_MAKEFLAGS` naming the bridge: falling through to it would put the
## process in a jobserver its implicit token does not belong to.
##
## A MARKER WHOSE PATH IS GONE IS NO BRIDGE, not even a nearer one: such
## variables are a bridge's leftovers (or set by hand), and the client asks
## the host. So the bridge's FIFO below is a real one.

when defined(posix):
  import std/[os, posix, tempfiles, unittest]

  import runquota_cli_support/bridge_join

  const Marker = "RUNQUOTA_JOBSERVER_FIFO"

  proc setVars(makeflags, cargo, marker: string) =
    for (name, value) in [("MAKEFLAGS", makeflags),
                          ("CARGO_MAKEFLAGS", cargo), (Marker, marker)]:
      if value.len == 0: delEnv(name) else: putEnv(name, value)

  suite "finding the bridge's jobserver":
    let markerDir = createTempDir("rqbm", "")
    let bridge = markerDir / "fifo"
    doAssert mkfifo(bridge.cstring, Mode(0o600)) == 0
    let bridgeFlags = " -j4 --jobserver-auth=fifo:" & bridge

    test "both variables naming the bridge's FIFO join it, at its width":
      setVars(bridgeFlags, bridgeFlags, bridge)
      check inheritedJobserver().fifo == bridge
      check inheritedJobserver().jobs == 4

    test "CARGO_MAKEFLAGS alone is enough when MAKEFLAGS names no jobserver":
      setVars("", bridgeFlags, bridge)
      check inheritedJobserver().fifo == bridge
      setVars(" -s -k", bridgeFlags, bridge)
      check inheritedJobserver().fifo == bridge

    test "a MAKEFLAGS naming another jobserver decides, whatever " &
        "CARGO_MAKEFLAGS says":
      # A nested make that started its own jobserver (`$(MAKE) -j2`).
      setVars(" -j2 --jobserver-auth=fifo:/tmp/GMfifo123", bridgeFlags,
        bridge)
      check inheritedJobserver().fifo == ""
      # The same with the pipe form an older make passes.
      setVars(" -j2 --jobserver-auth=3,4", bridgeFlags, bridge)
      check inheritedJobserver().fifo == ""
      setVars(" -j2 --jobserver-fds=3,4", bridgeFlags, bridge)
      check inheritedJobserver().fifo == ""

    test "no marker, no bridge":
      setVars(bridgeFlags, bridgeFlags, "")
      check inheritedJobserver().fifo == ""

    test "flags naming the bridge without the marker's FIFO do not join":
      let other = markerDir / "other"
      doAssert mkfifo(other.cstring, Mode(0o600)) == 0
      setVars(bridgeFlags, bridgeFlags, other)
      check inheritedJobserver().fifo == ""
      check inheritedJobserver().nearer

    test "a marker whose path is gone names no bridge, near or not":
      let gone = markerDir / "gone"
      let goneFlags = " -j4 --jobserver-auth=fifo:" & gone
      setVars(goneFlags, goneFlags, gone)
      check inheritedJobserver().fifo == ""
      check not inheritedJobserver().nearer
      # Under a nearer jobserver too: the marker alone made it "inside".
      setVars(" -j2 --jobserver-auth=fifo:/tmp/GMfifo123", goneFlags, gone)
      check not inheritedJobserver().nearer

    setVars("", "", "")
    removeDir(markerDir)

  suite "opening the bridge's FIFO":
    let dir = createTempDir("rqbj", "")
    setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})

    test "a regular file at the path is not used, and not written":
      let path = dir / "regular"
      writeFile(path, "ABCDEFGH")
      let fd = openBridgeFifo(path)
      if fd >= 0: discard posix.close(fd)
      check fd < 0
      check readFile(path) == "ABCDEFGH"

    test "a missing path is not used":
      check openBridgeFifo(dir / "gone") < 0

    test "tokens taken from a FIFO are written back as they were":
      let path = dir / "fifo"
      check mkfifo(path.cstring, Mode(0o600)) == 0
      # The bridge's side: kept open read-write, as the bridge keeps it.
      let bridgeFd = posix.open(path.cstring, O_RDWR or O_NONBLOCK)
      check bridgeFd >= 0
      check posix.write(bridgeFd, "abc".cstring, 3) == 3
      var tokens = BridgeTokens(fd: openBridgeFifo(path))
      check tokens.fd >= 0
      # Five wanted, three free: it takes the three and does not wait for
      # more than its short wait.
      check tokens.takeTokens(5, waitMillis = 50)
      check tokens.held == "abc"
      tokens.giveTokensBack()
      check tokens.fd < 0
      var buffer: array[16, char]
      check posix.read(bridgeFd, addr buffer[0], buffer.len) == 3
      discard posix.close(bridgeFd)

    removeDir(dir)
else:
  import ../support/reasoned_skip
  platformUnavailable("t_bridge_join", "POSIX",
    "a bridge's jobserver is a FIFO only on POSIX; Windows bridges use a " &
    "named semaphore, which these clients do not join")
