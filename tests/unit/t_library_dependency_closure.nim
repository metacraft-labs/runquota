## EVERY LIBRARY COMPILES FROM ITS DECLARED PATH SET, AND FROM NOTHING ELSE.
##
## Consumers do not put the whole of `libs/` on their `--path`. A consumer
## that needs only the client-side process helpers lists `runquota_process`
## and the handful of libraries it reaches, by hand, in its own build
## configuration. A new import from one RunQuota library into another
## therefore breaks such a consumer with "cannot open file", although
## nothing in this repository fails: the root `config.nims` puts every
## library on the path of every compile here.
##
## That happened once. `runquota_process` gained an import of a module in
## `runquota_ipc`, and a consumer that listed only process, core, host and
## the three per-OS host libraries stopped compiling. The module was moved
## into `runquota_core`; this file makes the next such edge fail here.
##
## THE DECLARATION. `libs/library-dependencies.txt` gives, for every library
## in `libs/libraries.txt`, its PATH SET: every other RunQuota library a
## consumer must put on `--path` to compile it, on every platform, and every
## third-party package it needs. It is the full set, not the direct
## imports, because that is what a consumer copies; and so it must be
## CLOSED: a library's set holds the set of every library in it. A change
## to a widely used library's set therefore shows its whole blast radius in
## one diff of that file.
##
## THE CHECK. For every library and for `--os:linux`, `--os:macosx` and
## `--os:windows`, `nim check` type-checks EVERY module under the library's
## `src/` (through one generated module that imports them all, so an edge
## from a module the entry module does not import is caught too) with
## `--skipParentCfg --skipProjCfg --skipUserCfg`, so no configuration file
## adds a path, and with `--path` naming only that library, its declared
## RunQuota libraries and its declared third-party packages. An import that
## reaches outside fails with the library, the platform, the module that
## could not be opened and the RunQuota library it belongs to.
##
## What fails the check is a "cannot open file" diagnostic, and nothing
## else. Type-checking every module for every platform also reports errors
## that are not about the path: a module that is one platform's arm and
## refuses to be imported anywhere else (`{.error.}` at its top), or a
## server-side module that does not support Windows. Those are the business
## of the per-platform compile gates, not of this one, and `nim check` keeps
## going past them, so the imports after them are still resolved. A check
## that exits non-zero without reporting a single diagnostic (the compiler
## died) fails too.
##
## Third-party packages are resolved the way `config.nims` resolves them:
## `shm_lease` from `SHM_LEASE_SRC` (exported by the dev shell), then the
## workspace siblings. The standard library comes from the compiler itself.
##
## THE NEGATIVE CONTROL. A check that cannot fail proves nothing, and the
## likeliest way for this one to stop failing is a configuration file that
## puts every library back on the path. So one case type-checks
## `runquota_host` with `runquota_core` withheld and requires the
## "cannot open file" report for it.
##
## WHAT IT DOES NOT COVER. Each platform is type-checked from this host
## with the host's standard library; `--os:` selects the `when` branches,
## which is where the per-OS library edges are. Tests and benchmarks are not
## library modules and are not checked.
##
## No mocks: the real compiler, the real sources.

import std/[algorithm, os, osproc, sets, strtabs, strutils, tables, unittest]

# `readToEnd`, not `streams.readAll`: `readAll` can stop at the first short
# pipe read and return only what the child had written so far.
from runquota_core/child_process import readToEnd

const
  closureSourceDir = currentSourcePath().parentDir()

  ## The platforms whose `when` branches are type-checked.
  checkedOses = ["linux", "macosx", "windows"]

  ## The six libraries a downstream consumer lists by hand to compile the
  ## client-side process helpers. `runquota_process`'s declared path set must
  ## stay within them; widening it breaks that consumer, so it is a change
  ## to coordinate with it, not one to make here alone.
  processConsumerPathSet = [
    "runquota_process", "runquota_core", "runquota_host",
    "runquota_host_linux", "runquota_host_macos", "runquota_host_windows"]

type
  PathSet = object
    ## One row of `libs/library-dependencies.txt`.
    libraries: seq[string]  ## other RunQuota libraries, in file order
    thirdParty: seq[string] ## third-party packages, in file order

  CheckOutcome = object
    library: string
    os: string
    exitCode: int
    output: string

proc repoRoot(): string =
  ## `tests/unit/<this file>` -> the repository root, derived from the source
  ## path so the check cannot read another tree's manifests.
  result = closureSourceDir.parentDir().parentDir()
  doAssert fileExists(result / "libs" / "libraries.txt"),
    "repo root " & result & " has no libs/libraries.txt"

proc manifestRows(path: string): seq[seq[string]] =
  ## Whitespace-separated fields of every non-blank, non-comment line. A
  ## trailing CR is stripped, matching `scripts/build_apps.sh`.
  result = @[]
  for rawLine in lines(path):
    let stripped = rawLine.strip(chars = {' ', '\t', '\r', '\n'})
    if stripped.len == 0 or stripped.startsWith("#"):
      continue
    result.add stripped.splitWhitespace()

