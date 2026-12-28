## `runquotad --load-limit`: the host-load ceiling from the command line, over
## the host file's `admission.load-limit`, against a real private `runquotad`.
##
## WHY A FLAG BESIDE THE KEY: clients read the host file too, and one older
## than the key refuses the whole file and goes on without cgroup placement.
## An administrator must be able to set the limit without touching the file.
##
## WHAT IS GUARDED, each with the change that turns it red:
## 1. the flag's value decides, not the file's and not the default: the flag
##    not read in `applyPredictiveKeys`;
## 2. it still decides after a reload, whose answer names the key as pinned:
##    the flag applied at start-up only, or left out of `pinnedKeys`;
## 3. `off` applies no limit at any load;
## 4. a value the file would refuse is refused, with exit status 2.
## The first case's control is the same file and load without the flag: held.
##
## NO MOCKS: the built `runquotad` and `runquota` and a real socket. The load is
## read from a file (`--load-file`), so the shared host's own load decides
## nothing.

import std/unittest

when defined(posix):
  import std/[json, os, osproc, strutils]

  import runquota_client
  import runquota_core
  import private_daemon_fixture

  let processors = float64(max(1, countProcessors()))

  type Host = object
    root, socket: string
    daemon: Process

  proc start(name: string; load: float64; flags: openArray[string]): Host =
    result.root = scratchDir(name)
    result.socket = result.root / "d.sock"
    writeFile(result.root / "host.toml",
      "schema = \"runquota.host-config.v1\"\n[admission]\nload-limit = \"2\"\n")
    writeFile(result.root / "load", formatFloat(load * processors, ffDecimal,
      2) & " 0.00 0.00 1/100 4242\n")
    result.daemon = launchOwned(result.root, result.socket,
      privateEnv(result.socket), daemonArgs(result.root, result.socket,
        @["--cpu-milli", "4000", "--memory-bytes", "4GiB",
          "--load-file", result.root / "load"] & @flags))

  proc status(host: Host): JsonNode =
    let answer = cli(privateEnv(host.socket))
    parseJson(answer.output)["admission_prediction"]["load_limit"]

  proc granted(host: Host): bool =
    ## A request that cannot wait: refused while the ceiling holds.
    sleep(600) # past the daemon's read interval
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_SOCKET", host.socket)
    var client = connectDefault()
    defer: client.close()
    var session = client.registerSession("load-limit", "1")
    try:
      var lease = session.requestLease(resourceRequest("one", milliCpu(1000),
        bytes(64'u64 * 1024'u64 * 1024'u64)))
      result = lease.active
      lease.release()
    except RunQuotaClientError:
      check "waiting on host load" in client.lastDiagnostic.message
    session.closeSession()

  suite "runquotad --load-limit":
    test "without the flag the file's limit holds":
      let host = start("rqll-file", 3.0, [])
      defer: host.daemon.stopOwned()
      check not host.granted()
      check host.status()["limit_x"].getFloat() == 2.0

    test "the flag wins over the file, also after a reload":
      let host = start("rqll-flag", 3.0, ["--load-limit", "4"])
      defer: host.daemon.stopOwned()
      check host.granted()
      check host.status()["limit_x"].getFloat() == 4.0
      let reload = cli(privateEnv(host.socket), ["config", "reload"])
      checkpoint(reload.output)
      check reload.code == 0
      check "pinned by runquotad flags" in reload.output
      check "admission.load-limit" in reload.output
      check host.granted()
      check host.status()["limit_x"].getFloat() == 4.0
      # A file --host-config named that is gone: the reload changes nothing
      # and names the path, and the flag's limit still holds.
      removeFile(host.root / "host.toml")
      let gone = cli(privateEnv(host.socket), ["config", "reload"])
      checkpoint(gone.output)
      check gone.code == 1
      check (host.root / "host.toml") in gone.output
      check host.status()["limit_x"].getFloat() == 4.0

    test "off applies no limit":
      let host = start("rqll-off", 90.0, ["--load-limit", "off"])
      defer: host.daemon.stopOwned()
      check host.granted()
      check host.status()["limit_x"].getStr() == "off"

    test "a value the file would refuse is refused":
      for value in ["0", "-1", "x", "", "1e3", "100000"]:
        checkpoint(value)
        let root = scratchDir("rqll-bad")
        let daemon = launch(root, root / "d.sock", privateEnv(root / "d.sock"),
          ["--load-limit", value])
        check daemon.exitWithin(10_000) == 2
        check "--load-limit needs a multiple" in daemon.output()
        daemon.close()
else:
  import ../support/reasoned_skip
  suite "runquotad --load-limit":
    test "the flag wins over the file, also after a reload":
      skipBecause("the fixture launches a private daemon on a Unix socket; " &
        "the flag is parsed by code every OS shares")
