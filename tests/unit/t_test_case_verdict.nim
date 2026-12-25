## A test binary that ran nothing is not a pass, and a skip is counted with
## its reason.
##
## THE DEFECT. `scripts/run_tests.sh` judged a test binary by its exit status
## alone. A test file whose whole body sits under `when defined(linux):`
## compiles on every other OS to a program with no suite and no case, prints
## nothing and exits 0, so the runner counted it as passed: four macOS legs
## were "green" that way. And a case that called `skip()` inside a binary that
## exited 0 never reached the summary, which said `skipped: 0` beside 54
## skipped cases on Windows. The rules are stated in
## `tests/support/reasoned_skip.nim`.
##
## WHAT THIS CHECKS, against binaries compiled here from real sources:
##
## 1. THE REPRODUCTION. A file guarded whole by a platform this host is not
##    exits 0 and prints no result line -- the shape the runner passed --
##    and `scripts/test_case_verdict.sh` rejects it as having run no case.
## 2. The same file with `platformUnavailable` in the complementary branch
##    runs one skipped case carrying its capability record, and passes.
## 3. A skipped case is counted, and listed with the reason printed before it.
## 4. A bare `skip()` -- a skip with no reason line -- is a violation.
## 5. A case that printed `SKIPPED:` and then reported `[OK]` is a violation:
##    a pass for a clause that never ran (the shape `t_stats_table_publication`
##    had on Linux and Windows).
## 6. `skipBecause` after a failed check leaves the case FAILED: `skip()`
##    alone would overwrite the failure with `[SKIPPED]`.
## 7. A check that fails on another thread leaves its case `[OK]`, and is a
##    violation that names the case and the check, whatever the exit status.
##    A thread and not a helper `proc`: Nim compilers differ on the `proc`,
##    and none of them marks the case from a thread.
## 8. A check that fails outside every case is a violation too.
## 9. CONTROLS: an ordinary passing case passes, so the verdict does not reject
##    everything; a failed check in a case that reports `[FAILED]`, and a case
##    that prints the words "Check failed" itself, are no violation.
##
## Each clause names the change that makes it fail. Mutations: make the
## script stop reporting the zero-case violation (1 fails); stop requiring a
## reason line (4 fails); drop the `SKIPPED:`-then-`[OK]` rule (5 fails); make
## `skipBecause` call `skip()` unconditionally (6 fails); drop the rule for a
## failed check under `[OK]` (7 fails), or the one after the last line (8 fails).
##
## NO MOCKS: the real compiler, real binaries, the real script under `bash`.

import std/[os, osproc, streams, strutils, tempfiles, unittest]

const
  RepoRoot = currentSourcePath().parentDir.parentDir.parentDir
  VerdictScript = RepoRoot / "scripts" / "test_case_verdict.sh"
  SupportModule = RepoRoot / "tests" / "support" / "reasoned_skip"
  TestBashEnvVar = "RUNQUOTA_TEST_BASH"

  # A platform this binary is NOT built for, so a file guarded by it compiles
  # here to nothing, exactly as a `when defined(linux):` file does on macOS.
  OtherPlatform = (when defined(windows): "linux" else: "windows")

proc nimLiteral(text: string): string =
  ## `text` as a Nim string literal (paths contain backslashes on Windows).
  "r\"" & text.replace("\"", "\"\"") & "\""

let
  WholeFileGuardedSource = """
import std/unittest

when defined($1):
  suite "only on $1":
    test "the real case":
      check true
""" % [OtherPlatform]

  ConvertedSource = WholeFileGuardedSource &
      """

when not defined($1):
  import $2
  platformUnavailable("t_fixture", "$1", "the fixture's cases are $1's")
""" % [OtherPlatform, nimLiteral(SupportModule)]

  ModesSource = """
import std/[os, unittest]
import $1

# The mode comes from the environment, never argv: `std/unittest` reads its
# command-line arguments as test-name filters and would run no case.
let mode = getEnv("RQ_VERDICT_FIXTURE_MODE")

if mode == "pass":
  suite "control":
    test "an ordinary case":
      check true

if mode == "reasoned":
  suite "skips":
    test "a case that says why":
      skipBecause("the fixture has no such device")
    test "an ordinary case beside it":
      check true

if mode == "bare":
  suite "skips":
    test "a case that does not say why":
      skip()

if mode == "announcedOk":
  suite "skips":
    test "a clause that did not run":
      echo "  SKIPPED: no counter here; the clause was NOT executed"
      check true

if mode == "failedThenSkipped":
  suite "skips":
    test "a check fails before the skip":
      check 1 == 2
      skipBecause("too late to skip")

proc checkOnAThread() {.thread.} =
  {.cast(gcsafe).}:
    check 1 == 2

if mode in ["threadCheck", "threadCheckQuiet"]:
  suite "threads":
    test "a check fails on another thread":
      var worker: Thread[void]
      createThread(worker, checkOnAThread)
      joinThread(worker)
    test "an ordinary case after it":
      check true
  if mode == "threadCheckQuiet":
    quit(0)

if mode == "checkOutsideACase":
  suite "outside":
    test "an ordinary case":
      check true
  check 1 == 2

if mode == "saysTheWords":
  suite "words":
    test "a case that prints the words":
      echo "Check failed: this is only text"
      check true
""" % [nimLiteral(SupportModule)]

