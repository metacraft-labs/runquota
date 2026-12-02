## A test build of the apps never reaches a package.
##
## WHY. `scripts/run_tests.sh` builds the apps with their test knobs
## compiled in (`-d:runquotaTestKnobs`), into the same `build/bin` that
## `just build` writes and `scripts/stage_package_payload.sh` packages. A
## `just test` followed by `just build-package` would otherwise ship a
## binary that obeys test-only variables. So the build stamp
## (`build/bin/.build-mode`) records the knobs, and staging refuses a build
## whose stamp does.
##
## WHAT THIS CHECKS.
##   1. The stamp's label: `debug` or `release`, with `+test-knobs` when
##      `RUNQUOTA_TEST_KNOBS=1` asked for them (`apps_mode_label` in
##      `scripts/lib/build_mode.sh`, which `scripts/build_apps.sh` writes).
##      A label that differs from the mode wanted is what makes
##      `ensure_apps_built_in_mode` rebuild.
##   2. Staging a payload from a `build/bin` stamped with test knobs fails,
##      names the reason and stages nothing.
##   3. CONTROL: the same `build/bin` stamped `debug` stages, so case 2
##      fails for the stamp and not for the fixture.
##
## THE REAL SCRIPTS, IN A SCRATCH COPY OF THE CHECKOUT'S LAYOUT. Staging
## works on the tree its script sits in (it removes and refills
## `packaging/prebuilt`), so it is run from a copy of `scripts/`,
## `apps/entrypoints.txt` and `LICENSE` in a scratch directory, never from
## this checkout. The binaries it copies are stand-in files: what is staged
## is decided by the stamp and the manifest, never by the bytes. No compile.

when defined(posix):
  import std/[os, osproc, sequtils, streams, strtabs, strutils, tempfiles, unittest]

  const RepoRoot = currentSourcePath().parentDir.parentDir

  proc bash(script: string; dir: string;
            env: openArray[(string, string)] = []): tuple[code: int,
            output: string] =
    var vars = newStringTable(modeCaseSensitive)
    for key, value in envPairs():
      if key != "RUNQUOTA_TEST_KNOBS": vars[key] = value
    for (key, value) in env: vars[key] = value
    var process = startProcess("bash", workingDir = dir, env = vars,
      args = ["-c", script], options = {poUsePath, poStdErrToStdOut})
    defer: process.close()
    let output = process.outputStream.readAll()
    (process.waitForExit(), output)

  proc scratchCheckout(): string =
    ## A scratch tree with the scripts, the manifest, the licence and a
    ## `build/bin` holding one stand-in file per shipped app.
    result = createTempDir("rqstage", "")
    copyDir(RepoRoot / "scripts", result / "scripts")
    createDir(result / "apps")
    copyFile(RepoRoot / "apps" / "entrypoints.txt",
      result / "apps" / "entrypoints.txt")
    copyFile(RepoRoot / "LICENSE", result / "LICENSE")
    createDir(result / "build" / "bin")
    for line in readFile(RepoRoot / "apps" / "entrypoints.txt").splitLines():
      let words = line.splitWhitespace()
      if words.len > 0 and not words[0].startsWith("#"):
        writeFile(result / "build" / "bin" / words[0], "stand-in\n")

  suite "a test build never reaches a package":
    test "the build stamp records the test knobs":
      let label = "source scripts/lib/build_mode.sh; apps_mode_label debug; " &
        "apps_mode_label release"
      let plain = bash(label, RepoRoot)
      checkpoint plain.output
      check plain.code == 0
      check plain.output.splitLines()[0 .. 1] == @["debug", "release"]
      let knobs = bash(label, RepoRoot, [("RUNQUOTA_TEST_KNOBS", "1")])
      checkpoint knobs.output
      check knobs.code == 0
      check knobs.output.splitLines()[0 .. 1] ==
        @["debug+test-knobs", "release+test-knobs"]

    test "staging refuses a build stamped with test knobs":
      let root = scratchCheckout()
      defer: removeDir(root)
      writeFile(root / "build" / "bin" / ".build-mode", "debug+test-knobs\n")
      let run = bash("bash scripts/stage_package_payload.sh", root)
      checkpoint run.output
      check run.code != 0
      check "test knobs" in run.output
      check not dirExists(root / "packaging" / "prebuilt" / "bin") or
        toSeq(walkDir(root / "packaging" / "prebuilt" / "bin")).len == 0

    test "control: the same build stamped debug stages":
      let root = scratchCheckout()
      defer: removeDir(root)
      writeFile(root / "build" / "bin" / ".build-mode", "debug\n")
      let run = bash("bash scripts/stage_package_payload.sh", root)
      checkpoint run.output
      check run.code == 0
      check fileExists(root / "packaging" / "prebuilt" / "bin" / "runquota")
else:
  import support/reasoned_skip
  platformUnavailable("t_package_staging_refuses_a_test_build", "POSIX",
    "it drives the POSIX staging script with bash; the Windows release " &
    "build stages through scripts/release/build.ps1")
