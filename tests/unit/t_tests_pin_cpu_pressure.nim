## EVERY `runquotad` A TEST OR BENCHMARK STARTS READS A PINNED CPU PRESSURE
## AND A PINNED HOST LOAD.
##
## The daemon's CPU pressure gate holds reclaimed admission and widening
## while the host's CPU pressure is high (`runquota_daemon/cpu_pressure`).
## A daemon started without `--cpu-pressure-file` reads the shared host's
## real signal -- PSI on Linux, the load-derived run queue on macOS, the PDH
## queue length on Windows -- and a test built on it passes or fails with
## whatever else the host is running. The rule: every test and benchmark
## that starts a daemon pins that input (`tests/support/pinned_cpu_pressure`,
## the fixtures' `daemonArgs`, or an explicit `--cpu-pressure-file`), and
## every in-process daemon a test builds sets `cpuPressureFile`.
##
## THE HOST LOAD, THE SAME WAY. The daemon grants no new host lease while
## the host's one-minute load is above `admission.load-limit` x its logical
## processors (`runquota_daemon/host_load`). A daemon started without
## `--load-file` reads the shared host's real load, and on a host running at
## 1.7x every grant of every test would wait. So a launching file must also
## pin the load (`pinnedCpuPressureArgs`, which pins both; a fixture's
## `daemonArgs`; `writeZeroLoad`; or an explicit `--load-file`), and an
## in-process daemon built from the default configuration sets `loadFile`.
##
## THE RULE THIS FILE ENFORCES, AND IT IS TEXTUAL. Over every `.nim` and `.sh`
## file under `tests/`, `libs/*/tests/` and `benchmarks/`, ignoring lines
## whose first non-blank character is `#`:
##
##   * a file that LAUNCHES a daemon -- a line naming `daemonPath()`,
##     `daemonBin`, `build/bin/runquotad`, or the `runquota daemon start`
##     verb -- must name a CPU pressure pin: `pinnedCpuPressureArgs`,
##     `writeZeroCpuPressure`, `--cpu-pressure-file`, a fixture's
##     `daemonArgs(` (both `private_daemon_fixture` and
##     `windows_daemon_fixture` pin it), or import a launcher from
##     `benchmarks/lib/` (each benchmark's own `startDaemon` pins it, and is
##     itself scanned); AND a load pin: `pinnedCpuPressureArgs`,
##     `writeZeroLoad`, `--load-file`, a fixture's `daemonArgs(` or a
##     `benchmarks/lib/` launcher;
##   * a file that takes `pinnedCpuPressureArgs(...)` into a name and uses it
##     by index must also pass on the whole (`name`) or the second pair
##     (`name[2]`): the first pair pins the CPU pressure, the second the load.
##     Textual like the rest: it does not follow the value into another name,
##     and any other use of the same name in the file satisfies it;
##   * a file that BUILDS an in-process daemon from the default
##     configuration -- naming both `defaultDaemonConfig(` and `initDaemon(`
##     -- must also name `cpuPressureFile` and `loadFile`. The defaults are
##     the host's `/proc/pressure/cpu` and `/proc/loadavg` (on macOS and
##     Windows, the native readers).
##
## ITS LIMITS, stated so nobody reads more into a green run than it says:
##
##   * it is per FILE, not per launch: a file with one pinned launch and one
##     unpinned launch passes, and so does a file that builds `daemonArgs`
##     for one launch and hand-writes the argv of another;
##   * it does not follow imports or data flow: a launch through a helper
##     whose name it does not list, or a binary path held under another
##     name, is not seen, and naming the pin is taken as using it;
##   * `private_daemon_fixture.daemonArgs` pins paths the test may leave
##     unwritten -- an unreadable signal, deterministic and not the host's,
##     but not the zero files `pinned_cpu_pressure` writes (an unreadable
##     load applies no ceiling, as a zero load does);
##   * it does not scan `scripts/`: the benchmark scripts hand the binary's
##     PATH to a benchmark program (`--daemon=`), and the program, which is
##     scanned, is what starts the daemon;
##   * an in-process daemon built from a `DaemonConfig(...)` object
##     constructor is not flagged: its `cpuPressureFile` and `loadFile` are
##     empty, which the readers report as unavailable on every platform
##     (deterministic, not the host's), and its `loadLimit` is 0, which is
##     "off";
##   * the few files that name a launch marker without starting a daemon are
##     exempt by name in `Exempt`, each with its reason.
##
## The classifier is checked against synthetic sources first, so a matcher
## that stopped matching fails here instead of passing every file.
##
## `doAssert`, not `check`, in the helpers: unittest's `check` inside a proc
## prints its failure and lets the test report OK.
##
## No mocks: it reads the repository's own sources.

import std/[algorithm, os, strutils, unittest]

const testSourceDir = currentSourcePath().parentDir()