type
  Ran = object
    exitCode: int
    output: string

  Verdict = object
    exitCode: int
    cases: tuple[ok, failed, skipped: int]
    skippedCases: seq[tuple[name, reason: string]]
    violations: seq[string]

proc compileFixture(dir, name, source: string): string =
  let sourcePath = dir / name & ".nim"
  writeFile(sourcePath, source)
  result = dir / name.addFileExt(ExeExt)
  let (output, code) = execCmdEx(quoteShellCommand([
    getCurrentCompilerExe(), "c", "--hints:off", "--threads:on",
    "--nimcache:" & dir / ("nimcache_" & name), "--out:" & result,
    sourcePath]))
  doAssert code == 0, "fixture " & name & " did not compile:\n" & output

proc readToEnd(stream: Stream): string =
  ## Everything the child writes, until its end of the pipe closes.
  ##
  ## NOT `readAll`. `std/streams.readAll` stops at the first read shorter
  ## than its buffer, which is the end of a file but not of a pipe, and
  ## `osproc`'s Windows process stream returns each of the child's writes as
  ## a read of its own (`ReadFile`), reporting the end only by a read of 0
  ## bytes. On Windows `readAll` therefore returned the fixture's first
  ## write, its blank line and `[Suite]` header, and lost every case line
  ## after it. Every verdict then counted no case, on every Windows run.
  var buffer = newString(4096)
  while true:
    let got = stream.readData(addr buffer[0], buffer.len)
    if got <= 0:
      break
    result.add buffer[0 ..< got]

proc run(binary: string; mode = ""): Ran =
  # Run the way the runner does: stdout and stderr into one log, stdin closed.
  putEnv("RQ_VERDICT_FIXTURE_MODE", mode)
  defer: delEnv("RQ_VERDICT_FIXTURE_MODE")
  let process = startProcess(binary, options = {poStdErrToStdOut})
  process.inputStream.close()
  result.output = readToEnd(process.outputStream)
  result.exitCode = process.waitForExit()
  process.close()

proc verdictOf(dir: string; ran: Ran): Verdict =
  let log = dir / "output.log"
  writeFile(log, ran.output)
  # THE BASH THE RUNNER RUNS IN, never the first `bash` on PATH: on Windows
  # that can be the WSL launcher (`WindowsApps\bash.exe`), which cannot run
  # this script, and every verdict would then be empty. `scripts/run_tests.sh`
  # and `scripts/run_test_binary.sh`, which start every test binary, name
  # their own -- the declared one -- in `RUNQUOTA_TEST_BASH`.
  let bash = getEnv(TestBashEnvVar)
  doAssert bash.len > 0, TestBashEnvVar & " is not set: run this test " &
    "through scripts/run_tests.sh or scripts/run_test_binary.sh, which name " &
    "the bash they run in there"
  let (output, code) = execCmdEx(quoteShellCommand([bash, VerdictScript, log]))
  result.exitCode = code
  for line in output.splitLines():
    let fields = line.split('\t')
    case fields[0]
    of "cases":
      result.cases = (parseInt(fields[1]), parseInt(fields[2]),
                      parseInt(fields[3]))
    of "skipped-case":
      result.skippedCases.add((fields[1], fields[2]))
    of "violation":
      result.violations.add(fields[1])
    else:
      discard

