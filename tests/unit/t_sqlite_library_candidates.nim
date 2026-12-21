## Where the stores' SQLite comes from, decided without loading anything
## (SEC-1026).
##
## `sqlite_inproc.sqliteCandidatePlan` is the pure half of the library
## lookup: given the platform, the override variable, whether this process
## runs as a service, and the directories it may use, it returns the files
## the loader will try, in order. The Windows rules are checked here on every
## host, because they are rules about strings:
##
## * every Windows candidate is a drive-qualified absolute path, so the
##   loader never searches for a library by name;
## * a bare file name, in the override or recorded by the build, is resolved
##   inside the system directory and nowhere else;
## * in a service process the override is ignored and the report says so;
## * a relative or UNC override is refused, and nothing is loaded instead.
##
## The second half of the file asserts that no production source starts the
## `sqlite3` command-line tool: the stores run SQLite in process, so a
## service never resolves that tool through the PATH.
##
## The loader itself (`LoadLibraryExW` with search flags) is exercised on a
## Windows host by `t_sqlite_library_search_windows`.
##
## NO MOCKS: the function under test is pure, and the source scan reads the
## repository's real files.

import std/[os, strutils, unittest]

import runquota_core/sqlite_inproc
import runquota_core/library_search

const repoRoot = currentSourcePath().parentDir().parentDir().parentDir()

const
  systemDir = r"C:\Windows\system32"
  appDir = r"C:\Program Files\RunQuota\bin"

proc windowsContext(overrideValue = ""; service = false; built = "";
                    system = systemDir; app = appDir;
                    trusted = false): SqliteLoadContext =
  SqliteLoadContext(host: lhWindows, overrideValue: overrideValue,
    privileged: service, builtLibrary: built, systemDirectory: system,
    applicationDirectory: app, applicationDirectoryTrusted: trusted,
    applicationDirectoryRefusal:
    (if trusted: "" else: r"C:\: it lets S-1-5-11 change it"))

const overrideSamples = ["", "sqlite3.dll", "winsqlite3.dll",
  r".\sqlite3.dll", r"lib\sqlite3.dll", "../sqlite3.dll",
  r"C:\tools\sqlite3.dll", "C:/tools/sqlite3.dll", r"\\host\share\s.dll",
  r"C:sqlite3.dll", r"\sqlite3.dll", ".", ".."]
const builtSamples = ["", "sqlite3.dll", r"C:\nix\libsqlite3.dll",
  "relative/libsqlite3.dll"]
const directorySamples = ["", systemDir, "relative", r"\\host\share"]

