## Table-driven tests of the `runquota run` width adapters and of the
## argument/width/stats-key rules around them.
##
## NO MOCKS. The adapters are pure functions of `(argv, grant)`, so every
## case is a command line in and a command line out; nothing here starts a
## process. (The behaviour of the resulting command lines against real tools
## is covered by `tests/integration/t_run_command.nim`.)
import std/[os, strutils, unittest]

import runquota_core
import runquota_cli_support/run_adapters
import runquota_cli_support/run_command
import runquota_cli_support/verb_help

proc adapt(adapterName: string; line: string; grant: int): string =
  ## Applies the NAMED adapter to a whitespace-separated command line and
  ## returns the result joined by spaces.
  let argv = line.splitWhitespace()
  let index = findAdapter(adapterName)
  doAssert index >= 0, "no adapter " & adapterName
  applyAdapter(registry()[index], argv, grant).argv.join(" ")

proc detected(line: string): string =
  let index = detectAdapter(line.splitWhitespace())
  if index < 0: "" else: registry()[index].name

type Case = tuple[adapter, input: string; grant: int; want: string]

suite "adapter command-line rewriting":
  test "every adapter adds its flag, or respects and caps the user's":
    let cases: seq[Case] = @[
      # nim
      ("nim", "nim c x.nim", 3, "nim c --parallelBuild:3 x.nim"),
      ("nim", "nim cpp -d:release x.nim", 4,
        "nim cpp --parallelBuild:4 -d:release x.nim"),
      ("nim", "nim c --parallelBuild:2 x.nim", 3,
        "nim c --parallelBuild:2 x.nim"),
      ("nim", "nim c --parallelBuild:16 x.nim", 3,
        "nim c --parallelBuild:3 x.nim"),
      ("nim", "nim c --parallelBuild:0 x.nim", 3,
        "nim c --parallelBuild:3 x.nim"),
      ("nim", "nim c --parallelBuild=9 x.nim", 3,
        "nim c --parallelBuild=3 x.nim"),
      ("nim", "nim --hints:off c x.nim", 2,
        "nim --hints:off c --parallelBuild:2 x.nim"),
      # go
      ("go", "go build ./...", 3, "go build -p 3 ./..."),
      ("go", "go test ./... -run X", 2, "go test -p 2 ./... -run X"),
      ("go", "go build -p 2 ./...", 3, "go build -p 2 ./..."),
      ("go", "go build -p 12 ./...", 3, "go build -p 3 ./..."),
      ("go", "go build -p=12 ./...", 3, "go build -p=3 ./..."),
      ("go", "go test ./... -args -p 99", 3,
        "go test -p 3 ./... -args -p 99"),
      # cargo nextest: `-j` is the test count, `--build-jobs` the
      # compile's job count; each is added or capped on its own.
      ("nextest", "cargo nextest run", 4,
        "cargo nextest run --build-jobs 4 -j 4"),
      ("nextest", "cargo +nightly nextest run -p foo", 4,
        "cargo +nightly nextest run --build-jobs 4 -j 4 -p foo"),
      ("nextest", "cargo nextest run -j 2", 4,
        "cargo nextest run --build-jobs 4 -j 2"),
      ("nextest", "cargo nextest run -j 64", 4,
        "cargo nextest run --build-jobs 4 -j 4"),
      ("nextest", "cargo nextest run -j64", 4,
        "cargo nextest run --build-jobs 4 -j4"),
      ("nextest", "cargo nextest run --test-threads=99", 4,
        "cargo nextest run --build-jobs 4 --test-threads=4"),
      ("nextest", "cargo nextest run --jobs 64", 4,
        "cargo nextest run --build-jobs 4 --jobs 4"),
      ("nextest", "cargo nextest run -j num-cpus", 4,
        "cargo nextest run --build-jobs 4 -j 4"),
      ("nextest", "cargo nextest run -- -j 99", 4,
        "cargo nextest run --build-jobs 4 -j 4 -- -j 99"),
      ("nextest", "cargo nextest run --build-jobs 2", 4,
        "cargo nextest run -j 4 --build-jobs 2"),
      ("nextest", "cargo nextest run --build-jobs 16 -j 3", 4,
        "cargo nextest run --build-jobs 4 -j 3"),
      ("nextest", "cargo nextest run --build-jobs=0", 4,
        "cargo nextest run -j 4 --build-jobs=4"),
      ("nextest", "cargo nextest run -- --build-jobs 99", 4,
        "cargo nextest run --build-jobs 4 -j 4 -- --build-jobs 99"),
      # Playwright
      ("playwright", "playwright test", 2, "playwright test --workers=2"),
      ("playwright", "npx playwright test a.spec.ts", 3,
        "npx playwright test --workers=3 a.spec.ts"),
      ("playwright", "pnpm exec playwright test --workers=1", 3,
        "pnpm exec playwright test --workers=1"),
      ("playwright", "playwright test --workers=50%", 3,
        "playwright test --workers=3"),
      ("playwright", "playwright test --workers 10", 3,
        "playwright test --workers 3"),
      ("playwright", "playwright test -j8", 3, "playwright test -j3"),
      # nix: jobs x cores never exceeds the grant
      ("nix", "nix build .#x", 4, "nix build --max-jobs 1 --cores 4 .#x"),
      ("nix", "nix --extra-experimental-features nix-command build .#x", 4,
        "nix --extra-experimental-features nix-command build --max-jobs 1 " &
        "--cores 4 .#x"),
      ("nix", "nix-build default.nix", 4,
        "nix-build --max-jobs 1 --cores 4 default.nix"),
      ("nix", "nix build --max-jobs 2 .#x", 4,
        "nix build --cores 2 --max-jobs 2 .#x"),
      ("nix", "nix build --max-jobs 100 .#x", 4,
        "nix build --cores 1 --max-jobs 4 .#x"),
      ("nix", "nix build --max-jobs auto .#x", 4,
        "nix build --cores 4 --max-jobs 1 .#x"),
      ("nix", "nix build --cores 2 .#x", 4,
        "nix build --max-jobs 1 --cores 2 .#x"),
      ("nix", "nix build --cores 0 .#x", 4,
        "nix build --max-jobs 1 --cores 4 .#x"),
      ("nix", "nix build --cores=64 .#x", 4,
        "nix build --max-jobs 1 --cores=4 .#x"),
      ("nix", "nix build -j 2 --cores 8 .#x", 4,
        "nix build -j 2 --cores 2 .#x"),
      # pnpm
      ("pnpm", "pnpm -r run build", 3,
        "pnpm --workspace-concurrency=3 -r run build"),
      ("pnpm", "pnpm run build -- --foo", 3,
        "pnpm --workspace-concurrency=3 run build -- --foo"),
      ("pnpm", "pnpm -r --workspace-concurrency=2 run build", 3,
        "pnpm -r --workspace-concurrency=2 run build"),
      ("pnpm", "pnpm -r --workspace-concurrency=20 run build", 3,
        "pnpm -r --workspace-concurrency=3 run build"),
      ("pnpm", "pnpm -r --workspace-concurrency=0 run build", 3,
        "pnpm -r --workspace-concurrency=3 run build"),
      # yarn (Yarn 2+ foreach only)
      ("yarn", "yarn workspaces foreach -A run build", 3,
        "yarn workspaces foreach --jobs 3 -A run build"),
      ("yarn", "yarn workspaces foreach -p -j 2 run build", 3,
        "yarn workspaces foreach -p -j 2 run build"),
      ("yarn", "yarn workspaces foreach -p --jobs 20 run build", 3,
        "yarn workspaces foreach -p --jobs 3 run build"),
      ("yarn", "yarn workspaces foreach -A run test -j 99", 3,
        "yarn workspaces foreach --jobs 3 -A run test -j 99"),
      # not recognised or no knob: unchanged
      ("yarn", "yarn install", 3, "yarn install"),
      ("npm", "npm run build --workspaces", 3, "npm run build --workspaces"),
      ("nim", "nim --version", 3, "nim --version"),
      ("go", "go mod tidy", 3, "go mod tidy"),
      ("nix", "nix develop", 3, "nix develop"),
      ("nextest", "cargo build", 3, "cargo build")]
    for (name, input, grant, want) in cases:
      check adapt(name, input, grant) == want

  test "detection picks the right adapter, and none for anything else":
    let table = [
      ("nim c x.nim", "nim"),
      ("/usr/bin/go build ./...", "go"),
      ("cargo nextest run", "nextest"),
      ("cargo test", ""),
      ("nix build .#x", "nix"),
      ("nix-build", "nix"),
      ("nix develop", ""),
      ("pnpm -r build", "pnpm"),
      ("pnpm exec playwright test", "playwright"),
      ("npx playwright test", "playwright"),
      ("playwright test", "playwright"),
      ("yarn workspaces foreach run x", "yarn"),
      ("yarn build", ""),
      ("npm run x", "npm"),
      ("make -j4", ""),
      ("./build.sh", "")]
    for (line, want) in table:
      check detected(line) == want
    check baseName("C:\\tools\\Go.EXE") == "go"

  test "the grant is never exceeded by what an adapter emits":
    # A property over grants 1..16 for the flag a user could set too wide.
    for grant in 1 .. 16:
      check adapt("go", "go build -p 1000 ./...", grant) ==
        "go build -p " & $grant & " ./..."
      let nixLine = adapt("nix", "nix build --max-jobs 7 --cores 9 .#x", grant)
      let words = nixLine.splitWhitespace()
      let jobs = parseInt(words[words.find("--max-jobs") + 1])
      let cores = parseInt(words[words.find("--cores") + 1])
      check jobs * cores <= grant

  test "an unrecognised command is passed through with a note":
    let outcome = applyAdapter(registry()[findAdapter("go")],
      @["make", "-j8"], 3)
    check outcome.argv == @["make", "-j8"]
    check not outcome.applied
    check outcome.notes.len == 1

  test "the registry lists every adapter":
    let text = renderAdapterList()
    for name in ["nim", "go", "nextest", "nix", "pnpm", "yarn", "playwright",
        "npm", "none"]:
      check name in text

