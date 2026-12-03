## The overhead gate's `--switch=memory-fit`: its arms differ by exactly the
## memory-heavy grant rule, and it refuses to run when its ON arm's daemon
## takes no host memory sample (reprobuild-pm
## `spec/Build-Engine-And-Scheduler.md` § "Memory pressure feedback": "The
## overhead gate measures it before the default changes").
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * The arms (`memoryFitDaemonArgs`): both count every request as
##   memory-heavy, and only the source differs. Mutation: the ON arm given
##   the OFF arm's source.
## * The check (`memoryFitConfigProblem`): it accepts the ON arm only with
##   the fit rule and at least one sample, and the OFF arm only without the
##   rule. Mutation: a check that accepts any report.
## * THE WIRING, through real daemons and the real `runquota` CLI:
##   `makeCase` for `run-64 --switch=memory-fit` starts both arms' private
##   daemons with those flags and host file, runs one probe action per arm,
##   and hands back a case only when each daemon's own pressure report
##   matches its arm. Mutation: `run64Case` not passing the flags (both
##   arms then use the host source and the OFF arm reports the rule, so the
##   case is refused).
##
## NO MOCKS: the shipped binaries (`daemon_binary`), real endpoints; the
## fabricated reports in the check's case are the daemon's JSON shape, used
## only to name each refusal the real daemons could not be made to give.
## Linux and macOS: the rule exists only there.

when defined(linux) or defined(macosx):
  import std/[json, os, strutils, tempfiles, unittest]

  import daemon_binary

  import ../../benchmarks/lib/runquota_overhead_gate as gate

  proc gateConfig(): GateConfig =
    result = parseGateArgs(["--case=run-64", "--switch=memory-fit"])
    result.daemonBin = daemonPath()
    result.cliBin = cliPath()
    result.cpuMilli = 4000
    result.memoryBytes = 8'u64 shl 30

  suite "the overhead gate's memory-fit switch":
    test "the arms differ by the source alone":
      let off = memoryFitDaemonArgs(armOff)
      let on = memoryFitDaemonArgs(armOn)
      check off == @["--memory-pressure-heavy-bytes", "1",
        "--memory-pressure-source", "unavailable"]
      check on == @["--memory-pressure-heavy-bytes", "1",
        "--memory-pressure-source", "host"]
      check "floor_bytes = 0" in MemoryFitHostConfig
      check "warning = \"100\"" in MemoryFitHostConfig

    test "the check refuses a vacuous ON arm and a rule in the OFF arm":
      let ruled = %*{"fit_rule": true, "samples": 1, "available": true}
      let unsampled = %*{"fit_rule": true, "samples": 0, "available": true}
      let none = %*{"level": "pressureUnavailable", "available": false,
        "source": "configured-unavailable"}
      check memoryFitConfigProblem([none, ruled]) == ""
      check "does not apply" in memoryFitConfigProblem([none, none])
      check "no host memory sample" in memoryFitConfigProblem([none, unsampled])
      check "OFF arm" in memoryFitConfigProblem([ruled, ruled])

    test "run-64 starts arms that differ by the rule, and verifies them":
      let scratch = createTempDir("rqgmf", "")
      defer: removeDir(scratch)
      let gateCase = makeCase(gateConfig(), scratch)
      defer: gateCase.stop()
      let fit = gateCase.details["memory_fit"]
      checkpoint $fit
      check fit["probe_pressure"]["on"]["fit_rule"].getBool
      check fit["probe_pressure"]["on"]["samples"].getInt >= 1
      check fit["probe_pressure"]["on"]["source"].getStr in
        ["linux-proc-meminfo", "macos-host-statistics"]
      check not fit["probe_pressure"]["off"]{"fit_rule"}.getBool(false)
      check fit["probe_pressure"]["off"]["source"].getStr ==
        "configured-unavailable"

when not (defined(linux) or defined(macosx)):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_overhead_gate_memory_fit", "Linux and macOS",
    "the memory-heavy grant rule exists only on Linux and macOS")
