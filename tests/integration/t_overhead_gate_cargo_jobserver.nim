## The overhead gate's `cargo-jobserver` case: a wide cargo test under
## `runquota jobserver`, and the check, every round, that cargo really took
## its job slots from that jobserver and from nowhere else.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * The round check (`cargoRoundProblem`): it refuses a round whose compiles
##   never overlapped (cargo took no token), one that ran wider than the
##   lease (cargo took slots from elsewhere), a grant of one slot, a grant
##   whose tokens do not match its width, tokens not given back, and a round
##   that ran another number of compiles. Mutations: dropping the lower
##   bound; dropping the upper bound.
## * The witness (`rustcConcurrency`, `bridgeTokens`, `isRealCompile`): the
##   overlap of logged compiles, an end before a start on a tie, the
##   bridge's own `--verbose` lines, and cargo's probes not counted as
##   compiles.
## * THE WIRING, through real daemons, the real `runquota` CLI and the real
##   cargo and rustc: `makeCase` runs the configuration check (the negative
##   control, with the jobserver removed, must show more compiles at once
##   than the lease; one probe per arm must pass the round check) and hands
##   back a case whose rounds pass the same check in both arms. Mutation:
##   `cargoEnv` not setting the wrapper (no compile is logged, and the case
##   is refused).
##
## NO MOCKS: the shipped binaries (`daemon_binary`), real endpoints, real
## cargo and rustc from the development shell, which are prerequisites: a
## missing one fails the test rather than skipping it. The fabricated
## bridge lines are the bridge's own `--verbose` format, used only to name
## each refusal a real run could not be made to give.
##
## THIS BINARY IS cargo's `RUSTC_WRAPPER` in the wiring test, as the gate's
## own binary is in a gate run (`serveRustcWrapper`): run so, it serves the
## compile and exits before any test starts.