suite "sqlite library candidates":
  test "every Windows candidate is an absolute path, in every context":
    var plans = 0
    for overrideValue in overrideSamples:
      for service in [false, true]:
        for built in builtSamples:
          for system in directorySamples:
            for app in @directorySamples & appDir:
              for trusted in [false, true]:
                let plan = sqliteCandidatePlan(windowsContext(overrideValue,
                  service, built, system, app, trusted))
                inc plans
                for candidate in plan.candidates:
                  checkpoint "override=" & overrideValue & " service=" &
                    $service & " built=" & built & " system=" & system &
                    " app=" & app & " trusted=" & $trusted & " -> " &
                    candidate
                  check isWindowsAbsolutePath(candidate)
    check plans == overrideSamples.len * 2 * builtSamples.len *
      directorySamples.len * (directorySamples.len + 1) * 2

  test "the system's library comes first, the executable's directory second":
    let plan = sqliteCandidatePlan(windowsContext(trusted = true))
    check plan.candidates == @[systemDir & r"\winsqlite3.dll",
      appDir & r"\sqlite3.dll"]
    check not plan.overridden
    check plan.note.len == 0
    check plan.skipped.len == 0

  test "an executable's directory that is not trusted is skipped and reported":
    let plan = sqliteCandidatePlan(windowsContext())
    check plan.candidates == @[systemDir & r"\winsqlite3.dll"]
    check plan.skipped.len == 1
    if plan.skipped.len == 1:
      check (appDir & r"\sqlite3.dll not considered") in plan.skipped[0]
      check "S-1-5-11" in plan.skipped[0]

  test "an unchecked executable's directory is not trusted":
    var context = windowsContext()
    context.applicationDirectoryRefusal = ""
    let plan = sqliteCandidatePlan(context)
    check plan.candidates == @[systemDir & r"\winsqlite3.dll"]
    check plan.skipped.len == 1

  test "32-bit Windows loads nothing":
    var context = windowsContext(trusted = true)
    context.windows32Bit = true
    let plan = sqliteCandidatePlan(context)
    check plan.candidates.len == 0
    check plan.skipped.len == 1

  test "without a usable system directory no bare name is tried":
    let plan = sqliteCandidatePlan(windowsContext(system = "", app = ""))
    check plan.candidates.len == 0

  test "a bare override names a file in the system directory":
    let plan = sqliteCandidatePlan(windowsContext("winsqlite3.dll"))
    check plan.overridden
    check plan.candidates == @[systemDir & r"\winsqlite3.dll"]

  test "an absolute override is the only candidate":
    let plan = sqliteCandidatePlan(windowsContext(r"C:\tools\sqlite3.dll"))
    check plan.overridden
    check plan.candidates == @[r"C:\tools\sqlite3.dll"]

  test "a relative override is refused and nothing is loaded instead":
    for value in [r".\sqlite3.dll", r"lib\sqlite3.dll", r"\\host\share\s.dll",
                  r"C:sqlite3.dll", r"\sqlite3.dll"]:
      let plan = sqliteCandidatePlan(windowsContext(value))
      checkpoint value
      check plan.overridden
      check plan.candidates.len == 0
      check sqliteLibraryVariable in plan.note

  test "a service process ignores the override and says so":
    for value in [r"C:\Users\Public\sqlite3.dll", "sqlite3.dll"]:
      let plan = sqliteCandidatePlan(windowsContext(value, service = true))
      checkpoint value
      check not plan.overridden
      check plan.candidates == @[systemDir & r"\winsqlite3.dll"]
      check "ignored" in plan.note

  test "a build-recorded bare name is resolved in the system directory":
    let plan = sqliteCandidatePlan(windowsContext(built = "sqlite3.dll"))
    check plan.candidates[0] == systemDir & r"\sqlite3.dll"

  test "POSIX keeps its override and its platform names":
    let plain = sqliteCandidatePlan(SqliteLoadContext(host: lhPosix,
      overrideValue: "/opt/lib/libsqlite3.so"))
    check plain.candidates == @["/opt/lib/libsqlite3.so"]
    let secure = sqliteCandidatePlan(SqliteLoadContext(host: lhPosix,
      overrideValue: "/tmp/evil.so", privileged: true))
    check "/tmp/evil.so" notin secure.candidates
    check "ignored" in secure.note
    check secure.candidates == @["libsqlite3.so.0", "libsqlite3.so"]

  test "the plan in use on this host matches the platform rules":
    let plan = sqliteCandidatePlan(currentSqliteLoadContext())
    when defined(windows):
      for candidate in plan.candidates:
        check isWindowsAbsolutePath(candidate)
    else:
      check plan.candidates.len > 0

suite "no sqlite3 tool in production code":
  test "no production source names the sqlite3 command-line tool":
    # The stores run SQLite in this process. A module that starts the tool
    # would resolve it through the PATH, which a service must never do.
    var scanned = 0
    var offenders: seq[string] = @[]
    for root in ["libs", "apps"]:
      for file in walkDirRec(repoRoot / root):
        if not file.endsWith(".nim"):
          continue
        let relative = file.relativePath(repoRoot).replace('\\', '/')
        if root == "libs" and "/src/" notin relative:
          continue
        inc scanned
        var lineNumber = 0
        for line in readFile(file).splitLines():
          inc lineNumber
          let code = line.strip()
          if code.startsWith("#"):
            continue
          for literal in ["\"sqlite3\"", "\"sqlite3.exe\"", "\"sqlite3.com\""]:
            if literal in code:
              offenders.add(relative & ":" & $lineNumber & ": " & code)
    checkpoint offenders.join("\n")
    check scanned > 100
    check offenders.len == 0