proc libraryNames(root: string): seq[string] =
  ## `libs/libraries.txt`, in file order.
  for fields in manifestRows(root / "libs" / "libraries.txt"):
    result.add fields[0]

proc declaredPathSets(root: string): OrderedTable[string, PathSet] =
  ## `libs/library-dependencies.txt`: `<library> [<library>...] [| <package>...]`.
  result = initOrderedTable[string, PathSet]()
  for fields in manifestRows(root / "libs" / "library-dependencies.txt"):
    var row = PathSet()
    var afterBar = false
    for field in fields[1 .. ^1]:
      if field == "|":
        doAssert not afterBar, "two `|` in the row for " & fields[0]
        afterBar = true
      elif afterBar:
        row.thirdParty.add field
      else:
        row.libraries.add field
    doAssert not result.hasKey(fields[0]),
      "library-dependencies.txt names " & fields[0] & " twice"
    result[fields[0]] = row

proc shmLeaseSource(root: string): string =
  ## The `nim-shm-lease` source, found the way `config.nims` finds it but
  ## anchored at the repository root, or "" when there is none.
  let fromEnv = getEnv("SHM_LEASE_SRC")
  if fromEnv.len > 0 and fileExists(fromEnv / "shm_lease" / "anchor.nim"):
    return absolutePath(fromEnv)
  for candidate in [root / ".." / "nim-shm-lease" / "src",
                    root / ".." / ".." / "nim-shm-lease" / "src"]:
    if fileExists(candidate / "shm_lease" / "anchor.nim"):
      return absolutePath(candidate).normalizedPath()
  ""

proc thirdPartySource(root, package: string): string =
  ## The source directory to put on `--path` for a declared third-party
  ## package, or "" when it cannot be found. Only the packages this function
  ## knows may be declared; an unknown one is a finding, reported by the
  ## manifest case.
  case package
  of "shm_lease": shmLeaseSource(root)
  else: ""

proc libraryModules(root, library: string): seq[string] =
  ## Every `.nim` file under `libs/<library>/src`, absolute, sorted.
  let src = root / "libs" / library / "src"
  for path in walkDirRec(src):
    if path.endsWith(".nim"):
      result.add path
  result.sort()

proc writeAggregator(dir, library: string; modules: seq[string]): string =
  ## A module that imports every module of `library` by absolute path, so
  ## one `nim check` sees the whole library and not only what its entry
  ## module happens to import.
  result = dir / ("all_" & library & ".nim")
  var text = "# Generated by t_library_dependency_closure; do not edit.\n"
  for module in modules:
    text.add "import \"" & module.replace("\\", "/") & "\"\n"
  writeFile(result, text)

proc checkArgs(root, cacheRoot, os, library, projectFile: string;
               pathSet: PathSet): seq[string] =
  result = @[
    "check",
    "--os:" & os,
    "--skipParentCfg",
    "--skipProjCfg",
    "--skipUserCfg",
    "--hints:off",
    "--warnings:off",
    "--colors:off",
    "--nimcache:" & (cacheRoot / (library & "-" & os)),
    "--path:" & (root / "libs" / library / "src"),
  ]
  for dependency in pathSet.libraries:
    result.add "--path:" & (root / "libs" / dependency / "src")
  for package in pathSet.thirdParty:
    let source = thirdPartySource(root, package)
    if source.len > 0:
      result.add "--path:" & source
  result.add projectFile

proc childEnv(): StringTableRef =
  ## The environment without the variable that would put reprobuild's
  ## libraries on a path; the flags above already skip every config file.
  const mode =
    when defined(windows): modeCaseInsensitive else: modeCaseSensitive
  result = newStringTable(mode)
  for key, value in envPairs():
    if key != "REPROBUILD_SRC":
      result[key] = value

type CheckJob = object
  library: string
  os: string
  args: seq[string]

proc runJobs(workDir: string; jobs: seq[CheckJob]): seq[CheckOutcome] =
  ## Run the checks a bounded number at a time; one outcome per job, in job
  ## order. Output is read to end before `waitForExit`, so a full pipe cannot
  ## deadlock the child.
  let nimExe = findExe("nim")
  doAssert nimExe.len > 0, "no `nim` on PATH; nothing can be type-checked"
  createDir(workDir)
  let env = childEnv()
  let workers = max(2, min(4, countProcessors()))
  var index = 0
  while index < jobs.len:
    let batchEnd = min(index + workers, jobs.len)
    var running: seq[Process] = @[]
    for i in index ..< batchEnd:
      running.add startProcess(nimExe, workingDir = workDir,
        args = jobs[i].args, env = env, options = {poStdErrToStdOut})
    for i in index ..< batchEnd:
      let process = running[i - index]
      let output = process.outputStream.readToEnd()
      let code = process.waitForExit()
      process.close()
      result.add CheckOutcome(library: jobs[i].library, os: jobs[i].os,
                              exitCode: code, output: output)
    index = batchEnd

