## Under `--measure=all` the overhead gate's ON arm takes every implemented
## measurement, `fleet-ship` included, and fleet shipping is on only where
## the daemon's host file has a `[fleet]` table. So an arm that takes
## `fleet-ship` gets the fleet-ship case's host file (`armHostConfig`), in
## every case that starts its own daemons.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * The rule (`armHostConfig`): the table goes to exactly the arms whose
##   measurement set holds `fleet-ship`: the ON arm under `all` and under
##   `--measure=fleet-ship`, both arms under `--baseline=fleet-ship`, and
##   neither arm otherwise. Mutation: a rule that never gives the table.
## * THE WIRING, through real daemons: `makeCase` for `reprobuild-64` under
##   `--measure=all` checks each daemon's own report of its measurements
##   against its arm (`verifyDaemonMeasurements`), so an ON daemon started
##   without the table reports `fleet-ship=off` and the case is refused at
##   the start. Mutation: `reprobuildCase` not passing the host file (the
##   case is refused: "reports fleet-ship=off, the arm configured on").
##
## NO MOCKS, EXCEPT ONE, JUSTIFIED: the engine. `makeCase` only checks that
## the engine's file names `RUNQUOTA_MEASUREMENT` (an engine built against a
## RunQuota without the switches would not); it runs the engine in rounds,
## and this test runs none. A placeholder file that names the variable stands
## in, so the test needs no Reprobuild build. The daemons are the shipped
## binary (`daemon_binary`) on real private endpoints, and the fixture is
## the real one.

when defined(linux) or defined(macosx):
  import std/[json, os, strutils, tempfiles, unittest]

  import daemon_binary

  import ../../benchmarks/lib/runquota_overhead_gate as gate

  const fixture = currentSourcePath().parentDir.parentDir.parentDir /
    "benchmarks" / "fixtures" / "reprobuild-64-actions"

  proc placeholderEngine(dir: string): string =
    ## Not an engine: a file that names the variable `makeCase` looks for.
    result = dir / "engine-placeholder"
    writeFile(result, "not an engine; names RUNQUOTA_MEASUREMENT\n")

  proc hasFleetTable(text: string): bool = "[fleet]" in text

  suite "an arm that takes fleet-ship gets the [fleet] table":
    test "the rule: exactly the arms whose measurements hold fleet-ship":
      let all = parseGateArgs(["--case=run-64"])
      check all.measure == "all"
      check hasFleetTable(armHostConfig(all, armOn))
      check armHostConfig(all, armOff) == ""
      let alone = parseGateArgs(["--case=run-64", "--measure=fleet-ship"])
      check hasFleetTable(armHostConfig(alone, armOn))
      check armHostConfig(alone, armOff) == ""
      let capture = parseGateArgs(["--case=run-64", "--measure=capture"])
      check armHostConfig(capture, armOn) == ""
      check armHostConfig(capture, armOff) == ""
      let baseline = parseGateArgs(["--case=run-64", "--measure=capture",
        "--baseline=fleet-ship"])
      check hasFleetTable(armHostConfig(baseline, armOn))
      check hasFleetTable(armHostConfig(baseline, armOff))

    test "reprobuild-64 under --measure=all starts, its ON daemon shipping " &
        "and its OFF daemon not":
      let scratch = createTempDir("rqgate-all-fleet", "")
      defer: removeDir(scratch)
      var cfg = parseGateArgs(["--case=reprobuild-64"])
      check cfg.measure == "all"
      cfg.daemonBin = daemonPath()
      cfg.engineBin = placeholderEngine(scratch)
      cfg.fixtureDir = fixture
      cfg.cpuMilli = 4000
      cfg.memoryBytes = 8'u64 shl 30
      let work = scratch / "gate"
      createDir(work)
      # Before the rule, this raised: "runquotad (on) reports
      # fleet-ship=off, the arm configured on".
      let gateCase = makeCase(cfg, work)
      defer: gateCase.stop()
      let reported = gateCase.details["daemon_reported_measurements"]
      checkpoint reported.pretty
      check reported["on"]["fleet-ship"].getStr == "on"
      check reported["off"]["fleet-ship"].getStr == "off"
      check reported["on"]["capture"].getStr == "on"
