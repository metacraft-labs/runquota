## runquota's consumers are built and tested against every runquota change,
## on Linux and on Windows.
##
## WHY.  reprobuild's build engine (its RunQuota client, `repro_runquota`) and
## CodeTracer's `ct` / `ct-test` (`runquota_process`) compile runquota's
## libraries, and both pin runquota: reprobuild through its `runquota-src`
## flake input, CodeTracer through its `runquota` input.  A consumer's own CI
## therefore sees a runquota change only when somebody moves that pin, after
## the change has already reached runquota's `dev`.  On 2026-11-26 none of
## runquota's workflows built or tested either consumer, and none dispatched
## to one.
## Two Windows-only compile errors (16184d1, fee60f4) had been found by a
## consumer's Windows build rather than here, so each consumer needs a Windows
## leg too.  The downstream lane (`.github/workflows/downstream.yml`,
## `scripts/downstream_lane.sh`, `scripts/downstream_lane_windows.ps1`)
## closes that, and this test keeps it closed.  The rule is docs/ci.md,
## "The downstream lane".
##
## WHAT THIS CHECKS, over `.github/downstream-consumers` and the workflows in
## `.github/workflows/*.yml` read with their comment lines removed:
##   [1] the consumer table declares every consumer in `RequiredConsumers`,
##       each row well formed (name, GitHub repository, ref, flake input,
##       Linux leg, Windows leg) and both leg scripts present in this
##       checkout;
##   [2] for every declared consumer, one JOB runs
##       `just test-downstream <name>` and clones `<repository>`, and one job
##       whose `runs-on` names `windows` runs
##       `scripts/downstream_lane_windows.ps1 -Consumer <name>` and clones
##       `<repository>`; each job's workflow is triggered by `pull_request`
##       and by `push` to `dev`;
##   [3] the Justfile has a `test-downstream` recipe running
##       `scripts/downstream_lane.sh`.
##
## CONTROLS.  The checker runs first over synthetic tables and workflows held
## in memory: a missing consumer, a row without a Windows leg, a workflow that
## runs the lane only on `push`, a commented-out step, a longer consumer name
## (`reprobuild-x` must not satisfy `reprobuild`) and a Windows step on a
## Linux runner must each be reported, and a complete synthetic pair must
## pass.
##
## Limits, on purpose: this is a textual check of the declaration.  It does
## not prove a runner picks the job up, and it does not run a consumer; the
## lane itself does that, and `tests/test_downstream_lane_substitutes_runquota.sh`
## tests the Linux substitution mechanism.
##
## NO MOCKS: the real consumer table, Justfile and workflow files of this
## checkout.  The synthetic inputs are controls for the checker only.

import std/[algorithm, os, strutils, unittest]

const
  RepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
  ConsumerTable = ".github/downstream-consumers"
  LaneScript = "scripts/downstream_lane.sh"
  WindowsLaneScript = "scripts/downstream_lane_windows.ps1"
  RequiredConsumers = ["reprobuild", "codetracer"]
    ## The consumers the issue named: reprobuild's engine and RunQuota client,
    ## and CodeTracer's `ct` / `ct-test` (`runquota_process`).
  NameChars = {'A'..'Z', 'a'..'z', '0'..'9', '_', '-', '.'}

type
  Consumer = object
    name, repository, gitRef, flakeInput, linuxLeg, windowsLeg: string

var failures = 0

proc fail(msg: string) =
  inc failures
  echo "  FAIL  ", msg

proc pass(msg: string) =
  echo "  ok    ", msg

proc withoutComments(text: string): string =
  for line in text.splitLines():
    if line.strip().startsWith("#"): continue
    result.add line
    result.add '\n'

proc parseConsumers(text: string; problems: var seq[string]): seq[Consumer] =
  ## One consumer per non-comment line: six whitespace-separated fields.
  for raw in text.splitLines():
    let line = raw.strip()
    if line.len == 0 or line.startsWith("#"): continue
    let f = line.splitWhitespace()
    if f.len != 6:
      problems.add "malformed consumer row (want 6 fields: name repository " &
        "ref input linux-leg windows-leg): `" & line & "`"
      continue
    if f[1].count('/') != 1:
      problems.add "consumer `" & f[0] & "`: repository `" & f[1] &
        "` is not owner/name"
      continue
    if not f[4].endsWith(".sh") or not f[5].endsWith(".ps1"):
      problems.add "consumer `" & f[0] & "`: the Linux leg must be a .sh " &
        "and the Windows leg a .ps1 script, got `" & f[4] & "` / `" & f[5] & "`"
      continue
    result.add Consumer(name: f[0], repository: f[1], gitRef: f[2],
                        flakeInput: f[3], linuxLeg: f[4], windowsLeg: f[5])