proc unopenedModules(output: string): seq[string] =
  ## Every module named by a "cannot open file: <module>" diagnostic, once.
  const marker = "cannot open file: "
  for line in output.splitLines():
    let at = line.find(marker)
    if at >= 0:
      let module = line[at + marker.len .. ^1].strip()
      if module notin result:
        result.add module

proc failureReport(outcomes: seq[CheckOutcome];
                   libraries: HashSet[string]): string =
  ## One paragraph per failing check, naming the library, the platform and
  ## every undeclared import with the line that imports it; "" when all
  ## passed.
  var failed: seq[string] = @[]
  for outcome in outcomes:
    let unopened = unopenedModules(outcome.output)
    if unopened.len == 0:
      if outcome.exitCode == 0 or "Error:" in outcome.output:
        continue
      failed.add outcome.library & " (--os:" & outcome.os &
        ") exited " & $outcome.exitCode & " without a diagnostic:\n" &
        outcome.output.strip()
      continue
    var lines = @[outcome.library & " (--os:" & outcome.os &
                  ") reaches outside its declared path set"]
    for module in unopened:
      let owner = module.split('/')[0]
      if owner in libraries:
        lines.add "  undeclared import: " & module & " (library " & owner &
          " is not in " & outcome.library &
          "'s row of libs/library-dependencies.txt)"
      else:
        lines.add "  undeclared import: " & module &
          " (not a RunQuota library: declare its package after `|`)"
    for line in outcome.output.splitLines():
      if "cannot open file: " in line:
        lines.add "  " & line.strip()
    failed.add lines.join("\n")
  if failed.len > 0:
    result = $failed.len & " check(s) failed:\n" & failed.join("\n\n")

suite "library_dependency_closure":

  let root = repoRoot()
  let libraries = libraryNames(root)
  let librarySet = libraries.toHashSet()
  let pathSets = declaredPathSets(root)
  let workDir = root / "build" / "library-dependency-closure" / "cwd"
  let generatedDir = root / "build" / "library-dependency-closure" / "generated"
  let cacheRoot = root / "build" / "nimcache" / "library-dependency-closure"

  test "every library has exactly one row, naming only known libraries":
    for library in libraries:
      checkpoint "library: " & library
      check pathSets.hasKey(library)
    for library, row in pathSets:
      checkpoint "row: " & library
      check library in librarySet
      for dependency in row.libraries:
        checkpoint "dependency: " & dependency
        check dependency in librarySet
        check dependency != library
      for package in row.thirdParty:
        checkpoint "package: " & package
        check thirdPartySource(root, package).len > 0

  test "every row is closed under the rows it names":
    for library, row in pathSets:
      let own = row.libraries.toHashSet()
      let ownPackages = row.thirdParty.toHashSet()
      for dependency in row.libraries:
        if not pathSets.hasKey(dependency):
          continue
        let theirs = pathSets[dependency]
        for transitive in theirs.libraries:
          checkpoint library & " names " & dependency & ", which needs " &
            transitive
          check transitive in own
        for package in theirs.thirdParty:
          checkpoint library & " names " & dependency & ", which needs " &
            package
          check package in ownPackages

  test "runquota_process stays within the path set its consumers list":
    check pathSets.hasKey("runquota_process")
    if pathSets.hasKey("runquota_process"):
      for dependency in pathSets["runquota_process"].libraries:
        checkpoint "runquota_process declares " & dependency
        check dependency in processConsumerPathSet

  test "the check sees an undeclared library (negative control)":
    # `runquota_host` imports `runquota_core`. With core withheld the check
    # must report it; if it does not, something put core on the path.
    createDir(generatedDir)
    let project = root / "libs" / "runquota_host" / "src" / "runquota_host.nim"
    let outcomes = runJobs(workDir, @[CheckJob(
      library: "runquota_host", os: "linux",
      args: checkArgs(root, cacheRoot / "control", "linux", "runquota_host",
                      project, PathSet()))])
    check outcomes.len == 1
    if outcomes.len == 1:
      check outcomes[0].exitCode != 0
      var sawCore = false
      for module in unopenedModules(outcomes[0].output):
        if module.startsWith("runquota_core"):
          sawCore = true
      checkpoint outcomes[0].output
      check sawCore

  test "every module of every library resolves its imports within its declared path set":
    createDir(generatedDir)
    var jobs: seq[CheckJob] = @[]
    for library in libraries:
      if not pathSets.hasKey(library):
        continue # reported by the first case
      let modules = libraryModules(root, library)
      check modules.len > 0
      let project = writeAggregator(generatedDir, library, modules)
      for os in checkedOses:
        jobs.add CheckJob(library: library, os: os,
          args: checkArgs(root, cacheRoot, os, library, project,
                          pathSets[library]))
    let outcomes = runJobs(workDir, jobs)
    check outcomes.len == jobs.len
    check outcomes.len == libraries.len * checkedOses.len
    let report = failureReport(outcomes, librarySet)
    checkpoint report
    check report.len == 0