const
  LaunchMarkers = ["daemonPath()", "daemonBin", "build/bin/runquotad",
    "\"daemon\", \"start\"", " daemon start "]
    ## A line naming one of these starts (or hands over for starting) a
    ## `runquotad` process.
  PinMarkers = ["pinnedCpuPressureArgs", "writeZeroCpuPressure",
    "--cpu-pressure-file", "daemonArgs(", "benchmarks/lib/runquota_"]
    ## Names that pin the CPU pressure input.
  LoadPinMarkers = ["pinnedCpuPressureArgs", "writeZeroLoad", "--load-file",
    "daemonArgs(", "benchmarks/lib/runquota_"]
    ## Names that pin the host load. `pinnedCpuPressureArgs` pins both.
  InProcessMarkers = ["initDaemon(", "defaultDaemonConfig("]
    ## A file naming ALL of these builds a daemon from the default config.
  InProcessPinMarkers = ["cpuPressureFile"]
  InProcessLoadPinMarkers = ["loadFile"]
  Exempt = [
    ("tests/support/daemon_binary.nim",
      "defines `daemonPath()`; it resolves the binary and starts nothing"),
    ("tests/unit/t_stale_binary_refusal_unwinds.nim",
      "calls `daemonPath()` only to test the staleness refusal"),
    ("tests/unit/t_tests_pin_cpu_pressure.nim",
      "this file: it names every marker as data"),
    ("libs/runquota_daemon/tests/t_denial_names_the_amounts.nim",
      "names `build/bin/runquotad` as a path in a diagnostic, starts nothing"),
  ]
    ## Files that name a marker without starting a daemon, with the reason.

proc repoRoot(): string =
  ## `tests/unit/<this file>` -> the repository root, from the source path
  ## rather than the working directory, so it cannot read another tree.
  result = testSourceDir.parentDir().parentDir()
  doAssert fileExists(result / "runquota.nimble"),
    "repo root " & result & " has no runquota.nimble"

proc codeLines(text: string): seq[string] =
  ## The lines that are not whole-line comments (`#`, `##`, `#[` openers).
  for line in text.splitLines():
    if not line.strip().startsWith("#"):
      result.add(line)

proc namesAny(lines: openArray[string]; markers: openArray[string]): bool =
  for line in lines:
    for marker in markers:
      if marker in line:
        return true
  false

proc namesAll(lines: openArray[string]; markers: openArray[string]): bool =
  for marker in markers:
    if not lines.namesAny([marker]):
      return false
  true

proc unpinnedReason(text: string): string =
  ## Why a source breaks the rule, or "" when it keeps it.
  let lines = codeLines(text)
  if lines.namesAny(LaunchMarkers):
    if not lines.namesAny(PinMarkers):
      return "launches runquotad without `pinnedCpuPressureArgs`, a " &
        "fixture's `daemonArgs(` or `--cpu-pressure-file`"
    if not lines.namesAny(LoadPinMarkers):
      return "launches runquotad without `pinnedCpuPressureArgs`, a " &
        "fixture's `daemonArgs(` or `--load-file`"
  if lines.namesAll(InProcessMarkers):
    if not lines.namesAny(InProcessPinMarkers):
      return "builds an in-process daemon without setting `cpuPressureFile`"
    if not lines.namesAny(InProcessLoadPinMarkers):
      return "builds an in-process daemon without setting `loadFile`"
  ""

proc partialPinReason(text: string): string =
  ## Why a source passes on only a part of `pinnedCpuPressureArgs`, or "".
  proc usedWhole(line, name: string): bool =
    ## Whether `line` has the identifier `name` without an index behind it.
    var at = line.find(name)
    while at >= 0:
      let after = at + name.len
      if (at == 0 or line[at - 1] notin IdentChars) and
          (after == line.len or line[after] notin IdentChars + {'['}):
        return true
      at = line.find(name, after)
    false
  const Call = " = pinnedCpuPressureArgs("
  let lines = codeLines(text)
  for line in lines:
    let at = line.find(Call)
    if at < 0:
      continue
    let name = line[0 ..< at].strip().split(' ')[^1]
    if name.len == 0 or not lines.namesAny([name & "["]) or
        lines.namesAny([name & "[2]"]):
      continue
    var whole = false
    for other in lines:
      if other != line and other.usedWhole(name):
        whole = true
    if not whole:
      return "passes on only a part of `" & name &
        "`, so its daemon reads the host's real load"
  ""

proc isLauncher(text: string): bool =
  let lines = codeLines(text)
  lines.namesAny(LaunchMarkers) or lines.namesAll(InProcessMarkers)

proc scannedSources(root: string): seq[string] =
  ## Every `.nim` and `.sh` file under the scanned trees, as paths relative
  ## to `root` with `/` separators, sorted.
  var dirs = @[root / "tests", root / "benchmarks"]
  for kind, lib in walkDir(root / "libs"):
    if kind == pcDir and dirExists(lib / "tests"):
      dirs.add(lib / "tests")
  for dir in dirs:
    doAssert dirExists(dir), "scanned directory is missing: " & dir
    for path in walkDirRec(dir):
      let ext = path.splitFile().ext
      if ext == ".nim" or ext == ".sh":
        result.add(path.relativePath(root).replace('\\', '/'))
  result.sort()