proc containsWord(text, needle: string): bool =
  ## `needle` occurs with no name character continuing it on either side.
  var at = text.find(needle)
  while at >= 0:
    let before = at == 0 or text[at - 1] notin NameChars
    let endAt = at + needle.len
    let after = endAt >= text.len or text[endAt] notin NameChars
    if before and after: return true
    at = text.find(needle, at + 1)
  false

proc topBlock(workflow, key: string): string =
  ## The workflow's top-level `<key>:` block, through the next top-level key.
  var inside = false
  for line in workflow.splitLines():
    if line.len > 0 and line[0] notin {' ', '\t'}:
      inside = line.startsWith(key & ":")
    if inside:
      result.add line
      result.add '\n'

proc jobsOf(workflow: string): seq[string] =
  ## The text of each job under `jobs:` (split at two-space indentation).
  for line in topBlock(workflow, "jobs").splitLines():
    if line.len > 2 and line.startsWith("  ") and line[2] notin {' ', '\t'}:
      result.add ""
    if result.len > 0:
      result[^1].add line
      result[^1].add '\n'

proc runsOnWindows(job: string): bool =
  for line in job.splitLines():
    let s = line.strip()
    if s.startsWith("runs-on:"):
      return containsWord(s.toLowerAscii(), "windows")
  false

proc triggeredOnPullRequestAndDevPush(workflow: string): bool =
  let on = topBlock(workflow, "on")
  if not on.contains("pull_request"): return false
  let p = on.find("push:")
  if p < 0: return false
  let rest = on[p .. ^1]
  let b = rest.find("branches:")
  if b < 0: return false
  let eol = rest.find('\n', b)
  let branches = if eol < 0: rest[b .. ^1] else: rest[b ..< eol]
  containsWord(branches, "dev")

proc checkLane(consumers: seq[Consumer]; required: openArray[string];
               workflows: seq[(string, string)]): seq[string] =
  ## Every problem with the lane's declaration; empty when it is complete.
  ## `workflows` holds (file name, comment-stripped text).
  for r in required:
    var found = false
    for c in consumers:
      if c.name == r: found = true
    if not found:
      result.add "consumer `" & r & "` is not declared in " & ConsumerTable
  for c in consumers:
    for (platform, step) in [("Linux", "just test-downstream " & c.name),
                             ("Windows", WindowsLaneScript & " -Consumer " & c.name)]:
      var lane = ""
      for (name, text) in workflows:
        for job in jobsOf(text):
          if containsWord(job, step) and containsWord(job, c.repository) and
             (platform == "Linux" or runsOnWindows(job)):
            lane = name
            if not triggeredOnPullRequestAndDevPush(text):
              result.add "consumer `" & c.name & "`: workflow " & name &
                " runs its " & platform & " lane but is not triggered by " &
                "both `pull_request` and `push` to `dev`"
            break
        if lane.len > 0: break
      if lane.len == 0:
        result.add "consumer `" & c.name & "`: no " & platform & " job " &
          (if platform == "Windows": "(runs-on naming `windows`) " else: "") &
          "both runs `" & step & "` and clones " & c.repository

