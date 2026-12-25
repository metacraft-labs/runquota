## Compile, syntax only, the C that Nim generates for runquota's Windows
## entrypoints, with a MinGW-w64 gcc, from a Linux or macOS host.
##
## WHY. `tests/unit/t_windows_compile_gate.nim` runs `nim check --os:windows`,
## which type-checks the Nim but never runs a C compiler. A Windows-only
## defect that lives in the GENERATED C passes it: a module that imports
## `std/posix` and calls `setgroups` type-checks for Windows, and only a
## Windows C compiler finds that the MinGW headers have no `<grp.h>`. The
## native `windows-compile-gate` CI job would find it, but no CI runs on
## `agents`, where commits land; the gates for a commit there are the local
## ones it passes before it is pushed. So a commit that broke the Windows
## build reached a downstream Windows release before any Windows C compiler
## saw it. This check is that compile, as a local gate.
##
## WHAT IT DOES. For each entrypoint in `apps/entrypoints.txt`:
##   1. `nim c --os:windows --cpu:amd64 --threads:on --compileOnly
##      --genScript:on` writes the C and `<name>.json`, which records the exact
##      command Nim would run on Windows for every C file;
##   2. each command is rerun with the MinGW-w64 gcc in place of Nim's
##      compiler and `-fsyntax-only` in place of `-c ... -o <object>`, plus
##      `-Werror=implicit-function-declaration` and `-Werror=int-conversion`:
##      the preprocessor reads the MinGW headers and the front end checks every
##      declaration, but nothing is assembled or linked.
## The compiles run in parallel, `RUNQUOTA_WINDOWS_C_JOBS` at a time. Unset, it
## is the smaller of the processor count and 4: commits are made inside
## builds and leases of width 1 to 4, several at once on one host, and a
## commit gate that took every core would starve them.
##
## THE COMPILER. `RUNQUOTA_WINDOWS_CC`, which the repository's dev shell (and
## the flake's pure lint check) sets to the MinGW-w64 gcc of its pinned
## nixpkgs. On a Windows host without it -- a `repro shell`, whose `gcc` IS a
## Windows C compiler -- the `gcc` on PATH is used. Otherwise, or if the
## compiler is not an executable, the check FAILS and says so: a gate that
## skipped when its compiler was absent would pass on exactly the machines
## that never ran it.
##
## THE WARM PATH. A file whose syntax check passed is recorded under
## `build/nimcache/windows-c/passed/` with a key over its C content, its
## command, the compiler's path (a store path, so a new pin changes it), the
## Nim version and every `.h` file in this repository (the vendored C headers
## the generated C includes; headers outside it are in store paths, which the
## command names). A file is skipped only when that key is unchanged, so a
## changed C file, flag, compiler or Nim is always checked again. Nim itself
## regenerates the C every run; only the C compiles are saved.
##
## WHAT IT DOES NOT PROVE. That the images link (a missing import library is
## not seen) or run on Windows; the native CI job does that on `dev`.
##
## Exit 0 when every file compiles, 1 when any does not or the compiler is
## missing (each failure is printed with its diagnostic), 2 on an input error.
##
## Run from the repository root, inside the dev shell:
##   nim r --hints:off scripts/check_windows_generated_c.nim

import std/[algorithm, hashes, json, os, osproc, streams, strutils]

const
  StrictFlags = ["-Werror=implicit-function-declaration",
                 "-Werror=int-conversion"]

proc fail(code: int; msg: string) {.noreturn.} =
  stderr.writeLine("check_windows_generated_c: " & msg)
  quit(code)

proc repoRoot(): string =
  result = currentSourcePath().parentDir.parentDir
  if not fileExists(result / "apps" / "entrypoints.txt"):
    fail(2, "no apps/entrypoints.txt under " & result)

proc windowsCompiler(): string =
  ## The MinGW-w64 gcc, or a failure that names what is missing.
  result = getEnv("RUNQUOTA_WINDOWS_CC")
  when defined(windows):
    if result.len == 0:
      result = findExe("gcc")   # a Windows host's own C compiler
  if result.len == 0:
    fail(1, "RUNQUOTA_WINDOWS_CC is not set, so the generated C cannot be " &
      "compiled for Windows. Run this inside the repository's dev shell " &
      "(`nix develop`), which provides the MinGW-w64 gcc of its pinned nixpkgs.")
  if not fileExists(result) or fpUserExec notin getFilePermissions(result):
    fail(1, "the Windows C compiler '" & result & "' is not an executable " &
      "file (a store path that was garbage-collected? re-enter the dev " &
      "shell, or keep it alive with `nix develop --profile <path>`); the " &
      "generated C cannot be compiled for Windows.")

proc entrypoints(root: string): seq[tuple[name, path: string]] =
  for raw in lines(root / "apps" / "entrypoints.txt"):
    let line = raw.strip()
    if line.len == 0 or line.startsWith("#"):
      continue
    let fields = line.splitWhitespace()
    if fields.len < 2:
      fail(2, "malformed apps/entrypoints.txt line: " & raw)
    result.add((fields[0], fields[1]))
  if result.len == 0:
    fail(2, "apps/entrypoints.txt lists no entrypoint; refusing an empty sweep")

