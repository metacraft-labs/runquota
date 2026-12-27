## Workflow admission is a source contract, so read the real workflow files.
## No mocks or CI runs are needed: GitHub applies these selectors before any
## job starts. Check complete event blocks, failing closed if their shape
## changes, rather than counting branch names elsewhere (action refs and
## PR head branches have different meanings).

import std/[os, strutils, unittest]

const workflowDir = currentSourcePath().parentDir().parentDir().parentDir() /
  ".github" / "workflows"

proc eventBlock(workflow: string): string =
  ## The top-level `on` mapping ends at the next non-comment top-level key.
  ## These workflows deliberately use an unquoted, block-form `on:` key;
  ## changing that representation requires updating this contract too.
  var found = false
  for line in workflow.splitLines():
    if line.strip().len == 0 or line.strip().startsWith("#"):
      continue
    if line == "on:":
      doAssert not found, "duplicate on: mapping"
      found = true
    elif found and line.len > 0 and line[0] notin {' ', '#'}:
      break
    if found:
      result.add line & "\n"
  doAssert found, "workflow has no on: mapping"
  result = result.strip()

const sameRepositoryGuard = "    if: github.event_name != 'pull_request' || " &
  "github.event.pull_request.head.repo.full_name == github.repository"

proc unguardedJobs(workflow: string): tuple[jobs: int, unguarded: seq[string]] =
  ## The jobs that neither carry the guard nor name a GitHub-hosted image
  ## outright. A runner chosen by an expression or by a called workflow can be
  ## one of ours, so it counts as ours. A job's own keys are indented by four
  ## spaces, which keeps a step's `if:` from passing for the job's.
  var inJobs = false
  var name = ""
  var safe = false
  template finish() =
    if name.len > 0:
      inc result.jobs
      if not safe: result.unguarded.add name
  for line in workflow.splitLines():
    if line == "jobs:":
      inJobs = true
    elif not inJobs or line.strip().len == 0 or line.strip().startsWith("#"):
      continue
    elif line[0] != ' ':
      break
    elif line.startsWith("  ") and line[2] != ' ':
      finish()
      name = line.strip().strip(chars = {':'}, leading = false)
      safe = false
    elif line == sameRepositoryGuard:
      safe = true
    else:
      for image in ["ubuntu-", "windows-", "macos-"]:
        if line.startsWith("    runs-on: " & image): safe = true
  finish()

