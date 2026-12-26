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