when defined(linux) or defined(macosx):
  import std/[json, os, strutils, tempfiles, unittest]

  import daemon_binary

  import ../../benchmarks/lib/runquota_overhead_gate as gate

  block:
    var rustcStatus = 0
    if serveRustcWrapper(commandLineParams(), rustcStatus):
      quit(rustcStatus)

  proc tokens(width, served, returned, back: int): BridgeTokens =
    BridgeTokens(width: width, served: served, returned: returned,
      returnedOf: back)

  suite "the cargo-jobserver case's round check":
    test "a round within the lease and wider than one compile passes":
      check cargoRoundProblem(tokens(4, 3, 3, 3), (peak: 4, jobs: 32), 32) ==
        ""
      check cargoRoundProblem(tokens(4, 3, 3, 3), (peak: 2, jobs: 32), 32) ==
        ""

    test "one compile at a time: cargo took no token":
      let problem = cargoRoundProblem(tokens(4, 3, 3, 3),
        (peak: 1, jobs: 32), 32)
      check "never took a token" in problem

    test "wider than the lease: cargo took slots from elsewhere":
      let problem = cargoRoundProblem(tokens(4, 3, 3, 3),
        (peak: 5, jobs: 32), 32)
      check "somewhere other than the bridge's jobserver" in problem

    test "a one-slot grant serves no token to take":
      check "no grant of two or more" in cargoRoundProblem(
        tokens(1, 0, 0, 0), (peak: 1, jobs: 32), 32)
      check "no grant of two or more" in cargoRoundProblem(
        tokens(0, 0, -1, 0), (peak: 2, jobs: 32), 32)

    test "tokens that do not match the width, or are not all back":
      check "served 4 tokens for width 4" in cargoRoundProblem(
        tokens(4, 4, 4, 4), (peak: 4, jobs: 32), 32)
      check "did not report its tokens returned" in cargoRoundProblem(
        tokens(4, 3, -1, 0), (peak: 4, jobs: 32), 32)
      check "got 2 of 3 tokens back" in cargoRoundProblem(
        tokens(4, 3, 2, 3), (peak: 4, jobs: 32), 32)

    test "another number of compiles than the probe ran":
      check "31 compiles logged, 32 expected" in cargoRoundProblem(
        tokens(4, 3, 3, 3), (peak: 4, jobs: 31), 32)

  suite "the cargo-jobserver case's witness":
    test "overlap of logged compiles; an end sorts before a start on a tie":
      check rustcConcurrency("+ 10\n+ 20\n- 30\n+ 30\n- 40\n- 50\n") ==
        (peak: 2, jobs: 3)
      check rustcConcurrency("+ 1\n+ 2\n+ 3\n- 4\n- 5\n- 6\n") ==
        (peak: 3, jobs: 3)
      check rustcConcurrency("+ 1\n- 2\n+ 2\n- 3\n") == (peak: 1, jobs: 2)
      check rustcConcurrency("") == (peak: 0, jobs: 0)

    test "the bridge's verbose lines":
      let parsed = bridgeTokens(
        "runquota jobserver: lease 7 width 4, 3 tokens at /tmp/x/fifo: " &
          "cargo test\n   Compiling gate_c0\n" &
          "runquota jobserver: returned 3 of 3 tokens\n")
      check parsed.width == 4
      check parsed.served == 3
      check parsed.returned == 3
      check parsed.returnedOf == 3
      let none = bridgeTokens("cargo test output only\n")
      check none.width == 0
      check none.returned == -1

    test "cargo's probes are not compiles":
      check isRealCompile(["--crate-name", "gate_c3", "--edition=2021"])
      check not isRealCompile(["-", "--crate-name", "___",
          "--print=file-names"])
      check not isRealCompile(["-vV"])

    test "the fixture uses the standard library alone":
      let dir = createTempDir("rqgate-cargo-fixture", "")
      defer: removeDir(dir)
      writeCargoWorkspace(dir)
      var crates = 0
      for kind, path in walkDir(dir):
        if kind == pcDir:
          inc crates
          let manifest = readFile(path / "Cargo.toml")
          check manifest.endsWith("[dependencies]\n")
          check "use " notin readFile(path / "src" / "lib.rs").replace(
            "use super::*;", "")
      check crates == cargoCrateCount

  suite "the cargo-jobserver case, end to end":
    test "the configuration check passes and a round in each arm is " &
        "measured, with cargo's compiles inside the lease and overlapping":
      check findExe("rustc").len > 0
      check findRealCargo().len > 0
      var cfg = parseGateArgs(["--case=cargo-jobserver"])
      cfg.daemonBin = daemonPath()
      cfg.cliBin = cliPath()
      cfg.cpuMilli = 4000
      cfg.memoryBytes = 8'u64 shl 30
      let scratch = createTempDir("rqgate-cargo", "")
      defer: removeDir(scratch)
      let gateCase = makeCase(cfg, scratch)
      defer: gateCase.stop()
      let details = gateCase.details
      checkpoint details.pretty
      check details["width"].getInt == 4
      check details["dependencies"].getInt == 0
      check details["compiles_per_round"].getInt >= cargoCrateCount
      check details["config_check"]["negative_control"][
        "peak_compiles"].getInt > 4
      for (arm, round) in [(armOff, 0), (armOn, 1)]:
        let cost = gateCase.run(arm, round)
        check cost.exitStatus == 0
        check cost.cpuSeconds > 0
        let peak = details["peak_compiles_per_round"][$arm][0].getInt
        check peak >= 2
        check peak <= 4

    test "a one-slot lease is refused: it serves no token to take":
      var cfg = parseGateArgs(["--case=cargo-jobserver"])
      cfg.daemonBin = daemonPath()
      cfg.cliBin = cliPath()
      cfg.cpuMilli = 1000
      let scratch = createTempDir("rqgate-cargo-one", "")
      defer: removeDir(scratch)
      expect ValueError:
        discard makeCase(cfg, scratch)