suite "run argument rules":
  test "width syntax":
    var lo, pref: int
    check parseWidthRange("3", lo, pref) and lo == 3 and pref == 3
    check parseWidthRange("2:6", lo, pref) and lo == 2 and pref == 6
    check parseWidthRange("2:", lo, pref) and lo == 2 and pref == 0
    check parseWidthRange(":6", lo, pref) and lo == 1 and pref == 6
    for bad in ["", "0", "-1", "a", "6:2", "1:0", "1:2:3", "3x"]:
      check not parseWidthRange(bad, lo, pref)

  test "options":
    var options: RunOptions
    var error = ""
    check parseRunArgs(@["--width", "3", "--stats-key", "k", "--", "nim", "c"],
      options, error)
    check options.minWidth == 3 and options.preferredWidth == 3
    check options.statsKey == "k"
    check options.command == @["nim", "c"]
    # The command's own flags after `--` are never read.
    check parseRunArgs(@["--", "go", "--cap", "--width", "9"], options, error)
    check not options.cap and options.command.len == 4
    check not parseRunArgs(@["--width", "3"], options, error)
    check not parseRunArgs(@["--bogus", "--", "x"], options, error)
    check not parseRunArgs(@["--adapter", "nosuch", "--", "x"], options, error)
    check parseRunArgs(@["--adapter", "list"], options, error)
    check options.listAdapters
    # `--state-dependent-peak` is a switch, off unless given.
    check parseRunArgs(@["--", "cargo", "build"], options, error)
    check not options.stateDependentPeak
    check parseRunArgs(@["--state-dependent-peak", "--", "cargo", "build"],
      options, error)
    check options.stateDependentPeak
    check options.command == @["cargo", "build"]

  test "--label names the lease and never enters the stats key":
    var options: RunOptions
    var error = ""
    # Absent: the default label, and the key as before.
    check parseRunArgs(@["--stats-key", "k", "--", "/bin/sh", "-c", "x"],
      options, error)
    check options.label == ""
    check runLeaseLabel(options) == "run sh"
    check runStatsKey(options, "/work/proj") == "k"
    # Given: the label replaces the default; the key is unchanged, given or
    # derived.
    check parseRunArgs(@["--stats-key", "k", "--label", "job-1", "--",
      "/bin/sh", "-c", "x"], options, error)
    check runLeaseLabel(options) == "job-1"
    check runStatsKey(options, "/work/proj") == "k"
    var plain, labelled: RunOptions
    check parseRunArgs(@["--", "cargo", "test"], plain, error)
    check parseRunArgs(@["--label", "nightly:2/x@y.z_w", "--", "cargo",
      "test"], labelled, error)
    check runStatsKey(labelled, "/work/proj") ==
      runStatsKey(plain, "/work/proj")
    check "nightly" notin runStatsKey(labelled, "/work/proj")
    # The form: 1 to 80 bytes of letters, digits and . _ : / @ -.
    check runLabelProblem("Job_1.a:b/c@d-e") == ""
    check runLabelProblem(repeat('a', RunLabelMaxBytes)) == ""
    for bad in ["", "a b", "x;y", "x|y", "x&y", "x>y", "x\ny", "a*", "$x",
                "`x`", "\xC3\xA9", repeat('a', RunLabelMaxBytes + 1)]:
      check runLabelProblem(bad).len > 0
      check not parseRunArgs(@["--label", bad, "--", "true"], options, error)
      check error.startsWith("--label")
      # The refused text is not repeated in the message.
      if bad.len > 2: check bad notin error
    check not parseRunArgs(@["--label"], options, error)

  test "--io-class declares the class; absent, nothing is declared":
    # Beside the learned I/O class, `runquota run` gains
    # `--io-class normal|io-heavy|exclusive-io` for an explicit choice.
    var options: RunOptions
    var error = ""
    check parseRunArgs(@["--", "x"], options, error)
    check not options.ioClassDeclared
    for (spelled, io) in [("normal", ioNormal), ("io-heavy", ioHeavy),
                          ("exclusive-io", ioExclusive)]:
      check parseRunArgs(@["--io-class", spelled, "--", "x"], options, error)
      check options.ioClassDeclared
      check options.ioClass == io
    check not parseRunArgs(@["--io-class", "heavy", "--", "x"], options, error)
    check "normal, io-heavy or exclusive-io" in error
    check not parseRunArgs(@["--io-class"], options, error)

  test "the width ladder asks widest first and ends at MIN":
    check widthLadder(8, 1) == @[8, 4, 2, 1]
    check widthLadder(8, 3) == @[8, 4, 3]
    check widthLadder(3, 3) == @[3]
    check widthLadder(1, 1) == @[1]

  test "the client asks for the default or PREF; the daemon learns":
    var options: RunOptions
    var error = ""
    doAssert parseRunArgs(@["--", "x"], options, error)
    check preferredWidthFor(options) == defaultPreferredWidth()
    doAssert parseRunArgs(@["--width", "5:", "--", "x"], options, error)
    check preferredWidthFor(options) >= 5

  test "stats key derives from the program and the project of the cwd":
    let root = getTempDir() / ("rq-run-key-" & $getCurrentProcessId())
    createDir(root / "proj" / ".git")
    createDir(root / "proj" / "sub" / "deep")
    defer: removeDir(root)
    check deriveStatsKey(@["/usr/bin/nim", "c"], root / "proj" / "sub" /
        "deep") ==
      "run/nim@proj"
    check deriveStatsKey(@["go"], root / "proj") == "run/go@proj"

