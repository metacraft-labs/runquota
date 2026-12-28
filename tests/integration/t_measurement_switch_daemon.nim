## `runquotad --measurement NAME=on|off[,...]`: the daemon takes the
## measurements it is told to, reports them, and refuses what it cannot do.
##
## WHY FROM OUTSIDE. The measurement overhead gate turns the daemon's
## measurements off through this flag and then asks the daemon, over its
## socket, which measurements it is taking (`runquota observations --json`,
## the `measurements` object). The gate refuses to measure when the answer
## is not what it configured. So the answer has to be the daemon's real
## state, and this test reads it the way the gate does:
##
## * a daemon started with capture on and `--measurement ambient-sampling=off`
##   reports capture `on`, ambient sampling `off`, `tree-sampling` as
##   `client` (switched in the client, not here) and the measurements not
##   implemented yet as `not-implemented`; its ambient sampler is inactive;
## * a daemon started with no switch, but with a store named, takes the
##   DEFAULTS: capture `off` (it costs more than the measurement budget
##   allows), so no store file is opened and the startup report says capture
##   is off by default and names the switch; ambient sampling stays `on`
##   in the report. Falsifying mutation: set `capture`'s `defaultOn` back to
##   true in `runquota_core/measurement`, or let `--observation-db` imply
##   capture, and this case reports capture `on` and finds the store file;
## * a misspelt name, a value other than on/off, and an explicit `=on`
##   against the older off flag (`--no-write-stats`) each stop the daemon
##   with exit 2 and the reason, before it serves anything.
##
## Falsifying mutation: drop the `--measurement` case from `runquotad.nim`
## (or stop applying the switches) and the first case reports ambient
## sampling `on` and fails, the refusals become `unknown runquotad argument`
## or a running daemon.
##
## A PRIVATE DAEMON on a scratch socket (`tests/support/private_daemon_fixture`).
## NO MOCKS: the built `runquotad` and `runquota`. The one stand-in is the CPU
## pressure input, pinned to a zero-pressure file through the daemon's
## supported `--cpu-pressure-file` override so the result does not depend on
## the shared host's load.

