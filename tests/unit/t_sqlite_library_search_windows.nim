## On WINDOWS, the observation store's SQLite never comes from the current
## directory or the PATH.
##
## The test builds two decoys with the compiler that built it: a DLL whose
## initialisation writes a marker file, copied in as `sqlite3.dll` and
## `winsqlite3.dll`, and an executable that writes a marker, copied in as
## `sqlite3.exe`. Both go into a scratch directory that is then the child's
## current directory AND the first entry of its PATH. The child -- this binary
## re-run with a flag -- opens a real observation store and writes a row.
##
## A control loads each decoy deliberately and sees its marker. The case
## passes when no marker exists afterwards and the store worked, with
## SQLite reported from the system directory. A copy of this binary in the
## decoy directory shows that a `sqlite3.dll` beside the executable is not
## loaded while the system's library exists, and that a directory the user
## can write is not trusted for it at all. Two more children set
## `RUNQUOTA_SQLITE_LIBRARY` to a bare name and to a relative path that would
## reach the decoy if anything searched for it; neither may load it.
##
## NO MOCKS: a real store, a real loader, real files on a real PATH. The
## decoys are the attacker's files the rule is about, so they are built, not
## simulated.

import ../support/reasoned_skip

when defined(windows):
  import std/[os, osproc, strtabs, strutils, times, unittest]

  # `readToEnd`, not `streams.readAll`: on Windows `readAll` stops at the
  # first short pipe read.
  from runquota_core/child_process import readToEnd
  import runquota_core/library_search
  import runquota_observation_store

  const childFlag = "--open-store-among-decoys"
  const loadFlag = "--load-decoy"
  const markerVariable = "RUNQUOTA_TEST_DECOY_MARKER"
  const nimCompiler = getCurrentCompilerExe()

  if paramCount() >= 2 and paramStr(1) == childFlag:
    # THE CHILD: open a store in the decoy directory and write to it.
    let store = openObservationStore(paramStr(2))
    echo "available=", sqliteToolAvailable()
    echo "capture=", store.captureEnabled
    echo "library=", sqliteLibraryReport()
    echo "row=", store.insertHost(HostRow(hostId: "h-decoy",
      createdAtUnixMillis: 1, lastBootId: "b"))
    closePooledConnections()
    quit(0)

  if paramCount() >= 2 and paramStr(1) == loadFlag:
    # THE CONTROL'S CHILD: load one library by its full path. A child, because
    # Windows deletes no file of a library that this process still has loaded.
    let library = loadLibraryByPath(paramStr(2))
    let loadError = osLastError()
    echo "loaded=", not library.isNil
    if library.isNil:
      echo "Windows error ", loadError.int32, " ", osErrorMsg(loadError)
    quit(0)

  proc scratchDir(name: string): string =
    result = getTempDir() / ("runquota-sqlite-search-" & name & "-" &
      $getCurrentProcessId() & "-" & $int64(epochTime() * 1000))
    removeDir(result)
    createDir(result)

  proc build(source, output, kind, work: string): string =
    ## Compiles ``source`` (``--app:lib`` or ``--app:console``); returns ""
    ## on success, the compiler's output otherwise.
    ##
    ## A library is linked with `-static`: gcc for Windows links a DLL against
    ## its runtime's own DLL (`libgcc_s_seh-1.dll`) in the compiler's folder.
    ## `loadLibraryByPath` looks for dependencies beside the library and in the
    ## system directory only, so a decoy that needs that DLL never loads.
    let link = if kind == "lib": "--passL:-static " else: ""
    let (text, code) = execCmdEx(quoteShell(nimCompiler) & " c --hints:off " &
      link & "--app:" & kind & " --nimcache:" & quoteShell(work / ("cache-" &
          kind)) &
      " -o:" & quoteShell(output) & " " & quoteShell(source))
    if code == 0 and fileExists(output): "" else: text

  const decoySource = """
import std/os
let marker = getEnv("RUNQUOTA_TEST_DECOY_MARKER")
if marker.len > 0:
  writeFile(marker & "-" & extractFilename(getAppFilename()) & "-" &
    $getCurrentProcessId(), "loaded")
"""

  proc markers(dir: string): seq[string] =
    for kind, path in walkDir(dir):
      if kind == pcFile and extractFilename(path).startsWith("marker-"):
        result.add(path)

  proc childEnv(decoys: string; overrideValue: string): StringTableRef =
    result = newStringTable(modeCaseInsensitive)
    for key, value in envPairs():
      result[key] = value
    result["PATH"] = decoys & PathSep & getEnv("PATH")
    result[markerVariable] = decoys / "marker"
    if overrideValue.len > 0:
      result["RUNQUOTA_SQLITE_LIBRARY"] = overrideValue
    elif result.hasKey("RUNQUOTA_SQLITE_LIBRARY"):
      result.del("RUNQUOTA_SQLITE_LIBRARY")

  proc runChild(decoys, overrideValue: string;
                exe = getAppFilename(); args: seq[string] = @[]):
                (string, int) =
    ## Runs ``exe`` among the decoys, by default to open a store there.
    let childArgs =
      if args.len > 0: args
      else: @[childFlag, decoys / "observations.sqlite"]
    let child = startProcess(exe,
      workingDir = decoys,
      args = childArgs,
      env = childEnv(decoys, overrideValue),
      options = {poStdErrToStdOut})
    let output = readToEnd(child.outputStream)
    let code = child.waitForExit()
    child.close()
    (output, code)

  suite "sqlite library search on Windows":
    var decoys = ""
    var setupError = ""

    setup:
      decoys = scratchDir("decoys")
      let source = decoys / "decoy.nim"
      writeFile(source, decoySource)
      setupError = build(source, decoys / "decoy.dll", "lib", decoys)
      if setupError.len == 0:
        setupError = build(source, decoys / "decoy.exe", "console", decoys)
      if setupError.len == 0:
        copyFile(decoys / "decoy.dll", decoys / "sqlite3.dll")
        copyFile(decoys / "decoy.dll", decoys / "winsqlite3.dll")
        copyFile(decoys / "decoy.exe", decoys / "sqlite3.exe")
        removeFile(decoys / "decoy.dll")
        removeFile(decoys / "decoy.exe")

    teardown:
      removeDir(decoys)

    test "the decoys are live: loading one by path writes its marker":
      # The control: without it, "no marker" could mean a decoy that never
      # writes one.
      checkpoint setupError
      require setupError.len == 0
      let (_, code) = execCmdEx(quoteShell(decoys / "sqlite3.exe"),
        env = childEnv(decoys, ""))
      check code == 0
      check markers(decoys).len == 1
      # And the DLL, loaded by its full path.
      let (text, loadCode) = runChild(decoys, "",
        args = @[loadFlag, decoys / "sqlite3.dll"])
      checkpoint text
      check loadCode == 0
      check "loaded=true" in text
      check markers(decoys).len == 2

    test "a store opened among the decoys uses the system's SQLite":
      checkpoint setupError
      require setupError.len == 0
      let (text, code) = runChild(decoys, "")
      checkpoint text
      check code == 0
      check "available=true" in text
      check "capture=true" in text
      check "row=true" in text
      check (getEnv("SystemRoot").toLowerAscii() &
          "\\system32\\winsqlite3.dll") in
        text.toLowerAscii()
      check markers(decoys).len == 0

    test "an override naming the decoys never reaches them":
      checkpoint setupError
      require setupError.len == 0
      for value in ["sqlite3.dll", ".\\sqlite3.dll", "winsqlite3.dll"]:
        let (text, code) = runChild(decoys, value)
        checkpoint value & ": " & text
        check code == 0
        check markers(decoys).len == 0
        for line in text.splitLines():
          if line.startsWith("library="):
            check decoys.toLowerAscii() notin line.toLowerAscii()

    test "a decoy beside the executable is not loaded, and its directory is not trusted":
      # This test binary, copied into the decoy directory: a directory this
      # user owns and can write, holding a decoy `sqlite3.dll` beside the
      # executable. The system's `winsqlite3.dll` is tried first, and the
      # directory fails the trust rule, which the library report states.
      checkpoint setupError
      require setupError.len == 0
      let copied = decoys / "copied-test.exe"
      copyFileWithPermissions(getAppFilename(), copied)
      let (text, code) = runChild(decoys, "", copied)
      checkpoint text
      check code == 0
      check "available=true" in text
      check "row=true" in text
      check markers(decoys).len == 0
      var reported = false
      for line in text.splitLines():
        if line.startsWith("library="):
          let lower = line.toLowerAscii()
          check (getEnv("SystemRoot").toLowerAscii() &
              "\\system32\\winsqlite3.dll") in lower
          check (decoys.toLowerAscii() & "\\sqlite3.dll not considered") in
            lower
          reported = true
      check reported
else:
  platformUnavailable(
    "t_sqlite_library_search_windows", "Windows",
    "it plants decoy libraries on a Windows library search path")