proc run(cmd: string; args: openArray[string]; dir: string): tuple[
    code: int; output: string] =
  let p = startProcess(cmd, workingDir = dir, args = args,
    options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()

proc shellWords(cmd: string): seq[string] =
  ## Split a command line the way a POSIX shell does for the quoting Nim
  ## writes (`quoteShellPosix`): single quotes, double quotes with backslash
  ## escapes, backslash escapes, and quoted and unquoted pieces joined into
  ## one word (`'a'"'"'b'` is `a'b`). On Windows Nim quotes for cmd.exe, which
  ## `parseCmdLine` reads.
  when defined(windows):
    return parseCmdLine(cmd)
  var word = ""
  var inWord = false
  var i = 0
  while i < cmd.len:
    let c = cmd[i]
    case c
    of ' ', '\t', '\n':
      if inWord:
        result.add(word); word = ""; inWord = false
    of '\'':
      inWord = true
      inc i
      while i < cmd.len and cmd[i] != '\'':
        word.add(cmd[i]); inc i
    of '"':
      inWord = true
      inc i
      while i < cmd.len and cmd[i] != '"':
        if cmd[i] == '\\' and i + 1 < cmd.len and cmd[i + 1] in {'"', '\\', '$', '`'}:
          inc i
        word.add(cmd[i]); inc i
    of '\\':
      inWord = true
      if i + 1 < cmd.len:
        inc i
        word.add(cmd[i])
    else:
      inWord = true
      word.add(c)
    inc i
  if inWord:
    result.add(word)

proc syntaxCommand(compileCmd, source, cc: string): seq[string] =
  ## Nim's compile command for `source`, as a MinGW syntax check: `cc` in
  ## place of the compiler, `-fsyntax-only` in place of `-c` and `-o <obj>`,
  ## the strict flags, and the absolute source path in place of the last
  ## argument (Nim names it relative to the object directory).
  let args = shellWords(compileCmd)
  if args.len < 2:
    fail(2, "unexpected compile command in the build script: " & compileCmd)
  result = @[cc]
  var i = 1
  while i < args.len - 1:
    let a = args[i]
    if a == "-c":
      discard
    elif a == "-o":
      inc i                           # drop the object path too
    else:
      result.add(a)
    inc i
  result.add("-fsyntax-only")
  for f in StrictFlags:
    result.add(f)
  result.add(source)

proc repoHeaders(root: string): string =
  ## Every `.h` file of this repository (outside `build/` and `.git/`), path
  ## and content, in a stable order: the vendored C headers the generated C
  ## includes, which are not part of any `.c` file.
  var paths: seq[string]
  for path in walkDirRec(root, relative = true, skipSpecial = true):
    if path.endsWith(".h") and not path.startsWith("build" & DirSep) and
        not path.startsWith(".git" & DirSep):
      paths.add(path)
  paths.sort()
  for path in paths:
    result.add(path & "\0" & readFile(root / path) & "\0")

proc passKey(source, cmdline, cc, headers: string): string =
  ## The key a passed check is recorded under: the C content, the command,
  ## the compiler, the Nim version and the repository's headers. Any change
  ## to one re-checks the file.
  $hash(readFile(source) & "\0" & cmdline & "\0" & cc & "\0" & NimVersion &
    "\0" & headers)

proc main() =
  let root = repoRoot()
  let cc = windowsCompiler()
  let jobs = block:
    let raw = getEnv("RUNQUOTA_WINDOWS_C_JOBS")
    if raw.len == 0: max(1, min(countProcessors(), 4))
    else:
      try: max(1, parseInt(raw))
      except ValueError: fail(2, "RUNQUOTA_WINDOWS_C_JOBS is not a number: " & raw)
  let cacheRoot = root / "build" / "nimcache" / "windows-c"
  let passedDir = cacheRoot / "passed"
  createDir(passedDir)
  type Job = object
    source, key, dir: string
    args: seq[string]
  var pending: seq[Job]
  let headers = repoHeaders(root)
  var total, skipped = 0
  for (name, path) in entrypoints(root):
    let nimcache = cacheRoot / name
    let gen = run("nim", ["c", "--os:windows", "--cpu:amd64", "--threads:on",
      "--hints:off", "--warnings:off", "--colors:off", "--compileOnly",
      "--genScript:on", "--nimcache:" & nimcache, path], root)
    if gen.code != 0:
      stderr.write(gen.output)
      fail(1, "nim could not generate the Windows C for " & path)
    let script = nimcache / (name & ".json")
    if not fileExists(script):
      fail(2, "nim wrote no build script at " & script)
    let compile = parseFile(script){"compile"}
    if compile.isNil or compile.kind != JArray or compile.len == 0:
      fail(2, script & " lists no C file to compile")
    for entry in compile:
      let source = entry[0].getStr()
      let args = syntaxCommand(entry[1].getStr(), source, cc)
      let key = passKey(source, args.join("\x1f"), cc, headers)
      inc total
      if fileExists(passedDir / key):
        inc skipped
        continue
      pending.add(Job(source: source, key: key, dir: nimcache, args: args))
  var failures = 0
  var running: seq[tuple[p: Process, job: Job]]
  var next = 0
  proc finish(i: int) =
    let (p, job) = running[i]
    let output = p.outputStream.readAll()
    let code = p.waitForExit()
    p.close()
    if code == 0:
      writeFile(passedDir / job.key, job.source & "\n")
    else:
      inc failures
      stderr.writeLine("FAILED " & job.source.extractFilename & ":")
      stderr.write(output)
    running.delete(i)
  while next < pending.len or running.len > 0:
    while running.len < jobs and next < pending.len:
      let job = pending[next]
      inc next
      running.add((startProcess(job.args[0], workingDir = job.dir,
        args = job.args[1 .. ^1], options = {poStdErrToStdOut}), job))
    # Collect whichever has finished; wait on the oldest otherwise.
    var done = -1
    for i in 0 ..< running.len:
      if running[i].p.peekExitCode() != -1:
        done = i
        break
    finish(if done >= 0: done else: 0)
  echo "check_windows_generated_c: ", total, " C files, ", skipped,
    " unchanged since they last passed, ", pending.len - failures,
    " checked and passed, ", failures, " failed (MinGW: ", cc, ", ", jobs,
    " at a time)"
  if failures > 0:
    quit(1)

main()