proc exempt(relPath: string): bool =
  for (path, reason) in Exempt:
    if path == relPath:
      doAssert reason.len > 0
      return true
  false

suite "tests pin the daemon's CPU pressure and load inputs":
  test "the classifier flags an unpinned launch and accepts a pinned one":
    let unpinned = "  let p = startProcess(daemonPath(),\n" &
      "    args = [\"--socket\", socket])\n"
    let pinned = "  let p = startProcess(daemonPath(),\n" &
      "    args = @[\"--socket\", socket] & pinnedCpuPressureArgs(root))\n"
    let viaFixture = "  launchOwned(root, socket, env, daemonArgs(root, socket))\n" &
      "  check fileExists(daemonPath())\n"
    let commentedPin = "  ## pinnedCpuPressureArgs is not used here\n" &
      "  let p = startProcess(daemonPath(), args = [\"--socket\", s])\n"
    let inProcess = "  var config = defaultDaemonConfig(endpoint)\n" &
      "  var daemon = initDaemon(config)\n"
    let configOnly = "  let config = defaultDaemonConfig(endpoint)\n"
    let inProcessPinned = inProcess &
      "  config.cpuPressureFile = writeZeroCpuPressure(root)\n" &
      "  config.loadFile = writeZeroLoad(root)\n"
    let inProcessWithoutLoad = inProcess &
      "  config.cpuPressureFile = writeZeroCpuPressure(root)\n"
    let pressureOnly = "  let p = startProcess(daemonPath(),\n" &
      "    args = [\"--cpu-pressure-file\", pressure])\n"
    let loadOnly = "  let p = startProcess(daemonPath(),\n" &
      "    args = [\"--load-file\", load])\n"
    let bothLiteral = "  let p = startProcess(daemonPath(),\n" &
      "    args = [\"--cpu-pressure-file\", p, \"--load-file\", l])\n"
    let shellHarness = "  \"$daemon\" --socket \"$sock\" &\n" &
      "startProcess(\"sh\", args = [\"-c\", script, daemonPath()])\n"
    check unpinnedReason(unpinned).len > 0
    check unpinnedReason(pinned).len == 0
    check unpinnedReason(viaFixture).len == 0
    check unpinnedReason(commentedPin).len > 0
    check unpinnedReason(inProcess).len > 0
    check unpinnedReason(inProcessPinned).len == 0
    check "loadFile" in unpinnedReason(inProcessWithoutLoad)
    check "--load-file" in unpinnedReason(pressureOnly)
    check "--cpu-pressure-file" in unpinnedReason(loadOnly)
    check unpinnedReason(bothLiteral).len == 0
    check unpinnedReason(configOnly).len == 0
    check unpinnedReason(shellHarness).len > 0
    let viaBenchmark = "  import ../../benchmarks/lib/runquota_overhead_gate as gate\n" &
      "  cfg.daemonBin = daemonPath()\n"
    check unpinnedReason(viaBenchmark).len == 0
    check unpinnedReason("import std/os\necho 1\n").len == 0

  test "the classifier flags a pin passed on in part":
    let taken = "  let args = pinnedCpuPressureArgs(root)\n"
    let first = "  run(daemon & \" \" & args[0] & \" \" & quoteShell(args[1]))\n"
    check "part of `args`" in partialPinReason(taken & first)
    check "part of `args`" in partialPinReason(taken &
      "  run(daemon & quoteShellCommand(args[0 .. 1]))\n")
    check partialPinReason(taken & first &
      "  run(args[2] & \" \" & quoteShell(args[3]))\n").len == 0
    check partialPinReason(taken & "  run(quoteShellCommand(args))\n").len == 0
    # One value by index beside the whole is not a part passed on.
    check partialPinReason(taken & "  all.add(args)\n  file(args[1])\n").len == 0
    # A longer name that contains it is not the whole.
    check partialPinReason(taken & first & "  run(moreargs)\n").len > 0
    # The same index of another name is not this rule's.
    check partialPinReason("  let args = other(root)\n" & first).len == 0

  test "every test and benchmark that starts a daemon pins its CPU pressure and load":
    let root = repoRoot()
    let sources = scannedSources(root)
    var launchers = 0
    var offenders: seq[string]
    for relPath in sources:
      if exempt(relPath):
        continue
      let text = readFile(root / relPath)
      if isLauncher(text):
        inc launchers
      let reason = unpinnedReason(text)
      if reason.len > 0:
        offenders.add(relPath & ": " & reason)
      let partial = partialPinReason(text)
      if partial.len > 0:
        offenders.add(relPath & ": " & partial)
    # A walk that found nothing would pass every file; the suite starts a
    # daemon from well over this many files.
    doAssert launchers >= 40,
      "only " & $launchers & " launching files found under " & root &
      "; the scan is not reading the tree it should"
    doAssert offenders.len == 0,
      "these files would read the host's real CPU pressure or load:\n  " &
      offenders.join("\n  ")