suite "the runner's verdict on what a test binary ran":
  let dir = createTempDir("rq-verdict-", "")
  defer: removeDir(dir)
  let modes = compileFixture(dir, "t_modes", ModesSource)

  test "a file guarded whole by another platform runs nothing, and that fails":
    let ran = run(compileFixture(dir, "t_guarded", WholeFileGuardedSource))
    # The reproduction: exit 0 and not one result line, which an exit-status
    # runner reads as a pass.
    check ran.exitCode == 0
    check "[OK]" notin ran.output
    check "[SKIPPED]" notin ran.output
    let verdict = verdictOf(dir, ran)
    checkpoint ran.output
    check verdict.exitCode == 1
    check verdict.cases == (0, 0, 0)
    check verdict.violations.len == 1 and
      verdict.violations[0].startsWith("no test case ran")

  test "the same file with its capability record reports one skipped case":
    let ran = run(compileFixture(dir, "t_converted", ConvertedSource))
    check ran.exitCode == 0
    let verdict = verdictOf(dir, ran)
    checkpoint ran.output
    check verdict.exitCode == 0
    check verdict.violations.len == 0
    check verdict.cases == (0, 0, 1)
    check verdict.skippedCases.len == 1
    if verdict.skippedCases.len == 1:
      check verdict.skippedCases[0].reason.startsWith("t_fixture = unavailable on ")
      check verdict.skippedCases[0].reason.endsWith(
        "(the fixture's cases are " & OtherPlatform & "'s)")

  test "a skipped case is counted, with the reason it printed":
    let ran = run(modes, "reasoned")
    check ran.exitCode == 0
    let verdict = verdictOf(dir, ran)
    checkpoint ran.output
    check verdict.exitCode == 0
    check verdict.cases == (1, 0, 1)
    check verdict.skippedCases ==
      @[("a case that says why", "the fixture has no such device")]

  test "a skip that gives no reason is a violation":
    let ran = run(modes, "bare")
    check ran.exitCode == 0
    let verdict = verdictOf(dir, ran)
    checkpoint ran.output
    check verdict.exitCode == 1
    check verdict.cases == (0, 0, 1)
    check verdict.violations.len == 1 and
      "skipped without a reason line" in verdict.violations[0]

  test "a case that announced SKIPPED: and reported [OK] is a violation":
    let ran = run(modes, "announcedOk")
    check ran.exitCode == 0
    let verdict = verdictOf(dir, ran)
    checkpoint ran.output
    check verdict.exitCode == 1
    check verdict.cases == (1, 0, 0)
    check verdict.violations.len == 1 and
      "still reported [OK]" in verdict.violations[0]

  test "skipBecause after a failed check leaves the case failed":
    let ran = run(modes, "failedThenSkipped")
    checkpoint ran.output
    check ran.exitCode != 0
    let verdict = verdictOf(dir, ran)
    check verdict.cases == (0, 1, 0)

  test "a failed check whose case reported [OK] is a violation":
    # The second mode ends with `quit(0)`: the verdict is all that is left.
    for (mode, exitCode) in {"threadCheck": 1, "threadCheckQuiet": 0}:
      let ran = run(modes, mode)
      checkpoint mode & "\n" & ran.output
      check ran.exitCode == exitCode
      let verdict = verdictOf(dir, ran)
      check verdict.exitCode == 1
      check verdict.cases == (2, 0, 0)
      check verdict.violations.len == 1 and
        verdict.violations[0].startsWith("case \"a check fails on another " &
          "thread\" reported [OK] after a failed check: ") and
        "Check failed: 1 == 2" in verdict.violations[0]

  test "a failed check outside every case is a violation":
    let ran = run(modes, "checkOutsideACase")
    checkpoint ran.output
    let verdict = verdictOf(dir, ran)
    check verdict.exitCode == 1
    check verdict.cases == (1, 0, 0)
    check verdict.violations.len == 1 and
      verdict.violations[0].startsWith("no case reported a result after " &
        "a failed check: ")

  test "CONTROL: a failed check in a failed case is no violation":
    let verdict = verdictOf(dir, run(modes, "failedThenSkipped"))
    check verdict.exitCode == 0
    check verdict.violations.len == 0

  test "CONTROL: a case that prints the words is no violation":
    let ran = run(modes, "saysTheWords")
    checkpoint ran.output
    let verdict = verdictOf(dir, ran)
    check verdict.exitCode == 0
    check verdict.cases == (1, 0, 0)
    check verdict.violations.len == 0

  test "CONTROL: an ordinary passing case passes":
    let ran = run(modes, "pass")
    check ran.exitCode == 0
    let verdict = verdictOf(dir, ran)
    checkpoint ran.output
    check verdict.exitCode == 0
    check verdict.cases == (1, 0, 0)
    check verdict.violations.len == 0