# ---------------------------------------------------------------------------
proc controls() =
  echo "ci-downstream-lane: [0] controls on synthetic inputs"
  const
    Table = """
# comment
reprobuild metacraft-labs/reprobuild dev runquota-src scripts/downstream/reprobuild.sh scripts/downstream/reprobuild-windows.ps1
codetracer metacraft-labs/codetracer dev runquota scripts/downstream/codetracer.sh scripts/downstream/codetracer-windows.ps1
"""
    Good = """
on:
  pull_request:
    branches: [main, dev]
  push:
    branches: [main, dev]
jobs:
  a:
    runs-on: [self-hosted, linux, x64]
    steps:
      - with:
          repo: metacraft-labs/reprobuild
      - run: just test-downstream reprobuild
  b:
    runs-on: [self-hosted, linux, x64]
    steps:
      - with:
          repo: metacraft-labs/codetracer
      - run: just test-downstream codetracer
  c:
    runs-on: [self-hosted, windows, x64]
    steps:
      - with:
          repo: metacraft-labs/reprobuild
      - run: ./scripts/downstream_lane_windows.ps1 -Consumer reprobuild
  d:
    runs-on: [self-hosted, windows, x64]
    steps:
      - with:
          repo: metacraft-labs/codetracer
      - run: ./scripts/downstream_lane_windows.ps1 -Consumer codetracer
"""
  var probs: seq[string]
  let cs = parseConsumers(Table, probs)
  if probs.len != 0 or cs.len != 2:
    fail("synthetic table: parsed " & $cs.len & " rows, problems " & $probs)
  let good = checkLane(cs, RequiredConsumers, @[("good.yml", withoutComments(Good))])
  if good.len == 0: pass("a complete synthetic lane passes")
  else: fail("a complete synthetic lane was refused: " & $good)

  var missingProbs: seq[string]
  let one = parseConsumers(Table.splitLines()[0..1].join("\n"), missingProbs)
  if checkLane(one, RequiredConsumers, @[("good.yml", withoutComments(
      Good))]).len > 0:
    pass("an undeclared required consumer is reported")
  else: fail("an undeclared required consumer was not reported")

  let pushOnly = Good.replace("  pull_request:\n    branches: [main, dev]\n", "")
  if checkLane(cs, RequiredConsumers, @[("p.yml", withoutComments(
      pushOnly))]).len == 4:
    pass("a lane that does not run on pull_request is reported for every job")
  else: fail("a push-only lane was not reported for all four jobs")

  let commented = Good.replace("      - run: just test-downstream reprobuild",
    "      # - run: just test-downstream reprobuild\n      - run: just test-downstream reprobuild-x")
  let cm = checkLane(cs, RequiredConsumers, @[("c.yml", withoutComments(commented))])
  if cm.len == 1 and "reprobuild" in cm[0] and "Linux" in cm[0]:
    pass("a commented-out step and a longer consumer name do not count")
  else: fail("commented/longer-name control: " & $cm)

  let onLinux = Good.replace("    runs-on: [self-hosted, windows, x64]\n    steps:\n      - with:\n          repo: metacraft-labs/codetracer",
    "    runs-on: [self-hosted, linux, x64]\n    steps:\n      - with:\n          repo: metacraft-labs/codetracer")
  let ol = checkLane(cs, RequiredConsumers, @[("l.yml", withoutComments(onLinux))])
  if ol.len == 1 and "codetracer" in ol[0] and "Windows" in ol[0]:
    pass("a Windows leg on a Linux runner is reported")
  else: fail("Windows-leg-on-Linux control: " & $ol)

  var bad: seq[string]
  discard parseConsumers("x metacraft-labs/x dev in leg.sh\n" &
    "y metacraft-labs/y dev in leg.sh leg.sh\n", bad)
  if bad.len == 2: pass("a row without a Windows leg, and a Windows leg that is not .ps1, are reported")
  else: fail("malformed rows: expected 2 problems, got " & $bad)

# ---------------------------------------------------------------------------
proc realCheckout() =
  echo "ci-downstream-lane: checkout ", RepoRoot

  echo "ci-downstream-lane: [1] the consumer table"
  var consumers: seq[Consumer]
  if not fileExists(RepoRoot / ConsumerTable):
    fail(ConsumerTable & " does not exist: runquota declares no downstream " &
         "consumer, so no lane tests reprobuild or codetracer against a " &
         "runquota change")
  else:
    var probs: seq[string]
    consumers = parseConsumers(readFile(RepoRoot / ConsumerTable), probs)
    for p in probs: fail(p)
    for c in consumers:
      for leg in [c.linuxLeg, c.windowsLeg]:
        if fileExists(RepoRoot / leg):
          pass("consumer `" & c.name & "` (" & c.repository & "@" & c.gitRef &
               ", flake input `" & c.flakeInput & "`): leg " & leg)
        else:
          fail("consumer `" & c.name & "`: leg script " & leg & " is missing")

  echo "ci-downstream-lane: [2] pull-request jobs run every consumer's Linux and Windows lanes"
  var workflowFiles: seq[string]
  for f in walkFiles(RepoRoot / ".github" / "workflows" / "*.yml"):
    workflowFiles.add f
  sort(workflowFiles)
  var workflows: seq[(string, string)]
  for f in workflowFiles:
    workflows.add (f.extractFilename, withoutComments(readFile(f)))
  if workflows.len == 0:
    fail("no .github/workflows/*.yml file was found")
  let problems = checkLane(consumers, RequiredConsumers, workflows)
  for p in problems: fail(p)
  if problems.len == 0 and consumers.len > 0:
    pass("every declared consumer's Linux and Windows lanes run on pull_request and push to dev")

  echo "ci-downstream-lane: [3] the Justfile recipe and the drivers"
  let justfile = readFile(RepoRoot / "Justfile")
  var recipeRunsScript = false
  var inRecipe = false
  for line in justfile.splitLines():
    if line.len > 0 and line[0] notin {' ', '\t'}:
      inRecipe = line.startsWith("test-downstream ") or
                 line.startsWith("test-downstream:")
    elif inRecipe and LaneScript in line:
      recipeRunsScript = true
  if recipeRunsScript and fileExists(RepoRoot / LaneScript):
    pass("`test-downstream` runs " & LaneScript)
  else:
    fail("the Justfile has no `test-downstream` recipe running " & LaneScript &
         " (or the script is missing)")
  if fileExists(RepoRoot / WindowsLaneScript):
    pass(WindowsLaneScript & " exists")
  else:
    fail(WindowsLaneScript & " is missing")


suite "runquota's downstream lane is declared for every consumer":
  test "the checker reports every control it exists to catch":
    let before = failures
    controls()
    check failures == before

  test "the consumer table, the Linux and Windows jobs and the recipe are complete":
    let before = failures
    realCheckout()
    check failures == before