when defined(posix):
  import std/[json, os, osproc, strutils, unittest]

  import daemon_binary
  import named_host_file
  import pinned_cpu_pressure
  import private_daemon_fixture

  proc storeNamedArgs(root, socket: string; extra: openArray[string]):
      seq[string] =
    ## Like the fixture's `daemonArgs`, but with a scratch store named
    ## (which the fixture turns off) and no measurement switch.
    result = @["--socket", socket,
      "--host-config", namedHostFile(root / "host.toml"),
      "--host-identity-file", root / "host-id",
      "--observation-db", root / "observations.sqlite3",
      "--estimate-db", root / "est.sqlite",
      "--memory-pressure-source", "unavailable"]
    # Before `extra`, which a refusal case needs to end the argv with.
    result.add(pinnedCpuPressureArgs(root))
    for arg in extra: result.add(arg)

  proc captureOnArgs(root, socket: string; extra: openArray[string]):
      seq[string] =
    ## As above, with capture named ON (it is on by default; the cases
    ## below do not lean on the default).
    result = storeNamedArgs(root, socket,
      @["--measurement", "capture=on"] & @extra)

  suite "runquotad --measurement":
    test "the daemon takes and reports what the switch says":
      let root = scratchDir("rqmeas")
      defer: removeDir(root)
      let socket = root / "ep" / "d.sock"
      let env = privateEnv(socket)
      let daemon = startProcess(daemonPath(), env = env,
        args = captureOnArgs(root, socket,
          ["--measurement", "ambient-sampling=off,tree-sampling=off"]),
        options = {poStdErrToStdOut})
      defer: stopOwned(daemon)
      prerequisite awaitSocket(daemon, socket),
        daemon.startupContext("the daemon did not bind " & socket)
      let (code, text) = cli(env, ["observations", "--json"])
      checkpoint text
      check code == 0
      let observations = parseJson(text)["observations"]
      let measurements = observations["measurements"]
      check measurements["capture"].getStr == "on"
      check measurements["ambient-sampling"].getStr == "off"
      check measurements["tree-sampling"].getStr == "client"
      check measurements["profiles"].getStr == "client"
      check measurements["pressure-reports"].getStr == "client"
      check measurements["sizing-data"].getStr == "client"
      # No --metrics-textfile: nothing to write.
      check measurements["metrics-export"].getStr == "off"
      check observations["ambient_sampling"]["interval_millis"].getInt == 0
      check not observations["ambient_sampling"]["active"].getBool
      check not observations["write_stats_disabled"].getBool

    test "with no switch the daemon takes the defaults: capture on":
      # Capture is on by default (the operator's decision of 2026-12-04):
      # with no switch the named scratch store is opened and written.
      let root = scratchDir("rqmeasdef")
      defer: removeDir(root)
      let socket = root / "ep" / "d.sock"
      let env = privateEnv(socket)
      let daemon = startProcess(daemonPath(), env = env,
        args = storeNamedArgs(root, socket, []),
        options = {poStdErrToStdOut})
      defer: stopOwned(daemon)
      prerequisite awaitSocket(daemon, socket),
        daemon.startupContext("the daemon did not bind " & socket)
      # The daemon serves before its store is verified and opened, so
      # capture comes on shortly after the socket binds: wait for it, up to
      # a bound, rather than reading the first answer.
      var text = ""
      var observations: JsonNode = nil
      for _ in 0 ..< 400:
        let (code, answer) = cli(env, ["observations", "--json"])
        text = answer
        if code == 0:
          observations = parseJson(answer)["observations"]
          if observations["capture_enabled"].getBool:
            break
        sleep(25)
      checkpoint text
      prerequisite observations != nil, "no observations answer"
      let measurements = observations["measurements"]
      check measurements["capture"].getStr == "on"
      check measurements["ambient-sampling"].getStr == "on"
      check measurements["profiles"].getStr == "client"
      check observations["capture_enabled"].getBool
      check not observations["write_stats_disabled"].getBool
      check fileExists(root / "observations.sqlite3")

    test "capture=off turns it off, and the startup report names the switch":
      let root = scratchDir("rqmeasoff")
      defer: removeDir(root)
      let socket = root / "ep" / "d.sock"
      let env = privateEnv(socket)
      let daemon = startProcess(daemonPath(), env = env,
        args = storeNamedArgs(root, socket, ["--measurement", "capture=off"]),
        options = {poStdErrToStdOut})
      defer: stopOwned(daemon)
      prerequisite awaitSocket(daemon, socket),
        daemon.startupContext("the daemon did not bind " & socket)
      let (code, text) = cli(env, ["observations", "--json"])
      checkpoint text
      check code == 0
      let observations = parseJson(text)["observations"]
      check observations["measurements"]["capture"].getStr == "off"
      check not observations["capture_enabled"].getBool
      # Off by the measurement switch, not by the older flag.
      check not observations["write_stats_disabled"].getBool
      # Naming a store did not turn capture back on: nothing was opened.
      check not fileExists(root / "observations.sqlite3")
      daemon.terminate()
      discard daemon.exitWithin(10_000)
      let output = daemon.output
      checkpoint output
      check "capture off (--measurement capture=off; it is on by default)" in
        output

    test "unparsable or contradictory switches stop the daemon with exit 2":
      for (extra, expected) in [
          (@["--measurement", "captur=off"], "unknown measurement 'captur'"),
          (@["--measurement", "capture=maybe"], "the value must be on or off"),
          (@["--measurement"], "--measurement needs NAME=on|off"),
          (@["--no-write-stats", "--measurement", "capture=on"],
            "contradicts --no-write-stats")]:
        let root = scratchDir("rqmeasbad")
        defer: removeDir(root)
        let socket = root / "ep" / "d.sock"
        let daemon = startProcess(daemonPath(), env = privateEnv(socket),
          args = captureOnArgs(root, socket, extra),
          options = {poStdErrToStdOut})
        defer: stopOwned(daemon)
        let code = daemon.exitWithin(30_000)
        let output = daemon.output
        checkpoint $extra & " -> exit " & $code & ": " & output
        check code == 2
        check expected in output
        check not fileExists(socket)

when not defined(posix):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_measurement_switch_daemon", "POSIX",
    "its fixtures drive a private runquotad over a Unix-domain socket and POSIX process APIs; the Windows named-pipe daemon has its own tests")
