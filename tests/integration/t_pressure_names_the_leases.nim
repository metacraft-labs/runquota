## `runquota pressure` names the running leases with what they use, through the
## shipped daemon and command. `t_lease_use` judges the words and figures; this
## shows that the request reaches them.
##
## WHAT IS GUARDED, each with the change that turns it red:
## * the answer carries the running lease: the reading before the daemon's lock
##   (`prepareLeaseUse`) not called;
## * with `lease-cpu` on, the reader thread runs, so a CPU figure appears: the
##   thread not started;
## * the daemon still ends in good time with that thread running: not told to
##   stop;
## * an answer for one group stays without them.
##
## NO MOCKS: a private `runquotad`, the `runquota` CLI and a `sleep`.

import ../support/reasoned_skip

when defined(linux):
  import std/[json, monotimes, os, osproc, streams, strtabs, strutils, times,
    unittest]

  import daemon_binary
  import private_daemon_fixture

  suite "runquota pressure and the running leases":
    test "a running lease is in the answer, with its CPU figure":
      let root = scratchDir("rqpnl")
      let socket = root / "rq.sock"
      let env = privateEnv(socket)
      let daemon = launchOwned(root, socket, env, daemonArgs(root, socket,
        ["--cpu-milli", "2000", "--memory-bytes", $(1 shl 30),
          "--measurement", "lease-cpu=on"]), what = "the private daemon")
      var stopped = false
      defer:
        if not stopped: stopOwned(daemon)
      let step = startProcess(cliPath(), workingDir = root, env = env,
        args = ["run", "--mem", "256M", "--label", "held-by-the-test", "--",
          "sleep", "150"], options = {poStdErrToStdOut})
      defer: step.close()
      defer:
        if step.running: step.terminate()
        discard step.waitForExit(20_000)

      var lease: JsonNode
      for _ in 0 ..< 60:
        let answer = parseJson(cli(env, ["pressure", "--json"]).output)
        check answer["lease_use"]["cpu_measured"].getBool
        let leases = answer["lease_use"]["leases"]
        if leases.len == 1:
          lease = leases[0]
          if lease["cpu_millis"].kind == JInt: break
        # The first CPU reading is taken when the daemon starts and the next a
        # minute later, so this may take that long.
        sleep(1500)
      # Not `check lease != nil`: that prints the value, and nil has none.
      let found = lease != nil
      check found
      if found:
        checkpoint($lease)
        check lease["label"].getStr == "held-by-the-test"
        check lease["reserved_bytes"].getBiggestInt == 256 * 1024 * 1024
        check lease["used_bytes"].getBiggestInt > 0
        check lease["cpu_millis"].kind == JInt
        check lease["state"].getStr == "new"
      let text = cli(env, ["pressure"]).output
      checkpoint(text)
      check "leases, the largest unused memory first:" in text
      check "held-by-the-test" in text
      check not parseJson(cli(env, ["pressure", "--json", "--group",
        "other"]).output).hasKey("lease_use")

      step.terminate()
      check step.waitForExit(20_000) != -1
      let began = getMonoTime()
      stopOwned(daemon)
      stopped = true
      check (getMonoTime() - began).inSeconds < 8
else:
  platformUnavailable("t_pressure_names_the_leases", "Linux",
    "the leases' use is read from Linux's process files and cgroups")