suite "what a client inside a jobserver bridge does with an adapter":
  # Inside a bridge a client takes tokens only for a command it gives its
  # width explicitly. A tool that is itself a jobserver client (cargo, under
  # `cargo nextest`) takes the bridge's tokens through `CARGO_MAKEFLAGS`;
  # a client that also took them for it would leave cargo waiting for tokens
  # the client holds, so such a command is passed through unchanged.
  proc use(line: string): BridgeWidthUse =
    let argv = line.splitWhitespace()
    widthUseInsideBridge(detectAdapter(argv), argv)

  test "an explicit width flag takes tokens; a jobserver client does not":
    check use("nim c --hints:off main.nim") == bwuExplicit
    check use("go test ./...") == bwuExplicit
    check use("cargo nextest run --workspace") == bwuJobserverClient
    check use("cargo +nightly nextest run") == bwuJobserverClient
    # No adapter at all: the command reaches the bridge itself.
    check use("make -C sub all") == bwuNoAdapter
    # An adapter that recognises nothing here bounds nothing either.
    check use("npm run build") == bwuNoAdapter

suite "cargo nextest inside a jobserver bridge":
  # Its build phase is cargo, a jobserver client that takes the bridge's
  # tokens itself, so `--build-jobs` is left as written. Its test phase is
  # nextest's own runner, which is not one, so the client still bounds it:
  # `-j` is inserted, or an explicit test-thread count capped, at the width
  # the client holds.
  proc insideBridge(line: string; width: int): string =
    let argv = line.splitWhitespace()
    applyAdapterInsideBridge(registry()[detectAdapter(argv)], argv,
      width).argv.join(" ")

  test "the test phase is bounded, the build phase left to the jobserver":
    check insideBridge("cargo nextest run --workspace", 1) ==
      "cargo nextest run -j 1 --workspace"
    check insideBridge("cargo nextest run --test-threads 16 --workspace", 2) ==
      "cargo nextest run --test-threads 2 --workspace"
    check insideBridge("cargo nextest run -j3", 4) == "cargo nextest run -j3"
    check insideBridge("cargo nextest run --build-jobs 8 -- --exact a", 1) ==
      "cargo nextest run -j 1 --build-jobs 8 -- --exact a"

suite "the width a client inside a bridge gives an adapter":
  # nextest's test phase runs once its build has given the bridge's tokens
  # back, so it is capped at the bridge's width (its `-jN`), not at the one
  # implicit token the client holds; an explicit-width adapter gets the
  # width the client took.
  test "a jobserver client gets the bridge's width; others what was taken":
    check adapterWidthInsideBridge(bwuJobserverClient, 1, 8) == 8
    check adapterWidthInsideBridge(bwuJobserverClient, 1, 0) == 1
    check adapterWidthInsideBridge(bwuExplicit, 3, 8) == 3
    check adapterWidthInsideBridge(bwuNoAdapter, 1, 8) == 1

suite "runquota run's usage line":
  test "it lists --mem, which the parser has always taken":
    # Every reader of the usage who does not find a flag there concludes
    # that it is not accepted.
    var options: RunOptions
    var error = ""
    check parseRunArgs(@["--mem", "13GiB", "--", "true"], options, error)
    check options.memoryGiven
    check "runquota run [--width N|MIN:PREF] [--mem SIZE] " in
      renderVerbHelp("runquota", "run")