suite "workflow admission":
  test "documentation runs for dev and stable pushes and pull requests into them":
    let workflow = readFile(workflowDir / "docs-pages.yml")
    check eventBlock(workflow) == """on:
  push:
    branches: [dev, stable]
    paths:
      - "docs/book-isonim/**"
      - "tests/unit/t_docs_book_content.nim"
      - ".github/workflows/docs-pages.yml"
  pull_request:
    branches: [dev, stable]
    paths:
      - "docs/book-isonim/**"
      - "tests/unit/t_docs_book_content.nim"
      - ".github/workflows/docs-pages.yml"
  workflow_dispatch:"""

  test "documentation retains the full build and deployment":
    let workflow = readFile(workflowDir / "docs-pages.yml")
    for required in [
      "  build:", "uses: actions/configure-pages@",
      "nix develop ./docs/book-isonim --command bash -c '",
      "nim c -r --hints:off -o:build/build src/build.nim",
      "uses: actions/upload-pages-artifact@", "path: docs/book-isonim/public",
      "  deploy:", "needs: build", "uses: actions/deploy-pages@",
    ]:
      checkpoint required
      check required in workflow

  test "documentation runs the book's test recipe in the book's flake shell":
    ## The book's `just test` (content graph, retired-async-API gate, build,
    ## dev-server suite) is run by no other workflow, so this step is its
    ## only CI lane. It must use the committed lock, as the build does.
    let workflow = readFile(workflowDir / "docs-pages.yml")
    check "nix develop ./docs/book-isonim --no-update-lock-file --command " &
      "just --justfile docs/book-isonim/Justfile " &
      "--working-directory docs/book-isonim test" in workflow

  test "a pull request publishes nothing":
    ## The two Pages steps and the deploy job are skipped for a pull request,
    ## and only those: counting the guards keeps a step that publishes from
    ## being added without one, and a test step from being skipped by one.
    let lines = readFile(workflowDir / "docs-pages.yml").splitLines()
    const guard = "if: github.event_name != 'pull_request'"
    var guards = 0
    for line in lines:
      if line.strip() == guard: inc guards
    check guards == 3
    # A step's guard is the line before its `uses:`.
    for publishing in ["uses: actions/configure-pages@",
                       "uses: actions/upload-pages-artifact@"]:
      checkpoint publishing
      var guarded = false
      for i in 1 ..< lines.len:
        if lines[i].strip().startsWith(publishing):
          guarded = lines[i - 1].strip() == guard
      check guarded
    # The deploy job's guard is among its keys, before its `steps:`.
    var inDeploy, deployGuarded = false
    for line in lines:
      if line == "  deploy:": inDeploy = true
      elif inDeploy and line.strip() == "steps:": break
      elif inDeploy and line.strip() == guard: deployGuarded = true
    check deployGuarded

  test "ordinary CI push branches follow the product branch model":
    check eventBlock(readFile(workflowDir / "ci.yml")) == """on:
  workflow_dispatch:
  merge_group:
    types: [checks_requested]
  push:
    branches: [dev, stable]
  pull_request:
    branches-ignore: [agents]"""

  test "reprobuild CI push and PR bases follow the product branch model":
    check eventBlock(readFile(workflowDir / "ci-reprobuild.yml")) == """on:
  workflow_dispatch:
  merge_group:
    types: [checks_requested]
  push:
    branches: [dev, stable]
  pull_request:
    branches: [dev, stable]"""

  test "the Windows fleet shipper runs on pull requests into dev and stable":
    ## An unfiltered `pull_request:` also admits pull requests into `agents`,
    ## which policy keeps free of CI; the bases must be listed explicitly.
    check eventBlock(readFile(workflowDir / "windows-fleet-ship.yml")) == """on:
  workflow_dispatch:
  pull_request:
    branches: [dev, stable]
    paths:
      - 'apps/**'
      - 'libs/**'
      - 'packaging/**'
      - 'scripts/release/**'
      - 'tests/windows/**'
      - 'runquota.nimble'
      - 'config.nims'
      - 'scripts/verify_windows_package.ps1'
      - 'flake.lock'
      - '.github/release.json'
      - '.github/workflows/windows-fleet-ship.yml'"""

  test "a pull request from a fork starts no job on our own runners":
    var jobs = 0
    for kind, path in walkDir(workflowDir):
      if path.splitFile().ext notin [".yml", ".yaml"]: continue
      checkpoint path
      let workflow = readFile(path)
      # The condition is always true for `pull_request_target`, which also runs
      # for forks, so no workflow may use that event.
      check "pull_request_target" notin eventBlock(workflow)
      if "\n  pull_request:" notin eventBlock(workflow): continue
      let found = unguardedJobs(workflow)
      check found.jobs > 0
      check found.unguarded.len == 0
      jobs += found.jobs
    # The scan saw the jobs of ci.yml, ci-reprobuild.yml and downstream.yml.
    check jobs >= 17

  test "the scan for unguarded jobs sees a job without the guard":
    let workflow = """jobs:
  chooser:
    uses: owner/repository/.github/workflows/choose.yml@main
  guarded:
""" & sameRepositoryGuard &
        """

    runs-on: [self-hosted, linux, x64]
  hosted:
    runs-on: ubuntu-latest
  step-only:
    runs-on: [self-hosted, linux, x64]
    steps:
      - run: true
    """ & sameRepositoryGuard & """

  computed:
    runs-on: ${{ fromJSON(needs.chooser.outputs.runs_on) }}
"""
    let found = unguardedJobs(workflow)
    check found.jobs == 5
    check found.unguarded == @["chooser", "step-only", "computed"]

  test "the reprobuild CI may only read this repository":
    ## Top level, so it holds for every job; a job that needs more would have
    ## to say so itself, and none does.
    let lines = readFile(workflowDir / "ci-reprobuild.yml").splitLines()
    let at = lines.find("permissions:")
    check at >= 0
    check lines[at + 1 .. at + 3] == @["  contents: read", "", "jobs:"]
    for line in lines[at + 1 .. ^1]:
      check not line.strip().startsWith("permissions:")

  test "a pull request never gets the cache token that can push":
    ## Written with the pull request in the `&&` arm, the expression would
    ## fall back to the push token whenever the pull-only one is empty. Every
    ## other event takes the pull-only token too, when there is one.
    const token = "attic-token: ${{ github.event_name != 'pull_request' && " &
      "(secrets.ATTIC_PULL_TOKEN || secrets.ATTIC_TOKEN) || " &
      "secrets.ATTIC_PULL_TOKEN }}"
    var tokens = 0
    for kind, path in walkDir(workflowDir):
      if path.splitFile().ext notin [".yml", ".yaml"]: continue
      checkpoint path
      for line in readFile(path).splitLines():
        if line.strip().startsWith("#") or "ATTIC_" notin line: continue
        check line.strip() == token
        inc tokens
    check tokens == 2
