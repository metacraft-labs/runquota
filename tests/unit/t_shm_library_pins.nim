## THE PINNED PAIR OF SHARED-MEMORY LIBRARIES COMPILES TOGETHER.
##
## `nim-shm-lease` uses `nim-shm-queue`, and this repository pins a revision
## of each. RunQuota imports nothing that needs the queue, so a pair that does
## not fit breaks no build here, only that of whoever takes both pins from
## this lock. `shm_lease/obsring` is the module that uses the queue; it is
## type-checked here at the two pinned revisions, whatever the checkouts
## beside this repository have checked out.
##
## IT NEEDS BOTH LIBRARIES' REPOSITORIES BESIDE THIS ONE and skips, with git's
## own words, where a pinned revision is not to be had: a job that checks out
## only this repository does not judge the pair.
##
## Mutation: the pins `nim-shm-lease` 41089ceb with `nim-shm-queue` b0b2bb7f,
## whose `PushResult` has a value that the lease library's `case` misses.
##
## No mocks: the two lock files, git and the compiler.

import std/[json, os, osproc, streams, strtabs, strutils, unittest]

import ../support/reasoned_skip

proc repoRoot(): string =
  currentSourcePath().parentDir().parentDir().parentDir()

proc reproPin(root, name: string): string =
  ## The revision `repro.lock` records for `name`, or "".
  let text = readFile(root / "repro.lock")
  let entry = text.find("{ name = \"" & name & "\", coord_kind = \"vcs\"")
  if entry < 0: return ""
  const Field = "revision = \""
  let start = text.find(Field, entry)
  if start < 0 or start > text.find('}', entry): return ""
  text[start + Field.len ..< text.find('"', start + Field.len)]

const RepositoryVariables = ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
  "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX"]
  ## Inside a git hook these would point git at this repository.

proc run(exe: string; args: openArray[string]; indexFile = ""):
    tuple[code: int; text: string] =
  let env = newStringTable(
    when defined(windows): modeCaseInsensitive else: modeCaseSensitive)
  for key, value in envPairs():
    if key notin RepositoryVariables: env[key] = value
  if indexFile.len > 0: env["GIT_INDEX_FILE"] = indexFile
  let child = startProcess(exe, args = args, env = env,
    options = {poStdErrToStdOut, poUsePath})
  defer: child.close()
  result.text = child.outputStream.readAll()
  result.code = child.waitForExit()

proc repositoryWith(root, name, revision: string):
    tuple[path, whyNot: string] =
  ## The repository of `name` beside this one that has `revision`.
  result.whyNot = "there is no " & name & " beside this repository"
  for candidate in [root / ".." / name, root / ".." / ".." / name]:
    if not dirExists(candidate): continue
    let found = run("git", ["-C", candidate, "cat-file", "-e",
      revision & "^{commit}"])
    if found.code == 0: return (candidate.normalizedPath, "")
    result.whyNot = name & " beside this repository does not give " &
      revision & ": " & found.text.strip()

suite "shm_library_pins":
  let root = repoRoot()
  let leasePin = root.reproPin("nim-shm-lease")
  let queuePin = root.reproPin("nim-shm-queue")

  test "both lock files name the same nim-shm-lease":
    check leasePin.len == 40
    check queuePin.len == 40
    let flake = parseJson(readFile(root / "flake.lock"))
    check flake["nodes"]["nim-shm-lease"]["locked"]["rev"].getStr == leasePin

  test "shm_lease/obsring compiles at the pinned pair":
    let dir = root / "build" / "shm-library-pins"
    removeDir(dir)
    createDir(dir)
    let lease = root.repositoryWith("nim-shm-lease", leasePin)
    let queue = root.repositoryWith("nim-shm-queue", queuePin)
    if lease.path.len == 0 or queue.path.len == 0:
      skipBecause(if lease.path.len == 0: lease.whyNot else: queue.whyNot)
    else:
      for (name, path, pin) in [("nim-shm-lease", lease.path, leasePin),
          ("nim-shm-queue", queue.path, queuePin)]:
        # By git alone, through an index of its own, so the repository's
        # index and files stay as they are.
        let index = dir / (name & ".index")
        for args in [@["read-tree", pin],
            @["checkout-index", "-a", "--prefix=" &
              (dir / name).replace('\\', '/') & "/"]]:
          let step = run("git", @["-C", path] & args, index)
          checkpoint name & ": git " & args[0] & ": " & step.text
          check step.code == 0
      let probe = dir / "probe.nim"
      writeFile(probe, "import shm_lease/obsring\necho obsRingSupported\n")
      # `obsring` uses the queue only on Linux and macOS; elsewhere its Linux
      # arm is the one to check.
      let target = when defined(linux) or defined(macosx): hostOS else: "linux"
      let answer = run("nim", ["check", "--os:" & target, "--threads:on",
        "--hints:off", "--warnings:off", "--colors:off", "--skipParentCfg:on",
        "--skipProjCfg:on", "--nimcache:" & dir / "nimcache",
        "--path:" & dir / "nim-shm-lease" / "src",
        "--path:" & dir / "nim-shm-queue" / "src", probe])
      checkpoint answer.text
      check answer.code == 0
